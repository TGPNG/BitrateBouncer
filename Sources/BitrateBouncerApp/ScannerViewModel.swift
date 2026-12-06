import AppKit
import BitrateBouncerCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum StatusFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case flagged = "Flagged"
    case fake = "FAKE"
    case suspicious = "WARN"
    case corrupted = "CRPT"
    case genuine = "PASS"
    case lowConfidence = "LOWC"
    case downsize = "Downsize ↓"
    case delete = "Delete ✕"

    var id: String { rawValue }
}

enum TagFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case untagged = "Untagged"
    case tagged = "Tagged"

    var id: String { rawValue }
}

struct ScanRow: Identifiable, Sendable {
    let result: ScanResult

    var id: String { result.filePath }
    var fileName: String { result.metadata?.fileName ?? URL(fileURLWithPath: result.filePath).lastPathComponent }
    var codecName: String { result.metadata?.codec.displayName ?? "ERR" }
    var sampleRateHz: Double { result.metadata?.sampleRate ?? 0 }
    var claimedBitrateKbps: Int { result.metadata?.claimedBitrateKbps ?? 0 }
    var fileSizeBytes: Int64 { result.metadata?.fileSizeBytes ?? 0 }
    var cutoffKHz: Double { result.metrics?.cutoffKHz ?? 0 }
    var cliffSteepness: Double { result.metrics?.cliffSteepnessDbPerKHz ?? 0 }
    var statusRank: Int {
        switch result.verdict.status {
        case .fake: return 0
        case .corrupted: return 1
        case .suspicious: return 2
        case .error: return 3
        case .lowConfidence: return 4
        case .genuine: return 5
        }
    }
}

enum CPUMode: String, CaseIterable, Identifiable {
    case eco = "Eco (2)"
    case balanced = "Balanced (4)"
    case fast = "Fast (8)"
    case turbo = "Turbo (Max)"

    var id: String { rawValue }
    var workerCount: Int {
        switch self {
        case .eco: return 2
        case .balanced: return 4
        case .fast: return 8
        case .turbo: return max(8, ProcessInfo.processInfo.activeProcessorCount)
        }
    }
}

@MainActor
final class ScannerViewModel: ObservableObject {
    @Published private(set) var rows: [ScanRow] = []
    @Published private(set) var displayedRows: [ScanRow] = []
    @Published private(set) var filterCounts: [StatusFilter: Int] = [:]
    @Published var selectedRowIDs: Set<ScanRow.ID> = [] {
        didSet {
            if selectedRowIDs.isEmpty {
                primarySelectedID = nil
            } else if selectedRowIDs.count == 1 {
                primarySelectedID = selectedRowIDs.first
            } else {
                let newlyAdded = selectedRowIDs.subtracting(oldValue)
                if let added = newlyAdded.first {
                    primarySelectedID = added
                } else if let current = primarySelectedID, selectedRowIDs.contains(current) {
                    // keep current primary
                } else {
                    primarySelectedID = displayedRows.first(where: { selectedRowIDs.contains($0.id) })?.id ?? selectedRowIDs.first
                }
            }
        }
    }
    @Published private(set) var primarySelectedID: ScanRow.ID? = nil
    @Published var statusFilter: StatusFilter = .all {
        didSet { rebuildDisplayedRows() }
    }
    @Published var tagFilter: TagFilter = .all {
        didSet { rebuildDisplayedRows() }
    }
    @Published var searchText: String = "" {
        didSet { rebuildDisplayedRows() }
    }
    @Published var sortOrder: [KeyPathComparator<ScanRow>] = [
        .init(\.statusRank, order: .forward),
        .init(\.cutoffKHz, order: .forward)
    ] {
        didSet { rebuildDisplayedRows() }
    }

    private var rowsByID: [String: ScanRow] = [:]

    @Published var checkIntegrity: Bool = false
    @Published var quickSample: Bool = true
    @Published var useCache: Bool = true
    @Published var cpuMode: CPUMode = .eco
    @Published var isScanning: Bool = false
    @Published var isPreloadingSpectrograms: Bool = false
    @Published var preloadDone: Int = 0
    @Published var preloadTotal: Int = 0
    @Published var completedCount: Int = 0
    @Published var totalCount: Int = 0
    @Published var cacheHitCount: Int = 0
    @Published var cachedOnDiskCount: Int = ScanCache.shared.count
    @Published var elapsedSeconds: Double = 0
    @Published var currentFolderLabel: String = "Drop a music folder or click Open Folder"
    @Published var statusBanner: String? = nil

    var gpuStatusLabel: String {
        if let name = MetalComputeEngine.shared.deviceName {
            return "Metal GPU: \(name)"
        }
        return "CPU vDSP"
    }

    // Selected track spectrogram state
    @Published var spectrogramImage: NSImage? = nil
    @Published var inspectedBinsHz: [Double] = []
    @Published var inspectedPowerDb: [Double] = []
    @Published var isLoadingSpectrogram: Bool = false

    // Triage tags (Downsize / Leave Be / Delete) & workflow sheets
    @Published var triageTags: [String: TriageTag] = [:]
    @Published var showDownsizeSheet: Bool = false
    @Published var showDeleteConfirm: Bool = false

