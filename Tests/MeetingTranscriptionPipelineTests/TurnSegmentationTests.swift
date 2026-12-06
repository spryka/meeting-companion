import AVFoundation
import Foundation
import Testing
@testable import MeetingTranscriptionPipeline

@Suite struct TurnSegmentationTests {
    static func probabilities(_ count: Int, _ runs: [(Range<Int>, Int, Float)]) -> [Float] {
        var result = [Float](repeating: 0, count: count * 8)
        for (frames, slot, value) in runs {
            for frame in frames { result[frame * 8 + slot] = value }
        }
        return result
    }

    static func writePCM(_ url: URL, count: Int, sample: (Int) -> Float) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16
        ])
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        let samples = try #require(buffer.floatChannelData?[0])
        for i in 0..<count { samples[i] = sample(i) }
        try file.write(from: buffer)
    }

    @Test(arguments: [Float(0), 0.4])
    func fourFrameGapRequiresEverySlotToBeInactive(_ gap: Float) throws {
        let p = Self.probabilities(30, [(0..<10, 7, 0.9), (10..<14, 7, gap), (14..<30, 7, 0.9)])
        let result = try TurnSegmentation(probabilities: p, checkCancel: {})
        #expect(result.physical.map(\.frames) == (gap == 0 ? [0..<30] : [0..<10, 14..<30]))
        #expect(result.physical.allSatisfy { $0.slot == 7 })
        #expect(result.windows.map(\.frames) == [0..<10, 14..<30])
    }

    @Test func tiesToEvenAndTruncatedEdges() throws {
        let p = Self.probabilities(350, [(0..<220, 0, 0.9), (223..<350, 1, 0.9)])
        let result = try TurnSegmentation(probabilities: p, checkCancel: {})
        #expect(result.windows.map(\.frames) == [0..<110, 110..<220, 223..<286, 286..<350])
    }

    @Test func float32OverflowAndBlockedGap() throws {
        let runs: [(Range<Int>, Int, Float)] = [
            (0..<10, 0, 0.4999), (0..<10, 1, 0.051), (10..<11, 0, 0.5),
            (11..<21, 0, 0.4999), (11..<21, 1, 0.051),
            (25..<30, 0, 0.4999), (25..<30, 1, 0.051),
        ]
        let p = Self.probabilities(30, runs)
        let result = try TurnSegmentation(probabilities: p, checkCancel: {})
        #expect(result.activeSlots == 1)
        #expect(result.overflow == [0..<10, 11..<30])
        let half = try TurnSegmentation(probabilities: p.map { Float(Float16($0)) }, checkCancel: {})
        #expect(half.overflow.isEmpty)
    }

    @Test func audioSliceSeeksClampsAndChecksMinimumAndRMSCancellation() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try Self.writePCM(url, count: 260 * 1280 + 17) { $0 < 20 * 1280 ? 0.125 : 0.25 }
        let audio = try TurnAudio(url)
        #expect(try audio.loadAudioChunk(250..<261) == [Float](repeating: 0.25, count: 10 * 1280 + 17))
        #expect(try audio.loadAudioChunk(0..<10) == [Float](repeating: 0.125, count: 10 * 1280))
        #expect(try audio.loadAudioChunk(251..<261).isEmpty)
        #expect(try audio.loadAudioChunk(270..<285).isEmpty)
        var checks = 0
        #expect(throws: CancellationError.self) {
            try audio.rms(0..<261) {
                checks += 1
                if checks == 2 { throw CancellationError() }
            }
        }
        #expect(checks == 2)
        #expect(audio.reader.maxReadFrames == 83_200)
        #expect(abs(try audio.rms(0..<10, checkCancel: {}) - 0.125) < 1e-10)
    }

    @Test func adaptiveFloorRejectsSpikeAndKeepsQuietMicrophone() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let runs: [(Range<Int>, Int, Float)] = [(0..<25, 0, 0.9), (30..<55, 1, 0.9),
            (60..<85, 0, 0.3), (60..<85, 1, 0.3)]
        let result = try TurnSegmentation(probabilities: Self.probabilities(85, runs), checkCancel: {})
        for loud in [true, false] {
            try Self.writePCM(url, count: 85 * 1280) {
                $0 < 25 * 1280 ? (loud ? 0.1 : 0.0044) : $0 < 60 * 1280 ? (loud ? 0.00063 : 0.0018) : 0.002
            }
            let prepared = try result.prepare(audio: TurnAudio(url), checkCancel: {})
            #expect(prepared.turns.map(\.slot) == [0, 1, 8])
            #expect(prepared.windows.map(\.turn) == (loud ? [0, 2] : [0, 1, 2]))
        }
        #expect(TurnSegmentation.rmsFloor([]) == 0.001)
        #expect(abs(TurnSegmentation.rmsFloor([0.01, 0.02]) - 0.00038) < 1e-12)
        #expect(TurnSegmentation.rmsFloor([0.002]) == 1e-4)
    }
}

