import Foundation

/// What the app leaves for the Home Screen widget: the followed games, as of
/// the last time it looked. The widget updates the scores itself from there.
///
/// The app and the widget each have a copy of this file. Keep them the same.
nonisolated struct WidgetGames: Codable, Equatable, Sendable {
    struct Side: Codable, Equatable, Sendable {
        var name: String
        var abbrev: String
        /// In the shared Logos folder.
        var logoFile: String?
        var colorHex: String?
        var score: String?
    }

    /// One line of a tournament's or a race's board.
    struct Row: Codable, Equatable, Sendable {
        var position: String
        var name: String
        var score: String
    }

    struct Team: Codable, Equatable, Identifiable, Sendable {
        /// As in the favorites.
        var id: String
        var name: String
        var logoFile: String?
        /// "soccer/eng.1": where ESPN keeps its league table.
        var standingsPath: String?
        var colorHex: String?
    }

    struct Game: Codable, Equatable, Identifiable, Sendable {
        var id: String
        /// "football/nfl", to ask ESPN about this one game. Nil when it can't
        /// be asked about by itself, such as a tennis match.
        var path: String?
        /// For a race weekend or a tournament, which has no two sides.
        var title: String
        var away: Side?
        var home: Side?
        /// "pre", "in" or "post".
        var state: String
        var detail: String
        var start: Date
        var isHidden: Bool
        /// The favorite it's here for, or its own id when followed by itself.
        var followedFor: String
        /// The favorite teams playing in it.
        var teams: [String]?
        /// Followed by itself: pinned, with the bell on, or with a Live
        /// Activity. These come before a favorite team's.
        var isPicked: Bool?
        /// The network it's on.
        var network: String?
        /// "racing" or "golf", with the top of the board once there is one.
        var field: String?
        var board: [Row]?

        var isCalledOff: Bool {
            let text = detail.lowercased()
            return ["postpon", "cancel", "abandon"].contains(where: text.contains)
        }
    }

    var games: [Game] = []
    var at: Date = .distantPast
    /// Whether there is anything being followed at all.
    var isFollowing = false
    /// The favorite teams, to pick one from.
    var teams: [Team]?

    // MARK: - The shared file

    private static var url: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GameActivityAttributes.appGroupID)?
            .appendingPathComponent("widget-games.json")
    }

    static func load() -> WidgetGames? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WidgetGames.self, from: data)
    }

    func save() {
        guard let url = Self.url, let data = try? JSONEncoder().encode(self) else { return }
        // Readable with the phone locked, which is when a widget often updates.
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    // MARK: - What to show

    /// Games on now, then today's, then results, then what's next, with the
    /// ones followed by themselves first in each. Only one coming game for
    /// each team besides those, or a busy team would fill the widget.
    func arranged(now: Date) -> [Game] {
        func rank(_ game: Game) -> Int? {
            let untilStart = game.start.timeIntervalSince(now)
            switch game.state {
            case "in": return untilStart > -12 * 3600 ? 0 : nil
            case "post": return untilStart > -18 * 3600 ? 2 : nil
            default:
                guard untilStart > -6 * 3600, !game.isCalledOff else { return nil }
                return untilStart < 18 * 3600 ? 1 : 3
            }
        }
        var next: [String: Game] = [:]
        for game in games where game.state == "pre" && rank(game) != nil {
            if let known = next[game.followedFor], (known.start, known.id) <= (game.start, game.id) { continue }
            next[game.followedFor] = game
        }
        return games.compactMap { game in rank(game).map { ($0, game) } }
            .sorted { a, b in
                if a.0 != b.0 { return a.0 < b.0 }
                if (a.1.isPicked == true) != (b.1.isPicked == true) { return a.1.isPicked == true }
                if a.1.start != b.1.start { return a.0 == 2 ? a.1.start > b.1.start : a.1.start < b.1.start }
                return a.1.id < b.1.id
            }
            .map(\.1)
            .filter { $0.state != "pre" || $0.isPicked == true || next[$0.followedFor]?.id == $0.id }
    }

    /// Stands for the games followed by themselves, where a team would go.
    static let picked = "picked"

    /// One team's games: the one on now or just over, then those to come.
    func games(of team: String, now: Date) -> [Game] {
        func rank(_ game: Game) -> Int? {
            let untilStart = game.start.timeIntervalSince(now)
            switch game.state {
            case "in": return untilStart > -12 * 3600 ? 0 : nil
            case "post": return untilStart > -12 * 3600 ? 1 : nil
            default: return untilStart > -6 * 3600 && !game.isCalledOff ? 2 : nil
            }
        }
        return games.filter { team == Self.picked ? $0.isPicked == true : $0.teams?.contains(team) == true || $0.followedFor == team }
            .compactMap { game in rank(game).map { ($0, game) } }
            .sorted { ($0.0, $0.1.start, $0.1.id) < ($1.0, $1.1.start, $1.1.id) }
            .map(\.1)
    }
}

/// The favorite channels and what's on them, for the Channels widget.
nonisolated struct WidgetChannels: Codable, Equatable, Sendable {
    struct Show: Codable, Equatable, Sendable {
        var title: String
        var start: Date
        var stop: Date
    }

    struct Channel: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        var name: String
        var logoFile: String?
        /// The color its logo sits on in the app.
        var toneHex: String?
        var shows: [Show]

        func show(at date: Date) -> Show? { shows.first { $0.start <= date && date < $0.stop } }
    }

    var channels: [Channel] = []

    private static var url: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GameActivityAttributes.appGroupID)?
            .appendingPathComponent("widget-channels.json")
    }

    static func load() -> WidgetChannels? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WidgetChannels.self, from: data)
    }

    func save() {
        guard let url = Self.url, let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
