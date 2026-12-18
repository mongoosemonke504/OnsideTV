import Foundation
import UIKit
import UserNotifications

/// Notifications for the games of the teams the user follows: starting,
/// scores, and the result.
///
/// There is no server behind this app. A start is known days ahead, so those
/// are handed to iOS in advance and arrive with the app closed. A goal can
/// only be noticed by the app itself, so scores and results come while it is
/// running: open, playing in the background, recording, or kept awake by
/// `keepAwake`.
@MainActor
final class GameAlerts {
    static let shared = GameAlerts()

    static let startingKey = "alertGameStarting"
    static let scoringKey = "alertScoring"
    static let finalKey = "alertFinalScore"
    static let keepAwakeKey = "alertKeepAwake"
    private static let watchKey = "scoreWatch"
    private static let upcomingKey = "alertUpcomingGames"
    private static let startPrefix = "start_"
    /// How long before the start the alert comes.
    private static let startLead: TimeInterval = 600

    private var defaults: UserDefaults { .standard }
    private var wantsStarts: Bool { defaults.bool(forKey: Self.startingKey) }
    private var wantsScoring: Bool { defaults.bool(forKey: Self.scoringKey) }
    private var wantsFinals: Bool { defaults.bool(forKey: Self.finalKey) }
    private var wantsScores: Bool { wantsScoring || wantsFinals }

    private var watch = ScoreWatch()

    /// The game on screen in the player, as it last worked out. A stream runs
    /// half a minute or more behind the stadium, so an alert for the game
    /// being watched would give away every goal in it.
    var gameInPlayer: String?

    private init() {
        if let data = defaults.data(forKey: Self.watchKey), let saved = try? JSONDecoder().decode(ScoreWatch.self, from: data) {
            watch = saved
        }
        if let data = defaults.data(forKey: Self.upcomingKey), let saved = try? JSONDecoder().decode(Upcoming.self, from: data) {
            upcoming = saved
        }
    }

    // MARK: - What the rest of the app asks

    /// Games whose scores are wanted in the background.
    var currentGameIDs: Set<String> { wantsScores ? watch.currentIDs(Date()) : [] }
    var hasGameUnderWay: Bool { wantsScores && watch.hasGameUnderWay(Date()) }

    /// The user asked for the app to be kept running for these.
    var needsAppAwake: Bool { defaults.bool(forKey: Self.keepAwakeKey) && !currentGameIDs.isEmpty }

    /// A switch was flipped.
    func settingsChanged() {
        if wantsStarts || wantsScores { askPermission() }
        // Off and on again starts from the score as it is now.
        if !wantsScores { watch = ScoreWatch(); saveWatch() }
        plannedStarts = nil
        ScoreViewModel.shared.checkAlerts()
        RecordingManager.shared.backgroundNeedChanged()
    }

    func askPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    // MARK: - Scores

    /// Fresh scores for every game the user follows.
    func scoresArrived(_ followed: [(game: ESPNEvent, sport: SportType)], hidden: Set<String>, reminders: Set<String>) {
        planStarts(from: followed, reminders: reminders)
        guard wantsScores else { return }

        let now = Date()
        let isOpen = UIApplication.shared.applicationState == .active
        let needed = needsAppAwake
        watch.keep(Set(followed.map(\.game.id)), now: now)
        for (game, sport) in followed where !game.isFieldEvent {
            guard let alert = watch.take(Self.look(at: game, sport: sport), now: now) else { continue }
            guard alert.kind == .scoring ? wantsScoring : wantsFinals else { continue }
            // Catching up after being away: the score is already in front of
            // them. And a result from yesterday is no news.
            if isOpen && alert.gap > 120 { continue }
            if alert.gap > 12 * 3600 || isBeingWatched(alert.gameID) { continue }
            let isHidden = hidden.contains(alert.gameID)
            if isHidden && alert.kind == .scoring { continue }
            post(alert, body: isHidden ? alert.spoilerFreeBody : alert.body)
        }
        saveWatch()
        if needed != needsAppAwake { RecordingManager.shared.backgroundNeedChanged() }
    }

