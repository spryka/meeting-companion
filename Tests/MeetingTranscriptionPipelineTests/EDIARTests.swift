import Foundation
import MeetingCompanionCore
import MLX
import Synchronization
import Testing
@testable import MeetingTranscriptionPipeline

@Suite struct EDIARTests {
    private func channel(_ id: TranscriptDocument.SourceID) -> PipelineRunner.ChannelAudio {
        let path = "raw/meeting.\(id.rawValue)_record.wav"
        let url = URL(fileURLWithPath: "/unused/" + path)
        return .init(id: id, originalURL: url, recognitionURL: url, originalRelPath: path, recognitionRelPath: path,
                     sha256: "synthetic", frameCount: 50 * 16_000, duration: 50)
    }

    private func channel(_ id: TranscriptDocument.SourceID, root: URL) throws -> PipelineRunner.ChannelAudio {
        let path = "raw/meeting.\(id.rawValue)_record.wav"
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try TurnSegmentationTests.writePCM(url, count: 50 * 16_000) { _ in 0.125 }
        return .init(id: id, originalURL: url, recognitionURL: url, originalRelPath: path, recognitionRelPath: path,
                     sha256: "synthetic", frameCount: 50 * 16_000, duration: 50)
    }

    @Test(arguments: [false, true])
    func sourceFailureLeavesOtherSourcesAndGateIntact(failsInNemotron: Bool) throws {
        let runner = PipelineRunner(modelRoot: URL(fileURLWithPath: "/unused"), pipeline: .multilingualV2RuEnEDIAR)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var channels = try [channel(.host, root: root), channel(.remote, root: root)]
        let events = Mutex([PipelineProgressEvent]())
        var phases: [String] = []
        try runner.runEDIARSources(&channels, checkCancel: {}, onProgress: { event in
            events.withLock { $0.append(event) }
        }, betweenModels: { phases.append("release") }) {
            phases.append("Nemotron")
            return { channel in
                if channel.id == .host && failsInNemotron { throw PipelineError("source failure") }
                return (TurnSegmentationTests.probabilities(10, [(0..<10, 0, 0.9)]), 0)
            }
        } makeEmbeddings: {
            phases.append("WeSpeaker")
            return { channel, samples in
                #expect(samples.count == 12_800)
                if channel.id == .host { throw PipelineError("source failure") }
                return [1] + [Float](repeating: 0, count: 255)
            }
        }
        #expect(phases == ["Nemotron", "release", "WeSpeaker", "release"])
        #expect(channels[0].diarizationStatus == .failed && channels[0].detectedVoiceCount == nil)
        #expect(channels[0].windowMask == [true, true, true])
        #expect(channels[0].warnings.map(\.sourceID) == [.host])
        #expect(channels[1].diarizationStatus == .completed && channels[1].detectedVoiceCount == 1)
        #expect(channels[1].windowMask == [true, false, false])
        let recorded = events.withLock { $0 }
        #expect(recorded.map(\.channel) == ["host", "remote", "host", "host", "remote", "remote"])
        #expect(recorded.map(\.state) == [.started, .started, .started, .failed, .started, .completed])
        #expect(recorded.allSatisfy { $0.total == 0 })
    }

