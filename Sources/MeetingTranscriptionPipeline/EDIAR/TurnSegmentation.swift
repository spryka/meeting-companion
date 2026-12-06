import Foundation

struct DiarizationTurn {
    let frames: Range<Int>
    let slot: Int

    var midpointTwice: Int { frames.lowerBound + frames.upperBound }
}

struct TurnWindow {
    let frames: Range<Int>
    let turn: Int
}

struct TurnSegmentation {
    let physical: [DiarizationTurn]
    let unmerged: [DiarizationTurn]
    let windows: [TurnWindow]
    let overflow: [Range<Int>]
    let activeSlots: Int

    init(probabilities: [Float], checkCancel: () throws -> Void) throws {
        guard probabilities.count.isMultiple(of: 8) else {
            throw PipelineError("Некорректная форма вероятностей Nemotron")
        }
        let frames = 0..<(probabilities.count / 8)
        var otherCounts = [Int](repeating: 0, count: frames.count)
        var peaks = [Float](repeating: 0, count: frames.count)
        var overflowActive = [Bool](repeating: false, count: frames.count)
        for frame in frames {
            if frame.isMultiple(of: 1024) { try checkCancel() }
            let start = frame * 8
            let row = probabilities[start..<(start + 8)]
            guard row.allSatisfy({ (0...1).contains($0) }) else {
                throw PipelineError("Некорректные вероятности Nemotron")
            }
            otherCounts[frame] = row.count { $0 >= 0.35 }
            peaks[frame] = row.max()!
            // NumPy reduces the eight Float32 slots in pairs.
            let p = probabilities
            let first = (p[start] + p[start + 1]) + (p[start + 2] + p[start + 3])
            let second = (p[start + 4] + p[start + 5]) + (p[start + 6] + p[start + 7])
            overflowActive[frame] = peaks[frame] < 0.50 && first + second >= 0.55
        }

        var physical: [DiarizationTurn] = []
        var unmerged: [DiarizationTurn] = []
        var windows: [TurnWindow] = []
        var slots = 0
        for slot in 0..<8 {
            try checkCancel()
            func p(_ frame: Int) -> Float { probabilities[8 * frame + slot] }
            func otherPresent(_ frame: Int) -> Bool {
                otherCounts[frame] > (p(frame) >= 0.35 ? 1 : 0)
            }
            let raw = Self.runs(in: frames) { p($0) >= 0.50 }
            guard !raw.isEmpty else { continue }
            slots += 1
            unmerged += raw.map { DiarizationTurn(frames: $0, slot: slot) }
            let turns = Self.bridge(raw, gap: 4) { otherCounts[$0] == 0 }
            for turn in turns {
                try checkCancel()
                let id = physical.count
                physical.append(DiarizationTurn(frames: turn, slot: slot))
                let solo = Self.runs(in: turn) { p($0) >= 0.50 && !otherPresent($0) }
                for run in Self.bridge(solo, gap: 2, allows: { !otherPresent($0) }) where run.count >= 10 {
                    let chunks = run.count <= 125 ? 1 : max(2, Int((Double(run.count) / 88).rounded(.toNearestOrEven)))
                    let step = Double(run.count) / Double(chunks)
                    var start = run.lowerBound
                    for i in 1...chunks {
                        let end = i == chunks ? run.upperBound : Int(Double(run.lowerBound) + Double(i) * step)
                        if end - start >= 10 { windows.append(TurnWindow(frames: start..<end, turn: id)) }
                        start = end
                    }
                }
            }
        }
        self.physical = physical
        self.unmerged = unmerged
        self.windows = windows
        self.activeSlots = slots
        self.overflow = Self.bridge(Self.runs(in: frames) { overflowActive[$0] }, gap: 4) {
            peaks[$0] < 0.50
        }.filter { $0.count >= 10 }
    }