    private func post(_ alert: ScoreWatch.Alert, body: String) {
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = body
        content.sound = .default
        content.threadIdentifier = "game_\(alert.gameID)"
        content.userInfo = ["gameID": alert.gameID]
        // One per game: a new score takes the place of the last.
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "score_\(alert.gameID)", content: content, trigger: nil))
    }

    private func isBeingWatched(_ id: String) -> Bool {
        if PlayerEngine.shared.hasOpenStream, gameInPlayer == id { return true }
        let channels = ChannelViewModel.shared
        guard channels.multiViewModeActive else { return false }
        return channels.multiViewSlots.compactMap { $0 }.contains {
            ScoreViewModel.shared.liveGame(for: $0, currentEPGTitle: nil)?.id == id
        }
    }

    private func saveWatch() {
        if let data = try? JSONEncoder().encode(watch) { defaults.set(data, forKey: Self.watchKey) }
    }

    private static func name(_ side: ESPNCompetitor?) -> String {
        if let team = side?.team { return team.shortDisplayName ?? team.displayName ?? team.abbreviation ?? "?" }
        let surname = TennisFeed.searchName(side)
        return surname.isEmpty ? "?" : surname
    }

    private static func look(at game: ESPNEvent, sport: SportType) -> ScoreWatch.Look {
        let home = game.homeCompetitor, away = game.awayCompetitor
        let type = game.status.type
        let scoring: ScoreWatch.Scoring = switch sport {
        case .nfl, .cfb: .football
        case .nhl, .collegeHockey, .soccerLeagues, .domesticCups, .continental, .international: .goals
        case .mlb, .softball: .runs
        default: .none
        }
        // Tennis and MMA: no team, no single score, just who won.
        let byName = home?.team == nil
        let winner = byName ? [home, away].first { $0?.winner == true }.map { name($0) } : nil
        let calledOff = ["postpon", "cancel", "abandon", "suspend"].contains { type.detail.lowercased().contains($0) }
        return ScoreWatch.Look(id: game.id, home: name(home), away: name(away),
                               homeScore: byName ? nil : home?.score.flatMap(Int.init),
                               awayScore: byName ? nil : away?.score.flatMap(Int.init),
                               state: game.isLiveNow ? "in" : type.state, start: game.gameDate,
                               completed: (type.completed ?? true) && !calledOff,
                               detail: type.detail, winner: winner, scoring: scoring)
    }

    // MARK: - Starts

    private struct Start: Codable, Hashable {
        var id: String
        var title: String
        var date: Date
    }

    /// The teams' coming games from their own schedules, which reach weeks
    /// past the scoreboards.
    private struct Upcoming: Codable {
        var teams: Set<String>
        var fetched: Date
        var starts: [Start]
    }

    private var upcoming: Upcoming?
    private var fetching = false
    /// What iOS is holding, so an unchanged plan isn't handed over again.
    private var plannedStarts: [Start]?

    private static func start(of game: ESPNEvent) -> Start? {
        if game.isRaceEvent {
            guard let race = game.raceSessions.first(where: \.isRace), race.state == "pre", let date = race.date else { return nil }
            return Start(id: game.id, title: game.shortName, date: date)
        }
        guard !game.isFieldEvent, game.status.type.state == "pre", game.gameDate != .distantFuture else { return nil }
        // A day with no time yet carries midnight, or something like it.
        let detail = game.status.type.detail.lowercased()
        guard !["tbd", "postpon", "cancel"].contains(where: detail.contains) else { return nil }
        return Start(id: game.id, title: String(localized: "\(name(game.awayCompetitor)) vs \(name(game.homeCompetitor))"), date: game.gameDate)
    }

    private func planStarts(from followed: [(game: ESPNEvent, sport: SportType)], reminders: Set<String>) {
        guard wantsStarts else { return setStarts([]) }
        fetchSchedulesIfNeeded()
        var byID: [String: Start] = [:]
        let teams = ScoreViewModel.shared.favoriteTeamIDs
        if let upcoming, upcoming.teams == teams { for start in upcoming.starts { byID[start.id] = start } }
        // The scoreboard is the newer word: it moves a game, or calls it off.
        for (game, _) in followed { byID[game.id] = Self.start(of: game) }
        // One with the bell on has its own.
        for id in reminders { byID[id] = nil }

        let now = Date()
        // iOS keeps 64 for the whole app, and recordings need some of those.
        setStarts(byID.values
            // Right up to the start, not the alert: one dropped from the plan
            // is taken back from iOS, which may not have delivered it yet.
            .filter { $0.date > now }
            .sorted { ($0.date, $0.id) < ($1.date, $1.id) }
            .prefix(30).map { $0 })
    }

    private func setStarts(_ starts: [Start]) {
        guard starts != plannedStarts else { return }
        plannedStarts = starts
        Task {
            let center = UNUserNotificationCenter.current()
            let wanted = Set(starts.map { Self.startPrefix + $0.id })
            let gone = await center.pendingNotificationRequests().map(\.identifier)
                .filter { $0.hasPrefix(Self.startPrefix) && !wanted.contains($0) }
            center.removePendingNotificationRequests(withIdentifiers: gone)
            // A newer plan has taken over.
            guard plannedStarts == starts else { return }
            for start in starts {
                let delay = start.date.timeIntervalSinceNow - Self.startLead
                guard delay > 1 else { continue }
                let content = UNMutableNotificationContent()
                content.title = String(localized: "Starting in 10 minutes")
                content.body = String(localized: "\(start.title). Tap to watch.")
                content.sound = .default
                content.interruptionLevel = .timeSensitive
                content.threadIdentifier = "game_\(start.id)"
                content.userInfo = ["gameID": start.id]
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
                try? await center.add(UNNotificationRequest(identifier: Self.startPrefix + start.id, content: content, trigger: trigger))
            }
        }
    }

    private func fetchSchedulesIfNeeded() {
        let scores = ScoreViewModel.shared
        let teams = scores.favoriteTeamIDs
        guard !teams.isEmpty, !fetching else { return }
        if let upcoming, upcoming.teams == teams, Date().timeIntervalSince(upcoming.fetched) < 12 * 3600 { return }
        fetching = true
        // Drivers, golfers and tennis players have no schedule of their own;
        // theirs come off the scoreboards.
        let wanted = scores.resolvedFavoriteTeams().filter { team in
            guard let sport = team.sport else { return false }
            return ![.f1, .golf, .tennis, .mma].contains(sport)
        }
        Task {
            var starts = Set<Start>()
            var answered = wanted.isEmpty
            for team in wanted {
                let games = await TeamDetailService.fetchSchedule(sport: team.sport, leagueLabel: team.leagueLabel, teamID: team.team.id)
                if !games.isEmpty { answered = true }
                for game in games where game.gameDate > Date() && game.gameDate.timeIntervalSinceNow < 30 * 86400 {
                    if let start = Self.start(of: game) { starts.insert(start) }
                }
            }
            fetching = false
            // No connection: leave what there is, and try again next time.
            guard answered else { return }
            let fresh = Upcoming(teams: teams, fetched: Date(), starts: Array(starts))
            upcoming = fresh
            if let data = try? JSONEncoder().encode(fresh) { defaults.set(data, forKey: Self.upcomingKey) }
            scores.checkAlerts()
        }
    }
}
