import Foundation
import Combine
import UserNotifications

/// Puts every game of the chosen teams on the recording schedule.
///
/// A recording needs a channel, and the channel comes from the guide, which
/// only reaches a day or two ahead. So the games are looked at again and again
/// while the app is open, and each is scheduled once its channel is known.
@MainActor
final class AutoRecorder: ObservableObject {
    static let shared = AutoRecorder()

    struct Team: Codable, Identifiable, Hashable {
        /// As in the favorites, see `ScoreViewModel.teamKey`.
        let key: String
        var name: String
        var logo: String?
        var leagueLabel: String?
        var turnedOn: Date
        var id: String { key }
    }

    /// A coming game, for the list in the app.
    struct Upcoming: Identifiable, Equatable {
        enum Status: Equatable { case scheduled(String), waiting, noRoom, skipped }
        let id: String
        let title: String
        let date: Date
        let status: Status
    }

    static let teamsKey = "autoRecordTeams"
    static let keepKey = "autoRecordKeep"
    private static let skippedKey = "autoRecordSkipped"
    private static let alertPrefix = "autorec_"

    @Published private(set) var teams: [Team] = []
    @Published private(set) var upcoming: [Upcoming] = []

    private var defaults: UserDefaults { .standard }
    /// How many finished games to keep for each team.
    var keep: Int { (defaults.object(forKey: Self.keepKey) as? Int) ?? 3 }

    private var schedules: [String: (fetched: Date, games: [ESPNEvent])] = [:]
    private var fetching = false
    private var lastPass = Date.distantPast
    private var lastSearch = (at: Date.distantPast, games: Set<String>())
    private var plannedAlerts: [String: Date]?

    private init() { load() }

    private func load() {
        teams = defaults.data(forKey: Self.teamsKey).flatMap { try? JSONDecoder().decode([Team].self, from: $0) } ?? []
    }

    /// A backup was restored.
    func reload() { load(); changed() }

    // MARK: - Choosing teams

    /// Team sports only: a driver or a golfer has no channel of their own.
    static func canRecord(_ sport: SportType?) -> Bool {
        guard let sport else { return false }
        return ![.pinned, .f1, .golf, .tennis, .mma].contains(sport)
    }

    func isOn(_ key: String) -> Bool { teams.contains { $0.key == key } }

    func turnOn(_ team: ESPNTeam, sport: SportType, leagueLabel: String?) {
        let key = ScoreViewModel.teamKey(sport: sport, teamID: team.id)
        guard !isOn(key) else { return }
        teams.append(Team(key: key, name: team.displayName ?? team.shortDisplayName ?? "Team",
                          logo: team.logo, leagueLabel: leagueLabel, turnedOn: Date()))
        RecordingAlerts.requestPermission()
        save()
    }

