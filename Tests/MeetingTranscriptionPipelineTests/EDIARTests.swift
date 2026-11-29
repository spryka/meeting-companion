import Foundation
import MeetingCompanionCore
import MLX
import Synchronization
import Testing
@testable import MeetingTranscriptionPipeline

@Suite struct EDIARTests {
    private func features() -> (e: [Float], p: [Float]) {
        var e = [Float](repeating: 0, count: 620 * 256)
        var p = [Float](repeating: 0, count: 620 * 8)
        for voice in 0..<9 {
            let start = voice * 64 + 5
            for frame in start..<(start + 50) {
                e[frame * 256 + voice] = 1
                p[frame * 8 + max(0, voice - 1)] = 0.9
            }
        }
        for frame in 41..<46 { p[frame * 8 + 2] = 0.9 }
        return (e, p)
    }

    @Test func saturatedSlotsSplitIntoNineVoicesAndRetainOverlap() throws {
        let (e, p) = features()
        let segments = try EDIARClustering.fit(embeddings: e, probabilities: p, checkCancel: {})
        #expect(Set(segments.map(\.speaker)).count == 9)
        for time in [1.0, 6.0] {
            #expect(segments.count { $0.start <= time && $0.end > time } == 1)
        }
        let first = segments.first { $0.start <= 1 && $0.end > 1 }
        let second = segments.first { $0.start <= 6 && $0.end > 6 }
        #expect(first?.speaker != second?.speaker)
        #expect(segments.count { $0.start <= 3.4 && $0.end > 3.4 } == 2)
    }

    @Test(arguments: [(minor: 30, similarity: 0.0), (minor: 100, similarity: 0.57)])
    func keepsSmallOrSimilarSubgroupInSaturatedSlot(_ sample: (minor: Int, similarity: Double)) throws {
        // Slot zero contains 300 frames. Each other slot contains one distinct voice.
        let frameCount = 300 + 7 * 40
        var vectors = [Float](repeating: 0, count: frameCount * 256)
        var probabilities = [Float](repeating: 0, count: frameCount * 8)
        for frame in 0..<frameCount {
            let slot = frame < 300 ? 0 : 1 + (frame - 300) / 40
            probabilities[frame * 8 + slot] = 0.9
            vectors[frame * 256 + slot] = 1
            if (300 - sample.minor..<300).contains(frame) {
                vectors[frame * 256] = Float(sample.similarity)
                vectors[frame * 256 + 8] = Float(sqrt(1 - sample.similarity * sample.similarity))
            }
        }
        let intervals = try EDIARClustering.fit(embeddings: vectors, probabilities: probabilities, checkCancel: {})
        #expect(Set(intervals.map(\.speaker)).count == 8)
    }

    @Test func silentAndShortSpeechHaveDifferentOutcomes() throws {
        let silence = [Float](repeating: 0, count: 8)
        let speech: [Float] = [0.9, 0, 0, 0, 0, 0, 0, 0]
        let vector = [Float(1)] + [Float](repeating: 0, count: 255)
        #expect(try EDIARClustering.fit(embeddings: [], probabilities: silence, checkCancel: {}).isEmpty)
        #expect(throws: PipelineError.self) {
            try EDIARClustering.fit(embeddings: [], probabilities: speech, checkCancel: {})
        }
        #expect(try EDIARClustering.fit(embeddings: vector, probabilities: speech, checkCancel: {}) ==
            [DiarizationInterval(start: 0, end: 0.08, speaker: 0)])
    }

    @Test func weakUncorrelatedRescueFramesDoNotMarkSilenceAsFailure() throws {
        var vectors = [Float](repeating: 0, count: 4 * 256)
        var probabilities = [Float](repeating: 0, count: 4 * 8)
        for i in 0..<4 {
            vectors[i * 256 + i] = 1
            probabilities[i * 8] = 0.45
        }
        #expect(try EDIARClustering.fit(embeddings: vectors, probabilities: probabilities,
                                      partialFramePeak: 0.45, checkCancel: {}).isEmpty)
        #expect(throws: PipelineError.self) {
            try EDIARClustering.fit(embeddings: [], probabilities: [], partialFramePeak: .nan, checkCancel: {})
        }
    }

    @Test func activePartialFrameWithoutEmbeddingsFailsLocally() {
        #expect(throws: PipelineError.self) {
            try EDIARClustering.fit(embeddings: [], probabilities: [], partialFramePeak: 0.9, checkCancel: {})
        }
    }

    @Test func joinsOnlyOneFrameGapsAtAnyTimeOffset() {
        for offset in [0, 4, 137] {
            let leading = Array(repeating: [Int](), count: offset)
            #expect(EDIARClustering.intervals(from: leading + [[0], [], [0]]).count == 1)
            #expect(EDIARClustering.intervals(from: leading + [[0], [], [], [0]]).count == 2)
            #expect(EDIARClustering.intervals(from: leading + [[0], [], [], [], [0]]).count == 2)
        }
    }

    @Test func cancellationPropagatesThroughSaturatedTraining() {
        let (e, p) = features()
        var checks = 0
        #expect(throws: CancellationError.self) {
            try EDIARClustering.fit(embeddings: e, probabilities: p) {
                checks += 1
                if checks == 5 { throw CancellationError() }
            }
        }
        #expect(checks == 5)
    }

    private func channel(_ id: TranscriptDocument.SourceID) -> PipelineRunner.ChannelAudio {
        let path = "raw/meeting.\(id.rawValue)_record.wav"
        let url = URL(fileURLWithPath: "/unused/" + path)
        return .init(id: id, originalURL: url, recognitionURL: url, originalRelPath: path, recognitionRelPath: path,
                     sha256: "synthetic", frameCount: 50 * 16_000, duration: 50)
    }

    @Test(arguments: [false, true])
    func sourceFailureLeavesOtherSourcesAndGateIntact(failsInNemotron: Bool) throws {
        let runner = PipelineRunner(modelRoot: URL(fileURLWithPath: "/unused"), pipeline: .multilingualV2RuEnEDIAR)
        var channels = [channel(.host), channel(.remote)]
        let events = Mutex([PipelineProgressEvent]())
        var phases: [String] = []
        try runner.runEDIARSources(&channels, checkCancel: {}, onProgress: { event in
            events.withLock { $0.append(event) }
        }, betweenModels: { phases.append("release") }) {
            phases.append("Nemotron")
            return { channel in
                if channel.id == .host && failsInNemotron { throw PipelineError("source failure") }
                return ([0.9, 0, 0, 0, 0, 0, 0, 0], 0)
            }
        } makeEmbeddings: {
            phases.append("WeSpeaker")
            return { url in
                if url.lastPathComponent.contains(".host_") { throw PipelineError("source failure") }
                return [1] + [Float](repeating: 0, count: 255)
            }
        }
        #expect(phases == ["Nemotron", "release", "WeSpeaker"])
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
            #expect(error.message == "eDIAR · \(component): load error")
        }
        #expect(channels.allSatisfy { $0.diarizationStatus == .disabled })
    }

    @Test func nativeSourcesMatchOnReversedOrder() throws {
        guard let eval = ProcessInfo.processInfo.environment["EDIAR_EVAL_ROOT"] else { return }
        let root = URL(fileURLWithPath: eval, isDirectory: true)
        let metallib = try #require(ProcessInfo.processInfo.environment["EDIAR_EVAL_METALLIB"])
        GPU.metallib = URL(fileURLWithPath: metallib)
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