extension TurnSegmentationTests {
    @Test func numpyLinspaceRoundsDownAtIntegerBoundary() throws {
        let p = Self.probabilities(2484, [(0..<2484, 0, 0.9)])
        let turns = try TurnSegmentation(probabilities: p, checkCancel: {})
        let expected = try JSONDecoder().decode([[Int]].self, from: TurnMelTests.fixture("linspace"))
        #expect(turns.windows.map { [$0.frames.lowerBound, $0.frames.upperBound] } == expected)
    }

    @Test func overflowAdmitsPCMThatRoundsToRMSFloorBeforeSquareRoot() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let samples: [Float] = [3707, 45, 4, 2, 1]
        try Self.writePCM(url, count: 10 * 1280) { $0 < samples.count ? samples[$0] / 32768 : 0 }
        let probabilities = Self.probabilities(10, [(0..<10, 0, 0.4), (0..<10, 1, 0.2)])
        let intervals = try TurnClustering.fit(probabilities: probabilities, partialFramePeak: 0, duration: 0.8,
                                              url: url, checkCancel: {}, embed: { _ in TurnClusteringTests.axis(0) })
        #expect(intervals == [.init(start: 0, end: 0.8, speaker: 0)])
    }
}

extension TurnSegmentationTests {
    @Test func overflowRejectsPCMWhenPairwiseFloat32SumFallsBelowFloor() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let samples: [Float] = [5242, 3, 96, 1]
        try Self.writePCM(url, count: 20 * 1280) { $0 < samples.count ? samples[$0] / 32768 : 0 }
        let probabilities = Self.probabilities(20, [(0..<20, 0, 0.4), (0..<20, 1, 0.2)])
        let intervals = try TurnClustering.fit(probabilities: probabilities, partialFramePeak: 0, duration: 1.6,
                                              url: url, checkCancel: {}, embed: { _ in TurnClusteringTests.axis(0) })
        #expect(intervals.isEmpty)
    }
}

extension TurnSegmentationTests {
    @Test func blockRMSMatchesFrozenNumPyBitsAcrossSeeks() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try Self.writePCM(url, count: 260 * 1280 + 17) { i in
            Float((i * 7919 + i * i * 17) % 10_000 - 5000) / 32768
        }
        let audio = try TurnAudio(url)
        let expected: [(Range<Int>, UInt32)] = [
            (0..<261, 0x3db4_7559), (17..<250, 0x3db4_7457), (250..<261, 0x3db4_68cc), (0..<10, 0x3db4_6979),
        ]
        for (frames, bits) in expected {
            let rms = try audio.rms(frames, checkCancel: {})
            #expect(Float(rms).bitPattern == bits)
        }
        #expect(audio.reader.maxReadFrames <= 160_000)
    }
}

extension TurnSegmentationTests {
    @Test func physicalWindowAtFloat32RMSFloorRetainsBridgedTurn() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try Self.writePCM(url, count: 19 * 1280) { i in
            let sample: Float = i < 6034 ? 4 : i == 6034 ? 5 : 3
            return sample / 32768
        }
        let probabilities = Self.probabilities(19, [(0..<10, 0, 0.9), (11..<19, 0, 0.9)])
        let intervals = try TurnClustering.fit(probabilities: probabilities, partialFramePeak: 0, duration: 1.52,
                                              url: url, checkCancel: {}, embed: { _ in TurnClusteringTests.axis(0) })
        #expect(intervals == [.init(start: 0, end: 1.52, speaker: 0)])
    }
}
