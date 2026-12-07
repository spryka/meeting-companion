import Foundation
import Testing
@testable import MeetingTranscriptionPipeline

struct EchoRouteDetectorTests {
    static func noise(count: Int, seed: UInt64) -> [Double] {
        var state = seed
        return (0..<count).map { _ in
            state = 6364136223846793005 &* state &+ 1442695040888963407
            return Double(state >> 32) / 2147483648 - 1
        }
    }

    static func pcm(_ x: Double) -> Int16 {
        Int16(clamping: Int((x * 32768).rounded(.toNearestOrEven)))
    }

    static func fixture(lag: Int = 752, quietScale: Double = 0.009, end: Int = 99_200,
                        echoScale: Double = 1) -> (host: [Int16], remote: [Int16]) {
        let count = 160_000
        let render = noise(count: count, seed: 0x123456789ABCDEF0)
        let near = noise(count: count, seed: 0x0FEDCBA987654321)
        let remote = render.indices.map { i in
            let filtered = i == 0 ? render[i] : 0.65 * render[i] - 0.55 * render[i - 1]
            return 0.25 * (0.55 + 0.45 * sin(2 * .pi * 3.1 * Double(i) / 16_000)) * filtered
        }
        let host = remote.indices.map { i in
            let first = i >= lag ? 0.60 * remote[i - lag] : 0
            let second = i >= lag + 55 ? 0.17 * remote[i - lag - 55] : 0
            let nearSample = i < 32_000 ? 0.0001 : 0.03 * near[i]
            let gain = i < 32_000 ? quietScale : (i < end ? echoScale : 0)
            return pcm(nearSample + gain * (first + second))
        }
        return (host, remote.map(pcm))
    }

    private func detect(_ fixture: (host: [Int16], remote: [Int16])) throws -> [Range<Int>] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = dir.appendingPathComponent("host.wav")
        let remote = dir.appendingPathComponent("remote.wav")
        try EchoCancellationTests.writePCM(fixture.host, to: host)
        try EchoCancellationTests.writePCM(fixture.remote, to: remote)
        return try EchoRouteDetector.intervals(host: host, remote: remote)
    }

    @Test func canonicalTightenedLCGParity() throws {
        #expect(try detect(Self.fixture()) == [0..<141, 200..<621])
    }

    @Test func zeroLagOpensAndExitsBeforeIndependentNearSpeech() throws {
        let mask = try detect(Self.fixture(lag: 0, quietScale: 0))
        #expect(!mask.isEmpty)
        #expect(mask.last.map { $0.upperBound < 680 } == true)
    }

    @Test func discoveryDoesNotMarkUnconfirmedSecondHalf() throws {
        let count = 64_000
        let render = Self.noise(count: count, seed: 5).map { 0.2 * $0 }
        let near = Self.noise(count: count, seed: 10).map { 0.01 * $0 }
        func delayed(_ i: Int, by lag: Int) -> Double {
            render.indices.contains(i - lag) ? render[i - lag] : 0
        }
        let capture = render.indices.map { i in
            var value = near[i] + 0.2 * delayed(i, by: 752)
            if i < 6400 { value += 0.22 * delayed(i, by: 1200) }
            else if i < 12_800 { value += 0.22 * delayed(i, by: -1800) }
            return Self.pcm(value)
        }
        // The untightened reference starts its mask at frame 40.
        #expect(try detect((capture, render.map(Self.pcm))) == [80..<400])
    }

    @Test(arguments: [3, 4])
    func fourMissesExitAndThreeBridge(misses: Int) throws {
        let count = 80_000
        let render = Self.noise(count: count, seed: 5).map { 0.2 * $0 }
        let near = Self.noise(count: count, seed: 10).map { 0.001 * $0 }
        let capture = render.indices.map { i in
            let echo = i >= 752 ? render[i - 752] : 0
            let gain = i < 25_600 ? 0.4 : (i >= 25_600 + misses * 6400 ? 0.018 : 0)
            return Self.pcm(near[i] + echo * gain)
        }
        #expect(try detect((capture, render.map(Self.pcm))) == (misses == 3 ? [0..<500] : [0..<181]))
    }

    @Test func echoClean40HasNoLateMask() throws {
        let count = 55 * 16_000
        let render = Self.noise(count: count, seed: 5).map { 0.2 * $0 }
        let near = Self.noise(count: count, seed: 10).map { 0.03 * $0 }
        let capture = render.indices.map { i in
            let echo = i >= 752 && i < 40 * 16_000 ? 0.4 * render[i - 752] : 0
            return Self.pcm(near[i] + echo)
        }
        #expect(try detect((capture, render.map(Self.pcm))) == [0..<4021])
    }

    @Test func quietBackfillUsesHalfOpenLevelWindow() {
        func quiet(_ level: Double, lag: Int = 752) -> Bool {
            EchoRouteDSP.Stats(lag: lag, early: lag, late: lag, narrowPSR: 1.5, clusterPSR: 1.5,
                               rms: level, ncc: 0.06, cvRMS: 0, cvNCC: 0, bands: 2,
                               maxCoherence: 0.4, coherentBands: 2).quietBackfill
        }
        let lower = pow(10.0, -76.0 / 20)
        let upper = pow(10.0, -53.0 / 20)
        #expect(!quiet(lower.nextDown))
        #expect(quiet(lower))
        #expect(quiet(upper.nextDown))
        #expect(!quiet(upper))
        #expect(!quiet(upper.nextUp))
        #expect(!quiet(lower, lag: 0))
    }

    @Test func openRouteDoesNotFollowTonalTrap() throws {
        var fixture = Self.fixture(quietScale: 0, end: 102_400)
        for i in 102_400..<fixture.host.count {
            let time = Double(i - 102_400) / 16_000
            let active = time.truncatingRemainder(dividingBy: 0.39) < 0.24
            let tone = active ? sin(2 * .pi * 337 * time) + sin(2 * .pi * 674 * time) : 0
            fixture.host[i] = Self.pcm(0.045 * tone)
            fixture.remote[i] = Self.pcm(0.06 * tone)
        }
        let mask = try detect(fixture)
        #expect(mask.contains { $0.contains(400) })
        #expect(mask.allSatisfy { $0.upperBound <= 665 })
    }

    @Test func independentAudioAndSameLagBleedStayDry() throws {
        let render = Self.fixture().remote
        let independent = Self.noise(count: render.count, seed: 18).map { Self.pcm(0.13 * $0) }
        #expect(try detect((independent, render)).isEmpty)
        #expect(try detect(Self.fixture(quietScale: 0.04, echoScale: 0.04)).isEmpty)
    }
}
