<p align="center">
  <img src="Resources/AppIcon_1024.png" width="128" height="128" alt="Bitrate Bouncer Icon">
</p>

# Bitrate Bouncer

A native, lightweight **macOS** audio forensics scanner and library triage tool built in **Swift 6**, **SwiftUI**, and **Apple Metal GPU** compute shaders.

Batch-scan your music library to catch fake lossless files (e.g., 128 kbps MP3 or YouTube Opus rips wrapped in bloated FLACs), upsampled Hi-Res tracks, and corrupted audio streams—then visually verify them with Metal-rendered spectrograms, A/B listen, and safely downsize or trash duplicates.

> **⚠️ Disclaimer & Maintenance Notice**
> - **Provided "as is":** This project is shared for the community with **no guarantee of future updates, bug fixes, or ongoing maintenance**. Fork it and customize it freely!
> - **No responsibility for lost files:** Always **back up your music library** before using the Downsize or Trash features. While originals are moved to the macOS Trash by default, the author assumes **zero liability** for any lost, overwritten, corrupted, or deleted files.
> - **Heuristic detection:** Spectral cutoff analysis is a forensic heuristic, not ground truth. Vintage, vinyl, acoustic, or intentionally lo-fi recordings can naturally roll off early—always inspect the spectrogram and use the A/B audio preview before modifying files.

---

## Features

- **Apple Silicon Metal GPU Compute:** Batched 2048-point Hann-windowed radix-2 FFTs, dB-space spectral averaging, and full spectrogram rendering run directly on Metal GPU compute shaders (automatic `Accelerate`/`vDSP` fallback).
- **Native CoreAudio Decoding (`ExtAudioFile`):** Reads FLAC, WAV, AIFF, ALAC, MP3, AAC, M4A, and CAF natively without process-spawn overhead, with automatic `ffmpeg`/`ffprobe` fallback for Ogg/Opus/APE/WavPack/WMA and deep frame-corruption checks.
- **Fast Multi-Worker Scanning & Persistent Records:**
  - Configurable CPU worker tiers (`Eco (2)`, `Balanced (4)`, `Fast (8)`, `Turbo (Max)`).
  - **Quick Sample (12s)** mode for ~4× faster scanning with low CPU/disk overhead.
  - Saves scan records, sessions, triage tags, and compact SSD-cached spectrograms in `~/Library/Application Support/BitrateBouncer/` with instant **Stop → Continue** resume across app restarts.
- **Interactive Spectrogram & Linked Spectral Profile:**
  - Hover over the spectrogram for a live kHz crosshair synced with a moving dot + `kHz · dB` readout on the scaled **Averaged Spectral Profile** curve.
  - Inline **Play / Pause + Seek** preview with a live vertical playhead on the spectrogram (click/drag the spectrogram to seek).
- **Fast Left-Hand Keyboard Triage & Multi-Select:**
  - `Shift+Click`, `Shift+↑/↓`, `⌘+Click`, or `⌘A` to mass-tag tracks while your right hand stays on the arrow keys.
  - Composable `All | Untagged | Tagged` filter alongside status pills (`FAKE`, `WARN`, `CRPT`, `PASS`, `LOWC`).
- **Double-Confirmed Parallel Downsize Workflow:**
  - **Step 1:** Enlarged `1200×540` Metal spectrogram review + **A/B Preview** (transcodes to `/tmp` for exact real file size diff, seamless timestamp-synced Original vs. Downsized playback, and spectrogram comparison).
  - **Step 2:** Final confirmation gate before parallel `ffmpeg` transcoding (`Smart Auto`, `256k AAC .m4a` via Apple `aac_at`, `192k Opus`, or `44.1k/16-bit FLAC`) preserving all tags and cover art, with live ETA and Stop/Continue support.

---

## Keyboard Shortcuts

| Key | Action |
| :-: | :--- |
| **`↑` / `↓`** | Previous / Next track *(hold `Shift` to multi-select)* |
| **`A`** | Tag as **Leave Be** *(approve / keep)* |
| **`D`** | Tag as **Downsize** |
| **`X`** | Tag as **Delete** *(mark for macOS Trash)* |
| **`C`** | **Clear Tag** |
| **`Space`** | **Play / Pause** audio preview |
| **`⌘O`** | Open Folder or Files |
| **`⌘S`** | Save Records Now |
| **`⇧⌘E`** | Export CSV Report |

---

## Requirements

- **macOS 13+** (Apple Silicon recommended for Metal GPU acceleration)
- **Swift 6.0+ / Xcode Command Line Tools**
- **FFmpeg** (for Downsize workflow, `--check-integrity`, and Ogg/Opus/WMA fallback):
  ```bash
  brew install ffmpeg
  ```

---

## Download (Prebuilt macOS App)

Download the latest `.dmg` from **[GitHub Releases](https://github.com/TGPNG/BitrateBouncer/releases)**, open it, and drag **Bitrate Bouncer.app** into **Applications**.

> **First launch (macOS Gatekeeper):** Because this app is unsigned/notarized, macOS will quarantine downloaded builds. Run once in Terminal after copying to Applications:
> ```bash
> xattr -cr "/Applications/Bitrate Bouncer.app"
> ```

---

## Build & Run from Source

### Desktop App (`Bitrate Bouncer.app`)
```bash
swift build -c release
./scripts/bundle-app.sh
open "Bitrate Bouncer.app"
```

### CLI Scanner (`bitrate-bouncer`)
```bash
# Scan a folder and show only flagged tracks
.build/release/bitrate-bouncer ~/Music --only-flagged

# Export CSV report and PNG spectrograms for flagged files
.build/release/bitrate-bouncer ~/Music --only-flagged --csv report.csv --spectrogram ./specs

# Deep frame-corruption check via FFmpeg
.build/release/bitrate-bouncer ~/Music --check-integrity --only-flagged
```

### Run Unit & Real-Codec Tests
```bash
swift test
```

---

## Project Structure

```text
BitrateBouncer/
├── Package.swift
├── Resources/
│   ├── AppIcon.icns
│   └── AppIcon_1024.png
├── Sources/
│   ├── BitrateBouncerCore/   # AudioDecoder, MetalComputeEngine, SpectralAnalyzer,
│   │                         # ForensicClassifier, SpectrogramExporter, AudioDownsizer,
│   │                         # BatchScanner, ScanCache
│   ├── BitrateBouncerCLI/    # Command-line scanner
│   └── BitrateBouncerApp/    # Native SwiftUI macOS desktop app
├── Tests/
│   └── BitrateBouncerTests/  # Synthetic DSP + real FFmpeg end-to-end codec tests
└── scripts/
    └── bundle-app.sh         # Packages Bitrate Bouncer.app
```

---

## License

Released under the [MIT License](LICENSE). Provided **as is**, without warranty of any kind.
