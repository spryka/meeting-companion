import Foundation
import Testing
@testable import MeetingTranscriptionPipeline

@Suite struct TurnClusteringTests {
    private struct Fixture: Decodable {
        let name: String
        let runs: [[Double]]
        let turns: [[Int]]
        let overflow: [[Int]]
        let windows: [[Int]]
        let vectors: [[[Double]]]
        let intervals: [[Double]]
    }

    static func axis(_ index: Int) -> [Float] {
        var vector = [Float](repeating: 0, count: 256)
        vector[index] = 1
        return vector
    }

    @Test func frozenPythonTurnsMatchIntervalsAndLabelBijection() throws {
        let fixtures = try JSONDecoder().decode([Fixture].self, from: TurnMelTests.fixture("turns"))
        for fixture in fixtures {
            let frameCount = try #require(fixture.runs.map { Int($0[1]) }.max())
            let runs = fixture.runs.map { (Int($0[0])..<Int($0[1]), Int($0[2]), Float($0[3])) }
            let p = TurnSegmentationTests.probabilities(frameCount, runs)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
            defer { try? FileManager.default.removeItem(at: url) }
            try TurnSegmentationTests.writePCM(url, count: frameCount * 1280) { _ in 0.125 }

            let segments = try TurnSegmentation(probabilities: p, checkCancel: {})
            let prepared = try segments.prepare(audio: TurnAudio(url), checkCancel: {})
            #expect(prepared.turns.map { [$0.frames.lowerBound, $0.frames.upperBound, $0.slot] } == fixture.turns + fixture.overflow)
            #expect(prepared.windows.map { [$0.frames.lowerBound, $0.frames.upperBound, $0.turn] } == fixture.windows)
            var cursor = 0
            let intervals = try TurnClustering.fit(probabilities: p, partialFramePeak: 0, duration: Double(frameCount) * 0.08,
                                                  url: url, checkCancel: {}) { samples in
                let index = cursor
                cursor += 1
                let window = fixture.windows[index]
                #expect(samples.count == (window[1] - window[0]) * 1280)
                var vector = [Float](repeating: 0, count: 256)
                for component in fixture.vectors[index] { vector[Int(component[0])] = Float(component[1]) }
                return vector
            }
            #expect(cursor == fixture.windows.count, Comment(rawValue: fixture.name))
            #expect(intervals.count == fixture.intervals.count, Comment(rawValue: fixture.name))
            var forward: [Int: Int] = [:]
            var reverse: [Int: Int] = [:]
            for (actual, expected) in zip(intervals, fixture.intervals) {
                let label = Int(expected[2])
                #expect(abs(actual.start - expected[0]) <= 1e-9)
                #expect(abs(actual.end - expected[1]) <= 1e-9)
                #expect((forward.updateValue(actual.speaker, forKey: label) ?? actual.speaker) == actual.speaker)
                #expect((reverse.updateValue(label, forKey: actual.speaker) ?? label) == label)
            }
            if fixture.name == "same-label-overlap" {
                #expect(intervals.count == 3)
                #expect(intervals.first?.speaker == intervals.dropFirst().first?.speaker)
                let voice = PipelineRunner.voiceIntervals(intervals, duration: Double(frameCount) * 0.08)
                #expect(voice.overlap.isEmpty)
                #expect(voice.speech.count == 2)
            }
            if fixture.name == "rare-overflow" {
                #expect(Set(intervals.map(\.speaker)).count == 10)
            }
            if fixture.name == "first-short-window" {
                #expect(intervals.count == 3)
                #expect(intervals[0].speaker == intervals[1].speaker)
                #expect(intervals[0].speaker != intervals[2].speaker)
            }
        }
    }

