import Accelerate
import Foundation

/// D1v2b-qbf-multitap. Intervals use half-open 10 ms frame indices on the host timeline.
enum EchoRouteDetector {
    fileprivate static let frame = 160
    fileprivate static let sub = 6400
    fileprivate static let pad = 8000
    fileprivate static let tol = 96

    static func intervals(
        host: URL, remote: URL, checkCancel: @escaping @Sendable () throws -> Void = {}
    ) throws -> [Range<Int>] {
        try checkCancel()
        let captured = try PCMReader(host, block: sub + pad)
        let render = try PCMReader(remote, block: sub)
        guard captured.count == render.count else { throw PipelineAudioError("дорожки детектора имеют разную длину") }
        guard captured.count > 0 else { return [] }
        let dsp = try EchoRouteDSP()
        var tracker = RouteTracker(frameCount: (captured.count + frame - 1) / frame)
        var hostWindow = [Float](repeating: 0, count: pad)
        var previous: Block?
        var ring: [Int] = []

        while true {
            try checkCancel()
            guard let audio = try render.next() else { break }
            let start = render.decodedFrames - audio.count
            let needed = min(captured.count, start + sub + pad) - captured.decodedFrames
            if let more = try captured.read(frames: needed) { hostWindow.append(contentsOf: more) }

            let remoteWindow = padded(audio, to: sub)
            let power = stride(from: 0, to: sub, by: frame).map { offset in
                var meanSquare: Float = 0
                remoteWindow.withUnsafeBufferPointer {
                    vDSP_measqv($0.baseAddress! + offset, 1, &meanSquare, vDSP_Length(frame))
                }
                return sqrt(meanSquare)
            }
            let sortedPower = power.sorted()
            let threshold = max(Float(0.0018), (sortedPower[37] * 0.95 + sortedPower[38] * 0.05) * 0.035)
            let activity = power.map { $0 >= threshold }
            let block = Block(index: start / sub, count: audio.count, remote: remoteWindow, activity: activity)
            if block.activeCount >= 6 {
                let localHost = padded(Array(hostWindow.suffix(from: previous == nil ? 0 : sub)), to: sub + 2 * pad)
                let localRemote = EchoRouteDSP.center(remoteWindow)
                let curve = dsp.gcc(host: localHost, remote: localRemote)
                let stats = dsp.evaluate(host: localHost, remote: localRemote, start: start, count: audio.count,
                                         total: captured.count, curve: curve, lagWindow: -pad...pad)
                tracker.blocks[block.index] = Evidence(activity: activity, count: audio.count, global: stats,
                                                       curve: curve.map(Float16.init),
                                                       host: localHost.map(EchoRouteDSP.pcm),
                                                       remote: localRemote.map(EchoRouteDSP.pcm))
                ring.append(block.index)
                if ring.count > 38 { tracker.blocks.removeValue(forKey: ring.removeFirst()) }
            }
            if let previous {
                try checkCancel()
                var discovery: EchoRouteDSP.Stats?
                if previous.activeCount + block.activeCount >= 12 {
                    let h = padded(hostWindow, to: 2 * sub + 2 * pad)
                    let r = EchoRouteDSP.center(previous.remote + remoteWindow)
                    discovery = dsp.evaluate(host: h, remote: r, start: previous.index * sub,
                                             count: previous.count + block.count, total: captured.count,
                                             curve: dsp.gcc(host: h, remote: r), lagWindow: -pad...pad)
                }
                try tracker.consume(previous.index, discovery: discovery, dsp: dsp, total: captured.count, checkCancel: checkCancel)
                hostWindow.removeFirst(sub)
            }
            previous = block
        }
        try checkCancel()
        if let previous {
            try tracker.consume(previous.index, discovery: nil, dsp: dsp, total: captured.count, checkCancel: checkCancel)
        }
        return ranges(tracker.wet)
    }

    private static func padded(_ audio: [Float], to count: Int) -> [Float] {
        audio + Array(repeating: 0, count: count - audio.count)
    }

    private struct Block {
        let index: Int
        let count: Int
        let remote: [Float]
        let activeCount: Int

        init(index: Int, count: Int, remote: [Float], activity: [Bool]) {
            self.index = index
            self.count = count
            self.remote = remote
            self.activeCount = activity.count(where: { $0 })
        }
    }

    private struct Evidence {
        let activity: [Bool]
        let count: Int
        let global: EchoRouteDSP.Stats?
        let curve: [Float16]
        let host: [Int16]
        let remote: [Int16]

        func at(_ index: Int, lag: Int, tolerance: Int, dsp: EchoRouteDSP, total: Int) -> EchoRouteDSP.Stats? {
            if let global, abs(global.lag - lag) <= tolerance { return global }
            return dsp.evaluate(host: host.map(EchoRouteDSP.normalized), remote: remote.map(EchoRouteDSP.normalized),
                                start: index * sub, count: count, total: total, curve: curve.map(Float.init),
                                lagWindow: (lag - tolerance)...(lag + tolerance))
        }
    }

