// Swift port of the single-process, spherical NumPy e-means recipe.
// Upstream: Meta Platforms, Inc. and affiliates, Faiss E-means (MIT).
import Accelerate
import Foundation

// NumPy RandomState's MT19937, including the bounded draws used by permutation.
private struct RandomState {
    private var words: [UInt32]
    private var index = 624

    init(_ seed: UInt32) {
        words = [seed]
        for i in 1..<624 {
            let last = words[i - 1]
            words.append(1812433253 &* (last ^ (last >> 30)) &+ UInt32(i))
        }
    }

    private mutating func next() -> UInt32 {
        if index == 624 {
            for i in words.indices {
                let word = (words[i] & 0x80000000) | (words[(i + 1) % 624] & 0x7fffffff)
                words[i] = words[(i + 397) % 624] ^ (word >> 1) ^ ((word & 1) == 0 ? 0 : 0x9908b0df)
            }
            index = 0
        }
        var word = words[index]
        index += 1
        word ^= word >> 11
        word ^= (word << 7) & 0x9d2c5680
        word ^= (word << 15) & 0xefc60000
        return word ^ (word >> 18)
    }

    mutating func permutation(_ n: Int) -> [Int] {
        var order = Array(0..<n)
        for i in order.indices.reversed() where i > 0 {
            let upper = UInt32(i)
            let mask = UInt32.max >> upper.leadingZeroBitCount
            var draw = next() & mask
            while draw > upper { draw = next() & mask }
            order.swapAt(i, Int(draw))
        }
        return order
    }

    mutating func uniform() -> Double {
        let a = Double(next() >> 5)
        let b = Double(next() >> 6)
        return (a * 67108864 + b) / 9007199254740992
    }
}

private func nearestPowerOfTwo(_ value: Double) -> Int {
    if value <= 1 { return 1 }
    let low = pow(2, floor(log2(value)))
    let high = 2 * low
    return Int(value / low < high / value ? low : high)
}

private func unit(_ row: [Float]) -> [Float] {
    let maximum = row.map(abs).max() ?? 0
    guard maximum > 0 else { return row }
    let scaled = row.map { $0 / maximum }
    let norm = sqrt(vDSP.dot(scaled, scaled))
    return scaled.map { $0 / norm }
}

func bestIndex<T: Comparable>(_ values: [T]) -> Int {
    var best = 0
    for i in values.indices.dropFirst() where values[i] > values[best] { best = i }
    return best
}

func eMeans(_ rows: [[Float]], clusters k: Int, seed: UInt32, checkCancel: () throws -> Void) throws -> [[Float]] {
    let n = rows.count
    let d = rows[0].count
    let epochs = 5
    let batch = min(n, nearestPowerOfTwo(Double(n) / 2),
                    nearestPowerOfTwo(0.035134 * pow(Double(k), 0.134749) *
                                      pow(Double(n), 0.876473) * pow(Double(epochs), 0.813344)))
    let alpha0 = min(1, max(0.0001, 0.8244 * pow(Double(k), -0.4617) *
                            pow(Double(batch), 0.9003) * pow(Double(n), -0.4498) *
                            pow(Double(epochs), -0.1057)))
    let steps = epochs * ((n + batch - 1) / batch)
    var initRNG = RandomState(seed)
    var splitRNG = RandomState(seed)
    var centers = initRNG.permutation(n).prefix(k).map { unit(rows[$0]) }
    var usage = Array(repeating: Float(1.0 / 65536), count: k)
    let zero = Array(repeating: Array(repeating: Float(0), count: d), count: k)
    var closingSums = zero
    var closingCounts = Array(repeating: 0, count: k)
    var step = 0
    for epoch in 0..<epochs {
        var rng = RandomState(seed &* 1000003 &+ UInt32(epoch))
        let order = rng.permutation(n)
        for start in stride(from: 0, to: n, by: batch) {
            try checkCancel()
            let normalized = centers.map(unit)
            var sums = zero
            var counts = Array(repeating: 0, count: k)
            for index in order[start..<min(start + batch, n)] {
                let row = rows[index]
                let best = bestIndex(normalized.map { vDSP.dot(row, $0) })
                counts[best] += 1
                for i in 0..<d { sums[best][i] += row[i] }
            }
            let alpha = Float(alpha0 * (0.1 + 0.45 * (1 + cos(.pi * Double(step) / Double(steps)))))
            for c in 0..<k {
                if epoch == epochs - 1 {
                    closingCounts[c] += counts[c]
                    for i in 0..<d { closingSums[c][i] += sums[c][i] }
                }
                if alpha != 1 { usage[c] *= 1 - alpha }
                guard counts[c] > 0 else { continue }
                let count = Float(counts[c])
                let contribution = alpha * count
                let mass = (alpha == 1 ? 0 : usage[c]) + contribution
                let weight = contribution / mass
                for i in 0..<d {
                    let mean = sums[c][i] / count
                    centers[c][i] = weight == 1 ? mean : centers[c][i] + weight * (mean - centers[c][i])
                }
                usage[c] = mass
            }
            step += 1
            if step % 5 == 0 {
                revive(&centers, &usage, using: &splitRNG)
            }
        }
    }
    return (0..<k).map { c in
        guard closingCounts[c] > 0 else { return unit(centers[c]) }
        // Upstream divides the FP32 sums by FP32 counts before projecting.
        return unit(closingSums[c].map { $0 / Float(closingCounts[c]) })
    }
}

private func revive(_ centers: inout [[Float]], _ usage: inout [Float], using rng: inout RandomState) {
    let threshold = usage.reduce(0, +) * 0.1 / Float(usage.count)
    let unused = usage.indices.filter { usage[$0] < threshold }
    let donors = usage.indices.filter { usage[$0] >= threshold && usage[$0] > 0 }
    guard !unused.isEmpty, !donors.isEmpty else { return }
    let draws = usage.map { _ in max(rng.uniform(), Double.leastNormalMagnitude) }
    let ranked = donors.map { donor in
        (donor, log(Double(usage[donor])) - log(-log(draws[donor])))
    }.sorted { $0.1 == $1.1 ? $0.0 > $1.0 : $0.1 > $1.1 }
    for (target, (donor, _)) in zip(unused, ranked) {
        let center = centers[donor]
        usage[donor] /= 2
        usage[target] = usage[donor]
        for i in center.indices {
            let offset: Float = i.isMultiple(of: 2) ? 0.0001 : -0.0001
            centers[donor][i] = center[i] * (1 - offset)
            centers[target][i] = center[i] * (1 + offset)
        }
        if centers[donor] == centers[target] { centers[target][0] = centers[target][0].nextUp }
    }
}
