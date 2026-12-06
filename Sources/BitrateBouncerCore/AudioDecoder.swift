import AVFoundation
import AudioToolbox
import Foundation

public struct DecodedAudio: Sendable {
    public let metadata: AudioMetadata
    /// Mono Float32 PCM samples normalized to [-1, 1], sampled from the track.
    public let samples: [Float]
    public let sampleRate: Double
}

public enum AudioDecoderError: Error, LocalizedError {
    case unsupportedOrUnreadable(String)
    case emptyAudio
    case ffmpegFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedOrUnreadable(let msg): return "Unable to decode audio: \(msg)"
        case .emptyAudio: return "Audio file contains no decodable samples"
        case .ffmpegFailed(let msg): return "FFmpeg decode failed: \(msg)"
        }
    }
}

public final class AudioDecoder: Sendable {
    public static let supportedExtensions: Set<String> = [
        "flac", "wav", "aiff", "aif", "m4a", "mp3", "aac", "ogg", "opus", "alac", "caf", "ape", "wv", "wma"
    ]

    public init() {}

    public func decode(url: URL, quickSample: Bool = false, fastPreview: Bool = false) throws -> DecodedAudio {
        let ext = url.pathExtension.lowercased()
        // Formats natively handled well by AVAudioFile / CoreAudio on macOS
        let nativeExtensions: Set<String> = ["flac", "wav", "aiff", "aif", "m4a", "mp3", "aac", "alac", "caf"]

        if nativeExtensions.contains(ext) {
            do {
                return try decodeNative(url: url, quickSample: quickSample, fastPreview: fastPreview)
            } catch {
                // Fall back to ffmpeg if CoreAudio cannot parse an unusual container/codec variant
                if Self.findExecutable("ffmpeg") != nil {
                    return try decodeWithFFmpeg(url: url, quickSample: quickSample || fastPreview)
                }
                throw error
            }
        } else {
            return try decodeWithFFmpeg(url: url, quickSample: quickSample || fastPreview)
        }
    }