    private static func runs(in frames: Range<Int>, active: (Int) -> Bool) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var start: Int?
        for frame in frames {
            if active(frame) {
                if start == nil { start = frame }
            } else if let first = start {
                runs.append(first..<frame)
                start = nil
            }
        }
        if let start { runs.append(start..<frames.upperBound) }
        return runs
    }

    private static func bridge(
        _ runs: [Range<Int>], gap: Int, allows: (Int) -> Bool
    ) -> [Range<Int>] {
        var merged: [Range<Int>] = []
        for run in runs {
            if let previous = merged.last, run.lowerBound - previous.upperBound <= gap,
               (previous.upperBound..<run.lowerBound).allSatisfy(allows) {
                merged[merged.count - 1] = previous.lowerBound..<run.upperBound
            } else {
                merged.append(run)
            }
        }
        return merged
    }

    static func rmsFloor(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0.001 }
        return min(0.001, max(1e-4, 0.02 * turnPercentile(sorted: values.sorted(), fraction: 0.90)))
    }

    func prepare(audio: TurnAudio, checkCancel: () throws -> Void) throws
        -> (turns: [DiarizationTurn], windows: [TurnWindow]) {
        let rms = try windows.map { try audio.rms($0.frames, checkCancel: checkCancel) }
        let floor = Self.rmsFloor(rms)
        // NumPy compares the Float32 window array against a Float32 scalar threshold.
        let physicalFloor = Float(floor)
        var selected = zip(windows, rms).compactMap { Float($1) >= physicalFloor ? $0 : nil }
        var turns = physical
        for run in overflow {
            guard try audio.rms(run, checkCancel: checkCancel) >= floor else { continue }
            let turnID = turns.count
            turns.append(DiarizationTurn(frames: run, slot: 8))
            var start = run.lowerBound
            while start < run.upperBound {
                var end = min(start + 88, run.upperBound)
                if run.upperBound - end < 15 { end = run.upperBound }
                let chunk = start..<end
                if try audio.rms(chunk, checkCancel: checkCancel) >= floor {
                    selected.append(TurnWindow(frames: chunk, turn: turnID))
                }
                start = end
            }
        }
        return (turns, selected)
    }
}

func turnPercentile(sorted: [Double], fraction: Double) -> Double {
    let rank = fraction * Double(sorted.count - 1)
    let low = Int(rank)
    let high = min(low + 1, sorted.count - 1)
    return sorted[low] + (sorted[high] - sorted[low]) * (rank - Double(low))
}

struct TurnAudio {
    let reader: PCMReader

    init(_ url: URL) throws {
        reader = try PCMReader(url, block: 160_000)
    }

    private func sampleRange(_ frames: Range<Int>) -> Range<Int> {
        let start = min(reader.count, frames.lowerBound * 1280)
        let end = min(reader.count, frames.upperBound * 1280)
        return start..<end
    }

    func loadAudioChunk(_ frames: Range<Int>) throws -> [Float] {
        let range = sampleRange(frames)
        guard range.count >= 10 * 1280 else { return [] }
        reader.file.framePosition = Int64(range.lowerBound)
        return try reader.read(frames: range.count) ?? []
    }

    func rms(_ frames: Range<Int>, checkCancel: () throws -> Void) throws -> Double {
        let range = sampleRange(frames)
        guard !range.isEmpty else {
            try checkCancel()
            return 0
        }
        reader.file.framePosition = Int64(range.lowerBound)

        // Split reads at the same nodes as the Float32 NumPy reduction.
        func energy(_ count: Int) throws -> Float {
            if count <= reader.block {
                try checkCancel()
                let samples = try reader.read(frames: count) ?? []
                return Self.squaredSum(samples, in: samples.indices)
            }
            let left = Self.split(count)
            return try energy(left) + energy(count - left)
        }
        return try Double((energy(range.count) / Float(range.count)).squareRoot())
    }

    private static func split(_ count: Int) -> Int {
        let half = count / 2
        return half - half % 8
    }

    private static func squaredSum(_ samples: [Float], in indices: Range<Int>) -> Float {
        let start = indices.lowerBound
        let end = indices.upperBound
        if indices.count > 128 {
            let middle = start + split(indices.count)
            return squaredSum(samples, in: start..<middle) + squaredSum(samples, in: middle..<end)
        }

        func square(_ i: Int) -> Float { samples[i] * samples[i] }
        var i = start
        var sum: Float = 0
        if indices.count >= 8 {
            func powers(_ base: Int) -> SIMD8<Float> {
                SIMD8(square(base), square(base + 1), square(base + 2), square(base + 3),
                      square(base + 4), square(base + 5), square(base + 6), square(base + 7))
            }
            var lanes = powers(start)
            i += 8
            while i + 8 <= end {
                lanes += powers(i)
                i += 8
            }
            let low = (lanes[0] + lanes[1]) + (lanes[2] + lanes[3])
            let high = (lanes[4] + lanes[5]) + (lanes[6] + lanes[7])
            sum = low + high
        }
        for tail in i..<end { sum += square(tail) }
        return sum
    }
}