    @Test func linkageUsesStrictThresholdAndRowMajorTie() throws {
        struct LinkageFixture: Decodable {
            let vectors: [[Double]]
            let weights: [Double]
            let labels: [Int]
        }
        let fixture = try JSONDecoder().decode(LinkageFixture.self, from: TurnMelTests.fixture("linkage"))
        var linkage = try TurnLinkage(vectors: fixture.vectors, checkCancel: {})
        #expect(try linkage.cut(durations: fixture.weights, checkCancel: {}) == fixture.labels)
        for similarity in [0.5001, 0.5, 0.4999] {
            var pair = try TurnLinkage(vectors: [[1, 0], [similarity, sqrt(1 - similarity * similarity)]], checkCancel: {})
            #expect(try pair.cut(durations: [1, 25], checkCancel: {}) == (similarity > 0.5 ? [0, 0] : [0, 1]))
        }
    }

    @Test func linkageUsesQuadraticStorageForLongTrack() throws {
        let count = 600
        let vectors = (0..<count).map { Self.axis($0 % 2).map(Double.init) }
        var linkage = try TurnLinkage(vectors: vectors, checkCancel: {})
        #expect(linkage.matrix.count * MemoryLayout<Double>.stride == 2_880_000)
        let labels = try linkage.cut(durations: [Double](repeating: 2, count: count), checkCancel: {})
        #expect(labels == (0..<count).map { $0 % 2 })
    }

    @Test func cosineGuardIncludesExactThreshold() throws {
        for similarity in [Double(0.35).nextDown, 0.35] {
            let neighbor = [similarity, sqrt(1 - similarity * similarity)]
            let linkage = try TurnLinkage(vectors: [[1, 0], [1, 0], [1, 0], neighbor], checkCancel: {})
            #expect(try linkage.matchesSingleSpeaker(checkCancel: {}) == (similarity >= 0.35))
        }
    }

