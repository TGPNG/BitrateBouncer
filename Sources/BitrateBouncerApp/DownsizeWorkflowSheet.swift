import BitrateBouncerCore
import SwiftUI

struct DownsizeWorkflowSheet: View {
    @ObservedObject var viewModel: ScannerViewModel
    @Environment(\.dismiss) private var dismiss

    enum Step {
        case reviewSpectrograms
        case finalConfirmation
        case running
        case paused
        case finished
    }

    enum ABSource: String, CaseIterable, Identifiable {
        case original = "Original"
        case downsized = "Downsized"
        var id: String { rawValue }
    }

    @State private var step: Step = .reviewSpectrograms
    @State private var selectedID: ScanRow.ID? = nil
    @State private var profile: DownsizeProfile = .smartAuto
    @State private var trashOriginals: Bool = true
    @State private var enlargedImage: NSImage? = nil
    @State private var enlargedBinsHz: [Double] = []
    @State private var enlargedPowerDb: [Double] = []
    @State private var isLoadingPreview: Bool = false
    @State private var hoverYFraction: Double? = nil

    // A/B Downsized Preview state
    @StateObject private var abPlayer = AudioPlayerManager()
    @State private var abSource: ABSource = .original
    @State private var isGeneratingAB: Bool = false
    @State private var abPreviewResult: DownsizePreviewResult? = nil
    @State private var abDownsizedImage: NSImage? = nil
    @State private var abDownsizedBinsHz: [Double] = []
    @State private var abDownsizedPowerDb: [Double] = []
    @State private var abTask: Task<Void, Never>? = nil

    // Execution state
    @State private var processedCount: Int = 0
    @State private var totalToProcess: Int = 0
    @State private var currentFileName: String = ""
    @State private var itemResults: [DownsizeItemResult] = []
    @State private var bytesSavedSoFar: Int64 = 0
    @State private var elapsedSeconds: Double = 0
    @State private var priorElapsedSeconds: Double = 0
    @State private var downsizeCancelToken: ScanCancelToken? = nil
    @State private var downsizeTask: Task<Void, Never>? = nil
    @State private var previewTask: Task<Void, Never>? = nil

    private let downsizer = AudioDownsizer()

    private var queuedRows: [ScanRow] {
        viewModel.downsizeTaggedRows
    }

    private var activeRow: ScanRow? {
        if let id = selectedID, let match = queuedRows.first(where: { $0.id == id }) {
            return match
        }
        return queuedRows.first
    }

    private var totalCurrentBytes: Int64 {
        queuedRows.reduce(0) { $0 + ($1.result.metadata?.fileSizeBytes ?? 0) }
    }

    private var totalEstimatedBytes: Int64 {
        queuedRows.reduce(0) { $0 + downsizer.estimatedOutputBytes(for: $1.result, profile: profile) }
    }

