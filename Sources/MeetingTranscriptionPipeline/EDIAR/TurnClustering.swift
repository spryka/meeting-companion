import Accelerate
import Foundation

struct TurnEmbedding {
    let window: TurnWindow
    let vector: [Float]
}

enum TurnClustering {
    static func fit(
        probabilities: [Float], partialFramePeak: Float, duration: Double, url: URL,
        checkCancel: () throws -> Void, embed: ([Float]) throws -> [Float]
    ) throws -> [DiarizationInterval] {
        try checkCancel()
        guard (0...1).contains(partialFramePeak), duration.isFinite, duration >= 0 else {
            throw PipelineError("Некорректная длительность или частичный кадр Nemotron")
        }
        let segments = try TurnSegmentation(probabilities: probabilities, checkCancel: checkCancel)
        let audio: TurnAudio
        let prepared: (turns: [DiarizationTurn], windows: [TurnWindow])
        do {
            audio = try TurnAudio(url)
            prepared = try segments.prepare(audio: audio, checkCancel: checkCancel)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PipelineError("Некорректный PCM для Nemotron + WeSpeaker: \(error)")
        }
        var embeddings: [TurnEmbedding] = []
        for window in prepared.windows {
            try checkCancel()
            let samples: [Float]
            do { samples = try audio.loadAudioChunk(window.frames) }
            catch { throw PipelineError("Не удалось прочитать PCM для Nemotron + WeSpeaker: \(error)") }
            if !samples.isEmpty {
                let vector = try embed(samples)
                guard vector.count == 256, vector.allSatisfy(\.isFinite) else {
                    throw PipelineError("Некорректный эмбеддинг WeSpeaker")
                }
                embeddings.append(TurnEmbedding(window: window, vector: vector))
            }
        }

        let turns: [DiarizationTurn]
        let labels: [Int]
        if let assigned = try assign(turns: prepared.turns, embeddings: embeddings,
                                     activeSlots: segments.activeSlots, checkCancel: checkCancel) {
            (turns, labels) = (prepared.turns, assigned)
        } else if segments.unmerged.isEmpty {
            (turns, labels) = (prepared.turns, [Int](repeating: 0, count: prepared.turns.count))
        } else {
            (turns, labels) = (segments.unmerged, segments.unmerged.map(\.slot))
        }

        let clipped = zip(turns, labels).compactMap { turn, label -> DiarizationInterval? in
            let start = Double(turn.frames.lowerBound) * 0.08
            let end = min(duration, Double(turn.frames.upperBound) * 0.08)
            guard start < end else { return nil }
            return DiarizationInterval(start: start, end: end, speaker: label)
        }
        if clipped.isEmpty && (segments.activeSlots > 0 || partialFramePeak > (probabilities.isEmpty ? 0.4 : 0.55)) {
            throw PipelineError("Nemotron + WeSpeaker потерял обнаруженную речь Nemotron")
        }
        let compact = Dictionary(uniqueKeysWithValues: Set(clipped.map(\.speaker)).sorted().enumerated().map { ($1, $0) })
        try checkCancel()
        return clipped.map {
            DiarizationInterval(start: $0.start, end: $0.end, speaker: compact[$0.speaker]!)
        }.sorted { ($0.start, $0.end, $0.speaker) < ($1.start, $1.end, $1.speaker) }
    }

    private struct Summary {
        var duration = 0.0
        var vector = [Double](repeating: 0, count: 256)
    }

    private struct Cluster {
        let ids: [Int]
        let duration: Double
        let centroid: [Double]
        let dominantSlot: Int?
    }

