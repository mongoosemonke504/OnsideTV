import Foundation
import Combine
import UIKit
import SwiftUI
import MobileVLCKit
import AVFoundation
import AVKit
import MediaPlayer
import Network

public class PlayerEngine: NSObject, ObservableObject {
    public static let shared = PlayerEngine()
    
    @Published public var isBuffering = false {
        didSet {
            if isBuffering {
                startBufferWatchdog()
            } else {
                stopBufferWatchdog()
            }
        }
    }
    @Published public var isPlaying = false {
        didSet {
            if isPlaying {
                isBuffering = false
                stopBufferWatchdog()
            }
            updatePlaybackState(force: true)
        }
    }
    
    private var bufferWatchdogTimer: Timer?
    private var bufferStartTime: Date?
    /// Last time the VLC subtitle/audio track lists were polled — see the
    /// note in `updateState()`.
    private var lastTrackPollTime: Date = .distantPast
    @Published public var currentQuality: VideoQuality = .auto
    @Published public var availableQualities: [VideoQuality] = VideoQuality.allCases
    @Published public var currentTime: Double = 0
    @Published public var duration: Double = 0
    @Published public var progress: Double = 0

    /// When true, VLC is NOT allowed to overwrite `currentTime` or `duration`
    /// from its internal clock. Used for recording playback where:
    ///   • VLC reports TS time in broadcast-epoch PTS (huge unusable numbers)
    ///   • The true duration is already known from recording metadata
    /// The engine advances `currentTime` on the wall clock instead (see
    /// `updateState()`), so the position keeps counting for as long as the
    /// recording plays — including while it is down in the mini player with
    /// no recording view on screen. Cleared by `stop()`, so it never leaks
    /// from a recording into the live stream played after it.
    @Published public var externalTimeManagement: Bool = false
    /// When the wall-clock position was last advanced.
    private var lastExternalTick: Date?

    /// PTS offset (in seconds) captured from VLC when an external-time-managed
    /// recording first starts playing. Recording TS files keep their original
    /// broadcast PCR/PTS timestamps, so VLC's "time 0" is actually e.g. 90,000s
    /// since some broadcast epoch. Without compensating for this offset, asking
    /// VLC to seek to "300 seconds" lands before the file's actual PTS range
    /// and the seek hangs forever buffering. We capture the offset on the
    /// first non-zero VLC time reading and add it to every seek target.
    public var externalTimeOffset: Double = 0
    @Published public var availableSubtitles: [VideoSubtitle] = []
    @Published public var currentSubtitle: VideoSubtitle? = nil
    /// True when at least one REAL track exists — VLC's list always carries
    /// a "Disable" entry (index -1), which alone shouldn't light up the
    /// subtitles button.
    public var hasSelectableSubtitles: Bool {
        availableSubtitles.contains { $0.index >= 0 }
    }
    @Published public var activeCaption: String? = nil
    @Published public var currentResolution: String = ""
    @Published public var activeBackendName: String = "None" 
    @Published public var playbackFailed: Bool = false
    /// Goes up by one when a live stream is struggling early on: no picture
    /// twelve seconds after it was asked for, or stopping to buffer twice, or
    /// for eight seconds, in its first minute. A game opened from its card
    /// moves to a quieter copy of itself when it sees this. Once per stream.
    @Published public private(set) var struggleCount = 0
    /// Goes up by one when a live stream that was playing freezes: no new
    /// picture for ten seconds, at any point. Once per freeze. A game moves
    /// to another channel showing it when it sees this.
    @Published public private(set) var freezeCount = 0
    private var freezeReported = false
    /// When the app last came on screen. In the background the picture may
    /// stop on purpose, so a freeze only counts while the app is in front,
    /// from ten seconds after it got there.
    private var activeSince = Date()
    
    /// Layout-aware container: Fill/Stretch depend on the screen's current
    /// shape, so a size change (rotation, split-mode toggle) re-applies the
    /// active aspect mode instead of leaving a stale crop.
    public final class PlayerRenderView: UIView {
        var onLayoutSizeChange: (() -> Void)?
        private var lastSize: CGSize = .zero
        public override func layoutSubviews() {
            super.layoutSubviews()
            if bounds.size != lastSize {
                lastSize = bounds.size
                onLayoutSizeChange?()
            }
        }
    }

    public let renderView = PlayerRenderView()

    private var vlcMediaPlayer: VLCMediaPlayer = VLCMediaPlayer()
    private var pipController: AVPictureInPictureController?

    // VLC is the only playback backend. `.none` when nothing is loaded. (PiP
    // uses a separate short-lived AVPlayer; see the PiP section.)
    private enum ActiveBackend { case none, vlc }
    private var currentBackend: ActiveBackend = .none {
        didSet {
            activeBackendName = currentBackend == .vlc ? "VLC" : "None"
        }
    }
    private var isInteractionSeeking = false
    private var pendingSeekWorkItem: DispatchWorkItem?
    @Published public var userPaused = false
    private var unexpectedPauseCount = 0

    public private(set) var currentURL: URL?
    /// A stream is open, playing or paused. `currentURL` outlives a closed one.
    var hasOpenStream: Bool { currentBackend != .none }

    public var onRequestTimeshiftURL: ((Date) async -> URL?)?
    private var lastPauseDate: Date?
    
    public var currentTimeshiftStartDate: Date? {
        guard let url = currentURL else { return nil }
        if let known = CatchupService.shared.start(of: url) { return known }
        let urlString = url.absoluteString
        if let range = urlString.range(of: "\\d{4}-\\d{2}-\\d{2}:\\d{2}-\\d{2}", options: .regularExpression) {
            let dateString = String(urlString[range])
            let formatter = DateFormatter()
            // Fixed, whatever the phone's calendar and 12/24-hour setting:
            // the server reads this.
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.dateFormat = "yyyy-MM-dd:HH-mm"
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            return formatter.date(from: dateString)
        }
        return nil
    }
    
    private var timeObserverTimer: Timer?
    private var localStartUnmuteTimer: Timer?


    private var lastProgressCheckTime: Date?
    private var lastProgressValue: Double = -1
    /// Whether VLC's clock has been seen moving on the current stream. A
    /// clock that never moved says nothing about a stall — some live streams
    /// simply report none — so the stall watchdog only trusts a clock that
    /// was advancing and then stopped.
    private var clockEverAdvanced = false

    /// When VLC last actually put something out: a new picture shown, audio
    /// decoded, or bytes read off the network. This, not the stream's clock
    /// or VLC's "buffering" state, is what says a stream is alive. Plenty of
    /// IPTV streams report a clock that stops while the picture carries on,
    /// and VLC raises "buffering" mid-playback and often never clears it; both
    /// used to trip the watchdog and reload a healthy stream every ~30s.
    private var lastMediaProgressTime = Date()
    private var lastMediaStats: (pictures: Int32, audio: Int32, bytes: Int32) = (0, 0, 0)
    /// How long nothing at all may come out of VLC before the stream counts
    /// as dead and is reloaded.
    private static let deadStreamAfter: TimeInterval = 20

    public enum VideoQuality: String, CaseIterable, Identifiable {
        case auto = "Auto", high = "1080p", medium = "720p", low = "480p"
        public var id: String { rawValue }
    }
    /// Fit letterboxes at the source ratio; Fill crops to cover the whole
    /// screen; Stretch distorts to cover it; 16:9 / 4:3 force the video
    /// into that shape.
    public enum VideoAspectRatio: String, CaseIterable, Identifiable {
        case `default` = "Fit", fill = "Fill", stretch = "Stretch", sixteenNine = "16:9", fourThree = "4:3"
        public var id: String { rawValue }
    }
    public struct VideoSubtitle: Identifiable, Hashable {
        public let id: String, name: String, index: Int
    }
    public struct VideoAudioTrack: Identifiable, Hashable {
        public let id: String, name: String, index: Int
    }

    @Published public var availableAudioTracks: [VideoAudioTrack] = []
    @Published public var currentAudioTrack: VideoAudioTrack? = nil

    @Published public var currentAspectRatio: VideoAspectRatio = .default
    
    override init() {
        super.init()
        renderView.insetsLayoutMarginsFromSafeArea = false
        renderView.preservesSuperviewLayoutMargins = false
        // Fill overflows the container by design — never paint outside it.
        renderView.clipsToBounds = true
        setupVLC()
        setupAudioSession()
        setupRemoteTransportControls()
        observeAppLifecycle()
        renderView.onLayoutSizeChange = { [weak self] in
            guard let self else { return }
            // VLC's fill/stretch bake the container's shape into a crop or
            // aspect string — recompute for the new shape. (KSPlayer's
            // constraints adapt on their own.)
            if self.currentBackend == .vlc,
               self.currentAspectRatio == .fill || self.currentAspectRatio == .stretch {
                self.applyAspectRatio(self.currentAspectRatio)
            }
            self.pipAVLayer?.frame = self.renderView.bounds
        }
        setupPiPLifecycleObservers()
        watchNetwork()
        LiveStreamRelay.removeLeftovers()
    }