    private struct CachedSpectrogram {
        let image: NSImage
        let binsHz: [Double]
        let powerDb: [Double]
    }

    private let scanner = BatchScanner()
    private var scanTask: Task<Void, Never>? = nil
    private var activeCancelToken: ScanCancelToken? = nil
    private var activeScanID: UUID = UUID()
    private var spectrogramTask: Task<Void, Never>? = nil
    private var prefetchTask: Task<Void, Never>? = nil
    private var spectrogramCache: [String: CachedSpectrogram] = [:]
    private var spectrogramCacheOrder: [String] = []

    // Pause / Resume & Staging state
    @Published var isStagedReady: Bool = false
    private var stagedURLs: [URL] = []
    private var discoveredURLs: [URL] = []
    private var scannedPaths: Set<String> = []
    private var priorElapsedSeconds: Double = 0

    var canStartStaged: Bool {
        !isScanning && isStagedReady && !discoveredURLs.isEmpty
    }

    var canContinue: Bool {
        !isScanning && !isStagedReady && !discoveredURLs.isEmpty && scannedPaths.count < discoveredURLs.count
    }

    var remainingCount: Int {
        max(0, discoveredURLs.count - scannedPaths.count)
    }

    init() {
        triageTags = scanner.cache.loadTriageTags()
        restoreSavedRecordsOnLaunch()
    }

    var downsizeTaggedRows: [ScanRow] {
        rows.filter { triageTags[$0.id] == .downsize }
            .sorted(using: sortOrder)
    }

    var deleteTaggedRows: [ScanRow] {
        rows.filter { triageTags[$0.id] == .delete }
            .sorted(using: sortOrder)
    }

    var deleteTaggedTotalBytes: Int64 {
        deleteTaggedRows.reduce(0) { $0 + ($1.result.metadata?.fileSizeBytes ?? 0) }
    }

    func trashDeleteTaggedFiles() {
        let targets = deleteTaggedRows
        guard !targets.isEmpty else { return }

        var trashedCount = 0
        var freedBytes: Int64 = 0
        var failedCount = 0

        for row in targets {
            let url = URL(fileURLWithPath: row.result.filePath)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                ?? row.result.metadata?.fileSizeBytes ?? 0
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                trashedCount += 1
                freedBytes += size
                triageTags.removeValue(forKey: row.id)
                scannedPaths.remove(row.id)
                discoveredURLs.removeAll { $0.path == row.id }
                rows.removeAll { $0.id == row.id }
                rowsByID.removeValue(forKey: row.id)
                scanner.cache.removeRecord(forPath: row.id)
                selectedRowIDs.remove(row.id)
            } catch {
                failedCount += 1
            }
        }

        scanner.cache.saveTriageTags(triageTags)
        saveRecordsNow()
        rebuildDisplayedRows()
        completedCount = scannedPaths.count
        totalCount = max(completedCount, discoveredURLs.count)

