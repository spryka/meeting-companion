// Offline slot-conditioned eDIAR. Adapted from eDIAR dd98ae3e (Apache-2.0).
import Accelerate
import Foundation

private func normalizedMean(_ rows: [[Double]], indices: [Int]) -> [Double] {
    var mean = Array(repeating: 0.0, count: rows[0].count)
    for index in indices {
        for d in mean.indices { mean[d] += rows[index][d] }
    }
    mean = mean.map { $0 / Double(indices.count) }
    let norm = sqrt(vDSP.dot(mean, mean)) + 1e-12
    return mean.map { $0 / norm }
}

private func slotCenters(
    _ rows: [[Double]], indices: [Int], saturated: Bool, checkCancel: () throws -> Void
) throws -> [[Double]] {
    var best = [normalizedMean(rows, indices: indices)]
    guard saturated else { return best }
    let samples = indices.map { rows[$0] }
    let single = samples.map { $0.map(Float.init) }
    let minCount = max(25, Double(samples.count) * 0.15)
    for k in 2...4 {
        var winner: [[Double]]?
        var bestLoss = Double.infinity
        for seed in UInt32(42)...44 {
            let trial = try eMeans(single, clusters: k, seed: seed, checkCancel: checkCancel).map { row -> [Double] in
                let values = row.map(Double.init)
                let norm = sqrt(vDSP.dot(values, values)) + 1e-12
                return values.map { $0 / norm }
            }
            var separated = true
            for a in trial.indices {
                for b in 0..<a where vDSP.dot(trial[a], trial[b]) >= 0.55 { separated = false }
            }
            guard separated else { continue }
            var counts = Array(repeating: 0, count: k)
            var loss = 0.0
            for row in samples {
                let similarities = trial.map { vDSP.dot(row, $0) }
                let cluster = bestIndex(similarities)
                counts[cluster] += 1
                loss += 1 - similarities[cluster]
            }
            if Double(counts.min()!) >= minCount && loss < bestLoss {
                winner = trial
                bestLoss = loss
            }
        }
        guard let winner else { break }
        best = winner
    }
    return best
}

private func merge(_ centers: [[Double]], tags: [Int], masks: [Int], slotCounts: [Int]) -> [Int] {
    let slots = slotCounts.count
    var coactivity = Array(repeating: Array(repeating: 0, count: slots), count: slots)
    for mask in masks where mask.nonzeroBitCount > 1 {
        let active = (0..<slots).filter { (mask & (1 << $0)) != 0 }
        for a in active {
            for b in active { coactivity[a][b] += 1 }
        }
    }
    var labels = Array(centers.indices)
    while true {
        let groups = Dictionary(grouping: centers.indices, by: { labels[$0] })
        // Python dict traversal follows the first centroid belonging to each group.
        let order = groups.keys.sorted { groups[$0]!.first! < groups[$1]!.first! }
        let means = order.map { normalizedMean(centers, indices: groups[$0]!) }
        let groupTags = order.map { Set(groups[$0]!.map { tags[$0] }) }
        var best = 0.62
        var pair: (Int, Int)?
        for a in order.indices {
            for b in order.indices.dropFirst(a + 1) {
                guard groupTags[a].isDisjoint(with: groupTags[b]) else { continue }
                let overlaps = groupTags[a].contains { x in
                    groupTags[b].contains { y in
                        Double(coactivity[x][y]) / (Double(min(slotCounts[x], slotCounts[y])) + 1e-9) > 0.12
                    }
                }
                guard !overlaps else { continue }
                let similarity = vDSP.dot(means[a], means[b])
                if similarity > best {
                    best = similarity
                    pair = (order[a], order[b])
                }
            }
        }
        guard let (first, second) = pair else { return labels }
        for i in labels.indices where labels[i] == second { labels[i] = first }
    }
}

enum EDIARClustering {
    static let slots = 8
    static let embeddingWidth = 256

