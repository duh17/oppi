// Cohere Transcribe 2 — log-mel front end (Accelerate / vDSP).
//
// Port of `CohereAsrFeatureExtractor` (transformers, Apache-2.0) via Yuwp:
// preemphasis 0.97, periodic=False Hann(400) zero-padded into n_fft 512,
// centered STFT with zero padding of n_fft/2, power spectrum, slaney-normalized
// slaney mel bank (128 bins over 0–8000 Hz), log with 2^-24 guard, and per-bin
// unbiased normalization over valid frames.

import Accelerate
import Foundation

public struct CohereAudioFrontEnd: Sendable {
    public static let sampleRate = 16_000
    public static let nFFT = 512
    public static let winLength = 400
    public static let hopLength = 160
    public static let melBins = 128
    public static let frequencyBins = nFFT / 2 + 1 // 257
    public static let preemphasis: Float = 0.97
    /// `LOG_ZERO_GUARD_VALUE` in the reference (`2^-24`).
    public static let logGuard: Float = pow(2, -24)
    /// `EPSILON` in the reference's utterance normalization.
    public static let normalizeEpsilon: Float = 1e-5

    /// Long-audio chunking constants, from `CohereAsrFeatureExtractor`.
    public static let maxAudioClipSeconds = 35.0
    public static let overlapChunkSeconds = 5.0
    public static let minEnergyWindowSamples = 1600

    /// Zero-padded window: 400-sample `periodic=False` Hann centered in 512 samples.
    public static let window: [Float] = {
        let pad = nFFT - winLength
        var samples = [Float](repeating: 0, count: nFFT)
        for index in 0 ..< winLength {
            samples[(pad / 2) + index] = 0.5 * (1 - cos(2 * Float.pi * Float(index) / Float(winLength - 1)))
        }
        return samples
    }()

    /// Slaney-normalized slaney mel bank, row-major shape `(128, 257)`.
    public static let melBank: [Float] = {
        let freqBins = frequencyBins
        let melFilters = melBins
        func hertzToMel(_ frequency: Double) -> Double {
            let minLogHertz = 1000.0
            let minLogMel = 15.0
            let logStep = 27.0 / log(6.4)
            return frequency >= minLogHertz
                ? minLogMel + log(frequency / minLogHertz) * logStep
                : 3.0 * frequency / 200.0
        }
        func melToHertz(_ mel: Double) -> Double {
            let minLogHertz = 1000.0
            let minLogMel = 15.0
            let logStep = log(6.4) / 27.0
            return mel >= minLogMel ? minLogHertz * exp(logStep * (mel - minLogMel)) : 200.0 * mel / 3.0
        }

        let melMin = hertzToMel(0)
        let melMax = hertzToMel(Double(sampleRate) / 2)
        let filterFreqs = (0 ... melFilters + 1).map { index in
            melToHertz(melMin + (melMax - melMin) * Double(index) / Double(melFilters + 1))
        }

        var filters = [Float](repeating: 0, count: melFilters * freqBins)
        for bin in 0 ..< freqBins {
            let fftFrequency = Double(sampleRate / 2) * Double(bin) / Double(freqBins - 1)
            for filter in 0 ..< melFilters {
                let left = filterFreqs[filter]
                let center = filterFreqs[filter + 1]
                let right = filterFreqs[filter + 2]
                let down = (fftFrequency - left) / (center - left)
                let up = (right - fftFrequency) / (right - center)
                let triangle = min(down, up)
                let enorm = 2.0 / (right - left)
                filters[filter * freqBins + bin] = Float(max(0, triangle) * enorm)
            }
        }
        return filters
    }()

    /// Pre-transposed mel bank, row-major `(257, 128)` for `vDSP_mmul` / `cblas_sgemm`.
    private static let melBankTransposed: [Float] = {
        var transposed = [Float](repeating: 0, count: frequencyBins * melBins)
        for filter in 0 ..< melBins {
            for bin in 0 ..< frequencyBins {
                transposed[bin * melBins + filter] = melBank[filter * frequencyBins + bin]
            }
        }
        return transposed
    }()

    /// Shared read-only FFT setup for length `nFFT = 512` (`log2n = 9`).
    private final class FFTSetupBox: @unchecked Sendable {
        let setup: FFTSetup?
        init() {
            setup = vDSP_create_fftsetup(vDSP_Length(9), FFTRadix(kFFTRadix2))
        }
        deinit {
            if let setup {
                vDSP_destroy_fftsetup(setup)
            }
        }
    }

    private static let fftBox = FFTSetupBox()

    public init() {}

