import Foundation

/// Compares each look at a game with the last one and says what is worth an
/// alert. Holds no settings and touches nothing outside itself.
nonisolated struct ScoreWatch: Codable, Sendable {

    /// How a sport's scoring is worded, or that it isn't alerted at all.
    enum Scoring: Sendable {
        case goals
        case football
        case runs
        /// Basketball, which scores every twenty seconds, and the sports whose
        /// score isn't two numbers.
        case none
    }

    /// One game, as the scoreboard has it right now.
    struct Look: Sendable {
        var id: String
        var home: String
        var away: String
        var homeScore: Int?
        var awayScore: Int?
        /// "pre", "in" or "post".
        var state: String
        var start: Date
        /// Played to a result. A postponed game is "post" without being this.
        var completed: Bool
        /// The clock: "63'", "7:56 - 1st", "Final/OT".
        var detail: String
        /// Set for the sports where a result is a name rather than a score.
        var winner: String?
        var scoring: Scoring
    }

    enum Kind: Sendable { case scoring, final }

    struct Alert: Equatable, Sendable {
        var gameID: String
        var kind: Kind
        var title: String
        var body: String
        /// For someone who has hidden this game's score.
        var spoilerFreeBody: String
        /// Since the game was last looked at.
        var gap: TimeInterval
    }

    struct Seen: Codable, Sendable {
        var home: Int
        var away: Int
        var state: String
        var start: Date
        var finished: Bool
        var lowerSince: Date?
        var at: Date

        /// Being played, or starting within three hours. The outer limits are
        /// for a game the scoreboard forgot about.
        func isCurrent(_ now: Date) -> Bool {
            guard !finished else { return false }
            let untilStart = start.timeIntervalSince(now)
            switch state {
            case "in": return untilStart > -10 * 3600
            case "pre": return untilStart < 3 * 3600 && untilStart > -4 * 3600
            default: return false
            }
        }

        func isUnderWay(_ now: Date) -> Bool {
            isCurrent(now) && (state == "in" || start.timeIntervalSince(now) < 5 * 60)
        }
    }

    private(set) var seen: [String: Seen] = [:]

    func currentIDs(_ now: Date) -> Set<String> { Set(seen.filter { $0.value.isCurrent(now) }.keys) }
    func hasGameUnderWay(_ now: Date) -> Bool { seen.values.contains { $0.isUnderWay(now) } }

    /// Forgets games nobody follows any more, and ones long over.
    mutating func keep(_ ids: Set<String>, now: Date) {
        seen = seen.filter { ids.contains($0.key) || ($0.value.finished && now.timeIntervalSince($0.value.at) < 2 * 86400) }
    }

    mutating func take(_ look: Look, now: Date) -> Alert? {
        let home = look.homeScore ?? 0, away = look.awayScore ?? 0
        guard var known = seen[look.id] else {
            // The first look only says where things stand.
            seen[look.id] = Seen(home: home, away: away, state: look.state, start: look.start,
                                 finished: look.state == "post", lowerSince: nil, at: now)
            return nil
        }
        defer { seen[look.id] = known }
        let gap = now.timeIntervalSince(known.at)
        known.at = now
        known.start = look.start
        known.state = look.state

        if look.state == "post" {
            guard !known.finished else { return nil }
            known.finished = true
            known.home = home; known.away = away; known.lowerSince = nil
            guard look.completed else { return nil }
            return final(look, gap: gap)
        }
        guard look.state == "in", look.scoring != .none,
              look.homeScore != nil, look.awayScore != nil else { return nil }

        // Lower than before is either a goal taken back or an old copy of the
        // scoreboard. Only believed once it has stuck, or the same goal would
        // be announced again when the newer copy returned.
        if home < known.home || away < known.away {
            if let since = known.lowerSince {
                if now.timeIntervalSince(since) >= 45 { known.home = home; known.away = away; known.lowerSince = nil }
            } else {
                known.lowerSince = now
            }
            return nil
        }
        known.lowerSince = nil
        let homeUp = home - known.home, awayUp = away - known.away
        guard homeUp > 0 || awayUp > 0 else { return nil }
        known.home = home; known.away = away
        guard let title = Self.title(look, homeUp: homeUp, awayUp: awayUp, gap: gap) else { return nil }
        let detail = look.detail.isEmpty ? "" : " · \(look.detail)"
        return Alert(gameID: look.id, kind: .scoring, title: title, body: scoreLine(look) + detail,
                     spoilerFreeBody: "", gap: gap)
    }

    private static func title(_ look: Look, homeUp: Int, awayUp: Int, gap: TimeInterval) -> String? {
        // More than one thing happened, or it happened a while ago.
        guard homeUp == 0 || awayUp == 0, gap < 300 else { return String(localized: "Score update") }
        let team = homeUp > 0 ? look.home : look.away, points = max(homeUp, awayUp)
        switch look.scoring {
        case .goals: return points == 1 ? String(localized: "Goal: \(team)") : String(localized: "Score update")
        case .runs: return points > 1 ? String(localized: "\(team) score \(points) runs") : String(localized: "\(team) score")
        case .football:
            switch points {
            // The extra point, seconds after the touchdown was announced.
            case 1: return nil
            case 2: return String(localized: "2 points: \(team)")
            case 3: return String(localized: "Field goal: \(team)")
            case 6, 7, 8: return String(localized: "Touchdown: \(team)")
            default: return String(localized: "Score update")
            }
        case .none: return nil
        }
    }

    private func final(_ look: Look, gap: TimeInterval) -> Alert {
        let body: String
        if let winner = look.winner {
            body = String(localized: "\(winner) beat \(winner == look.home ? look.away : look.home)")
        } else if look.homeScore != nil, look.awayScore != nil {
            let plain = ["", "final", "ft", "full time"].contains(look.detail.lowercased())
            body = scoreLine(look) + (plain ? "" : " · \(look.detail)")
        } else {
            body = String(localized: "\(look.away) and \(look.home) has finished")
        }
        return Alert(gameID: look.id, kind: .final, title: look.scoring == .goals && look.detail.hasPrefix("FT") ? "Full time" : "Final",
                     body: body, spoilerFreeBody: String(localized: "\(look.away) and \(look.home) has finished. Tap to see the score."), gap: gap)
    }

    /// Whoever is ahead first.
    private func scoreLine(_ look: Look) -> String {
        let home = (look.home, look.homeScore ?? 0), away = (look.away, look.awayScore ?? 0)
        let (first, second) = away.1 > home.1 ? (away, home) : (home, away)
        return "\(first.0) \(first.1), \(second.0) \(second.1)"
    }
}