    /// iOS only auto-starts PiP if the side player is actually PLAYING at
    /// the instant the app backgrounds — a quietly-stalled one means the
    /// float never appears. These hooks keep the handoff honest at the
    /// moments that matter.
    private func setupPiPLifecycleObservers() {
        NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, let side = self.pipAVPlayer, !self.isPiPSessionActive else { return }
            if self.currentBackend == .vlc && self.isPlaying {
                // A side player only exists in the moments between a PiP tap
                // and the window opening. Keep it playing through a resign so
                // the window it is about to become opens playing.
                if side.timeControlStatus != .playing { side.play() }
            } else {
                // The user paused (or playback is gone) — a surprise PiP
                // window would be wrong, and a playing side player is
                // exactly what would summon one.
                side.pause()
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            if self.vlcSuspendedForPiP && !self.isPiPSessionActive && self.currentBackend == .vlc {
                // PiP was closed while backgrounded; the on-screen player
                // is still up, so reconnect VLC now that we're visible.
                // (Not while a tap is still waiting for its window.)
                if !self.startPiPWhenReady { self.resumeVLCAfterPiP() }
            } else if let side = self.pipAVPlayer, !self.isPiPSessionActive,
                      self.currentBackend == .vlc, self.isPlaying,
                      side.timeControlStatus != .playing {
                // Re-arm the hidden channel paused on the way out.
                side.play()
            }
        }
    }
    
