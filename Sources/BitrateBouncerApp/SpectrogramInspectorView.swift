import BitrateBouncerCore
import SwiftUI

struct SpectrogramInspectorView: View {
    let row: ScanRow
    let spectrogramImage: NSImage?
    let spectrumBinsHz: [Double]
    let spectrumPowerDb: [Double]
    let isLoading: Bool
    let currentTag: TriageTag?
    @ObservedObject var audioPlayer: AudioPlayerManager
    let onToggleTag: (TriageTag) -> Void
    let onRevealInFinder: () -> Void
    let onSavePNG: () -> Void

    @State private var hoverYFraction: Double? = nil

    private var nyquistKHz: Double {
        (row.result.metadata?.nyquistHz ?? 22050.0) / 1000.0
    }

    private var isCurrentTrackPlaying: Bool {
        audioPlayer.loadedPath == row.result.filePath && audioPlayer.isPlaying
    }

    private var playbackDuration: Double {
        if audioPlayer.loadedPath == row.result.filePath && audioPlayer.duration > 0 {
            return audioPlayer.duration
        }
        return row.result.metadata?.durationSeconds ?? 0
    }

    private var playbackTime: Double {
        audioPlayer.loadedPath == row.result.filePath ? audioPlayer.currentTime : 0
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Header
                HStack(alignment: .top, spacing: 10) {
                    StatusBadgeView(status: row.result.verdict.status, large: true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.fileName)
                            .font(.headline)
                            .lineLimit(2)
                            .textSelection(.enabled)
                        Text(row.result.filePath)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                    Spacer()
                }

                // Verdict Banner
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.result.verdict.summary)
                        .font(.callout)
                        .fontWeight(.medium)
                    HStack(spacing: 12) {
                        Label("Est. Source: \(row.result.verdict.estimatedSource)", systemImage: "waveform.path.ecg")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Label("Confidence: \(row.result.verdict.confidence.rawValue)", systemImage: "checkmark.shield")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))

                // Inline Audio Player (Play / Pause + Seek)
                HStack(spacing: 10) {
                    Button {
                        audioPlayer.togglePlayPause(
                            path: row.result.filePath,
                            fallbackDuration: row.result.metadata?.durationSeconds ?? 0
                        )
                    } label: {
                        Image(systemName: isCurrentTrackPlaying ? "pause.fill" : "play.fill")
                            .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help(isCurrentTrackPlaying ? "Pause playback" : "Play track preview")

                    Text(formatDuration(playbackTime))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()

                    Slider(
                        value: Binding(
                            get: { playbackTime },
                            set: { newVal in
                                if audioPlayer.loadedPath != row.result.filePath {
                                    audioPlayer.loadIfNeeded(
                                        path: row.result.filePath,
                                        fallbackDuration: row.result.metadata?.durationSeconds ?? 0
                                    )
                                }
                                audioPlayer.seek(to: newVal)
                            }
                        ),
                        in: 0...max(1.0, playbackDuration)
                    )
                    .controlSize(.small)

                    Text(formatDuration(playbackDuration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))

                // Metric Grid
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    MetricChip(title: "FORMAT", value: row.codecName)
                    MetricChip(
                        title: "SAMPLE RATE",
                        value: row.sampleRateHz > 0 ? String(format: "%.1f kHz", row.sampleRateHz / 1000.0) : "-"
                    )
                    MetricChip(
                        title: "CLAIMED",
                        value: row.claimedBitrateKbps > 0 ? "\(row.claimedBitrateKbps) kbps" : "-"
                    )
                    MetricChip(
                        title: "CUTOFF",
                        value: row.result.metrics != nil ? String(format: "%.1f kHz", row.cutoffKHz) : "-"
                    )
                    MetricChip(
                        title: "CLIFF SLOPE",
                        value: row.result.metrics != nil ? String(format: "%.1f dB/kHz", row.cliffSteepness) : "-"
                    )
                    MetricChip(
                        title: "DURATION",
                        value: formatDuration(row.result.metadata?.durationSeconds ?? 0)
                    )
                }

                // Interactive Spectrogram
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Spectrogram")
                            .font(.subheadline)
                            .fontWeight(.semibold)
                        Spacer()
                        if let frac = hoverYFraction {
                            let khz = max(0, min(nyquistKHz, (1.0 - frac) * nyquistKHz))
                            Text(String(format: "Cursor: %.2f kHz", khz))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.cyan)
                        } else if let metrics = row.result.metrics {
                            Text(String(format: "Cutoff line: %.1f kHz", metrics.cutoffKHz))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(alignment: .top, spacing: 6) {
                        // Y-axis kHz labels
                        VStack {
                            ForEach(frequencyTicks(), id: \.self) { khz in
                                Text(String(format: "%.0fk", khz))
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                if khz != frequencyTicks().last {
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                        .frame(width: 28, height: 220)

                        // Spectrogram image + hover crosshair
                        ZStack {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.black.opacity(0.9))

                            if isLoading {
                                ProgressView("Rendering spectrogram…")
                                    .controlSize(.small)
                            } else if let img = spectrogramImage {
                                GeometryReader { geo in
                                    ZStack(alignment: .topLeading) {
                                        Image(nsImage: img)
                                            .resizable()
                                            .interpolation(.medium)
                                            .id(row.id)
                                            .frame(width: geo.size.width, height: geo.size.height)

                                        if let frac = hoverYFraction {
                                            let y = max(0, min(geo.size.height, frac * geo.size.height))
                                            Path { p in
                                                p.move(to: CGPoint(x: 0, y: y))
                                                p.addLine(to: CGPoint(x: geo.size.width, y: y))
                                            }
                                            .stroke(Color.white.opacity(0.75), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                                        }

                                        // Vertical playhead line during playback / seeking
                                        if playbackDuration > 0 && (isCurrentTrackPlaying || playbackTime > 0) {
                                            let prog = max(0, min(1, playbackTime / playbackDuration))
                                            let px = prog * geo.size.width
                                            Path { p in
                                                p.move(to: CGPoint(x: px, y: 0))
                                                p.addLine(to: CGPoint(x: px, y: geo.size.height))
                                            }
                                            .stroke(Color.white.opacity(0.92), lineWidth: 1.5)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                    .gesture(
                                        DragGesture(minimumDistance: 0)
                                            .onChanged { value in
                                                guard playbackDuration > 0 else { return }
                                                let frac = max(0, min(1, value.location.x / max(1, geo.size.width)))
                                                if audioPlayer.loadedPath != row.result.filePath {
                                                    audioPlayer.loadIfNeeded(
                                                        path: row.result.filePath,
                                                        fallbackDuration: playbackDuration
                                                    )
                                                }
                                                audioPlayer.seek(to: frac * playbackDuration)
                                            }
                                    )
                                    .onContinuousHover { phase in
                                        switch phase {
                                        case .active(let loc):
                                            hoverYFraction = max(0, min(1, loc.y / max(1, geo.size.height)))
                                        case .ended:
                                            hoverYFraction = nil
                                        }
                                    }
                                }
                            } else {
                                Text("No spectrogram available")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(height: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.primary.opacity(0.15), lineWidth: 1)
                        )
                    }
                }

                // Averaged Spectrum Profile Curve
                let bins = spectrumBinsHz.isEmpty ? (row.result.metrics?.spectrumBinsHz ?? []) : spectrumBinsHz
                let power = spectrumPowerDb.isEmpty ? (row.result.metrics?.spectrumPowerDb ?? []) : spectrumPowerDb
                if let metrics = row.result.metrics, !bins.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Averaged Spectral Profile (Active Windows)")
                                .font(.subheadline)
                                .fontWeight(.semibold)
                            Spacer()
                            Text("0 kHz → \(String(format: "%.1f kHz", nyquistKHz))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        let nyqHz = row.result.metadata?.nyquistHz ?? 22050.0
                        let linkedHoverHz: Double? = hoverYFraction.map { max(0, min(nyqHz, (1.0 - $0) * nyqHz)) }
                        SpectrumCurveView(
                            binsHz: bins,
                            powerDb: power,
                            cutoffHz: metrics.cutoffHz,
                            nyquistHz: nyqHz,
                            hoverHz: linkedHoverHz
                        )
                        .frame(height: 145)
                        .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.primary.opacity(0.15), lineWidth: 1)
                        )
                    }
                }

                // Integrity Errors (if any)
                if row.result.integrity.isCorrupted && !row.result.integrity.sampleErrors.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Stream Corruption Errors (\(row.result.integrity.errorCount))")
                            .font(.subheadline)
                            .fontWeight(.semibold)
                            .foregroundStyle(.pink)
                        ForEach(row.result.integrity.sampleErrors, id: \.self) { err in
                            Text("• \(err)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.pink.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }

                // Triage Tagging Controls (with hotkey hints)
                HStack(spacing: 8) {
                    Button {
                        onToggleTag(.downsize)
                    } label: {
                        Label("Downsize [D]", systemImage: currentTag == .downsize ? "arrow.down.circle.fill" : "arrow.down.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(currentTag == .downsize ? .orange : .gray.opacity(0.45))

                    Button {
                        onToggleTag(.leaveBe)
                    } label: {
                        Label("Leave Be [A]", systemImage: currentTag == .leaveBe ? "checkmark.circle.fill" : "checkmark.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(currentTag == .leaveBe ? .green : .gray.opacity(0.45))

                    Button {
                        onToggleTag(.delete)
                    } label: {
                        Label("Delete [X]", systemImage: currentTag == .delete ? "trash.circle.fill" : "trash.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(currentTag == .delete ? .red : .gray.opacity(0.45))

                    Spacer()
                }

                // Actions
                HStack(spacing: 10) {
                    Button {
                        onRevealInFinder()
                    } label: {
                        Label("Reveal in Finder", systemImage: "folder")
                    }

                    Button {
                        onSavePNG()
                    } label: {
                        Label("Save Spectrogram PNG", systemImage: "square.and.arrow.down")
                    }
                    .disabled(row.result.metrics == nil)

                    Spacer()
                }
                .padding(.top, 4)
            }
            .padding(16)
        }
    }

    private func frequencyTicks() -> [Double] {
        let top = nyquistKHz
        let step = top > 30 ? 8.0 : 4.0
        var ticks: [Double] = [top]
        var f = floor((top - 1.0) / step) * step
        while f >= 0 {
            ticks.append(f)
            f -= step
        }
        return ticks
    }

    private func formatDuration(_ seconds: Double) -> String {
        guard seconds > 0 else { return "-" }
        let total = Int(seconds.rounded())
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }
}

private struct MetricChip: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct SpectrumCurveView: View {
    let binsHz: [Double]
    let powerDb: [Double]
    let cutoffHz: Double
    let nyquistHz: Double
    var hoverHz: Double? = nil

    private var nyquistKHz: Double { nyquistHz / 1000.0 }

    private func xTicksKHz() -> [Double] {
        let top = nyquistKHz
        let step: Double = top > 30 ? 8.0 : 4.0
        var ticks: [Double] = []
        var f = 0.0
        while f <= top - (step * 0.45) {
            ticks.append(f)
            f += step
        }
        ticks.append(top)
        return ticks
    }

    var body: some View {
        let leftPad: CGFloat = 30
        let bottomPad: CGFloat = 18
        let topPad: CGFloat = 6
        let rightPad: CGFloat = 8

        Canvas { ctx, size in
            guard binsHz.count == powerDb.count, binsHz.count > 2, nyquistHz > 0 else { return }

            let plotRect = CGRect(
                x: leftPad,
                y: topPad,
                width: max(1, size.width - leftPad - rightPad),
                height: max(1, size.height - topPad - bottomPad)
            )

            let minDb = -95.0
            let maxDb = 0.0
            let dbRange = maxDb - minDb

            // Horizontal dB grid lines + Y-axis scale labels (0, -20, -40, -60, -80 dB)
            for db in stride(from: 0.0, through: -80.0, by: -20.0) {
                let y = plotRect.minY + CGFloat((maxDb - db) / dbRange) * plotRect.height
                var grid = Path()
                grid.move(to: CGPoint(x: plotRect.minX, y: y))
                grid.addLine(to: CGPoint(x: plotRect.maxX, y: y))
                ctx.stroke(grid, with: .color(.white.opacity(db == 0 ? 0.14 : 0.09)), lineWidth: 1)

                let labelText = Text(String(format: "%.0f", db))
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundColor(.secondary)
                ctx.draw(labelText, at: CGPoint(x: leftPad - 4, y: y), anchor: .trailing)
            }

            // Vertical kHz grid lines + X-axis scale labels
            let xTicks = xTicksKHz()
            for khz in xTicks {
                let frac = min(1.0, max(0.0, khz / nyquistKHz))
                let x = plotRect.minX + CGFloat(frac) * plotRect.width
                var vGrid = Path()
                vGrid.move(to: CGPoint(x: x, y: plotRect.minY))
                vGrid.addLine(to: CGPoint(x: x, y: plotRect.maxY))
                ctx.stroke(vGrid, with: .color(.white.opacity(0.08)), lineWidth: 1)

                let label = khz == nyquistKHz && khz.truncatingRemainder(dividingBy: 1) != 0
                    ? String(format: "%.1fk", khz)
                    : String(format: "%.0fk", khz)
                let anchor: UnitPoint = frac < 0.03 ? .leading : (frac > 0.97 ? .trailing : .center)
                let tickText = Text(label)
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundColor(.secondary)
                ctx.draw(tickText, at: CGPoint(x: x, y: plotRect.maxY + 9), anchor: anchor)
            }

            // Spectral curve path
            let strideStep = max(1, binsHz.count / max(1, Int(plotRect.width)))
            var curve = Path()
            var started = false
            for idx in stride(from: 0, to: binsHz.count, by: strideStep) {
                let x = plotRect.minX + CGFloat(binsHz[idx] / nyquistHz) * plotRect.width
                let clampedDb = max(minDb, min(maxDb, powerDb[idx]))
                let y = plotRect.minY + CGFloat((maxDb - clampedDb) / dbRange) * plotRect.height
                if !started {
                    curve.move(to: CGPoint(x: x, y: y))
                    started = true
                } else {
                    curve.addLine(to: CGPoint(x: x, y: y))
                }
            }

            // Fill under curve
            var fillPath = curve
            fillPath.addLine(to: CGPoint(x: plotRect.maxX, y: plotRect.maxY))
            fillPath.addLine(to: CGPoint(x: plotRect.minX, y: plotRect.maxY))
            fillPath.closeSubpath()
            ctx.fill(
                fillPath,
                with: .linearGradient(
                    Gradient(colors: [Color.orange.opacity(0.45), Color.purple.opacity(0.1)]),
                    startPoint: CGPoint(x: plotRect.minX, y: plotRect.minY),
                    endPoint: CGPoint(x: plotRect.minX, y: plotRect.maxY)
                )
            )
            ctx.stroke(curve, with: .color(.orange), lineWidth: 1.5)

            // Vertical cutoff line + inline kHz callout
            let cutoffFrac = min(1.0, max(0.0, cutoffHz / nyquistHz))
            let cutoffX = plotRect.minX + CGFloat(cutoffFrac) * plotRect.width
            var cutLine = Path()
            cutLine.move(to: CGPoint(x: cutoffX, y: plotRect.minY))
            cutLine.addLine(to: CGPoint(x: cutoffX, y: plotRect.maxY))
            ctx.stroke(
                cutLine,
                with: .color(.cyan),
                style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])
            )

            let calloutAnchor: UnitPoint = cutoffFrac > 0.78 ? .trailing : .leading
            let calloutOffset: CGFloat = cutoffFrac > 0.78 ? -5 : 5
            let cutLabel = Text(String(format: "%.1f kHz", cutoffHz / 1000.0))
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(.cyan)
            ctx.draw(cutLabel, at: CGPoint(x: cutoffX + calloutOffset, y: plotRect.minY + 9), anchor: calloutAnchor)

            // Linked vertical hover line + curve intersection dot when hovering on the spectrogram
            if let hHz = hoverHz {
                let hFrac = min(1.0, max(0.0, hHz / nyquistHz))
                let hx = plotRect.minX + CGFloat(hFrac) * plotRect.width
                var hLine = Path()
                hLine.move(to: CGPoint(x: hx, y: plotRect.minY))
                hLine.addLine(to: CGPoint(x: hx, y: plotRect.maxY))
                ctx.stroke(
                    hLine,
                    with: .color(.white.opacity(0.85)),
                    style: StrokeStyle(lineWidth: 1.2, dash: [3, 3])
                )

                // Find corresponding dB on curve
                let binIdx = min(powerDb.count - 1, max(0, Int(hFrac * Double(powerDb.count - 1))))
                let dbVal = max(minDb, min(maxDb, powerDb[binIdx]))
                let hy = plotRect.minY + CGFloat((maxDb - dbVal) / dbRange) * plotRect.height
                let dotRect = CGRect(x: hx - 3.5, y: hy - 3.5, width: 7, height: 7)
                ctx.fill(Path(ellipseIn: dotRect), with: .color(.white))

                let hAnchor: UnitPoint = hFrac > 0.72 ? .trailing : .leading
                let hOffset: CGFloat = hFrac > 0.72 ? -6 : 6
                let hText = Text(String(format: "%.1fk · %.0f dB", hHz / 1000.0, dbVal))
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white)
                ctx.draw(hText, at: CGPoint(x: hx + hOffset, y: plotRect.maxY - 10), anchor: hAnchor)
            }
        }
    }
}

struct StatusBadgeView: View {
    let status: VerdictStatus
    var large: Bool = false

    private var label: String {
        switch status {
        case .genuine: return "PASS"
        case .suspicious: return "WARN"
        case .fake: return "FAKE"
        case .corrupted: return "CRPT"
        case .lowConfidence: return "LOWC"
        case .error: return "ERR"
        }
    }

    private var color: Color {
        switch status {
        case .genuine: return .green
        case .suspicious: return .orange
        case .fake: return .red
        case .corrupted: return .pink
        case .lowConfidence: return .cyan
        case .error: return .gray
        }
    }

    var body: some View {
        Text(label)
            .font(.system(size: large ? 12 : 10, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, large ? 8 : 6)
            .padding(.vertical, large ? 4 : 2)
            .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(color.opacity(0.35), lineWidth: 1)
            )
    }
}