    private var estimatedSavingsBytes: Int64 {
        max(0, totalCurrentBytes - totalEstimatedBytes)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Image(systemName: "arrow.down.right.and.arrow.up.left.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Downsize Workflow — \(stepTitle)")
                        .font(.headline)
                    Text(stepSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if step != .running {
                    Button("Close") {
                        previewTask?.cancel()
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
            }
            .padding(14)
            .background(.bar)
            Divider()

            // Main content by step
            Group {
                switch step {
                case .reviewSpectrograms:
                    reviewStepView
                case .finalConfirmation:
                    finalConfirmationView
                case .running:
                    runningStepView
                case .paused:
                    pausedStepView
                case .finished:
                    finishedStepView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 980, height: 700)
        .onAppear {
            selectedID = queuedRows.first?.id
            loadEnlargedPreview()
        }
        .onChange(of: selectedID) { _ in
            cleanupABPreview()
            loadEnlargedPreview()
        }
        .onChange(of: profile) { _ in
            cleanupABPreview()
        }
        .onChange(of: abSource) { newSrc in
            guard let row = activeRow else { return }
            let dur = row.result.metadata?.durationSeconds ?? 0
            if newSrc == .downsized, let tmpURL = abPreviewResult?.previewURL {
                abPlayer.switchSourcePreservingTime(to: tmpURL.path, fallbackDuration: dur)
            } else {
                abPlayer.switchSourcePreservingTime(to: row.result.filePath, fallbackDuration: dur)
            }
        }
        .onDisappear {
            previewTask?.cancel()
            cleanupABPreview()
        }
    }

    private var stepTitle: String {
        switch step {
        case .reviewSpectrograms: return "Step 1 of 2: Enlarged Spectrogram Verification"
        case .finalConfirmation: return "Step 2 of 2: Final Confirmation"
        case .running: return "Downsizing Tracks…"
        case .paused: return "Downsize Paused"
        case .finished: return "Downsize Complete"
        }
    }

    private var stepSubtitle: String {
        switch step {
        case .reviewSpectrograms:
            return "Inspect each track's enlarged spectrogram before downsizing. Remove any track that looks genuine."
        case .finalConfirmation:
            return "Double-check your settings before modifying files on disk."
        case .running:
            return "Transcoding in parallel via FFmpeg with metadata & cover art preserved."
        case .paused:
            return "Completed tracks are saved. Click Continue to resume the remaining files, or Close to finish later."
        case .finished:
            return "All selected tracks have been processed."
        }
    }

    // MARK: - Step 1: Enlarged Spectrogram Review

    private var reviewStepView: some View {
        VStack(spacing: 0) {
            if queuedRows.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("No Tracks Tagged for Downsize")
                        .font(.title3.bold())
                    Text("Select tracks in the main table and press D to tag them for downsizing.")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    // Left list of queued tracks
                    List(queuedRows, selection: $selectedID) { row in
                        HStack(spacing: 8) {
                            StatusBadgeView(status: row.result.verdict.status)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.fileName)
                                    .font(.callout)
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    Text(formatBytes(row.result.metadata?.fileSizeBytes ?? 0))
                                    Text("→")
                                    Text(formatBytes(downsizer.estimatedOutputBytes(for: row.result, profile: profile)))
                                        .foregroundStyle(.orange)
                                }
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                viewModel.setTriageTag(nil, for: row.id)
                                if selectedID == row.id {
                                    selectedID = queuedRows.first(where: { $0.id != row.id })?.id
                                }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove from downsize batch")
                        }
                        .padding(.vertical, 2)
                        .tag(row.id)
                    }
                    .frame(minWidth: 250, idealWidth: 280, maxWidth: 330)

                    // Right enlarged spectrogram inspector
                    if let row = activeRow {
                        enlargedInspector(for: row)
                    }
                }
            }

            Divider()

            // Footer options + Step 1 confirmation button
            HStack(spacing: 14) {
                Picker("Target:", selection: $profile) {
                    ForEach(DownsizeProfile.allCases) { p in
                        Text(p.rawValue).tag(p)
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 240)

                Toggle("Move originals to Trash (recoverable)", isOn: $trashOriginals)
                    .toggleStyle(.checkbox)

                Spacer()

                VStack(alignment: .trailing, spacing: 1) {
                    Text("\(queuedRows.count) file(s): \(formatBytes(totalCurrentBytes)) → ~\(formatBytes(totalEstimatedBytes))")
                        .font(.caption.monospacedDigit())
                    Text("Est. savings: ~\(formatBytes(estimatedSavingsBytes))")
                        .font(.caption.bold().monospacedDigit())
                        .foregroundStyle(.green)
                }

                Button("Review Final Confirmation →") {
                    step = .finalConfirmation
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .disabled(queuedRows.isEmpty)
            }
            .padding(14)
            .background(.bar)
        }
    }

    private func enlargedInspector(for row: ScanRow) -> some View {
        let nyquistKHz = (row.result.metadata?.nyquistHz ?? 22050.0) / 1000.0
        let resolved = downsizer.resolveProfile(for: row.result, requested: profile)
        let showingDownsized = (abSource == .downsized && abDownsizedImage != nil)
        let displayedImg = showingDownsized ? abDownsizedImage : enlargedImage
        let displayedBins = (showingDownsized && !abDownsizedBinsHz.isEmpty) ? abDownsizedBinsHz : enlargedBinsHz
        let displayedPower = (showingDownsized && !abDownsizedPowerDb.isEmpty) ? abDownsizedPowerDb : enlargedPowerDb
        let activePlayPath = (abSource == .downsized && abPreviewResult?.previewURL != nil)
            ? abPreviewResult!.previewURL!.path
            : row.result.filePath
        let trackDuration = row.result.metadata?.durationSeconds ?? 0

        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    StatusBadgeView(status: row.result.verdict.status, large: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.fileName)
                            .font(.headline)
                        Text("\(row.codecName) • \(String(format: "%.1f kHz", row.sampleRateHz / 1000.0)) • Cutoff \(String(format: "%.1f kHz", row.cutoffKHz)) • Cliff \(String(format: "%.1f dB/kHz", row.cliffSteepness)) • Target: \(resolved.rawValue)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                // A/B Preview Bar (Original vs. Downsized audio + exact file size + spectrogram toggle)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Button {
                            abPlayer.togglePlayPause(path: activePlayPath, fallbackDuration: trackDuration)
                        } label: {
                            Image(systemName: (abPlayer.loadedPath == activePlayPath && abPlayer.isPlaying) ? "pause.fill" : "play.fill")
                                .frame(width: 14, height: 14)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        if abPreviewResult?.previewURL != nil {
                            Picker("", selection: $abSource) {
                                ForEach(ABSource.allCases) { src in
                                    Text(src.rawValue).tag(src)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 180)
                            .controlSize(.small)
                        } else {
                            Button {
                                generateABPreview(for: row)
                            } label: {
                                if isGeneratingAB {
                                    HStack(spacing: 5) {
                                        ProgressView().controlSize(.mini)
                                        Text("Encoding A/B Preview…")
                                    }
                                } else {
                                    Label("Generate A/B Preview", systemImage: "waveform.and.magnifyingglass")
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isGeneratingAB)
                        }

                        Slider(
                            value: Binding(
                                get: { abPlayer.loadedPath == activePlayPath ? abPlayer.currentTime : 0 },
                                set: { newSec in
                                    if abPlayer.loadedPath != activePlayPath {
                                        abPlayer.loadIfNeeded(path: activePlayPath, fallbackDuration: trackDuration)
                                    }
                                    abPlayer.seek(to: newSec)
                                }
                            ),
                            in: 0...max(1.0, abPlayer.duration > 0 ? abPlayer.duration : trackDuration)
                        )
                        .controlSize(.small)

                        if let preview = abPreviewResult, preview.previewURL != nil {
                            Text("\(formatBytes(preview.bytesBefore)) → \(formatBytes(preview.bytesAfter)) (-\(String(format: "%.0f%%", preview.percentSaved)))")
                                .font(.caption.bold().monospacedDigit())
                                .foregroundStyle(.green)
                                .fixedSize()
                        } else if let err = abPreviewResult?.errorMessage {
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))

                // Enlarged Spectrogram (300pt tall)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(showingDownsized ? "Enlarged Spectrogram (Downsized Preview)" : "Enlarged Spectrogram (Original)")
                            .font(.subheadline.bold())
                            .foregroundStyle(showingDownsized ? .orange : .primary)
                        Spacer()
                        if let frac = hoverYFraction {
                            let khz = max(0, min(nyquistKHz, (1.0 - frac) * nyquistKHz))
                            Text(String(format: "Cursor: %.2f kHz", khz))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.cyan)
                        } else {
                            Text(String(format: "Detected cutoff: %.1f kHz", row.cutoffKHz))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.cyan)
                        }
                    }

                    HStack(alignment: .top, spacing: 6) {
                        VStack {
                            ForEach(yTicks(top: nyquistKHz), id: \.self) { khz in
                                Text(String(format: "%.0fk", khz))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                if khz != yTicks(top: nyquistKHz).last {
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                        .frame(width: 30, height: 295)

                        ZStack {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.black.opacity(0.92))

                            if isLoadingPreview {
                                ProgressView("Rendering high-res spectrogram on Metal GPU…")
                                    .controlSize(.small)
                            } else if let img = displayedImg {
                                GeometryReader { geo in
                                    ZStack(alignment: .topLeading) {
                                        Image(nsImage: img)
                                            .resizable()
                                            .interpolation(.high)
                                            .id("\(row.id)-\(abSource.rawValue)")
                                            .frame(width: geo.size.width, height: geo.size.height)

                                        if let frac = hoverYFraction {
                                            let y = max(0, min(geo.size.height, frac * geo.size.height))
                                            Path { p in
                                                p.move(to: CGPoint(x: 0, y: y))
                                                p.addLine(to: CGPoint(x: geo.size.width, y: y))
                                            }
                                            .stroke(Color.white.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                                        }

                                        if trackDuration > 0 && (abPlayer.isPlaying || abPlayer.currentTime > 0) {
                                            let prog = max(0, min(1, abPlayer.currentTime / trackDuration))
                                            let px = prog * geo.size.width
                                            Path { p in
                                                p.move(to: CGPoint(x: px, y: 0))
                                                p.addLine(to: CGPoint(x: px, y: geo.size.height))
                                            }
                                            .stroke(Color.white.opacity(0.92), lineWidth: 1.5)
                                        }
                                    }
                                    .onContinuousHover { phase in
                                        switch phase {
                                        case .active(let loc):
                                            hoverYFraction = max(0, min(1, loc.y / max(1, geo.size.height)))
                                        case .ended:
                                            hoverYFraction = nil
                                        }
                                    }
                                }
                            }
                        }
                        .frame(height: 295)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.18), lineWidth: 1))
                    }
                }