    private func setupRemoteTransportControls() {
        let commandCenter = MPRemoteCommandCenter.shared()
        
        
        commandCenter.changePlaybackPositionCommand.isEnabled = false
        
        
        commandCenter.playCommand.isEnabled = true
        commandCenter.playCommand.addTarget { [weak self] _ in 
            self?.resume()
            return .success 
        }
        
        
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.pauseCommand.addTarget { [weak self] _ in 
            self?.pause()
            return .success 
        }
        
        
        commandCenter.togglePlayPauseCommand.isEnabled = true
        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            if self.isPlaying { self.pause() } else { self.resume() }
            return .success
        }
        
        
        commandCenter.seekBackwardCommand.isEnabled = true
        commandCenter.seekBackwardCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            self.seek(to: self.currentTime - 15)
            return .success
        }
        
        
        commandCenter.seekForwardCommand.isEnabled = true
        commandCenter.seekForwardCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            self.seek(to: self.currentTime + 15)
            return .success
        }
    }
     
    /// `artworkImage` wins over `imageURL` when both are given: the lock screen
    /// card for a live game is drawn in-app rather than fetched, so there is no
    /// URL to hand over.
    public func updateNowPlayingMetadata(title: String, subtitle: String?, imageURL: String?, artworkImage: UIImage? = nil) {
        var nowPlayingInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [String: Any]()
        nowPlayingInfo[MPMediaItemPropertyTitle] = title
        if let sub = subtitle { 
            nowPlayingInfo[MPMediaItemPropertyArtist] = sub 
        } else {
            nowPlayingInfo.removeValue(forKey: MPMediaItemPropertyArtist)
        }

        if let artworkImage {
            nowPlayingInfo[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artworkImage.size) { _ in artworkImage }
        } else if let urlStr = imageURL, !urlStr.isEmpty {
            // Through the app's image cache, not a bare download: the player
            // refreshes this card on every guide tick, and each refresh used
            // to fetch and decode the channel's logo at full size all over
            // again — a network round trip every thirty seconds for the
            // whole time a channel played. The cache already holds the logo
            // (it is on the row you tapped), downsampled.
            Task { @MainActor in
                // `size: nil` is the key the channel rows decode under, so
                // this is the same bitmap they already hold.
                guard let image = await ImageCache.shared.image(forKey: urlStr, size: nil) else { return }
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                var currentInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [String: Any]()
                currentInfo[MPMediaItemPropertyArtwork] = artwork
                MPNowPlayingInfoCenter.default().nowPlayingInfo = currentInfo
            }
        }
        
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        updatePlaybackState(force: true)
    }
    
    private var lastInfoUpdateTime: Date?
    
    private func updatePlaybackState(force: Bool = false) {
        let now = Date()
        
        if !force, let last = lastInfoUpdateTime, now.timeIntervalSince(last) < 2.0 { return }
        
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [String: Any]()
        
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.video.rawValue
        
        
        info[MPNowPlayingInfoPropertyIsLiveStream] = true
        info[MPMediaItemPropertyPlaybackDuration] = 0 
        
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        lastInfoUpdateTime = now
    }
    
    private func setupVLC() { vlcMediaPlayer.delegate = self }

    private func setupAudioSession() {
        // NON-mixable on purpose: a session with .mixWithOthers is treated
        // as secondary audio and never becomes the system's "Now Playing"
        // app — which made the lock-screen / Dynamic Island media card only
        // show up sporadically during background playback.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay, .allowBluetoothA2DP])
        try? AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)
    }
    
    public func play(url: URL) {
        setupAudioSession()
        if let current = currentURL, current == url, (isPlaying || isBuffering) { return }
        self.currentURL = url
        if url != recoveringURL {
            recoveryAttempts = 0
            // Not on the player's own retries of a dead stream: each one used
            // to start the twelve seconds over, so a stream that never played
            // was never found to be struggling.
            resetStruggle()
        }
        recoveringURL = nil
        self.unexpectedPauseCount = 0
        // Another stream opened while a PiP window is up: the window closes and
        // the new one plays in the app. Not when the window's own full-screen
        // button brought the player back, which hands over as it always has.
        if isPiPSessionActive, !pipRestoring {
            pipController?.delegate = nil
            pipController?.stopPictureInPicture()
            teardownPiPPlayer()
        }
        stop()
        self.isBuffering = true
        self.userPaused = false
        self.playbackFailed = false
        // Clear per-stream audio-track list so the next stream re-detects fresh tracks
        self.availableAudioTracks = []
        self.currentAudioTrack = nil
        // …and let the first tick of the new stream poll immediately rather
        // than waiting out the throttle.
        self.lastTrackPollTime = .distantPast

        self.lastProgressValue = -1
        self.lastProgressCheckTime = Date()
        self.clockEverAdvanced = false
        self.lastMediaProgressTime = Date()
        self.lastMediaStats = (0, 0, 0)

        // VLC plays everything — live streams and local recordings (.ts and the
        // remuxed .mp4 alike). For local files, probe the duration via AVURLAsset
        // since VLC often reports -1 for a concatenated .ts until it has scanned
        // to the end.
        // Played straight from the provider: going through the on-phone relay
        // first made channels slow to start and less steady.
        playVLC(url: url)
        if url.isFileURL {
            probeAndSetDuration(from: url)
        }
    }

    // MARK: - Live relay

    /// Live channels play from a copy the app keeps on the phone
    /// (`LiveStreamRelay`), not straight from the provider. One connection
    /// feeds both the player and the PiP window, so the window can open from
    /// video already in hand, at once, instead of opening a second
    /// connection, waiting for it, and then stopping the player. A network
    /// change is covered by what is in hand too.
    private var liveRelay: LiveStreamRelay?
    private var liveRelaySource: URL?
    private var liveRelayAddress: URL?
    private var liveRelayToken = 0
    /// Between asking the relay for a stream and VLC opening it.
    private var liveRelayStarting = false
    /// The PiP window is reading the player's relay, which it mustn't stop.
    private var pipRelayShared = false
    /// Streams the relay can't carry (not plain HLS), so they aren't tried
    /// again on every open.
    private var relayCantCarry = Set<String>()

    private func relaysThrough(_ url: URL) -> Bool {
        guard !url.isFileURL, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              !url.absoluteString.contains("/timeshift/") else { return false }
        return !relayCantCarry.contains(url.absoluteString)
    }

    private func startThroughRelay(_ source: URL) {
        liveRelayToken += 1
        let token = liveRelayToken
        currentBackend = .vlc
        liveRelayStarting = true
        let relay = LiveStreamRelay(source: source, startWith: 1)
        liveRelay = relay
        liveRelaySource = source
        Task { [weak self] in
            // Long enough for a provider that is slow to answer, which reading it
            // directly would be just as slow for.
            let address = await relay.start(quiet: 15)
            guard let self, token == self.liveRelayToken, self.currentURL == source else {
                if self?.liveRelay !== relay { relay.stop() }
                return
            }
            self.liveRelayStarting = false
            if let address {
                self.liveRelayAddress = address
                self.playVLC(url: address)
            } else {
                // Not something it carries, or the provider gave it nothing:
                // read the provider directly, as before.
                if relay.isUnsupported { self.relayCantCarry.insert(source.absoluteString) }
                self.liveRelay = nil
                self.liveRelaySource = nil
                self.playVLC(url: source)
            }
        }
    }

    /// Lets go of the player's relay, unless the PiP window is still showing it.
    private func releaseLiveRelay() {
        liveRelayToken += 1
        liveRelayStarting = false
        if let relay = liveRelay {
            if pipRelay === relay {
                // The window has it now, and stops it when it closes.
                pipRelayShared = false
            } else {
                relay.stop()
            }
        }
        liveRelay = nil
        liveRelaySource = nil
        liveRelayAddress = nil
    }

    public func pause() {
        userPaused = true
        lastPauseDate = Date()
        if currentBackend == .vlc {
            if vlcMediaPlayer.isPlaying { vlcMediaPlayer.pause() }
            isPlaying = false
        }
    }

    public func resume() {
         setupAudioSession()
         userPaused = false 
         if let pauseDate = lastPauseDate, -pauseDate.timeIntervalSinceNow > 15 {
             if let url = currentURL, !url.isFileURL, !url.absoluteString.contains("/timeshift/") {
                 Task {
                     if let tsURL = await onRequestTimeshiftURL?(pauseDate) {
                         await MainActor.run { self.play(url: tsURL) }
                         return
                     }
                     await MainActor.run { self.standardResume() }
                 }
                 return
             }
         }
         standardResume()
    }
    
    private func standardResume() {
        if currentBackend == .vlc {
            if !vlcMediaPlayer.isPlaying { vlcMediaPlayer.play() }
            isPlaying = true
        }
    }
    
    
    
    // MARK: - Returning to the app

    /// When the app went away, if it did.
    private var backgroundedAt: Date?
    /// Below this, a live stream is very likely still inside VLC's buffer and
    /// picks up on its own; past it, it is stale and only the stall watchdog
    /// would ever notice — twenty-five to thirty seconds later, which is the
    /// frozen picture you come back to.
    private static let staleAfterBackground: TimeInterval = 4

    private func observeAppLifecycle() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.backgroundedAt = Date()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.reloadIfStaleAfterBackground()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.activeSince = Date()
        }
    }

    /// Re-opens a LIVE stream that went stale while the app was away.
    ///
    /// A live stream has no meaningful "resume": the buffer VLC was holding
    /// describes a moment that has passed, and it neither catches up nor
    /// errors — it just sits there. The only thing that noticed was the stall
    /// watchdog, on a half-minute timer.
    ///
    /// Deliberately narrow. It does nothing for a recording (a file resumes
    /// exactly where it was, and reloading would throw away the position),
    /// nothing while paused (you left it paused on purpose), nothing while
    /// Picture in Picture is up (that kept playing the whole time, so there is
    /// nothing stale to replace), and nothing for a short trip away.
    private func reloadIfStaleAfterBackground() {
        guard let away = backgroundedAt else { return }
        backgroundedAt = nil

        // `currentURL` outlives `stop()` — `play(url:)` relies on it to spot a
        // re-tap of the channel already playing — so "there is a URL" is not
        // "something is playing". Closing a stream, locking the phone and
        // coming back used to land here and quietly reopen the closed stream
        // with no player on screen: audio from nowhere, and no way to stop it
        // short of playing something else.
        guard currentBackend == .vlc,
              Date().timeIntervalSince(away) >= Self.staleAfterBackground,
              let url = currentURL,
              !url.isFileURL,
              !userPaused,
              pipController?.isPictureInPictureActive != true else { return }

        reloadCurrentStream()
    }

    /// Reopens the current URL from scratch, bypassing `play(url:)`'s
    /// "already on this URL" guard — which exists so re-selecting the channel
    /// you are watching doesn't restart it, and is exactly what stops a
    /// reload here.
    public func reloadCurrentStream() {
        guard let url = currentURL else { return }
        currentURL = nil
        play(url: url)
    }

    private func startBufferWatchdog() {
        stopBufferWatchdog()
        
        
        bufferStartTime = Date()
        bufferWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, self.isBuffering, let start = self.bufferStartTime else { return }
            let now = Date()
            // Stuck only when the buffering has gone on AND nothing has come
            // out of VLC for that long. A stream VLC calls "buffering" while
            // it keeps showing pictures is just playing.
            if now.timeIntervalSince(start) > 25.0,
               now.timeIntervalSince(self.lastMediaProgressTime) > Self.deadStreamAfter {
                self.handleStuckBuffer()
            }
        }
    }
    
    private func stopBufferWatchdog() {
        bufferWatchdogTimer?.invalidate()
        bufferWatchdogTimer = nil
        bufferStartTime = nil
    }
    
    private func handleStuckBuffer() {
        // VLC handed the stream to the PiP window on purpose; reloading it
        // would take the connection straight back.
        guard currentBackend == .vlc, currentURL != nil, !userPaused, !vlcSuspendedForPiP else { return }
        print("🚨 [NebuloEngine] Buffer stuck for >20s or playback stalled. Reloading VLC...")
        stopBufferWatchdog()
        // Through `reloadCurrentStream()`, not `play(url:)`: the latter
        // returns early for the URL that is already loaded while it is
        // buffering or playing — which is precisely the state a stuck
        // stream is in — so the watchdog's "reload" had never reloaded
        // anything.
        DispatchQueue.main.async {
            self.reloadCurrentStream()
        }
    }
    
    // MARK: - Live recovery

    /// A live stream that ended or broke, about to be opened again.
    private var recoveryWork: DispatchWorkItem?
    private var recoveryAttempts = 0
    private var lastRecovery = Date.distantPast
    /// The stream being recovered, so opening it again keeps the count.
    private var recoveringURL: URL?

    private let pathMonitor = NWPathMonitor()
    private var networkUp = true
    private var networkKind = ""
    private var networkCheck: Timer?

    /// Something that should still be playing: live, not paused by the user,
    /// not handed to the PiP window.
    private var shouldBeLive: Bool {
        guard currentBackend == .vlc, let url = currentURL, !userPaused, !vlcSuspendedForPiP,
              !liveRelayStarting else { return false }
        return !url.isFileURL && !url.absoluteString.contains("/timeshift/")
    }

    private var liveStreamIsDown: Bool {
        switch vlcMediaPlayer.state {
        case .ended, .stopped, .error:
            return true
        case .paused:
            // A call, headphones pulled out: not ours to undo.
            return false
        default:
            return Date().timeIntervalSince(lastMediaProgressTime) > 3.5
        }
    }

    /// Opens a live stream that went down again, by itself. VLC treats a lost
    /// connection as the end of the stream and simply stops, and nothing put
    /// it back: that was having to press play after changing networks.
    private func scheduleLiveRecovery() {
        guard shouldBeLive, recoveryWork == nil, let url = currentURL else { return }
        // It ran properly since the last time, so start counting over.
        if Date().timeIntervalSince(lastRecovery) > 60 { recoveryAttempts = 0 }
        let delay = min(1.5 * pow(2, Double(min(recoveryAttempts, 4))), 15)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.recoveryWork = nil
            guard self.shouldBeLive, self.currentURL == url, self.liveStreamIsDown else { return }
            guard self.networkUp else { return self.scheduleLiveRecovery() }
            self.recoverLiveStream()
        }
        recoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func recoverLiveStream() {
        recoveryWork?.cancel()
        recoveryWork = nil
        print("🔄 [NebuloEngine] Live stream went down; opening it again")
        recoveryAttempts += 1
        lastRecovery = Date()
        recoveringURL = currentURL
        reloadCurrentStream()
    }

    /// Wi-Fi to cellular and back. Connections made on the old network are
    /// dead, sometimes without a word, so after a change the stream is watched
    /// closely until it has either carried on or been opened again.
    private func watchNetwork() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            let kind = path.usesInterfaceType(.wifi) ? "wifi"
                : path.usesInterfaceType(.cellular) ? "cellular" : "other"
            Task { @MainActor in self?.networkChanged(up: up, kind: kind) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "player.network"))
    }

    private func networkChanged(up: Bool, kind: String) {
        let first = networkKind.isEmpty
        let changed = up && (!networkUp || kind != networkKind)
        networkUp = up
        if up { networkKind = kind }
        guard changed, !first, shouldBeLive else { return }
        recoveryAttempts = 0
        var left = 20
        networkCheck?.invalidate()
        networkCheck = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                left -= 1
                if left == 0 { timer.invalidate() }
                guard self.shouldBeLive, self.networkUp, self.liveStreamIsDown,
                      Date().timeIntervalSince(self.lastRecovery) > 8 else { return }
                self.recoverLiveStream()
            }
        }
    }

    private func cancelLiveRecovery() {
        recoveryWork?.cancel()
        recoveryWork = nil
    }

    /// For the sleep timer: 1 is normal, less is fading out.
    var sleepVolume: Double = 1 {
        didSet {
            if sleepVolume < 1 { sleepVolumeTouched = true }
            applySleepVolume()
        }
    }
    /// Until full volume has been put back on a stream that's playing: set on
    /// a stopped player it is dropped, and the next one would open silent.
    private var sleepVolumeTouched = false

    private func applySleepVolume() {
        guard sleepVolumeTouched else { return }
        pipAVPlayer?.volume = Float(sleepVolume)
        guard let audio = vlcMediaPlayer.audio else { return }
        let wanted = Int32((100 * sleepVolume).rounded())
        if audio.volume != wanted {
            audio.volume = wanted
        } else if sleepVolume == 1, vlcMediaPlayer.isPlaying {
            sleepVolumeTouched = false
        }
    }

    /// `stop`, and the picture in picture window with it.
    func stopEverything() {
        if isPiPSessionActive {
            pipController?.delegate = nil
            pipController?.stopPictureInPicture()
            teardownPiPPlayer()
        }
        stop()
    }

    public func stop() {
        cancelLiveRecovery()
        // Never carry a startup mute into the next stream.
        localStartUnmuteTimer?.invalidate(); localStartUnmuteTimer = nil
        vlcMediaPlayer.audio?.isMuted = false
        // An active floating window outlives the on-screen player; its side
        // player is the one thing playback teardown must not touch. With the
        // player UI gone there's also no VLC session left to resume later.
        vlcSuspendedForPiP = false
        releaseLiveRelay()
        if !isPiPSessionActive { teardownPiPPlayer() }
        if currentBackend == .vlc { vlcMediaPlayer.stop(); vlcMediaPlayer.drawable = nil }
        currentBackend = .none
        isPlaying = false; isBuffering = false; stopTicker(); currentTime = 0; duration = 0
        externalTimeManagement = false; externalTimeOffset = 0; lastExternalTick = nil
        // A closed stream must not linger as "playing" on the Lock Screen /
        // Control Center. An active PiP window is the one exception.
        if !isPiPSessionActive {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
    }
    
    public func seek(to time: Double) {
        // Lazy-capture VLC's PTS offset if a user scrubs before the ticker has
        // had a chance to record it. Without this, the first scrub on a freshly
        // opened recording would seek with offset 0 and hang.
        if currentBackend == .vlc && externalTimeManagement && externalTimeOffset == 0 {
            if let val = vlcMediaPlayer.time.value {
                let valSec = Double(truncating: val) / 1000.0
                if valSec > 0 { externalTimeOffset = valSec }
            }
        }

        self.currentTime = time; self.isInteractionSeeking = true
        pendingSeekWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if self.currentBackend == .vlc {
                // For recordings, target = user-facing seconds + captured PTS offset
                // so VLC lands inside the file's actual PTS range.
                let targetSec = self.externalTimeManagement
                    ? (time + self.externalTimeOffset)
                    : time
                // A NaN or out-of-range time here closed the app.
                let ms = targetSec * 1000
                if ms.isFinite {
                    self.vlcMediaPlayer.time = VLCTime(int: Int32(clamping: Int64(max(0, min(ms, Double(Int32.max))))))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.isInteractionSeeking = false }
        }
        pendingSeekWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: workItem)
    }
    public func prepareNextChannel(url: URL) {}

    /// Reads the duration of a local file via AVURLAsset and publishes it.
    /// Used for .ts recordings where VLC reports –1 until it has read the whole file.
    private func probeAndSetDuration(from url: URL) {
        Task { [weak self] in
            guard let self else { return }
            let asset = AVURLAsset(url: url)
            guard let duration = try? await asset.load(.duration) else { return }
            let seconds = duration.seconds
            guard seconds.isFinite, seconds > 0 else { return }
            await MainActor.run {
                // Only set if VLC hasn't already found a positive duration itself.
                if self.duration <= 0 { self.duration = seconds }
            }
        }
    }
    
    private func playVLC(url: URL) {
        currentBackend = .vlc

        DispatchQueue.main.async {
            self.renderView.isHidden = false
            self.renderView.alpha = 1.0
            self.vlcMediaPlayer.drawable = self.renderView
            let media = VLCMedia(url: url)
            media.addOptions(self.vlcOptions(for: url))

            self.vlcMediaPlayer.media = media
            if url.isFileURL {
                // Recordings capture the raw stream mid-GOP: audio decodes from
                // the first packet, but video can't render until the first
                // keyframe — so sound runs ahead of a black screen for a second
                // or two. Keep audio muted until the video output exists so
                // picture and sound start together.
                self.vlcMediaPlayer.audio?.isMuted = true
                self.startLocalUnmutePoll()
            }
            self.vlcMediaPlayer.play()
            // The half-second state poll: position, duration, track lists
            // and the stall watchdog all live in `updateState()`, and none of
            // them run without this. (The call went missing in a rewrite of
            // this method, which is why the subtitle and audio pickers had
            // been empty for every stream since.)
            self.startTicker()

            // NO PiP side channel is built here any more. It used to be armed
            // three seconds into every live stream so that leaving the app
            // would float the video automatically — which meant a second,
            // hidden AVPlayer decoding the same stream for the whole time you
            // watched, purely in case you backgrounded. Leaving the app now
            // keeps the audio going and puts the stream in the Dynamic Island
            // as Now Playing; Picture in Picture is built on demand, the
            // moment the PiP button is tapped, and only then.
        }
    }

    /// VLC's options for a stream. The buffer is the user's own when Auto
    /// Buffer is off, and otherwise whatever this channel has shown it needs.
    private func vlcOptions(for url: URL) -> [String: Any] {
        var bufferMs = AutoBuffer.milliseconds(for: currentURL ?? url)
        if (UserDefaults.standard.object(forKey: "autoBuffer") as? Bool) == false {
            let userTime = UserDefaults.standard.double(forKey: "bufferTime")
            bufferMs = userTime > 0 ? Int(userTime * 1000) : 10000
        }
        return [
            "network-caching": bufferMs,
            // IPTV servers drop idle HTTP connections; VLC picks the
            // stream back up itself instead of the app reloading it.
            "http-reconnect": 1,
            "clock-jitter": 500,
            "clock-synchro": 0,
            "drop-late-frames": 1,
            "skip-frames": 1
        ]
    }

    // MARK: - Auto Buffer

    private var lastPictureAt = Date()
    private var smoothSince = Date()
    private var inStall = false

    // Early struggle, for `struggleCount`.
    private var askedAt = Date()
    private var firstPictureAt: Date?
    private var earlyStalls = 0
    private var struggleReported = false

    private func resetStruggle() {
        askedAt = Date()
        firstPictureAt = nil
        earlyStalls = 0
        struggleReported = false
    }

    private func watchForStruggle(at now: Date) {
        guard !struggleReported, let stream = currentURL, !stream.isFileURL,
              !stream.absoluteString.contains("/timeshift/"),
              !userPaused, !vlcSuspendedForPiP, !isPiPSessionActive else { return }
        var struggling = false
        if let first = firstPictureAt {
            if now.timeIntervalSince(first) < 60 {
                struggling = earlyStalls >= 2 || (inStall && now.timeIntervalSince(lastPictureAt) > 8)
            }
        } else {
            struggling = playbackFailed || now.timeIntervalSince(askedAt) > 12
        }
        if struggling {
            print("⚠️ [NebuloEngine] Stream struggling (no picture yet: \(firstPictureAt == nil), early stalls: \(earlyStalls))")
            struggleReported = true
            struggleCount += 1
        }
    }

    private func notePicture(at now: Date, shown: Int32) {
        if firstPictureAt == nil { firstPictureAt = now }
        if lastMediaStats.pictures == 0 || shown < lastMediaStats.pictures { smoothSince = now }
        lastPictureAt = now
        inStall = false
        freezeReported = false
    }

    /// A live channel that stops showing pictures for a moment, after it had
    /// started, is buffering: it gets more buffer next time it opens. One
    /// that plays five minutes straight gives a little back.
    private func watchForStalls(at now: Date) {
        guard let stream = currentURL, !stream.isFileURL, isPlaying, !userPaused,
              !vlcSuspendedForPiP, lastMediaStats.pictures > 0 else {
            // A pause, or PiP, isn't a stall when it ends.
            smoothSince = now
            lastPictureAt = now
            return
        }
        if firstPictureAt != nil, !freezeReported, !isPiPSessionActive,
           now.timeIntervalSince(max(lastPictureAt, activeSince, askedAt)) > 10,
           UIApplication.shared.applicationState == .active,
           !stream.absoluteString.contains("/timeshift/") {
            freezeReported = true
            freezeCount += 1
        }
        if now.timeIntervalSince(lastPictureAt) > 1.5 {
            if !inStall {
                inStall = true
                AutoBuffer.noteStall(stream)
                if let first = firstPictureAt, now.timeIntervalSince(first) < 60 { earlyStalls += 1 }
            }
            smoothSince = now
        } else if now.timeIntervalSince(smoothSince) > 300 {
            smoothSince = now
            AutoBuffer.noteSmooth(stream)
        }
    }

    private func startLocalUnmutePoll() {
        localStartUnmuteTimer?.invalidate()
        let deadline = Date().addingTimeInterval(5)
        localStartUnmuteTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            if self.vlcMediaPlayer.hasVideoOut || Date() > deadline {
                timer.invalidate()
                self.localStartUnmuteTimer = nil
                self.vlcMediaPlayer.audio?.isMuted = false
            } else {
                // VLC creates its audio output lazily; a mute set before the
                // aout exists is dropped, so re-assert until video appears.
                self.vlcMediaPlayer.audio?.isMuted = true
            }
        }
    }
    
    private func startTicker() {
        stopTicker()
        timeObserverTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.updateState() }
    }
    
    private func stopTicker() { timeObserverTimer?.invalidate(); timeObserverTimer = nil }
    
    /// Only a recording or a timeshift has a position worth showing; a live
    /// stream's clock is nobody's business, and publishing it twice a second
    /// would re-render the whole player for a number nothing displays.
    private var isSeekableStream: Bool {
        guard let url = currentURL else { return false }
        return url.isFileURL || url.absoluteString.contains("/timeshift/")
    }

    private func updateState() {
        applySleepVolume()
        guard currentBackend == .vlc else { return }
        let now = Date()

        let vlcSeconds: Double? = vlcMediaPlayer.time.value.map { Double(truncating: $0) / 1000.0 }

        // Stall watchdog, on what VLC actually puts out. Any new picture,
        // decoded audio or bytes off the network means the stream is alive.
        if let stats = vlcMediaPlayer.media?.statistics {
            let snapshot = (pictures: stats.displayedPictures, audio: stats.decodedAudio, bytes: stats.readBytes)
            if snapshot.pictures != lastMediaStats.pictures { notePicture(at: now, shown: snapshot.pictures) }
            if snapshot.pictures != lastMediaStats.pictures
                || snapshot.audio != lastMediaStats.audio
                || snapshot.bytes != lastMediaStats.bytes {
                lastMediaProgressTime = now
                lastMediaStats = snapshot
                // Pictures on screen: whatever VLC says, this isn't buffering,
                // so drop the spinner and stand the buffer watchdog down.
                if isBuffering, vlcMediaPlayer.isPlaying, snapshot.pictures > 0 {
                    isBuffering = false
                }
            }
        }
        watchForStalls(at: now)
        watchForStruggle(at: now)
        if isPlaying && !userPaused,
           now.timeIntervalSince(lastMediaProgressTime) > Self.deadStreamAfter {
            print("🚨 [NebuloEngine] Nothing out of VLC for \(Int(Self.deadStreamAfter))s. Reloading.")
            lastMediaProgressTime = now
            handleStuckBuffer()
        }
        if let sec = vlcSeconds, abs(sec - lastProgressValue) >= 0.1 {
            if lastProgressValue >= 0 { clockEverAdvanced = true }
            lastProgressValue = sec
            lastProgressCheckTime = now
        }

        if externalTimeManagement {
            // First time we see a nonzero PTS reading, snapshot it as the
            // offset every seek is corrected by.
            if let sec = vlcSeconds, externalTimeOffset == 0, sec > 0 {
                externalTimeOffset = sec
            }
            // Wall-clock position. The same arithmetic the recording view
            // used to do in a task of its own, moved here so that it does not
            // stop the moment the view goes away: minimising a recording to
            // the mini player used to freeze the position, and coming back
            // showed a time from whenever you left.
            if isPlaying && !userPaused, let last = lastExternalTick {
                let next = currentTime + now.timeIntervalSince(last)
                currentTime = duration > 0 ? min(next, duration) : next
            }
            lastExternalTick = now
        } else if let sec = vlcSeconds, !isInteractionSeeking, isSeekableStream, self.currentTime != sec {
            self.currentTime = sec
        }

        if let media = vlcMediaPlayer.media, !externalTimeManagement {
            let length = media.length
            if let val = length.value {
                let d = Double(truncating: val) / 1000.0
                // Only accept a positive duration from VLC so we don't overwrite
                // the value probed via AVURLAsset for files where VLC returns -1.
                // Assigning an unchanged value still fires objectWillChange,
                // and a live stream reports the same number twice a second
                // forever — so re-render only on a real change.
                if d > 0, self.duration != d { self.duration = d }
            }
        }
        // Keep `isPlaying` honest, but only on the transitions the delegate
        // misses: VLC pausing on its own (an audio-session interruption —
        // there is no `.paused` case in the state callback) and playback
        // resuming without a state change. Mirroring VLC's flag wholesale
        // flipped `isPlaying` off and on around every mid-stream rebuffer,
        // and each flip is a forced Now Playing write plus a re-render of
        // the play/pause button.
        let playing = vlcMediaPlayer.isPlaying
        if playing, !self.isPlaying, !userPaused {
            // (`userPaused` because VLC answers a pause asynchronously — a
            // tick landing right after the tap would have flipped the button
            // back to "playing" for half a second.)
            self.isPlaying = true
        } else if !playing, self.isPlaying, vlcMediaPlayer.state == .paused {
            self.isPlaying = false
        }
        // No periodic Now Playing refresh: the card is marked as a live
        // stream with no duration, so there is no elapsed time for the
        // Lock Screen to show, and the forced update on every play/pause
        // transition already keeps its rate right. Re-sending the same
        // dictionary every two seconds was an IPC round trip for nothing.
        //
        // Refresh on every count change, NOT just once: live TS streams
        // announce their closed-caption/teletext tracks seconds or
        // minutes into playback, and the old fill-once guard locked the
        // list before they ever appeared — which is why most streams
        // showed no subtitles.
        //
        // Every two seconds rather than every tick, though. Each pass
        // asks VLC for four bridged NSArrays and throws them away again,
        // and a track list that takes seconds to appear is in no hurry.
        let pollNow = Date()
        guard pollNow.timeIntervalSince(lastTrackPollTime) >= 2.0 else { return }
        lastTrackPollTime = pollNow

        if let tracks = vlcMediaPlayer.videoSubTitlesNames as? [String],
           let indexes = vlcMediaPlayer.videoSubTitlesIndexes as? [Int],
           tracks.count == indexes.count {
            if availableSubtitles.count != tracks.count {
                var subs: [VideoSubtitle] = []
                for (i, name) in tracks.enumerated() { subs.append(VideoSubtitle(id: "vlc_\(indexes[i])", name: name, index: indexes[i])) }
                self.availableSubtitles = subs
            }
            // Mirror VLC's actual selection so the UI never lies about
            // which track (or Disable) is active.
            let current = Int(vlcMediaPlayer.currentVideoSubTitleIndex)
            if currentSubtitle?.index != current {
                self.currentSubtitle = availableSubtitles.first { $0.index == current }
            }
        }
        // Audio tracks (VLC)
        if let names = vlcMediaPlayer.audioTrackNames as? [String],
           let indexes = vlcMediaPlayer.audioTrackIndexes as? [Int],
           names.count == indexes.count {
            if availableAudioTracks.count != names.count {
                var tracks: [VideoAudioTrack] = []
                for (i, name) in names.enumerated() {
                    tracks.append(VideoAudioTrack(id: "vlc_\(indexes[i])", name: name, index: indexes[i]))
                }
                self.availableAudioTracks = tracks
            }
            let cur = Int(vlcMediaPlayer.currentAudioTrackIndex)
            if currentAudioTrack?.index != cur, let match = availableAudioTracks.first(where: { $0.index == cur }) {
                self.currentAudioTrack = match
            }
        }
    }

    public func selectSubtitle(_ subtitle: VideoSubtitle) {
        currentSubtitle = subtitle
        if currentBackend == .vlc {
            vlcMediaPlayer.currentVideoSubTitleIndex = Int32(subtitle.index)
        }
    }

    public func selectAudioTrack(_ track: VideoAudioTrack) {
        currentAudioTrack = track
        if currentBackend == .vlc {
            vlcMediaPlayer.currentAudioTrackIndex = Int32(track.index)
        }
    }
    
    public func setQuality(_ quality: VideoQuality) { currentQuality = quality }
    
    public func setAspectRatio(_ ratio: VideoAspectRatio) {
        currentAspectRatio = ratio
        applyAspectRatio(ratio)
        // Re-assert once the current render pass has settled: VLC's video
        // output occasionally eats a geometry change applied mid-frame
        // (which is why a mode sometimes needed a second tap), and
        // KSPlayer's constraint swap can land before its layer exists.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.currentAspectRatio == ratio else { return }
            self.applyAspectRatio(ratio)
        }
    }
    
    public func toggleAspectRatio() {
        let all = VideoAspectRatio.allCases
        guard let idx = all.firstIndex(of: currentAspectRatio) else { return }
        let next = all[(idx + 1) % all.count]
        setAspectRatio(next)
    }

    /// Dedicated AVPlayer used ONLY for the system PiP window — VLC stays
    /// the playback engine, but its renderer can't feed PiP. While VLC
    /// plays a compatible (HLS) stream, this side player runs MUTED behind
    /// VLC's view with `canStartPictureInPictureAutomaticallyFromInline`
    /// set, so iOS floats the video automatically when the app closes.
    private var pipAVPlayer: AVPlayer?
    private var pipAVLayer: AVPlayerLayer?
    private var pipStatusObservation: NSKeyValueObservation?
    private var pipTimeControlObservation: NSKeyValueObservation?
    private var pipItemNotifTokens: [NSObjectProtocol] = []
    /// The stream the side player carries. Captured at arm time because the
    /// engine's currentURL is cleared when the on-screen player is dismissed,
    /// but a detached floating window still needs to reconnect after stalls.
    private var pipStreamURL: URL?
    private var lastPiPRecovery = Date.distantPast
    /// VLC was stopped (not paused) to hand its stream connection to the
    /// PiP player — most IPTV servers allow one connection per stream, so
    /// both can't run at once. Survives teardown so returning to the app
    /// knows to restart VLC.
    private var vlcSuspendedForPiP = false
    /// True from PiP start until it ends — dismissal paths check this so
    /// closing the player screen doesn't kill an active floating window.
    public private(set) var isPiPSessionActive = false
    /// The window's full-screen button was pressed and it hasn't closed yet.
    private var pipRestoring = false
    /// A PiP-button tap is waiting for its window. Stays set until the window
    /// is really up, so a tap that never gets one is always cleaned up.
    private var startPiPWhenReady = false
    /// Which tap is being answered, so a slow one that was given up on can't
    /// come back and act.
    private var pipAttempt = 0
    private var pipPossibleObservation: NSKeyValueObservation?
    /// What serves the side player, when it isn't reading the source itself.
    private var pipRecordingServer: RecordingHLSServer?
    private var pipRelay: LiveStreamRelay?
    /// The recording file in the window, if it is one.
    private var pipRecordingFile: URL?
    /// Where the recording had got to in the window, for VLC to carry on from.
    private var pipReturnTime: Double?
    /// The same, for the recording's player to pick up when it is reopened
    /// from the window's own button.
    private var pipResume: (file: String, time: Double)?
    /// The relay got nothing from the provider, so AVPlayer is only being
    /// tried in case.
    private var pipIsLastResort = false
    private var onPiPStarted: (() -> Void)?
    private var onPiPUnavailable: (() -> Void)?

    /// The PiP side player's item, on AVPlayer's own live defaults.
    ///
    /// Asking it to sit 18s behind live with a 30s forward buffer was tried
    /// and is wrong for IPTV: these playlists only keep a short window, so
    /// the offset fell outside it and the player waited forever without ever
    /// starting. The defaults stay at the live edge, which the window has.
    private func makePiPItem(_ url: URL) -> AVPlayerItem {
        let item = AVPlayerItem(url: url)
        // Read from the phone, so a deep buffer costs nothing. (A recording
        // needs none: it is all there.)
        if pipRelay != nil { item.preferredForwardBufferDuration = 30 }
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        return item
    }

    /// Stops VLC once the PiP window has the stream. Not before: a provider
    /// keeps counting a closed connection for a few seconds, so handing over
    /// first had the PiP player refused and left the video with nothing.
    private func suspendVLCForPiP() {
        guard currentBackend == .vlc, !vlcSuspendedForPiP else { return }
        vlcSuspendedForPiP = true
        vlcMediaPlayer.stop()
        // VLC tearing down its audio unit must not take the shared session
        // down with it.
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    /// PiP didn't happen after all: give the stream back to VLC.
    private func resumeVLCAfterPiPFailure() {
        teardownPiPPlayer()
        resumeVLCAfterPiP()
    }

    /// Picks VLC back up where the window left off.
    private func resumeVLCAfterPiP() {
        guard vlcSuspendedForPiP, currentBackend == .vlc else { return }
        vlcSuspendedForPiP = false
        lastMediaProgressTime = Date()
        // The relay's listener can have moved while the window had it.
        if let address = liveRelayAddress, vlcMediaPlayer.media?.url != address {
            let media = VLCMedia(url: address)
            media.addOptions(vlcOptions(for: address))
            vlcMediaPlayer.media = media
        }
        vlcMediaPlayer.play()
        if let time = pipReturnTime {
            pipReturnTime = nil
            seek(to: time)
        }
    }

    private func notePiPPosition() {
        guard pipRecordingFile != nil, let time = pipAVPlayer?.currentTime().seconds, time.isFinite else { return }
        pipReturnTime = max(0, time)
    }

    /// Where a recording reopened from its PiP window should start, once.
    public func takePiPResume(for file: String) -> Double? {
        guard let resume = pipResume, resume.file == file else { return nil }
        pipResume = nil
        return resume.time
    }

    /// The recording the window just handed back, for the app to reopen.
    public var pipResumeFile: String? { pipResume?.file }

    /// Finds something AVPlayer can play for what is on screen, then builds the
    /// side player on it.
    private func preparePiP(url: URL, attempt: Int) async {
        if url.isFileURL {
            pipRecordingFile = url
            guard url.pathExtension.lowercased() == "ts" else {
                return armPiP(url: url)
            }
            guard let index = await RecordingHLSServer.index(file: url), !index.hevc else {
                if attempt == pipAttempt { failPiP(unavailable: true) }
                return
            }
            guard attempt == pipAttempt else { return }
            let server = RecordingHLSServer(index: index)
            let address = await server.start()
            guard attempt == pipAttempt else { return server.stop() }
            guard let address else { return failPiP(unavailable: true) }
            pipRecordingServer = server
            return armPiP(url: address)
        }

        // The player is already reading through the relay: the window reads
        // the same video, from the phone, with nothing to wait for.
        if let relay = liveRelay, let address = liveRelayAddress, liveRelaySource == url {
            pipRelay = relay
            pipRelayShared = true
            return armPiP(url: address)
        }

        // A one-connection line refuses the second reader until VLC lets go.
        // A line already known to do that hands over at once; any other gets
        // the chance to allow both, so the picture needn't stop early.
        let line = Self.lineKey(url)
        let oneConnection = Self.oneConnectionLines.contains(line)
        var handedOver = false
        if oneConnection {
            handedOver = true
            suspendVLCForPiP()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, attempt == self.pipAttempt, self.startPiPWhenReady, !self.isPiPSessionActive,
                      self.pipRelay?.hasData != true else { return }
                handedOver = true
                self.suspendVLCForPiP()
            }
        }
        // Answers once about twelve seconds are in hand: on four, the window
        // played the first piece and then waited for the second. The rest of
        // what it fetches goes to the window as it arrives.
        let relay = LiveStreamRelay(source: url, startWith: 12, holdsBack: false)
        pipRelay = relay
        // A provider swamped by a big game can go quiet for a good while
        // between pieces: give it that long before giving up on the window.
        let address = await relay.start(quiet: 25)
        guard attempt == pipAttempt else { return relay.stop() }
        if address != nil, handedOver, !oneConnection {
            // It only got the stream once VLC let go: next time, don't wait.
            Self.noteOneConnection(line)
        }
        if address == nil { pipRelay = nil }
        // Not something the relay carries: AVPlayer can read it itself.
        pipIsLastResort = address == nil && !relay.isUnsupported
        armPiP(url: address ?? url)
    }

    /// Lines (host and port) that let only one reader in at a time, so PiP
    /// on them hands over from VLC straight away. No login is kept.
    private static let oneConnectionKey = "pipOneConnectionLines"
    private static var oneConnectionLines: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: oneConnectionKey) ?? [])
    }
    private static func noteOneConnection(_ line: String) {
        var lines = oneConnectionLines
        guard lines.insert(line).inserted else { return }
        UserDefaults.standard.set(Array(lines.prefix(50)), forKey: oneConnectionKey)
    }
    private static func lineKey(_ url: URL) -> String {
        "\(url.host?.lowercased() ?? ""):\(url.port ?? (url.scheme == "https" ? 443 : 80))"
    }

    private func armPiP(url: URL) {
        guard currentBackend == .vlc, pipAVPlayer == nil else { return failPiP(unavailable: false) }
        // A recording in progress leaves the session shareable with other
        // apps' audio, which is not a session iOS will float a window from.
        setupAudioSession()
        let attempt = pipAttempt

        let item = makePiPItem(url)
        let player = AVPlayer(playerItem: item)
        // Silent until the window is up: VLC still has the screen and sound.
        player.isMuted = true
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        layer.frame = renderView.bounds
        // Behind VLC's drawable — rendering (required for PiP) but never
        // visible.
        renderView.layer.insertSublayer(layer, at: 0)
        pipAVPlayer = player
        pipAVLayer = layer
        pipStreamURL = url
        attachPiPItemObservers(item)
        watchPiPTimeControl(player)

        // If the window still isn't up after this, the attempt is over: drop
        // the side player and leave VLC playing as it was.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, attempt == self.pipAttempt, self.startPiPWhenReady, !self.isPiPSessionActive else { return }
            print("⚠️ [NebuloEngine] PiP didn't start in time; staying inline")
            self.failPiP(unavailable: false)
        }

        pipStatusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self, attempt == self.pipAttempt, self.pipAVPlayer === player,
                      self.pipStatusObservation != nil else { return }
                switch item.status {
                case .readyToPlay:
                    self.pipStatusObservation = nil
                    if self.pipRecordingFile != nil {
                        let time = CMTime(seconds: self.currentTime, preferredTimescale: 600)
                        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { _ in player.play() }
                    } else if self.pipRelay != nil, !self.pipRelayShared,
                              let range = item.seekableTimeRanges.first?.timeRangeValue {
                        // The far end of what is in hand: all of it is buffer.
                        player.seek(to: range.start) { _ in player.play() }
                    } else {
                        player.playImmediately(atRate: 1.0)
                    }
                    self.openPiPWhenPossible(layer: layer, attempt: attempt)
                case .failed:
                    print("⚠️ [NebuloEngine] PiP side-player failed: \(item.error?.localizedDescription ?? "unknown")")
                    // Refused for now is not the same as can't be floated.
                    self.failPiP(unavailable: !self.pipIsLastResort)
                default:
                    break
                }
            }
        }
    }

    /// Opens the window as soon as iOS will allow it.
    ///
    /// A controller isn't able to start the moment it is made: the layer needs
    /// a picture first, and a start asked for before then is quietly dropped.
    /// That was the first press of the button giving sound and no window, and
    /// the second press, by then, working.
    private func openPiPWhenPossible(layer: AVPlayerLayer, attempt: Int) {
        guard let controller = AVPictureInPictureController(playerLayer: layer) else {
            return failPiP(unavailable: false)
        }
        // Never automatically: leaving the app is not asking for PiP.
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        controller.delegate = self
        pipController = controller
        pipPossibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.startPendingPiP(attempt: attempt) }
        }
    }

    private func startPendingPiP(attempt: Int, tries: Int = 0) {
        guard attempt == pipAttempt, startPiPWhenReady, !isPiPSessionActive, tries < 6,
              let controller = pipController, controller.isPictureInPicturePossible,
              !controller.isPictureInPictureActive else { return }
        controller.startPictureInPicture()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.startPendingPiP(attempt: attempt, tries: tries + 1)
        }
    }

    /// The window isn't coming: everything goes back to how it was.
    private func failPiP(unavailable: Bool) {
        let fallback = onPiPUnavailable
        resumeVLCAfterPiPFailure()
        if unavailable { fallback?() }
    }

    /// A stalled live stream never comes back with a plain play() — the
    /// server has dropped the connection. Reconnect by swapping in a fresh
    /// item at the live edge; the layer (and any active PiP window bound to
    /// it) carries straight on.
    private func recoverPiPSidePlayer() {
        guard let player = pipAVPlayer, let url = pipStreamURL else { return }
        guard Date().timeIntervalSince(lastPiPRecovery) > 3 else { return }
        lastPiPRecovery = Date()
        print("🔄 [NebuloEngine] PiP side-player reconnecting")
        let position = player.currentTime()
        Task { [weak self] in
            // iOS closes a listener when it suspends the app, so one that has
            // stopped answering gets a new address.
            var address = url
            if let server = self?.pipRecordingServer {
                address = await server.start() ?? url
            } else if let relay = self?.pipRelay {
                address = await relay.restartServer() ?? url
                // The player reads it too, at the new address from now on.
                if let self, relay === self.liveRelay { self.liveRelayAddress = address }
            }
            guard let self, self.pipAVPlayer === player else { return }
            self.pipStreamURL = address
            let item = self.makePiPItem(address)
            self.attachPiPItemObservers(item)
            player.replaceCurrentItem(with: item)
            if self.pipRecordingFile != nil {
                player.seek(to: position) { _ in player.play() }
            } else {
                player.play()
            }
        }
    }

    private func attachPiPItemObservers(_ item: AVPlayerItem) {
        pipItemNotifTokens.forEach { NotificationCenter.default.removeObserver($0) }
        pipItemNotifTokens = [
            // Momentary stalls at the live edge are routine and AVPlayer
            // digs itself out — reloading on every one is what made the
            // window flash grey. Only a stall that DOESN'T clear is a
            // dead connection.
            NotificationCenter.default.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main) { [weak self] _ in
                self?.verifyThenRecoverPiP()
            },
            NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                self?.recoverPiPSidePlayer()
            },
            // A live stream "ending" means the playlist stopped updating —
            // nudge it first; reconnect only if it stays down.
            NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                // A recording that ended has simply finished.
                guard let self, self.pipRecordingFile == nil else { return }
                self.pipAVPlayer?.play()
                self.verifyThenRecoverPiP(treatPausedAsDead: true)
            }
        ]
    }

    /// Waits a beat after a trouble signal, then reconnects only if the
    /// player genuinely isn't making progress. A deliberately-paused but
    /// healthy player is left alone (unless the caller says paused = dead,
    /// as after a live stream "ended").
    private func verifyThenRecoverPiP(treatPausedAsDead: Bool = false) {
        guard let player = pipAVPlayer else { return }
        let mark = player.currentTime()
        // Long enough for AVPlayer to dig itself out of a slow segment; a
        // reconnect is a fresh start at the live edge, which is itself a
        // pause, so it's only for a stream that's genuinely stuck. Longer
        // still behind the relay, which does its own retrying: starting the
        // player over would throw away what it has in hand.
        DispatchQueue.main.asyncAfter(deadline: .now() + (pipRelay == nil ? 8 : 25)) { [weak self] in
            guard let self, let player = self.pipAVPlayer else { return }
            let advanced = CMTimeGetSeconds(CMTimeSubtract(player.currentTime(), mark))
            let item = player.currentItem
            let itemDead = item == nil || item?.status == .failed || item?.error != nil
            switch player.timeControlStatus {
            case .playing where advanced > 0.5:
                return
            case .paused where !treatPausedAsDead && !itemDead:
                return
            default:
                self.recoverPiPSidePlayer()
            }
        }
    }

    private func watchPiPTimeControl(_ player: AVPlayer) {
        pipTimeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                guard let self, self.pipAVPlayer === p else { return }
                switch p.timeControlStatus {
                case .waitingToPlayAtSpecifiedRate:
                    // Buffering is normal; buffering that never ends is a
                    // dead connection. Reconnecting restarts the stream, a
                    // pause of its own, so it waits 12s rather than 5.
                    DispatchQueue.main.asyncAfter(deadline: .now() + (self.pipRelay == nil ? 12 : 30)) { [weak self] in
                        guard let self, let player = self.pipAVPlayer, player === p,
                              player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
                        self.recoverPiPSidePlayer()
                    }
                case .paused:
                    // Respect a deliberate pause from the PiP window's own
                    // button — only step in when the item itself is dead,
                    // which is why "play" appears to do nothing.
                    if self.isPiPSessionActive,
                       p.currentItem == nil || p.currentItem?.status == .failed || p.currentItem?.error != nil {
                        self.recoverPiPSidePlayer()
                    }
                default:
                    break
                }
            }
        }
    }

    /// The player's PiP button. `onStarted` runs when the window is really up;
    /// `onUnavailable` if what is playing can't be floated at all.
    public func enablePictureInPicture(onStarted: @escaping () -> Void, onUnavailable: @escaping () -> Void) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return onUnavailable() }
        // A tap already being answered is left to it.
        guard currentBackend == .vlc, let url = currentURL, !startPiPWhenReady else { return }
        // Still opening: a moment from now the window can use the same copy.
        guard !liveRelayStarting else { return }
        if isPiPSessionActive {
            // Another stream's window is up: this one replaces it.
            pipController?.delegate = nil
            pipController?.stopPictureInPicture()
        }
        teardownPiPPlayer()
        startPiPWhenReady = true
        onPiPStarted = onStarted
        onPiPUnavailable = onUnavailable
        pipReturnTime = nil
        let attempt = pipAttempt
        // VLC keeps playing until the window is up (see suspendVLCForPiP).
        Task { [weak self] in await self?.preparePiP(url: url, attempt: attempt) }
    }

    /// Tears down the PiP side-player. Deliberately leaves
    /// `vlcSuspendedForPiP` alone — returning to the foreground uses it to
    /// know VLC still needs restarting.
    private func teardownPiPPlayer() {
        pipRestoring = false
        pipAttempt += 1
        pipStatusObservation = nil
        pipPossibleObservation = nil
        onPiPStarted = nil
        onPiPUnavailable = nil
        pipRecordingServer?.stop()
        pipRecordingServer = nil
        // The player's own relay stays: VLC is reading it.
        if !pipRelayShared { pipRelay?.stop() }
        pipRelay = nil
        pipRelayShared = false
        pipRecordingFile = nil
        pipIsLastResort = false
        pipTimeControlObservation = nil
        pipItemNotifTokens.forEach { NotificationCenter.default.removeObserver($0) }
        pipItemNotifTokens = []
        startPiPWhenReady = false
        isPiPSessionActive = false
        pipAVPlayer?.pause()
        pipAVLayer?.removeFromSuperlayer()
        pipAVPlayer = nil
        pipAVLayer = nil
        pipStreamURL = nil
        pipController = nil
    }


    private func applyAspectRatio(_ ratio: VideoAspectRatio) {
        // Fill/Stretch read the container's live bounds — main thread only.
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.applyAspectRatio(ratio) }
            return
        }
        if currentBackend == .vlc {

            vlcMediaPlayer.scaleFactor = 0
            vlcMediaPlayer.videoCropGeometry = nil
            vlcMediaPlayer.videoAspectRatio = nil

            // The container's current shape as a VLC geometry string.
            let bounds = renderView.bounds.size
            let screenAspect: String? = (bounds.width > 0 && bounds.height > 0)
                ? "\(Int(bounds.width)):\(Int(bounds.height))"
                : nil

            var aspectString: String? = nil
            var cropString: String? = nil

            switch ratio {
            case .default:
                break
            case .sixteenNine:
                aspectString = "16:9"
            case .fourThree:
                aspectString = "4:3"
            case .stretch:
                // Distort the frame to the screen's exact shape.
                aspectString = screenAspect
            case .fill:
                // Crop to the screen's shape — VLC scales the remainder
                // edge-to-edge with no distortion. Re-applied on every
                // container size change (see onLayoutSizeChange), so it
                // covers the screen in portrait AND landscape.
                cropString = screenAspect
            }

            if let s = aspectString {
                let chars = s.cString(using: .utf8)!
                chars.withUnsafeBufferPointer { ptr in
                    vlcMediaPlayer.videoAspectRatio = UnsafeMutablePointer<Int8>(mutating: ptr.baseAddress)
                }
            }
            if let s = cropString {
                let chars = s.cString(using: .utf8)!
                chars.withUnsafeBufferPointer { ptr in
                    vlcMediaPlayer.videoCropGeometry = UnsafeMutablePointer<Int8>(mutating: ptr.baseAddress)
                }
            }
        }
    }
}

