import AppIntents
import SwiftUI
import WidgetKit

/// One favorite team, picked by holding the widget: the game it's playing or
/// plays next, and the ones after that.
struct MyTeamWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "tv.onside.team", intent: PickTeamIntent.self, provider: MyTeamProvider()) { entry in
            MyTeamView(entry: entry)
        }
        .configurationDisplayName("My Team")
        .description("One team's games, or just the games you follow. Hold the widget to choose.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

struct TeamChoice: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Team"
    static let defaultQuery = TeamQuery()
    let id: String
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct TeamQuery: EntityQuery {
    private var all: [TeamChoice] { 
        (WidgetGames.load()?.teams ?? []).map { TeamChoice(id: $0.id, name: $0.name) }
            + [TeamChoice(id: WidgetGames.picked, name: "Games I Follow")]
    }
    func entities(for identifiers: [String]) async throws -> [TeamChoice] { all.filter { identifiers.contains($0.id) } }
    func suggestedEntities() async throws -> [TeamChoice] { all }
    func defaultResult() async -> TeamChoice? { all.first }
}

struct PickTeamIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Pick a Team"
    static let description = IntentDescription("The team this widget follows.")
    @Parameter(title: "Team") var team: TeamChoice?
    init() {}
}

struct MyTeamProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> MyGamesEntry { MyGamesProvider.sample }

    func snapshot(for intent: PickTeamIntent, in context: Context) async -> MyGamesEntry {
        let saved = WidgetGames.load()
        let entry = Self.entry(saved, team: intent.team?.id, at: saved?.at)
        return context.isPreview && entry.games.isEmpty ? MyGamesProvider.sample : entry
    }

    func timeline(for intent: PickTeamIntent, in context: Context) async -> Timeline<MyGamesEntry> {
        guard var saved = WidgetGames.load() else {
            return Timeline(entries: [Self.entry(nil, team: nil, at: nil)], policy: .after(Date().addingTimeInterval(3600)))
        }
        if let team = intent.team?.id ?? saved.teams?.first?.id { saved.games = saved.games(of: team, now: Date()) }
        let (fresh, updated) = await MyGamesProvider.refreshed(saved)
        return Timeline(entries: [Self.entry(fresh, team: intent.team?.id, at: updated)], policy: .after(MyGamesProvider.nextLook(fresh)))
    }

    private static func entry(_ saved: WidgetGames?, team: String?, at updated: Date?) -> MyGamesEntry {
        let now = Date()
        let key = team ?? saved?.teams?.first?.id
        return MyGamesEntry(date: now, games: key.flatMap { saved?.games(of: $0, now: now) } ?? [], updated: updated,
                            isFollowing: key != nil, hasOpenedApp: saved != nil)
    }
}

struct MyTeamView: View {
    let entry: MyGamesEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            if let first = entry.games.first {
                switch family {
                case .systemSmall: GameTile(game: first, entry: entry).widgetURL(first.link)
                case .systemMedium: GameHero(game: first, entry: entry, footer: next).widgetURL(first.link)
                default: large(first)
                }
            } else {
                EmptyWidget(symbol: "sportscourt.fill", text: !entry.hasOpenedApp ? "Open Onside TV to load your games"
                            : entry.isFollowing ? "No games coming up" : "Add a favorite team in Onside TV")
            }
        }
        .containerBackground(for: .widget) {
            if family == .systemSmall, let game = entry.games.first { CardColors(game: game) } else { Color.black }
        }
    }

    private var next: String? {
        entry.games.dropFirst().first { $0.state == "pre" }.map { "Next: \($0.matchup), \($0.statusText)" }
    }

    private func large(_ first: WidgetGames.Game) -> some View {
        GeometryReader { space in
            VStack(alignment: .leading, spacing: 0) {
                Link(destination: first.link) { GameHero(game: first, entry: entry) }
                    .buttonStyle(.plain)
                    .frame(height: space.size.height * 0.44)
                VStack(alignment: .leading, spacing: 0) {
                    Text(entry.games.count > 1 ? "Coming Up" : "Nothing else scheduled yet")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.bottom, 4)
                    ForEach(entry.games.dropFirst().prefix(4)) { game in
                        Link(destination: game.link) { GameLine(game: game) }
                            .buttonStyle(.plain)
                            .frame(maxHeight: 40)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
    }
}
