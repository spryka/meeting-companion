import Foundation
import AVFoundation
import CryptoKit
import Darwin
import MLX
import MLXNN
import GigaAMKit
import Nemotron
import MLXAudioSTT
import MeetingCompanionCore

public struct PipelineResult: Sendable {
    public let document: TranscriptDocument
    public let suggestions: [Suggestion]
    public let hostAudioURL: URL
    public let remoteAudioURL: URL?
    public let audioMixURL: URL?
    public let aecAudioURL: URL?
    public let correctionJournalData: Data?
    public let voiceQuality: VoiceAudioQuality?
    public let stagingDirectory: URL?

    public init(
        document: TranscriptDocument,
        suggestions: [Suggestion],
        hostAudioURL: URL,
        remoteAudioURL: URL?,
        audioMixURL: URL? = nil,
        aecAudioURL: URL? = nil,
        correctionJournalData: Data? = nil,
        voiceQuality: VoiceAudioQuality? = nil,
        stagingDirectory: URL? = nil
    ) {
        self.document = document
        self.suggestions = suggestions
        self.hostAudioURL = hostAudioURL
        self.remoteAudioURL = remoteAudioURL
        self.audioMixURL = audioMixURL
        self.aecAudioURL = aecAudioURL
        self.correctionJournalData = correctionJournalData
        self.voiceQuality = voiceQuality
        self.stagingDirectory = stagingDirectory
    }
}

public final class PipelineRunner: @unchecked Sendable {
    public let modelRoot: URL
    public let pipeline: RecognitionPipeline
    public let echoCancellationMode: EchoCancellationMode

    public init(
        modelRoot: URL,
        pipeline: RecognitionPipeline = .gigaamV3,
        echoCancellationMode: EchoCancellationMode = .off
    ) {
        self.modelRoot = modelRoot.resolvingSymlinksInPath()
        self.pipeline = pipeline
        self.echoCancellationMode = echoCancellationMode
    }

    struct ChannelAudio {
        let id: TranscriptDocument.SourceID
        let originalURL: URL
        var recognitionURL: URL
        let originalRelPath: String
        var recognitionRelPath: String
        let sha256: String
        let frameCount: Int
        let duration: Double
        var windowMask: [Bool] = []
        var diarizationStatus: TranscriptDocument.ProcessingStatus = .disabled
        var detectedVoiceCount: Int? = nil
        var intervals: [DiarizationInterval] = []
        var gigaamWords: [PipelineWord] = []
        var finalWords: [PipelineWord] = []
        var correctionStatus: TranscriptDocument.ProcessingStatus = .disabled
        var suggestions: [Suggestion] = []
        var warnings: [TranscriptDocument.Warning] = []
    }

    private func modelPath(_ sub: String) -> URL {
        modelRoot.appendingPathComponent(sub).resolvingSymlinksInPath()
    }

    private func checkCancellation(_ checkCancel: () throws -> Void) throws {
        try checkCancel()
    }

    private func loadAudioChunk(
        url: URL,
        range: Range<Int>
    ) throws -> [Float] {
        let reader = try PCMReader(url, block: max(1, range.count), limit: range.count)
        reader.file.framePosition = AVAudioFramePosition(range.lowerBound)
        return try reader.next() ?? []
    }

    private func makeRecognizer(checkCancel: @escaping () throws -> Void) throws
        -> ([Float], Double, Double) throws -> [PipelineWord] {
        if pipeline.usesMultilingual {
            let recognizer: MultilingualRecognizer
            do {
                recognizer = try MultilingualRecognizer(directory: modelPath(ModelAssets.multilingualSpec.name))
            } catch {
                throw PipelineError("\(pipeline.recognitionModel): \(error.localizedDescription)")
            }
            return { samples, start, end in
                let words = try recognizer.recognize(samples, checkCancel: checkCancel)
                return try PipelineLogic.placeWindow(words, start: start, end: end)
            }
        }
        let gigaamDir = modelPath("gigaam")
        let bundle = try ModelBundle.load(configuration: .init(modelDirectory: gigaamDir))
        guard bundle.manifest.sampleRate == 16000, let weights = bundle.weightsURL else {
            throw PipelineError("Некорректная модель GigaAM в \(gigaamDir.path)")
        }
        let frontend = try MelSpectrogramProcessor(assetsDirectory: gigaamDir)
        let tokenizer = try SentencePieceTokenizer(modelURL: bundle.tokenizerURL)
        let store = try GigaAMTensorStore(weightsURL: weights, computeDType: nil)
        let encoder = try GigaAMEncoder(store: store)
        let head = try GigaAMRNNTHead(store: store)
        let decoder = RNNTGreedyDecoder()
        for name in store.names() { eval(try store.load(name)) }
        MLX.Stream.gpu.synchronize()

        return { samples, start, end in
            var chunk = samples
            if chunk.count < 320 { chunk += [Float](repeating: 0, count: 320 - chunk.count) }
            let f = try frontend.computeFlat(samples: chunk)
            let e = encoder.forward(features: MLXArray(f.features, f.shape), length: f.length)
            MLX.Stream.gpu.synchronize()
            let decoded = try decoder.decodeTimed(head: head, encoded: e.encoded, encodedLength: e.length)
            MLX.Stream.gpu.synchronize()
            let tokens: [ASRToken] = try decoded.result.steps.filter { !$0.isBlank }.map { step in
                guard let piece = tokenizer.piece(forTokenId: step.token) else {
                    throw PipelineError("Неизвестный токен ASR: \(step.token)")
                }
                let time = Double(step.timeIndex) * 0.04
                return ASRToken(id: step.token, piece: piece, start: time,
                                end: min(end - start, time + 0.1), frame: step.timeIndex)
            }
            return try PipelineLogic.assembleWindow(tokens, start: start, end: end)
        }
    }

