import Foundation

public final class ForensicClassifier: Sendable {
    public init() {}

    public func classify(
        metadata: AudioMetadata,
        metrics: SpectralMetrics,
        integrity: IntegrityReport
    ) -> ForensicVerdict {
        let cutoffKHz = metrics.cutoffKHz
        let steepness = metrics.cliffSteepnessDbPerKHz
        let estSource = estimateSourceQuality(
            cutoffKHz: cutoffKHz,
            nyquistKHz: metadata.nyquistHz / 1000.0,
            hasRedbookShelf: metrics.hasRedbookShelfInHiRes
        )

        // 1. Frame corruption always takes priority.
        if integrity.checked && integrity.isCorrupted {
            return ForensicVerdict(
                status: .corrupted,
                confidence: .high,
                estimatedSource: estSource,
                summary: "Corrupted stream (\(integrity.errorCount) decode error(s)); cutoff \(fmt(cutoffKHz)) kHz"
            )
        }

        // 2. Guard against silent or ultra-dark acoustic/ambient tracks.
        if metrics.analyzedWindows == 0 || metrics.activePeakRMS < 0.005 {
            return ForensicVerdict(
                status: .lowConfidence,
                confidence: .low,
                estimatedSource: "Near-silent",
                summary: "Track is too quiet for reliable spectral analysis"
            )
        }

        if metrics.midHighEnergyDb < -52.0 && steepness < 12.0 && metrics.upperFloorDb > -65.0 {
            return ForensicVerdict(
                status: .lowConfidence,
                confidence: .low,
                estimatedSource: estSource,
                summary: "Very dark/mellow mastering (gradual roll-off, cutoff \(fmt(cutoffKHz)) kHz)"
            )
        }

        // 3. Evaluate lossless containers (FLAC, WAV, AIFF, ALAC, APE, WavPack).
        if metadata.codec.isLossless {
            // Sharp brickwall well below 17.5 kHz -> clearly transcoded from ~128-160k lossy (e.g., YouTube AAC / MP3).
            if cutoffKHz < 16.6 && steepness >= 13.0 {
                return ForensicVerdict(
                    status: .fake,
                    confidence: .high,
                    estimatedSource: estSource,
                    summary: "Brickwall at \(fmt(cutoffKHz)) kHz (\(fmt(steepness)) dB/kHz) in \(metadata.codec.displayName) — likely transcoded from \(estSource)"
                )
            }

            if cutoffKHz < 17.5 && steepness >= 15.0 {
                return ForensicVerdict(
                    status: .fake,
                    confidence: .high,
                    estimatedSource: estSource,
                    summary: "Brickwall at \(fmt(cutoffKHz)) kHz (\(fmt(steepness)) dB/kHz) in \(metadata.codec.displayName) — likely transcoded from \(estSource)"
                )
            }

            if cutoffKHz < 19.2 && steepness >= 18.0 {
                return ForensicVerdict(
                    status: .fake,
                    confidence: .medium,
                    estimatedSource: estSource,
                    summary: "Sharp cutoff at \(fmt(cutoffKHz)) kHz (\(fmt(steepness)) dB/kHz) in \(metadata.codec.displayName) — likely \(estSource)"
                )
            }

            // 48 kHz lossless container with a sharp ~19.5-21.2 kHz brickwall into a dead upper floor
            // is a classic Opus/YouTube, 320k transcode, or 44.1->48 kHz upsample signature.
            if metadata.sampleRate >= 47500.0 && metadata.sampleRate <= 49000.0
                && cutoffKHz >= 19.5 && cutoffKHz <= 21.2
                && (steepness >= 16.0 || (steepness >= 11.5 && metrics.upperFloorDb < -50.0)) {
                return ForensicVerdict(
                    status: .suspicious,
                    confidence: steepness >= 16.0 ? .medium : .low,
                    estimatedSource: "Opus (YouTube) / ~320 kbps",
                    summary: "Sharp \(fmt(steepness)) dB/kHz brickwall at \(fmt(cutoffKHz)) kHz in 48 kHz \(metadata.codec.displayName) — typical Opus/YouTube or 320k transcode"
                )
            }

            if cutoffKHz < 19.8 && steepness >= 13.0 {
                return ForensicVerdict(
                    status: .suspicious,
                    confidence: .medium,
                    estimatedSource: estSource,
                    summary: "Shelf at \(fmt(cutoffKHz)) kHz (\(fmt(steepness)) dB/kHz) — possible high-bitrate lossy transcode or mastering filter"
                )
            }

            // Gradual roll-off below 17.5 kHz without a steep codec cliff -> likely vintage/vinyl/acoustic.
            if cutoffKHz < 17.5 && steepness < 13.0 {
                return ForensicVerdict(
                    status: .lowConfidence,
                    confidence: .low,
                    estimatedSource: "Natural roll-off (~\(fmt(cutoffKHz)) kHz)",
                    summary: "Gradual roll-off at \(fmt(cutoffKHz)) kHz (\(fmt(steepness)) dB/kHz) — likely vintage/acoustic mastering, not a sharp codec cliff"
                )
            }

            // Hi-Res (>48 kHz) upsampled from 44.1 kHz Redbook
            if metrics.hasRedbookShelfInHiRes {
                return ForensicVerdict(
                    status: .suspicious,
                    confidence: .high,
                    estimatedSource: "Lossless 44.1 kHz (upsampled)",
                    summary: "Hi-Res \(Int(metadata.sampleRate / 1000)) kHz container has a sharp shelf at ~22 kHz (likely upsampled from 44.1 kHz)"
                )
            }

            return ForensicVerdict(
                status: .genuine,
                confidence: cutoffKHz >= 20.5 ? .high : .medium,
                estimatedSource: metadata.sampleRate > 50000 && cutoffKHz > 23.0 ? "True Hi-Res Lossless" : "Lossless",
                summary: "Full-band \(metadata.codec.displayName) (ceiling \(fmt(cutoffKHz)) kHz)"
            )
        }

        // 4. Evaluate Opus (naturally caps at 20 kHz by design).
        if metadata.codec == .opus {
            let claimed = metadata.claimedBitrateKbps ?? 0
            if claimed >= 128 && cutoffKHz < 16.2 && steepness >= 18.0 {
                return ForensicVerdict(
                    status: .fake,
                    confidence: .medium,
                    estimatedSource: estSource,
                    summary: "Opus \(claimed) kbps shows low cutoff at \(fmt(cutoffKHz)) kHz (likely transcoded from \(estSource))"
                )
            }
            return ForensicVerdict(
                status: .genuine,
                confidence: .high,
                estimatedSource: "Opus",
                summary: "Opus bandwidth looks consistent (ceiling \(fmt(cutoffKHz)) kHz)"
            )
        }

        // 5. Evaluate lossy codecs (MP3, AAC/M4A, Vorbis, WMA) against claimed bitrate.
        let claimed = metadata.claimedBitrateKbps ?? 0

        if claimed >= 280 {
            // Claimed 320 kbps (or high-bitrate AAC/MP3)
            if cutoffKHz < 17.0 && steepness >= 16.0 {
                return ForensicVerdict(
                    status: .fake,
                    confidence: .high,
                    estimatedSource: estSource,
                    summary: "Claimed \(claimed) kbps \(metadata.codec.displayName) has brickwall at \(fmt(cutoffKHz)) kHz — likely upscaled from \(estSource)"
                )
            }
            if cutoffKHz < 18.4 && steepness >= 18.0 {
                return ForensicVerdict(
                    status: .suspicious,
                    confidence: .medium,
                    estimatedSource: estSource,
                    summary: "Claimed \(claimed) kbps \(metadata.codec.displayName) cuts off at \(fmt(cutoffKHz)) kHz (looks closer to \(estSource))"
                )
            }
        } else if claimed >= 180 {
            // Claimed 192–256 kbps
            if cutoffKHz < 16.2 && steepness >= 18.0 {
                return ForensicVerdict(
                    status: .fake,
                    confidence: .medium,
                    estimatedSource: estSource,
                    summary: "Claimed \(claimed) kbps \(metadata.codec.displayName) cuts off at \(fmt(cutoffKHz)) kHz — likely upscaled from \(estSource)"
                )
            }
        }

        if cutoffKHz < 16.0 && steepness < 14.0 && claimed >= 256 {
            return ForensicVerdict(
                status: .lowConfidence,
                confidence: .low,
                estimatedSource: "Natural roll-off",
                summary: "Gradual roll-off at \(fmt(cutoffKHz)) kHz in \(claimed) kbps \(metadata.codec.displayName) (no sharp brickwall)"
            )
        }

        return ForensicVerdict(
            status: .genuine,
            confidence: .high,
            estimatedSource: claimed > 0 ? "\(metadata.codec.displayName) ~\(claimed) kbps" : metadata.codec.displayName,
            summary: "Cutoff \(fmt(cutoffKHz)) kHz matches claimed \(claimed > 0 ? "\(claimed) kbps " : "")\(metadata.codec.displayName)"
        )
    }

    private func estimateSourceQuality(cutoffKHz: Double, nyquistKHz: Double, hasRedbookShelf: Bool) -> String {
        if hasRedbookShelf {
            return "44.1 kHz Lossless (upsampled)"
        }
        if cutoffKHz >= 23.0 && nyquistKHz > 25.0 {
            return "Hi-Res Lossless"
        }
        if cutoffKHz >= 20.5 {
            return "Lossless"
        }
        if cutoffKHz >= 19.3 {
            return "~320 kbps / V0"
        }
        if cutoffKHz >= 18.2 {
            return "~192–256 kbps"
        }
        if cutoffKHz >= 16.5 {
            return "~160–192 kbps"
        }
        if cutoffKHz >= 13.0 {
            return "~128 kbps"
        }
        return "<128 kbps"
    }

    private func fmt(_ value: Double) -> String {
        String(format: "%.1f", value)
    }
}
