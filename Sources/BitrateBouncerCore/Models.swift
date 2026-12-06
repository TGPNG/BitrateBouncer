import Foundation

public enum AudioCodecKind: String, Codable, Sendable {
    case flac
    case wav
    case aiff
    case alac
    case mp3
    case aac
    case opus
    case vorbis
    case ape
    case wavpack
    case wma
    case unknown

    public var isLossless: Bool {
        switch self {
        case .flac, .wav, .aiff, .alac, .ape, .wavpack:
            return true
        case .mp3, .aac, .opus, .vorbis, .wma, .unknown:
            return false
        }
    }

    public var displayName: String {
        switch self {
        case .flac: return "FLAC"
        case .wav: return "WAV"
        case .aiff: return "AIFF"
        case .alac: return "ALAC"
        case .mp3: return "MP3"
        case .aac: return "AAC"
        case .opus: return "Opus"
        case .vorbis: return "Vorbis"
        case .ape: return "APE"
        case .wavpack: return "WavPack"
        case .wma: return "WMA"
        case .unknown: return "Unknown"
        }
    }
}

public struct AudioMetadata: Codable, Sendable {
    public let filePath: String
    public let fileName: String
    public let fileSizeBytes: Int64
    public let codec: AudioCodecKind
    public let sampleRate: Double
    public let channels: Int
    public let bitDepth: Int?
    public let durationSeconds: Double
    public let claimedBitrateKbps: Int?

    public var nyquistHz: Double {
        sampleRate / 2.0
    }

    public init(
        filePath: String,
        fileName: String,
        fileSizeBytes: Int64,
        codec: AudioCodecKind,
        sampleRate: Double,
        channels: Int,
        bitDepth: Int?,
        durationSeconds: Double,
        claimedBitrateKbps: Int?
    ) {
        self.filePath = filePath
        self.fileName = fileName
        self.fileSizeBytes = fileSizeBytes
        self.codec = codec
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitDepth = bitDepth
        self.durationSeconds = durationSeconds
        self.claimedBitrateKbps = claimedBitrateKbps
    }
}

public struct SpectralMetrics: Codable, Sendable {
    /// Effective frequency ceiling in Hz where signal energy drops to the noise floor.
    public let cutoffHz: Double
    /// Steepness of the drop-off near the cutoff in dB per kHz (higher = sharper brickwall).
    public let cliffSteepnessDbPerKHz: Double
    /// Average power (dB relative to peak midband) in the upper band above cutoff.
    public let upperFloorDb: Double
    /// Average power (dB relative to peak midband) in the reference mid-high band (4–10 kHz).
    public let midHighEnergyDb: Double
    /// Peak RMS amplitude of the analyzed active windows (linear 0..1).
    public let activePeakRMS: Double
    /// Whether a sharp shelf was detected near 22.05 kHz inside a Hi-Res (>48 kHz) file.
    public let hasRedbookShelfInHiRes: Bool
    /// Number of active windows averaged for the spectrum.
    public let analyzedWindows: Int
    /// Averaged power spectrum in dB (relative to 0 dB peak) across frequency bins (0 .. Nyquist).
    /// Omitted from JSON by default unless needed; kept lightweight.
    public let spectrumBinsHz: [Double]
    public let spectrumPowerDb: [Double]

    public var cutoffKHz: Double {
        cutoffHz / 1000.0
    }

    private enum CodingKeys: String, CodingKey {
        case cutoffHz
        case cliffSteepnessDbPerKHz
        case upperFloorDb
        case midHighEnergyDb
        case activePeakRMS
        case hasRedbookShelfInHiRes
        case analyzedWindows
        case spectrumBinsHz
        case spectrumPowerDb
    }