    func turnOff(_ key: String) {
        teams.removeAll { $0.key == key }
        schedules[key] = nil
        // One under way carries on, as do the finished ones.
        for rec in RecordingManager.shared.recordings where rec.autoTeam == key && rec.status == .scheduled {
            RecordingManager.shared.deleteRecording(rec, byUser: false)
        }
        save()
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(teams), forKey: Self.teamsKey)
        changed()
    }

    private func changed() {
        lastPass = .distantPast
        lastSearch.at = .distantPast
        update()
    }

    // MARK: - Games the user said no to

    private var skipped: [String] { defaults.stringArray(forKey: Self.skippedKey) ?? [] }

    /// Deleted by hand: it must not come back a minute later.
    func skip(_ gameID: String) {
        defaults.set(Array((skipped.filter { $0 != gameID } + [gameID]).suffix(200)), forKey: Self.skippedKey)
        lastPass = .distantPast
    }

    func unskip(_ gameID: String) {
        defaults.set(skipped.filter { $0 != gameID }, forKey: Self.skippedKey)
        changed()
    }

    // MARK: - Scheduling

    /// Called whenever scores arrive, which is every few seconds with the app
    /// open.
    func update() {
        followGamesBeingRecorded()
        let now = Date()
        guard now.timeIntervalSince(lastPass) >= 20 else { return }
        lastPass = now
        guard !teams.isEmpty else {
            if !upcoming.isEmpty { upcoming = [] }
            setAlerts([:], titles: [:])
            return
        }
        fetchSchedulesIfNeeded()
        schedule(now)
    }

    private func schedule(_ now: Date) {
        let channels = ChannelViewModel.shared
        let manager = RecordingManager.shared
        let skipped = Set(self.skipped)
        var list: [Upcoming] = []
        var unresolved: [ESPNEvent] = []
        var alerts: [String: Date] = [:]
        var titles: [String: String] = [:]
        var handled = Set<String>()

        for team in teams {
            for game in games(for: team) where handled.insert(game.id).inserted {
                let start = game.gameDate
                let title = ChannelViewModel.recordingTitle(for: game)
                let existing = manager.recordings.first { $0.gameID == game.id }

                guard game.hasSetTime, game.status.type.state != "post" else {
                    // Called off, or its time taken back.
                    if let existing, existing.autoTeam != nil, existing.status == .scheduled {
                        manager.deleteRecording(existing, byUser: false)
                    }
                    continue
                }
                func show(_ status: Upcoming.Status) {
                    if start > now { list.append(Upcoming(id: game.id, title: title, date: start, status: status)) }
                }

                if let existing {
                    if existing.status == .scheduled, existing.autoTeam != nil {
                        manager.revise(existing, start: start, channel: channels.preResolvedCache[game.id])
                    }
                    if existing.status == .scheduled { show(.scheduled(manager.recordings.first { $0.id == existing.id }?.channelName ?? existing.channelName)) }
                    continue
                }
                if skipped.contains(game.id) { show(.skipped); continue }
                guard AutoRecordRules.isDue(start: start, state: game.status.type.state, turnedOn: team.turnedOn, now: now) else {
                    if start > now { show(.waiting); alerts[game.id] = start; titles[game.id] = title }
                    continue
                }
                guard let channel = channels.preResolvedCache[game.id] else {
                    unresolved.append(game)
                    show(.waiting); alerts[game.id] = start; titles[game.id] = title
                    continue
                }
                let end = start.addingTimeInterval(AutoRecordRules.plannedLength)
                // Set from the guide by hand, so it doesn't know its game.
                if manager.recordings.contains(where: {
                    ($0.status == .scheduled || $0.status == .recording) && $0.channelName == channel.name
                        && $0.startTime < start.addingTimeInterval(1800) && $0.endTime > start.addingTimeInterval(3600)
                }) { continue }
                guard AutoRecordRules.hasRoom(manager.recordings, account: channel.accountID, start: start, end: end,
                                              limit: channels.connectionLimit(for: channel)) else { show(.noRoom); continue }
                manager.scheduleRecording(channel: channel, startTime: start, endTime: end, programTitle: title,
                                          category: .sports, gameID: game.id, autoTeam: team.key)
                show(.scheduled(channel.name))
            }
        }
        findChannels(for: unresolved, now: now)
        setAlerts(alerts, titles: titles)
        let sorted = Array(list.sorted { ($0.date, $0.id) < ($1.date, $1.id) }.prefix(12))
        if sorted != upcoming { upcoming = sorted }
        // One may have come within reach of the twelve hours.
        manager.backgroundNeedChanged()
    }

    private func games(for team: Team) -> [ESPNEvent] {
        // The scoreboard's copy first: it's the newer word on when a game is,
        // and it names the broadcaster.
        var seen = Set<String>()
        let all = ScoreViewModel.shared.gamesForTeam(team.key) + (schedules[team.key]?.games ?? [])
        return all.filter { !$0.isFieldEvent && $0.gameDate.timeIntervalSinceNow < 14 * 86400 && seen.insert($0.id).inserted }
            .sorted { $0.gameDate < $1.gameDate }
    }

    /// The search goes through every channel, so it runs off the main thread
    /// and the answers are picked up by the next pass.
    private func findChannels(for games: [ESPNEvent], now: Date) {
        let channels = ChannelViewModel.shared
        guard !games.isEmpty, !channels.channels.isEmpty, !channels.epgData.isEmpty else { return }
        let ids = Set(games.map(\.id))
        guard ids != lastSearch.games || now.timeIntervalSince(lastSearch.at) >= 300 else { return }
        lastSearch = (now, ids)
        channels.preResolveGames(games)
    }

    private func fetchSchedulesIfNeeded() {
        guard !fetching else { return }
        let due = teams.filter { Date().timeIntervalSince(schedules[$0.key]?.fetched ?? .distantPast) >= 6 * 3600 }
        guard !due.isEmpty else { return }
        fetching = true
        Task {
            for team in due {
                let (sport, id) = ScoreViewModel.decodeTeamKey(team.key)
                let games = await TeamDetailService.fetchSchedule(sport: sport, leagueLabel: team.leagueLabel, teamID: id)
                // Nothing back is most likely no connection: try again in ten
                // minutes.
                let fetched = games.isEmpty ? Date().addingTimeInterval(-6 * 3600 + 600) : Date()
                let coming = games.filter { $0.gameDate.timeIntervalSinceNow > -6 * 3600 }
                schedules[team.key] = (fetched, games.isEmpty ? schedules[team.key]?.games ?? [] : coming)
            }
            fetching = false
            lastPass = .distantPast
            update()
        }
    }

    // MARK: - While one is recording

    /// Games run over, or finish early.
    private func followGamesBeingRecorded() {
        let manager = RecordingManager.shared
        for rec in manager.recordings where rec.status == .recording {
            guard let id = rec.gameID, let game = ScoreViewModel.shared.scoreboardGame(id: id) else { continue }
            let type = game.status.type
            if let end = AutoRecordRules.newEnd(for: rec, state: game.isLiveNow ? "in" : type.state,
                                                completed: (type.completed ?? false) && game.hasSetTime, now: Date()) {
                manager.setEnd(end, for: rec.id)
            }
        }
    }

    // MARK: - Asking for the app

    /// For games with no channel yet, which the closed app can't look for.
    /// Once one is scheduled the recording has reminders of its own.
    private func setAlerts(_ games: [String: Date], titles: [String: String]) {
        let soonest = Dictionary(uniqueKeysWithValues: games.filter { $0.value > Date() }
            .sorted { $0.value < $1.value }.prefix(8).map { ($0.key, $0.value) })
        guard soonest != plannedAlerts else { return }
        plannedAlerts = soonest
        Task {
            let center = UNUserNotificationCenter.current()
            let gone = await center.pendingNotificationRequests().map(\.identifier)
                .filter { $0.hasPrefix(Self.alertPrefix) && soonest[String($0.dropFirst(Self.alertPrefix.count))] == nil }
            center.removePendingNotificationRequests(withIdentifiers: gone)
            guard plannedAlerts == soonest else { return }
            for (id, date) in soonest {
                let delay = date.timeIntervalSinceNow - 300
                guard delay > 1 else { continue }
                let content = UNMutableNotificationContent()
                content.title = String(localized: "Open Onside TV to record")
                content.body = String(localized: "\(titles[id] ?? String(localized: "Your game")) starts in 5 minutes.")
                content.sound = .default
                content.interruptionLevel = .timeSensitive
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
                try? await center.add(UNNotificationRequest(identifier: Self.alertPrefix + id, content: content, trigger: trigger))
            }
        }
    }
}

extension ESPNEvent {
    /// Really going ahead, at a time that's known. One without a time yet
    /// carries midnight, or something like it.
    var hasSetTime: Bool {
        let detail = status.type.detail.lowercased()
        return gameDate != .distantFuture
            && !["tbd", "postpon", "cancel", "abandon", "suspend"].contains(where: detail.contains)
    }
}
