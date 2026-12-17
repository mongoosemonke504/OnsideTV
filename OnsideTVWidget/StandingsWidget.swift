import AppIntents
import SwiftUI
import WidgetKit

/// A favorite team's league table: its place in it, or the part of the table
/// around it. Hold the widget to pick the team.
struct StandingsWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "tv.onside.standings", intent: PickStandingsTeamIntent.self, provider: StandingsProvider()) { entry in
            StandingsView(entry: entry)
        }
        .configurationDisplayName("Standings")
        .description("Your team's place in its league. Hold the widget to choose the team.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryRectangular, .accessoryInline])
        .contentMarginsDisabled()
    }
}

// MARK: - Picking the team

struct StandingsTeamQuery: EntityQuery {
    private var all: [TeamChoice] {
        (WidgetGames.load()?.teams ?? []).filter { $0.standingsPath != nil }.map { TeamChoice(id: $0.id, name: $0.name) }
    }
    func entities(for identifiers: [String]) async throws -> [TeamChoice] { all.filter { identifiers.contains($0.id) } }
    func suggestedEntities() async throws -> [TeamChoice] { all }
    func defaultResult() async -> TeamChoice? { all.first }
}

struct PickStandingsTeamIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Pick a Team"
    static let description = IntentDescription("The team whose league table this widget shows.")
    @Parameter(title: "Team", query: StandingsTeamQuery()) var team: TeamChoice?
    init() {}
}

// MARK: - The table

struct StandingsTable: Equatable {
    struct Row: Equatable, Identifiable {
        let id: String
        var position: Int
        let name: String
        let abbrev: String
        var logo: Data?
        let played: String
        let wins: String
        let draws: String
        let losses: String
        let goalDiff: String
        let points: String
        let winPercent: String
        let gamesBehind: String
    }

    enum Style { case points, percent, hockey }

    var group: String
    var rows: [Row]
    var teamID: String
    var style: Style

    var mine: Row? { rows.first { $0.id == teamID } }

    /// The rows around the team, `count` of them, keeping the table's edges.
    func window(_ count: Int) -> [Row] {
        guard rows.count > count, let index = rows.firstIndex(where: { $0.id == teamID }) else { return Array(rows.prefix(count)) }
        let start = min(max(0, index - count / 2), rows.count - count)
        return Array(rows[start..<start + count])
    }

    /// "W-D-L" for football, "W-L" for the rest, and "W-L-OTL"-free hockey.
    func record(_ row: Row) -> String {
        switch style {
        case .points: return [row.wins, row.draws, row.losses].joined(separator: "-")
        default: return "\(row.wins)-\(row.losses)"
        }
    }

    func headline(_ row: Row) -> String {
        switch style {
        case .points, .hockey: return "\(row.points) pts"
        case .percent: return row.gamesBehind == "-" || row.gamesBehind == "–" || row.gamesBehind == "0" ? "Leads" : "\(row.gamesBehind) GB"
        }
    }
}

enum StandingsFetch {
    private struct Reply: Decodable {
        struct Child: Decodable { let name: String?; let standings: Standings?; let children: [Child]? }
        struct Standings: Decodable { let entries: [Entry]? }
        struct Entry: Decodable { let team: Team?; let stats: [Stat]? }
        struct Team: Decodable {
            let id: String?; let abbreviation: String?; let displayName: String?; let shortDisplayName: String?
            let logos: [Logo]?
            struct Logo: Decodable { let href: String? }
        }
        struct Stat: Decodable { let name: String?; let displayValue: String?; let value: Double? }
        let children: [Child]?
    }

    /// The group (league, conference) the team is in, in table order.
    static func table(path: String, teamKey: String, logos: Int) async -> StandingsTable? {
        let teamID = teamKey.split(separator: "|").last.map(String.init) ?? teamKey
        guard let url = URL(string: "https://site.api.espn.com/apis/v2/sports/\(path)/standings") else { return nil }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return nil }

