import Foundation

public enum DownsizeProfile: String, CaseIterable, Identifiable, Sendable {
    case smartAuto = "Smart Auto"
    case aac256 = "256 kbps AAC (.m4a)"
    case opus192 = "192 kbps Opus (.opus)"
    case flacRedbook = "44.1 kHz / 16-bit FLAC"

    public var id: String { rawValue }

    public var description: String {
        switch self {
        case .smartAuto:
            return "Upsampled Hi-Res FLAC → 44.1k/16-bit FLAC (lossless); Fake FLAC/WAV/MP3 → 256k AAC (.m4a)"
        case .aac256:
            return "Converts to 256 kbps AAC (.m4a) via Apple AudioToolbox, preserving tags & cover art"
        case .opus192:
            return "Converts to 192 kbps Opus (.opus) for maximum space savings"
        case .flacRedbook:
            return "Downsamples to 44.1 kHz / 16-bit FLAC (lossless for Redbook content)"
        }
    }
}

public struct DownsizeItemResult: Sendable {
    public let originalPath: String
    public let outputPath: String?
    public let bytesBefore: Int64
    public let bytesAfter: Int64
    public let succeeded: Bool
    public let errorMessage: String?

    public var bytesSaved: Int64 {
        succeeded ? max(0, bytesBefore - bytesAfter) : 0
    }
}

public struct DownsizePreviewResult: Sendable {
    public let previewURL: URL?
    public let bytesBefore: Int64
    public let bytesAfter: Int64
    public let effectiveProfile: DownsizeProfile
    public let errorMessage: String?

    public var bytesSaved: Int64 {
        max(0, bytesBefore - bytesAfter)
    }

    public var percentSaved: Double {
        guard bytesBefore > 0 else { return 0 }
        return (Double(bytesSaved) / Double(bytesBefore)) * 100.0
    }
}

public final class AudioDownsizer: Sendable {
    public init() {}

    /// Estimates the resulting file size in bytes for previewing space savings before downsizing.
    public func estimatedOutputBytes(for result: ScanResult, profile: DownsizeProfile) -> Int64 {
        let duration = max(1.0, result.metadata?.durationSeconds ?? 180.0)
        let effective = resolveProfile(for: result, requested: profile)
        switch effective {
        case .aac256:
            return Int64((duration * 256_000.0) / 8.0)
        case .opus192:
            return Int64((duration * 192_000.0) / 8.0)
        case .flacRedbook:
            return Int64((duration * 850_000.0) / 8.0)
        case .smartAuto:
            return Int64((duration * 256_000.0) / 8.0)
        }
    }

    public func resolveProfile(for result: ScanResult, requested: DownsizeProfile) -> DownsizeProfile {
        guard requested == .smartAuto else { return requested }
        if result.metrics?.hasRedbookShelfInHiRes == true && (result.metadata?.codec.isLossless == true) {
            return .flacRedbook
        }
        return .aac256
    }

