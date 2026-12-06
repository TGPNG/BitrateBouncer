import BitrateBouncerCore
import Foundation

struct CLIConfig {
    var targetPaths: [String] = []
    var onlyFlagged: Bool = false
    var checkIntegrity: Bool = false
    var deepSample: Bool = false
    var noCache: Bool = false
    var clearCache: Bool = false
    var jsonOutput: Bool = false
    var csvPath: String? = nil
    var spectrogramDir: String? = nil
    var spectrogramAll: Bool = false
    var jobs: Int = ScanOptions.defaultGentleConcurrency
    var limit: Int? = nil
    var showHelp: Bool = false
}

func printUsage() {
    let text = """
    Bitrate Bouncer — macOS Audio Forensics Scanner

    USAGE:
      bitrate-bouncer <file-or-folder> [...] [options]

    OPTIONS:
      -f, --only-flagged          Only display FAKE, SUSPICIOUS, CORRUPTED, or ERROR tracks
      -i, --check-integrity       Run deep FFmpeg frame-corruption checks (slower)
      --deep-sample               Decode 48s per track instead of Quick Sample 12s (slower)
      --no-cache                  Ignore cached results and re-scan all files
      --clear-cache               Clear the persistent scan cache before scanning
      --json                      Output full results as JSON to stdout
      --csv <path>                Export results table to a CSV file
      --spectrogram <dir>         Save PNG spectrograms for flagged tracks to <dir>
      --spectrogram-all <dir>     Save PNG spectrograms for all scanned tracks to <dir>
      -j, --jobs <n>              Max concurrent worker tasks (default: CPU core count)
      --limit <n>                 Scan at most <n> files (useful for sampling large libraries)
      -h, --help                  Show this help message

    EXAMPLES:
      bitrate-bouncer ~/Music
      bitrate-bouncer ~/Music --only-flagged --spectrogram ./specs
      bitrate-bouncer "/Volumes/Drive/Album" --check-integrity --csv report.csv
    """
    print(text)
}

func parseArgs(_ args: [String]) -> CLIConfig {
    var cfg = CLIConfig()
    var i = 1
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            cfg.showHelp = true
        case "-f", "--only-flagged":
            cfg.onlyFlagged = true
        case "-i", "--check-integrity":
            cfg.checkIntegrity = true
        case "--deep-sample":
            cfg.deepSample = true
        case "--no-cache":
            cfg.noCache = true
        case "--clear-cache":
            cfg.clearCache = true
        case "--json":
            cfg.jsonOutput = true
        case "--csv":
            if i + 1 < args.count {
                i += 1
                cfg.csvPath = args[i]
            }
        case "--spectrogram":
            if i + 1 < args.count {
                i += 1
                cfg.spectrogramDir = args[i]
                cfg.spectrogramAll = false
            }
        case "--spectrogram-all":
            if i + 1 < args.count {
                i += 1
                cfg.spectrogramDir = args[i]
                cfg.spectrogramAll = true
            }
        case "-j", "--jobs":
            if i + 1 < args.count, let n = Int(args[i + 1]), n > 0 {
                i += 1
                cfg.jobs = n
            }
        case "--limit":
            if i + 1 < args.count, let n = Int(args[i + 1]), n > 0 {
                i += 1
                cfg.limit = n
            }
        default:
            if !arg.hasPrefix("-") {
                cfg.targetPaths.append(arg)
            }
        }
        i += 1
    }
    return cfg
}

enum ANSI {
    static let reset = "\u{001B}[0m"
    static let bold = "\u{001B}[1m"
    static let dim = "\u{001B}[2m"
    static let red = "\u{001B}[31m"
    static let green = "\u{001B}[32m"
    static let yellow = "\u{001B}[33m"
    static let cyan = "\u{001B}[36m"
    static let magenta = "\u{001B}[35m"

    static func badge(for status: VerdictStatus) -> String {
        switch status {
        case .genuine:
            return "\(green)\(bold)PASS\(reset)"
        case .suspicious:
            return "\(yellow)\(bold)WARN\(reset)"
        case .fake:
            return "\(red)\(bold)FAKE\(reset)"
        case .corrupted:
            return "\(magenta)\(bold)CRPT\(reset)"
        case .lowConfidence:
            return "\(cyan)LOWC\(reset)"
        case .error:
            return "\(red)ERR \(reset)"
        }
    }
}

func truncate(_ str: String, maxLen: Int) -> String {
    if str.count <= maxLen { return str }
    let endIdx = str.index(str.startIndex, offsetBy: max(1, maxLen - 1))
    return String(str[..<endIdx]) + "…"
}

func padRight(_ str: String, width: Int) -> String {
    if str.count >= width { return str }
    return str + String(repeating: " ", count: width - str.count)
}

func exportCSV(results: [ScanResult], to path: String) throws {
    var lines: [String] = [
        "status,confidence,codec,sample_rate_hz,claimed_bitrate_kbps,cutoff_khz,cliff_db_per_khz,estimated_source,corrupted,summary,file_path"
    ]
    func esc(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\"", with: "\"\"")
        return "\"\(escaped)\""
    }
    for r in results {
        let codec = r.metadata?.codec.displayName ?? ""
        let sr = r.metadata.map { String(Int($0.sampleRate)) } ?? ""
        let br = r.metadata?.claimedBitrateKbps.map(String.init) ?? ""
        let cutoff = r.metrics.map { String(format: "%.2f", $0.cutoffKHz) } ?? ""
        let cliff = r.metrics.map { String(format: "%.1f", $0.cliffSteepnessDbPerKHz) } ?? ""
        let row = [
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
        ].joined(separator: ",")
        lines.append(row)
    }
    try lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
}