    /// Unnormalized log-mels of one utterance, row-major `(frames, 128)`, where
    /// `frames = audio.count / hopLength + 1` and `validFrames = audio.count / hopLength`.
    public func logMel(_ audio: [Float]) -> (features: [Float], frames: Int, validFrames: Int) {
        let total = audio.count
        guard total > 0, let fftSetup = Self.fftBox.setup else {
            return ([], 0, 0)
        }

        // Preemphasis on the whole waveform; first sample unchanged.
        var preemphasized = [Float](repeating: 0, count: total)
        preemphasized[0] = audio[0]
        if total > 1 {
            var negCoeff = -Self.preemphasis
            audio.withUnsafeBufferPointer { src in
                preemphasized.withUnsafeMutableBufferPointer { dst in
                    guard let srcBase = src.baseAddress, let dstBase = dst.baseAddress else { return }
                    // dst[1...] = audio[1...] + (-preemphasis) * audio[0..<total-1]
                    vDSP_vsma(srcBase, 1, &negCoeff, srcBase + 1, 1, dstBase + 1, 1, vDSP_Length(total - 1))
                }
            }
        }

        let nFFT = Self.nFFT
        let halfN = nFFT / 2
        let hop = Self.hopLength
        let freqBins = Self.frequencyBins
        let frames = total / hop + 1
        let validFrames = total / hop

        var power = [Float](repeating: 0, count: frames * freqBins)
        var frameBuf = [Float](repeating: 0, count: nFFT)
        var windowed = [Float](repeating: 0, count: nFFT)
        var realPart = [Float](repeating: 0, count: halfN)
        var imagPart = [Float](repeating: 0, count: halfN)

        preemphasized.withUnsafeBufferPointer { wavePtr in
            Self.window.withUnsafeBufferPointer { winPtr in
                guard let waveBase = wavePtr.baseAddress, let winBase = winPtr.baseAddress else { return }
                for frame in 0 ..< frames {
                    // Centered STFT: positions [frame * hop - halfN ..< frame * hop + halfN].
                    let startPos = frame * hop - halfN
                    let copyStart = max(0, startPos)
                    let copyEnd = min(total, startPos + nFFT)

                    frameBuf.withUnsafeMutableBufferPointer { fBuf in
                        guard let fBase = fBuf.baseAddress else { return }
                        if copyStart > startPos {
                            fBase.initialize(repeating: 0, count: copyStart - startPos)
                        }
                        if copyEnd > copyStart {
                            let dstOffset = copyStart - startPos
                            (fBase + dstOffset).update(from: waveBase + copyStart, count: copyEnd - copyStart)
                        }
                        if copyEnd < startPos + nFFT {
                            let trailingStart = max(0, copyEnd - startPos)
                            let trailingCount = nFFT - trailingStart
                            if trailingCount > 0 {
                                (fBase + trailingStart).initialize(repeating: 0, count: trailingCount)
                            }
                        }
                        windowed.withUnsafeMutableBufferPointer { wBuf in
                            guard let wBase = wBuf.baseAddress else { return }
                            vDSP_vmul(fBase, 1, winBase, 1, wBase, 1, vDSP_Length(nFFT))
                        }
                    }

                    // Pack real vector into split complex and run vDSP real FFT.
                    // vDSP_fft_zrip scales forward real FFT outputs by 2x, and packs
                    // DC into realp[0] and Nyquist into imagp[0].
                    realPart.withUnsafeMutableBufferPointer { rBuf in
                        imagPart.withUnsafeMutableBufferPointer { iBuf in
                            guard let rBase = rBuf.baseAddress, let iBase = iBuf.baseAddress else { return }
                            var split = DSPSplitComplex(realp: rBase, imagp: iBase)
                            windowed.withUnsafeBytes { rawWin in
                                let complexPtr = rawWin.bindMemory(to: DSPComplex.self)
                                if let cBase = complexPtr.baseAddress {
                                    vDSP_ctoz(cBase, 2, &split, 1, vDSP_Length(halfN))
                                }
                            }
                            vDSP_fft_zrip(fftSetup, &split, 1, vDSP_Length(9), FFTDirection(kFFTDirection_Forward))

                            let rowOffset = frame * freqBins
                            let dc = rBase[0] * 0.5
                            let nyq = iBase[0] * 0.5
                            power[rowOffset] = dc * dc
                            power[rowOffset + halfN] = nyq * nyq
                            for k in 1 ..< halfN {
                                let re = rBase[k] * 0.5
                                let im = iBase[k] * 0.5
                                power[rowOffset + k] = re * re + im * im
                            }
                        }
                    }
                }
            }
        }

        // mel = power (frames, 257) * melBank^T (257, 128) -> (frames, 128)
        let melCount = frames * Self.melBins
        var mel = [Float](repeating: 0, count: melCount)
        power.withUnsafeBufferPointer { pBuf in
            Self.melBankTransposed.withUnsafeBufferPointer { mBuf in
                mel.withUnsafeMutableBufferPointer { outBuf in
                    guard let pBase = pBuf.baseAddress,
                          let mBase = mBuf.baseAddress,
                          let outBase = outBuf.baseAddress
                    else { return }
                    vDSP_mmul(
                        pBase, 1,
                        mBase, 1,
                        outBase, 1,
                        vDSP_Length(frames),
                        vDSP_Length(Self.melBins),
                        vDSP_Length(freqBins)
                    )
                }
            }
        }

        // log(mel + logGuard)
        var guardVal = Self.logGuard
        var count32 = Int32(melCount)
        mel.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_vsadd(base, 1, &guardVal, base, 1, vDSP_Length(melCount))
            vvlogf(base, base, &count32)
        }