                // Scaled Spectral Profile
                if let metrics = row.result.metrics, !displayedBins.isEmpty {
                    let nyqHz = row.result.metadata?.nyquistHz ?? 22050.0
                    let linkedHoverHz: Double? = hoverYFraction.map { max(0, min(nyqHz, (1.0 - $0) * nyqHz)) }
                    SpectrumCurveView(
                        binsHz: displayedBins,
                        powerDb: displayedPower,
                        cutoffHz: metrics.cutoffHz,
                        nyquistHz: nyqHz,
                        hoverHz: linkedHoverHz
                    )
                    .frame(height: 145)
                    .background(Color.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.18), lineWidth: 1))
                }
            }
            .padding(14)
        }
    }

    // MARK: - Step 2: Final Confirmation Gate

    private var finalConfirmationView: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 54))
                .foregroundStyle(.orange)

            Text("Final Confirmation: Downsize \(queuedRows.count) File(s)?")
                .font(.title2.bold())

            VStack(alignment: .leading, spacing: 10) {
                Label("Target Profile: \(profile.rawValue)", systemImage: "slider.horizontal.3")
                Text(profile.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 26)
                Divider()
                Label(
                    trashOriginals
                        ? "Originals will be moved safely to macOS Trash (recoverable)."
                        : "Originals will be kept untouched alongside the new downsized files.",
                    systemImage: trashOriginals ? "trash" : "doc.on.doc"
                )
                Label(
                    "Estimated space savings: ~\(formatBytes(estimatedSavingsBytes)) (\(formatBytes(totalCurrentBytes)) → ~\(formatBytes(totalEstimatedBytes)))",
                    systemImage: "internaldrive"
                )
                .foregroundStyle(.green)
            }
            .padding(18)
            .frame(maxWidth: 580, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))

            HStack(spacing: 14) {
                Button("← Back to Enlarged Spectrograms") {
                    step = .reviewSpectrograms
                }
                .buttonStyle(.bordered)

                Button("Confirm & Downsize \(queuedRows.count) File(s)") {
                    executeDownsizeBatch()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
            Spacer()
        }
        .padding(24)
    }

    // MARK: - Step 3: Running, Paused & Finished

    private var etaText: String {
        guard processedCount > 0, elapsedSeconds > 0.2 else { return "Estimating time…" }
        let rate = Double(processedCount) / elapsedSeconds
        let remaining = max(0, totalToProcess - processedCount)
        let etaSec = Double(remaining) / max(0.01, rate)
        return String(format: "~%@ remaining (%.1f files/sec)", formatETA(etaSec), rate)
    }

    private func formatETA(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return "\(s)s" }
        let m = s / 60
        let remS = s % 60
        if m < 60 { return "\(m)m \(remS)s" }
        let h = m / 60
        let remM = m % 60
        return "\(h)h \(remM)m"
    }

    private var runningStepView: some View {
        VStack(spacing: 14) {
            Spacer()
            ProgressView(value: Double(processedCount), total: Double(max(1, totalToProcess)))
                .frame(width: 440)
            Text("Downsizing \(processedCount) / \(totalToProcess)")
                .font(.headline.monospacedDigit())
            Text(etaText)
                .font(.callout.monospacedDigit())
                .foregroundStyle(.cyan)
            if bytesSavedSoFar > 0 {
                Text("Space reclaimed so far: \(formatBytes(bytesSavedSoFar))")
                    .font(.caption.bold().monospacedDigit())
                    .foregroundStyle(.green)
            }
            Text(currentFileName)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 520)

            Button(role: .destructive) {
                stopDownsizeBatch()
            } label: {
                Label("Stop & Pause", systemImage: "stop.fill")
            }
            .buttonStyle(.bordered)
            .padding(.top, 8)
            Spacer()
        }
        .padding(24)
    }

    private var pausedStepView: some View {
        let remaining = queuedRows.count
        return VStack(spacing: 16) {
            Spacer()
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 50))
                .foregroundStyle(.orange)
            Text("Downsizing Paused")
                .font(.title2.bold())
            Text("\(itemResults.filter(\.succeeded).count) completed (\(formatBytes(bytesSavedSoFar)) saved) • \(remaining) remaining")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
            HStack(spacing: 14) {
                Button("Close (Resume Later)") {
                    dismiss()
                }
                .buttonStyle(.bordered)

                if remaining > 0 {
                    Button {
                        executeDownsizeBatch(isResume: true)
                    } label: {
                        Label("Continue (\(remaining) left)", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                }
            }
            Spacer()
        }
        .padding(24)
    }

    private var finishedStepView: some View {
        let succeeded = itemResults.filter(\.succeeded)
        let failed = itemResults.filter { !$0.succeeded }
        let totalSaved = succeeded.reduce(Int64(0)) { $0 + $1.bytesSaved }

        return VStack(spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: failed.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(failed.isEmpty ? .green : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Downsized \(succeeded.count) of \(itemResults.count) file(s)")
                        .font(.title3.bold())
                    Text("Actual space reclaimed: \(formatBytes(totalSaved))")
                        .font(.callout.bold())
                        .foregroundStyle(.green)
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)

            List(itemResults, id: \.originalPath) { res in
                HStack {
                    Image(systemName: res.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(res.succeeded ? .green : .red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(URL(fileURLWithPath: res.originalPath).lastPathComponent)
                            .font(.callout)
                        if res.succeeded {
                            Text("\(formatBytes(res.bytesBefore)) → \(formatBytes(res.bytesAfter)) (saved \(formatBytes(res.bytesSaved)))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Text(res.errorMessage ?? "Failed")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                    Spacer()
                }
            }

            HStack {
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(14)
        }
    }

    // MARK: - Helpers

    private func cleanupABPreview() {
        abTask?.cancel()
        abTask = nil
        abPlayer.stop()
        if let tmpURL = abPreviewResult?.previewURL {
            try? FileManager.default.removeItem(at: tmpURL)
        }
        abPreviewResult = nil
        abDownsizedImage = nil
        abDownsizedBinsHz = []
        abDownsizedPowerDb = []
        abSource = .original
        isGeneratingAB = false
    }

    private func generateABPreview(for row: ScanRow) {
        cleanupABPreview()
        isGeneratingAB = true
        let scanResult = row.result
        let chosenProfile = profile
        let cutoffHz = row.result.metrics?.cutoffHz ?? 16000.0
        let worker = downsizer

        abTask = Task.detached(priority: .userInitiated) {
            let preview = worker.generatePreview(result: scanResult, profile: chosenProfile)
            guard !Task.isCancelled else {
                if let u = preview.previewURL { try? FileManager.default.removeItem(at: u) }
                return
            }

            var renderedImg: CGImage? = nil
            var bins: [Double] = []
            var power: [Double] = []
            if let tmpURL = preview.previewURL {
                let scanner = BatchScanner()
                let r = scanner.renderSpectrogramWithProfile(
                    url: tmpURL,
                    cutoffHz: cutoffHz,
                    width: 1200,
                    height: 540,
                    quickSample: true,
                    saveToDiskCache: false
                )
                renderedImg = r.image
                bins = r.binsHz
                power = r.powerDb
            }
            guard !Task.isCancelled else {
                if let u = preview.previewURL { try? FileManager.default.removeItem(at: u) }
                return
            }

            let finalImg = renderedImg
            let finalBins = bins
            let finalPower = power
            await MainActor.run {
                abPreviewResult = preview
                if let cgImg = finalImg {
                    abDownsizedImage = NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
                }
                abDownsizedBinsHz = finalBins
                abDownsizedPowerDb = finalPower
                isGeneratingAB = false
                if preview.previewURL != nil {
                    abSource = .downsized
                }
            }
        }
    }

    private func loadEnlargedPreview() {
        previewTask?.cancel()
        guard let row = activeRow, let metrics = row.result.metrics else {
            enlargedImage = nil
            enlargedBinsHz = []
            enlargedPowerDb = []
            return
        }
        isLoadingPreview = true
        enlargedImage = nil
        let url = URL(fileURLWithPath: row.result.filePath)
        let cutoffHz = metrics.cutoffHz
        let scanner = BatchScanner()

        previewTask = Task.detached(priority: .userInitiated) {
            let rendered = scanner.renderSpectrogramWithProfile(url: url, cutoffHz: cutoffHz, width: 1200, height: 540)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if let cgImg = rendered.image {
                    enlargedImage = NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
                }
                enlargedBinsHz = rendered.binsHz
                enlargedPowerDb = rendered.powerDb
                isLoadingPreview = false
            }
        }
    }

    private func stopDownsizeBatch() {
        downsizeCancelToken?.cancel()
        downsizeCancelToken = nil
        downsizeTask?.cancel()
        downsizeTask = nil
        priorElapsedSeconds = elapsedSeconds
        step = .paused
    }

    private func executeDownsizeBatch(isResume: Bool = false) {
        let targets = queuedRows.map(\.result)
        guard !targets.isEmpty else {
            step = .finished
            return
        }
        let chosenProfile = profile
        let shouldTrash = trashOriginals
        let workers = max(2, min(viewModel.cpuMode.workerCount, targets.count))
        let worker = downsizer

        let cancelToken = ScanCancelToken()
        downsizeCancelToken = cancelToken
        step = .running

        let alreadyDone = isResume ? processedCount : 0
        let baseElapsed = isResume ? priorElapsedSeconds : 0
        if !isResume {
            processedCount = 0
            totalToProcess = targets.count
            itemResults = []
            bytesSavedSoFar = 0
            elapsedSeconds = 0
            priorElapsedSeconds = 0
        } else {
            totalToProcess = alreadyDone + targets.count
        }

        downsizeTask = Task.detached(priority: .userInitiated) {
            let start = DispatchTime.now()
            var batchCollected: [DownsizeItemResult] = []
            batchCollected.reserveCapacity(targets.count)

            await withTaskGroup(of: DownsizeItemResult?.self) { group in
                var nextIdx = 0

                func spawn(_ idx: Int) {
                    let item = targets[idx]
                    group.addTask(priority: .userInitiated) {
                        if Task.isCancelled || cancelToken.isCancelled { return nil }
                        return worker.downsize(result: item, profile: chosenProfile, trashOriginal: shouldTrash)
                    }
                }

                for _ in 0..<workers {
                    if Task.isCancelled || cancelToken.isCancelled { break }
                    spawn(nextIdx)
                    nextIdx += 1
                }

                while let maybeRes = await group.next() {
                    if let res = maybeRes {
                        batchCollected.append(res)
                        let doneCount = alreadyDone + batchCollected.count
                        let elapsed = baseElapsed + Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000.0
                        let lastName = URL(fileURLWithPath: res.originalPath).lastPathComponent
                        await MainActor.run {
                            currentFileName = lastName
                            processedCount = doneCount
                            elapsedSeconds = elapsed
                            itemResults.append(res)
                            if res.succeeded {
                                bytesSavedSoFar += res.bytesSaved
                                viewModel.setTriageTag(nil, for: res.originalPath)
                            }
                        }
                    }

                    if Task.isCancelled || cancelToken.isCancelled {
                        group.cancelAll()
                        break
                    }

                    if nextIdx < targets.count {
                        spawn(nextIdx)
                        nextIdx += 1
                    }
                }
            }

            let finalElapsed = baseElapsed + Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000.0
            let wasCancelled = Task.isCancelled || cancelToken.isCancelled
            await MainActor.run {
                elapsedSeconds = finalElapsed
                priorElapsedSeconds = finalElapsed
                if wasCancelled {
                    step = .paused
                } else {
                    processedCount = totalToProcess
                    step = .finished
                }
            }
        }
    }

    private func yTicks(top: Double) -> [Double] {
        let step = top > 30 ? 8.0 : 4.0
        var ticks: [Double] = [top]
        var f = floor((top - 1.0) / step) * step
        while f >= 0 {
            ticks.append(f)
            f -= step
        }
        return ticks
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