    private func decodeNative(url: URL, quickSample: Bool, fastPreview: Bool) throws -> DecodedAudio {
        var extFile: ExtAudioFileRef?
        let openStatus = ExtAudioFileOpenURL(url as CFURL, &extFile)
        guard openStatus == noErr, let audioFile = extFile else {
            throw AudioDecoderError.unsupportedOrUnreadable("ExtAudioFileOpenURL failed (\(openStatus))")
        }
        defer { ExtAudioFileDispose(audioFile) }

        var fileASBD = AudioStreamBasicDescription()
        var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let fmtStatus = ExtAudioFileGetProperty(
            audioFile,
            kExtAudioFileProperty_FileDataFormat,
            &propSize,
            &fileASBD
        )
        guard fmtStatus == noErr, fileASBD.mSampleRate > 0 else {
            throw AudioDecoderError.unsupportedOrUnreadable("Failed to read file audio format (\(fmtStatus))")
        }

        var totalFrames: Int64 = 0
        var lengthSize = UInt32(MemoryLayout<Int64>.size)
        let lenStatus = ExtAudioFileGetProperty(
            audioFile,
            kExtAudioFileProperty_FileLengthFrames,
            &lengthSize,
            &totalFrames
        )
        guard lenStatus == noErr, totalFrames > 0 else {
            throw AudioDecoderError.emptyAudio
        }

        let sampleRate = fileASBD.mSampleRate
        let channels = Int(max(1, fileASBD.mChannelsPerFrame))
        let duration = Double(totalFrames) / sampleRate
        let fileSize = Self.fileSize(at: url)
        let codec = Self.detectCodec(url: url, formatID: fileASBD.mFormatID)
        let bitDepth = codec.isLossless && fileASBD.mBitsPerChannel > 0 ? Int(fileASBD.mBitsPerChannel) : nil
        let claimedBitrate = Self.extractNativeBitrateKbps(url: url, fileSize: fileSize, duration: duration, codec: codec)

        let metadata = AudioMetadata(
            filePath: url.path,
            fileName: url.lastPathComponent,
            fileSizeBytes: fileSize,
            codec: codec,
            sampleRate: sampleRate,
            channels: channels,
            bitDepth: bitDepth,
            durationSeconds: duration,
            claimedBitrateKbps: claimedBitrate
        )

        // Configure client output format as interleaved mono Float32 PCM at the file's native sample rate.
        var clientASBD = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let setFmtStatus = ExtAudioFileSetProperty(
            audioFile,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientASBD
        )
        guard setFmtStatus == noErr else {
            throw AudioDecoderError.unsupportedOrUnreadable("Failed to set client PCM format (\(setFmtStatus))")
        }

        // Fast Preview: single contiguous 6s read at 30% into track (1 seek instead of 6 -> huge USB speedup!).
        // Quick Sample: 6 x 2s windows (= 12s) across [10%..90%] -> ~4x less disk I/O & CPU decode.
        // Full Sample: up to 60s sequential or 12 x 4s windows (= 48s) across [5%..95%].
        var monoSamples: [Float] = []

        if fastPreview {
            let previewFrames = Int64(sampleRate * 6.0)
            if totalFrames <= previewFrames {
                monoSamples.reserveCapacity(Int(totalFrames))
                try readExtRange(from: audioFile, startFrame: nil, frameCount: totalFrames, into: &monoSamples)
            } else {
                let startPos = max(0, min(Int64(Double(totalFrames) * 0.30), totalFrames - previewFrames))
                monoSamples.reserveCapacity(Int(previewFrames))
                try readExtRange(from: audioFile, startFrame: startPos, frameCount: previewFrames, into: &monoSamples)
            }
        } else {
            let maxFullDecodeFrames = Int64(sampleRate * (quickSample ? 15.0 : 60.0))
            if totalFrames <= maxFullDecodeFrames {
                monoSamples.reserveCapacity(Int(totalFrames))
                try readExtRange(from: audioFile, startFrame: nil, frameCount: totalFrames, into: &monoSamples)
            } else {
                let windowCount = quickSample ? 6 : 12
                let windowSeconds = quickSample ? 2.0 : 4.0
                let windowFrames = Int64(sampleRate * windowSeconds)
                let startFrac = quickSample ? 0.10 : 0.05
                let endFrac = quickSample ? 0.90 : 0.95
                let startMargin = Int64(Double(totalFrames) * startFrac)
                let endMargin = Int64(Double(totalFrames) * endFrac) - windowFrames
                let span = max(1, endMargin - startMargin)
                monoSamples.reserveCapacity(windowCount * Int(windowFrames))

                for i in 0..<windowCount {
                    let fraction = Double(i) / Double(max(1, windowCount - 1))
                    let pos = startMargin + Int64(Double(span) * fraction)
                    let clampedPos = max(0, min(pos, totalFrames - 1))
                    let count = min(windowFrames, totalFrames - clampedPos)
                    if count > 0 {
                        let startIndex = monoSamples.count
                        try readExtRange(from: audioFile, startFrame: clampedPos, frameCount: count, into: &monoSamples)
                        // Apply a 10ms cosine fade-in/fade-out at window edges to prevent broadband splice clicks
                        Self.applyEdgeFade(to: &monoSamples, rangeStart: startIndex, sampleRate: sampleRate)
                    }
                }
            }
        }

        guard !monoSamples.isEmpty else {
            throw AudioDecoderError.emptyAudio
        }

        return DecodedAudio(metadata: metadata, samples: monoSamples, sampleRate: sampleRate)
    }

