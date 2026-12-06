import Foundation

public struct CachedScanEntry: Codable, Sendable {
    public let fileSizeBytes: Int64
    public let modifiedTime: Double
    public let integrityChecked: Bool
    public let deepSampled: Bool
    public let result: ScanResult
}

public enum TriageTag: String, Codable, Sendable, CaseIterable {
    case downsize = "DOWNSIZE"
    case leaveBe = "LEAVE_BE"
    case delete = "DELETE"

    public var label: String {
        switch self {
        case .downsize: return "Downsize"
        case .leaveBe: return "Leave Be"
        case .delete: return "Delete"
        }
    }
}

public struct SavedSession: Codable, Sendable {
    public let folderLabel: String
    public let discoveredPaths: [String]
    public let elapsedSeconds: Double
    public let savedAt: Date

    public init(folderLabel: String, discoveredPaths: [String], elapsedSeconds: Double, savedAt: Date = Date()) {
        self.folderLabel = folderLabel
        self.discoveredPaths = discoveredPaths
        self.elapsedSeconds = elapsedSeconds
        self.savedAt = savedAt
    }
}

/// Persistent thread-safe records store in Application Support for scan results and sessions,
/// invalidated automatically when file size, modification timestamp, or scan strictness changes.
public final class ScanCache: @unchecked Sendable {
    public static let shared = ScanCache()

    private let lock = NSLock()
    private let cacheURL: URL
    private let sessionURL: URL
    private let tagsURL: URL
    private let spectrogramsDirURL: URL
    private var entries: [String: CachedScanEntry] = [:]
    private var dirtyCount: Int = 0

    public init(cacheURL: URL? = nil) {
        if let custom = cacheURL {
            self.cacheURL = custom
            let dir = custom.deletingLastPathComponent()
            self.sessionURL = dir.appendingPathComponent("last_session.json")
            self.tagsURL = dir.appendingPathComponent("triage_tags.json")
            self.spectrogramsDirURL = dir.appendingPathComponent("spectrograms", isDirectory: true)
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            let appDir = base.appendingPathComponent("BitrateBouncer", isDirectory: true)
            self.cacheURL = appDir.appendingPathComponent("records_v2.json")
            self.sessionURL = appDir.appendingPathComponent("last_session.json")
            self.tagsURL = appDir.appendingPathComponent("triage_tags.json")
            self.spectrogramsDirURL = appDir.appendingPathComponent("spectrograms", isDirectory: true)
        }
        loadFromDisk()
    }

    /// Deterministic disk path for a track's cached spectrogram JPEG.
    public func spectrogramURL(forPath path: String) -> URL {
        var hash: UInt64 = 14695981039346656037
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        let hex = String(format: "%016llx", hash)
        return spectrogramsDirURL.appendingPathComponent("\(hex).jpg")
    }

    public func hasCachedSpectrogram(forPath path: String) -> Bool {
        FileManager.default.fileExists(atPath: spectrogramURL(forPath: path).path)
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    public var filePath: String {
        cacheURL.path
    }

    public func allSavedResults() -> [ScanResult] {
        lock.lock()
        defer { lock.unlock() }
        return entries.values.map { $0.result }
    }

    public func saveSession(_ session: SavedSession) {
        do {
            try FileManager.default.createDirectory(
                at: sessionURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(session)
            try data.write(to: sessionURL, options: .atomic)
        } catch {}
    }

    public func loadSession() -> SavedSession? {
        guard let data = try? Data(contentsOf: sessionURL) else { return nil }
        return try? JSONDecoder().decode(SavedSession.self, from: data)
    }

    public func clearSession() {
        try? FileManager.default.removeItem(at: sessionURL)
    }

    public func saveTriageTags(_ tags: [String: TriageTag]) {
        do {
            try FileManager.default.createDirectory(
                at: tagsURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(tags)
            try data.write(to: tagsURL, options: .atomic)
        } catch {}
    }

    public func loadTriageTags() -> [String: TriageTag] {
        guard let data = try? Data(contentsOf: tagsURL),
              let decoded = try? JSONDecoder().decode([String: TriageTag].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    /// Returns a cached `ScanResult` if the file hasn't changed and the cached scan
    /// is at least as strict as `options`.
    public func lookup(url: URL, options: ScanOptions) -> ScanResult? {
        guard let attrs = Self.fileStamp(for: url) else { return nil }
        lock.lock()
        defer { lock.unlock() }

        guard let entry = entries[url.path] else { return nil }
        guard entry.fileSizeBytes == attrs.size,
              abs(entry.modifiedTime - attrs.mtime) < 1.0
        else {
            return nil
        }

        // Do not serve a less-strict cached result for a stricter scan request.
        if options.checkIntegrity && !entry.integrityChecked { return nil }
        if !options.quickSample && !entry.deepSampled { return nil }

        // Never cache transient unreadable errors permanently.
        if entry.result.verdict.status == .error { return nil }

        return entry.result
    }

    public func store(result: ScanResult, url: URL, options: ScanOptions, autoFlush: Bool = true) {
        guard result.verdict.status != .error,
              let attrs = Self.fileStamp(for: url)
        else { return }

        let entry = CachedScanEntry(
            fileSizeBytes: attrs.size,
            modifiedTime: attrs.mtime,
            integrityChecked: options.checkIntegrity || result.integrity.checked,
            deepSampled: !options.quickSample,
            result: result
        )

        var shouldFlush = false
        lock.lock()
        entries[url.path] = entry
        dirtyCount += 1
        if autoFlush && dirtyCount >= 250 {
            shouldFlush = true
        }
        lock.unlock()

        if shouldFlush {
            saveToDisk()
        }
    }

    public func saveToDisk() {
        lock.lock()
        let snapshot = entries
        dirtyCount = 0
        lock.unlock()

        do {
            try FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            let data = try encoder.encode(snapshot)
            try data.write(to: cacheURL, options: .atomic)
        } catch {
            // Best-effort persistence; ignore cache write failures in restricted environments.
        }
    }

    public func removeRecord(forPath path: String) {
        lock.lock()
        entries.removeValue(forKey: path)
        lock.unlock()
        try? FileManager.default.removeItem(at: spectrogramURL(forPath: path))
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        dirtyCount = 0
        lock.unlock()
        try? FileManager.default.removeItem(at: cacheURL)
        try? FileManager.default.removeItem(at: sessionURL)
        try? FileManager.default.removeItem(at: spectrogramsDirURL)
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: cacheURL),
              let decoded = try? JSONDecoder().decode([String: CachedScanEntry].self, from: data)
        else {
            return
        }
        lock.lock()
        entries = decoded
        lock.unlock()
    }

    private static func fileStamp(for url: URL) -> (size: Int64, mtime: Double)? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize,
              let mdate = values.contentModificationDate
        else {
            return nil
        }
        return (Int64(size), mdate.timeIntervalSince1970)
    }
}
