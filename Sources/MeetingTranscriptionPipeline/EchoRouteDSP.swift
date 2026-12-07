import Accelerate
import Foundation

/// Signal evidence for the frozen D1v2b detector.
final class EchoRouteDSP {
    private static let nfft = 32_768
    private static let pad = 8000
    private static let bands = [180..<600, 600..<1400, 1400..<3000, 3000..<5200]
    private static let entryLevel = pow(10.0, -53.0 / 20)
    private static let backfillLevel = pow(10.0, -76.0 / 20)
    private static let smallHann = hann(6400)
    private static let largeHann = hann(12_800)
    private static let smallTaper = tukey(22_400)
    private static let largeTaper = tukey(28_800)
    private static let welchHann = hann(512)
    private let setup: FFTSetup

    struct Stats {
        let lag: Int
        let early: Int
        let late: Int
        let narrowPSR: Double
        let clusterPSR: Double
        let rms: Double
        let ncc: Double
        let cvRMS: Double
        let cvNCC: Double
        let bands: Int
        let maxCoherence: Double
        let coherentBands: Int

        var zeroLag: Bool { abs(lag) <= 32 }
        private var level: Double { max(rms, cvRMS) }
        private var correlation: Double { max(ncc, cvNCC) }
        private var psr: Double { zeroLag ? narrowPSR : clusterPSR }
        private var broadband: Bool { bands >= (zeroLag ? 3 : 2) }

        var entry: Bool {
            broadband && level >= entryLevel && correlation >= (zeroLag ? 0.20 : 0.13)
                && psr >= (zeroLag ? 1.28 : 1.16) && maxCoherence >= 0.20
        }

        func continuation(afterPause: Bool) -> (accepted: Bool, singleBand: Bool) {
            if broadband {
                let time = level >= entryLevel * (afterPause ? 1 : 0.85)
                    && correlation >= 0.09 + (afterPause ? 0.08 : 0) + (zeroLag ? 0.07 : 0)
                    && psr >= 1.12 + (afterPause ? 0.06 : 0) && maxCoherence >= 0.20
                let coherence = !zeroLag && level >= entryLevel && clusterPSR >= 1.35
                    && coherentBands >= 2 && ncc >= 0.06
                return (time || coherence, false)
            }
            if !afterPause, !zeroLag, bands == 1 {
                return (level >= entryLevel && correlation >= 0.14 && clusterPSR >= 1.30 && maxCoherence >= 0.25, true)
            }
            return (false, false)
        }

        var quietBackfill: Bool {
            !zeroLag && bands >= 2 && level >= backfillLevel && level < entryLevel && clusterPSR >= 1.40
                && coherentBands >= 2 && correlation >= 0.05
        }
    }

    init() throws {
        guard let setup = vDSP_create_fftsetup(15, FFTRadix(kFFTRadix2)) else {
            throw PipelineAudioError("не удалось инициализировать БПФ детектора эха")
        }
        self.setup = setup
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    static func pcm(_ x: Float) -> Int16 {
        Int16(clamping: Int((x * 32768).rounded(.toNearestOrEven)))
    }

    static func normalized(_ x: Int16) -> Float { Float(x) / 32768 }

    private static func hann(_ count: Int) -> [Float] {
        (0..<count).map { Float(0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(count - 1))) }
    }

    private static func tukey(_ count: Int) -> [Float] {
        (0..<count).map { i in
            let edge = Double(min(i, count - i - 1)) / Double(count - 1)
            return edge < 0.1 ? Float(0.5 - 0.5 * cos(.pi * edge / 0.1)) : 1
        }
    }

    static func center(_ x: [Float]) -> [Float] {
        var mean: Float = 0
        vDSP_meanv(x, 1, &mean, vDSP_Length(x.count))
        return vDSP.add(-mean, x)
    }

    private static func dot(_ a: [Float], _ b: [Float]) -> Float {
        var value: Float = 0
        vDSP_dotpr(a, 1, b, 1, &value, vDSP_Length(a.count))
        return value
    }

    private func transform(real: inout [Float], imaginary: inout [Float], log2: vDSP_Length,
                           direction: FFTDirection) {
        real.withUnsafeMutableBufferPointer { real in
            imaginary.withUnsafeMutableBufferPointer { imaginary in
                var split = DSPSplitComplex(realp: real.baseAddress!, imagp: imaginary.baseAddress!)
                vDSP_fft_zip(setup, &split, 1, log2, direction)
            }
        }
    }

    private func spectrum(_ input: [Float], length: Int, log2: vDSP_Length) -> (real: [Float], imaginary: [Float]) {
        var real = input + Array(repeating: 0, count: length - input.count)
        var imaginary = [Float](repeating: 0, count: length)
        transform(real: &real, imaginary: &imaginary, log2: log2, direction: FFTDirection(kFFTDirection_Forward))
        return (real, imaginary)
    }