    private func readExtRange(
        from audioFile: ExtAudioFileRef,
        startFrame: Int64?,
        frameCount: Int64,
        into output: inout [Float]
    ) throws {
        if let start = startFrame {
            let seekStatus = ExtAudioFileSeek(audioFile, start)
            if seekStatus != noErr {
                throw AudioDecoderError.unsupportedOrUnreadable("Seek failed (\(seekStatus))")
            }
        }

        let chunkFrames = 32768
        var scratch = [Float](repeating: 0, count: chunkFrames)
        var remaining = frameCount

        while remaining > 0 {
            var toRead = UInt32(min(Int64(chunkFrames), remaining))
            let readStatus: OSStatus = scratch.withUnsafeMutableBytes { rawBuf in
                var bufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: toRead * UInt32(MemoryLayout<Float>.size),
                        mData: rawBuf.baseAddress
                    )
                )
                return ExtAudioFileRead(audioFile, &toRead, &bufferList)
            }
            if readStatus != noErr {
                throw AudioDecoderError.unsupportedOrUnreadable("Read failed (\(readStatus))")
            }
            if toRead == 0 { break }
            output.append(contentsOf: scratch[0..<Int(toRead)])
            remaining -= Int64(toRead)
        }
    }

    private static func applyEdgeFade(to samples: inout [Float], rangeStart: Int, sampleRate: Double) {
        let count = samples.count - rangeStart
        let fadeLen = min(count / 4, max(16, Int(sampleRate * 0.010))) // 10 ms fade
        guard fadeLen > 1 else { return }
        for i in 0..<fadeLen {
            let t = Float(i) / Float(fadeLen - 1)
            let gain = 0.5 * (1.0 - cos(Float.pi * t))
            samples[rangeStart + i] *= gain
            samples[samples.count - 1 - i] *= gain
        }
    }

    private func decodeWithFFmpeg(url: URL, quickSample: Bool) throws -> DecodedAudio {
        guard let ffmpegPath = Self.findExecutable("ffmpeg") else {
            throw AudioDecoderError.unsupportedOrUnreadable("FFmpeg not found in PATH for \(url.pathExtension)")
        }

        let probe = probeWithFFprobe(url: url)
        let sampleRate = probe.sampleRate ?? 44100.0
        let channels = probe.channels ?? 2
        let duration = probe.duration ?? 0.0
        let fileSize = Self.fileSize(at: url)
        let codec = probe.codec ?? Self.codecFromExtension(url.pathExtension.lowercased())
        let claimedBitrate = probe.bitrateKbps ?? (duration > 0 ? Int((Double(fileSize) * 8.0 / duration) / 1000.0) : nil)

        // Decode 15s (quick) or 60s (deep) starting into the active portion of the track.
        let decodeSeconds = quickSample ? 15 : 60
        let startSeconds = duration > Double(decodeSeconds + 10) ? duration * (quickSample ? 0.25 : 0.10) : 0.0
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        var args = ["-v", "error", "-nostdin"]
        if startSeconds > 0 {
            args += ["-ss", String(format: "%.2f", startSeconds)]
        }
        args += [
            "-i", url.path,
            "-t", "\(decodeSeconds)",
            "-ac", "1",
            "-ar", String(Int(sampleRate)),
            "-f", "f32le",
            "-acodec", "pcm_f32le",
            "pipe:1"
        ]
        process.arguments = args

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        let pcmData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 || !pcmData.isEmpty else {
            let errStr = String(data: errData, encoding: .utf8) ?? "unknown error"
            throw AudioDecoderError.ffmpegFailed(errStr.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let sampleCount = pcmData.count / MemoryLayout<Float>.size
        guard sampleCount > 0 else {
            throw AudioDecoderError.emptyAudio
        }

        var samples = [Float](repeating: 0, count: sampleCount)
        _ = samples.withUnsafeMutableBytes { dest in
            pcmData.copyBytes(to: dest, count: sampleCount * MemoryLayout<Float>.size)
        }

        let metadata = AudioMetadata(
            filePath: url.path,
            fileName: url.lastPathComponent,
            fileSizeBytes: fileSize,
            codec: codec,
            sampleRate: sampleRate,
            channels: channels,
            bitDepth: probe.bitDepth,
            durationSeconds: duration > 0 ? duration : Double(sampleCount) / sampleRate,
            claimedBitrateKbps: claimedBitrate
        )

        return DecodedAudio(metadata: metadata, samples: samples, sampleRate: sampleRate)
    }

    public func checkIntegrity(url: URL) -> IntegrityReport {
        guard let ffmpegPath = Self.findExecutable("ffmpeg") else {
            return .unchecked
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = ["-v", "error", "-nostdin", "-i", url.path, "-f", "null", "-"]

        let stderrPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe

        do {
            try process.run()
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            let raw = String(data: errData, encoding: .utf8) ?? ""
            let lines = raw
                .split(separator: "\n")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                // Filter benign metadata/cover-art warnings that don't indicate audio corruption
                .filter { line in
                    let lower = line.lowercased()
                    return !lower.contains("estimating duration from bitrate")
                        && !lower.contains("deprecated pixel format")
                }

            let isCorrupted = process.terminationStatus != 0 || !lines.isEmpty
            return IntegrityReport(
                checked: true,
                isCorrupted: isCorrupted,
                errorCount: lines.count,
                sampleErrors: Array(lines.prefix(3))
            )
        } catch {
            return .unchecked
        }
    }

    // MARK: - Metadata Helpers

    private static func fileSize(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private static func detectCodec(url: URL, formatID: AudioFormatID) -> AudioCodecKind {
        switch formatID {
        case kAudioFormatFLAC:
            return .flac
        case kAudioFormatAppleLossless:
            return .alac
        case kAudioFormatLinearPCM:
            let ext = url.pathExtension.lowercased()
            return (ext == "aif" || ext == "aiff") ? .aiff : .wav
        case kAudioFormatMPEGLayer3:
            return .mp3
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatMPEG4AAC_LD, kAudioFormatMPEG4AAC_ELD:
            return .aac
        case kAudioFormatOpus:
            return .opus
        default:
            return codecFromExtension(url.pathExtension.lowercased())
        }
    }

    private static func codecFromExtension(_ ext: String) -> AudioCodecKind {
        switch ext {
        case "flac": return .flac
        case "wav": return .wav
        case "aif", "aiff": return .aiff
        case "alac": return .alac
        case "mp3": return .mp3
        case "aac", "m4a": return .aac
        case "opus": return .opus
        case "ogg": return .vorbis
        case "ape": return .ape
        case "wv": return .wavpack
        case "wma": return .wma
        default: return .unknown
        }
    }

    private static func detectBitDepth(fileFormat: AVAudioFormat, codec: AudioCodecKind) -> Int? {
        if !codec.isLossless { return nil }
        let bits = Int(fileFormat.streamDescription.pointee.mBitsPerChannel)
        if bits > 0 { return bits }
        if let settings = fileFormat.settings[AVLinearPCMBitDepthKey] as? Int, settings > 0 {
            return settings
        }
        return nil
    }

    private static func extractNativeBitrateKbps(url: URL, fileSize: Int64, duration: Double, codec: AudioCodecKind) -> Int? {
        var audioFileID: AudioFileID?
        let status = AudioFileOpenURL(url as CFURL, .readPermission, 0, &audioFileID)
        if status == noErr, let fileID = audioFileID {
            defer { AudioFileClose(fileID) }
            var bitRate: UInt32 = 0
            var propSize = UInt32(MemoryLayout<UInt32>.size)
            let propStatus = AudioFileGetProperty(fileID, kAudioFilePropertyBitRate, &propSize, &bitRate)
            if propStatus == noErr, bitRate > 0 {
                return Int((Double(bitRate) / 1000.0).rounded())
            }
        }
        guard duration > 0.5, fileSize > 0 else { return nil }
        let estimated = Int(((Double(fileSize) * 8.0 / duration) / 1000.0).rounded())
        return estimated > 0 ? estimated : nil
    }

    private struct FFProbeInfo {
        var sampleRate: Double?
        var channels: Int?
        var duration: Double?
        var bitrateKbps: Int?
        var bitDepth: Int?
        var codec: AudioCodecKind?
    }

    private func probeWithFFprobe(url: URL) -> FFProbeInfo {
        guard let ffprobePath = Self.findExecutable("ffprobe") else {
            return FFProbeInfo()
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffprobePath)
        process.arguments = [
            "-v", "quiet",
            "-print_format", "json",
            "-show_format",
            "-show_streams",
            "-select_streams", "a:0",
            url.path
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return FFProbeInfo()
            }
            var info = FFProbeInfo()
            if let streams = json["streams"] as? [[String: Any]], let stream = streams.first {
                if let srStr = stream["sample_rate"] as? String, let sr = Double(srStr) {
                    info.sampleRate = sr
                }
                if let ch = stream["channels"] as? Int {
                    info.channels = ch
                }
                if let durStr = stream["duration"] as? String, let d = Double(durStr) {
                    info.duration = d
                }
                if let brStr = stream["bit_rate"] as? String, let br = Double(brStr) {
                    info.bitrateKbps = Int((br / 1000.0).rounded())
                }
                if let bits = stream["bits_per_raw_sample"] as? String, let b = Int(bits), b > 0 {
                    info.bitDepth = b
                }
                if let codecName = stream["codec_name"] as? String {
                    info.codec = Self.codecFromFFmpegName(codecName)
                }
            }
            if let format = json["format"] as? [String: Any] {
                if info.duration == nil, let durStr = format["duration"] as? String, let d = Double(durStr) {
                    info.duration = d
                }
                if info.bitrateKbps == nil, let brStr = format["bit_rate"] as? String, let br = Double(brStr) {
                    info.bitrateKbps = Int((br / 1000.0).rounded())
                }
            }
            return info
        } catch {
            return FFProbeInfo()
        }
    }

    private static func codecFromFFmpegName(_ name: String) -> AudioCodecKind {
        let lower = name.lowercased()
        if lower.contains("flac") { return .flac }
        if lower.contains("alac") { return .alac }
        if lower.contains("pcm") { return .wav }
        if lower.contains("mp3") { return .mp3 }
        if lower.contains("aac") { return .aac }
        if lower.contains("opus") { return .opus }
        if lower.contains("vorbis") { return .vorbis }
        if lower.contains("ape") { return .ape }
        if lower.contains("wavpack") { return .wavpack }
        if lower.contains("wma") { return .wma }
        return .unknown
    }

    public static func findExecutable(_ name: String) -> String? {
        let searchPaths = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)"
        ]
        for path in searchPaths where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }
}