        // Groups can nest (conference > division); the smallest one with the team in it.
        func groups(_ list: [Reply.Child]) -> [Reply.Child] { list.flatMap { [$0] + groups($0.children ?? []) } }
        let all = groups(reply.children ?? []).filter { !($0.standings?.entries ?? []).isEmpty }
        let withTeam = all.filter { $0.standings?.entries?.contains { $0.team?.id == teamID } == true }
        guard let group = withTeam.min(by: { ($0.standings?.entries?.count ?? 0) < ($1.standings?.entries?.count ?? 0) })
                ?? all.first else { return nil }

        var hrefs: [String: String] = [:]
        var rows: [StandingsTable.Row] = (group.standings?.entries ?? []).map { entry in
            func stat(_ names: [String]) -> String {
                for n in names {
                    if let s = entry.stats?.first(where: { $0.name == n }) {
                        if let v = s.displayValue, !v.isEmpty { return v }
                        if let v = s.value { return String(Int(v)) }
                    }
                }
                return "–"
            }
            let t = entry.team
            let id = t?.id ?? UUID().uuidString
            hrefs[id] = t?.logos?.first?.href
            return .init(id: id, position: Int(stat(["rank"])) ?? 0,
                         name: t?.shortDisplayName ?? t?.displayName ?? "Team",
                         abbrev: t?.abbreviation ?? String((t?.displayName ?? "?").prefix(3)).uppercased(),
                         logo: nil,
                         played: stat(["gamesPlayed"]), wins: stat(["wins"]), draws: stat(["ties", "draws"]),
                         losses: stat(["losses"]), goalDiff: stat(["pointDifferential", "differential"]),
                         points: stat(["points"]), winPercent: stat(["winPercent"]), gamesBehind: stat(["gamesBehind"]))
        }
        let style = order(&rows)

        var table = StandingsTable(group: groupName(group.name), rows: rows, teamID: teamID, style: style)
        // Crests only for the rows on show, and small.
        let shown = Set(table.window(logos).map(\.id))
        await withTaskGroup(of: (String, Data?).self) { tasks in
            for id in shown { if let href = hrefs[id] { tasks.addTask { (id, await crest(href)) } } }
            for await (id, data) in tasks {
                if let i = table.rows.firstIndex(where: { $0.id == id }) { table.rows[i].logo = data }
            }
        }
        return table
    }

    /// Table order, numbered. Football's ranks come right; the US leagues'
    /// are playoff seeds, so those go by record.
    private static func order(_ rows: inout [StandingsTable.Row]) -> StandingsTable.Style {
        func n(_ t: String) -> Double { Double(t.replacingOccurrences(of: "+", with: "")) ?? -.greatestFiniteMagnitude }
        let american = rows.contains { $0.gamesBehind != "–" }
        let percent = rows.contains { $0.winPercent != "–" }
        if !american, rows.allSatisfy({ $0.position > 0 }) {
            rows.sort { $0.position < $1.position }
            return .points
        }
        rows.sort { a, b in
            if american && percent, n(a.winPercent) != n(b.winPercent) { return n(a.winPercent) > n(b.winPercent) }
            if !(american && percent), n(a.points) != n(b.points) { return n(a.points) > n(b.points) }
            if n(a.wins) != n(b.wins) { return n(a.wins) > n(b.wins) }
            return n(a.goalDiff) > n(b.goalDiff)
        }
        for i in rows.indices { rows[i].position = i + 1 }
        return !american ? .points : percent ? .percent : .hockey
    }

    /// "2026-27 English Premier League" is "English Premier League".
    static func groupName(_ name: String?) -> String {
        guard var name, !name.isEmpty else { return "Standings" }
        if let range = name.range(of: #"^\d{4}(-\d{2,4})?\s+"#, options: .regularExpression) { name.removeSubrange(range) }
        let short = ["American Football Conference": "AFC", "National Football Conference": "NFC"]
        return short[name] ?? name
    }

    private static func crest(_ href: String) async -> Data? {
        guard let url = URL(string: href),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let image = UIImage(data: data),
              let small = image.preparingThumbnail(of: CGSize(width: 48, height: 48 * image.size.height / max(image.size.width, 1)))
        else { return nil }
        return small.pngData()
    }
}

// MARK: - Timeline

struct StandingsEntry: TimelineEntry {
    let date: Date
    var team: WidgetGames.Team?
    var table: StandingsTable?
    var hasOpenedApp = true
}

