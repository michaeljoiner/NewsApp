import Foundation
import AVFoundation
import Combine
#if canImport(MediaPlayer)
import MediaPlayer
#endif

@MainActor
final class RadioPlayer: ObservableObject {
    static let shared = RadioPlayer()

    @Published var currentStation: RadioStation?
    @Published var isPlaying = false
    @Published var isBuffering = false
    @Published var volume: Float = 0.8
    /// The stream's ICY "StreamTitle" — the song or program currently on air.
    /// Nil until the station sends one (many talk streams never do).
    @Published var nowPlayingText: String?
    /// True when the current station's stream failed to load or play. The
    /// station stays current so the UI can offer a retry (togglePlayPause
    /// rebuilds the item) instead of silently pretending to be live.
    @Published var streamFailed = false

    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var timeObserver: Any?
    private var cancellables = Set<AnyCancellable>()
    private let metadataForwarder = RadioMetadataForwarder()
    /// The user's intent, distinct from the AVPlayer's state: cleared by an
    /// explicit pause so a slow buffer can't blast audio after the user
    /// already said stop.
    private var wantsPlayback = false
    /// Mirror of `currentStation != nil` readable synchronously from the
    /// nonisolated remote-command handlers, so media keys can report
    /// "nothing to act on" instead of swallowing the press.
    nonisolated(unsafe) private static var hasActiveStation = false

    private init() {
        // Seed from the persisted setting; the hardcoded default only
        // applies before the user ever touched a volume slider.
        if UserDefaults.standard.object(forKey: "radioVolume") != nil {
            volume = Float(UserDefaults.standard.double(forKey: "radioVolume"))
        }
        // Audio session + remote-command setup waits for the first play:
        // `shared` is touched by the root view on the first frame, and
        // spinning up AVAudioSession/MPRemoteCommandCenter there cost
        // ~60ms of launch main thread for a feature most sessions never use.
    }

    private var systemIntegrationConfigured = false

    private func configureSystemIntegrationIfNeeded() {
        guard !systemIntegrationConfigured else { return }
        systemIntegrationConfigured = true
        configureAudioSessionCategory()
        configureRemoteCommands()
    }

    private func configureAudioSessionCategory() {
        // Category only — activation waits for actual playback. Activating
        // a non-mixable .playback session here would kill the user's
        // Music/podcast audio the moment the app launches.
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        #endif
    }

    private func activateAudioSession() {
        configureSystemIntegrationIfNeeded()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    private func deactivateAudioSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    func play(_ station: RadioStation) {
        stop()
        activateAudioSession()
        currentStation = station
        Self.hasActiveStation = true
        isBuffering = true
        streamFailed = false
        wantsPlayback = true

        let item = AVPlayerItem(url: station.streamURL)
        // ICY metadata rides the stream as timed metadata; the forwarder
        // publishes it as the now-playing line.
        let metadataOutput = AVPlayerItemMetadataOutput(identifiers: nil)
        metadataOutput.setDelegate(metadataForwarder, queue: .main)
        item.add(metadataOutput)
        playerItem = item
        player = AVPlayer(playerItem: item)
        player?.volume = volume

        // Observe player status
        playerItem?.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                switch status {
                case .readyToPlay:
                    self.isBuffering = false
                    // Only auto-start if the user hasn't paused during the
                    // buffer.
                    if self.wantsPlayback {
                        self.player?.play()
                        self.isPlaying = true
                    }
                case .failed:
                    self.isBuffering = false
                    self.isPlaying = false
                    self.streamFailed = true
                    let reason = self.playerItem?.error.map(String.init(describing:)) ?? "unknown"
                    AppLogger.shared.log("RadioPlayer: Failed to load stream error=\(reason)")
                default:
                    break
                }
                self.updateNowPlayingInfo()
            }
            .store(in: &cancellables)

        // Observe playback
        playerItem?.publisher(for: \.isPlaybackLikelyToKeepUp)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isLikely in
                if self?.player?.rate ?? 0 > 0 {
                    self?.isBuffering = !isLikely
                }
            }
            .store(in: &cancellables)

