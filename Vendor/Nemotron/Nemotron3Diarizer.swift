import Foundation
import CryptoKit

enum Nemotron3DiarizationError: LocalizedError {
    case missingArtifact(String)
    case invalidConfiguration(String)
    case incompatibleWeights(String)
    case runtime(String)

    var errorDescription: String? {
        switch self {
        case .missingArtifact(let path):
            return "Nemotron 3 local artifact is missing: \(path)"
        case .invalidConfiguration(let reason):
            return "Invalid Nemotron 3 artifact configuration: \(reason)"
        case .incompatibleWeights(let reason):
            return "Incompatible Nemotron 3 weights: \(reason)"
        case .runtime(let reason):
            return "Nemotron 3 inference failed: \(reason)"
        }
    }
}

struct Nemotron3ArtifactConfiguration: Decodable, Sendable {
    struct Quantization: Decodable, Sendable {
        let groupSize: Int?
        let bits: Int?
        let mode: String?
    }

    let modelType: String
    let sourceModel: String
    let sourceRevision: String
    let dtype: String
    let sampleRate: Int
    let nMels: Int
    let dModel: Int
    let tfModel: Int
    let numLayers: Int
    let numHeads: Int
    let numSpeakers: Int
    let subsamplingFactor: Int
    let upsampleFactor: Int
    let spkcacheLen: Int
    let fifoLen: Int
    let chunkLen: Int
    let rightContext: Int
    let spkcacheUpdatePeriod: Int
    let quantization: Quantization

