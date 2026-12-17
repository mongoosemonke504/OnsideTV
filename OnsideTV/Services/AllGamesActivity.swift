import Foundation
import ActivityKit
import UIKit

/// One Lock Screen card for every followed game at once, when the "All My
/// Games" switch is on.
///
/// A game is on it while it is being played, from three hours before it
/// starts, and for fifteen minutes after it ends, four at most, the ones being
/// played first. An app can only put a card up while it is open, so the card
/// goes up as the app is left if a followed game is that close, and fills in
/// as they start. It ends once nothing is left on it.
@MainActor
final class AllGamesActivity {
    static let shared = AllGamesActivity()
    nonisolated static let switchKey = "allMyGamesActivity"

    static let lead: TimeInterval = 3 * 3600
    static let afterFinal: TimeInterval = 15 * 60
    static let most = 4

    var isOn: Bool { UserDefaults.standard.bool(forKey: Self.switchKey) }

    private var activity: Activity<AllGamesAttributes>?
    private var finishedAt: [String: Date] = [:]
    private var logos: [String: (away: String?, home: String?)] = [:]
    private var staging: Set<String> = []
    private var rows: [AllGamesAttributes.Row] = []
    private var sent: AllGamesAttributes.ContentState?
    private var sentAt = Date.distantPast
    /// What was on the card when it was swiped away: it stays away until
    /// another game turns up.
    private var dismissedIDs: Set<String> = []

    private init() {
        activity = Activity<AllGamesAttributes>.activities.first
        if let activity {
            rows = activity.content.state.games
            watch(activity)
        }
    }

    var isRunning: Bool { activity != nil }

    /// Games worth keeping the scores fresh for.
    var currentGameIDs: Set<String> {
        guard isRunning else { return [] }
        return Set(rows.filter { !$0.isFinal }.map(\.id))
    }

    var hasGameUnderWay: Bool {
        isRunning && rows.contains { $0.isLive || ($0.state == "pre" && $0.start.timeIntervalSinceNow < 5 * 60) }
    }

    // MARK: - Choosing the games

    /// The rows the card should show, from the followed games.
    nonisolated static func pick(_ games: [ESPNEvent], now: Date, finishedAt: [String: Date],
                                 hidden: (String) -> Bool) -> [AllGamesAttributes.Row] {
        func order(_ row: AllGamesAttributes.Row) -> Int { row.isLive ? 0 : row.state == "pre" ? 1 : 2 }
        let rows = games.compactMap { game -> AllGamesAttributes.Row? in
            let state = game.isLiveNow ? "in" : game.status.type.state
            switch state {
            case "in": break
            case "pre": guard game.gameDate.timeIntervalSince(now) < lead else { return nil }
            case "post":
                guard let ended = finishedAt[game.id], now.timeIntervalSince(ended) < afterFinal else { return nil }
            default: return nil
            }
            return row(for: game, state: state, hidden: hidden(game.id))
        }
        return Array(rows.sorted {
            order($0) != order($1) ? order($0) < order($1) : $0.start < $1.start
        }.prefix(most))
    }

    nonisolated static func row(for game: ESPNEvent, state: String, hidden: Bool) -> AllGamesAttributes.Row {
        let home = game.homeCompetitor, away = game.awayCompetitor
        func short(_ side: ESPNCompetitor?, _ fallback: String) -> String {
            if let a = side?.team?.abbreviation, !a.isEmpty { return a }
            if let s = side?.team?.shortDisplayName, !s.isEmpty { return String(s.prefix(3)).uppercased() }
            if let n = side?.athlete?.shortName ?? side?.athlete?.displayName {
                return n.split(separator: " ").last.map(String.init) ?? n
            }
            return fallback
        }
        let field = game.isFieldEvent
        let status: String = {
            if state == "pre" { return "" }
            if state == "post" { return "Final" }
            return game.status.type.detail
        }()
        return AllGamesAttributes.Row(
            id: game.id,
            away: field ? game.shortName : short(away, "AWAY"),
            home: field ? "" : short(home, "HOME"),
            awayScore: hidden || field ? "" : (away?.score ?? "0"),
            homeScore: hidden || field ? "" : (home?.score ?? "0"),
            status: status, state: state, start: game.gameDate,
            awayLogo: nil, homeLogo: nil,
            awayColor: away?.team?.color, homeColor: home?.team?.color,
            isHidden: hidden && state != "pre", isField: field)
    }

    // MARK: - Keeping it up

