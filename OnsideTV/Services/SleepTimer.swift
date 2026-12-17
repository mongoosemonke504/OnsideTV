import Foundation
import Observation
import UIKit

extension Notification.Name {
    /// Time's up: whatever player is on screen closes.
    static let nebuloSleepTimerEnded = Notification.Name("nebuloSleepTimerEnded")
}

/// Stops what's playing after a while, or when it's over. Recordings being
/// made carry on.
@MainActor @Observable
final class SleepTimer {
    static let shared = SleepTimer()

    /// What "when this ends" waits for.
    enum Ending: Equatable {
        case game(id: String, title: String)
        case show(title: String, stop: Date)
        case recording
    }

    private enum Mode: Equatable { case time, game(String), recording }

    static let choices = [15, 30, 45, 60, 90]
    static let fadeLength: TimeInterval = 30
    static let warningLength: TimeInterval = 60

    private(set) var isOn = false
    /// Nil while waiting for a game to finish.
    private(set) var endsAt: Date?
    /// The last minute, while something is playing.
    private(set) var isWarning = false
    /// "23m", for the button. Only changes when the words do.
    private(set) var shortText = ""

    @ObservationIgnored private var mode = Mode.time
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastScoreCheck = Date.distantPast
    @ObservationIgnored private var lastGameLook = Date.distantPast
    /// When something was last playing.
    @ObservationIgnored private var lastPlaying = Date.distantPast

    private init() {}

    // MARK: - Setting it

    func start(minutes: Int) {
        begin(.time, endsAt: Date().addingTimeInterval(Double(minutes) * 60))
    }

    func start(whenEnds ending: Ending) {
        switch ending {
        case .game(let id, _): begin(.game(id), endsAt: nil)
        // The fade comes after the end, not over it.
        case .show(_, let stop): begin(.time, endsAt: stop.addingTimeInterval(Self.fadeLength))
        case .recording: begin(.recording, endsAt: nil)
        }
    }

    func add(minutes: Int) {
        guard isOn else { return }
        begin(.time, endsAt: max(endsAt ?? Date(), Date()).addingTimeInterval(Double(minutes) * 60))
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        isOn = false
        endsAt = nil
        isWarning = false
        shortText = ""
        setVolume(1)
    }

    private func begin(_ mode: Mode, endsAt: Date?) {
        self.mode = mode
        self.endsAt = endsAt
        isOn = true
        lastPlaying = Date()
        lastScoreCheck = Date()
        setVolume(1)
        if timer == nil {
            let new = Timer(timeInterval: 0.5, repeats: true) { _ in
                MainActor.assumeIsolated { SleepTimer.shared.tick() }
            }
            RunLoop.main.add(new, forMode: .common)
            timer = new
        }
        tick()
    }

    // MARK: - Running

    private var isPlayingAnything: Bool {
        PlayerEngine.shared.hasOpenStream || PlayerEngine.shared.isPiPSessionActive || MultiViewPlayerPool.shared.isActive
    }

    private func tick() {
        let now = Date()
        let isPlaying = isPlayingAnything
        if isPlaying { lastPlaying = now }
        // Closed by hand a while ago: it must not stop tomorrow's stream.
        if now.timeIntervalSince(lastPlaying) > 120 { return cancel() }

        switch mode {
        case .time: break
        case .game(let id): followGame(id, now)
        case .recording:
            let player = PlayerEngine.shared
            let left = player.duration - player.currentTime
            let new = player.duration > 0 && left.isFinite ? now.addingTimeInterval(max(left, 0)) : nil
            // Steady while it plays; only a jump or a pause moves it.
            if let new, let old = endsAt, abs(new.timeIntervalSince(old)) < 2 { break }
            endsAt = new
        }

        guard let endsAt else {
            set(text: "On", warning: false)
            return
        }
        let left = endsAt.timeIntervalSince(now)
        if left <= 0 {
            // Long past, after the app was asleep with nothing playing.
            if left < -60 { return cancel() }
            return finish()
        }
        let ownEnd = mode == .recording
        set(text: left < 60 ? "<1m" : left < 3600 ? "\(Int((left / 60).rounded(.up)))m" : "\(Int(left / 3600))h \(Int(left / 60) % 60)m",
            warning: !ownEnd && isPlaying && left <= Self.warningLength)
        setVolume(ownEnd ? 1 : min(1, left / Self.fadeLength))
    }

    private func followGame(_ id: String, _ now: Date) {
        let scores = ScoreViewModel.shared
        if UIApplication.shared.applicationState == .background, now.timeIntervalSince(lastScoreCheck) > 60 {
            lastScoreCheck = now
            Task { await scores.refreshGame(id) }
        }
        guard now.timeIntervalSince(lastGameLook) >= 3 else { return }
        lastGameLook = now
        guard let game = scores.knownGame(id: id) else { return }
        if game.isLiveNow || game.status.type.state == "in" {
            endsAt = nil
        } else if endsAt == nil {
            // A couple of minutes for the handshakes, and because the score
            // feed can be ahead of the stream.
            endsAt = now.addingTimeInterval(180)
        }
    }

    private func finish() {
        MultiViewPlayerPool.shared.releaseAll()
        PlayerEngine.shared.stopEverything()
        ChannelViewModel.shared.miniPlayerChannel = nil
        NotificationCenter.default.post(name: .nebuloSleepTimerEnded, object: nil)
        UIApplication.shared.isIdleTimerDisabled = false
        // After the stop, so nothing is heard coming back up.
        cancel()
    }

    private func set(text: String, warning: Bool) {
        if shortText != text { shortText = text }
        if isWarning != warning { isWarning = warning }
    }

    private func setVolume(_ level: Double) {
        PlayerEngine.shared.sleepVolume = level
        MultiViewPlayerPool.shared.sleepVolume = level
    }

    // MARK: - What's on

    /// What "when this ends" would mean for a channel right now, or nil with
    /// nothing known about it.
    static func ending(for channel: StreamChannel) -> Ending? {
        let channels = ChannelViewModel.shared, scores = ScoreViewModel.shared
        let show = channels.getCurrentProgram(for: channel)
        let game = channels.launchedGameIDs[channel.id].flatMap { scores.liveGame(id: $0) }
            ?? scores.liveGame(for: channel, currentEPGTitle: show?.title)
        if let game { return .game(id: game.id, title: game.shortName) }
        guard let show, show.stop > Date() else { return nil }
        return .show(title: show.title, stop: show.stop)
    }
}