    static func assign(
        turns: [DiarizationTurn], embeddings: [TurnEmbedding], activeSlots: Int,
        checkCancel: () throws -> Void
    ) throws -> [Int]? {
        try checkCancel()
        guard !embeddings.isEmpty else { return nil }

        var summaries = [Summary](repeating: Summary(), count: turns.count)
        func add(_ embedding: TurnEmbedding) {
            let id = embedding.window.turn
            let duration = Double(embedding.window.frames.count) * 0.08
            summaries[id].duration += duration
            for (dim, value) in embedding.vector.enumerated() {
                summaries[id].vector[dim] += duration * Double(value)
            }
        }
        for embedding in embeddings where embedding.window.frames.count >= 12 {
            try checkCancel()
            add(embedding)
        }
        // A short window is a fallback for a turn with no longer window.
        for embedding in embeddings where summaries[embedding.window.turn].duration == 0 {
            try checkCancel()
            add(embedding)
        }

        var valid: [Int] = []
        for id in summaries.indices where summaries[id].duration > 0 {
            let vector = summaries[id].vector
            let norm = turnDot(vector, vector).squareRoot()
            if norm > 1e-9 {
                summaries[id].vector = vector.map { $0 / norm }
                valid.append(id)
            }
        }
        guard !valid.isEmpty else { return nil }
        var core = valid.filter { summaries[$0].duration >= 2.0 }
        var periphery = valid.filter { summaries[$0].duration < 2.0 }
        if core.isEmpty {
            core = valid
            periphery = []
        }

        let coreSlots = Set(core.map { turns[$0].slot })
        let singlePhysicalCoreSlot = coreSlots.count <= 1 && coreSlots.allSatisfy { $0 < 8 }
        if singlePhysicalCoreSlot && core.count < 4 { return [Int](repeating: 0, count: turns.count) }
        var linkage = try TurnLinkage(vectors: core.map { summaries[$0].vector }, checkCancel: checkCancel)
        if singlePhysicalCoreSlot, try linkage.matchesSingleSpeaker(checkCancel: checkCancel) {
            return [Int](repeating: 0, count: turns.count)
        }
        var labels = try linkage.cut(durations: core.map { summaries[$0].duration }, checkCancel: checkCancel)

        func compact() -> [Cluster] {
            let keys = Set(labels).sorted()
            let lookup = Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($1, $0) })
            var membership = [[Int]](repeating: [], count: keys.count)
            for i in labels.indices {
                labels[i] = lookup[labels[i]]!
                membership[labels[i]].append(core[i])
            }
            return membership.map { ids in
                var centroid = [Double](repeating: 0, count: 256)
                var duration = 0.0
                var bySlot = [Double](repeating: 0, count: 8)
                var slotsInOrder: [Int] = []
                for id in ids {
                    let summary = summaries[id]
                    let slot = turns[id].slot
                    duration += summary.duration
                    if slot < 8 {
                        if bySlot[slot] == 0 { slotsInOrder.append(slot) }
                        bySlot[slot] += summary.duration
                    }
                    for d in centroid.indices { centroid[d] += summary.duration * summary.vector[d] }
                }
                let physicalDuration = slotsInOrder.reduce(0.0) { $0 + bySlot[$1] }
                let dominant = slotsInOrder.max { bySlot[$0] < bySlot[$1] }
                    .flatMap { bySlot[$0] / physicalDuration >= 0.70 ? $0 : nil }
                let norm = max(turnDot(centroid, centroid).squareRoot(), 1e-12)
                return Cluster(ids: ids, duration: duration, centroid: centroid.map { $0 / norm }, dominantSlot: dominant)
            }
        }

        func merge(_ drop: Int, into keep: Int) -> [Cluster] {
            for i in labels.indices where labels[i] == drop { labels[i] = keep }
            return compact()
        }

        var clusters = compact()
        while clusters.count > 1 {
            try checkCancel()
            let small = clusters.indices.filter { clusters[$0].duration < 4.0 }
            let big = clusters.indices.filter { clusters[$0].duration >= 4.0 }
            var best = -Double.infinity
            var pair: (Int, Int)?
            for i in small {
                let isShortSingleton = clusters[i].ids.count == 1 && clusters[i].duration < 3.0
                for j in big {
                    let score = turnDot(clusters[i].centroid, clusters[j].centroid)
                    let sameSlot = isShortSingleton
                        && clusters[i].dominantSlot != nil
                        && clusters[i].dominantSlot == clusters[j].dominantSlot
                    let threshold = sameSlot ? 0.28 : 0.42
                    // Keep the first matching target for ties on the same small cluster, and the last small cluster across ties.
                    if score >= threshold && (score > best || (score == best && pair != nil && pair!.0 < i)) {
                        best = score
                        pair = (i, j)
                    }
                }
            }
            guard let (drop, keep) = pair else { break }
            clusters = merge(drop, into: keep)
        }

        while clusters.count > 1 {
            try checkCancel()
            var best = -Double.infinity
            var pair: (Int, Int)?
            for i in clusters.indices {
                try checkCancel()
                for j in (i + 1)..<clusters.count {
                    let a = clusters[i], b = clusters[j]
                    let score = turnDot(a.centroid, b.centroid)
                    if score > best && (score >= 0.65 || (score >= 0.53 && interleavedShard(a, b, turns: turns))) {
                        best = score
                        pair = (i, j)
                    }
                }
            }
            guard let (keep, drop) = pair else { break }
            clusters = merge(drop, into: keep)
        }

        var changed = false
        for c in clusters.indices where clusters[c].duration < 3.0 {
            try checkCancel()
            let positions = labels.indices.filter { labels[$0] == c }
            guard positions.count == 1, let pos = positions.first else { continue }
            let turn = turns[core[pos]]
            guard turn.slot < 8 else { continue }
            var previous: (gap: Int, label: Int)?
            var next: (gap: Int, label: Int)?
            for i in core.indices where i != pos && turns[core[i]].slot == turn.slot {
                let other = turns[core[i]].frames
                let before = turn.frames.lowerBound - other.upperBound
                let after = other.lowerBound - turn.frames.upperBound
                if before >= 0 && before < (previous?.gap ?? Int.max) { previous = (before, labels[i]) }
                if after >= 0 && after < (next?.gap ?? Int.max) { next = (after, labels[i]) }
            }
            if let previous, let next, previous.label == next.label,
               Double(max(previous.gap, next.gap)) * 0.08 <= 15 {
                labels[pos] = previous.label
                changed = true
            }
        }
        if changed { clusters = compact() }

        var assigned = [Int](repeating: -1, count: turns.count)
        for (i, label) in zip(core, labels) { assigned[i] = label }
        for i in periphery {
            try checkCancel()
            let threshold = summaries[i].duration < 0.96 ? 0.50 : 0.35
            if let best = bestMatch(summaries[i].vector, in: clusters.indices, clusters: clusters), best.score >= threshold {
                assigned[i] = best.index
            }
        }
        // Hard assignments remain valid even if equal labels overlap.
        let anchors = assigned.indices.filter { assigned[$0] >= 0 }
        let sameSlot = Dictionary(grouping: anchors) { turns[$0].slot }
        for i in turns.indices where assigned[i] < 0 {
            try checkCancel()
            let turn = turns[i]
            func gap(_ j: Int) -> Int { abs(turns[j].midpointTwice - turn.midpointTwice) }
            func nearest(_ candidates: [Int]) -> Int? { candidates.min { gap($0) < gap($1) } }
            if turn.slot < 8, let local = nearest(sameSlot[turn.slot] ?? []),
               activeSlots < 8 || gap(local) <= 3000 {
                assigned[i] = assigned[local]
            } else if let global = nearest(anchors) {
                assigned[i] = assigned[global]
            }
        }
        return assigned
    }

    private static func bestMatch(
        _ vector: [Double], in candidates: some Sequence<Int>, clusters: [Cluster]
    ) -> (index: Int, score: Double)? {
        var best: (index: Int, score: Double)?
        for i in candidates {
            let score = turnDot(vector, clusters[i].centroid)
            if score > (best?.score ?? -.infinity) { best = (i, score) }
        }
        return best
    }

    private static func interleavedShard(_ a: Cluster, _ b: Cluster, turns: [DiarizationTurn]) -> Bool {
        guard let slot = a.dominantSlot, slot == b.dominantSlot else { return false }
        let small = min(a.duration, b.duration)
        guard small <= 20, small / max(a.duration, b.duration) <= 0.15 else { return false }
        let sequence = (a.ids.map { (turns[$0].frames.lowerBound, 0) }
                        + b.ids.map { (turns[$0].frames.lowerBound, 1) }).sorted { $0 < $1 }
        return zip(sequence, sequence.dropFirst()).count { $0.1 != $1.1 } >= 2
    }
}

