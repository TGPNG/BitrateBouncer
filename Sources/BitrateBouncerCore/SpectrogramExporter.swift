import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public final class SpectrogramExporter: Sendable {
    public init() {}

    /// Renders a time-frequency spectrogram as an in-memory CGImage (0 Hz at bottom -> Nyquist at top).
    /// Runs completely on the Apple Silicon Metal GPU when available, falling back to vDSP CPU.
    public func renderCGImage(
        samples: [Float],
        sampleRate: Double,
        cutoffHz: Double,
        width: Int = 1000,
        height: Int = 512,
        drawCutoffLine: Bool = true
    ) -> CGImage? {
        if let gpuImg = MetalComputeEngine.shared.renderSpectrogramCGImage(
            samples: samples,
            sampleRate: sampleRate,
            cutoffHz: cutoffHz,
            width: width,
            height: height,
            drawCutoffLine: drawCutoffLine
        ) {
            return gpuImg
        }

        let fftSize = 2048
        let log2n: vDSP_Length = 11
        let halfN = fftSize / 2
        guard samples.count >= fftSize, width > 0, height > 0 else { return nil }

        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        var windowed = [Float](repeating: 0, count: fftSize)
        var realp = [Float](repeating: 0, count: halfN)
        var imagp = [Float](repeating: 0, count: halfN)
        var mags = [Float](repeating: 0, count: halfN)

        let maxOffset = samples.count - fftSize
        let nyquist = sampleRate / 2.0
        let cutoffRow = height - 1 - Int((min(cutoffHz, nyquist) / nyquist) * Double(height - 1))

        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            realp.withUnsafeMutableBufferPointer { rBuf in
                imagp.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    for col in 0..<width {
                        let offset = width > 1 ? (col * maxOffset) / (width - 1) : 0
                        vDSP_vmul(base + offset, 1, window, 1, &windowed, 1, vDSP_Length(fftSize))
                        windowed.withUnsafeBufferPointer { wBuf in
                            wBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { complexPtr in
                                vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(halfN))
                            }
                        }
                        vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                        vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(halfN))

                        for row in 0..<height {
                            let freqFrac = Double(height - 1 - row) / Double(height - 1)
                            let bin = min(halfN - 1, max(0, Int(freqFrac * Double(halfN - 1))))
                            let db = 10.0 * log10(max(Double(mags[bin]), 1e-12))
                            let norm = max(0.0, min(1.0, (db + 90.0) / 100.0))
                            let (r, g, b) = magmaColor(norm)
                            let idx = (row * width + col) * 4
                            pixels[idx] = r
                            pixels[idx + 1] = g
                            pixels[idx + 2] = b
                            pixels[idx + 3] = 255
                        }
                    }
                }
            }
        }

        if drawCutoffLine && cutoffRow >= 0 && cutoffRow < height {
            for col in 0..<width where (col / 6) % 2 == 0 {
                let idx = (cutoffRow * width + col) * 4
                pixels[idx] = 0
                pixels[idx + 1] = 240
                pixels[idx + 2] = 255
                pixels[idx + 3] = 255
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        return ctx.makeImage()
    }

    /// Renders a time-frequency spectrogram PNG (0 Hz at bottom -> Nyquist at top) using CoreGraphics.
    public func exportPNG(
        samples: [Float],
        sampleRate: Double,
        cutoffHz: Double,
        outputURL: URL,
        width: Int = 1000,
        height: Int = 512
    ) throws {
        guard let cgImage = renderCGImage(
            samples: samples,
            sampleRate: sampleRate,
            cutoffHz: cutoffHz,
            width: width,
            height: height,
            drawCutoffLine: true
        ) else {
            return
        }

        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        guard let dest = CGImageDestinationCreateWithURL(outputURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        CGImageDestinationFinalize(dest)
    }

    /// Renders a compact, high-quality JPEG spectrogram (~40 KB) for instant disk caching.
    public func exportJPEG(
        samples: [Float],
        sampleRate: Double,
        cutoffHz: Double,
        outputURL: URL,
        width: Int = 800,
        height: Int = 400,
        quality: Double = 0.88
    ) throws {
        guard let cgImage = renderCGImage(
            samples: samples,
            sampleRate: sampleRate,
            cutoffHz: cutoffHz,
            width: width,
            height: height,
            drawCutoffLine: true
        ) else {
            return
        }

        try saveJPEG(cgImage: cgImage, to: outputURL, quality: quality)
    }

    public func saveJPEG(cgImage: CGImage, to outputURL: URL, quality: Double = 0.88) throws {
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard let dest = CGImageDestinationCreateWithURL(outputURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            return
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        CGImageDestinationFinalize(dest)
    }

    private func magmaColor(_ t: Double) -> (UInt8, UInt8, UInt8) {
        // Simple 4-stop perceptual colormap: black -> purple -> orange -> pale yellow
        let stops: [(Double, Double, Double, Double)] = [
            (0.00, 0.02, 0.02, 0.08),
            (0.35, 0.35, 0.08, 0.48),
            (0.70, 0.90, 0.35, 0.18),
            (1.00, 0.99, 0.96, 0.65)
        ]
        var lo = stops[0]
        var hi = stops[stops.count - 1]
        for i in 0..<(stops.count - 1) {
            if t >= stops[i].0 && t <= stops[i + 1].0 {
                lo = stops[i]
                hi = stops[i + 1]
                break
            }
        }
        let span = max(1e-6, hi.0 - lo.0)
        let f = (t - lo.0) / span
        let r = UInt8(max(0, min(255, ((lo.1 + (hi.1 - lo.1) * f) * 255.0).rounded())))
        let g = UInt8(max(0, min(255, ((lo.2 + (hi.2 - lo.2) * f) * 255.0).rounded())))
        let b = UInt8(max(0, min(255, ((lo.3 + (hi.3 - lo.3) * f) * 255.0).rounded())))
        return (r, g, b)
    }
}