    @Test func shortSpeechUsesNemotronWithoutWeSpeakerInference() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = PipelineRunner(modelRoot: root, pipeline: .multilingualV2RuEnEDIAR)
        var channels = [try channel(.host, root: root)]
        try runner.runEDIARSources(&channels, checkCancel: {}, onProgress: nil, betweenModels: {}) {
            return { _ in ([0.9, 0, 0, 0, 0, 0, 0, 0], 0) }
        } makeEmbeddings: {
            return { _, _ in
                Issue.record("Short speech reached WeSpeaker inference")
                return []
            }
        }
        #expect(channels[0].diarizationStatus == .completed)
        #expect(channels[0].detectedVoiceCount == 1)
        #expect(channels[0].intervals == [.init(start: 0, end: 0.08, speaker: 0)])
        #expect(channels[0].windowMask == [true, false, false])
    }

    @Test func sourceOutcomesDriveCountsWarningsAndWindowGate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = PipelineRunner(modelRoot: root, pipeline: .multilingualV2RuEnEDIAR)
        let input = try channel(.host, root: root)
        let silence = [Float](repeating: 0, count: 8)
        let active = TurnSegmentationTests.probabilities(2, [(1..<2, 0, 0.9)])
        let overflow = TurnSegmentationTests.probabilities(10, [(0..<10, 0, 0.4), (0..<10, 1, 0.2)])
        let cases: [(values: [Float], peak: Float, maxTime: Double, count: Int?)] = [
            ([], 0.4, 50, 0), ([], Float(0.4).nextUp, 50, nil),
            (silence, 0.55, 50, 0), (silence, Float(0.55).nextUp, 50, nil),
            ([0.9], 0, 50, nil), ([.nan] + Array(silence.dropLast()), 0, 50, nil),
            (active, 0, 0.04, nil), (active, 0, 50, 1), (overflow, 0, 50, 1),
        ]
        for item in cases {
            var channels = [PipelineRunner.ChannelAudio(
                id: input.id, originalURL: input.originalURL, recognitionURL: input.recognitionURL,
                originalRelPath: input.originalRelPath, recognitionRelPath: input.recognitionRelPath,
                sha256: input.sha256, frameCount: input.frameCount, duration: item.maxTime
            )]
            try runner.runEDIARSources(&channels, checkCancel: {}, onProgress: nil, betweenModels: {}) {
                { _ in (item.values, item.peak) }
            } makeEmbeddings: {
                { _, _ in [Float](repeating: 0, count: 256) }
            }
            let channel = try #require(channels.first)
            #expect(channel.detectedVoiceCount == item.count)
            #expect(channel.diarizationStatus == (item.count == nil ? .failed : .completed))
            #expect(channel.warnings.map(\.sourceID) == (item.count == nil ? [.host] : []))
            #expect(channel.windowMask == (item.count == 1 ? [true, false, false] : [true, true, true]))
        }
    }

    @Test(arguments: [false, true])
    func cancellationEscapesBothInferencePhases(failsInNemotron: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = PipelineRunner(modelRoot: root, pipeline: .multilingualV2RuEnEDIAR)
        let input = try channel(.host, root: root)
        var channels = [input]
        var phases: [String] = []
        #expect(throws: CancellationError.self) {
            try runner.runEDIARSources(&channels, checkCancel: {}, onProgress: nil, betweenModels: { phases.append("release") }) {
                phases.append("Nemotron")
                return { _ in
                    if failsInNemotron { throw CancellationError() }
                    return (TurnSegmentationTests.probabilities(10, [(0..<10, 0, 0.9)]), 0)
                }
            } makeEmbeddings: {
                phases.append("WeSpeaker")
                return { _, _ in throw CancellationError() }
            }
        }
        let expected = ["Nemotron", "release"] + (failsInNemotron ? [] : ["WeSpeaker", "release"])
        #expect(phases == expected)
        #expect(channels[0].diarizationStatus == .disabled)
    }

    @Test func voiceEmbeddingSpaceStaysCompatible() {
        let expected = "wespeaker-resnet34lm/f56204883f2de969f584af7893e5373575556b422190c14c206a5fd94f3d7fe6/speech-swift-cmn1-mlx-metal/l2-256-v1"
        #expect(VoiceEmbeddingProtocol.embeddingSpaceID == expected)
    }

    @Test(arguments: ["Nemotron", "WeSpeaker"])
    func mandatoryModelLoadFailsBeforeSourceResults(component: String) throws {
        let runner = PipelineRunner(modelRoot: URL(fileURLWithPath: "/unused"), pipeline: .multilingualV2RuEnEDIAR)
        var channels = [channel(.host), channel(.remote)]
        do {
            try runner.runEDIARSources(&channels, checkCancel: {}, onProgress: nil, betweenModels: {}) {
                if component == "Nemotron" { throw PipelineError("load error") }
                return { _ in ([], 0) }
            } makeEmbeddings: {
                throw PipelineError("load error")
            }
            Issue.record("Expected a mandatory model load to fail")
        } catch let error as PipelineError {
            #expect(error.message == "Nemotron + WeSpeaker · \(component): load error")
        }
        #expect(channels.allSatisfy { $0.diarizationStatus == .disabled })
    }

    @Test func nativeSourcesMatchOnReversedOrder() throws {
        guard let eval = ProcessInfo.processInfo.environment["EDIAR_EVAL_ROOT"] else { return }
        let root = URL(fileURLWithPath: eval, isDirectory: true)
        try TurnMelTests.configureMetal.get()
        let cacheLimit = Memory.cacheLimit
        let runner = PipelineRunner(modelRoot: root.appendingPathComponent("models"), pipeline: .multilingualV2RuEnEDIAR)
        for fixture in ["agents", "final"] {
            let input = try [TranscriptDocument.SourceID.host, .remote].map { id -> PipelineRunner.ChannelAudio in
                let path = "raw/\(fixture).\(id.rawValue)_record.wav"
                let url = root.appendingPathComponent("fixtures/\(fixture)/" + path)
                let count = try PCMReader(url, block: 1).count
                return .init(id: id, originalURL: url, recognitionURL: url, originalRelPath: path,
                             recognitionRelPath: path, sha256: "eval", frameCount: count, duration: Double(count) / 16000)
            }
            var forward = input
            try runner.runDiarization(&forward, checkCancel: {}, onProgress: nil)
            var reverse = Array(input.reversed())
            try runner.runDiarization(&reverse, checkCancel: {}, onProgress: nil)
            #expect(Memory.cacheLimit == cacheLimit)
            for (first, second) in zip(forward, reverse.reversed()) {
                #expect(first.id == second.id)
                #expect(first.diarizationStatus == .completed && second.diarizationStatus == .completed)
                #expect(first.intervals == second.intervals)
                #expect(first.windowMask == second.windowMask)
            }
            let report = forward.map { channel in
                ["id": channel.id.rawValue, "status": channel.diarizationStatus.rawValue,
                 "mask": channel.windowMask, "intervals": channel.intervals.map {
                     ["start": $0.start, "end": $0.end, "speaker": $0.speaker] as [String: Any]
                 }] as [String: Any]
            }
            try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
                .write(to: root.appendingPathComponent("\(fixture)-stage.json"))
        }
    }

}
