import AppIntents
import SwiftUI
import WidgetKit

/// The Home Screen widget: the followed games and their scores.
struct MyGamesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "tv.onside.games", provider: MyGamesProvider()) { entry in
            MyGamesView(entry: entry)
        }
        .configurationDisplayName("My Games")
        .description("Scores and start times for the teams and games you follow.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryRectangular, .accessoryCircular, .accessoryInline])
        .contentMarginsDisabled()
    }
}

/// The button on the widget. Doing nothing is enough: iOS asks for a new
/// timeline after any button, and making one fetches the scores.
struct RefreshGamesIntent: AppIntent {
    static let title: LocalizedStringResource = "Update Scores"
    static let isDiscoverable = false
    func perform() async throws -> some IntentResult { .result() }
}

// MARK: - Timeline

struct MyGamesEntry: TimelineEntry {
    let date: Date
    var games: [WidgetGames.Game]
    /// When the scores were last known to be right.
    var updated: Date?
    var isFollowing = true
    var hasOpenedApp = true
}

struct MyGamesProvider: TimelineProvider {
    func placeholder(in context: Context) -> MyGamesEntry { Self.sample }

    func getSnapshot(in context: Context, completion: @escaping (MyGamesEntry) -> Void) {
        let saved = WidgetGames.load()
        let games = saved?.arranged(now: Date()) ?? []
        // The gallery shows an example until there is something real.
        completion(context.isPreview && games.isEmpty ? Self.sample : Self.entry(saved, at: saved?.at))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MyGamesEntry>) -> Void) {
        nonisolated(unsafe) let done = completion
        Task {
            guard let saved = WidgetGames.load() else {
                return done(Timeline(entries: [Self.entry(nil, at: nil)], policy: .after(Date().addingTimeInterval(3600))))
            }
            let (fresh, updated) = await Self.refreshed(saved)
            done(Timeline(entries: [Self.entry(fresh, at: updated)], policy: .after(Self.nextLook(fresh))))
        }
    }

    private static func entry(_ saved: WidgetGames?, at updated: Date?) -> MyGamesEntry {
        let now = Date()
        return MyGamesEntry(date: now, games: saved?.arranged(now: now) ?? [], updated: updated,
                            isFollowing: saved?.isFollowing ?? false, hasOpenedApp: saved != nil)
    }

    /// iOS allows a widget a limited number of these a day, so they're kept
    /// for when something is being played.
    static func nextLook(_ saved: WidgetGames, now: Date = Date()) -> Date {
        let shown = saved.arranged(now: now)
        if shown.contains(where: { $0.state == "in" || ($0.state == "pre" && $0.start <= now) }) { return now.addingTimeInterval(10 * 60) }
        let soonest = shown.filter { $0.state == "pre" }.map(\.start).min() ?? .distantFuture
        return min(soonest.addingTimeInterval(120), now.addingTimeInterval(2 * 3600))
    }

    // MARK: Scores

    private struct Reply: Decodable {
        struct Status: Decodable {
            struct Kind: Decodable { let state: String; let detail: String?; let shortDetail: String? }
            let type: Kind
        }
        struct Competitor: Decodable { let homeAway: String?; let score: String? }
        struct Competition: Decodable { let competitors: [Competitor]?; let status: Status? }
        let status: Status?
        let competitions: [Competition]?
    }

    /// Asks about the games that have started and aren't known to be over.
    static func refreshed(_ saved: WidgetGames) async -> (WidgetGames, Date) {
        let now = Date()
        // The app has only just written it.
        if now.timeIntervalSince(saved.at) < 20 { return (saved, saved.at) }
        let wanted = saved.arranged(now: now).filter { $0.state != "post" && $0.start <= now && $0.path != nil }.prefix(12)
        // Nothing being played: there is nothing to be out of date.
        guard !wanted.isEmpty else { return (saved, now) }

        var fresh = saved, answered = 0
        await withTaskGroup(of: WidgetGames.Game?.self) { group in
            for game in wanted { group.addTask { await Self.ask(about: game) } }
            for await game in group {
                guard let game, let index = fresh.games.firstIndex(where: { $0.id == game.id }) else { continue }
                fresh.games[index] = game
                answered += 1
            }
        }
        return (fresh, answered > 0 ? now : saved.at)
    }

    private static func ask(about game: WidgetGames.Game) async -> WidgetGames.Game? {
        guard let path = game.path, let url = URL(string: "https://site.api.espn.com/apis/site/v2/sports/\(path)/scoreboard/\(game.id)") else { return nil }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let reply = try? JSONDecoder().decode(Reply.self, from: data),
              let competition = reply.competitions?.first, let status = (reply.status ?? competition.status)?.type else { return nil }
        var new = game
        new.state = status.state
        new.detail = status.detail ?? status.shortDetail ?? game.detail
        for side in competition.competitors ?? [] {
            if side.homeAway == "home" { new.home?.score = side.score } else { new.away?.score = side.score }
        }
        return new
    }

    static let sample: MyGamesEntry = {
        func side(_ name: String, _ abbrev: String, _ color: String, _ score: String?) -> WidgetGames.Side {
            .init(name: name, abbrev: abbrev, logoFile: nil, colorHex: color, score: score)
        }
        func game(_ id: String, _ away: WidgetGames.Side, _ home: WidgetGames.Side, _ state: String, _ detail: String, _ start: TimeInterval) -> WidgetGames.Game {
            .init(id: id, path: nil, title: "", away: away, home: home, state: state, detail: detail,
                  start: Date().addingTimeInterval(start), isHidden: false, followedFor: id)
        }
        return MyGamesEntry(date: Date(), games: [
            game("1", side("Reds", "RED", "C8102E", "2"), side("Blues", "BLU", "0057B8", "1"), "in", "63'", -4000),
            game("2", side("Bears", "BEA", "C83803", nil), side("Hawks", "HAW", "4B8B3B", nil), "pre", "", 7200),
            game("3", side("Stars", "STA", "6F42C1", "98"), side("Kings", "KIN", "2A9D8F", "104"), "post", "Final", -9000)
        ], updated: Date())
    }()
}