    /// Generates a temporary downsized file in /tmp for A/B listening, exact size comparison,
    /// and spectrogram inspection without modifying anything in the user's music folder.
    public func generatePreview(result: ScanResult, profile: DownsizeProfile) -> DownsizePreviewResult {
        let srcURL = URL(fileURLWithPath: result.filePath)
        let bytesBefore = (try? srcURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            ?? result.metadata?.fileSizeBytes ?? 0
        let effective = resolveProfile(for: result, requested: profile)

        guard let ffmpegPath = AudioDecoder.findExecutable("ffmpeg") else {
            return DownsizePreviewResult(
                previewURL: nil,
                bytesBefore: bytesBefore,
                bytesAfter: bytesBefore,
                effectiveProfile: effective,
                errorMessage: "FFmpeg not found in PATH"
            )
        }

        let targetExt: String
        let codecArgs: [String]
        switch effective {
        case .aac256, .smartAuto:
            targetExt = "m4a"
            codecArgs = ["-map", "0:a:0", "-c:a", "aac_at", "-b:a", "256k", "-movflags", "+faststart"]
        case .opus192:
            targetExt = "opus"
            codecArgs = ["-map", "0:a:0", "-c:a", "libopus", "-b:a", "192k", "-vbr", "on"]
        case .flacRedbook:
            targetExt = "flac"
            codecArgs = ["-map", "0:a:0", "-ar", "44100", "-sample_fmt", "s16", "-c:a", "flac", "-compression_level", "8"]
        }

        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bb_preview_\(UUID().uuidString.prefix(8)).\(targetExt)")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = ["-y", "-v", "error", "-nostdin", "-i", srcURL.path] + codecArgs + [tmpURL.path]
        let errPipe = Pipe()
        proc.standardError = errPipe

        do {
            try proc.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()

            guard proc.terminationStatus == 0 else {
                try? FileManager.default.removeItem(at: tmpURL)
                let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    ?? "FFmpeg preview failed"
                return DownsizePreviewResult(
                    previewURL: nil,
                    bytesBefore: bytesBefore,
                    bytesAfter: bytesBefore,
                    effectiveProfile: effective,
                    errorMessage: msg
                )
            }

            let outSize = Int64((try? tmpURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            return DownsizePreviewResult(
                previewURL: tmpURL,
                bytesBefore: bytesBefore,
                bytesAfter: outSize,
                effectiveProfile: effective,
                errorMessage: nil
            )
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
            return DownsizePreviewResult(
                previewURL: nil,
                bytesBefore: bytesBefore,
                bytesAfter: bytesBefore,
                effectiveProfile: effective,
                errorMessage: error.localizedDescription
            )
        }
    }

    /// Safely transcodes a single audio file to a temporary output, verifies integrity & size,
    /// then moves the original to macOS Trash (if `trashOriginal` is true) and moves the new file into place.
    public func downsize(
        result: ScanResult,
        profile: DownsizeProfile,
        trashOriginal: Bool
    ) -> DownsizeItemResult {
        let srcURL = URL(fileURLWithPath: result.filePath)
        let bytesBefore = (try? srcURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            ?? result.metadata?.fileSizeBytes ?? 0

        guard let ffmpegPath = AudioDecoder.findExecutable("ffmpeg") else {
            return DownsizeItemResult(
                originalPath: result.filePath,
                outputPath: nil,
                bytesBefore: bytesBefore,
                bytesAfter: bytesBefore,
                succeeded: false,
                errorMessage: "FFmpeg not found in PATH"
            )
        }

        let effective = resolveProfile(for: result, requested: profile)
        let targetExt: String
        var codecArgs: [String]
        switch effective {
        case .aac256, .smartAuto:
            targetExt = "m4a"
            // Apple's built-in aac_at encoder is top-tier quality on macOS; map audio + optional cover art
            codecArgs = ["-map", "0:a:0", "-map", "0:v?", "-c:a", "aac_at", "-b:a", "256k", "-c:v", "copy", "-movflags", "+faststart"]
        case .opus192:
            targetExt = "opus"
            codecArgs = ["-map", "0:a:0", "-c:a", "libopus", "-b:a", "192k", "-vbr", "on"]
        case .flacRedbook:
            targetExt = "flac"
            codecArgs = ["-map", "0:a:0", "-map", "0:v?", "-ar", "44100", "-sample_fmt", "s16", "-c:a", "flac", "-compression_level", "8", "-c:v", "copy"]
        }

        let dirURL = srcURL.deletingLastPathComponent()
        let baseName = srcURL.deletingPathExtension().lastPathComponent
        let tempURL = dirURL.appendingPathComponent(".\(baseName).bb_tmp_\(UUID().uuidString.prefix(6)).\(targetExt)")

        // Compute final destination path; if keeping original with same extension, add " (downsized)" suffix
        var finalURL = dirURL.appendingPathComponent("\(baseName).\(targetExt)")
        if !trashOriginal && finalURL.path == srcURL.path {
            finalURL = dirURL.appendingPathComponent("\(baseName) (downsized).\(targetExt)")
        } else if finalURL.path != srcURL.path && FileManager.default.fileExists(atPath: finalURL.path) {
            finalURL = dirURL.appendingPathComponent("\(baseName) (downsized).\(targetExt)")
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = ["-y", "-v", "error", "-nostdin", "-i", srcURL.path, "-map_metadata", "0"] + codecArgs + [tempURL.path]
        let errPipe = Pipe()
        proc.standardError = errPipe

        do {
            try proc.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()

            guard proc.terminationStatus == 0 else {
                try? FileManager.default.removeItem(at: tempURL)
                let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    ?? "FFmpeg exited with code \(proc.terminationStatus)"
                return DownsizeItemResult(
                    originalPath: result.filePath,
                    outputPath: nil,
                    bytesBefore: bytesBefore,
                    bytesAfter: bytesBefore,
                    succeeded: false,
                    errorMessage: msg
                )
            }

            let outSize = Int64((try? tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            guard outSize > 1024 else {
                try? FileManager.default.removeItem(at: tempURL)
                return DownsizeItemResult(
                    originalPath: result.filePath,
                    outputPath: nil,
                    bytesBefore: bytesBefore,
                    bytesAfter: bytesBefore,
                    succeeded: false,
                    errorMessage: "Output file unexpectedly empty"
                )
            }

            if trashOriginal {
                try FileManager.default.trashItem(at: srcURL, resultingItemURL: nil)
            }

            if FileManager.default.fileExists(atPath: finalURL.path) {
                try FileManager.default.removeItem(at: finalURL)
            }
            try FileManager.default.moveItem(at: tempURL, to: finalURL)

            return DownsizeItemResult(
                originalPath: result.filePath,
                outputPath: finalURL.path,
                bytesBefore: bytesBefore,
                bytesAfter: outSize,
                succeeded: true,
                errorMessage: nil
            )
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return DownsizeItemResult(
                originalPath: result.filePath,
                outputPath: nil,
                bytesBefore: bytesBefore,
                bytesAfter: bytesBefore,
                succeeded: false,
                errorMessage: error.localizedDescription
            )
        }
    }
}