    private struct RouteTracker {
        var blocks: [Int: Evidence] = [:]
        var wet: [Bool]
        private var discoveries: [(index: Int, stat: EchoRouteDSP.Stats)] = []
        private var open = false
        private var lag = 0
        private var early = 0
        private var late = 0
        private var silentStreak = 0
        private var afterPause = false
        private var singleBandStreak = 0
        private var misses: [(Int, EchoRouteDSP.Stats?)] = []

        init(frameCount: Int) { wet = Array(repeating: false, count: frameCount) }

        mutating func consume(_ index: Int, discovery: EchoRouteDSP.Stats?, dsp: EchoRouteDSP, total: Int,
                              checkCancel: () throws -> Void) throws {
            discoveries.removeAll { index - $0.index > 6 }
            if let discovery, discovery.entry { discoveries.append((index, discovery)) }

            guard let block = blocks[index] else {
                if open {
                    silentStreak += 1
                    if silentStreak >= 5 { afterPause = true }
                }
                return
            }
            if !open {
                guard let stat = block.global, stat.entry,
                      let match = discoveries.reversed().first(where: { candidate in
                          let j = candidate.index
                          guard j + 2 <= index else { return false }
                          let tolerance = candidate.stat.zeroLag || stat.zeroLag ? 32 : tol
                          return abs(stat.lag - candidate.stat.lag) <= tolerance
                              && (j + 2..<index).count(where: { blocks[$0] != nil }) <= 1
                      }) else { return }

                open = true
                lag = Int((Double(match.stat.lag + stat.lag) / 2).rounded(.toNearestOrEven))
                early = min(match.stat.early, stat.early)
                late = max(match.stat.late, stat.late)
                silentStreak = 0
                afterPause = false
                singleBandStreak = 0
                misses.removeAll(keepingCapacity: true)
                for i in match.index..<index {
                    try checkCancel()
                    guard let prior = blocks[i], let evidence = prior.at(i, lag: lag, tolerance: tol, dsp: dsp, total: total),
                          evidence.continuation(afterPause: false).accepted || evidence.quietBackfill else { continue }
                    mark(i, prior.activity, early: evidence.early, late: evidence.late)
                }
                mark(index, block.activity, early: stat.early, late: stat.late)

                var pause = 0
                var backMisses = 0
                for i in stride(from: match.index - 1, through: max(0, match.index - 30), by: -1) {
                    try checkCancel()
                    guard let prior = blocks[i] else {
                        pause += 1
                        if pause >= 5 { break }
                        continue
                    }
                    pause = 0
                    if let evidence = prior.at(i, lag: lag, tolerance: tol, dsp: dsp, total: total),
                       evidence.quietBackfill || (evidence.continuation(afterPause: false).accepted && evidence.bands >= 2) {
                        mark(i, prior.activity, early: evidence.early, late: evidence.late)
                        backMisses = 0
                    } else {
                        backMisses += 1
                        if backMisses >= 2 { break }
                    }
                }
                return
            }

            silentStreak = 0
            let stat = block.at(index, lag: lag, tolerance: abs(lag) <= 32 ? 32 : tol, dsp: dsp, total: total)
            if let stat {
                let continuation = stat.continuation(afterPause: afterPause)
                if continuation.accepted {
                    afterPause = false
                    if continuation.singleBand {
                        singleBandStreak += 1
                    } else {
                        singleBandStreak = 0
                        if abs(stat.lag - lag) <= tol, stat.ncc >= 0.15 {
                            let delta = Int((0.20 * Double(stat.lag - lag)).rounded(.toNearestOrEven))
                            lag += min(32, max(-32, delta))
                        }
                        early = stat.early
                        late = stat.late
                    }
                    if singleBandStreak <= 2 {
                        for (i, pending) in misses {
                            if let activity = blocks[i]?.activity {
                                mark(i, activity, early: pending?.early ?? early, late: pending?.late ?? late)
                            }
                        }
                        misses.removeAll(keepingCapacity: true)
                        mark(index, block.activity, early: stat.early, late: stat.late)
                        return
                    }
                }
            }
            misses.append((index, stat))
            if misses.count == 4 {
                misses.removeAll(keepingCapacity: true)
                open = false
                afterPause = false
                singleBandStreak = 0
            }
        }

        private mutating func mark(_ index: Int, _ activity: [Bool], early: Int, late: Int) {
            func floorFrames(_ n: Int) -> Int { (n < 0 ? n - frame + 1 : n) / frame }
            let start = index * sub
            for range in ranges(activity) {
                let lower = max(0, floorFrames(start + early) + range.lowerBound - 4)
                let upper = min(wet.count, floorFrames(start + late + frame - 1) + range.upperBound + 16)
                if upper > lower {
                    for i in lower..<upper { wet[i] = true }
                }
            }
        }
    }

    private static func ranges(_ bits: [Bool]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start: Int?
        for (i, set) in bits.enumerated() {
            if set {
                if start == nil { start = i }
            } else if let lower = start {
                result.append(lower..<i)
                start = nil
            }
        }
        if let start { result.append(start..<bits.count) }
        return result
    }
}