        let freedStr = ByteCountFormatter.string(fromByteCount: freedBytes, countStyle: .file)
        if failedCount > 0 {
            statusBanner = "Moved \(trashedCount) file(s) to Trash (\(freedStr) freed); \(failedCount) failed."
        } else {
            statusBanner = "Moved \(trashedCount) file(s) to macOS Trash (\(freedStr) freed)."
        }
    }

    func tag(for rowID: String) -> TriageTag? {
        triageTags[rowID]
    }

    func setTriageTag(_ tag: TriageTag?, for rowID: String) {
        if let tag {
            triageTags[rowID] = tag
        } else {
            triageTags.removeValue(forKey: rowID)
        }
        scanner.cache.saveTriageTags(triageTags)
        // Update cached counts immediately; only re-sort table if currently viewing a tag filter
        filterCounts[.downsize] = rows.reduce(0) { $0 + (triageTags[$1.id] == .downsize ? 1 : 0) }
        filterCounts[.delete] = rows.reduce(0) { $0 + (triageTags[$1.id] == .delete ? 1 : 0) }
        if statusFilter == .downsize || statusFilter == .delete || tagFilter != .all {
            rebuildDisplayedRows()
        }
    }

    func toggleTagOnSelected(_ tag: TriageTag) {
        guard !selectedRowIDs.isEmpty else { return }
        let allAlreadyTagged = selectedRowIDs.allSatisfy { triageTags[$0] == tag }
        for id in selectedRowIDs {
            if allAlreadyTagged {
                triageTags.removeValue(forKey: id)
            } else {
                triageTags[id] = tag
            }
        }
        scanner.cache.saveTriageTags(triageTags)
        filterCounts[.downsize] = rows.reduce(0) { $0 + (triageTags[$1.id] == .downsize ? 1 : 0) }
        filterCounts[.delete] = rows.reduce(0) { $0 + (triageTags[$1.id] == .delete ? 1 : 0) }
        if statusFilter == .downsize || statusFilter == .delete || tagFilter != .all {
            rebuildDisplayedRows()
        }
    }

    func clearTagOnSelected() {
        guard !selectedRowIDs.isEmpty else { return }
        for id in selectedRowIDs {
            triageTags.removeValue(forKey: id)
        }
        scanner.cache.saveTriageTags(triageTags)
        filterCounts[.downsize] = rows.reduce(0) { $0 + (triageTags[$1.id] == .downsize ? 1 : 0) }
        filterCounts[.delete] = rows.reduce(0) { $0 + (triageTags[$1.id] == .delete ? 1 : 0) }
        if statusFilter == .downsize || statusFilter == .delete || tagFilter != .all {
            rebuildDisplayedRows()
        }
    }

    private func restoreSavedRecordsOnLaunch() {
        let savedResults = scanner.cache.allSavedResults()
        let savedSession = scanner.cache.loadSession()
        cachedOnDiskCount = savedResults.count

        if let session = savedSession, !session.discoveredPaths.isEmpty {
            let resultsByPath = Dictionary(uniqueKeysWithValues: savedResults.map { ($0.filePath, $0) })
            currentFolderLabel = session.folderLabel
            discoveredURLs = session.discoveredPaths.map { URL(fileURLWithPath: $0) }
            totalCount = discoveredURLs.count
            elapsedSeconds = session.elapsedSeconds
            priorElapsedSeconds = session.elapsedSeconds

            for path in session.discoveredPaths {
                if let res = resultsByPath[path], scannedPaths.insert(path).inserted {
                    let row = ScanRow(result: reclassify(res))
                    rows.append(row)
                    rowsByID[row.id] = row
                }
            }
            completedCount = scannedPaths.count
            rebuildDisplayedRows()

            if remainingCount > 0 {
                statusBanner = "Restored \(completedCount)/\(totalCount) saved records — click Continue to finish (\(remainingCount) left)."
            } else if completedCount > 0 {
                statusBanner = "Restored \(completedCount) saved records."
            }
        } else if !savedResults.isEmpty {
            for res in savedResults {
                if scannedPaths.insert(res.filePath).inserted {
                    let row = ScanRow(result: reclassify(res))
                    rows.append(row)
                    rowsByID[row.id] = row
                }
            }
            completedCount = rows.count
            totalCount = rows.count
            rebuildDisplayedRows()
            currentFolderLabel = "Saved Records (\(rows.count) tracks)"
            statusBanner = "Restored \(rows.count) saved records."
        }
    }

    private let classifier = ForensicClassifier()

    private func reclassify(_ result: ScanResult) -> ScanResult {
        guard let meta = result.metadata, let metrics = result.metrics else { return result }
        let updatedVerdict = classifier.classify(metadata: meta, metrics: metrics, integrity: result.integrity)
        guard updatedVerdict.status != result.verdict.status || updatedVerdict.summary != result.verdict.summary else {
            return result
        }
        return ScanResult(
            filePath: result.filePath,
            metadata: meta,
            metrics: metrics,
            integrity: result.integrity,
            verdict: updatedVerdict,
            errorMessage: result.errorMessage,
            scanDurationMs: result.scanDurationMs
        )
    }

    func saveRecordsNow() {
        scanner.cache.saveToDisk()
        if !discoveredURLs.isEmpty {
            scanner.cache.saveSession(
                SavedSession(
                    folderLabel: currentFolderLabel,
                    discoveredPaths: discoveredURLs.map(\.path),
                    elapsedSeconds: elapsedSeconds
                )
            )
        }
        cachedOnDiskCount = scanner.cache.count
        statusBanner = "Saved \(cachedOnDiskCount) records to disk."
    }

    var selectedRow: ScanRow? {
        guard let id = primarySelectedID else { return nil }
        return rowsByID[id]
    }

    var filteredRows: [ScanRow] {
        displayedRows
    }

    func rebuildDisplayedRows() {
        var counts: [StatusFilter: Int] = [:]
        for f in StatusFilter.allCases { counts[f] = 0 }
        counts[.all] = rows.count

        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out: [ScanRow] = []
        out.reserveCapacity(min(rows.count, 512))

        for row in rows {
            let status = row.result.verdict.status
            if status.isFlagged { counts[.flagged, default: 0] += 1 }
            switch status {
            case .fake: counts[.fake, default: 0] += 1
            case .suspicious: counts[.suspicious, default: 0] += 1
            case .corrupted: counts[.corrupted, default: 0] += 1
            case .genuine: counts[.genuine, default: 0] += 1
            case .lowConfidence: counts[.lowConfidence, default: 0] += 1
            case .error: break
            }
            if let tag = triageTags[row.id] {
                if tag == .downsize { counts[.downsize, default: 0] += 1 }
                else if tag == .delete { counts[.delete, default: 0] += 1 }
            }

            // Filter check
            var passesFilter = true
            switch statusFilter {
            case .all: break
            case .flagged: passesFilter = status.isFlagged
            case .fake: passesFilter = (status == .fake)
            case .suspicious: passesFilter = (status == .suspicious)
            case .corrupted: passesFilter = (status == .corrupted)
            case .genuine: passesFilter = (status == .genuine)
            case .lowConfidence: passesFilter = (status == .lowConfidence)
            case .downsize: passesFilter = (triageTags[row.id] == .downsize)
            case .delete: passesFilter = (triageTags[row.id] == .delete)
            }
            if !passesFilter { continue }

            // Composable tag filter (All / Untagged / Tagged)
            switch tagFilter {
            case .all: break
            case .untagged:
                if triageTags[row.id] != nil { continue }
            case .tagged:
                if triageTags[row.id] == nil { continue }
            }

            if !trimmed.isEmpty {
                let matchName = row.fileName.lowercased().contains(trimmed)
                let matchPath = row.result.filePath.lowercased().contains(trimmed)
                let matchCodec = row.codecName.lowercased().contains(trimmed)
                let matchSummary = row.result.verdict.summary.lowercased().contains(trimmed)
                if !(matchName || matchPath || matchCodec || matchSummary) { continue }
            }

            out.append(row)
        }

        filterCounts = counts
        displayedRows = out.sorted(using: sortOrder)
    }

    private func appendRows(_ newRows: [ScanRow]) {
        var added = false
        for row in newRows {
            if scannedPaths.insert(row.id).inserted {
                rows.append(row)
                rowsByID[row.id] = row
                added = true
            }
        }
        if added {
            rebuildDisplayedRows()
        }
    }

    func count(for filter: StatusFilter) -> Int {
        filterCounts[filter] ?? 0
    }

    func pickTargets() {
        let panel = NSOpenPanel()
        panel.title = "Choose Audio Folder or Files to Scan"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio, .folder]
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            stageTargets(urls: panel.urls)
        }
    }

    func handleDrop(providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }

        Task {
            var droppedURLs: [URL] = []
            for provider in fileProviders {
                if let url = await loadURL(from: provider) {
                    droppedURLs.append(url)
                }
            }
            if !droppedURLs.isEmpty {
                self.stageTargets(urls: droppedURLs)
            }
        }
        return true
    }

    private func loadURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    cont.resume(returning: url)
                } else if let url = item as? URL {
                    cont.resume(returning: url)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    func cancelScan() {
        activeCancelToken?.cancel()
        activeCancelToken = nil
        activeScanID = UUID()
        scanTask?.cancel()
        scanTask = nil
        priorElapsedSeconds = elapsedSeconds
        let wasPreloading = isPreloadingSpectrograms
        isScanning = false
        isPreloadingSpectrograms = false
        saveRecordsNow()
        if wasPreloading {
            statusBanner = "Stopped spectrogram preload at \(preloadDone)/\(preloadTotal) (saved)."
        } else if remainingCount > 0 {
            statusBanner = "Paused & saved at \(completedCount)/\(totalCount) — click Continue to resume (\(remainingCount) left)."
        } else {
            statusBanner = "Scan stopped & saved at \(completedCount)/\(totalCount)."
        }
    }

    /// Backfills missing disk spectrogram JPEGs and compact spectral profile curves
    /// for already-saved records using the selected CPU worker count + Metal GPU.
    func preloadSpectrograms(onlyFlagged: Bool) {
        guard !isScanning && !isPreloadingSpectrograms else { return }
        let candidates = rows.filter { row in
            if onlyFlagged && !row.result.verdict.status.isFlagged { return false }
            let missingSpec = !scanner.cache.hasCachedSpectrogram(forPath: row.id)
            let missingCurve = row.result.metrics?.spectrumBinsHz.isEmpty ?? true
            return missingSpec || missingCurve
        }

        guard !candidates.isEmpty else {
            statusBanner = onlyFlagged
                ? "All flagged tracks already have cached spectrograms & profiles."
                : "All tracks already have cached spectrograms & profiles."
            return
        }

        let cancelToken = ScanCancelToken()
        let runID = UUID()
        activeCancelToken = cancelToken
        activeScanID = runID
        isPreloadingSpectrograms = true
        preloadDone = 0
        preloadTotal = candidates.count
        statusBanner = "Preloading \(candidates.count) spectrogram(s) on Metal GPU…"

        let workers = cpuMode.workerCount
        let scanner = self.scanner
        let items: [(id: String, result: ScanResult)] = candidates.map { ($0.id, $0.result) }
        var rowIndexByID: [String: Int] = [:]
        rowIndexByID.reserveCapacity(rows.count)
        for (idx, r) in rows.enumerated() {
            rowIndexByID[r.id] = idx
        }
        let indexSnapshot = rowIndexByID

        scanTask = Task.detached(priority: workers >= 8 ? .userInitiated : .utility) { [weak self] in
            let total = items.count
            let concurrency = max(1, min(workers, total))
            let priority: TaskPriority = workers >= 8 ? .userInitiated : .utility
            let weakBox = WeakViewModelBox(self)

            await withTaskGroup(of: (String, ScanResult?).self) { group in
                var nextIdx = 0
                var done = 0

                func spawn(_ idx: Int) {
                    let item = items[idx]
                    group.addTask(priority: priority) {
                        if Task.isCancelled || cancelToken.isCancelled { return (item.id, nil) }
                        let url = URL(fileURLWithPath: item.result.filePath)
                        let cutoffHz = item.result.metrics?.cutoffHz ?? 16000.0
                        // Single-seek 6s decode + 600x300 Metal GPU JPEG (~5-10x faster than 6-seek 800x400!)
                        let rendered = scanner.renderSpectrogramWithProfile(
                            url: url,
                            cutoffHz: cutoffHz,
                            width: 600,
                            height: 300,
                            quickSample: true,
                            fastPreview: true,
                            saveToDiskCache: true
                        )
                        guard !rendered.binsHz.isEmpty, let oldM = item.result.metrics else {
                            return (item.id, nil)
                        }
                        let newMetrics = SpectralMetrics(
                            cutoffHz: oldM.cutoffHz,
                            cliffSteepnessDbPerKHz: oldM.cliffSteepnessDbPerKHz,
                            upperFloorDb: oldM.upperFloorDb,
                            midHighEnergyDb: oldM.midHighEnergyDb,
                            activePeakRMS: oldM.activePeakRMS,
                            hasRedbookShelfInHiRes: oldM.hasRedbookShelfInHiRes,
                            analyzedWindows: oldM.analyzedWindows,
                            spectrumBinsHz: rendered.binsHz,
                            spectrumPowerDb: rendered.powerDb
                        )
                        let updated = ScanResult(
                            filePath: item.result.filePath,
                            metadata: item.result.metadata,
                            metrics: newMetrics,
                            integrity: item.result.integrity,
                            verdict: item.result.verdict,
                            errorMessage: item.result.errorMessage,
                            scanDurationMs: item.result.scanDurationMs
                        )
                        // Disable per-item JSON auto-flush during bulk preload; we save cleanly in chunks & at end
                        scanner.cache.store(
                            result: updated,
                            url: url,
                            options: ScanOptions(checkIntegrity: updated.integrity.checked, quickSample: true, useCache: true),
                            autoFlush: false
                        )
                        return (item.id, updated)
                    }
                }

                for _ in 0..<concurrency {
                    if Task.isCancelled || cancelToken.isCancelled { break }
                    spawn(nextIdx)
                    nextIdx += 1
                }

                var pendingUpdates: [ScanResult] = []
                while let (_, maybeUpdated) = await group.next() {
                    done += 1
                    if let updated = maybeUpdated {
                        pendingUpdates.append(updated)
                    }
                    if done % 30 == 0 || done == total {
                        let batch = pendingUpdates
                        pendingUpdates.removeAll(keepingCapacity: true)
                        let currentDone = done
                        Task { @MainActor in
                            guard let vm = weakBox.value, vm.activeScanID == runID else { return }
                            vm.preloadDone = currentDone
                            for u in batch {
                                let updatedRow = ScanRow(result: u)
                                vm.rowsByID[u.filePath] = updatedRow
                                if let i = indexSnapshot[u.filePath], i < vm.rows.count, vm.rows[i].id == u.filePath {
                                    vm.rows[i] = updatedRow
                                }
                            }
                        }
                    }
                    if done % 300 == 0 {
                        scanner.cache.saveToDisk()
                    }

                    if Task.isCancelled || cancelToken.isCancelled {
                        group.cancelAll()
                        break
                    }
                    if nextIdx < total {
                        spawn(nextIdx)
                        nextIdx += 1
                    }
                }
            }

            scanner.cache.saveToDisk()
            let wasCancelled = Task.isCancelled || cancelToken.isCancelled
            await MainActor.run { [weak self] in
                guard let self, self.activeScanID == runID else { return }
                self.isPreloadingSpectrograms = false
                self.rebuildDisplayedRows()
                if !wasCancelled {
                    self.preloadDone = total
                    self.statusBanner = "Preloaded \(total) spectrogram(s) & spectral profiles to SSD."
                }
            }
        }
    }

    func clearCache() {
        scanner.cache.clear()
        rows = []
        rowsByID.removeAll()
        displayedRows = []
        filterCounts = [:]
        discoveredURLs = []
        scannedPaths.removeAll()
        selectedRowIDs.removeAll()
        spectrogramImage = nil
        inspectedBinsHz = []
        inspectedPowerDb = []
        completedCount = 0
        totalCount = 0
        elapsedSeconds = 0
        priorElapsedSeconds = 0
        cachedOnDiskCount = 0
        currentFolderLabel = "Drop a music folder or click Open Folder"
        statusBanner = "Cleared all saved records."
    }

    func continueScan() {
        guard canContinue else { return }
        let remainingURLs = discoveredURLs.filter { !scannedPaths.contains($0.path) }
        guard !remainingURLs.isEmpty else { return }
        statusBanner = nil
        runScanBatch(urlsToScan: remainingURLs, alreadyCompleted: scannedPaths.count, baseElapsed: priorElapsedSeconds)
    }

    func stageTargets(urls: [URL]) {
        scanTask?.cancel()
        spectrogramTask?.cancel()
        prefetchTask?.cancel()
        stagedURLs = urls
        isStagedReady = false
        rows = []
        rowsByID.removeAll()
        displayedRows = []
        filterCounts = [:]
        discoveredURLs = []
        scannedPaths.removeAll()
        selectedRowIDs.removeAll()
        spectrogramImage = nil
        inspectedBinsHz = []
        inspectedPowerDb = []
        spectrogramCache.removeAll()
        spectrogramCacheOrder.removeAll()
        completedCount = 0
        totalCount = 0
        cacheHitCount = 0
        elapsedSeconds = 0
        priorElapsedSeconds = 0

        if urls.count == 1 {
            currentFolderLabel = urls[0].path
        } else {
            currentFolderLabel = "\(urls.count) selected items"
        }
        statusBanner = "Discovering audio files…"

        let scanner = self.scanner
        scanTask = Task.detached(priority: .utility) { [weak self] in
            var discovered: [URL] = []
            for u in urls {
                discovered.append(contentsOf: scanner.discoverAudioFiles(at: u))
            }
            guard !Task.isCancelled else { return }

            await MainActor.run { [weak self] in
                guard let self else { return }
                if discovered.isEmpty {
                    self.isStagedReady = false
                    self.statusBanner = "No supported audio files found."
                } else {
                    self.discoveredURLs = discovered
                    self.totalCount = discovered.count
                    self.isStagedReady = true
                    self.statusBanner = "Ready: \(discovered.count) audio file(s) found — configure options and click Start Scan."
                }
            }
        }
    }

    func startStagedScan() {
        guard canStartStaged else { return }
        isStagedReady = false
        statusBanner = nil

        let discovered = discoveredURLs
        let scanner = self.scanner
        let options = ScanOptions(
            checkIntegrity: checkIntegrity,
            quickSample: quickSample,
            useCache: useCache,
            maxConcurrency: cpuMode.workerCount
        )

        var cachedRows: [ScanRow] = []
        var uncachedURLs: [URL] = []
        if options.useCache {
            for u in discovered {
                if let hit = scanner.cache.lookup(url: u, options: options) {
                    cachedRows.append(ScanRow(result: hit))
                } else {
                    uncachedURLs.append(u)
                }
            }
        } else {
            uncachedURLs = discovered
        }

        cacheHitCount = cachedRows.count
        scanner.cache.saveSession(
            SavedSession(
                folderLabel: currentFolderLabel,
                discoveredPaths: discovered.map(\.path),
                elapsedSeconds: 0
            )
        )
        if !cachedRows.isEmpty {
            appendRows(cachedRows)
            completedCount = scannedPaths.count
        }

        if uncachedURLs.isEmpty {
            isScanning = false
            statusBanner = "Loaded all \(cachedRows.count) saved record(s)."
            if selectedRowIDs.isEmpty, let first = filteredRows.first {
                selectedRowIDs = [first.id]
                loadSpectrogramForSelection()
            }
        } else {
            runScanBatch(urlsToScan: uncachedURLs, alreadyCompleted: scannedPaths.count, baseElapsed: 0)
        }
    }

    private func runScanBatch(urlsToScan: [URL], alreadyCompleted: Int, baseElapsed: Double) {
        activeCancelToken?.cancel()
        scanTask?.cancel()

        let cancelToken = ScanCancelToken()
        let runID = UUID()
        activeCancelToken = cancelToken
        activeScanID = runID
        isScanning = true

        let integrity = checkIntegrity
        let quick = quickSample
        let useCacheFlag = useCache
        let workers = cpuMode.workerCount
        let scanner = self.scanner
        let batchTotal = urlsToScan.count

        scanTask = Task.detached(priority: workers >= 8 ? .userInitiated : .utility) { [weak self] in
            let start = DispatchTime.now()
            let options = ScanOptions(
                checkIntegrity: integrity,
                quickSample: quick,
                useCache: useCacheFlag,
                maxConcurrency: workers
            )
            let collector = ResultBatchCollector()
            let weakSelfBox = WeakViewModelBox(self)

            _ = await scanner.scanFiles(urlsToScan, options: options, cancelToken: cancelToken) { done, _, result in
                if cancelToken.isCancelled { return }
                let flushed = collector.appendAndMaybeFlush(ScanRow(result: result), force: done == batchTotal)
                if let batch = flushed {
                    let elapsed = baseElapsed + Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000.0
                    Task { @MainActor in
                        guard let vm = weakSelfBox.value, vm.activeScanID == runID, vm.isScanning else { return }
                        vm.appendRows(batch)
                        vm.completedCount = vm.scannedPaths.count
                        vm.elapsedSeconds = elapsed
                    }
                }
            }

            let remaining = collector.drainRemaining()
            let finalElapsed = baseElapsed + Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000.0
            let wasCancelled = Task.isCancelled || cancelToken.isCancelled
            if useCacheFlag {
                scanner.cache.saveToDisk()
            }
            let diskCount = scanner.cache.count
            await MainActor.run { [weak self] in
                guard let self, self.activeScanID == runID else { return }
                if !wasCancelled && !remaining.isEmpty {
                    self.appendRows(remaining)
                }
                self.completedCount = self.scannedPaths.count
                self.elapsedSeconds = finalElapsed
                self.priorElapsedSeconds = finalElapsed
                self.cachedOnDiskCount = diskCount
                self.isScanning = false
                if !self.discoveredURLs.isEmpty {
                    self.scanner.cache.saveSession(
                        SavedSession(
                            folderLabel: self.currentFolderLabel,
                            discoveredPaths: self.discoveredURLs.map(\.path),
                            elapsedSeconds: finalElapsed
                        )
                    )
                }
                if !wasCancelled {
                    self.statusBanner = self.cacheHitCount > 0
                        ? "Saved (\(self.cacheHitCount) existing records, \(self.rows.count - self.cacheHitCount) newly scanned)."
                        : "Saved \(self.rows.count) records."
                } else if self.remainingCount > 0 {
                    self.statusBanner = "Paused & saved at \(self.completedCount)/\(self.totalCount) — click Continue to resume (\(self.remainingCount) left)."
                }
                if self.selectedRowIDs.isEmpty, let firstFlagged = self.filteredRows.first {
                    self.selectedRowIDs = [firstFlagged.id]
                    self.loadSpectrogramForSelection()
                }
            }
        }
    }

    func loadSpectrogramForSelection() {
        spectrogramTask?.cancel()
        prefetchTask?.cancel()
        guard let row = selectedRow, let metrics = row.result.metrics else {
            spectrogramImage = nil
            inspectedBinsHz = []
            inspectedPowerDb = []
            isLoadingSpectrogram = false
            return
        }

        if let cached = spectrogramCache[row.id] {
            spectrogramImage = cached.image
            inspectedBinsHz = cached.binsHz
            inspectedPowerDb = cached.powerDb
            isLoadingSpectrogram = false
            return
        }

        // Fast path: load pre-cached JPEG spectrogram directly from local SSD (< 2 ms!)
        let diskSpecURL = scanner.cache.spectrogramURL(forPath: row.result.filePath)
        if FileManager.default.fileExists(atPath: diskSpecURL.path),
           let diskImg = NSImage(contentsOf: diskSpecURL) {
            spectrogramImage = diskImg
            if !metrics.spectrumBinsHz.isEmpty {
                let entry = CachedSpectrogram(
                    image: diskImg,
                    binsHz: metrics.spectrumBinsHz,
                    powerDb: metrics.spectrumPowerDb
                )
                storeSpectrogramCache(id: row.id, entry: entry)
                inspectedBinsHz = metrics.spectrumBinsHz
                inspectedPowerDb = metrics.spectrumPowerDb
                isLoadingSpectrogram = false
                return
            }
            // Older record had no saved curve bins yet: show cached spectrogram immediately
            // and compute just the profile curve in the background, then persist it.
            isLoadingSpectrogram = false
            inspectedBinsHz = []
            inspectedPowerDb = []
            let url = URL(fileURLWithPath: row.result.filePath)
            let rowID = row.id
            let scanner = self.scanner
            spectrogramTask = Task.detached(priority: .utility) { [weak self] in
                let decoder = AudioDecoder()
                let analyzer = SpectralAnalyzer()
                guard let decoded = try? decoder.decode(url: url, quickSample: true) else { return }
                let m = analyzer.analyze(samples: decoded.samples, sampleRate: decoded.sampleRate)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.primarySelectedID == rowID else { return }
                    self.inspectedBinsHz = m.spectrumBinsHz
                    self.inspectedPowerDb = m.spectrumPowerDb
                    self.storeSpectrogramCache(
                        id: rowID,
                        entry: CachedSpectrogram(image: diskImg, binsHz: m.spectrumBinsHz, powerDb: m.spectrumPowerDb)
                    )
                    // Persist updated metrics with compact curve into records_v2.json for future launches
                    if let existing = self.rowsByID[rowID] {
                        let updated = ScanResult(
                            filePath: existing.result.filePath,
                            metadata: existing.result.metadata,
                            metrics: m,
                            integrity: existing.result.integrity,
                            verdict: existing.result.verdict,
                            errorMessage: existing.result.errorMessage,
                            scanDurationMs: existing.result.scanDurationMs
                        )
                        let updatedRow = ScanRow(result: updated)
                        self.rowsByID[rowID] = updatedRow
                        if let idx = self.rows.firstIndex(where: { $0.id == rowID }) {
                            self.rows[idx] = updatedRow
                        }
                        scanner.cache.store(
                            result: updated,
                            url: url,
                            options: ScanOptions(checkIntegrity: updated.integrity.checked, quickSample: true, useCache: true)
                        )
                    }
                }
            }
            return
        }

        isLoadingSpectrogram = true
        spectrogramImage = nil
        inspectedBinsHz = metrics.spectrumBinsHz
        inspectedPowerDb = metrics.spectrumPowerDb
        let url = URL(fileURLWithPath: row.result.filePath)
        let cutoffHz = metrics.cutoffHz
        let rowID = row.id
        let scanner = self.scanner

        spectrogramTask = Task.detached(priority: .userInitiated) { [weak self] in
            let rendered = scanner.renderSpectrogramWithProfile(
                url: url,
                cutoffHz: cutoffHz,
                width: 800,
                height: 400,
                quickSample: true
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.primarySelectedID == rowID else { return }
                if let cgImg = rendered.image {
                    let nsImg = NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
                    let bins = rendered.binsHz.isEmpty ? metrics.spectrumBinsHz : rendered.binsHz
                    let power = rendered.powerDb.isEmpty ? metrics.spectrumPowerDb : rendered.powerDb
                    self.storeSpectrogramCache(id: rowID, entry: CachedSpectrogram(image: nsImg, binsHz: bins, powerDb: power))
                    self.spectrogramImage = nsImg
                    self.inspectedBinsHz = bins
                    self.inspectedPowerDb = power
                }
                self.isLoadingSpectrogram = false
            }
        }
    }

    private func storeSpectrogramCache(id: String, entry: CachedSpectrogram) {
        if spectrogramCache[id] == nil {
            spectrogramCacheOrder.append(id)
        }
        spectrogramCache[id] = entry
        if spectrogramCacheOrder.count > 80, let oldest = spectrogramCacheOrder.first {
            spectrogramCacheOrder.removeFirst()
            spectrogramCache.removeValue(forKey: oldest)
        }
    }

    /// Pre-renders the next 2 tracks in the current filtered list on the Metal GPU so arrowing down is instant.
    private func prefetchNeighbors(after rowID: String) {
        let visible = filteredRows
        guard let idx = visible.firstIndex(where: { $0.id == rowID }) else { return }
        var targets: [(id: String, url: URL, cutoffHz: Double)] = []
        for offset in [1, 2] {
            let nextIdx = idx + offset
            if nextIdx < visible.count {
                let nextRow = visible[nextIdx]
                if spectrogramCache[nextRow.id] == nil, let m = nextRow.result.metrics {
                    targets.append((nextRow.id, URL(fileURLWithPath: nextRow.result.filePath), m.cutoffHz))
                }
            }
        }
        guard !targets.isEmpty else { return }

        let scanner = self.scanner
        prefetchTask = Task.detached(priority: .utility) { [weak self] in
            for t in targets {
                if Task.isCancelled { return }
                let rendered = scanner.renderSpectrogramWithProfile(
                    url: t.url,
                    cutoffHz: t.cutoffHz,
                    width: 800,
                    height: 400,
                    quickSample: true
                )
                if Task.isCancelled { return }
                if let cgImg = rendered.image {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        let nsImg = NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
                        self.storeSpectrogramCache(
                            id: t.id,
                            entry: CachedSpectrogram(image: nsImg, binsHz: rendered.binsHz, powerDb: rendered.powerDb)
                        )
                    }
                }
            }
        }
    }

    func revealInFinder(row: ScanRow) {
        let url = URL(fileURLWithPath: row.result.filePath)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func saveSpectrogramPNG(for row: ScanRow) {
        guard let metrics = row.result.metrics else { return }
        let panel = NSSavePanel()
        panel.title = "Save Spectrogram PNG"
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "\(row.fileName).png"
        if panel.runModal() == .OK, let outURL = panel.url {
            let srcURL = URL(fileURLWithPath: row.result.filePath)
            let cutoffHz = metrics.cutoffHz
            let scanner = self.scanner
            Task.detached(priority: .userInitiated) {
                try? scanner.exportSpectrogramPNG(url: srcURL, cutoffHz: cutoffHz, outputURL: outURL)
            }
        }
    }

    func exportCSV() {
        guard !rows.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "Export Bitrate Bouncer CSV Report"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "bitrate_bouncer_report.csv"
        guard panel.runModal() == .OK, let outURL = panel.url else { return }

        var lines: [String] = [
            "status,confidence,codec,sample_rate_hz,claimed_bitrate_kbps,cutoff_khz,cliff_db_per_khz,estimated_source,corrupted,summary,file_path"
        ]
        func esc(_ s: String) -> String {
            "\"\(s.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        for row in filteredRows {
            let r = row.result
            let codec = r.metadata?.codec.displayName ?? ""
            let sr = r.metadata.map { String(Int($0.sampleRate)) } ?? ""
            let br = r.metadata?.claimedBitrateKbps.map(String.init) ?? ""
            let cutoff = r.metrics.map { String(format: "%.2f", $0.cutoffKHz) } ?? ""
            let cliff = r.metrics.map { String(format: "%.1f", $0.cliffSteepnessDbPerKHz) } ?? ""
            lines.append([
                r.verdict.status.rawValue,
                r.verdict.confidence.rawValue,
                codec,
                sr,
                br,
                cutoff,
                cliff,
                esc(r.verdict.estimatedSource),
                r.integrity.isCorrupted ? "true" : "false",
                esc(r.verdict.summary),
                esc(r.filePath)
            ].joined(separator: ","))
        }

        do {
            try lines.joined(separator: "\n").write(to: outURL, atomically: true, encoding: .utf8)
            statusBanner = "Exported \(filteredRows.count) rows to \(outURL.lastPathComponent)"
        } catch {
            statusBanner = "CSV export failed: \(error.localizedDescription)"
        }
    }
}

private final class WeakViewModelBox: @unchecked Sendable {
    weak var value: ScannerViewModel?
    init(_ value: ScannerViewModel?) {
        self.value = value
    }
}

/// Thread-safe batch collector to coalesce UI updates during high-speed concurrent scans.
private final class ResultBatchCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: [ScanRow] = []

    func appendAndMaybeFlush(_ row: ScanRow, force: Bool) -> [ScanRow]? {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(row)
        if force || buffer.count >= 25 {
            let out = buffer
            buffer.removeAll(keepingCapacity: true)
            return out
        }
        return nil
    }

    func drainRemaining() -> [ScanRow] {
        lock.lock()
        defer { lock.unlock() }
        let out = buffer
        buffer.removeAll()
        return out
    }
}
