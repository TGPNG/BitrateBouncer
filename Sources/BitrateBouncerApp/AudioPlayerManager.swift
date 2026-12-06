import AVFoundation
import Foundation

@MainActor
final class AudioPlayerManager: ObservableObject {
    @Published var isPlaying: Bool = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var loadedPath: String? = nil

    private var player: AVPlayer? = nil
    private var timeObserver: Any? = nil
    private var endObserver: NSObjectProtocol? = nil

    func loadIfNeeded(path: String, fallbackDuration: Double) {
        if loadedPath == path { return }
        stop()
        loadedPath = path
        duration = max(0, fallbackDuration)
        currentTime = 0

        let url = URL(fileURLWithPath: path)
        let item = AVPlayerItem(url: url)
        let avPlayer = AVPlayer(playerItem: item)
        self.player = avPlayer

        let interval = CMTime(seconds: 0.15, preferredTimescale: 600)
        timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let sec = time.seconds
                if sec.isFinite && sec >= 0 {
                    self.currentTime = sec
                }
                if let itemDur = avPlayer.currentItem?.duration.seconds, itemDur.isFinite && itemDur > 0 {
                    self.duration = itemDur
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isPlaying = false
                self.currentTime = 0
                self.player?.seek(to: .zero)
            }
        }
    }

    func togglePlayPause(path: String, fallbackDuration: Double) {
        if loadedPath != path {
            loadIfNeeded(path: path, fallbackDuration: fallbackDuration)
        }
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            isPlaying = true
        }
    }

    /// Switches audio source (e.g. Original <-> Downsized A/B preview) while preserving
    /// the current playback timestamp and play/pause state.
    func switchSourcePreservingTime(to path: String, fallbackDuration: Double) {
        if loadedPath == path { return }
        let wasPlaying = isPlaying
        let savedTime = currentTime
        loadIfNeeded(path: path, fallbackDuration: fallbackDuration)
        if savedTime > 0.05 {
            seek(to: savedTime)
        }
        if wasPlaying {
            player?.play()
            isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        guard let player else { return }
        let clamped = max(0, min(seconds, max(0.1, duration)))
        currentTime = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func stop() {
        if let player, let obs = timeObserver {
            player.removeTimeObserver(obs)
        }
        timeObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        player?.pause()
        player = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        loadedPath = nil
    }
}