    public func verifyLocalLoad(checkCancel: @escaping () throws -> Void = {}) throws {
        func verify(_ model: String?, _ load: () throws -> Void) throws {
            try checkCancellation(checkCancel)
            do {
                try autoreleasepool { try load() }
                MLX.Stream.gpu.synchronize()
                Memory.clearCache()
            } catch {
                try checkCancellation(checkCancel)
                let component = model.map { "\($0): " } ?? ""
                throw PipelineError("\(pipeline.title) — " + component + error.localizedDescription)
            }
        }
        try verify(pipeline.recognitionModel) { _ = try makeRecognizer(checkCancel: checkCancel) }
        try verify(DiarizationModel.nemotron.title) {
            _ = try Nemotron3Diarizer.fromMLXDirectory(modelPath(ModelAssets.nemotronSpec.name))
        }
        if pipeline.diarizationModel == .ediar {
            try verify("WeSpeaker") { _ = try WeSpeakerNetwork.load(weights: voiceWeightsURL) }
        }
        if pipeline.usesParakeet {
            try verify("Parakeet") { _ = try loadParakeet() }
        }
        try checkCancellation(checkCancel)
    }

    private func loadParakeet() throws -> ParakeetModel {
        let directory = modelPath(ModelAssets.parakeetSpec.name)
        return try ParakeetModel.fromDirectory(directory, computeDType: .float16,
                                               weightsURL: directory.appendingPathComponent("model.safetensors"))
    }

