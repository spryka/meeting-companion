import CryptoKit
import Foundation
import MLX
import MLXNN

private func melBlock(
    _ reader: PCMReader, range: Range<Int>, filters: MLXArray, window: MLXArray
) throws -> MLXArray {
    let origin = range.lowerBound * 160
    let stop = (range.upperBound - 1) * 160 + 512
    let lower = max(0, origin - 1)
    reader.file.framePosition = Int64(lower)
    guard let samples = try reader.read(frames: stop - lower) else {
        throw PipelineError("Не удалось прочитать PCM для eDIAR")
    }
    let audio = MLXArray(samples)
    let rows = MLXArray(0..<Int32(range.count)).reshaped(-1, 1)
    let positions = rows * 160 + MLXArray(Int32(0)..<512).reshaped(1, -1) + (origin - lower)
    let current = audio.take(positions, axis: 0)
    let previous = audio.take(maximum(positions - 1, 0), axis: 0)
    let diff = MLX.where(positions .> 0, current - Float(0.97) * previous, current)
    let amplitude = abs(MLXFFT.rfft(diff * Float(32768) * window))
    let power = amplitude * amplitude
    let mel = log(maximum(matmul(power, filters), Float(1e-10)))
    return mel - mel.mean(axis: 0, keepDims: true)
}

private func coreFeatures(
    _ model: WeSpeakerNetwork, _ mel: MLXArray, rows: Range<Int>, checkCancel: () throws -> Void
) throws -> MLXArray {
    let tileRows = 128
    // ResNet's 225-frame receptive field has a radius of 112 mel frames.
    // Slice the normalized block on multiples of stride 8 to preserve the convolution lattice.
    let radius = 14
    var output: [MLXArray] = []
    for start in stride(from: rows.lowerBound, to: rows.upperBound, by: tileRows) {
        try checkCancel()
        let end = min(start + tileRows, rows.upperBound)
        let left = max(0, start - radius)
        let right = min(mel.dim(0), (end + radius) * 8)
        let features = autoreleasepool {
            let tile = mel[(left * 8)..<right]
            let rows = model.frameFeatures(tile.transposed().reshaped(1, 80, -1, 1))[0]
            let core = contiguous(rows[(start - left)..<(end - left)])
            eval(core)
            return core
        }
        output.append(features)
    }
    return concatenated(output, axis: 0)
}

private func project(
    _ model: WeSpeakerNetwork, from buffer: MLXArray, origin: Int,
    frames: Range<Int>, trackFrames: Int, checkCancel: () throws -> Void
) throws -> [Float] {
    var embeddings: [Float] = []
    embeddings.reserveCapacity(frames.count * 256)
    for first in stride(from: frames.lowerBound, to: frames.upperBound, by: 96) {
        try checkCancel()
        autoreleasepool {
            let last = min(frames.upperBound, first + 96)
            let centers = MLXArray(Int32(first)..<Int32(last)).reshaped(-1, 1)
            let offsets = MLXArray(Int32(-9)...9).reshaped(1, 19)
            let positions = clip(centers + offsets, min: 0, max: trackFrames - 1) - origin
            let windows = buffer.take(positions, axis: 0)
            let mean = windows.mean(axis: 1)
            let delta = windows - mean.expandedDimensions(axis: 1)
            let std = sqrt((delta * delta).sum(axis: 1) / Float(18) + Float(1e-7))
            let vectors = model.embedding(concatenated([mean, std], axis: 1))
            let unit = vectors / maximum(sqrt((vectors * vectors).sum(axis: 1, keepDims: true)), Float(1e-12))
            embeddings.append(contentsOf: unit.asArray(Float.self))
        }
    }
    return embeddings
}

struct EDIARFeatureExtractor {
    private let model: WeSpeakerNetwork
    private let filters: MLXArray
    private let window: MLXArray

    init(weights: URL) throws {
        self.model = try WeSpeakerNetwork.load(weights: weights)
        guard let url = Bundle.module.url(forResource: "ediar-mel80", withExtension: "f32") else {
            throw PipelineError("Нет коэффициентов mel eDIAR")
        }
        let bytes = try Data(contentsOf: url)
        guard bytes.count == 80 * 257 * 4,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined()
                == "1e154e48a10f7bce004246e7289ef8a251bedefb4b18d1656c0208cf088832b3" else {
            throw PipelineError("Неверные коэффициенты mel eDIAR")
        }
        let values = bytes.withUnsafeBytes { buffer in
            (0..<(buffer.count / 4)).map { offset in
                Float(bitPattern: UInt32(littleEndian: buffer.loadUnaligned(fromByteOffset: offset * 4, as: UInt32.self)))
            }
        }
        self.filters = MLXArray(values, [80, 257]).transposed()
        let hann = (0..<400).map { Float(0.5 - 0.5 * cos(2 * .pi * Double($0) / 400)) }
        let padding = Array(repeating: Float(0), count: 56)
        self.window = MLXArray(padding + hann + padding)
        eval(filters, window)
    }

    func extract(from url: URL, checkCancel: () throws -> Void) throws -> [Float] {
        // 4800 core mel frames, two 160-frame halos and one pre-emphasis sample.
        let reader = try PCMReader(url, block: (5120 - 1) * 160 + 513)
        guard reader.count >= 512 else { return [] }
        let melFrames = 1 + (reader.count - 512) / 160
        let trackFrames = melFrames / 8
        guard trackFrames > 0 else { return [] }
        var halo: MLXArray?
        var emitted = 0
        var embeddings: [Float] = []
        embeddings.reserveCapacity(trackFrames * 256)
        for first in stride(from: 0, to: melFrames, by: 4800) {
            let end = min(first + 4800, melFrames)
            guard (end - first) / 8 > 0 else { break }
            try checkCancel()
            try autoreleasepool {
                let left = max(0, first - 160)
                let right = min(end + 160, melFrames)
                let mel = try melBlock(reader, range: left..<right, filters: filters, window: window)
                eval(mel)
                let crop = (first - left) / 8
                let core = try coreFeatures(model, mel, rows: crop..<(crop + (end - first) / 8), checkCancel: checkCancel)
                let buffer = halo.map { concatenated([$0, core], axis: 0) } ?? core
                eval(buffer)
                let endRow = end / 8
                let origin = first / 8 - (halo?.dim(0) ?? 0)
                let ready = endRow == trackFrames ? endRow : max(emitted, endRow - 9)
                embeddings.append(contentsOf: try project(model, from: buffer, origin: origin,
                                                       frames: emitted..<ready, trackFrames: trackFrames, checkCancel: checkCancel))
                emitted = ready
                if endRow < trackFrames {
                    // The next pass must retain the left half for both its new frames and these pending frames.
                    let count = buffer.dim(0)
                    let nextHalo = contiguous(buffer[max(count - 18, 0)..<count])
                    eval(nextHalo)
                    halo = nextHalo
                } else {
                    halo = nil
                }
            }
        }
        return embeddings
    }
}