private func turnDot(_ lhs: [Double], _ rhs: [Double]) -> Double {
    var result = 0.0
    vDSP_dotprD(lhs, 1, rhs, 1, &result, vDSP_Length(lhs.count))
    return result
}

struct TurnLinkage {
    private(set) var matrix: [Double]
    private let count: Int

    init(vectors: [[Double]], checkCancel: () throws -> Void) throws {
        try checkCancel()
        count = vectors.count
        matrix = [Double](repeating: 0, count: count * count)
        guard let dimension = vectors.first?.count, count > 0 else { return }
        let flat = vectors.flatMap { $0 }
        let n = vDSP_Length(count)
        let d = vDSP_Length(dimension)
        var transposed = [Double](repeating: 0, count: flat.count)
        vDSP_mtransD(flat, 1, &transposed, 1, d, n)
        let rowCount = count
        try matrix.withUnsafeMutableBufferPointer { output in
            try flat.withUnsafeBufferPointer { vectors in
                for row in stride(from: 0, to: rowCount, by: 32) {
                    try checkCancel()
                    let blockRows = vDSP_Length(min(32, rowCount - row))
                    vDSP_mmulD(vectors.baseAddress! + row * dimension, 1, transposed, 1,
                               output.baseAddress! + row * rowCount, 1, blockRows, n, d)
                }
            }
        }
    }

