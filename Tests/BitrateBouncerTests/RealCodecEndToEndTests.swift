import Foundation
import Testing
@testable import BitrateBouncerCore

@Suite("Real Codec End-to-End Accuracy Tests")
struct RealCodecEndToEndTests {
    let scanner = BatchScanner()

    private func runFFmpeg(_ args: [String]) throws {
        guard let ffmpeg = AudioDecoder.findExecutable("ffmpeg") else {
            throw AudioDecoderError.unsupportedOrUnreadable("ffmpeg not installed")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpeg)
        proc.arguments = ["-y", "-v", "error", "-nostdin"] + args
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let msg = String(data: errData, encoding: .utf8) ?? "ffmpeg failed"
            throw AudioDecoderError.ffmpegFailed(msg)
        }
    }

    /// Generates a rich full-band pink-ish noise + harmonic WAV file (44.1 kHz, 16-bit stereo, 4 seconds)
    /// that closely mirrors real broadband music energy up to 22.05 kHz.
    private func generateReferenceWav(at url: URL) throws {
        try runFFmpeg([
            "-f", "lavfi",
            "-i", "anoisesrc=d=4:c=pink:r=44100:a=0.35",
            "-ac", "2",
            "-c:a", "pcm_s16le",
            url.path
        ])
    }

    @Test("Real ffmpeg codecs: Genuine FLAC, 128k MP3, Fake FLAC, Fake 320k MP3, Upsampled 96k FLAC, Corrupted MP3")
    func endToEndCodecAccuracy() throws {
        guard AudioDecoder.findExecutable("ffmpeg") != nil else {
            return
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BitrateBouncerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let refWav = tmpDir.appendingPathComponent("ref.wav")
        let genuineFlac = tmpDir.appendingPathComponent("genuine.flac")
        let mp3_128 = tmpDir.appendingPathComponent("real_128k.mp3")
        let mp3_320 = tmpDir.appendingPathComponent("real_320k.mp3")
        let fakeFlacFrom128 = tmpDir.appendingPathComponent("fake_from_128k.flac")
        let fake320From128 = tmpDir.appendingPathComponent("fake_320k_from_128k.mp3")
        let upsampled96kFlac = tmpDir.appendingPathComponent("upsampled_44_to_96.flac")
        let corruptedMp3 = tmpDir.appendingPathComponent("corrupted.mp3")

        try generateReferenceWav(at: refWav)
        // Genuine lossless FLAC
        try runFFmpeg(["-i", refWav.path, "-c:a", "flac", genuineFlac.path])
        // Real 128 kbps MP3 (LAME low-pass ~16 kHz)
        try runFFmpeg(["-i", refWav.path, "-c:a", "libmp3lame", "-b:a", "128k", mp3_128.path])
        // Real 320 kbps MP3
        try runFFmpeg(["-i", refWav.path, "-c:a", "libmp3lame", "-b:a", "320k", mp3_320.path])
        // Fake FLAC transcoded from 128 kbps MP3
        try runFFmpeg(["-i", mp3_128.path, "-c:a", "flac", fakeFlacFrom128.path])
        // Fake 320 kbps MP3 transcoded from 128 kbps MP3
        try runFFmpeg(["-i", mp3_128.path, "-c:a", "libmp3lame", "-b:a", "320k", fake320From128.path])
        // Upsampled 44.1 kHz -> 96 kHz FLAC
        try runFFmpeg(["-i", refWav.path, "-ar", "96000", "-c:a", "flac", upsampled96kFlac.path])
        // Corrupted MP3 (overwrite middle bytes with garbage)
        var corruptData = try Data(contentsOf: mp3_320)
        if corruptData.count > 8000 {
            for i in 4000..<6000 {
                corruptData[i] = 0xFF
            }
        }
        try corruptData.write(to: corruptedMp3)

        // 1. Genuine FLAC -> PASS
        let rGenuine = scanner.scanFile(url: genuineFlac)
        #expect(rGenuine.verdict.status == .genuine, "Expected genuine FLAC to PASS, got \(rGenuine.verdict.status): \(rGenuine.verdict.summary)")

        // 2. Real 128k MP3 -> PASS (matches claimed 128k)
        let r128 = scanner.scanFile(url: mp3_128)
        #expect(r128.verdict.status == .genuine, "Expected real 128k MP3 to PASS, got \(r128.verdict.status): \(r128.verdict.summary)")
        #expect((r128.metrics?.cutoffKHz ?? 0) < 17.5)

        // 3. Real 320k MP3 -> PASS
        let r320 = scanner.scanFile(url: mp3_320)
        #expect(r320.verdict.status == .genuine, "Expected real 320k MP3 to PASS, got \(r320.verdict.status): \(r320.verdict.summary)")

        // 4. Fake FLAC from 128k MP3 -> FAKE
        let rFakeFlac = scanner.scanFile(url: fakeFlacFrom128)
        #expect(rFakeFlac.verdict.status == .fake, "Expected fake FLAC from 128k MP3 to be FAKE, got \(rFakeFlac.verdict.status): \(rFakeFlac.verdict.summary)")

        // 5. Fake 320k MP3 from 128k MP3 -> FAKE
        let rFake320 = scanner.scanFile(url: fake320From128)
        #expect(rFake320.verdict.status == .fake, "Expected fake 320k MP3 from 128k MP3 to be FAKE, got \(rFake320.verdict.status): \(rFake320.verdict.summary)")

        // 6. Upsampled 44.1 -> 96 kHz FLAC -> SUSPICIOUS
        let rUpsampled = scanner.scanFile(url: upsampled96kFlac)
        #expect(rUpsampled.metrics?.hasRedbookShelfInHiRes == true, "Expected 96k upsampled FLAC to detect 22 kHz Redbook shelf")
        #expect(rUpsampled.verdict.status == .suspicious, "Expected upsampled 96k FLAC to be SUSPICIOUS, got \(rUpsampled.verdict.status): \(rUpsampled.verdict.summary)")

        // 7. Corrupted MP3 with integrity check enabled -> CORRUPTED
        let rCorrupt = scanner.scanFile(url: corruptedMp3, options: ScanOptions(checkIntegrity: true))
        #expect(rCorrupt.integrity.checked)
        #expect(rCorrupt.integrity.isCorrupted, "Expected corrupted MP3 to be flagged by integrity check")
        #expect(rCorrupt.verdict.status == .corrupted)

        // 8. Persistent ScanCache: stores, reloads from disk, and invalidates on stricter options
        let cacheFile = tmpDir.appendingPathComponent("test_cache.json")
        let cache1 = ScanCache(cacheURL: cacheFile)
        let cachedScanner = BatchScanner(cache: cache1)
        let quickOpts = ScanOptions(checkIntegrity: false, quickSample: true, useCache: true)
        _ = cachedScanner.scanFile(url: genuineFlac, options: quickOpts)
        cache1.saveToDisk()

        let cache2 = ScanCache(cacheURL: cacheFile)
        #expect(cache2.count == 1)
        #expect(cache2.lookup(url: genuineFlac, options: quickOpts) != nil)
        // Requesting integrity check must miss the non-integrity cached entry
        #expect(cache2.lookup(url: genuineFlac, options: ScanOptions(checkIntegrity: true, quickSample: true, useCache: true)) == nil)
    }
}
