import Foundation
import MLX

private struct ModelConfig: Decodable {
    let samples: Int
    let lookahead: Int
    let blank: Int
    let maxSymbols: Int
    let pieces: [String]
}

struct MultilingualRecognizer {
    private let config: ModelConfig
    private let encode: ImportedFunction
    private let predict: ImportedFunction
    private let score: ImportedFunction
    private let initialPrediction: MLXArray
    private let initialH: MLXArray
    private let initialC: MLXArray

    init(directory: URL) throws {
        func asset(_ name: String) -> URL { directory.appendingPathComponent(name) }
        config = try JSONDecoder().decode(ModelConfig.self, from: Data(contentsOf: asset("config.json")))
        guard config.samples == 400_000, config.lookahead == 32, config.blank == config.pieces.count,
              config.maxSymbols == 3 else { throw PipelineError("Incompatible model bundle") }
        encode = try importFunction(from: asset("encoder.mlxfn"))
        predict = try importFunction(from: asset("predictor.mlxfn"))
        score = try importFunction(from: asset("score.mlxfn"))
        let state = try loadArrays(url: asset("initial.safetensors"))
        guard let prediction = state["pred"], let h = state["h"], let c = state["c"] else {
            throw PipelineError("Missing initial RNN-T state")
        }
        initialPrediction = prediction
        initialH = h
        initialC = c
    }

    /// Each window starts with the original predictor and recurrent state.
    func recognize(_ samples: [Float], checkCancel: () throws -> Void) throws -> [PipelineWord] {
        let count = samples.count
        guard (1...config.samples).contains(count) else {
            throw PipelineError("Invalid Multilingual-v2 audio window length")
        }
        var padded = Array(repeating: Float.zero, count: config.samples)
        padded.replaceSubrange(0..<count, with: samples)
        let audio = MLXArray(padded)
        let melFrames = 1 + (max(count, 320) - 320) / 160
        let encoded = try encode(audio, MLXArray([Int32(melFrames)]))
        guard encoded.count == 2 else { throw PipelineError("Unexpected encoder outputs") }
        let projected = encoded[0]
        let seqLen = encoded[1].item(Int.self)
        guard seqLen > 0, projected.shape.count == 2, projected.shape[0] >= seqLen + config.lookahead else {
            throw PipelineError("Invalid encoder frame count")
        }
        eval(projected)

        var prediction = initialPrediction
        var nextH = initialH
        var nextC = initialC
        var frame = 0
        var symbols = 0
        var tokens: [Int] = []
        var frames: [Int] = []
        while frame < seqLen {
            try checkCancel()
            let limit = min(seqLen - frame, config.lookahead)
            let selection = try score(projected[frame..<(frame + config.lookahead)], prediction)
            let labels = selection[0].asArray(Int32.self)
            guard let delta = labels.prefix(limit).firstIndex(where: { Int($0) != config.blank }) else {
                frame += limit
                symbols = 0
                continue
            }
            frame += delta
            symbols = delta > 0 ? 1 : symbols + 1
            let token = labels[delta]
            tokens.append(Int(token))
            frames.append(frame)
            let next = try predict(MLXArray([token], [1, 1]), nextH, nextC)
            prediction = next[0]
            nextH = next[1]
            nextC = next[2]
            eval(prediction, nextH, nextC)
            if symbols == config.maxSymbols {
                frame += 1
                symbols = 0
            }
        }

        return try multilingualWords(tokens, frames: frames, pieces: config.pieces,
                                     step: Double(count) / 16_000 / Double(seqLen))
    }
}

func multilingualWords(_ tokens: [Int], frames: [Int], pieces: [String], step: Double) throws -> [PipelineWord] {
    var output: [PipelineWord] = []
    var pending = ""
    var first: Int?
    var last = 0
    var lastSpokenFrame: Int?
    func commit() {
        let text = pending.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first, !text.isEmpty {
            output.append(PipelineWord(start: Double(first) * step, end: Double(last + 1) * step, text: text))
        }
        pending = ""
        first = nil
        lastSpokenFrame = nil
    }
    for (token, frame) in zip(tokens, frames) {
        guard pieces.indices.contains(token) else { throw PipelineError("Invalid SentencePiece ID \(token)") }
        var piece = pieces[token]
        if piece.hasPrefix("▁") {
            commit()
            piece.removeFirst()
        } else if piece == " " {
            commit()
            continue
        }
        if first == nil { first = frame }
        if piece.contains(where: { !$0.isPunctuation && !$0.isWhitespace }) {
            lastSpokenFrame = frame
        }
        // A detached punctuation emission can arrive at the far end of a silent window.
        if let lastSpokenFrame {
            if Double(frame - lastSpokenFrame) * step <= 0.5 { last = frame }
        } else {
            last = frame
        }
        pending += piece
    }
    commit()
    return output
}