    func matchesSingleSpeaker(checkCancel: () throws -> Void) throws -> Bool {
        var similarities: [Double] = []
        similarities.reserveCapacity(count * (count - 1) / 2)
        for i in 0..<count {
            try checkCancel()
            similarities.append(contentsOf: matrix[(i * count + i + 1)..<((i + 1) * count)])
        }
        similarities.sort()
        try checkCancel()
        return turnPercentile(sorted: similarities, fraction: 0.10) >= 0.35
    }

    mutating func cut(durations: [Double], checkCancel: () throws -> Void) throws -> [Int] {
        for i in 0..<count {
            try checkCancel()
            matrix[i * count + i] = .infinity
            for j in (i + 1)..<count {
                let distance = 1 - min(1, max(-1, matrix[i * count + j]))
                matrix[i * count + j] = distance
                matrix[j * count + i] = distance
            }
        }
        var parent = Array(0..<count)
        var weights = durations.map { min(10, max(1.5, $0)) }
        var alive = [Bool](repeating: true, count: count)
        func nearest(in row: Int, matrix: [Double]) -> Int {
            var best = row
            for col in (row + 1)..<count where matrix[row * count + col] < matrix[row * count + best] {
                best = col
            }
            return best
        }
        var nearestColumn = (0..<count).map { nearest(in: $0, matrix: matrix) }
        while true {
            try checkCancel()
            var best = 0.50
            var pair: (Int, Int)?
            for i in 0..<count where alive[i] {
                let j = nearestColumn[i]
                let distance = matrix[i * count + j]
                if distance < best {
                    best = distance
                    pair = (i, j)
                }
            }
            guard let (keep, drop) = pair else { break }
            let total = weights[keep] + weights[drop]
            parent[drop] = keep
            alive[drop] = false
            for i in 0..<count {
                if alive[i] && i != keep {
                    let distance = (weights[keep] * matrix[keep * count + i]
                                    + weights[drop] * matrix[drop * count + i]) / total
                    matrix[keep * count + i] = distance
                    matrix[i * count + keep] = distance
                }
                matrix[drop * count + i] = .infinity
                matrix[i * count + drop] = .infinity
            }
            weights[keep] = total
            for i in 0..<count where alive[i] {
                let j = nearestColumn[i]
                if i == keep || j == keep || j == drop {
                    nearestColumn[i] = nearest(in: i, matrix: matrix)
                } else if i < keep {
                    let updated = matrix[i * count + keep]
                    let previous = matrix[i * count + j]
                    if updated < previous || (updated == previous && keep < j) { nearestColumn[i] = keep }
                }
            }
        }
        var compact: [Int: Int] = [:]
        return parent.indices.map { index in
            var root = index
            while parent[root] != root { root = parent[root] }
            if let label = compact[root] { return label }
            let label = compact.count
            compact[root] = label
            return label
        }
    }
}
