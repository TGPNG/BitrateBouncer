import AppKit
import SwiftUI

@main
struct BitrateBouncerApp: App {
    @StateObject private var viewModel = ScannerViewModel()

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup("Bitrate Bouncer") {
            ContentView(viewModel: viewModel)
                .frame(minWidth: 1180, minHeight: 700)
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Folder or Files…") {
                    viewModel.pickTargets()
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("Save Records Now") {
                    viewModel.saveRecordsNow()
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(viewModel.rows.isEmpty)

                Button("Export CSV Report…") {
                    viewModel.exportCSV()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(viewModel.rows.isEmpty)

                Divider()

                Button("Preload Flagged Spectrograms") {
                    viewModel.preloadSpectrograms(onlyFlagged: true)
                }
                .disabled(viewModel.isScanning || viewModel.isPreloadingSpectrograms || viewModel.rows.isEmpty)

                Button("Preload All Missing Spectrograms") {
                    viewModel.preloadSpectrograms(onlyFlagged: false)
                }
                .disabled(viewModel.isScanning || viewModel.isPreloadingSpectrograms || viewModel.rows.isEmpty)

                Divider()

                Button("Clear Saved Records (\(viewModel.cachedOnDiskCount))") {
                    viewModel.clearCache()
                }
                .disabled(viewModel.isScanning || viewModel.cachedOnDiskCount == 0)
            }

            CommandMenu("Triage") {
                Button("Tag as Downsize") {
                    viewModel.toggleTagOnSelected(.downsize)
                }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(viewModel.selectedRowIDs.isEmpty)

                Button("Tag as Leave Be") {
                    viewModel.toggleTagOnSelected(.leaveBe)
                }
                .keyboardShortcut("a", modifiers: [.command, .option])
                .disabled(viewModel.selectedRowIDs.isEmpty)

                Button("Tag as Delete") {
                    viewModel.toggleTagOnSelected(.delete)
                }
                .keyboardShortcut("x", modifiers: [.command, .option])
                .disabled(viewModel.selectedRowIDs.isEmpty)

                Button("Clear Tag") {
                    viewModel.clearTagOnSelected()
                }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(viewModel.selectedRowIDs.isEmpty)

                Divider()

                Button("Review Downsize Batch (\(viewModel.downsizeTaggedRows.count))…") {
                    viewModel.showDownsizeSheet = true
                }
                .disabled(viewModel.isScanning || viewModel.downsizeTaggedRows.isEmpty)
            }
        }
    }
}
