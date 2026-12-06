import CoreGraphics
import Foundation

public final class ScanCancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

public final class BatchScanner: Sendable {
    private let decoder = AudioDecoder()
    private let analyzer = SpectralAnalyzer()
    private let classifier = ForensicClassifier()
    private let exporter = SpectrogramExporter()
    public let cache: ScanCache

    public init(cache: ScanCache = .shared) {
        self.cache = cache
    }

    /// Recursively collects supported audio files from a file or directory URL.
    public func discoverAudioFiles(at url: URL) -> [URL] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return []
        }

        if !isDir.boolValue {
            return isSupportedAudio(url) ? [url] : []
        }

        var results: [URL] = []
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .isHiddenKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        for case let fileURL as URL in enumerator {
            let name = fileURL.lastPathComponent
            if name.hasPrefix("._") { continue }
            if isSupportedAudio(fileURL) {
                results.append(fileURL)
            }
        }

        results.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return results
    }

    private func isSupportedAudio(_ url: URL) -> Bool {
        AudioDecoder.supportedExtensions.contains(url.pathExtension.lowercased())
    }

    public func scanFile(url: URL, options: ScanOptions = ScanOptions()) -> ScanResult {
        if options.useCache, options.spectrogramOutputDir == nil,
           let cached = cache.lookup(url: url, options: options) {
            return cached
        }

        let start = DispatchTime.now()
        do {
            let decoded = try decoder.decode(url: url, quickSample: options.quickSample)
            let metrics = analyzer.analyze(samples: decoded.samples, sampleRate: decoded.sampleRate)
            let integrity = options.checkIntegrity ? decoder.checkIntegrity(url: url) : .unchecked
            let verdict = classifier.classify(metadata: decoded.metadata, metrics: metrics, integrity: integrity)

            if let outDir = options.spectrogramOutputDir {
                if !options.onlyFlaggedSpectrograms || verdict.status.isFlagged {
                    let safeName = decoded.metadata.fileName
                        .replacingOccurrences(of: "/", with: "_")
                        .replacingOccurrences(of: ":", with: "_")
                    let outURL = URL(fileURLWithPath: outDir)
                        .appendingPathComponent("\(safeName).png")
                    try? exporter.exportPNG(
                        samples: decoded.samples,
                        sampleRate: decoded.sampleRate,
                        cutoffHz: metrics.cutoffHz,
                        outputURL: outURL
                    )
                }
            }

            let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
            let result = ScanResult(
                filePath: url.path,
                metadata: decoded.metadata,
                metrics: metrics,
                integrity: integrity,
                verdict: verdict,
                errorMessage: nil,
                scanDurationMs: elapsedMs
            )
            if options.useCache {
                cache.store(result: result, url: url, options: options)
                // Pre-cache a compact 600x300 JPEG spectrogram on the Metal GPU while PCM samples are already in RAM
                let specURL = cache.spectrogramURL(forPath: url.path)
                try? exporter.exportJPEG(
                    samples: decoded.samples,
                    sampleRate: decoded.sampleRate,
                    cutoffHz: metrics.cutoffHz,
                    outputURL: specURL,
                    width: 600,
                    height: 300,
                    quality: 0.78
                )
            }
            return result
        } catch {
            let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
            let verdict = ForensicVerdict(
                status: .error,
                confidence: .low,
                estimatedSource: "Unreadable",
                summary: error.localizedDescription
            )
            return ScanResult(
                filePath: url.path,
                metadata: nil,
                metrics: nil,
                integrity: .unchecked,
                verdict: verdict,
                errorMessage: error.localizedDescription,
                scanDurationMs: elapsedMs
            )
        }
    }

    public func scanFiles(
        _ urls: [URL],
        options: ScanOptions = ScanOptions(),
        cancelToken: ScanCancelToken? = nil,
        onProgress: (@Sendable (Int, Int, ScanResult) -> Void)? = nil
    ) async -> [ScanResult] {
        guard !urls.isEmpty else { return [] }
        let concurrency = max(1, min(options.maxConcurrency, urls.count))
        let total = urls.count
        var orderedResults = [ScanResult?](repeating: nil, count: total)

        let taskPriority: TaskPriority = options.maxConcurrency >= 8 ? .userInitiated : .utility

        await withTaskGroup(of: (Int, ScanResult?).self) { group in
            var nextIndex = 0
            var completed = 0

            for _ in 0..<concurrency {
                if Task.isCancelled || (cancelToken?.isCancelled ?? false) { break }
                let idx = nextIndex
                let url = urls[idx]
                nextIndex += 1
                group.addTask(priority: taskPriority) { [self] in
                    if Task.isCancelled || (cancelToken?.isCancelled ?? false) { return (idx, nil) }
                    let res = self.scanFile(url: url, options: options)
                    return (idx, res)
                }
            }

            while let (idx, maybeRes) = await group.next() {
                if let res = maybeRes {
                    orderedResults[idx] = res
                    completed += 1
                    if !(cancelToken?.isCancelled ?? false) && !Task.isCancelled {
                        onProgress?(completed, total, res)
                    }
                }

                if Task.isCancelled || (cancelToken?.isCancelled ?? false) {
                    group.cancelAll()
                    break
                }

                if nextIndex < total {
                    let spawnIdx = nextIndex
                    let url = urls[spawnIdx]
                    nextIndex += 1
                    group.addTask(priority: taskPriority) { [self] in
                        if Task.isCancelled || (cancelToken?.isCancelled ?? false) { return (spawnIdx, nil) }
                        let r = self.scanFile(url: url, options: options)
                        return (spawnIdx, r)
                    }
                }
            }
        }

        if options.useCache {
            cache.saveToDisk()
        }
        return orderedResults.compactMap { $0 }
    }

    /// Decodes a single track and renders its spectrogram + spectral curve in memory for the interactive UI viewer,
    /// saving a compact JPEG copy to the persistent spectrogram cache for instant future loads.
    public func renderSpectrogramWithProfile(
        url: URL,
        cutoffHz: Double,
        width: Int = 600,
        height: Int = 300,
        quickSample: Bool = true,
        fastPreview: Bool = false,
        saveToDiskCache: Bool = true
    ) -> (image: CGImage?, binsHz: [Double], powerDb: [Double]) {
        guard let decoded = try? decoder.decode(url: url, quickSample: quickSample, fastPreview: fastPreview) else {
            return (nil, [], [])
        }
        let img = exporter.renderCGImage(
            samples: decoded.samples,
            sampleRate: decoded.sampleRate,
            cutoffHz: cutoffHz,
            width: width,
            height: height,
            drawCutoffLine: true
        )
        if saveToDiskCache, let img {
            let specURL = cache.spectrogramURL(forPath: url.path)
            try? exporter.saveJPEG(cgImage: img, to: specURL, quality: 0.78)
        }
        let metrics = analyzer.analyze(samples: decoded.samples, sampleRate: decoded.sampleRate)
        return (img, metrics.spectrumBinsHz, metrics.spectrumPowerDb)
    }

    /// Decodes a single track and renders its spectrogram in memory for the interactive UI viewer.
    public func renderSpectrogram(
        url: URL,
        cutoffHz: Double,
        width: Int = 960,
        height: Int = 460
    ) -> CGImage? {
        guard let decoded = try? decoder.decode(url: url) else { return nil }
        return exporter.renderCGImage(
            samples: decoded.samples,
            sampleRate: decoded.sampleRate,
            cutoffHz: cutoffHz,
            width: width,
            height: height,
            drawCutoffLine: true
        )
    }

    /// Exports a spectrogram PNG for a single track to disk.
    public func exportSpectrogramPNG(
        url: URL,
        cutoffHz: Double,
        outputURL: URL,
        width: Int = 1200,
        height: Int = 600
    ) throws {
        let decoded = try decoder.decode(url: url)
        try exporter.exportPNG(
            samples: decoded.samples,
            sampleRate: decoded.sampleRate,
            cutoffHz: cutoffHz,
            outputURL: outputURL,
            width: width,
            height: height
        )
    }
}