    /// Fresh scores for the followed games.
    func update(_ followed: [ESPNEvent]) {
        guard isOn else {
            if activity != nil { end() }
            return
        }
        let now = Date()
        for game in followed where game.status.type.state == "post" && !game.isLiveNow && finishedAt[game.id] == nil {
            finishedAt[game.id] = now
        }
        var picked = Self.pick(followed, now: now, finishedAt: finishedAt, hidden: HiddenScores.shared.hides)
        for index in picked.indices {
            let id = picked[index].id
            if let staged = logos[id] {
                picked[index].awayLogo = staged.away
                picked[index].homeLogo = staged.home
            } else if let game = followed.first(where: { $0.id == id }) {
                stageLogos(for: game)
            }
        }
        rows = picked
        if picked.isEmpty { dismissedIDs = []; if activity != nil { end() }; return }
        if activity == nil {
            if Set(picked.map(\.id)).isSubset(of: dismissedIDs) { return }
            start()
        } else {
            push()
        }
    }

    /// The switch was turned on or off.
    func switchChanged() {
        if isOn {
            dismissedIDs = []
            ScoreViewModel.shared.checkAlerts()
        } else {
            end()
        }
    }

    /// The app is about to go to the background: the last moment a card can
    /// be put up.
    func appLeaving() {
        guard isOn, activity == nil, !rows.isEmpty, !Set(rows.map(\.id)).isSubset(of: dismissedIDs) else { return }
        start()
    }

    private func start() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled,
              UIApplication.shared.applicationState != .background else { return }
        let state = AllGamesAttributes.ContentState(games: rows)
        do {
            let new = try Activity.request(attributes: AllGamesAttributes(),
                                           content: .init(state: state, staleDate: staleDate))
            activity = new
            sent = state
            sentAt = Date()
            dismissedIDs = []
            watch(new)
            changed()
        } catch {
            print("⚠️ [AllGamesActivity] Could not start: \(error)")
        }
    }

    private var staleDate: Date? {
        rows.contains(where: \.isLive) ? Date().addingTimeInterval(90) : nil
    }

    private func push() {
        guard let activity else { return }
        let state = AllGamesAttributes.ContentState(games: rows)
        let inBackground = UIApplication.shared.applicationState == .background
        if !inBackground, state == sent, Date().timeIntervalSince(sentAt) < 50 { return }
        sent = state
        sentAt = Date()
        let stale = staleDate
        var assertion = UIBackgroundTaskIdentifier.invalid
        if inBackground {
            assertion = UIApplication.shared.beginBackgroundTask(withName: "AllGamesUpdate") {
                MainActor.assumeIsolated {
                    UIApplication.shared.endBackgroundTask(assertion)
                    assertion = .invalid
                }
            }
        }
        Task {
            await activity.update(.init(state: state, staleDate: stale))
            if assertion != .invalid { UIApplication.shared.endBackgroundTask(assertion) }
        }
    }

    func end() {
        guard let activity else { return }
        self.activity = nil
        sent = nil
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
        changed()
    }

    private func watch(_ activity: Activity<AllGamesAttributes>) {
        Task { [weak self] in
            for await state in activity.activityStateUpdates where state == .dismissed || state == .ended {
                guard let self, self.activity?.id == activity.id else { break }
                // Swiped away: stays away for these games.
                if state == .dismissed { self.dismissedIDs = Set(self.rows.map(\.id)) }
                self.activity = nil
                self.sent = nil
                self.changed()
                break
            }
        }
    }

    private func stageLogos(for game: ESPNEvent) {
        guard !staging.contains(game.id) else { return }
        staging.insert(game.id)
        let home = game.homeCompetitor, away = game.awayCompetitor
        let homeURL = home?.team?.logo ?? home?.athlete?.flag?.href
        let awayURL = away?.team?.logo ?? away?.athlete?.flag?.href
        let id = game.id
        Task {
            let a = await GameActivityManager.stageLogo(urlString: awayURL, key: "all-away-\(id)")
            let h = await GameActivityManager.stageLogo(urlString: homeURL, key: "all-home-\(id)")
            self.logos[id] = (a, h)
            self.staging.remove(id)
            if let index = self.rows.firstIndex(where: { $0.id == id }) {
                self.rows[index].awayLogo = a
                self.rows[index].homeLogo = h
                self.push()
            }
        }
    }

    /// The app is kept awake and the scores fresh for what is on the card.
    private func changed() {
        LiveScoreKeepAlive.shared.askIfNeeded()
        LiveScoreKeepAlive.shared.stopIfIdle()
        RecordingManager.shared.backgroundNeedChanged()
    }
}