    @Test func cancellationInterruptsCosineMatrixBetweenBlocks() {
        let vectors = (0..<96).map { Self.axis($0).map(Double.init) }
        var checks = 0
        #expect(throws: CancellationError.self) {
            try TurnLinkage(vectors: vectors) {
                checks += 1
                if checks == 3 { throw CancellationError() }
            }
        }
        #expect(checks == 3)
    }

    @Test func longSingleSlotTrackExercisesFullCosinePercentilePath() throws {
        let count = 1000
        let turns = (0..<count).map { DiarizationTurn(frames: ($0 * 40)..<($0 * 40 + 25), slot: 0) }
        let embeddings = turns.enumerated().map { index, turn in
            TurnEmbedding(window: TurnWindow(frames: turn.frames, turn: index), vector: Self.axis(0))
        }
        let labels = try TurnClustering.assign(turns: turns, embeddings: embeddings, activeSlots: 1, checkCancel: {})
        #expect(labels == [Int](repeating: 0, count: count))
    }

    @Test func singleSlotGuardRequiresCoreAgreementWithFourOrMore() throws {
        for count in [3, 4] {
            let turns = (0..<count).map { DiarizationTurn(frames: ($0 * 40)..<($0 * 40 + 25), slot: 0) }
            for similarity in [0.36, 0.0] {
                let embeddings = turns.enumerated().map { index, turn in
                    var vector = Self.axis(index + 1).map { $0 * Float(sqrt(1 - similarity)) }
                    vector[0] = Float(sqrt(similarity))
                    return TurnEmbedding(window: TurnWindow(frames: turn.frames, turn: index), vector: vector)
                }
                let assigned = try TurnClustering.assign(turns: turns, embeddings: embeddings, activeSlots: 1, checkCancel: {})
                let labels = try #require(assigned)
                #expect(Set(labels).count == (count == 3 || similarity >= 0.35 ? 1 : 4))
            }
        }
    }

    @Test func singleCoreSlotIgnoresEmptyGhostSlotAndUses035Floor() throws {
        let similarity = 0.386
        let turns = (0..<4).map { DiarizationTurn(frames: ($0 * 80)..<($0 * 80 + 50), slot: 0) }
        let embeddings = turns.enumerated().map { index, turn in
            var vector = Self.axis(index + 1).map { $0 * Float(sqrt(1 - similarity)) }
            vector[0] = Float(sqrt(similarity))
            return TurnEmbedding(window: TurnWindow(frames: turn.frames, turn: index), vector: vector)
        }
        let withGhost = turns + [DiarizationTurn(frames: 400..<410, slot: 1)]
        let assignedUnified = try TurnClustering.assign(turns: withGhost, embeddings: embeddings, activeSlots: 2, checkCancel: {})
        let unified = try #require(assignedUnified)
        #expect(unified == [0, 0, 0, 0, 0])

        let withSecondCoreSlot = turns + [DiarizationTurn(frames: 400..<450, slot: 1)]
        var extraVector = Self.axis(5).map { $0 * Float(sqrt(1 - similarity)) }
        extraVector[0] = Float(sqrt(similarity))
        let extraEmbedding = TurnEmbedding(window: TurnWindow(frames: 400..<450, turn: 4), vector: extraVector)
        let assignedSplit = try TurnClustering.assign(
            turns: withSecondCoreSlot, embeddings: embeddings + [extraEmbedding], activeSlots: 2, checkCancel: {}
        )
        let split = try #require(assignedSplit)
        #expect(Set(split).count == 5)
    }

    @Test func outcomeMatrixAndCancellation() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try TurnSegmentationTests.writePCM(url, count: 20 * 1280) { _ in 0.1 }
        func fit(_ probabilities: [Float], _ peak: Float, duration: Double = 1.6) throws -> [DiarizationInterval] {
            try TurnClustering.fit(probabilities: probabilities, partialFramePeak: peak, duration: duration, url: url,
                                   checkCancel: {}, embed: { _ in [Float](repeating: 0, count: 256) })
        }
        let silence = [Float](repeating: 0, count: 8)
        let physical = TurnSegmentationTests.probabilities(20, [(3..<5, 2, 0.9), (7..<9, 2, 0.9)])
        let overflow = TurnSegmentationTests.probabilities(15, [(0..<15, 2, 0.49), (0..<15, 3, 0.08)])
        #expect(try fit([], 0.4).isEmpty)
        #expect(throws: PipelineError.self) { try fit([], Float(0.4).nextUp) }
        #expect(try fit(silence, 0.55).isEmpty)
        #expect(throws: PipelineError.self) { try fit(silence, Float(0.55).nextUp) }
        for invalid in [[Float(0)], [.nan], [.infinity], [-0.001], [1.01]] {
            let padded = invalid.count == 1 && invalid[0] == 0 ? invalid : invalid + Array(silence.dropLast())
            #expect(throws: PipelineError.self) { try fit(padded, 0) }
        }
        #expect(throws: PipelineError.self) { try fit(silence, .nan) }
        #expect(throws: PipelineError.self) { try fit(physical, 0, duration: 0.1) }
        let shortSpeech: [DiarizationInterval] = [
            .init(start: 3 * 0.08, end: 5 * 0.08, speaker: 0),
            .init(start: 7 * 0.08, end: 9 * 0.08, speaker: 0),
        ]
        #expect(try fit(physical, 0) == shortSpeech)
        #expect(try fit(overflow, 0, duration: 1.1) == [.init(start: 0, end: 1.1, speaker: 0)])
        #expect(throws: PipelineError.self) {
            try TurnClustering.fit(probabilities: silence, partialFramePeak: 0, duration: 1, url: url.deletingPathExtension(),
                                   checkCancel: {}, embed: { _ in Self.axis(0) })
        }
        #expect(throws: CancellationError.self) {
            try TurnClustering.fit(probabilities: overflow, partialFramePeak: 0, duration: 1, url: url,
                                   checkCancel: {}, embed: { _ in throw CancellationError() })
        }
    }
}

extension TurnClusteringTests {
    private func labels(
        _ items: [(start: Int, slot: Int, clean: Int, vector: [Float])]
    ) throws -> [Int] {
        let turns = items.map { DiarizationTurn(frames: $0.start..<($0.start + $0.clean), slot: $0.slot) }
        let embeddings = items.enumerated().map {
            TurnEmbedding(window: TurnWindow(frames: turns[$0.offset].frames, turn: $0.offset), vector: $0.element.vector)
        }
        let assigned = try TurnClustering.assign(turns: turns, embeddings: embeddings, activeSlots: 2, checkCancel: {})
        return try #require(assigned)
    }