struct StandingsProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> StandingsEntry { Self.sample }

    func snapshot(for intent: PickStandingsTeamIntent, in context: Context) async -> StandingsEntry {
        if context.isPreview { return Self.sample }
        return await entry(for: intent, family: context.family)
    }

    func timeline(for intent: PickStandingsTeamIntent, in context: Context) async -> Timeline<StandingsEntry> {
        let entry = await entry(for: intent, family: context.family)
        // A table moves once a game ends: a few times a day is plenty.
        return Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(entry.table == nil ? 1800 : 3 * 3600)))
    }

    private func entry(for intent: PickStandingsTeamIntent, family: WidgetFamily) async -> StandingsEntry {
        let saved = WidgetGames.load()
        let teams = (saved?.teams ?? []).filter { $0.standingsPath != nil }
        let team = teams.first { $0.id == intent.team?.id } ?? teams.first
        guard let team, let path = team.standingsPath else {
            return StandingsEntry(date: Date(), team: team, table: nil, hasOpenedApp: saved != nil)
        }
        let rows = family == .systemLarge ? 10 : family == .systemMedium ? 4 : 0
        let table = await StandingsFetch.table(path: path, teamKey: team.id, logos: rows)
        return StandingsEntry(date: Date(), team: team, table: table)
    }

    static let sample: StandingsEntry = {
        func row(_ p: Int, _ name: String, _ ab: String, _ w: Int, _ d: Int, _ l: Int, _ gd: Int) -> StandingsTable.Row {
            .init(id: "\(p)", position: p, name: name, abbrev: ab, logo: nil, played: "\(w + d + l)", wins: "\(w)",
                  draws: "\(d)", losses: "\(l)", goalDiff: gd > 0 ? "+\(gd)" : "\(gd)", points: "\(w * 3 + d)",
                  winPercent: "–", gamesBehind: "–")
        }
        let rows = [row(1, "Reds", "RED", 12, 3, 1, 24), row(2, "Blues", "BLU", 11, 3, 2, 18), row(3, "Hawks", "HAW", 10, 2, 4, 11),
                    row(4, "Kings", "KIN", 9, 4, 3, 9), row(5, "Stars", "STA", 8, 4, 4, 6), row(6, "Bears", "BEA", 7, 5, 4, 3),
                    row(7, "Lions", "LIO", 7, 3, 6, 1), row(8, "Wolves", "WOL", 6, 4, 6, -2), row(9, "Owls", "OWL", 5, 5, 6, -4),
                    row(10, "Foxes", "FOX", 4, 4, 8, -9)]
        return StandingsEntry(date: Date(), team: .init(id: "Soccer|3", name: "Hawks", logoFile: nil, standingsPath: "soccer/eng.1", colorHex: "4B8B3B"),
                              table: StandingsTable(group: "Premier League", rows: rows, teamID: "3", style: .points))
    }()
}

// MARK: - Views

struct StandingsView: View {
    let entry: StandingsEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var mode

    var body: some View {
        content
            .foregroundStyle(.white)
            .containerBackground(for: .widget) {
                if [.systemSmall, .systemMedium, .systemLarge].contains(family) { background }
            }
    }

    private var tint: Color { widgetColor(entry.team?.colorHex, or: Color(white: 0.2)) }

    @ViewBuilder private var background: some View {
        if mode == .fullColor, family == .systemSmall {
            ZStack {
                tint
                LinearGradient(colors: [.black.opacity(0.1), .black.opacity(0.75)], startPoint: .top, endPoint: .bottom)
            }
        } else {
            Color.black
        }
    }

