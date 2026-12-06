import BitrateBouncerCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var viewModel: ScannerViewModel
    @StateObject private var audioPlayer = AudioPlayerManager()
    @State private var isDropTargeted: Bool = false
    @State private var keyMonitor: Any? = nil

    var body: some View {
        VStack(spacing: 0) {
            // Top Control Bar
            topToolbar
            Divider()

            // Filter Pills & Search Bar
            filterBar
            Divider()

            // Main Split Area: Results Table + Spectrogram Inspector
            HSplitView {
                resultsPane
                    .frame(minWidth: 560)

                inspectorPane
                    .frame(minWidth: 380, idealWidth: 440, maxWidth: 620)
            }

            // Bottom Status Bar
            Divider()
            bottomStatusBar
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
            viewModel.handleDrop(providers: providers)
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .background(Color.accentColor.opacity(0.08))
                    .padding(8)
                    .overlay {
                        VStack(spacing: 8) {
                            Image(systemName: "waveform.badge.plus")
                                .font(.system(size: 40))
                                .foregroundStyle(Color.accentColor)
                            Text("Drop Audio Folder or Files to Scan")
                                .font(.title3.bold())
                        }
                        .padding(20)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: viewModel.primarySelectedID) { _ in
            audioPlayer.stop()
            viewModel.loadSpectrogramForSelection()
        }
        .sheet(isPresented: $viewModel.showDownsizeSheet) {
            DownsizeWorkflowSheet(viewModel: viewModel)
        }
        .alert(
            "Move \(viewModel.deleteTaggedRows.count) Track(s) to Trash?",
            isPresented: $viewModel.showDeleteConfirm
        ) {
            Button("Move to Trash", role: .destructive) {
                audioPlayer.stop()
                viewModel.trashDeleteTaggedFiles()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let sizeStr = ByteCountFormatter.string(fromByteCount: viewModel.deleteTaggedTotalBytes, countStyle: .file)
            Text("This will move \(viewModel.deleteTaggedRows.count) file(s) (\(sizeStr)) to the macOS Trash. You can restore them from Trash anytime.")
        }
        .onAppear {
            installHotkeys()
        }
        .onDisappear {
            if let monitor = keyMonitor {
                NSEvent.removeMonitor(monitor)
                keyMonitor = nil
            }
        }
    }

    private func installHotkeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Ignore when a modal sheet is open, modifiers are pressed, or typing in a text field
            if viewModel.showDownsizeSheet { return event }
            if NSApp.keyWindow?.firstResponder is NSTextView { return event }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard mods.isEmpty else { return event }

            switch event.charactersIgnoringModifiers?.lowercased() {
            case "d":
                viewModel.toggleTagOnSelected(.downsize)
                return nil
            case "a":
                viewModel.toggleTagOnSelected(.leaveBe)
                return nil
            case "x":
                viewModel.toggleTagOnSelected(.delete)
                return nil
            case "c":
                viewModel.clearTagOnSelected()
                return nil
            case " ":
                if let row = viewModel.selectedRow {
                    audioPlayer.togglePlayPause(
                        path: row.result.filePath,
                        fallbackDuration: row.result.metadata?.durationSeconds ?? 0
                    )
                    return nil
                }
                return event
            default:
                return event
            }
        }
    }

    private var topToolbar: some View {
        HStack(spacing: 10) {
            Button {
                viewModel.pickTargets()
            } label: {
                Label("Open Folder…", systemImage: "folder.badge.plus")
            }
            .buttonStyle(.borderedProminent)
            .fixedSize()
            .disabled(viewModel.isScanning)

            if viewModel.isScanning || viewModel.isPreloadingSpectrograms {
                Button(role: .destructive) {
                    viewModel.cancelScan()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(.bordered)
                .fixedSize()
            } else if viewModel.canStartStaged {
                Button {
                    viewModel.startStagedScan()
                } label: {
                    Label("Start Scan (\(viewModel.totalCount))", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .fixedSize()
                .help("Start scanning \(viewModel.totalCount) discovered track(s)")
            } else if viewModel.canContinue {
                Button {
                    viewModel.continueScan()
                } label: {
                    Label("Continue (\(viewModel.remainingCount))", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .fixedSize()
                .help("Resume scanning the remaining \(viewModel.remainingCount) track(s)")
            }

            Toggle("Quick (12s)", isOn: $viewModel.quickSample)
                .toggleStyle(.checkbox)
                .fixedSize()
                .disabled(viewModel.isScanning)
                .help("Decodes 6×2s windows per track for ~4× faster scanning and much lower CPU/disk usage")

            Toggle("Skip Saved", isOn: $viewModel.useCache)
                .toggleStyle(.checkbox)
                .fixedSize()
                .disabled(viewModel.isScanning)
                .help("Skips tracks that already have up-to-date saved records (\(viewModel.cachedOnDiskCount) saved)")

            Toggle("Integrity", isOn: $viewModel.checkIntegrity)
                .toggleStyle(.checkbox)
                .fixedSize()
                .disabled(viewModel.isScanning)
                .help("Runs FFmpeg full-stream decode verification to catch corrupted frames (slower)")

            Picker("CPU", selection: $viewModel.cpuMode) {
                ForEach(CPUMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .frame(width: 145)
            .fixedSize()
            .disabled(viewModel.isScanning)
            .help("Controls how many Efficiency-Core CPU workers feed the Metal GPU")

            Spacer(minLength: 8)

            if viewModel.isPreloadingSpectrograms {
                HStack(spacing: 8) {
                    ProgressView(
                        value: Double(viewModel.preloadDone),
                        total: Double(max(1, viewModel.preloadTotal))
                    )
                    .frame(width: 96)
                    Text("Specs \(viewModel.preloadDone)/\(viewModel.preloadTotal)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                .fixedSize()
            } else if viewModel.isScanning || viewModel.canContinue {
                HStack(spacing: 8) {
                    ProgressView(
                        value: Double(viewModel.completedCount),
                        total: Double(max(1, viewModel.totalCount))
                    )
                    .frame(width: 96)
                    Text("\(viewModel.completedCount)/\(viewModel.totalCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                .fixedSize()
            }

            if !viewModel.downsizeTaggedRows.isEmpty {
                Button {
                    audioPlayer.stop()
                    viewModel.showDownsizeSheet = true
                } label: {
                    Label("Downsize (\(viewModel.downsizeTaggedRows.count))", systemImage: "arrow.down.right.and.arrow.up.left")
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .fixedSize()
                .disabled(viewModel.isScanning)
                .help("Review enlarged spectrograms and downsize tagged tracks")
            }

            if !viewModel.deleteTaggedRows.isEmpty {
                Button {
                    audioPlayer.stop()
                    viewModel.showDeleteConfirm = true
                } label: {
                    Label("Trash (\(viewModel.deleteTaggedRows.count))", systemImage: "trash")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .fixedSize()
                .disabled(viewModel.isScanning)
                .help("Move tracks marked Delete to macOS Trash")
            }

            Button {
                viewModel.exportCSV()
            } label: {
                Label("Export CSV", systemImage: "tablecells.badge.ellipsis")
            }
            .fixedSize()
            .disabled(viewModel.rows.isEmpty)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            ForEach(StatusFilter.allCases) { filter in
                let count = viewModel.count(for: filter)
                let isSelected = viewModel.statusFilter == filter
                Button {
                    viewModel.statusFilter = filter
                } label: {
                    HStack(spacing: 4) {
                        Text(filter.rawValue)
                            .font(.caption.weight(.semibold))
                        Text("\(count)")
                            .font(.caption2.monospacedDigit())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                isSelected ? Color.white.opacity(0.22) : Color.primary.opacity(0.08),
                                in: Capsule()
                            )
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        isSelected ? Color.accentColor : Color.clear,
                        in: Capsule()
                    )
                    .foregroundStyle(isSelected ? .white : .primary)
                    .overlay(
                        Capsule()
                            .stroke(isSelected ? Color.clear : Color.primary.opacity(0.15), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }

            Spacer()

            Picker("", selection: $viewModel.tagFilter) {
                ForEach(TagFilter.allCases) { tf in
                    Text(tf.rawValue).tag(tf)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 195)
            .controlSize(.small)
            .help("Filter by untagged or already-tagged tracks")

            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                TextField("Filter filename, codec…", text: $viewModel.searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .frame(width: 165)
                if !viewModel.searchText.isEmpty {
                    Button {
                        viewModel.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var resultsPane: some View {
        if viewModel.rows.isEmpty && !viewModel.isScanning {
            VStack(spacing: 14) {
                Image(systemName: "waveform.path.ecg.rectangle")
                    .font(.system(size: 52))
                    .foregroundStyle(.secondary)
                Text(viewModel.canStartStaged ? "Ready to Scan \(viewModel.totalCount) Tracks" : "Bitrate Bouncer")
                    .font(.title2.bold())
                Text(
                    viewModel.canStartStaged
                        ? viewModel.currentFolderLabel
                        : "Drag and drop a music folder here, or click Open Folder to stage tracks before scanning."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)

                if viewModel.canStartStaged {
                    Button {
                        viewModel.startStagedScan()
                    } label: {
                        Label("Start Scan (\(viewModel.totalCount))", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                } else {
                    Button("Open Music Folder…") {
                        viewModel.pickTargets()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Table(viewModel.filteredRows, selection: $viewModel.selectedRowIDs, sortOrder: $viewModel.sortOrder) {
                TableColumn("Status", value: \.statusRank) { row in
                    StatusBadgeView(status: row.result.verdict.status)
                }
                .width(min: 52, ideal: 58, max: 66)

                TableColumn("File", value: \.fileName) { row in
                    HStack(spacing: 5) {
                        if let tag = viewModel.tag(for: row.id) {
                            let iconName: String = switch tag {
                            case .downsize: "arrow.down.circle.fill"
                            case .leaveBe: "checkmark.circle.fill"
                            case .delete: "trash.circle.fill"
                            }
                            let iconColor: Color = switch tag {
                            case .downsize: .orange
                            case .leaveBe: .green
                            case .delete: .red
                            }
                            Image(systemName: iconName)
                                .font(.caption)
                                .foregroundStyle(iconColor)
                                .help(tag.label)
                        }
                        Text(row.fileName)
                            .lineLimit(1)
                            .help(row.result.filePath)
                    }
                }
                .width(min: 150, ideal: 215)

                TableColumn("Fmt", value: \.codecName) { row in
                    Text(row.codecName)
                        .font(.callout.monospaced())
                }
                .width(min: 44, ideal: 48, max: 58)

                TableColumn("Rate", value: \.sampleRateHz) { row in
                    Text(row.sampleRateHz > 0 ? String(format: "%.1fk", row.sampleRateHz / 1000.0) : "-")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .width(min: 48, ideal: 52, max: 60)

                TableColumn("Claim", value: \.claimedBitrateKbps) { row in
                    Text(row.claimedBitrateKbps > 0 ? "\(row.claimedBitrateKbps)k" : "-")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .width(min: 50, ideal: 56, max: 66)

                TableColumn("Size", value: \.fileSizeBytes) { row in
                    Text(row.fileSizeBytes > 0 ? ByteCountFormatter.string(fromByteCount: row.fileSizeBytes, countStyle: .file) : "-")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .width(min: 58, ideal: 66, max: 78)

                TableColumn("Cutoff", value: \.cutoffKHz) { row in
                    Text(row.result.metrics != nil ? String(format: "%.1f kHz", row.cutoffKHz) : "-")
                        .font(.callout.monospacedDigit())
                }
                .width(min: 62, ideal: 68, max: 78)

                TableColumn("Cliff", value: \.cliffSteepness) { row in
                    Text(row.result.metrics != nil ? String(format: "%.0f dB/k", row.cliffSteepness) : "-")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .width(min: 56, ideal: 62, max: 72)
            }
        }
    }

    @ViewBuilder
    private var inspectorPane: some View {
        if let selected = viewModel.selectedRow {
            SpectrogramInspectorView(
                row: selected,
                spectrogramImage: viewModel.spectrogramImage,
                spectrumBinsHz: viewModel.inspectedBinsHz,
                spectrumPowerDb: viewModel.inspectedPowerDb,
                isLoading: viewModel.isLoadingSpectrogram,
                currentTag: viewModel.tag(for: selected.id),
                audioPlayer: audioPlayer,
                onToggleTag: { tag in viewModel.toggleTagOnSelected(tag) },
                onRevealInFinder: { viewModel.revealInFinder(row: selected) },
                onSavePNG: { viewModel.saveSpectrogramPNG(for: selected) }
            )
        } else {
            VStack(spacing: 10) {
                Image(systemName: "chart.xyaxis.line")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
                Text("Select a Track to Inspect")
                    .font(.headline)
                Text("Click any row to view its interactive spectrogram, cutoff cliff, and spectral curve.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 260)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background)
        }
    }

    private var bottomStatusBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 5) {
                Circle()
                    .fill(MetalComputeEngine.shared.isAvailable ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(viewModel.gpuStatusLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            Text("•")
                .font(.caption)
                .foregroundStyle(.tertiary)

            Text(viewModel.currentFolderLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            if viewModel.selectedRowIDs.count > 1 {
                Text("\(viewModel.selectedRowIDs.count) selected — press D (Downsize), A (Leave Be), X (Delete), C (Clear)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.cyan)
            } else if let banner = viewModel.statusBanner {
                Text(banner)
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if viewModel.elapsedSeconds > 0 {
                let rate = Double(viewModel.rows.count) / max(0.01, viewModel.elapsedSeconds)
                Text(String(format: "%d tracks in %.2fs (%.1f/sec)", viewModel.rows.count, viewModel.elapsedSeconds, rate))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.bar)
    }
}
