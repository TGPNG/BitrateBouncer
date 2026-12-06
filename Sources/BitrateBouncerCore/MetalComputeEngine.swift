import CoreGraphics
import Foundation
import Metal

/// Hardware-accelerated Apple Silicon Metal GPU compute engine for batched FFT power spectra
/// and full-resolution spectrogram rendering.
public final class MetalComputeEngine: @unchecked Sendable {
    public static let shared = MetalComputeEngine()

    public let deviceName: String?
    public var isAvailable: Bool { device != nil && fftPipeline != nil && reducePipeline != nil && colormapPipeline != nil }

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let fftPipeline: MTLComputePipelineState?
    private let reducePipeline: MTLComputePipelineState?
    private let colormapPipeline: MTLComputePipelineState?

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    constant uint FFT_N = 2048;
    constant uint HALF_N = 1024;
    constant uint LOG2_N = 11;
    constant float TWO_PI = 6.2831853071795864769f;

    inline uint bitReverse11(uint x) {
        return reverse_bits(x) >> (32 - LOG2_N);
    }

    // One threadgroup of 256 threads computes one 2048-point Hann-windowed FFT -> 1024 power bins.
    kernel void batched_fft_power(
        device const float* samples       [[buffer(0)]],
        device const uint* frameOffsets   [[buffer(1)]],
        device float* outPowers           [[buffer(2)]],
        constant uint& sampleCount        [[buffer(3)]],
        uint gid_group                    [[threadgroup_position_in_grid]],
        uint tid                          [[thread_position_in_threadgroup]]
    ) {
        threadgroup float2 shared[FFT_N];
        uint baseOffset = frameOffsets[gid_group];

        // Load 8 samples per thread with Hann window + bit-reversal permutation.
        for (uint p = 0; p < 8; ++p) {
            uint k = tid + p * 256;
            float w = 0.5f * (1.0f - cos(TWO_PI * float(k) / float(FFT_N - 1)));
            uint idx = baseOffset + k;
            float val = (idx < sampleCount) ? (samples[idx] * w) : 0.0f;
            shared[bitReverse11(k)] = float2(val, 0.0f);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // Iterative radix-2 Cooley-Tukey FFT (11 stages, 1024 butterflies/stage = 4 per thread).
        for (uint s = 0; s < LOG2_N; ++s) {
            uint halfM = 1u << s;
            uint m = halfM << 1;
            float invM = -TWO_PI / float(m);

            for (uint p = 0; p < 4; ++p) {
                uint b = tid + p * 256;
                uint group = b / halfM;
                uint j = b - group * halfM;
                uint i0 = group * m + j;
                uint i1 = i0 + halfM;

                float angle = invM * float(j);
                float2 tw = float2(cos(angle), sin(angle));
                float2 u = shared[i0];
                float2 v = shared[i1];
                float2 t = float2(tw.x * v.x - tw.y * v.y, tw.x * v.y + tw.y * v.x);
                shared[i0] = u + t;
                shared[i1] = u - t;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        // Write squared magnitude (power) for bins 0..<1024.
        uint outBase = gid_group * HALF_N;
        for (uint p = 0; p < 4; ++p) {
            uint k = tid + p * 256;
            float2 c = shared[k];
            outPowers[outBase + k] = c.x * c.x + c.y * c.y;
        }
    }

    // Averages W power spectra [W x 1024] in dB space (geometric mean) so stray transients
    // never pollute the dead-black noise floor above a codec brickwall cutoff.
    kernel void reduce_mean_power(
        device const float* framePowers [[buffer(0)]],
        device float* meanPowerDb       [[buffer(1)]],
        constant uint& frameCount       [[buffer(2)]],
        uint k                          [[thread_position_in_grid]]
    ) {
        if (k >= HALF_N) return;
        float sumDb = 0.0f;
        for (uint f = 0; f < frameCount; ++f) {
            float p = framePowers[f * HALF_N + k];
            sumDb += 10.0f * log10(max(p, 1e-12f));
        }
        meanPowerDb[k] = sumDb / max(1.0f, float(frameCount));
    }

    inline uchar4 magmaColor(float t) {
        float tc = clamp(t, 0.0f, 1.0f);
        float3 c;
        if (tc < 0.35f) {
            float f = tc / 0.35f;
            c = mix(float3(0.02f, 0.02f, 0.08f), float3(0.35f, 0.08f, 0.48f), f);
        } else if (tc < 0.70f) {
            float f = (tc - 0.35f) / 0.35f;
            c = mix(float3(0.35f, 0.08f, 0.48f), float3(0.90f, 0.35f, 0.18f), f);
        } else {
            float f = (tc - 0.70f) / 0.30f;
            c = mix(float3(0.90f, 0.35f, 0.18f), float3(0.99f, 0.96f, 0.65f), f);
        }
        return uchar4(uchar(c.x * 255.0f), uchar(c.y * 255.0f), uchar(c.z * 255.0f), 255);
    }

    struct SpectrogramParams {
        uint width;
        uint height;
        int cutoffRow;
        uint drawCutoffLine;
    };

    // Renders [width x height] RGBA8 spectrogram image directly on GPU from [width x 1024] STFT power matrix.
    kernel void render_spectrogram_rgba(
        device const float* stftPowers     [[buffer(0)]],
        device uchar4* outPixels           [[buffer(1)]],
        constant SpectrogramParams& params [[buffer(2)]],
        uint2 gid                          [[thread_position_in_grid]]
    ) {
        if (gid.x >= params.width || gid.y >= params.height) return;
        uint col = gid.x;
        uint row = gid.y;
        uint outIdx = row * params.width + col;

        if (params.drawCutoffLine != 0 && int(row) == params.cutoffRow && ((col / 6) % 2 == 0)) {
            outPixels[outIdx] = uchar4(0, 240, 255, 255);
            return;
        }

        float freqFrac = float(params.height - 1 - row) / float(max(1u, params.height - 1));
        uint bin = min(HALF_N - 1, uint(freqFrac * float(HALF_N - 1)));
        float pwr = stftPowers[col * HALF_N + bin];
        // Scale to match standard FFT magnitude dB range [-90 .. +10]
        float db = 10.0f * log10(max(pwr, 1e-12f));
        float norm = (db + 90.0f) / 100.0f;
        outPixels[outIdx] = magmaColor(norm);
    }
    """

    private init() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue(),
              let library = try? dev.makeLibrary(source: Self.shaderSource, options: nil),
              let fftFn = library.makeFunction(name: "batched_fft_power"),
              let redFn = library.makeFunction(name: "reduce_mean_power"),
              let mapFn = library.makeFunction(name: "render_spectrogram_rgba"),
              let fftPipe = try? dev.makeComputePipelineState(function: fftFn),
              let redPipe = try? dev.makeComputePipelineState(function: redFn),
              let mapPipe = try? dev.makeComputePipelineState(function: mapFn)
        else {
            self.device = nil
            self.commandQueue = nil
            self.fftPipeline = nil
            self.reducePipeline = nil
            self.colormapPipeline = nil
            self.deviceName = nil
            return
        }

        self.device = dev
        self.commandQueue = queue
        self.fftPipeline = fftPipe
        self.reducePipeline = redPipe
        self.colormapPipeline = mapPipe
        self.deviceName = dev.name
    }

    /// Computes the averaged 1024-bin power spectrum (FFT size 2048) across all `frameOffsets` on the GPU.
    public func computeMeanPowerSpectrum(samples: [Float], frameOffsets: [UInt32]) -> [Float]? {
        guard let device, let commandQueue, let fftPipeline, let reducePipeline,
              !samples.isEmpty, !frameOffsets.isEmpty
        else {
            return nil
        }

        let halfN = 1024
        let frameCount = frameOffsets.count

        guard let samplesBuf = samples.withUnsafeBytes({
                  device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
              }),
              let offsetsBuf = frameOffsets.withUnsafeBytes({
                  device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
              }),
              let framePowersBuf = device.makeBuffer(
                  length: frameCount * halfN * MemoryLayout<Float>.size,
                  options: .storageModePrivate
              ),
              let meanPowerBuf = device.makeBuffer(
                  length: halfN * MemoryLayout<Float>.size,
                  options: .storageModeShared
              ),
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder()
        else {
            return nil
        }

        var sampleCount = UInt32(samples.count)
        var fc = UInt32(frameCount)

        // Pass 1: Batched 2048-point FFT on GPU (1 threadgroup of 256 threads per window)
        enc.setComputePipelineState(fftPipeline)
        enc.setBuffer(samplesBuf, offset: 0, index: 0)
        enc.setBuffer(offsetsBuf, offset: 0, index: 1)
        enc.setBuffer(framePowersBuf, offset: 0, index: 2)
        enc.setBytes(&sampleCount, length: MemoryLayout<UInt32>.size, index: 3)
        enc.dispatchThreadgroups(
            MTLSize(width: frameCount, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )

        // Pass 2: Reduce mean power across all windows on GPU
        enc.setComputePipelineState(reducePipeline)
        enc.setBuffer(framePowersBuf, offset: 0, index: 0)
        enc.setBuffer(meanPowerBuf, offset: 0, index: 1)
        enc.setBytes(&fc, length: MemoryLayout<UInt32>.size, index: 2)
        enc.dispatchThreads(
            MTLSize(width: halfN, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )

        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        guard cmdBuf.status == .completed else { return nil }
        let ptr = meanPowerBuf.contents().bindMemory(to: Float.self, capacity: halfN)
        return Array(UnsafeBufferPointer(start: ptr, count: halfN))
    }

    private struct SpectrogramParamsGPU {
        var width: UInt32
        var height: UInt32
        var cutoffRow: Int32
        var drawCutoffLine: UInt32
    }

    /// Computes all STFT columns and renders the RGBA8 spectrogram image completely on the GPU.
    public func renderSpectrogramCGImage(
        samples: [Float],
        sampleRate: Double,
        cutoffHz: Double,
        width: Int,
        height: Int,
        drawCutoffLine: Bool
    ) -> CGImage? {
        guard let device, let commandQueue, let fftPipeline, let colormapPipeline,
              samples.count >= 2048, width > 0, height > 0
        else {
            return nil
        }

        let fftSize = 2048
        let halfN = 1024
        let maxOffset = samples.count - fftSize
        var offsets = [UInt32](repeating: 0, count: width)
        for col in 0..<width {
            offsets[col] = width > 1 ? UInt32((col * maxOffset) / (width - 1)) : 0
        }

        let pixelBytes = width * height * 4
        guard let samplesBuf = samples.withUnsafeBytes({
                  device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
              }),
              let offsetsBuf = offsets.withUnsafeBytes({
                  device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
              }),
              let stftBuf = device.makeBuffer(
                  length: width * halfN * MemoryLayout<Float>.size,
                  options: .storageModePrivate
              ),
              let pixelsBuf = device.makeBuffer(
                  length: pixelBytes,
                  options: .storageModeShared
              ),
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder()
        else {
            return nil
        }

        var sampleCount = UInt32(samples.count)
        let nyquist = sampleRate / 2.0
        let cutoffRow = Int32(height - 1 - Int((min(cutoffHz, nyquist) / max(1.0, nyquist)) * Double(height - 1)))
        var params = SpectrogramParamsGPU(
            width: UInt32(width),
            height: UInt32(height),
            cutoffRow: cutoffRow,
            drawCutoffLine: drawCutoffLine ? 1 : 0
        )

        // Pass 1: Batched STFT for all `width` columns simultaneously on GPU
        enc.setComputePipelineState(fftPipeline)
        enc.setBuffer(samplesBuf, offset: 0, index: 0)
        enc.setBuffer(offsetsBuf, offset: 0, index: 1)
        enc.setBuffer(stftBuf, offset: 0, index: 2)
        enc.setBytes(&sampleCount, length: MemoryLayout<UInt32>.size, index: 3)
        enc.dispatchThreadgroups(
            MTLSize(width: width, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )

        // Pass 2: Colormap + RGBA8 pixel rendering across 2D GPU grid
        enc.setComputePipelineState(colormapPipeline)
        enc.setBuffer(stftBuf, offset: 0, index: 0)
        enc.setBuffer(pixelsBuf, offset: 0, index: 1)
        enc.setBytes(&params, length: MemoryLayout<SpectrogramParamsGPU>.size, index: 2)
        enc.dispatchThreads(
            MTLSize(width: width, height: height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
        )

        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        guard cmdBuf.status == .completed else { return nil }

        let data = Data(bytes: pixelsBuf.contents(), count: pixelBytes)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
