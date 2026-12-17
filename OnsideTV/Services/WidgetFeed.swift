import CryptoKit
import Foundation
import UIKit
import WidgetKit

/// Keeps the Home Screen widget supplied with the followed games.
@MainActor
final class WidgetFeed {
    static let shared = WidgetFeed()

    private var saved = WidgetGames.load() ?? WidgetGames()
    private var needsReload = false
    private var lastReload = Date.distantPast

    /// The favorite teams' coming games, which reach past the scoreboards.
    private var schedules: [String: [ESPNEvent]] = [:]
    private var schedulesFor: (teams: Set<String>, at: Date) = ([], .distantPast)
    private var fetching = false

    private var channels = WidgetChannels.load() ?? WidgetChannels()
    private var channelsAt = Date.distantPast

    private var staging: Set<String> = []
    private var ready: Set<String> = []

    private init() {
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                WidgetFeed.shared.updateChannels(atOnce: true)
                WidgetFeed.shared.reloadIfNeeded(atOnce: true)
            }
        }
    }

    /// A game from a team's schedule, for one tapped before any scoreboard
    /// lists it.
    func scheduledGame(id: String) -> (game: ESPNEvent, sport: SportType)? {
        if let hit = remembered[id] { return hit }
        for (key, games) in schedules {
            if let game = games.first(where: { $0.id == id }), let sport = ScoreViewModel.decodeTeamKey(key).sport { return (game, sport) }
        }
        return nil
    }

    /// Games given a reminder, which can be further ahead than the scoreboards.
    private var remembered: [String: (game: ESPNEvent, sport: SportType)] = [:]

    func remember(_ game: ESPNEvent, sport: SportType) { remembered[game.id] = (game, sport) }

    func update(_ followed: [(game: ESPNEvent, sport: SportType)]) {
        fetchSchedulesIfNeeded()
        updateChannels(atOnce: false)
        let scores = ScoreViewModel.shared
        let favorites = scores.favoriteTeamIDs
        let picked = scores.pickedGameIDs
        var games: [WidgetGames.Game] = []
        var seen = Set<String>()

        for (game, sport) in followed where seen.insert(game.id).inserted {
            games.append(entry(game, sport: sport, path: scores.espnPath(for: game, sport: sport), favorites: favorites))
        }
        for (id, hit) in remembered where picked.contains(id) && seen.insert(id).inserted {
            games.append(entry(hit.game, sport: hit.sport, path: scores.espnPath(for: hit.game, sport: hit.sport), favorites: favorites))
        }
        if schedulesFor.teams == favorites, !schedules.isEmpty {
            for (key, coming) in schedules {
                guard let sport = ScoreViewModel.decodeTeamKey(key).sport else { continue }
                for game in coming.filter({ $0.gameDate > Date() && $0.hasSetTime }).prefix(6) where seen.insert(game.id).inserted {
                    var new = entry(game, sport: sport, path: scores.espnPath(for: game, sport: sport), favorites: favorites)
                    new.followedFor = key
                    new.teams = Array(Set((new.teams ?? []) + [key])).sorted()
                    games.append(new)
                }
            }
        } else {
            // Just launched: what was known last time still stands.
            for old in saved.games where old.state == "pre" && old.start > Date() && favorites.contains(old.followedFor) && seen.insert(old.id).inserted {
                var kept = old
                kept.isHidden = HiddenScores.shared.hides(old.id)
                games.append(kept)
            }
        }

        // Followed in an earlier run and not on any scoreboard yet.
        for old in saved.games where old.isPicked == true && picked.contains(old.id) && old.state == "pre" && old.start > Date() && seen.insert(old.id).inserted {
            var kept = old
            kept.isHidden = HiddenScores.shared.hides(old.id)
            games.append(kept)
        }
        for index in games.indices { games[index].isPicked = picked.contains(games[index].id) }

        games.sort { ($0.start, $0.id) < ($1.start, $1.id) }
        var teams = scores.resolvedFavoriteTeams().map { hit in
            WidgetGames.Team(id: ScoreViewModel.teamKey(sport: hit.sport, teamID: hit.team.id),
                             name: hit.team.displayName ?? hit.team.shortDisplayName ?? hit.team.abbreviation ?? "Team",
                             logoFile: logo(hit.team.logo),
                             standingsPath: TeamDetailService.apiPath(sport: hit.sport, leagueLabel: hit.leagueLabel),
                             colorHex: hit.team.color)
        }
        // Their names aren't known until the teams have loaded.
        if teams.isEmpty, !favorites.isEmpty { teams = saved.teams ?? [] }
        var new = WidgetGames(games: games, at: Date(), isFollowing: !favorites.isEmpty || !followed.isEmpty, teams: teams)
        let isSame = new.games == saved.games && new.isFollowing == saved.isFollowing && new.teams == saved.teams
        if !isSame || Date().timeIntervalSince(saved.at) > 60 {
            if isSame { new.games = saved.games }
            saved = new
            new.save()
        }
        if !isSame { needsReload = true }
        reloadIfNeeded(atOnce: false)
    }

    /// Nobody sees the Home Screen while the app is open, so then it waits for
    /// the app to be left.
    private func reloadIfNeeded(atOnce: Bool) {
        guard needsReload, atOnce || (UIApplication.shared.applicationState == .background && Date().timeIntervalSince(lastReload) >= 30) else { return }
        needsReload = false
        lastReload = Date()
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func entry(_ game: ESPNEvent, sport: SportType, path: String?, favorites: Set<String>) -> WidgetGames.Game {
        let isField = game.isFieldEvent || game.isRaceEvent
        let session = game.isRaceEvent ? game.currentRaceSession : nil
        func side(_ c: ESPNCompetitor?) -> WidgetGames.Side? {
            guard !isField, let c else { return nil }
            let surname = TennisFeed.searchName(c)
            let name = c.team?.shortDisplayName ?? c.team?.displayName ?? (surname.isEmpty ? "TBD" : surname)
            let file = logo(c.team?.logo ?? c.athlete?.flag?.href)
            return .init(name: name, abbrev: c.team?.abbreviation ?? name, logoFile: file,
                         colorHex: field(c.team?.color, behind: file), score: c.score)
        }
        let keys = (game.allCompetitions.first?.competitors ?? []).compactMap { c -> String? in
            guard let id = c.team?.id ?? c.athlete?.id ?? c.rawID else { return nil }
            let key = ScoreViewModel.teamKey(sport: sport, teamID: id)
            return favorites.contains(key) ? key : nil
        }
        let isHidden = HiddenScores.shared.hides(game.id)
        let board = isField && !isHidden && (game.isLiveNow || game.status.type.state != "pre")
            ? GameActivityManager.leaderboardEntries(for: game, limit: 3)?.map { WidgetGames.Row(position: $0.position, name: $0.name, score: $0.score) } : nil
        return .init(id: game.id, path: isField ? nil : path, title: game.shortName, away: side(game.awayCompetitor), home: side(game.homeCompetitor),
                     state: game.isLiveNow ? "in" : session?.state ?? game.status.type.state,
                     detail: session.map { "\(ScoreRow.sessionName($0.label)) · \($0.detail)" } ?? game.status.type.detail,
                     start: session?.date ?? game.gameDate, isHidden: isHidden, followedFor: keys.first ?? game.id,
                     teams: keys, network: game.broadcastName, field: isField ? (game.isRaceEvent ? "racing" : "golf") : nil, board: board)
    }

    // MARK: - Logos

    /// The file a logo is kept in, once it's there.
    private func logo(_ address: String?) -> String? {
        guard let address, !address.isEmpty else { return nil }
        let key = "w-" + SHA256.hash(data: Data(address.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
        let file = key + ".png"
        if ready.contains(file) { return file }
        if let url = GameActivityAttributes.logoURL(filename: file), FileManager.default.fileExists(atPath: url.path) {
            ready.insert(file)
            return file
        }
        if staging.insert(file).inserted {
            Task {
                let stored = await GameActivityManager.stageLogo(urlString: address, key: key)
                if stored != nil { ready.insert(file); ScoreViewModel.shared.updateWidget() }
                // Not got: free to be tried again in a while.
                try? await Task.sleep(for: .seconds(120))
                staging.remove(file)
            }
        }
        return nil
    }

    /// What a logo looks like, read once from the stored copy.
    private var samples: [String: BrandSample] = [:]

    private func sample(_ file: String?) -> BrandSample? {
        guard let file else { return nil }
        if let known = samples[file] { return known }
        guard let url = GameActivityAttributes.logoURL(filename: file), let image = UIImage(contentsOfFile: url.path),
              let new = image.brandSample() else { return nil }
        samples[file] = new
        return new
    }

    /// The club's color, moved away from its own logo's when one would be
    /// lost on the other. As on the app's game cards.
    private func field(_ hex: String?, behind file: String?) -> String? {
        guard let brand = LogoGlow.rgb(hex: hex), let sample = sample(file) else { return hex }
        let mean = LogoGlow.LogoMean(r: sample.mean.r, g: sample.mean.g, b: sample.mean.b, lum: sample.meanLuminance)
        return LogoGlow.blends(mean, on: brand) ? Self.hex(LogoGlow.adjustedField(brand, forMean: mean)) : hex
    }

    private static func hex(_ color: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: nil)
        func byte(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "%02X%02X%02X", byte(r), byte(g), byte(b))
    }

    // MARK: - Channels

    /// Favorites first, then the ones watched lately. Only names, logos and
    /// programmes: the stream addresses stay in the app.
    private func updateChannels(atOnce: Bool) {
        let model = ChannelViewModel.shared
        guard atOnce || Date().timeIntervalSince(channelsAt) > 120, !model.channels.isEmpty else { return }
        channelsAt = Date()
        var picked = Array(model.orderedFavoriteChannels().filter { !model.hiddenIDs.contains($0.id) }.prefix(8))
        if picked.count < 8 {
            let recent = Set(model.recentIDs)
            let byID = Dictionary(model.channels.lazy.filter { recent.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for id in model.recentIDs where picked.count < 8 && !model.hiddenIDs.contains(id) && !picked.contains(where: { $0.id == id }) {
                if let channel = byID[id] { picked.append(channel) }
            }
        }
        let now = Date()
        let list = picked.map { channel -> WidgetChannels.Channel in
            var shows: [WidgetChannels.Show] = []
            var moment = now
            while shows.count < 10, let show = model.program(for: channel, at: moment), show.stop > moment {
                shows.append(.init(title: show.title, start: show.start, stop: show.stop))
                moment = show.stop
            }
            let file = logo(channel.icon)
            return .init(id: channel.id, name: channel.name, logoFile: file, toneHex: sample(file).map { Self.hex($0.tone) }, shows: shows)
        }
        guard list != channels.channels else { return }
        channels.channels = list
        channels.save()
        needsReload = true
    }

    // MARK: - Schedules

    private func fetchSchedulesIfNeeded() {
        let scores = ScoreViewModel.shared
        let teams = scores.favoriteTeamIDs
        guard !fetching, !teams.isEmpty else { return }
        if schedulesFor.teams == teams, Date().timeIntervalSince(schedulesFor.at) < 12 * 3600 { return }
        fetching = true
        Task {
            defer { fetching = false }
            // Nothing to fetch for until there's a widget.
            guard let placed = try? await WidgetCenter.shared.currentConfigurations(), !placed.isEmpty else {
                try? await Task.sleep(for: .seconds(60))
                return
            }
            var found: [String: [ESPNEvent]] = [:]
            for team in scores.resolvedFavoriteTeams() where AutoRecorder.canRecord(team.sport) {
                let key = ScoreViewModel.teamKey(sport: team.sport, teamID: team.team.id)
                let games = await TeamDetailService.fetchSchedule(sport: team.sport, leagueLabel: team.leagueLabel, teamID: team.team.id)
                found[key] = games.filter { $0.gameDate > Date() }
            }
            // With nothing back there's likely no connection: ten minutes.
            let gotAny = found.values.contains { !$0.isEmpty }
            if gotAny || schedulesFor.teams != teams { schedules = found }
            schedulesFor = (teams, gotAny ? Date() : Date().addingTimeInterval(-12 * 3600 + 600))
            scores.updateWidget()
        }
    }
}