// MARK: - Views

struct MyGamesView: View {
    let entry: MyGamesEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        content
            .containerBackground(for: .widget) {
                if family == .systemSmall, let game = entry.games.first { CardColors(game: game) }
                else if [.systemSmall, .systemMedium, .systemLarge].contains(family) { Color.black }
            }
    }

    @ViewBuilder private var content: some View {
        switch family {
        case .accessoryRectangular, .accessoryCircular, .accessoryInline:
            LockScreenGame(game: entry.games.first, family: family)
        default:
            if let first = entry.games.first {
                switch family {
                case .systemSmall: GameTile(game: first, entry: entry).widgetURL(first.link)
                case .systemMedium: medium(first)
                default: large(first)
                }
            } else {
                EmptyWidget(symbol: "sportscourt.fill", text: !entry.hasOpenedApp ? "Open Onside TV to load your games"
                            : entry.isFollowing ? "No games coming up" : "Add a favorite team in Onside TV")
            }
        }
    }

    @ViewBuilder private func medium(_ first: WidgetGames.Game) -> some View {
        if entry.games.count == 1 {
            GameHero(game: first, entry: entry).widgetURL(first.link)
        } else {
            GeometryReader { space in
                HStack(spacing: 0) {
                    Link(destination: first.link) {
                        GameTile(game: first, entry: entry).background { CardColors(game: first) }.clipped()
                    }
                    .buttonStyle(.plain)
                    .frame(width: space.size.width * 0.46)
                    VStack(spacing: 0) {
                        ForEach(entry.games.dropFirst().prefix(3)) { game in
                            Link(destination: game.link) { GameStack(game: game) }
                                .buttonStyle(.plain)
                                .frame(maxHeight: 46)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func large(_ first: WidgetGames.Game) -> some View {
        GeometryReader { space in
            VStack(spacing: 0) {
                Link(destination: first.link) { GameHero(game: first, entry: entry) }
                    .buttonStyle(.plain)
                    .frame(height: space.size.height * 0.38)
                VStack(spacing: 0) {
                    ForEach(entry.games.dropFirst().prefix(6)) { game in
                        Link(destination: game.link) { GameLine(game: game) }
                            .buttonStyle(.plain)
                            .frame(maxHeight: 42)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
        }
    }
}

/// The Lock Screen's shapes, which are drawn in one color.
struct LockScreenGame: View {
    let game: WidgetGames.Game?
    let family: WidgetFamily

    var body: some View {
        if let game {
            switch family {
            case .accessoryInline:
                Text(line(game))
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    if let away = game.away, let home = game.home {
                        VStack(spacing: 0) {
                            Text("\(away.abbrev) \(game.shownScore(away) ?? "")")
                            Text("\(home.abbrev) \(game.shownScore(home) ?? "")")
                            Text(game.state == "pre" ? game.start.formatted(.dateTime.weekday(.abbreviated)) : game.isLive ? "LIVE" : "FINAL")
                                .font(.system(size: 9, weight: .semibold)).opacity(0.7)
                        }
                        .font(.system(size: 12, weight: .bold).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .padding(5)
                    } else {
                        Image(systemName: game.field == "golf" ? "figure.golf" : "flag.checkered").font(.system(size: 20, weight: .semibold))
                    }
                }
                .widgetURL(game.link)
            default:
                VStack(alignment: .leading, spacing: 1) {
                    if let away = game.away, let home = game.home {
                        row(away, game)
                        row(home, game)
                    } else {
                        Text(game.title).font(.system(size: 15, weight: .bold)).lineLimit(2)
                    }
                    Text(game.statusText).font(.system(size: 13, weight: .medium)).opacity(0.75).lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .widgetURL(game.link)
            }
        } else {
            Text("No games").font(.system(size: 13, weight: .semibold)).minimumScaleFactor(0.6)
        }
    }

    private func row(_ side: WidgetGames.Side, _ game: WidgetGames.Game) -> some View {
        HStack {
            Text(side.name).lineLimit(1)
            Spacer(minLength: 6)
            if let score = game.shownScore(side) { Text(score).monospacedDigit() }
        }
        .font(.system(size: 16, weight: .bold))
    }

    private func line(_ game: WidgetGames.Game) -> String {
        guard let away = game.away, let home = game.home else { return "\(game.title) \(game.statusText)" }
        guard let a = game.shownScore(away), let h = game.shownScore(home) else { return "\(game.matchup) \(game.statusText)" }
        return "\(away.abbrev) \(a)–\(h) \(home.abbrev) \(game.statusText)"
    }
}
