import CryptoKit
import Foundation
import MLX
import Testing
@testable import MeetingTranscriptionPipeline

@Suite struct TurnMelTests {
    static func pcm() -> [Float] {
        (0..<12_800).map { index in
            guard (1600..<4300).contains(index) || (8200..<12_000).contains(index) else { return 0 }
            let noise = (index * 7919 + index * index * 17) % 2048 - 1024
            return Float(noise) / 4_194_304
        }
    }

    @Test func legacyFrontendBitPattern() {
        let mel = MelFeatureExtractor().extractRaw(Self.pcm()).melSpec
        let sha = mel.withUnsafeBytes { SHA256.hash(data: Data($0)).description }
        #expect(sha == "SHA256 digest: 247aee318a96b016a0d68a211670c9cb12dc16730f4125ed101359616299c958")
    }
}

extension TurnMelTests {
    struct Fixture: Decodable {
        let mel: [Float]
        let unit: [Float]
    }

    static func fixture(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/turn-clustering/\(name).json")
        return try Data(contentsOf: url)
    }

    @Test func silenceSafeFrontendMatchesPython() throws {
        let fixture = try JSONDecoder().decode(Fixture.self, from: Self.fixture("mel"))
        let extractor = MelFeatureExtractor(maskDigitalSilence: true)
        let (mel, frames) = extractor.extractRaw(Self.pcm())
        #expect(frames == 81)
        #expect(mel.count == fixture.mel.count)
        let maxDiff = zip(mel, fixture.mel).map { abs($0 - $1) }.max() ?? .infinity
        #expect(maxDiff <= 1e-4)
    }

    @Test func shortAndSilentSegmentsAreRejectedBeforePadding() {
        let extractor = MelFeatureExtractor(maskDigitalSilence: true)
        for count in [0, 200, 399] {
            #expect(extractor.extractRaw([Float](repeating: 0.001, count: count)).nFrames == 0)
        }
        let minimum = [Float](repeating: 0.001, count: 400)
        #expect(extractor.extractRaw(minimum).nFrames == 3)
        #expect(extractor.extractRaw([Float](repeating: 0, count: 400)).nFrames == 0)
    }
}

extension TurnMelTests {
    static let configureMetal = Result {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let metallib = ProcessInfo.processInfo.environment["EDIAR_EVAL_METALLIB"].map { URL(fileURLWithPath: $0) }
            ?? root.appendingPathComponent(".build/out/Products/Debug/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib")
        try #require(FileManager.default.fileExists(atPath: metallib.path))
        GPU.metallib = metallib
    }

    @Test func silenceSafeEmbeddingMatchesPython() throws {
        let fixture = try JSONDecoder().decode(Fixture.self, from: Self.fixture("mel"))
        try Self.configureMetal.get()
        let actual = try Device.withDefaultDevice(.cpu) {
            let model = WeSpeakerNetwork()
            let parameters = model.parameters().mapValues { key, tensor in
                let shape = tensor.shape
                var values = [Float](repeating: 0, count: tensor.size)
                if key == "conv1.weight" {
                    for i in 0..<shape[0] { values[i * 9 + 4] = 0.125 }
                } else if key.hasSuffix("shortcut.weight") {
                    for i in 0..<shape[0] { values[i * shape[3] + i % shape[3]] = 1 }
                } else if key == "embedding.weight" {
                    for i in 0..<shape[0] { values[i * shape[1] + (19 * i) % shape[1]] = 0.25 }
                } else if key == "embedding.bias" {
                    for i in values.indices { values[i] = Float(i % 7 - 3) / 256 }
                }
                return MLXArray(values, shape)
            }
            try model.update(parameters: parameters, verify: .all)
            let features = MelFeatureExtractor(maskDigitalSilence: true).extract(Self.pcm())
            return model(features.reshaped(1, features.dim(0), 80, 1))[0].asArray(Float.self)
        }
        try #require(actual.count == 256 && fixture.unit.count == 256)
        let dot = zip(actual, fixture.unit).reduce(0.0) { $0 + Double($1.0) * Double($1.1) }
        let norm = (actual.reduce(0.0) { $0 + Double($1) * Double($1) }
                    * fixture.unit.reduce(0.0) { $0 + Double($1) * Double($1) }).squareRoot()
        let maxDiff = zip(actual, fixture.unit).map { abs($0 - $1) }.max() ?? .infinity
        #expect(dot / norm >= 0.9999)
        #expect(maxDiff <= 1e-4)
    }
}