    static func fit(
        embeddings: [Float], probabilities: [Float], partialFramePeak: Float = 0, checkCancel: () throws -> Void
    ) throws -> [DiarizationInterval] {
        try checkCancel()
        guard embeddings.count.isMultiple(of: embeddingWidth), probabilities.count.isMultiple(of: slots),
              embeddings.allSatisfy(\.isFinite),
              partialFramePeak.isFinite, (0...1).contains(partialFramePeak),
              probabilities.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
            throw PipelineError("eDIAR вернул некорректные признаки")
        }
        let total = min(embeddings.count / embeddingWidth, probabilities.count / slots)
        if total == 0 {
            guard Double(partialFramePeak) <= 0.4, !probabilities.contains(where: { Double($0) > 0.4 }) else {
                throw PipelineError("Слишком мало признаков eDIAR для обнаруженной речи")
            }
            return []
        }
        let frames = try label(embeddings: embeddings, probabilities: probabilities, count: total, checkCancel: checkCancel)
        try checkCancel()
        let intervals = Self.intervals(from: frames)
        if intervals.isEmpty {
            // The rescue step can legitimately reject weak activity in embedded frames.
            let end = total * slots
            let lostSpeech = Double(partialFramePeak) > 0.55 || probabilities[end...].contains { Double($0) > 0.4 }
            let primarySpeech = probabilities[..<end].contains { Double($0) > 0.55 }
            guard !lostSpeech, !primarySpeech else {
                throw PipelineError("eDIAR не разметил обнаруженную речь")
            }
        }
        return intervals
    }

    private static func label(
        embeddings: [Float], probabilities: [Float], count total: Int, checkCancel: () throws -> Void
    ) throws -> [[Int]] {
        let rows = (0..<total).map { t in embeddings[t * 256..<(t + 1) * 256].map(Double.init) }
        var masks = (0..<total).map { t in
            (0..<slots).reduce(0) { mask, s in
                Double(probabilities[t * slots + s]) > 0.55 ? mask | (1 << s) : mask
            }
        }
        let saturated = (0..<slots).allSatisfy { s in masks.count { $0 & (1 << s) != 0 } >= 25 }
        let vad = saturated ? 0.15 : 0.4
        let rescueCos = saturated ? 0.5 : 0.55
        var rescued = Array(repeating: false, count: total)
        for t in masks.indices where masks[t] == 0 {
            let row = Array(probabilities[t * slots..<(t + 1) * slots])
            let best = bestIndex(row)
            if Double(row[best]) > vad {
                masks[t] = 1 << best
                rescued[t] = true
            }
        }
        let active = (0..<slots).map { s in masks.indices.filter { masks[$0] & (1 << s) != 0 } }
        let counts = active.map(\.count)
        var frames = Array(repeating: [Int](), count: total)
        guard counts.contains(where: { $0 > 0 }) else {
            return frames
        }

        var centers: [[Double]] = []
        var tags: [Int] = []
        for s in 0..<slots {
            try checkCancel()
            let solo = active[s].filter { masks[$0].nonzeroBitCount == 1 }
            if solo.count >= 25 {
                let fitted = try slotCenters(rows, indices: solo, saturated: saturated, checkCancel: checkCancel)
                centers.append(contentsOf: fitted)
                tags.append(contentsOf: repeatElement(s, count: fitted.count))
            } else if active[s].count >= 4 {
                centers.append(normalizedMean(rows, indices: active[s]))
                tags.append(s)
            }
        }
        if centers.isEmpty {
            let slot = bestIndex(counts)
            centers = [normalizedMean(rows, indices: active[slot])]
            tags = [slot]
        }
        let groups = merge(centers, tags: tags, masks: masks, slotCounts: counts)
        for s in 0..<slots where !active[s].isEmpty {
            try checkCancel()
            let candidates = tags.indices.filter { tags[$0] == s }
            guard !candidates.isEmpty else {
                let mean = normalizedMean(rows, indices: active[s])
                let fallback = bestIndex(centers.map { vDSP.dot(mean, $0) })
                for t in active[s] { frames[t].append(groups[fallback]) }
                continue
            }
            let scores = active[s].map { t in candidates.map { vDSP.dot(rows[t], centers[$0]) } }
            for i in scores.indices {
                let t = active[s][i]
                guard !rescued[t] || scores[i].max()! >= rescueCos else { continue }
                let selected: Int
                if candidates.count == 1 {
                    selected = 0
                } else {
                    let neighborhood = max(i - 2, 0)...min(i + 2, scores.count - 1)
                    selected = bestIndex(candidates.indices.map { c in
                        neighborhood.reduce(0.0) { $0 + scores[$1][c] / 5 }
                    })
                }
                frames[t].append(groups[candidates[selected]])
            }
        }
        var occurrences: [Int: Int] = [:]
        for labels in frames {
            for label in Set(labels) { occurrences[label, default: 0] += 1 }
        }
        let keep = occurrences.keys.filter { occurrences[$0]! >= 4 }.sorted()
        if !keep.isEmpty, keep.count != occurrences.count {
            let groupMeans = Dictionary(uniqueKeysWithValues: occurrences.keys.map { label in
                (label, normalizedMean(centers, indices: groups.indices.filter { groups[$0] == label }))
            })
            let remap = Dictionary(uniqueKeysWithValues: occurrences.keys.map { label in
                let best = bestIndex(keep.map { vDSP.dot(groupMeans[label]!, groupMeans[$0]!) })
                return (label, keep.contains(label) ? label : keep[best])
            })
            frames = frames.map { Array(Set($0.map { remap[$0]! })).sorted() }
        }
        return frames
    }
    static func intervals(from frames: [[Int]]) -> [DiarizationInterval] {
        var open: [Int: Range<Int>] = [:]
        var result: [DiarizationInterval] = []
        func append(_ speaker: Int, _ range: Range<Int>) {
            result.append(DiarizationInterval(start: Double(range.lowerBound) * 0.08,
                                               end: Double(range.upperBound) * 0.08, speaker: speaker))
        }
        for (frame, labels) in frames.enumerated() {
            // A gap of two or more 80 ms frames separates two intervals.
            for (speaker, range) in open where frame - range.upperBound >= 2 {
                append(speaker, range)
                open.removeValue(forKey: speaker)
            }
            for speaker in labels {
                open[speaker] = (open[speaker]?.lowerBound ?? frame)..<(frame + 1)
            }
        }
        for (speaker, range) in open { append(speaker, range) }
        return result.sorted { ($0.start, $0.end, $0.speaker) < ($1.start, $1.end, $1.speaker) }
    }
}