    static func load(from directory: URL) throws -> Self {
        let url = directory.appendingPathComponent("config.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw Nemotron3DiarizationError.missingArtifact(url.path)
        }
        let data = try Data(contentsOf: url)
        if (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["model_type"] as? String == "nemotron_diarization" {
            // Disposable probe: accept only the exact baseline config, including all DSP/cache settings.
            guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined()
                == "f215091252bc54f8dcc7d682962a659e03a6bcb26d1c86e4728b8c6730130eb4" else {
                throw Nemotron3DiarizationError.invalidConfiguration("unsupported BF16 baseline configuration")
            }
            return Self(modelType: "nemotron_diarization", sourceModel: "nvidia/Nemotron-3-Diarization",
                sourceRevision: "723e19c601d99b7e58fba6a14e32153e0afe48d9", dtype: "bfloat16",
                sampleRate: 16000, nMels: 128, dModel: 512, tfModel: 192, numLayers: 31,
                numHeads: 8, numSpeakers: 8, subsamplingFactor: 8, upsampleFactor: 8,
                spkcacheLen: 264, fifoLen: 40, chunkLen: 340, rightContext: 40,
                spkcacheUpdatePeriod: 300, quantization: Quantization(groupSize: nil, bits: nil, mode: nil))
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let configuration = try decoder.decode(Self.self, from: Data(contentsOf: url))
        try configuration.validate()
        return configuration
    }

    private func validate() throws {
        guard modelType == "nemotron3_diarization",
              sourceModel == "nvidia/Nemotron-3-Diarization",
              sourceRevision == "a435e9867d79e789e90053f9b6d6834053af564a" else {
            throw Nemotron3DiarizationError.invalidConfiguration(
                "bundle must use the pinned final Nemotron 3 checkpoint")
        }
        guard dtype == "int8" else {
            throw Nemotron3DiarizationError.invalidConfiguration(
                "only the INT8 export is supported")
        }
        guard sampleRate == 16_000, nMels == 128, dModel == 512,
              tfModel == 192, numLayers == 31, numHeads == 8,
              numSpeakers == 8, subsamplingFactor == 8,
              upsampleFactor == 8, spkcacheLen == 264, fifoLen == 40,
              chunkLen == 340, rightContext == 40,
              spkcacheUpdatePeriod == 300 else {
            throw Nemotron3DiarizationError.invalidConfiguration(
                "artifact geometry does not match the supported offline graph")
        }
    }
}

struct Nemotron3HeadOutput {
    let probabilities10ms: [Float]
    let probabilities80ms: [Float]
}

protocol Nemotron3InferenceBackend: AnyObject {
    var learnedSilenceEmbedding: [Float] { get }
    func preencode(chunk: [Float]) throws -> [Float]
    func predictHead(packedEmbeddings: [Float], validLength: Int) throws
        -> Nemotron3HeadOutput
}

/// Eight-speaker diarization using the final Nemotron 3 Core ML or MLX export.
/// The model predicts 10 ms speaker activity while keeping cache state at 80 ms.
public final class Nemotron3Diarizer {
    private let backend: Nemotron3InferenceBackend
    private let melExtractor: ([Float], () throws -> Void) throws -> ([Float], Int)
    let config: SortformerConfig
    private var state: SortformerStreamingState
    private let updater: SortformerStateUpdater

    init(backend: Nemotron3InferenceBackend, extract: (([Float], () throws -> Void) throws -> ([Float], Int))? = nil) {
        self.backend = backend
        self.config = .nemotron3Offline
        let defaultExtractor = SortformerMelExtractor(config: config)
        self.melExtractor = extract ?? { samples, _ in defaultExtractor.extract(samples) }
        self.state = SortformerStreamingState(config: config)
        self.updater = SortformerStateUpdater(
            config: config,
            learnedSilenceEmbedding: backend.learnedSilenceEmbedding
        )
    }

    public func resetState() {
        state.reset()
    }

    public func diarize(
        audio: [Float],
        sampleRate: Int,
        config thresholds: DiarizationConfig = .sortformer,
        coreEncoderFrames: Int = 340,
        rightContextEncoderFrames: Int = 40
    ) throws -> DiarizationResult {
        let probabilities = try collectPosteriors(
            audio: audio, sampleRate: sampleRate, coreEncoderFrames: coreEncoderFrames,
            rightContextEncoderFrames: rightContextEncoderFrames, step: .milliseconds10, checkCancel: {}
        )
        let segments = SortformerDiarizer.binarize(
            probs: probabilities.values,
            frameCount: probabilities.values.count / config.maxSpeakers,
            audioDuration: Float(probabilities.sampleCount) / Float(config.sampleRate),
            config: config,
            thresholds: thresholds)
        return DiarizationResult(
            segments: segments,
            numSpeakers: Set(segments.map(\.speakerId)).count,
            speakerEmbeddings: [])
    }

    /// Frame-major posteriors for complete 80 ms core frames, excluding cache and right context.
    public func corePosteriors80ms(
        audio: [Float], sampleRate: Int, checkCancel: () throws -> Void
    ) throws -> (values: [Float], partialFramePeak: Float) {
        let output = try collectPosteriors(audio: audio, sampleRate: sampleRate, coreEncoderFrames: 340,
                                           rightContextEncoderFrames: 40, step: .milliseconds80,
                                           checkCancel: checkCancel)
        return (output.values, output.partialFramePeak)
    }

    private enum PosteriorStep { case milliseconds10, milliseconds80 }

    private func collectPosteriors(
        audio: [Float], sampleRate: Int, coreEncoderFrames: Int, rightContextEncoderFrames: Int,
        step: PosteriorStep, checkCancel: () throws -> Void
    ) throws -> (values: [Float], sampleCount: Int, partialFramePeak: Float) {
        try checkCancel()
        guard (1...340).contains(coreEncoderFrames),
              (0...40).contains(rightContextEncoderFrames),
              coreEncoderFrames + rightContextEncoderFrames <= 380 else {
            throw Nemotron3DiarizationError.invalidConfiguration(
                "chunk geometry exceeds the fixed Core ML/MLX pre-encoder input")
        }
        let samples = DiarizationHelpers.resample(
            audio, from: sampleRate, to: config.sampleRate)
        guard !samples.isEmpty else { return ([], 0, 0) }

        resetState()
        let (melSpec, totalMelFrames) = try melExtractor(samples, checkCancel)
        try checkCancel()
        guard totalMelFrames > 0 else { return ([], samples.count, 0) }

        let encoderStride = config.subsamplingFactor
        let rightEncoderFrames = rightContextEncoderFrames
        let coreMelFrames = coreEncoderFrames * encoderStride
        // The compiled graph is fixed at 340 core + 40 right-context frames;
        // shorter experimental cadences still pad its input to that shape.
        let fixedChunkMelFrames = 380 * encoderStride
        let fixedChunkEmbeddingFrames = 380
        let packedCapacity = config.spkcacheLen + config.fifoLen
            + fixedChunkEmbeddingFrames
        let dim = config.fcDModel
        let speakers = config.maxSpeakers

        let frameStride = step == .milliseconds80 ? encoderStride : 1
        var probabilities: [Float] = []
        probabilities.reserveCapacity(totalMelFrames / frameStride * speakers)
        var startFrame = 0
        var partialFramePeak: Float = 0

        while startFrame < totalMelFrames {
            try checkCancel()
            let endFrame = min(startFrame + coreMelFrames, totalMelFrames)
            let rightOffset = min(
                rightEncoderFrames * encoderStride,
                totalMelFrames - endFrame)
            let validChunkMelFrames = endFrame + rightOffset - startFrame

            var chunk = [Float](
                repeating: 0,
                count: fixedChunkMelFrames * config.nMels)
            Self.copy(
                source: melSpec,
                sourceOffset: startFrame * config.nMels,
                destination: &chunk,
                destinationOffset: 0,
                count: validChunkMelFrames * config.nMels)

            let allChunkEmbeddings = try autoreleasepool {
                try backend.preencode(chunk: chunk)
            }
            try checkCancel()
            let validChunkEmbeddingFrames = min(
                fixedChunkEmbeddingFrames,
                (validChunkMelFrames + encoderStride - 1) / encoderStride)
            guard allChunkEmbeddings.count == fixedChunkEmbeddingFrames * dim else {
                throw Nemotron3DiarizationError.runtime(
                    "pre-encoder returned \(allChunkEmbeddings.count) values")
            }

            let previousSpkcacheLength = state.spkcacheLength
            let previousFifoLength = state.fifoLength
            var packed = [Float](repeating: 0, count: packedCapacity * dim)
            var packedRows = 0
            Self.copy(
                source: state.spkcache,
                sourceOffset: 0,
                destination: &packed,
                destinationOffset: packedRows * dim,
                count: state.spkcacheLength * dim)
            packedRows += state.spkcacheLength
            Self.copy(
                source: state.fifo,
                sourceOffset: 0,
                destination: &packed,
                destinationOffset: packedRows * dim,
                count: state.fifoLength * dim)
            packedRows += state.fifoLength
            Self.copy(
                source: allChunkEmbeddings,
                sourceOffset: 0,
                destination: &packed,
                destinationOffset: packedRows * dim,
                count: validChunkEmbeddingFrames * dim)
            packedRows += validChunkEmbeddingFrames

            let output = try autoreleasepool {
                try backend.predictHead(
                    packedEmbeddings: packed, validLength: packedRows)
            }
            try checkCancel()
            guard output.probabilities80ms.count == packedCapacity * speakers,
                  output.probabilities10ms.count
                    == packedCapacity * encoderStride * speakers else {
                throw Nemotron3DiarizationError.runtime(
                    "head returned an unexpected output shape")
            }

            let rightContext = (rightOffset + encoderStride - 1) / encoderStride
            let validChunkEmbeddings = Array(
                allChunkEmbeddings.prefix(validChunkEmbeddingFrames * dim))
            _ = updater.update(
                state: &state,
                chunkEmbs: validChunkEmbeddings,
                preds: output.probabilities80ms,
                leftContext: 0,
                rightContext: rightContext)

            let coreStart = (previousSpkcacheLength + previousFifoLength) * encoderStride
            let first = coreStart / frameStride * speakers
            let end = first + (endFrame - startFrame) / frameStride * speakers
            let values = step == .milliseconds80 ? output.probabilities80ms : output.probabilities10ms
            guard end <= values.count else {
                throw Nemotron3DiarizationError.runtime("core slice exceeds the head output")
            }
            probabilities.append(contentsOf: values[first..<end])
            if step == .milliseconds80 {
                let coreCount = endFrame - startFrame
                let remainder = coreCount % encoderStride
                let highEnd = (coreStart + coreCount) * speakers
                let highStart = highEnd - remainder * speakers
                guard highEnd <= output.probabilities10ms.count else {
                    throw Nemotron3DiarizationError.runtime("partial core slice exceeds the head output")
                }
                if let peak = output.probabilities10ms[highStart..<highEnd].max() {
                    partialFramePeak = max(partialFramePeak, peak)
                }
            }
            startFrame = endFrame
        }

        return (probabilities, samples.count, partialFramePeak)
    }

    fileprivate static func copy(
        source: [Float],
        sourceOffset: Int,
        destination: inout [Float],
        destinationOffset: Int,
        count: Int
    ) {
        guard count > 0 else { return }
        precondition(sourceOffset >= 0 && sourceOffset + count <= source.count)
        precondition(destinationOffset >= 0 && destinationOffset + count <= destination.count)
        destination.withUnsafeMutableBufferPointer { target in
            source.withUnsafeBufferPointer { input in
                target.baseAddress!.advanced(by: destinationOffset).update(
                    from: input.baseAddress!.advanced(by: sourceOffset),
                    count: count)
            }
        }
    }
}