    private func vector(_ components: [(Int, Float)]) -> [Float] {
        var vector = [Float](repeating: 0, count: 256)
        for (index, value) in components { vector[index] = value }
        return vector
    }

    @Test func absorbsSmallClusterAndSandwichedSingleton() throws {
        let small = vector([(0, 0.45), (1, sqrt(1 - 0.45 * 0.45))])
        #expect(try labels([(0, 0, 50, Self.axis(0)), (60, 1, 25, small)]) == [0, 0])
        #expect(try labels([(0, 0, 50, Self.axis(0)), (70, 0, 25, Self.axis(1)), (115, 0, 50, Self.axis(0)), (1000, 1, 50, Self.axis(15))]) == [0, 0, 0, 1])
        #expect(try labels([(0, 0, 50, Self.axis(0)), (70, 0, 25, Self.axis(1)), (400, 0, 50, Self.axis(0)), (1000, 1, 50, Self.axis(15))]) == [0, 1, 0, 2])

        let anchor = (1000, 1, 50, Self.axis(15))
        let sameSlotOutlier = vector([(0, 0.30), (1, sqrt(1 - 0.30 * 0.30))])
        #expect(try labels([(0, 0, 50, Self.axis(0)), (400, 0, 26, sameSlotOutlier), anchor]) == [0, 0, 1])
        let sameSlotDistinct = vector([(0, 0.20), (1, sqrt(1 - 0.20 * 0.20))])
        #expect(try labels([(0, 0, 50, Self.axis(0)), (400, 0, 26, sameSlotDistinct), anchor]) == [0, 1, 2])
        let crossSlotDistinct = vector([(0, 0.35), (1, sqrt(1 - 0.35 * 0.35))])
        #expect(try labels([(0, 0, 50, Self.axis(0)), (400, 1, 26, crossSlotDistinct), (1000, 2, 50, Self.axis(15))]) == [0, 1, 2])
    }

    @Test func centroidMergingRequiresHigherCosineOrInterleavedShard() throws {
        let cross = (0..<6).map { index in
            (start: index * 75, slot: index / 3, clean: 50,
             vector: vector([(0, sqrt(0.49)), (1 + index / 3, sqrt(0.02)), (3 + index, sqrt(0.49))]))
        }
        #expect(try labels(cross) == [0, 0, 0, 0, 0, 0])

        let main = (0..<4).map { index in
            (start: index * 150, slot: 0, clean: 100,
             vector: vector([(0, sqrt(0.40)), (1, sqrt(0.15)), (3 + index, sqrt(0.45))]))
        }
        let shard = (0..<2).map { index in
            (start: index * 150 + 110, slot: 0, clean: 25,
             vector: vector([(0, sqrt(0.40)), (2, sqrt(0.15)), (7 + index, sqrt(0.45))]))
        }
        let otherSlot = (2000, 1, 50, Self.axis(15))
        #expect(try labels(main + shard + [otherSlot]) == [0, 0, 0, 0, 0, 0, 1])
        let adjacent = shard.map { (start: $0.start + 600, slot: $0.slot, clean: $0.clean, vector: $0.vector) }
        #expect(try labels(main + adjacent + [otherSlot]) == [0, 0, 0, 0, 1, 1, 2])
    }

    @Test func twelveFramesLowerThePeripheralConfidenceFloor() throws {
        let core = [(0, 0, 50, Self.axis(0)), (0, 1, 50, Self.axis(1))]
        let peripheral = vector([(1, 0.41), (2, sqrt(1 - 0.41 * 0.41))])
        #expect(try labels(core + [(51, 0, 11, peripheral), (120, 0, 12, peripheral)]) == [0, 1, 0, 1])
    }
}