        // The rate is the truth for the play/pause state: it also moves when
        // the system pauses us (phone call, route change, lock-screen
        // controls), which manual toggles alone would miss.
        player?.publisher(for: \.rate)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] rate in
                guard let self, self.player != nil else { return }
                let playing = rate > 0
                if self.isPlaying != playing { self.isPlaying = playing }
                self.updateNowPlayingInfo()
            }
            .store(in: &cancellables)

        updateNowPlayingInfo()
    }

    func togglePlayPause() {
        guard let station = currentStation else { return }
        // A dead item can't resume; rebuild playback from scratch so the
        // play button doubles as the retry after a stream failure.
        if streamFailed || playerItem?.status == .failed || player == nil {
            play(station)
            return
        }
        guard let player else { return }
        if isPlaying {
            wantsPlayback = false
            player.pause()
            isPlaying = false
        } else {
            wantsPlayback = true
            activateAudioSession()
            player.play()
            isPlaying = true
        }
        updateNowPlayingInfo()
    }

    func stop() {
        player?.pause()
        player = nil
        playerItem = nil
        currentStation = nil
        Self.hasActiveStation = false
        isPlaying = false
        isBuffering = false
        streamFailed = false
        wantsPlayback = false
        nowPlayingText = nil
        cancellables.removeAll()
        updateNowPlayingInfo()
        deactivateAudioSession()
    }

    func setVolume(_ newVolume: Float) {
        volume = newVolume
        player?.volume = newVolume
    }

    /// Called by the metadata forwarder on each ICY StreamTitle update.
    func noteStreamTitle(_ title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        nowPlayingText = trimmed.isEmpty ? nil : trimmed
        updateNowPlayingInfo()
    }

    // MARK: - System now-playing surface (lock screen, Control Center, media keys)

    private func configureRemoteCommands() {
        #if canImport(MediaPlayer)
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { _ in
            guard Self.hasActiveStation else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                let player = RadioPlayer.shared
                if player.currentStation != nil, !player.isPlaying { player.togglePlayPause() }
            }
            return .success
        }
        center.pauseCommand.addTarget { _ in
            guard Self.hasActiveStation else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                let player = RadioPlayer.shared
                if player.currentStation != nil, player.isPlaying { player.togglePlayPause() }
            }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { _ in
            guard Self.hasActiveStation else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                let player = RadioPlayer.shared
                if player.currentStation != nil { player.togglePlayPause() }
            }
            return .success
        }
        center.stopCommand.addTarget { _ in
            guard Self.hasActiveStation else { return .noActionableNowPlayingItem }
            Task { @MainActor in RadioPlayer.shared.stop() }
            return .success
        }
        // Live radio can't seek.
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        center.changePlaybackPositionCommand.isEnabled = false
        #endif
    }

    private func updateNowPlayingInfo() {
        #if canImport(MediaPlayer)
        guard let station = currentStation else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            #if os(macOS)
            // macOS reads playbackState, not the info dict's rate; without
            // this the app can stay the media-key owner after stopping.
            MPNowPlayingInfoCenter.default().playbackState = .stopped
            #endif
            return
        }
        var info: [String: Any] = [
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let track = nowPlayingText {
            info[MPMediaItemPropertyTitle] = track
            info[MPMediaItemPropertyArtist] = station.name
        } else {
            info[MPMediaItemPropertyTitle] = station.name
            info[MPMediaItemPropertyArtist] = "\(station.location) · \(station.genre)"
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
        #endif
        #endif
    }
}

/// Forwards ICY timed metadata off the stream to the player. A separate
/// NSObject because the player itself is a @MainActor ObservableObject and
/// the output delegate must be an NSObjectProtocol conformer.
private final class RadioMetadataForwarder: NSObject, AVPlayerItemMetadataOutputPushDelegate {
    nonisolated func metadataOutput(_ output: AVPlayerItemMetadataOutput,
                                    didOutputTimedMetadataGroups groups: [AVTimedMetadataGroup],
                                    from track: AVPlayerItemTrack?) {
        guard let item = groups
            .flatMap(\.items)
            .first(where: { $0.identifier == .icyMetadataStreamTitle })
        else { return }
        // AVMetadataItem predates Sendable but is immutable here; retain it
        // across the framework's asynchronous property load explicitly.
        let retainedItem = SendableMetadataItem(item)
        Task {
            guard let value = try? await retainedItem.item.load(.value),
                  let title = value as? String,
                  !title.isEmpty else { return }
            await MainActor.run {
                RadioPlayer.shared.noteStreamTitle(title)
            }
        }
    }
}

private struct SendableMetadataItem: @unchecked Sendable {
    let item: AVMetadataItem
    init(_ item: AVMetadataItem) { self.item = item }
}
