import Accelerate
import Foundation

public final class SpectralAnalyzer: Sendable {
    private let fftSize: Int = 2048
    private let log2n: vDSP_Length = 11 // 2^11 = 2048

    public init() {}

    public func analyze(samples: [Float], sampleRate: Double, preferGPU: Bool = true) -> SpectralMetrics {
        let halfN = fftSize / 2
        let nyquist = sampleRate / 2.0
        let binHz = sampleRate / Double(fftSize)

        guard samples.count >= fftSize, sampleRate > 0 else {
            return SpectralMetrics(
                cutoffHz: 0,
                cliffSteepnessDbPerKHz: 0,
                upperFloorDb: -120,
                midHighEnergyDb: -120,
                activePeakRMS: 0,
                hasRedbookShelfInHiRes: false,
                analyzedWindows: 0
            )
        }

        // 1. Slice into 50%-overlapping frames and compute RMS per frame.
        let hop = fftSize / 2
        let totalFrames = (samples.count - fftSize) / hop + 1
        var frameOffsetsAndRMS: [(offset: Int, rms: Float)] = []
        frameOffsetsAndRMS.reserveCapacity(totalFrames)

        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for i in 0..<totalFrames {
                let offset = i * hop
                var rms: Float = 0
                vDSP_rmsqv(base + offset, 1, &rms, vDSP_Length(fftSize))
                if rms > 1e-4 {
                    frameOffsetsAndRMS.append((offset, rms))
                }
            }
        }

        guard !frameOffsetsAndRMS.isEmpty else {
            return SpectralMetrics(
                cutoffHz: 0,
                cliffSteepnessDbPerKHz: 0,
                upperFloorDb: -120,
                midHighEnergyDb: -120,
                activePeakRMS: 0,
                hasRedbookShelfInHiRes: false,
                analyzedWindows: 0
            )
        }

        // Select top 25% loudest windows (clamped to 8..180 windows) so quiet intros don't skew cutoff.
        frameOffsetsAndRMS.sort { $0.rms > $1.rms }
        let targetCount = min(180, max(8, frameOffsetsAndRMS.count / 4))
        let selected = Array(frameOffsetsAndRMS.prefix(min(targetCount, frameOffsetsAndRMS.count)))
        let activePeakRMS = Double(selected.first?.rms ?? 0)

        // 2. Compute mean power spectrum in dB space (geometric mean) — prefer Metal GPU, fall back to vDSP CPU.
        var powerDb: [Double]
        let gpuOffsets = selected.map { UInt32($0.offset) }
        if preferGPU, let gpuMeanDb = MetalComputeEngine.shared.computeMeanPowerSpectrum(samples: samples, frameOffsets: gpuOffsets) {
            powerDb = gpuMeanDb.map { Double($0) }
        } else {
            var window = [Float](repeating: 0, count: fftSize)
            vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

            guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
                return SpectralMetrics(
                    cutoffHz: 0,
                    cliffSteepnessDbPerKHz: 0,
                    upperFloorDb: -120,
                    midHighEnergyDb: -120,
                    activePeakRMS: activePeakRMS,
                    hasRedbookShelfInHiRes: false,
                    analyzedWindows: 0
                )
            }
            defer { vDSP_destroy_fftsetup(fftSetup) }

            var dbAccum = [Double](repeating: 0, count: halfN)
            var windowed = [Float](repeating: 0, count: fftSize)
            var realp = [Float](repeating: 0, count: halfN)
            var imagp = [Float](repeating: 0, count: halfN)
            var mags = [Float](repeating: 0, count: halfN)

