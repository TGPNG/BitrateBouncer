import Foundation
import Testing
@testable import BitrateBouncerCore

@Suite("Spectral Forensics Tests")
struct SpectralForensicsTests {
    let analyzer = SpectralAnalyzer()
    let classifier = ForensicClassifier()

    /// Synthesizes a multi-tone broadband signal using additive sinusoids across [200 Hz .. maxFreqHz].
    private func synthesizeBroadband(
        sampleRate: Double,
        durationSeconds: Double = 2.0,
        maxFreqHz: Double,
        gradualRollOffStartHz: Double? = nil
    ) -> [Float] {
        let count = Int(sampleRate * durationSeconds)
        var samples = [Float](repeating: 0, count: count)
        let stepHz = 120.0
        var freq = 200.0
        var toneCount = 0
        var freqs: [(Double, Double)] = []
        while freq <= maxFreqHz {
            var amp = 1.0
            if let rollStart = gradualRollOffStartHz, freq > rollStart {
                // Gentle -8 dB/kHz acoustic roll-off
                let khzOver = (freq - rollStart) / 1000.0
                amp = pow(10.0, (-8.0 * khzOver) / 20.0)
            }
            freqs.append((freq, amp))
            freq += stepHz
            toneCount += 1
        }
        let norm = Float(0.6 / max(1.0, sqrt(Double(toneCount))))
        for (idx, pair) in freqs.enumerated() {
            let (f, amp) = pair
            let phase = Double(idx) * 1.6180339
            let omega = 2.0 * Double.pi * f / sampleRate
            let scaledAmp = Float(amp) * norm
            for n in 0..<count {
                samples[n] += scaledAmp * Float(sin(omega * Double(n) + phase))
            }
        }
        return samples
    }

    @Test("Full-band 44.1 kHz FLAC is classified as GENUINE")
    func genuineLossless() {
        let samples = synthesizeBroadband(sampleRate: 44100, maxFreqHz: 21800)
        let metrics = analyzer.analyze(samples: samples, sampleRate: 44100)
        let meta = AudioMetadata(
            filePath: "/tmp/genuine.flac",
            fileName: "genuine.flac",
            fileSizeBytes: 30_000_000,
            codec: .flac,
            sampleRate: 44100,
            channels: 2,
            bitDepth: 16,
            durationSeconds: 180,
            claimedBitrateKbps: 950
        )
        let verdict = classifier.classify(metadata: meta, metrics: metrics, integrity: .unchecked)
        #expect(metrics.cutoffKHz >= 20.5)
        #expect(verdict.status == .genuine)
    }

    @Test("Brickwall at 16 kHz in FLAC is classified as FAKE")
    func fakeFlacFrom128k() {
        let samples = synthesizeBroadband(sampleRate: 44100, maxFreqHz: 15900)
        let metrics = analyzer.analyze(samples: samples, sampleRate: 44100)
        let meta = AudioMetadata(
            filePath: "/tmp/fake.flac",
            fileName: "fake.flac",
            fileSizeBytes: 25_000_000,
            codec: .flac,
            sampleRate: 44100,
            channels: 2,
            bitDepth: 16,
            durationSeconds: 180,
            claimedBitrateKbps: 850
        )
        let verdict = classifier.classify(metadata: meta, metrics: metrics, integrity: .unchecked)
        #expect(metrics.cutoffKHz >= 15.0 && metrics.cutoffKHz <= 16.8)
        #expect(metrics.cliffSteepnessDbPerKHz >= 20.0)
        #expect(verdict.status == .fake)
    }

    @Test("Upsampled 44.1 kHz content in 96 kHz FLAC is flagged as SUSPICIOUS")
    func upsampledHiRes() {
        let samples = synthesizeBroadband(sampleRate: 96000, maxFreqHz: 21600)
        let metrics = analyzer.analyze(samples: samples, sampleRate: 96000)
        let meta = AudioMetadata(
            filePath: "/tmp/upsampled96k.flac",
            fileName: "upsampled96k.flac",
            fileSizeBytes: 80_000_000,
            codec: .flac,
            sampleRate: 96000,
            channels: 2,
            bitDepth: 24,
            durationSeconds: 180,
            claimedBitrateKbps: 3100
        )
        let verdict = classifier.classify(metadata: meta, metrics: metrics, integrity: .unchecked)
        #expect(metrics.hasRedbookShelfInHiRes)
        #expect(verdict.status == .suspicious)
    }

    @Test("Gradual acoustic roll-off is not falsely flagged as FAKE")
    func gradualRollOffNotFake() {
        let samples = synthesizeBroadband(
            sampleRate: 44100,
            maxFreqHz: 21500,
            gradualRollOffStartHz: 9000
        )
        let metrics = analyzer.analyze(samples: samples, sampleRate: 44100)
        let meta = AudioMetadata(
            filePath: "/tmp/vintage_vinyl.flac",
            fileName: "vintage_vinyl.flac",
            fileSizeBytes: 28_000_000,
            codec: .flac,
            sampleRate: 44100,
            channels: 2,
            bitDepth: 16,
            durationSeconds: 180,
            claimedBitrateKbps: 820
        )
        let verdict = classifier.classify(metadata: meta, metrics: metrics, integrity: .unchecked)
        #expect(verdict.status != .fake)
    }

    @Test("Metal GPU FFT matches CPU vDSP spectral cutoff and renders spectrogram")
    func metalGPUMatchesCPU() {
        let samples = synthesizeBroadband(sampleRate: 44100, maxFreqHz: 15900)
        let gpuMetrics = analyzer.analyze(samples: samples, sampleRate: 44100, preferGPU: true)
        let cpuMetrics = analyzer.analyze(samples: samples, sampleRate: 44100, preferGPU: false)

        #expect(abs(gpuMetrics.cutoffKHz - cpuMetrics.cutoffKHz) < 0.25)
        #expect(abs(gpuMetrics.cliffSteepnessDbPerKHz - cpuMetrics.cliffSteepnessDbPerKHz) < 3.0)

        if MetalComputeEngine.shared.isAvailable {
            let img = MetalComputeEngine.shared.renderSpectrogramCGImage(
                samples: samples,
                sampleRate: 44100,
                cutoffHz: gpuMetrics.cutoffHz,
                width: 400,
                height: 200,
                drawCutoffLine: true
            )
            #expect(img != nil)
            #expect(img?.width == 400)
            #expect(img?.height == 200)
        }
    }
}