    public func run(
        sources: RecordingSources,
        resultID: String = "res_" + UUID().uuidString.prefix(8).lowercased(),
        checkCancel: @escaping @Sendable () throws -> Void = {},
        onProgress: (@Sendable (PipelineProgressEvent) -> Void)? = nil
    ) throws -> PipelineResult {
        try checkCancellation(checkCancel)

        let recordingDirectory = sources.recordingDirectory
        let hostURL = sources.hostWAV
        let remoteURL = sources.remoteWAV

        var additionalWarnings: [TranscriptDocument.Warning] = []
        for w in sources.contextWarnings {
            additionalWarnings.append(TranscriptDocument.Warning(code: "context_warning", sourceID: nil, message: w))
            onProgress?(PipelineProgressEvent(stage: .warning, completed: 0, total: 1, warning: w))
        }

        // ----------------------------------------------------
        // Stage 0: Echo Cancellation (if requested)
        // ----------------------------------------------------
        let transcriptsDir = try TranscriptPublisher.validateContainment(of: recordingDirectory)
        let aecTempDir = transcriptsDir.appendingPathComponent(".staging-audio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: aecTempDir, withIntermediateDirectories: false)
        var finished = false
        defer { if !finished { try? FileManager.default.removeItem(at: aecTempDir) } }
        let aecTargetURL = aecTempDir.appendingPathComponent("host_aec.wav")

        var aecAudioURL: URL? = nil
        let aecOutcome: TranscriptDocument.AECOutcome
        var recognitionHostURL = hostURL
        var recognitionHostRelPath = sources.hostRelPath

        func station(_ stage: TranscriptionProgress.Stage, _ channel: String? = nil,
                     _ state: TranscriptionProgress.State, _ reason: String? = nil) {
            onProgress?(PipelineProgressEvent(stage: stage, channel: channel, completed: 0, total: 0, warning: reason?.isEmpty == true ? nil : reason, state: state))
        }
        if echoCancellationMode != .off {
            station(.echo, "host", .started)
            let aecResult = try EchoCanceller.process(
                host: hostURL,
                remote: remoteURL,
                destination: aecTargetURL,
                mode: echoCancellationMode,
                hostMuteSampleRanges: sources.hostMuteSampleRanges,
                checkCancel: checkCancel,
                onProgress: { done, total in
                    onProgress?(PipelineProgressEvent(stage: .echo, channel: "host", completed: done, total: total))
                }
            )
            aecOutcome = aecResult.outcome
            additionalWarnings.append(contentsOf: aecResult.warnings)
            for w in aecResult.warnings {
                onProgress?(PipelineProgressEvent(stage: .warning, channel: "host", completed: 0, total: 1, warning: w.message))
            }
            if aecResult.outcome == .applied {
                recognitionHostURL = aecResult.audioURL
                recognitionHostRelPath = "raw/transcripts/\(resultID)/host_aec.wav"
                aecAudioURL = aecResult.audioURL
            }
            switch aecResult.outcome {
            case .applied:
                station(.echo, "host", .completed)
            case .bypassed:
                onProgress?(PipelineProgressEvent(stage: .echo, channel: "host", completed: 0, total: 0,
                                                  state: .skipped, skipReason: aecResult.skipReason))
            case .failed:
                station(.echo, "host", .failed)
            case .disabled:
                break
            }
        } else {
            aecOutcome = .disabled
        }

        var channels: [ChannelAudio] = []

        // Prepare Host
        let hostReader = try PCMReader(recognitionHostURL, block: 160_000)
        let hostCount = hostReader.count
        channels.append(ChannelAudio(
            id: .host,
            originalURL: hostURL,
            recognitionURL: recognitionHostURL,
            originalRelPath: sources.hostRelPath,
            recognitionRelPath: recognitionHostRelPath,
            sha256: try streamingSHA(hostURL),
            frameCount: hostCount,
            duration: Double(hostCount) / 16000.0,
            windowMask: PipelineLogic.windows(hostCount).map { _ in true }
        ))

        // Prepare Remote
        let remoteReader = try PCMReader(remoteURL, block: 160_000)
        let remoteCount = remoteReader.count
        channels.append(ChannelAudio(
            id: .remote,
            originalURL: remoteURL,
            recognitionURL: remoteURL,
            originalRelPath: sources.remoteRelPath,
            recognitionRelPath: sources.remoteRelPath,
            sha256: try streamingSHA(remoteURL),
            frameCount: remoteCount,
            duration: Double(remoteCount) / 16000.0,
            windowMask: PipelineLogic.windows(remoteCount).map { _ in true }
        ))

        try runDiarization(&channels, checkCancel: checkCancel, onProgress: onProgress)

        // ----------------------------------------------------
        // Stage 2: GigaAM (Mandatory ASR)
        // ----------------------------------------------------
        try checkCancellation(checkCancel)
        station(.gigaam, "host", .started)
        do {
            let recognize = try makeRecognizer(checkCancel: checkCancel)
            for i in channels.indices {
                let grid = PipelineLogic.windows(channels[i].frameCount)
                onProgress?(PipelineProgressEvent(stage: .gigaam, channel: channels[i].id.rawValue, completed: 0, total: grid.count))

                var recognizedWindows: [PipelineLogic.RecognizedWindow] = []
                for (j, range) in grid.enumerated() {
                    try checkCancellation(checkCancel)
                    if channels[i].windowMask[j] {
                        let start = Double(range.lowerBound) / 16000.0
                        let end = Double(range.upperBound) / 16000.0
                        let words = try autoreleasepool {
                            let chunk = try self.loadAudioChunk(url: channels[i].recognitionURL, range: range)
                            return try recognize(chunk, start, end)
                        }
                        recognizedWindows.append(PipelineLogic.RecognizedWindow(
                            start: start,
                            end: end,
                            isLast: range.upperBound == channels[i].frameCount,
                            words: words
                        ))
                    }
                    onProgress?(PipelineProgressEvent(stage: .gigaam, channel: channels[i].id.rawValue, completed: j + 1, total: grid.count))
                }
                channels[i].gigaamWords = PipelineLogic.stitchWindows(recognizedWindows)

                station(.speakers, channels[i].id.rawValue, .started)
                channels[i].gigaamWords = PipelineLogic.assign(channels[i].gigaamWords, channels[i].intervals)
                channels[i].finalWords = channels[i].gigaamWords
                station(.speakers, channels[i].id.rawValue, .completed)
            }
        }
        MLX.Stream.gpu.synchronize()
        Memory.clearCache()

        // ----------------------------------------------------
        // Stage 3: Parakeet Cascade (Optional)
        // ----------------------------------------------------
        var allSuggestions: [Suggestion] = []
        if pipeline.usesParakeet {
            station(.parakeet, "host", .started)
            try checkCancellation(checkCancel)
            let parakeetDir = modelPath("parakeet")
            if FileManager.default.fileExists(atPath: parakeetDir.path) {
                do {
                    let parakeetModel = try loadParakeet()
                    eval(parakeetModel.parameters())
                    MLX.Stream.gpu.synchronize()

                    for i in channels.indices {
                        let grid = PipelineLogic.windows(channels[i].frameCount)
                        onProgress?(PipelineProgressEvent(stage: .parakeet, channel: channels[i].id.rawValue, completed: 0, total: grid.count))
                        do {
                            var donorWindows: [PipelineLogic.RecognizedWindow] = []
                            for (j, range) in grid.enumerated() {
                                try checkCancellation(checkCancel)
                                if channels[i].windowMask[j] {
                                    let start = Double(range.lowerBound) / 16000.0
                                    let end = Double(range.upperBound) / 16000.0
                                    let tokens: [ASRToken] = try autoreleasepool {
                                        var chunk = try self.loadAudioChunk(url: channels[i].recognitionURL, range: range)
                                        if chunk.count < 320 {
                                            chunk += [Float](repeating: 0, count: 320 - chunk.count)
                                        }
                                        let aligned = parakeetModel.decodeAlignedTokens(chunk)
                                        return aligned.map { tok in
                                            ASRToken(id: tok.id, piece: tok.text, start: tok.start, end: tok.end)
                                        }
                                    }
                                    MLX.Stream.gpu.synchronize()
                                    let windowWords = try PipelineLogic.assembleWindow(
                                        tokens,
                                        start: start,
                                        end: end
                                    )
                                    donorWindows.append(PipelineLogic.RecognizedWindow(
                                        start: start,
                                        end: end,
                                        isLast: range.upperBound == channels[i].frameCount,
                                        words: windowWords
                                    ))
                                }
                                onProgress?(PipelineProgressEvent(stage: .parakeet, channel: channels[i].id.rawValue, completed: j + 1, total: grid.count))
                            }
                            let donorWords = PipelineLogic.stitchWindows(donorWindows)
                            station(.correction, channels[i].id.rawValue, .started)
                            let (corrected, journal) = PipelineLogic.cascade(channels[i].gigaamWords, donorWords)
                            channels[i].finalWords = corrected
                            channels[i].suggestions = journal
                            channels[i].correctionStatus = .completed
                            allSuggestions += journal
                            station(.correction, channels[i].id.rawValue, .completed)
                        } catch {
                            try checkCancellation(checkCancel)
                            channels[i].correctionStatus = .failed
                            channels[i].warnings.append(TranscriptDocument.Warning(
                                code: "parakeet_failed",
                                sourceID: channels[i].id,
                                message: "Сбой коррекции Parakeet: \(error.localizedDescription)"
                            ))
                        }
                        if channels[i].correctionStatus == .failed {
                            station(.correction, channels[i].id.rawValue, .failed, channels[i].warnings.filter { $0.code.hasPrefix("parakeet_") }.map(\.message).joined(separator: "\n"))
                        }
                    }
                } catch {
                    try checkCancellation(checkCancel)
                    for i in channels.indices {
                        channels[i].correctionStatus = .failed
                        channels[i].warnings.append(TranscriptDocument.Warning(
                            code: "parakeet_load_failed",
                            sourceID: channels[i].id,
                            message: "Не удалось загрузить Parakeet: \(error.localizedDescription)"
                        ))
                    }
                }
                for channel in channels where channel.correctionStatus == .failed {
                    station(.correction, channel.id.rawValue, .failed, channel.warnings.filter { $0.code.hasPrefix("parakeet_") }.map(\.message).joined(separator: "\n"))
                }
                MLX.Stream.gpu.synchronize()
                Memory.clearCache()
            } else {
                for channel in channels { station(.parakeet, channel.id.rawValue, .skipped, "Модель Parakeet недоступна.") }
            }
        }

        // ----------------------------------------------------
        // Stage 4: Audio Mixing
        // ----------------------------------------------------
        station(.mix, nil, .started)
        let stagingMixURL = aecTempDir.appendingPathComponent("mix.m4a")
        var finalMixURL: URL? = nil
        var playback: TranscriptDocument.Playback

        do {
            try AudioMixer.prepareMix(host: recognitionHostURL, remote: remoteURL, destination: stagingMixURL)
            finalMixURL = stagingMixURL
            playback = TranscriptDocument.Playback(
                status: .ready,
                mixPath: "raw/transcripts/\(resultID)/mix.m4a"
            )
        } catch {
            playback = TranscriptDocument.Playback(
                status: .unavailable,
                mixPath: nil
            )
            let mixWarning = TranscriptDocument.Warning(
                code: "playback_mix_failed",
                sourceID: nil,
                message: "Не удалось создать микс для воспроизведения: \(error.localizedDescription)"
            )
            additionalWarnings.append(mixWarning)
            onProgress?(PipelineProgressEvent(stage: .warning, completed: 0, total: 1, warning: mixWarning.message))
        }

        // ----------------------------------------------------
        // Stage 5: Turns & Document Serialization
        // ----------------------------------------------------
        try checkCancellation(checkCancel)
        onProgress?(PipelineProgressEvent(stage: .merge, completed: 0, total: 1))

        let voiceQuality: VoiceAudioQuality?
        do {
            let qualitySources = try channels.map { channel in
                let intervals = Self.voiceIntervals(channel.intervals, duration: channel.duration)
                let fingerprint = channel.recognitionURL == channel.originalURL
                    ? channel.sha256 : try streamingSHA(channel.recognitionURL)
                return VoiceAudioQuality.Source(
                    id: channel.id, recognitionAudioPath: channel.recognitionRelPath,
                    fingerprint: fingerprint, duration: channel.duration,
                    speech: channel.diarizationStatus == .completed ? intervals.speech : nil,
                    overlap: intervals.overlap
                )
            }
            let original = Dictionary(uniqueKeysWithValues: channels.map { ($0.id, $0.sha256) })
            let producer = "\(pipeline.diarizationModel.rawValue)-intervals-v1"
            voiceQuality = VoiceAudioQuality(resultID: resultID, producer: producer, sources: qualitySources,
                                            recordingFingerprint: VoiceAudioQuality.recordingFingerprint(originalFingerprints: original))
        } catch {
            voiceQuality = nil
            let warning = "Не удалось сформировать данные о речи: " + error.localizedDescription
            additionalWarnings.append(.init(code: "voice_quality_warning", sourceID: nil, message: warning))
            onProgress?(PipelineProgressEvent(stage: .warning, completed: 0, total: 1, warning: warning))
        }

        let document = try Self.assembleDocument(
            channels: channels,
            resultID: resultID,
            aec: TranscriptDocument.AEC(requested: echoCancellationMode != .off,
                                        outcome: aecOutcome, mode: echoCancellationMode),
            playback: playback,
            additionalWarnings: additionalWarnings,
            diarizationModel: pipeline.diarizationModel
        )

        var journalData: Data? = nil
        if !allSuggestions.isEmpty {
            journalData = try? JSONEncoder().encode(allSuggestions)
        }

        onProgress?(PipelineProgressEvent(stage: .merge, completed: 1, total: 1))

        finished = true
        return PipelineResult(
            document: document,
            suggestions: allSuggestions,
            hostAudioURL: hostURL,
            remoteAudioURL: remoteURL,
            audioMixURL: finalMixURL,
            aecAudioURL: aecAudioURL,
            correctionJournalData: journalData,
            voiceQuality: voiceQuality,
            stagingDirectory: aecTempDir
        )
    }

    typealias SourceDiarizer = (ChannelAudio) throws -> (intervals: [DiarizationInterval], voiceCount: Int)

    func runDiarization(
        _ channels: inout [ChannelAudio],
        checkCancel: @escaping @Sendable () throws -> Void,
        onProgress: (@Sendable (PipelineProgressEvent) -> Void)?
    ) throws {
        if pipeline.diarizationModel == .ediar {
            try runEDIAR(&channels, checkCancel: checkCancel, onProgress: onProgress)
            return
        }
        // Release the diarizer and its inference buffers before creating ASR.
        try autoreleasepool {
            try diarizeSources(&channels, checkCancel: checkCancel, onProgress: onProgress) {
                try makeNemotronDiarizer()
            }
        }
        MLX.Stream.gpu.synchronize()
        Memory.clearCache()
    }

    private func makeNemotronDiarizer() throws -> SourceDiarizer? {
        let directory = modelPath(ModelAssets.nemotronSpec.name)
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        let model = try Nemotron3Diarizer.fromMLXDirectory(directory)
        return { channel in
            model.resetState()
            let samples = try self.loadAudioChunk(url: channel.recognitionURL, range: 0..<channel.frameCount)
            let result = try model.diarize(
                audio: samples, sampleRate: 16000,
                config: DiarizationConfig(onset: 0.5, offset: 0.5, minSpeechDuration: 0, minSilenceDuration: 0),
                coreEncoderFrames: 340, rightContextEncoderFrames: 40
            )
            return (result.segments.map {
                DiarizationInterval(start: Double($0.startTime), end: Double($0.endTime), speaker: $0.speakerId)
            }, result.numSpeakers)
        }
    }

    func diarizeSources(
        _ channels: inout [ChannelAudio],
        checkCancel: () throws -> Void,
        onProgress: (@Sendable (PipelineProgressEvent) -> Void)?,
        makeDiarizer: () throws -> SourceDiarizer?
    ) throws {
        try checkCancel()
        if let first = channels.first { startDiarization(first, onProgress: onProgress) }
        let load = Result { try makeDiarizer() }

        for index in channels.indices {
            try checkCancel()
            var channel = channels[index]
            if index != channels.startIndex { startDiarization(channel, onProgress: onProgress) }
            switch load {
            case .failure(let error):
                channel.diarizationStatus = .failed
                channel.warnings.append(.init(code: "diarization_load_failed", sourceID: channel.id,
                    message: "Не удалось загрузить модель диаризации: \(error.localizedDescription)"))
            case .success(nil):
                break
            case .success(let diarize?):
                let input = channel
                try applyDiarization(to: &channel, checkCancel: checkCancel) { try diarize(input) }
            }
            finishDiarization(&channel, onProgress: onProgress)
            channels[index] = channel
        }
    }

    private func startDiarization(
        _ channel: ChannelAudio, onProgress: (@Sendable (PipelineProgressEvent) -> Void)?
    ) {
        onProgress?(PipelineProgressEvent(stage: .diarization, channel: channel.id.rawValue,
                                          completed: 0, total: 0, state: .started))
    }

    private func applyDiarization(
        to channel: inout ChannelAudio, checkCancel: () throws -> Void,
        run: () throws -> (intervals: [DiarizationInterval], voiceCount: Int)
    ) throws {
        let model = pipeline.diarizationModel
        do {
            let (intervals, count) = try run()
            try checkCancel()
            if intervals.isEmpty && model == .nemotron {
                channel.diarizationStatus = .failed
                channel.warnings.append(.init(code: "diarization_no_speech", sourceID: channel.id,
                    message: "Nemotron не обнаружил речи в дорожке \(channel.id.rawValue)"))
            } else {
                channel.intervals = intervals
                channel.detectedVoiceCount = count
                channel.diarizationStatus = .completed
                if let limit = model.speakerLimit, count >= limit {
                    channel.warnings.append(.init(code: "diarization_voice_limit", sourceID: channel.id,
                        message: "Достигнут предел \(limit) голосов для дорожки \(channel.id.rawValue)"))
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try checkCancel()
            channel.diarizationStatus = .failed
            channel.warnings.append(.init(code: "diarization_failed", sourceID: channel.id,
                message: "Сбой диаризации \(model.title): \(error.localizedDescription)"))
        }
    }

    private func finishDiarization(
        _ channel: inout ChannelAudio, onProgress: (@Sendable (PipelineProgressEvent) -> Void)?
    ) {
        let model = pipeline.diarizationModel
        channel.windowMask = PipelineLogic.speechMask(channel.frameCount, channel.intervals, status: channel.diarizationStatus)
        var reasons = channel.warnings.map(\.message)
        if channel.diarizationStatus == .disabled { reasons.append("Модель \(model.title) недоступна.") }
        if channel.diarizationStatus != .completed || (channel.intervals.isEmpty && model == .nemotron) {
            reasons.append("Нет интервалов речи \(model.title); распознаются все окна.")
        }
        let state: TranscriptionProgress.State = switch channel.diarizationStatus {
        case .completed: .completed
        case .failed: .failed
        case .disabled: .skipped
        }
        onProgress?(PipelineProgressEvent(stage: .diarization, channel: channel.id.rawValue, completed: 0, total: 0,
                                          warning: reasons.isEmpty ? nil : reasons.joined(separator: "\n"), state: state))
    }

    private var voiceWeightsURL: URL {
        modelPath(ModelAssets.voiceSpec.name).appendingPathComponent("model.safetensors")
    }

    typealias EDIARPosteriors = (values: [Float], partialFramePeak: Float)

    private func runEDIAR(
        _ channels: inout [ChannelAudio], checkCancel: @escaping @Sendable () throws -> Void,
        onProgress: (@Sendable (PipelineProgressEvent) -> Void)?
    ) throws {
        let priorCacheLimit = Memory.cacheLimit
        Memory.cacheLimit = min(priorCacheLimit, 128 * 1024 * 1024)
        func releaseBuffers() {
            MLX.Stream.gpu.synchronize()
            Memory.clearCache()
        }
        defer { Memory.cacheLimit = priorCacheLimit }
        try runEDIARSources(&channels, checkCancel: checkCancel, onProgress: onProgress, betweenModels: releaseBuffers) {
            let model = try Nemotron3Diarizer.fromMLXDirectory(modelPath(ModelAssets.nemotronSpec.name))
            return { channel in
                let samples = try self.loadAudioChunk(url: channel.recognitionURL, range: 0..<channel.frameCount)
                return try model.corePosteriors80ms(audio: samples, sampleRate: 16_000, checkCancel: checkCancel)
            }
        } makeEmbeddings: {
            let model = try WeSpeakerNetwork.load(weights: voiceWeightsURL)
            let frontend = MelFeatureExtractor(maskDigitalSilence: true)
            return { _, samples in
                let mel = frontend.extract(samples)
                guard mel.dim(0) > 0 else { return [Float](repeating: 0, count: 256) }
                return model(mel.reshaped(1, mel.dim(0), 80, 1))[0].asArray(Float.self)
            }
        }
    }

    func runEDIARSources(
        _ channels: inout [ChannelAudio], checkCancel: () throws -> Void,
        onProgress: (@Sendable (PipelineProgressEvent) -> Void)?,
        betweenModels: () -> Void,
        makePosteriors: () throws -> (ChannelAudio) throws -> EDIARPosteriors,
        makeEmbeddings: () throws -> (ChannelAudio, [Float]) throws -> [Float]
    ) throws {
        func load<T>(_ name: String, _ model: () throws -> T) throws -> T {
            try checkCancel()
            do { return try model() }
            catch is CancellationError { throw CancellationError() }
            catch {
                try checkCancel()
                throw PipelineError("Nemotron + WeSpeaker · \(name): \(error.localizedDescription)")
            }
        }
        // These models run serially. Emit the active source in both passes, with
        // terminal source events only after clustering and the gate are ready.
        if let first = channels.first { startDiarization(first, onProgress: onProgress) }
        func collectPosteriors() throws -> [Result<EDIARPosteriors, Error>] {
            defer { betweenModels() }
            return try autoreleasepool {
                let infer = try load("Nemotron", makePosteriors)
                return try channels.enumerated().map { index, channel in
                    try checkCancel()
                    if index > 0 { startDiarization(channel, onProgress: onProgress) }
                    let result = Result { try autoreleasepool { try infer(channel) } }
                    if case .failure(is CancellationError) = result { throw CancellationError() }
                    try checkCancel()
                    return result
                }
            }
        }
        let posteriors = try collectPosteriors()

        defer { betweenModels() }
        try autoreleasepool {
            let infer = try load("WeSpeaker", makeEmbeddings)
            for index in channels.indices {
                try checkCancel()
                var channel = channels[index]
                startDiarization(channel, onProgress: onProgress)
                let input = channel
                try applyDiarization(to: &channel, checkCancel: checkCancel) {
                    let probabilities = try posteriors[index].get()
                    let intervals = try TurnClustering.fit(
                        probabilities: probabilities.values, partialFramePeak: probabilities.partialFramePeak,
                        duration: input.duration, url: input.recognitionURL, checkCancel: checkCancel
                    ) { samples in
                        try autoreleasepool { try infer(input, samples) }
                    }
                    return (intervals, Set(intervals.map(\.speaker)).count)
                }
                finishDiarization(&channel, onProgress: onProgress)
                channels[index] = channel
            }
        }
    }

    static func voiceIntervals(
        _ intervals: [DiarizationInterval], duration: Double
    ) -> (speech: [VoiceAudioInterval], overlap: [VoiceAudioInterval]) {
        let points = intervals.flatMap { interval -> [(time: Double, speaker: Int, delta: Int)] in
            let start = max(0, interval.start)
            let end = min(duration, interval.end)
            guard interval.start.isFinite, interval.end.isFinite, end > start else { return [] }
            return [(start, interval.speaker, 1), (end, interval.speaker, -1)]
        }.sorted { $0.time < $1.time }
        var speech: [VoiceAudioInterval] = []
        var overlap: [VoiceAudioInterval] = []
        var active: [Int: Int] = [:]
        var previous = 0.0
        func append(_ list: inout [VoiceAudioInterval], end: Double) {
            let start = list.last?.end == previous ? list.removeLast().start : previous
            list.append(.init(start: start, end: end))
        }
        for point in points {
            if point.time > previous {
                if !active.isEmpty { append(&speech, end: point.time) }
                if active.count > 1 { append(&overlap, end: point.time) }
            }
            active[point.speaker, default: 0] += point.delta
            if active[point.speaker] == 0 { active.removeValue(forKey: point.speaker) }
            previous = point.time
        }
        return (speech, overlap)
    }

    static func assembleDocument(
        channels: [ChannelAudio],
        resultID: String,
        aec: TranscriptDocument.AEC,
        playback: TranscriptDocument.Playback,
        additionalWarnings: [TranscriptDocument.Warning],
        diarizationModel: DiarizationModel = .nemotron
    ) throws -> TranscriptDocument {
        var docSources: [TranscriptDocument.Source] = []
        var docSpeakers: [TranscriptDocument.Speaker] = []
        var docWords: [TranscriptDocument.Word] = []
        var docBaselineWords: [TranscriptDocument.Word] = []

        func registeredSpeakers(_ channel: ChannelAudio) -> [Int] {
            let baseline = channel.correctionStatus == .completed ? channel.gigaamWords : []
            return Array(Set((channel.finalWords + baseline).map { $0.speaker ?? 1 } + [1])).sorted()
        }
        let hostMaxSpeaker = channels.first(where: { $0.id == .host })
            .map { registeredSpeakers($0).max() ?? 1 } ?? 1

        for channel in channels {
            docSources.append(TranscriptDocument.Source(
                id: channel.id,
                originalAudioPath: channel.originalRelPath,
                recognitionAudioPath: channel.recognitionRelPath,
                diarizationStatus: channel.diarizationStatus,
                detectedVoiceCount: channel.detectedVoiceCount,
                correctionStatus: channel.correctionStatus
            ))

            let distinctSpeakers = registeredSpeakers(channel)
            for spkLocal in distinctSpeakers {
                let spkID = "spk_\(channel.id == .host ? "h" : "r")\(spkLocal)"
                let displayNumber = spkLocal + (channel.id == .host ? 0 : hostMaxSpeaker)
                docSpeakers.append(TranscriptDocument.Speaker(
                    id: spkID,
                    sourceID: channel.id,
                    localID: spkLocal,
                    displayNumber: displayNumber
                ))
            }
        }

        // Build docWords and docBaselineWords
        for channel in channels {
            let channelPrefix = channel.id == .host ? "h" : "r"

            for (idx, w) in channel.finalWords.enumerated() {
                let spkLocal = w.speaker ?? 1
                let spkID = "spk_\(channelPrefix)\(spkLocal)"
                let wordID = "w_\(channelPrefix)_\(idx + 1)"
                docWords.append(TranscriptDocument.Word(
                    id: wordID,
                    speakerID: spkID,
                    start: w.start,
                    end: w.end,
                    text: w.text
                ))
            }

            for (idx, bw) in channel.gigaamWords.enumerated() {
                let spkLocal = bw.speaker ?? 1
                let spkID = "spk_\(channelPrefix)\(spkLocal)"
                let baselineWordID = "bw_\(channelPrefix)_\(idx + 1)"
                docBaselineWords.append(TranscriptDocument.Word(
                    id: baselineWordID,
                    speakerID: spkID,
                    start: bw.start,
                    end: bw.end,
                    text: bw.text
                ))
            }
        }

        // If correctionStatus is NOT completed, ensure baselineWords match words
        for channel in channels where channel.correctionStatus != .completed {
            let channelPrefix = channel.id == .host ? "h" : "r"
            let finalWordsForChannel = docWords.filter { $0.id.hasPrefix("w_\(channelPrefix)_") }
            docBaselineWords.removeAll { $0.id.hasPrefix("bw_\(channelPrefix)_") }
            for (idx, fw) in finalWordsForChannel.enumerated() {
                docBaselineWords.append(TranscriptDocument.Word(
                    id: "bw_\(channelPrefix)_\(idx + 1)",
                    speakerID: fw.speakerID,
                    start: fw.start,
                    end: fw.end,
                    text: fw.text
                ))
            }
        }

        let sourceBySpeaker = Dictionary(uniqueKeysWithValues: docSpeakers.map { ($0.id, $0.sourceID) })
        let groups = TranscriptParagraphs.groupWordIndices(docWords, sourceBySpeaker: sourceBySpeaker)
        let docTurns = groups.enumerated().map { index, group in
            let words = group.map { docWords[$0] }
            return TranscriptDocument.Turn(
                id: "turn_\(index + 1)", speakerID: words[0].speakerID,
                start: words[0].start, end: words.map(\.end).max()!,
                wordIDs: words.map(\.id)
            )
        }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        let createdAtStr = isoFormatter.string(from: Date())

        let allWarnings = channels.flatMap(\.warnings) + additionalWarnings

        return try TranscriptDocument(
            schemaVersion: 1,
            resultID: resultID,
            createdAt: createdAtStr,
            diarizationModel: diarizationModel,
            sources: docSources,
            speakers: docSpeakers,
            words: docWords,
            turns: docTurns,
            baselineWords: docBaselineWords,
            aec: aec,
            playback: playback,
            warnings: allWarnings
        )

    }
}