        return (mel, frames, validFrames)
    }

    /// Model input features: log-mels normalized per bin over `0..<validFrames`
    /// (unbiased standard deviation), zero for any frames `>= validFrames`.
    /// Row-major shape `(frames, 128)`.
    public func features(_ audio: [Float]) -> (features: [Float], frames: Int, validFrames: Int) {
        let (raw, frames, validFrames) = logMel(audio)
        guard validFrames > 0 else { return (raw, frames, 0) }

        let bins = Self.melBins
        var means = [Float](repeating: 0, count: bins)
        let invCount = 1.0 / Float(validFrames)
        for frame in 0 ..< validFrames {
            let row = frame * bins
            for bin in 0 ..< bins {
                means[bin] += raw[row + bin]
            }
        }
        for bin in 0 ..< bins {
            means[bin] *= invCount
        }

        var variances = [Float](repeating: 0, count: bins)
        for frame in 0 ..< validFrames {
            let row = frame * bins
            for bin in 0 ..< bins {
                let diff = raw[row + bin] - means[bin]
                variances[bin] += diff * diff
            }
        }
        let invDenom = 1.0 / max(1.0, Float(validFrames - 1))
        var invStds = [Float](repeating: 0, count: bins)
        for bin in 0 ..< bins {
            invStds[bin] = 1.0 / (sqrt(variances[bin] * invDenom) + Self.normalizeEpsilon)
        }

        var normalized = [Float](repeating: 0, count: frames * bins)
        for frame in 0 ..< validFrames {
            let row = frame * bins
            for bin in 0 ..< bins {
                normalized[row + bin] = (raw[row + bin] - means[bin]) * invStds[bin]
            }
        }
        return (normalized, frames, validFrames)
    }

    // MARK: - Long audio

    /// Ranges of the chunks audio longer than 35 s is split into: at the quietest
    /// point of the 5 s before each boundary, as `_split_audio_chunks_energy` does.
    public static func chunkRanges(_ audio: [Float], sampleRate: Int = Self.sampleRate) -> [Range<Int>] {
        let chunkSize = max(1, Int((maxAudioClipSeconds * Double(sampleRate)).rounded()))
        let boundaryContext = max(1, Int((overlapChunkSeconds * Double(sampleRate)).rounded()))
        let total = audio.count
        if total <= chunkSize { return [0 ..< total] }

        var ranges: [Range<Int>] = []
        var index = 0
        while index < total {
            if index + chunkSize >= total {
                ranges.append(index ..< total)
                break
            }
            let searchStart = max(index, index + chunkSize - boundaryContext)
            let searchEnd = min(index + chunkSize, total)
            var splitPoint = index + chunkSize
            if searchEnd > searchStart {
                splitPoint = quietestPoint(audio, start: searchStart, end: searchEnd)
            }
            splitPoint = max(index + 1, min(splitPoint, total))
            ranges.append(index ..< splitPoint)
            index = splitPoint
        }
        return ranges
    }

    /// Start of the quietest `minEnergyWindowSamples` window in `start..<end`.
    public static func quietestPoint(_ audio: [Float], start: Int, end: Int) -> Int {
        let length = end - start
        if length <= minEnergyWindowSamples { return (start + end) / 2 }
        var minimum = Float.infinity
        var quietest = start
        var offset = 0
        while offset < length - minEnergyWindowSamples {
            var sum: Float = 0
            for index in start + offset ..< start + offset + minEnergyWindowSamples {
                sum += audio[index] * audio[index]
            }
            let energy = (sum / Float(minEnergyWindowSamples)).squareRoot()
            if energy < minimum {
                minimum = energy
                quietest = start + offset
            }
            offset += minEnergyWindowSamples
        }
        return quietest
    }
}