    func gcc(host: [Float], remote: [Float]) -> [Float] {
        let small = remote.count == 6400
        let h = spectrum(vDSP.multiply(Self.center(host), small ? Self.smallTaper : Self.largeTaper),
                         length: Self.nfft, log2: 15)
        let r = spectrum(vDSP.multiply(remote, small ? Self.smallHann : Self.largeHann),
                         length: Self.nfft, log2: 15)
        let lower = (180 * Self.nfft + 15_999) / 16_000
        let upper = (5200 * Self.nfft + 15_999) / 16_000
        var real = [Float](repeating: 0, count: Self.nfft)
        var imaginary = real
        var magnitudes = [Float](repeating: 0, count: upper - lower)
        var largest: Float = 0
        for bin in lower..<upper {
            let re = h.real[bin] * r.real[bin] + h.imaginary[bin] * r.imaginary[bin]
            let im = h.imaginary[bin] * r.real[bin] - h.real[bin] * r.imaginary[bin]
            real[bin] = re
            imaginary[bin] = im
            let magnitude = sqrt(re * re + im * im)
            magnitudes[bin - lower] = magnitude
            largest = max(largest, magnitude)
        }
        let floor = max(largest * 0.003, 1e-12)
        for bin in lower..<upper {
            let denominator = max(floor, magnitudes[bin - lower])
            real[bin] /= denominator
            imaginary[bin] /= denominator
            real[Self.nfft - bin] = real[bin]
            imaginary[Self.nfft - bin] = -imaginary[bin]
        }
        transform(real: &real, imaginary: &imaginary, log2: 15, direction: FFTDirection(kFFTDirection_Inverse))
        return real.prefix(2 * Self.pad + 1).map { abs($0) / Float(Self.nfft) }
    }

    func evaluate(host: [Float], remote: [Float], start: Int, count: Int, total: Int,
                  curve: [Float], lagWindow: ClosedRange<Int>) -> Stats? {
        let lower = max(0, Self.pad + lagWindow.lowerBound)
        let upper = min(curve.count, Self.pad + lagWindow.upperBound + 1)
        guard lower < upper else { return nil }
        var peak = lower
        for i in lower..<upper where curve[i] > curve[peak] { peak = i }
        let lag = peak - Self.pad
        let a = max(0, -start - lag)
        let b = min(count, total - start - lag)
        guard b - a >= 2000 else { return nil }

        func psr(excluding radius: Int) -> Double {
            let left = curve.prefix(max(0, peak - radius)).max() ?? 0
            let right = curve.dropFirst(peak + radius + 1).max() ?? 0
            return Double(curve[peak]) / Double(max(1e-12, left, right))
        }
        let cluster = psr(excluding: 256)
        let hits = (max(0, peak - 192)..<min(curve.count, peak + 193)).filter { curve[$0] >= 0.5 * curve[peak] }
        let early = (hits.first ?? peak) - Self.pad
        let late = (hits.last ?? peak) - Self.pad
        let offset = Self.pad + lag
        let h = Array(host[(offset + a)..<(offset + b)])
        let r = Array(remote[a..<b])
        let (rms, ncc) = Self.ols(host: h, remote: r)
        let coherence = spectral(host: h, remote: r)
        let (cvRMS, cvNCC) = rms >= 0.0005 && cluster >= 1.05
            ? Self.multitap(host: host, remote: remote, start: start, count: count, total: total, lag: early)
            : (0, 0)
        return Stats(lag: lag, early: early, late: late, narrowPSR: psr(excluding: 32), clusterPSR: cluster,
                     rms: rms, ncc: ncc, cvRMS: cvRMS, cvNCC: cvNCC, bands: coherence.count,
                     maxCoherence: coherence.max() ?? 0, coherentBands: coherence.count(where: { $0 >= 0.35 }))
    }

    private static func ols(host: [Float], remote: [Float]) -> (Double, Double) {
        let w = hann(host.count)
        let weight = w.reduce(0, +)
        let h = vDSP.add(-dot(w, host) / weight, host)
        let r = vDSP.add(-dot(w, remote) / weight, remote)
        let wr = vDSP.multiply(w, r)
        let rr = Double(dot(wr, r))
        let hh = Double(dot(vDSP.multiply(w, h), h))
        guard min(rr, hh) >= 1e-12 else { return (0, 0) }
        let hr = abs(Double(dot(wr, h)))
        return (hr / rr * sqrt(rr / Double(weight)), hr / sqrt(rr * hh))
    }