    @ViewBuilder private var content: some View {
        if let table = entry.table, let mine = table.mine {
            switch family {
            case .accessoryInline:
                Text("\(ordinal(mine.position)) \(table.group) · \(table.headline(mine))")
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.team?.name ?? mine.name).font(.system(size: 15, weight: .bold)).lineLimit(1)
                    Text("\(ordinal(mine.position)) in \(table.group)").font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Text("\(table.record(mine)) · \(table.headline(mine))").font(.system(size: 13, weight: .medium)).opacity(0.75).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            case .systemSmall:
                small(table, mine)
            default:
                list(table, rows: family == .systemLarge ? 10 : 4)
            }
        } else if [.accessoryInline, .accessoryRectangular].contains(family) {
            Text(entry.team == nil ? "No team" : "No table").font(.system(size: 13, weight: .semibold))
        } else {
            EmptyWidget(symbol: "list.number", text: !entry.hasOpenedApp ? "Open Onside TV to load your teams"
                        : entry.team == nil ? "Add a favorite team in Onside TV" : "No table for \(entry.team?.name ?? "this team") right now")
        }
    }

    // MARK: Small: the team's place

    private func small(_ table: StandingsTable, _ mine: StandingsTable.Row) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                WidgetLogo(file: entry.team?.logoFile, fallback: mine.abbrev, size: 34)
                Spacer(minLength: 4)
                Text(table.group)
                    .font(.system(size: 11, weight: .bold))
                    .multilineTextAlignment(.trailing)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .opacity(0.8)
            }
            Spacer(minLength: 0)
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text("\(mine.position)")
                    .font(.system(size: 52, weight: .black, design: .rounded).monospacedDigit())
                Text(suffix(mine.position))
                    .font(.system(size: 18, weight: .heavy))
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            Text(table.headline(mine))
                .font(.system(size: 15, weight: .bold))
                .lineLimit(1)
            Text(table.record(mine))
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .opacity(0.75)
                .lineLimit(1)
        }
        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    // MARK: Medium and large: the table around the team

    private func columns(_ table: StandingsTable) -> [(String, KeyPath<StandingsTable.Row, String>)] {
        switch table.style {
        case .points: return [("P", \.played), ("GD", \.goalDiff), ("PTS", \.points)]
        case .percent: return [("W", \.wins), ("L", \.losses), ("GB", \.gamesBehind)]
        case .hockey: return [("W", \.wins), ("L", \.losses), ("PTS", \.points)]
        }
    }

    private func list(_ table: StandingsTable, rows count: Int) -> some View {
        let cols = columns(table)
        let rows = table.window(count)
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(table.group)
                    .font(.system(size: 13, weight: .heavy))
                    .lineLimit(1)
                Spacer(minLength: 4)
                ForEach(cols, id: \.0) { col in
                    Text(col.0).frame(width: 30, alignment: .trailing)
                }
                .font(.system(size: 10, weight: .bold))
                .opacity(0.5)
            }
            .padding(.bottom, 4)
            ForEach(rows) { row in
                let isMine = row.id == table.teamID
                HStack(spacing: 6) {
                    Text("\(row.position)")
                        .font(.system(size: 12, weight: .bold).monospacedDigit())
                        .opacity(isMine ? 1 : 0.6)
                        .frame(width: 20, alignment: .leading)
                    crest(row)
                    Text(row.name)
                        .font(.system(size: 13, weight: isMine ? .heavy : .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 4)
                    ForEach(cols, id: \.0) { col in
                        Text(row[keyPath: col.1])
                            .font(.system(size: 12, weight: col.0 == "PTS" || isMine ? .bold : .medium).monospacedDigit())
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .frame(width: 30, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 6)
                .frame(maxHeight: .infinity)
                .background {
                    if isMine {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(mode == .fullColor ? tint.opacity(0.55) : Color.white.opacity(0.16))
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
    }

    @ViewBuilder private func crest(_ row: StandingsTable.Row) -> some View {
        if let data = row.logo, let image = UIImage(data: data) {
            Image(uiImage: image).resizable().widgetAccentedRenderingMode(.fullColor).aspectRatio(contentMode: .fit).frame(width: 18, height: 18)
        } else if row.id == entry.table?.teamID, let file = entry.team?.logoFile {
            WidgetLogo(file: file, fallback: row.abbrev, size: 18)
        } else {
            Color.clear.frame(width: 18, height: 18)
        }
    }

    private func suffix(_ n: Int) -> String {
        if (11...13).contains(n % 100) { return "th" }
        switch n % 10 { case 1: return "st"; case 2: return "nd"; case 3: return "rd"; default: return "th" }
    }

    private func ordinal(_ n: Int) -> String { "\(n)\(suffix(n))" }
}
