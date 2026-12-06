import Foundation
import Accelerate
import MLX

/// 80-dim log-mel feature extractor for WeSpeaker (speaker embeddings).
///
/// Uses vDSP for FFT and mel filterbank computation.
/// Parameters: nFFT=400, hop=160, 80 mel bins, 16kHz.
/// Matches Kaldi FBank defaults used by WeSpeaker: pre-emphasis=0.97,
/// HTK mel scale, Povey window, fMin=20Hz.
class MelFeatureExtractor {
    let sampleRate: Int = 16000
    let nFFT: Int = 400
    let hopLength: Int = 160
    let nMels: Int = 80
    let preEmphasis: Float = 0.97

    private let paddedFFT: Int = 512
    private let log2PaddedFFT: vDSP_Length = 9
    private var fftSetup: FFTSetup
    private var window: [Float]
    private var melFilterbank: [Float]  // [nMels, nBins]

    private let maskDigitalSilence: Bool

    init(maskDigitalSilence: Bool = false) {
        self.maskDigitalSilence = maskDigitalSilence
        // Hamming window: matches pyannote/wespeaker inference pipeline
        // (pyannote uses window_type='hamming', NOT Kaldi default 'povey')
        window = [Float](repeating: 0, count: 400)
        for i in 0..<400 {
            window[i] = 0.54 - 0.46 * cos(2.0 * Float.pi * Float(i) / Float(399))
        }

        guard let setup = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2)) else {
            fatalError("Failed to create vDSP FFT setup")
        }
        fftSetup = setup

        melFilterbank = []
        if maskDigitalSilence {
            window = (0..<nFFT).map {
                Float(0.54 - 0.46 * cos(2 * Double.pi * Double($0) / Double(nFFT - 1)))
            }
            setupSilenceSafeFilterbank()
        } else {
            setupMelFilterbank()
        }
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    private func setupMelFilterbank() {
        let fMin: Float = 20.0
        let fMax: Float = Float(sampleRate) / 2.0

        // HTK mel scale (Kaldi default): mel = 2595 * log10(1 + hz/700)
        func hzToMel(_ hz: Float) -> Float {
            return 2595.0 * log10(1.0 + hz / 700.0)
        }

        func melToHz(_ mel: Float) -> Float {
            return 700.0 * (pow(10.0, mel / 2595.0) - 1.0)
        }

        let nBins = paddedFFT / 2 + 1  // 257

        var fftFreqs = [Float](repeating: 0, count: nBins)
        for i in 0..<nBins {
            fftFreqs[i] = Float(i) * Float(sampleRate) / Float(paddedFFT)
        }

        let melMin = hzToMel(fMin)
        let melMax = hzToMel(fMax)

        let nMelPoints = nMels + 2
        var melPoints = [Float](repeating: 0, count: nMelPoints)
        for i in 0..<nMelPoints {
            melPoints[i] = melMin + Float(i) * (melMax - melMin) / Float(nMelPoints - 1)
        }

        let filterFreqs = melPoints.map { melToHz($0) }

        var filterDiff = [Float](repeating: 0, count: nMelPoints - 1)
        for i in 0..<(nMelPoints - 1) {
            filterDiff[i] = filterFreqs[i + 1] - filterFreqs[i]
        }

        // Build filterbank [nBins, nMels]
        var filterbank = [Float](repeating: 0, count: nBins * nMels)
        for bin in 0..<nBins {
            let freq = fftFreqs[bin]
            for mel in 0..<nMels {
                let lowFreq = filterFreqs[mel]
                let highFreq = filterFreqs[mel + 2]
                let downSlope = (freq - lowFreq) / filterDiff[mel]
                let upSlope = (highFreq - freq) / filterDiff[mel + 1]
                filterbank[bin * nMels + mel] = max(0.0, min(downSlope, upSlope))
            }
        }

        // Slaney normalization
        for mel in 0..<nMels {
            let enorm = 2.0 / (filterFreqs[mel + 2] - filterFreqs[mel])
            for bin in 0..<nBins {
                filterbank[bin * nMels + mel] *= enorm
            }
        }

        // Transpose to [nMels, nBins]
        var transposed = [Float](repeating: 0, count: nMels * nBins)
        for mel in 0..<nMels {
            for bin in 0..<nBins {
                transposed[mel * nBins + bin] = filterbank[bin * nMels + mel]
            }
        }

        self.melFilterbank = transposed
    }

    private func setupSilenceSafeFilterbank() {
        let nBins = paddedFFT / 2 + 1
        let minMel = 2595 * log10(1 + 20.0 / 700)
        let maxMel = 2595 * log10(1 + Double(sampleRate) / 1400)
        let points = (0..<(nMels + 2)).map { i in
            700 * (pow(10, (minMel + Double(i) * (maxMel - minMel) / Double(nMels + 1)) / 2595) - 1)
        }
        melFilterbank = (0..<nMels).flatMap { mel in
            let low = points[mel], center = points[mel + 1], high = points[mel + 2]
            return (0..<nBins).map { bin in
                let hz = Double(bin * sampleRate) / Double(paddedFFT)
                let slope = min((hz - low) / (center - low), (high - hz) / (high - center))
                return Float(max(0, slope) * (2 / (high - low)))
            }
        }
    }

    private func normalizeActiveFrames(_ mel: inout [Float], active: [Int], frameCount: Int) {
        let meanFrames = active.isEmpty ? Array(0..<frameCount) : active
        let inactive = active.isEmpty ? [] : Array(Set(0..<frameCount).subtracting(active))
        let rank = 0.05 * Double(meanFrames.count - 1)
        let low = Int(rank)
        let high = min(low + 1, meanFrames.count - 1)
        for bin in 0..<nMels {
            let mean = Float(meanFrames.reduce(0.0) { $0 + Double(mel[$1 * nMels + bin]) } / Double(meanFrames.count))
            for frame in 0..<frameCount {
                mel[frame * nMels + bin] -= mean
            }
            if !inactive.isEmpty {
                let sorted = active.map { mel[$0 * nMels + bin] }.sorted()
                let floor = Double(sorted[low]) + (Double(sorted[high]) - Double(sorted[low])) * (rank - Double(low))
                for frame in inactive {
                    mel[frame * nMels + bin] = Float(floor)
                }
            }
        }
    }

    /// Extract raw 80-dim log-mel features as a flat Float array.
    ///
    /// This avoids creating an MLXArray, useful for CoreML paths that need
    /// raw floats without an MLX round-trip.
    ///
    /// - Parameter audio: PCM Float32 samples at 16kHz
    /// - Returns: `(melSpec, nFrames)` where melSpec is a flat `[nFrames * 80]` array
    func extractRaw(_ audio: [Float]) -> (melSpec: [Float], nFrames: Int) {
        if maskDigitalSilence && (audio.count < nFFT || !audio.contains(where: { $0 != 0 })) {
            return ([], 0)
        }
        let nBins = paddedFFT / 2 + 1
        let halfPadded = paddedFFT / 2

        // Pre-emphasis: y[n] = x[n] - coeff * x[n-1]
        var emphasized = [Float](repeating: 0, count: audio.count)
        if !audio.isEmpty {
            emphasized[0] = audio[0]
            for i in 1..<audio.count {
                emphasized[i] = audio[i] - preEmphasis * audio[i - 1]
            }
        }

        // Reflect padding
        let padLength = nFFT / 2
        var paddedAudio = [Float](repeating: 0, count: padLength + emphasized.count + padLength)

        for i in 0..<padLength {
            let srcIdx = min(padLength - i, emphasized.count - 1)
            paddedAudio[i] = emphasized[max(0, srcIdx)]
        }
        for i in 0..<emphasized.count {
            paddedAudio[padLength + i] = emphasized[i]
        }
        for i in 0..<padLength {
            let srcIdx = emphasized.count - 2 - i
            paddedAudio[padLength + emphasized.count + i] = emphasized[max(0, srcIdx)]
        }

        let nFrames = (paddedAudio.count - nFFT) / hopLength + 1

        var splitReal = [Float](repeating: 0, count: halfPadded)
        var splitImag = [Float](repeating: 0, count: halfPadded)
        var paddedFrame = [Float](repeating: 0, count: paddedFFT)
        var magnitude = [Float](repeating: 0, count: nFrames * nBins)
        var active: [Int] = []

        for frame in 0..<nFrames {
            let start = frame * hopLength

            paddedAudio.withUnsafeBufferPointer { buf in
                vDSP_vmul(buf.baseAddress! + start, 1, window, 1, &paddedFrame, 1, vDSP_Length(nFFT))
            }
            if maskDigitalSilence && paddedFrame.prefix(nFFT).contains(where: { abs($0) > 1e-5 }) {
                active.append(frame)
            }
            for i in nFFT..<paddedFFT {
                paddedFrame[i] = 0
            }

            for i in 0..<halfPadded {
                splitReal[i] = paddedFrame[2 * i]
                splitImag[i] = paddedFrame[2 * i + 1]
            }

            splitReal.withUnsafeMutableBufferPointer { realBuf in
                splitImag.withUnsafeMutableBufferPointer { imagBuf in
                    var splitComplex = DSPSplitComplex(
                        realp: realBuf.baseAddress!,
                        imagp: imagBuf.baseAddress!)
                    vDSP_fft_zrip(fftSetup, &splitComplex, 1, log2PaddedFFT, FFTDirection(kFFTDirection_Forward))
                }
            }

            let baseIdx = frame * nBins
            magnitude[baseIdx] = splitReal[0] * splitReal[0]
            magnitude[baseIdx + halfPadded] = splitImag[0] * splitImag[0]
            for k in 1..<halfPadded {
                magnitude[baseIdx + k] = splitReal[k] * splitReal[k] + splitImag[k] * splitImag[k]
            }
        }

        // Mel filterbank matmul
        var melSpec = [Float](repeating: 0, count: nFrames * nMels)
        var filterbankT = [Float](repeating: 0, count: nBins * nMels)
        vDSP_mtrans(melFilterbank, 1, &filterbankT, 1, vDSP_Length(nBins), vDSP_Length(nMels))

        vDSP_mmul(magnitude, 1, filterbankT, 1, &melSpec, 1,
                  vDSP_Length(nFrames), vDSP_Length(nMels), vDSP_Length(nBins))

        if maskDigitalSilence {
            // vDSP_fft_zrip reports twice the amplitude of the reference rFFT.
            vDSP_vsmul(melSpec, 1, [0.25], &melSpec, 1, vDSP_Length(melSpec.count))
        }

        // Simple log-mel: log(max(x, 1e-10))
        let count = melSpec.count
        var countN = Int32(count)

        var epsilon: Float = 1e-10
        vDSP_vclip(melSpec, 1, &epsilon, [Float.greatestFiniteMagnitude], &melSpec, 1, vDSP_Length(count))
        vvlogf(&melSpec, melSpec, &countN)

        // CMN (Cepstral Mean Normalization): subtract per-bin temporal mean.
        // Matches WeSpeaker Python: feat = feat - torch.mean(feat, dim=0)
        // Removes channel-specific spectral shape, critical for speaker discrimination.
        if maskDigitalSilence {
            normalizeActiveFrames(&melSpec, active: active, frameCount: nFrames)
        } else if nFrames > 0 {
            // Compute per-bin mean
            var binMeans = [Float](repeating: 0, count: nMels)
            for frame in 0..<nFrames {
                let base = frame * nMels
                for bin in 0..<nMels {
                    binMeans[bin] += melSpec[base + bin]
                }
            }
            let invFrames = 1.0 / Float(nFrames)
            vDSP_vsmul(binMeans, 1, [invFrames], &binMeans, 1, vDSP_Length(nMels))

            // Subtract mean from each frame
            melSpec.withUnsafeMutableBufferPointer { buffer in
                for frame in 0..<nFrames {
                    let base = buffer.baseAddress! + frame * nMels
                    vDSP_vsub(binMeans, 1, base, 1, base, 1, vDSP_Length(nMels))
                }
            }
        }

        return (melSpec, nFrames)
    }

    /// Extract 80-dim log-mel features from audio.
    /// - Parameter audio: PCM Float32 samples at 16kHz
    /// - Returns: `MLXArray [T, 80]` — time-major mel features
    func extract(_ audio: [Float]) -> MLXArray {
        let (melSpec, nFrames) = extractRaw(audio)
        return MLXArray(melSpec, [nFrames, nMels])
    }
}