            samples.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                realp.withUnsafeMutableBufferPointer { rBuf in
                    imagp.withUnsafeMutableBufferPointer { iBuf in
                        var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                        for item in selected {
                            vDSP_vmul(base + item.offset, 1, window, 1, &windowed, 1, vDSP_Length(fftSize))
                            windowed.withUnsafeBufferPointer { wBuf in
                                wBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { complexPtr in
                                    vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(halfN))
                                }
                            }
                            vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                            vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(halfN))
                            for k in 0..<halfN {
                                dbAccum[k] += 10.0 * log10(max(Double(mags[k]), 1e-12))
                            }
                        }
                    }
                }
            }
            let invCount = 1.0 / Double(selected.count)
            powerDb = dbAccum.map { $0 * invCount }
        }

        var binsHz = [Double](repeating: 0.0, count: halfN)
        for k in 0..<halfN {
            binsHz[k] = Double(k) * binHz
        }

        // Normalize spectrum against the 75th percentile of the 1 kHz .. 8 kHz presence band
        // (not the 200 Hz bass peak!) so bass-heavy mastering never crushes treble readings.
        let refStart = max(1, Int(1000.0 / binHz))
        let refEnd = min(halfN - 1, Int(8000.0 / binHz))
        let refLevelDb = percentile(of: Array(powerDb[refStart...refEnd]), p: 0.75)
        for k in 0..<halfN {
            powerDb[k] -= refLevelDb
        }

        // 3. Smooth the spectrum with a ~220 Hz moving average to ignore narrow harmonics.
        let smoothHalfBins = max(2, Int((110.0 / binHz).rounded()))
        var smoothed = [Double](repeating: -120.0, count: halfN)
        var prefixSum = [Double](repeating: 0.0, count: halfN + 1)
        for k in 0..<halfN {
            prefixSum[k + 1] = prefixSum[k] + powerDb[k]
        }
        for k in 0..<halfN {
            let lo = max(0, k - smoothHalfBins)
            let hi = min(halfN - 1, k + smoothHalfBins)
            smoothed[k] = (prefixSum[hi + 1] - prefixSum[lo]) / Double(hi - lo + 1)
        }

        // Mid-high reference energy (4 kHz .. 10 kHz) to detect genuinely ultra-dark tracks
        let mhStart = max(1, Int(4000.0 / binHz))
        let mhEnd = min(halfN - 1, Int(10000.0 / binHz))
        let midHighEnergyDb = mean(of: smoothed, from: mhStart, to: mhEnd)

        // Upper floor near Nyquist (top 6% of bandwidth)
        let floorStart = max(1, Int((nyquist * 0.93) / binHz))
        let floorEnd = max(floorStart, Int((nyquist * 0.99) / binHz))
        let upperFloorDb = percentile(of: Array(smoothed[floorStart...min(halfN - 1, floorEnd)]), p: 0.25)

        // 4. Detect effective cutoff frequency.
        // Walk downward from 98.5% of Nyquist to find where real audio energy rises cleanly
        // above the upper noise floor (upperFloorDb + 8 dB, clamped to [-68 dB .. -38 dB]).
        let energyThresholdDb = min(-38.0, max(-68.0, upperFloorDb + 8.0))
        let sustainBins = max(3, Int((250.0 / binHz).rounded()))
        let scanTopBin = min(halfN - 1, Int((nyquist * 0.985) / binHz))
        let scanBottomBin = max(1, Int(4000.0 / binHz))

        var cutoffBin = scanBottomBin
        var consecutiveAbove = 0
        for k in stride(from: scanTopBin, through: scanBottomBin, by: -1) {
            if smoothed[k] >= energyThresholdDb {
                consecutiveAbove += 1
                if consecutiveAbove >= sustainBins {
                    cutoffBin = min(scanTopBin, k + sustainBins - 1)
                    break
                }
            } else {
                consecutiveAbove = 0
            }
        }
        let cutoffHz = Double(cutoffBin) * binHz

        // 5. Measure cliff steepness around the detected cutoff (dB per kHz).
        // Use a tighter 0.9 kHz band just below vs just above cutoff so sharp codec brickwalls
        // register 20-60+ dB/kHz while gradual acoustic roll-offs stay at 3-10 dB/kHz.
        let belowLo = max(scanBottomBin, Int(((cutoffHz - 1100.0) / binHz).rounded()))
        let belowHi = max(belowLo, Int(((cutoffHz - 200.0) / binHz).rounded()))
        let aboveLo = min(halfN - 1, Int(((cutoffHz + 200.0) / binHz).rounded()))
        let aboveHi = min(halfN - 1, Int(((cutoffHz + 1100.0) / binHz).rounded()))
        let maxSteepness: Double
        if aboveLo < aboveHi && belowLo < belowHi {
            let belowAvg = mean(of: smoothed, from: belowLo, to: belowHi)
            let aboveAvg = mean(of: smoothed, from: aboveLo, to: aboveHi)
            let centerDistKHz = max(0.5, ((Double(aboveLo + aboveHi) - Double(belowLo + belowHi)) * 0.5 * binHz) / 1000.0)
            maxSteepness = max(0.0, (belowAvg - aboveAvg) / centerDistKHz)
        } else {
            maxSteepness = 0.0
        }

        // 6. Check for upsampled 44.1 kHz Redbook shelf inside Hi-Res (> 50 kHz sample rate) files.
        var hasRedbookShelf = false
        if sampleRate > 50000.0 {
            let belowStart = Int(18000.0 / binHz)
            let belowEnd = Int(21400.0 / binHz)
            let aboveStart = Int(23200.0 / binHz)
            let aboveEnd = min(halfN - 1, Int(min(nyquist * 0.95, 32000.0) / binHz))
            if belowStart < belowEnd, aboveStart < aboveEnd {
                let belowAvg = mean(of: smoothed, from: belowStart, to: belowEnd)
                let aboveAvg = mean(of: smoothed, from: aboveStart, to: aboveEnd)
                if belowAvg > -50.0 && (belowAvg - aboveAvg) >= 18.0 && aboveAvg < -55.0 {
                    hasRedbookShelf = true
                }
            }
        }

        return SpectralMetrics(
            cutoffHz: cutoffHz,
            cliffSteepnessDbPerKHz: maxSteepness,
            upperFloorDb: upperFloorDb,
            midHighEnergyDb: midHighEnergyDb,
            activePeakRMS: activePeakRMS,
            hasRedbookShelfInHiRes: hasRedbookShelf,
            analyzedWindows: selected.count,
            spectrumBinsHz: binsHz,
            spectrumPowerDb: smoothed
        )
    }

    private func mean(of array: [Double], from lo: Int, to hi: Int) -> Double {
        let clampedLo = max(0, min(lo, array.count - 1))
        let clampedHi = max(clampedLo, min(hi, array.count - 1))
        var sum = 0.0
        for i in clampedLo...clampedHi {
            sum += array[i]
        }
        return sum / Double(clampedHi - clampedLo + 1)
    }

    private func percentile(of values: [Double], p: Double) -> Double {
        guard !values.isEmpty else { return -120.0 }
        let sorted = values.sorted()
        let idx = max(0, min(sorted.count - 1, Int(Double(sorted.count - 1) * p)))
        return sorted[idx]
    }
}