extension PlayerEngine: VLCMediaPlayerDelegate {
    public func mediaPlayerStateChanged(_ aNotification: Notification) {
        guard let player = aNotification.object as? VLCMediaPlayer,
              currentBackend == .vlc else { return }

        switch player.state {
        case .buffering:
            self.isBuffering = true
        case .playing:
            self.isBuffering = false
            self.isPlaying = true
        case .error:
            self.isBuffering = false
            print("❌ [NebuloEngine] VLC Error")
            // A local recording that errors has genuinely failed; a live
            // stream error gets one reload attempt via the buffer recovery.
            if currentURL?.isFileURL == true {
                self.playbackFailed = true
            } else {
                scheduleLiveRecovery()
            }
        case .ended, .stopped:
            self.isPlaying = false
            // Ours to stop, or a live stream that fell over? The check happens
            // when it comes due: by then a stream being changed has settled.
            scheduleLiveRecovery()
        default:
            break
        }
    }
}

extension PlayerEngine: AVPictureInPictureControllerDelegate {
    public func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        print("📱 [NebuloEngine] PiP started")
        isPiPSessionActive = true
        startPiPWhenReady = false
        pipPossibleObservation = nil
        // The floating window takes over. VLC is STOPPED, not paused —
        // a paused VLC still holds its stream connection, and single-
        // connection IPTV servers would starve the PiP player of the
        // very stream it's showing.
        if currentBackend == .vlc {
            // The window is up: VLC lets go of the stream so the side player
            // has the connection to itself.
            suspendVLCForPiP()
            // No quality change here. The side player is at full quality
            // from the moment it is built, so becoming the only thing on
            // screen asks nothing new of it. It used to be capped while
            // hidden and uncapped right here, which made it re-buffer at a
            // new tier at exactly the moment it took over — the stream
            // appearing to pause on entry to PiP.
            pipAVPlayer?.isMuted = false
            if pipAVPlayer?.timeControlStatus != .playing { pipAVPlayer?.play() }
            // The hand-over can leave the side player stopped rather than
            // waiting, and a stopped AVPlayer doesn't resume when data
            // arrives: that was the window opening paused. Nudge it a few
            // times while VLC's connection clears. Only in these first
            // seconds, so a pause the user makes later is respected.
            for delay in [0.4, 1.0, 2.0, 3.5] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.isPiPSessionActive, let side = self.pipAVPlayer,
                          side.timeControlStatus == .paused else { return }
                    side.play()
                }
            }
        }
        let started = onPiPStarted
        onPiPStarted = nil
        onPiPUnavailable = nil
        started?()
    }

    public func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        print("📱 [NebuloEngine] PiP stopped")
        isPiPSessionActive = false
        notePiPPosition()
        if currentBackend == .vlc {
            if UIApplication.shared.applicationState != .active {
                // The user closed the window from the background — that
                // means "stop", not "keep streaming invisibly".
                teardownPiPPlayer()
                return
            }
            // Back inline: VLC reconnects and takes the screen. The side
            // player is not kept around any more — PiP is built on the tap,
            // so there is nothing to keep warm for next time, and keeping it
            // would be a second decoder running for no picture.
            teardownPiPPlayer()
            resumeVLCAfterPiP()
        } else {
            // The on-screen player is already gone — the floating window
            // was the last piece, so tear everything down.
            teardownPiPPlayer()
        }
    }

    public func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        // `startPendingPiP` asks again; the time limit ends it if that fails too.
        print("⚠️ [NebuloEngine] PiP failed to start: \(error.localizedDescription)")
    }

    public func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        // The window's "back to full screen" button — MainView re-presents
        // the full player if it was dismissed behind the float.
        notePiPPosition()
        if currentBackend == .none, let file = pipRecordingFile, let time = pipReturnTime {
            pipResume = (file.lastPathComponent, time)
        } else {
            pipResume = nil
        }
        pipRestoring = true
        NotificationCenter.default.post(name: .nebuloPiPRestore, object: nil)
        completionHandler(true)
    }
}