@main
struct BitrateBouncerCLI {
    static func main() async {
        let config = parseArgs(CommandLine.arguments)
        if config.showHelp || config.targetPaths.isEmpty {
            printUsage()
            exit(config.showHelp ? 0 : 1)
        }

        let scanner = BatchScanner()
        if config.clearCache {
            scanner.cache.clear()
            if !config.jsonOutput {
                fputs("Cleared scan cache.\n", stderr)
            }
        }
        var allFiles: [URL] = []
        for path in config.targetPaths {
            let expanded = (path as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            allFiles.append(contentsOf: scanner.discoverAudioFiles(at: url))
        }

        if allFiles.isEmpty {
            fputs("No supported audio files found in specified path(s).\n", stderr)
            exit(1)
        }

        let totalDiscovered = allFiles.count
        if let limit = config.limit, limit < allFiles.count {
            allFiles = Array(allFiles.prefix(limit))
        }

        let options = ScanOptions(
            checkIntegrity: config.checkIntegrity,
            quickSample: !config.deepSample,
            useCache: !config.noCache,
            maxConcurrency: config.jobs,
            spectrogramOutputDir: config.spectrogramDir,
            onlyFlaggedSpectrograms: !config.spectrogramAll
        )

        let isTTY = isatty(STDERR_FILENO) != 0
        if !config.jsonOutput {
            let limitNote = (config.limit != nil && totalDiscovered > allFiles.count)
                ? " (limited from \(totalDiscovered))"
                : ""
            let gpuLabel = MetalComputeEngine.shared.deviceName.map { " + Metal GPU (\($0))" } ?? " (CPU vDSP)"
            fputs("Bitrate Bouncer scanning \(allFiles.count) file(s)\(limitNote) using \(options.maxConcurrency) E-core worker(s)\(gpuLabel)...\n", stderr)
        }

        let wallStart = DispatchTime.now()
        let results = await scanner.scanFiles(allFiles, options: options) { done, total, _ in
            if !config.jsonOutput && isTTY && (done % 5 == 0 || done == total) {
                fputs("\rProgress: \(done)/\(total)", stderr)
                fflush(stderr)
            }
        }
        let wallSec = Double(DispatchTime.now().uptimeNanoseconds - wallStart.uptimeNanoseconds) / 1_000_000_000.0
        if !config.jsonOutput && isTTY {
            fputs("\r                      \r", stderr)
        }

        if let csvPath = config.csvPath {
            do {
                try exportCSV(results: results, to: csvPath)
                if !config.jsonOutput {
                    fputs("Exported CSV report to \(csvPath)\n", stderr)
                }
            } catch {
                fputs("Failed to write CSV: \(error.localizedDescription)\n", stderr)
            }
        }

        let displayed = config.onlyFlagged ? results.filter { $0.verdict.status.isFlagged } : results

        if config.jsonOutput {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(displayed), let str = String(data: data, encoding: .utf8) {
                print(str)
            }
            return
        }

        // Render clean terminal table
        print("")
        print("\(ANSI.bold)STAT  FMT    RATE     CLAIM     CUTOFF    CLIFF     FILE & VERDICT\(ANSI.reset)")
        print(String(repeating: "─", count: 100))

        for r in displayed {
            let badge = ANSI.badge(for: r.verdict.status)
            let fmt = padRight(r.metadata?.codec.displayName ?? "ERR", width: 5)
            let sr = padRight(r.metadata.map { String(format: "%.1fk", $0.sampleRate / 1000.0) } ?? "-", width: 7)
            let br = padRight(r.metadata?.claimedBitrateKbps.map { "\($0)k" } ?? "-", width: 8)
            let cutoff = padRight(r.metrics.map { String(format: "%.1f kHz", $0.cutoffKHz) } ?? "-", width: 9)
            let cliff = padRight(r.metrics.map { String(format: "%.0f dB/k", $0.cliffSteepnessDbPerKHz) } ?? "-", width: 9)
            let name = truncate(r.metadata?.fileName ?? URL(fileURLWithPath: r.filePath).lastPathComponent, maxLen: 44)
            print("\(badge)  \(fmt)  \(sr)  \(br)  \(cutoff) \(cliff) \(ANSI.bold)\(name)\(ANSI.reset)")
            if r.verdict.status != .genuine {
                print("      \(ANSI.dim)↳ \(r.verdict.summary)\(ANSI.reset)")
            }
        }

        // Summary footer
        let genuineCount = results.filter { $0.verdict.status == .genuine }.count
        let warnCount = results.filter { $0.verdict.status == .suspicious }.count
        let fakeCount = results.filter { $0.verdict.status == .fake }.count
        let corruptCount = results.filter { $0.verdict.status == .corrupted }.count
        let lowCount = results.filter { $0.verdict.status == .lowConfidence }.count
        let errCount = results.filter { $0.verdict.status == .error }.count

        print(String(repeating: "─", count: 100))
        print(
            String(
                format: "Scanned %d file(s) in %.2fs — %@%d PASS%@ | %@%d WARN%@ | %@%d FAKE%@ | %@%d CRPT%@ | %@%d LOWC%@ | %d ERR",
                results.count,
                wallSec,
                ANSI.green, genuineCount, ANSI.reset,
                ANSI.yellow, warnCount, ANSI.reset,
                ANSI.red, fakeCount, ANSI.reset,
                ANSI.magenta, corruptCount, ANSI.reset,
                ANSI.cyan, lowCount, ANSI.reset,
                errCount
            )
        )
    }
}