    public init(
        cutoffHz: Double,
        cliffSteepnessDbPerKHz: Double,
        upperFloorDb: Double,
        midHighEnergyDb: Double,
        activePeakRMS: Double,
        hasRedbookShelfInHiRes: Bool,
        analyzedWindows: Int,
        spectrumBinsHz: [Double] = [],
        spectrumPowerDb: [Double] = []
    ) {
        self.cutoffHz = cutoffHz
        self.cliffSteepnessDbPerKHz = cliffSteepnessDbPerKHz
        self.upperFloorDb = upperFloorDb
        self.midHighEnergyDb = midHighEnergyDb
        self.activePeakRMS = activePeakRMS
        self.hasRedbookShelfInHiRes = hasRedbookShelfInHiRes
        self.analyzedWindows = analyzedWindows
        self.spectrumBinsHz = spectrumBinsHz
        self.spectrumPowerDb = spectrumPowerDb
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.cutoffHz = try c.decode(Double.self, forKey: .cutoffHz)
        self.cliffSteepnessDbPerKHz = try c.decode(Double.self, forKey: .cliffSteepnessDbPerKHz)
        self.upperFloorDb = try c.decode(Double.self, forKey: .upperFloorDb)
        self.midHighEnergyDb = try c.decode(Double.self, forKey: .midHighEnergyDb)
        self.activePeakRMS = try c.decode(Double.self, forKey: .activePeakRMS)
        self.hasRedbookShelfInHiRes = try c.decode(Bool.self, forKey: .hasRedbookShelfInHiRes)
        self.analyzedWindows = try c.decode(Int.self, forKey: .analyzedWindows)
        self.spectrumBinsHz = (try? c.decodeIfPresent([Double].self, forKey: .spectrumBinsHz)) ?? []
        self.spectrumPowerDb = (try? c.decodeIfPresent([Double].self, forKey: .spectrumPowerDb)) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(cutoffHz, forKey: .cutoffHz)
        try c.encode(cliffSteepnessDbPerKHz, forKey: .cliffSteepnessDbPerKHz)
        try c.encode(upperFloorDb, forKey: .upperFloorDb)
        try c.encode(midHighEnergyDb, forKey: .midHighEnergyDb)
        try c.encode(activePeakRMS, forKey: .activePeakRMS)
        try c.encode(hasRedbookShelfInHiRes, forKey: .hasRedbookShelfInHiRes)
        try c.encode(analyzedWindows, forKey: .analyzedWindows)
        // Store a compact ~128-point downsampled profile curve (~1 KB) so saved records render instantly
        if !spectrumBinsHz.isEmpty && spectrumBinsHz.count == spectrumPowerDb.count {
            let step = max(1, spectrumBinsHz.count / 128)
            var compactBins: [Double] = []
            var compactDb: [Double] = []
            for i in stride(from: 0, to: spectrumBinsHz.count, by: step) {
                compactBins.append((spectrumBinsHz[i]).rounded())
                compactDb.append((spectrumPowerDb[i] * 10.0).rounded() / 10.0)
            }
            try c.encode(compactBins, forKey: .spectrumBinsHz)
            try c.encode(compactDb, forKey: .spectrumPowerDb)
        }
    }
}

public enum VerdictStatus: String, Codable, Sendable {
    case genuine = "GENUINE"
    case suspicious = "SUSPICIOUS"
    case fake = "FAKE"
    case corrupted = "CORRUPTED"
    case lowConfidence = "LOW_CONFIDENCE"
    case error = "ERROR"

    public var isFlagged: Bool {
        switch self {
        case .fake, .suspicious, .corrupted, .error:
            return true
        case .genuine, .lowConfidence:
            return false
        }
    }
}

public enum Confidence: String, Codable, Sendable {
    case high = "HIGH"
    case medium = "MEDIUM"
    case low = "LOW"
}

public struct IntegrityReport: Codable, Sendable {
    public let checked: Bool
    public let isCorrupted: Bool
    public let errorCount: Int
    public let sampleErrors: [String]

    public static let unchecked = IntegrityReport(checked: false, isCorrupted: false, errorCount: 0, sampleErrors: [])

    public init(checked: Bool, isCorrupted: Bool, errorCount: Int, sampleErrors: [String]) {
        self.checked = checked
        self.isCorrupted = isCorrupted
        self.errorCount = errorCount
        self.sampleErrors = sampleErrors
    }
}

public struct ForensicVerdict: Codable, Sendable {
    public let status: VerdictStatus
    public let confidence: Confidence
    public let estimatedSource: String
    public let summary: String

    public init(status: VerdictStatus, confidence: Confidence, estimatedSource: String, summary: String) {
        self.status = status
        self.confidence = confidence
        self.estimatedSource = estimatedSource
        self.summary = summary
    }
}

public struct ScanResult: Codable, Sendable, Identifiable {
    public var id: String { filePath }
    public let metadata: AudioMetadata?
    public let metrics: SpectralMetrics?
    public let integrity: IntegrityReport
    public let verdict: ForensicVerdict
    public let filePath: String
    public let errorMessage: String?
    public let scanDurationMs: Int

    public init(
        filePath: String,
        metadata: AudioMetadata?,
        metrics: SpectralMetrics?,
        integrity: IntegrityReport,
        verdict: ForensicVerdict,
        errorMessage: String? = nil,
        scanDurationMs: Int
    ) {
        self.filePath = filePath
        self.metadata = metadata
        self.metrics = metrics
        self.integrity = integrity
        self.verdict = verdict
        self.errorMessage = errorMessage
        self.scanDurationMs = scanDurationMs
    }
}

public struct ScanOptions: Sendable {
    public let checkIntegrity: Bool
    public let quickSample: Bool
    public let useCache: Bool
    public let maxConcurrency: Int
    public let spectrogramOutputDir: String?
    public let onlyFlaggedSpectrograms: Bool

    /// Default concurrency is intentionally gentle (2–4 workers) so macOS schedules decoding
    /// onto Efficiency Cores while Metal GPU handles the parallel FFT & spectrogram compute.
    public static var defaultGentleConcurrency: Int {
        min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 3))
    }

    public init(
        checkIntegrity: Bool = false,
        quickSample: Bool = true,
        useCache: Bool = true,
        maxConcurrency: Int = ScanOptions.defaultGentleConcurrency,
        spectrogramOutputDir: String? = nil,
        onlyFlaggedSpectrograms: Bool = true
    ) {
        self.checkIntegrity = checkIntegrity
        self.quickSample = quickSample
        self.useCache = useCache
        self.maxConcurrency = maxConcurrency
        self.spectrogramOutputDir = spectrogramOutputDir
        self.onlyFlaggedSpectrograms = onlyFlaggedSpectrograms
    }
}