    private func spectral(host: [Float], remote: [Float]) -> [Double] {
        let width = 512
        var hostPower = [Float](repeating: 0, count: width / 2)
        var remotePower = hostPower
        var real = hostPower
        var imaginary = hostPower
        var windows: Float = 0
        for start in stride(from: 0, through: remote.count - width, by: 256) {
            let h = spectrum(vDSP.multiply(Self.center(Array(host[start..<(start + width)])), Self.welchHann),
                             length: width, log2: 9)
            let r = spectrum(vDSP.multiply(Self.center(Array(remote[start..<(start + width)])), Self.welchHann),
                             length: width, log2: 9)
            for i in 6..<167 {
                let hr = h.real[i], hi = h.imaginary[i], rr = r.real[i], ri = r.imaginary[i]
                hostPower[i] += hr * hr + hi * hi
                remotePower[i] += rr * rr + ri * ri
                real[i] += hr * rr + hi * ri
                imaginary[i] += hi * rr - hr * ri
            }
            windows += 1
        }
        let total = max(1e-12, remotePower[6..<167].reduce(0, +) / windows)
        return Self.bands.compactMap { band in
            let lower = (band.lowerBound * width + 15_999) / 16_000
            let upper = (band.upperBound * width + 15_999) / 16_000
            var energy: Float = 0
            var squares: Float = 0
            var coherence: Float = 0
            for i in lower..<upper {
                let pr = remotePower[i] / windows
                let ph = hostPower[i] / windows
                let re = real[i] / windows
                let im = imaginary[i] / windows
                energy += pr
                squares += pr * pr
                coherence += pr * (re * re + im * im) / max(ph * pr, 1e-18)
            }
            guard energy >= 0.015 * total, energy * energy / max(squares, 1e-20) >= 3.5 else { return nil }
            return Double(min(1, max(0, coherence / energy)))
        }
    }

    private static func multitap(host: [Float], remote: [Float], start: Int, count: Int, total: Int,
                                 lag: Int) -> (Double, Double) {
        let taps = 32, step = 8
        let offset = pad + lag
        let lower = max((taps - 1) * step, -offset, -start - lag, 0)
        let upper = min(remote.count, host.count - offset, total - start - lag, count)
        guard upper - lower >= 640 else { return (0, 0) }
        let middle = lower + (upper - lower) / 2

        func half(_ from: Int, _ to: Int) -> (x: [Double], y: [Double]) {
            let indices = stride(from: from, to: to, by: 4)
            let rows = (to - from + 3) / 4
            var x = [Double](repeating: 0, count: taps * rows)
            var y = indices.map { Double(host[offset + $0]) }
            let mean = y.reduce(0, +) / Double(rows)
            for row in 0..<rows { y[row] -= mean }
            for tap in 0..<taps {
                let base = tap * rows
                var sum = 0.0
                for (row, index) in indices.enumerated() {
                    let value = Double(remote[index - tap * step])
                    x[base + row] = value
                    sum += value
                }
                let mean = sum / Double(rows)
                for row in 0..<rows { x[base + row] -= mean }
            }
            return (x, y)
        }

        let train = half(lower, middle)
        let test = half(middle, upper)
        var dimension = Int32(taps)
        let rows = Int32(train.y.count)
        var gram = [Double](repeating: 0, count: taps * taps)
        var coefficients = [Double](repeating: 0, count: taps)
        cblas_dsyrk(CblasColMajor, CblasLower, CblasTrans, dimension, rows, 1, train.x, rows, 0, &gram, dimension)
        cblas_dgemv(CblasColMajor, CblasTrans, rows, dimension, 1, train.x, rows, train.y, 1, 0, &coefficients, 1)
        let diagonal = stride(from: 0, to: gram.count, by: taps + 1)
        let ridge = max(diagonal.reduce(0) { $0 + gram[$1] } / Double(taps) * 0.15, 1e-6)
        for index in diagonal { gram[index] += ridge }
        var one: Int32 = 1, info: Int32 = 0, lda = dimension, ldb = dimension
        var triangle: CChar = 76
        dposv_(&triangle, &dimension, &one, &gram, &lda, &coefficients, &ldb, &info)
        guard info == 0 else { return (0, 0) }

        let testRows = Int32(test.y.count)
        var prediction = [Double](repeating: 0, count: Int(testRows))
        cblas_dgemv(CblasColMajor, CblasNoTrans, testRows, dimension, 1, test.x, testRows,
                    coefficients, 1, 0, &prediction, 1)
        let pp = cblas_ddot(testRows, prediction, 1, prediction, 1)
        let yy = cblas_ddot(testRows, test.y, 1, test.y, 1)
        let py = cblas_ddot(testRows, prediction, 1, test.y, 1)
        let rms = sqrt(pp / Double(testRows))
        guard rms >= 1e-9, sqrt(yy / Double(testRows)) >= 1e-9, py > 0 else { return (0, 0) }
        return (py / max(pp, 1e-12) * rms, py / sqrt(pp * yy))
    }
}
