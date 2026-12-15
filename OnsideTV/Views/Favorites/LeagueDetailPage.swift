import SwiftUI

// MARK: - Shared standings pieces

/// Which stat columns a table shows. Football and the US leagues keep score in
/// completely different currencies, and forcing one column set on both is what
/// made the MLB table nonsense: every rank was "–", every D was 0, and "PTS"
/// was showing games-behind to one decimal place.
///
/// So there are two sets, chosen by a stat only the US leagues report —
/// `gamesBehind`. Football gets PL/W/D/L/GD/PTS; baseball, basketball, hockey
/// and football(US) get W/L/PCT/GB. Within a set, a column still drops out if
/// the league didn't supply it at all.
enum StandingsColumns {
    struct Column: Identifiable {
        let id: String
        let header: String
        let width: CGFloat
        let value: (LeagueDetailService.StandingRow) -> String
    }

    private static let soccer: [Column] = [
        Column(id: "PL",  header: "PL",  width: 28) { $0.played },
        Column(id: "W",   header: "W",   width: 24) { $0.wins },
        Column(id: "D",   header: "D",   width: 24) { $0.draws },
        Column(id: "L",   header: "L",   width: 24) { $0.losses },
        Column(id: "GD",  header: "GD",  width: 34) { $0.goalDiff },
        Column(id: "PTS", header: "PTS", width: 34) { $0.points }
    ]

    private static let american: [Column] = [
        Column(id: "W",    header: "W",   width: 30) { $0.wins },
        Column(id: "L",    header: "L",   width: 30) { $0.losses },
        Column(id: "PCT",  header: "PCT", width: 42) { $0.winPercent },
        Column(id: "DIFF", header: "DIFF", width: 42) { $0.goalDiff },
        Column(id: "GB",   header: "GB",  width: 36) { $0.gamesBehind }
    ]

    static func available(in rows: [LeagueDetailService.StandingRow]) -> [Column] {
        let isAmerican = rows.contains { $0.gamesBehind != "–" }
        let set = isAmerican ? american : soccer
        return set.filter { col in rows.contains { col.value($0) != "–" } }
    }
}

/// The grey column-header strip above a table.
struct StandingsHeaderRow: View {
    let columns: [StandingsColumns.Column]

    var body: some View {
        HStack(spacing: 6) {
            Text("#").frame(width: 22, alignment: .leading)
            Text("Team").frame(maxWidth: .infinity, alignment: .leading)
            ForEach(columns) { col in
                Text(col.header)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: col.width, alignment: .trailing)
            }
        }
        .font(.system(size: 10, weight: .black))
        .foregroundStyle(.white.opacity(0.45))
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

/// One table row. `isHighlighted` is the team you came in for, which the
/// reference app tints so you can find yourself at a glance.
struct StandingsRowView: View {
    let row: LeagueDetailService.StandingRow
    let columns: [StandingsColumns.Column]
    var isHighlighted: Bool = false
    /// Position to print when ESPN gives no `rank` stat — MLB doesn't, which
    /// is why every row in the baseball table read "–". The rows arrive
    /// pre-sorted, so their index IS the standing.
    var fallbackRank: Int? = nil

    private var zoneColor: Color? {
        StandingsZones.color(text: row.noteText, hex: row.noteColor)
    }

    private var rankText: String {
        if row.rank != "–", !row.rank.isEmpty { return row.rank }
        if let fallbackRank { return String(fallbackRank) }
        return "–"
    }

    /// The emphasised column: points in football, win percentage in the US.
    private var leadColumn: String { columns.contains { $0.id == "PTS" } ? "PTS" : "PCT" }

    var body: some View {
        HStack(spacing: 6) {
            Text(rankText)
                .frame(width: 22, alignment: .leading)
                .foregroundStyle(.white.opacity(0.5))
            HStack(spacing: 8) {
                CachedAsyncImage(urlString: row.team.logo ?? "", size: CGSize(width: 20, height: 20))
                    .frame(width: 20, height: 20)
                Text(row.team.shortDisplayName ?? row.team.displayName ?? "—")
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ForEach(columns) { col in
                Text(col.value(row))
                    .foregroundStyle(col.id == leadColumn ? .white : .white.opacity(0.75))
                    .fontWeight(col.id == leadColumn ? .bold : .regular)
                    .monospacedDigit()
                    // MLB plays 100+ games, so a fixed narrow cell wrapped
                    // "103" onto two lines. Never wrap a stat.
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: col.width, alignment: .trailing)
            }
        }
        .font(.system(size: 13, weight: isHighlighted ? .bold : .medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(isHighlighted ? Color.white.opacity(0.07) : Color.clear)
        // The qualification zone bar ESPN colours: promotion, continental
        // places, relegation.
        .overlay(alignment: .leading) {
            if let zoneColor {
                Rectangle()
                    .fill(zoneColor)
                    .frame(width: 4)
            }
        }
    }
}

/// A whole standings group as one card.
struct StandingsBoard: View {
    let group: LeagueDetailService.StandingsGroup
    var highlightTeamID: String? = nil

    var body: some View {
        let columns = StandingsColumns.available(in: group.rows)
        VStack(spacing: 0) {
            StandingsHeaderRow(columns: columns)
            ForEach(Array(group.rows.enumerated()), id: \.element.id) { idx, row in
                StandingsRowView(
                    row: row,
                    columns: columns,
                    isHighlighted: row.team.id == highlightTeamID,
                    fallbackRank: idx + 1
                )
            }
        }
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(NuvioTheme.card)
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 20)
    }
}

/// The colours of the zone bars. ESPN's own are pale greens and grey-blues,
/// and in several leagues it gives the Europa League and the Conference
/// League the very same one, so the bars couldn't be told apart. Each kind
/// of place gets its own clearly different colour here instead, the same in
/// every league, with red kept for going down.
enum StandingsZones {
    static let blue = Color(red: 0.23, green: 0.51, blue: 0.96)
    static let cyan = Color(red: 0.13, green: 0.83, blue: 0.93)
    static let orange = Color(red: 0.98, green: 0.45, blue: 0.09)
    static let yellow = Color(red: 0.98, green: 0.80, blue: 0.08)
    static let green = Color(red: 0.13, green: 0.77, blue: 0.37)
    static let purple = Color(red: 0.66, green: 0.33, blue: 0.97)
    static let red = Color(red: 0.94, green: 0.27, blue: 0.27)
    private static let others: [Color] = [blue, orange, green, cyan, purple, yellow]

    static func color(text: String?, hex: String?) -> Color? {
        guard let text, !text.isEmpty else {
            // No description to go by: ESPN's colour, if there is one.
            guard let hex, !hex.isEmpty else { return nil }
            let clean = hex.drop { $0 == "#" }
            return Color(hex: "#\(clean)")
        }
        let t = text.lowercased()
        let playoff = t.contains("playoff") || t.contains("play-off") || t.contains("play off")
        if t.contains("relegat") { return playoff ? purple : red }
        if t.contains("eliminated") { return red }
        if t.contains("conference league") { return green }
        if t.contains("europa league") { return t.contains("qualif") ? yellow : orange }
        if t.contains("champions league") { return t.contains("qualif") ? cyan : blue }
        if t.contains("promotion") { return playoff ? cyan : blue }
        if t.contains("unseeded") { return yellow }
        if t.contains("seeded") { return cyan }
        if t.contains("round of 16") || t.contains("best-of-3") || t.contains("round one") { return blue }
        if t.contains("wild card") { return yellow }
        if playoff || t.contains("qualif") { return blue }
        // Anything else: the same colour every time for the same words.
        let sum = t.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return others[sum % others.count]
    }
}

/// Key for the coloured zone bars — "Champions League", "Europa League",
/// "Relegation" — built from whatever notes ESPN actually attached.
struct StandingsLegend: View {
    let rows: [LeagueDetailService.StandingRow]

    private var entries: [(color: Color, text: String)] {
        var seen = Set<String>()
        var out: [(Color, String)] = []
        for row in rows {
            guard let text = row.noteText, !text.isEmpty,
                  seen.insert(text).inserted,
                  let c = StandingsZones.color(text: text, hex: row.noteColor) else { continue }
            out.append((c, text))
        }
        return out
    }

    var body: some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 9) {
                ForEach(entries, id: \.text) { entry in
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(entry.color)
                            .frame(width: 14, height: 14)
                        Text(entry.text)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 22)
        }
    }
}

// MARK: - League page

/// The page a favourited LEAGUE opens: the reference football app's league
/// screen in this app's language — a full-bleed hero carrying the competition
/// crest, then Table / Fixtures / Results as chips, with the standings (zone
/// bars and legend included) and the fixture list grouped by date.
struct LeagueDetailPage: View {
    let sport: SportType
    let leagueLabel: String?
    let displayName: String
    @ObservedObject var viewModel: ChannelViewModel
    @ObservedObject var scoreViewModel: ScoreViewModel

    enum Tab: String, CaseIterable, Identifiable {
        /// Shown only while something in this competition is actually on.
        case live = "Live"
        case table = "Table", fixtures = "Fixtures", results = "Results"
        // Series tabs — Formula 1 and golf have a season of one-off events
        // rather than a table and a fixture list. See `isSeries`.
        case schedule = "Schedule", drivers = "Drivers", constructors = "Constructors"
        var id: String { rawValue }
    }

    @State private var tab: Tab = .table
    @State private var standings: [LeagueDetailService.StandingsGroup] = []
    @State private var fetchedSchedule: [ESPNEvent] = []
    /// The fixtures as fetched, with the scoreboard's newer copy of any game
    /// it has: this page fetches once, the scoreboard keeps going.
    private var schedule: [ESPNEvent] { scoreViewModel.latest(fetchedSchedule) }
    @State private var loading = true
    /// Season calendar + championships, for the series sports only.
    @State private var calendar: [SeriesCalendarService.Entry] = []
    @State private var season: F1DetailService.Season?

    @State private var heroPull = ScrollProgress()
    @State private var heroScroll = ScrollProgress()

    /// Live scroll depth of the ACTIVE page, driving the header slide. A
    /// LEAF, so a scroll frame moves the header and re-renders nothing else.
    @State private var headerScroll = ScrollProgress()
    /// Measured height of the floating header (hero + chip row).
    /// Seeded with what the chrome comes to — the hero plus the chip row —
    /// rather than zero, so the pages' reserve is right on the very first
    /// frame; the measurement then only corrects it by a point or two.
    /// Started at zero, the content sat under the hero for a frame and then
    /// jumped down by the header's whole height — mid-push.
    @State private var headerHeight: CGFloat = UIScreen.appBounds.height * 0.42 + 59
    /// The top inset the pages' scroll views apply on their own.
    /// Seeded with the status-bar inset, which is what the pager's controller
    /// applies to every page — see `tabPage`.
    @State private var pageInsetTop: CGFloat = WindowInsets.top

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short; return f
    }()
    private static let dayHeaderFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "EEE, MMM d"; return f
    }()

    /// Shallower than the team hero — a crest on a flat field doesn't need the
    /// full 60% of the screen the artwork-backed heroes use.
    /// Height of the status bar, read from the window — the stack ignores the
    /// top safe area for the hero's sake, so anything that must clear the
    /// status bar adds this back itself.
    private var statusBarInset: CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.safeAreaInsets.top ?? 0
    }

    private var heroHeight: CGFloat { UIScreen.appBounds.height * 0.42 }

    private var logo: String? { LeagueLogoURL.url(sport: sport, leagueLabel: leagueLabel) }

    /// What is on right now, and what the Live tab lists.
    ///
    /// `isLiveNow` rather than the raw state: ESPN marks a race weekend "Final"
    /// as soon as a practice session ends, so a Grand Prix actually being run
    /// would never appear here.
    private var liveGames: [ESPNEvent] {
        schedule.filter { $0.isLiveNow }.sorted { $0.gameDate < $1.gameDate }
    }

    private var upcoming: [ESPNEvent] {
        schedule.filter { $0.status.type.state == "pre" }.sorted { $0.gameDate < $1.gameDate }
    }

    private var results: [ESPNEvent] {
        schedule.filter { $0.status.type.state == "post" }.sorted { $0.gameDate > $1.gameDate }
    }

    /// Fixtures grouped by calendar day, in the order the reference app lists
    /// them: a day subhead, then that day's matches.
    private func grouped(_ games: [ESPNEvent]) -> [(day: Date, games: [ESPNEvent])] {
        let cal = Calendar.current
        var buckets: [Date: [ESPNEvent]] = [:]
        for g in games {
            let key = cal.startOfDay(for: g.gameDate)
            buckets[key, default: []].append(g)
        }
        return buckets.keys.sorted().map { (day: $0, games: buckets[$0] ?? []) }
    }

    var body: some View {
        ZStack(alignment: .top) {
            AppBackground().ignoresSafeArea()

            // The tabs are SIBLINGS in a real pager — the same treatment the
            // team page and the hubs got: with one shared scroll and the tab
            // swapped in by identity, a swipe cannot show you the tab you are
            // swiping towards. The hero and chip row float over the pages and
            // slide away with the active page's scroll, exactly as they
            // scrolled away before.
            TabView(selection: $tab) {
                ForEach(availableTabs) { t in
                    tabPage(for: t)
                        .tag(t)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            headerChrome

            HStack {
                NuvioCircleButton(systemName: "chevron.left") {
                    viewModel.triggerSelectionHaptic()
                    DetailRouter.shared.close()
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            // Below the status bar. The stack ignores the top safe area so the
            // hero can bleed behind it, which put this row under the clock and
            // Dynamic Island as well; the inset is added back here by hand.
            .padding(.top, statusBarInset + 4)
        }
        // The hero bleeds behind the status bar. On the whole stack, so the
        // pages and the header share one origin and the pages' scroll views
        // take no automatic top inset.
        .ignoresSafeArea(.container, edges: .top)
        // A swipe changes `tab` without going through `selectTab`, so the
        // re-sync hangs off the value itself.
        .onChangeCompat(of: tab) { _ in syncHeaderToSelectedTab() }
        .preferredColorScheme(.dark)
        .task(id: "\(sport.rawValue)|\(leagueLabel ?? "")") {
            loading = true
            async let s = LeagueDetailService.fetchStandings(sport: sport, leagueLabel: leagueLabel)
            async let f = LeagueDetailService.fetchSchedule(sport: sport, leagueLabel: leagueLabel)
            standings = await s
            fetchedSchedule = await f

            if isSeries {
                // The season calendar, plus the championships F1 keeps. Golf
                // publishes no standings, so it gets the schedule alone.
                async let c = SeriesCalendarService.fetch(sport: sport)
                async let season: F1DetailService.Season? = sport == .f1
                    ? await F1DetailService.fetchSeason() : nil
                calendar = await c
                self.season = await season
                // A tournament or a race weekend in progress is what you opened
                // this for; the season calendar is still one tap away.
                tab = liveGames.isEmpty ? .schedule : .live
                loading = false
                return
            }

            loading = false
            if !liveGames.isEmpty {
                tab = .live
            } else if standings.isEmpty {
                // Nothing to show a table for — open on the fixtures instead of
                // a blank tab.
                tab = .fixtures
            }
        }
    }

    // MARK: Tab switching

    /// Last known scroll depth of each tab. A reference box rather than
    /// `@State`, because it is written on every scroll frame.
    fileprivate final class TabDepths { var values: [Tab: CGFloat] = [:] }
    @State fileprivate var tabDepths = TabDepths()

    /// Puts the header where a given scroll depth wants it.
    private func applyScroll(_ scrolled: CGFloat) {
        heroPull.set(max(0, -scrolled))
        heroScroll.set(min(max(0, scrolled), heroHeight))
        headerScroll.set(max(0, scrolled))
    }

    /// Hands the header the depth of whichever tab is now in front. Each page
    /// keeps its own scroll position, so arriving at one otherwise leaves the
    /// header holding the depth of the page you left — collapsed over a list
    /// sitting at its top, which is the tall gap between the chips and the
    /// first row.
    private func syncHeaderToSelectedTab() {
        applyScroll(tabDepths.values[tab] ?? 0)
    }

    /// One tab as its own independently scrolling page.
    private func tabPage(for t: Tab) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 24) {
                // The floating header's height, reserved — LESS whatever top
                // inset this scroll view has applied on its own (the pager's
                // per-page controller re-applies the window's safe area).
                Color.clear.frame(height: max(0, headerHeight - pageInsetTop))

                Group {
                    switch t {
                    case .table:   tableTab
                    case .live:     fixtureList(liveGames, empty: "Nothing live right now")
                    case .fixtures: fixtureList(upcoming, empty: "No fixtures scheduled")
                    case .results:  fixtureList(results, empty: "No results yet", newestFirst: true)
                    case .schedule: seasonScheduleTab
                    case .drivers: seriesStandingsTab
                    case .constructors: seriesConstructorsTab
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if loading && standings.isEmpty && schedule.isEmpty {
                    HStack {
                        Spacer()
                        CustomSpinner(color: .white.opacity(0.5), lineWidth: 2, size: 22)
                        Spacer()
                    }
                    .padding(.vertical, 30)
                }

                Color.clear.frame(height: 60)
            }
        }
        .scrollLocked(DetailRouter.shared.dragLock)
        .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { _, geo in
            let scrolled = geo.contentOffset.y + geo.contentInsets.top
            if geo.contentInsets.top != pageInsetTop { withoutAnimation { pageInsetTop = geo.contentInsets.top } }
            tabDepths.values[t] = scrolled
            // Only the page you are on drives the header; the neighbours are
            // mounted and reporting too.
            guard t == tab else { return }
            applyScroll(scrolled)
        }
    }

    /// The hero and the chip row, floating over the pages. They slide away
    /// entirely with the scroll, as they did when they were scroll content.
    private var headerChrome: some View {
        VStack(alignment: .leading, spacing: 24) {
            hero
                .modifier(HeroStretch(pull: heroPull, height: heroHeight))

            // Tab chips — the reference's Table / Fixtures / News row,
            // minus the tabs this app has no feed for.
            HStack(spacing: 9) {
                ForEach(availableTabs) { t in
                    Button(action: {
                        guard SwipeTapGuard.tapsAllowed else { return }
                        selectTab(t)
                    }) {
                        Text(t.rawValue)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(tab == t ? .black : .white.opacity(0.85))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(
                                Capsule().fill(tab == t ? Color.white : Color(white: 0.15))
                            )
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
        }
        .background(
            GeometryReader { g in
                Color.clear
                    .onAppear { withoutAnimation { headerHeight = g.size.height } }
                    .onChangeCompat(of: g.size.height) { h in withoutAnimation { headerHeight = h } }
            }
        )
        .modifier(HeaderSlide(offset: headerScroll, limit: headerHeight))
    }

    /// Switches tab, used by the chip row. The pager animates the page move
    /// itself, so this is only a selection change.
    private func selectTab(_ newTab: Tab) {
        guard newTab != tab else { return }
        withAnimation(.easeInOut(duration: 0.25)) { tab = newTab }
    }

    // MARK: Hero

    private var hero: some View {
        ZStack {
            ZStack {
                // Leagues have no brand colour, so the field is the app's own
                // charcoal with the crest's glow pooling behind it.
                Color(white: 0.13)
                RadialGradient(
                    colors: [Color.white.opacity(0.10), .clear],
                    center: UnitPoint(x: 0.5, y: 0.40),
                    startRadius: 0,
                    endRadius: 240
                )
                CachedAsyncImage(urlString: logo ?? "", size: nil)
                    .frame(maxWidth: 128, maxHeight: 128)
                    .offset(y: -heroHeight * 0.10)
                    .shadow(color: .black.opacity(0.45), radius: 14, x: 0, y: 5)
            }
            .frame(height: heroHeight)
            .frame(maxWidth: .infinity)
            .modifier(HeroScrollParallax(scroll: heroScroll, baseScale: 1.14))

            // One continuous ramp to black — see the team page for why the old
            // clear-then-dive stops left a line and a flat black band.
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.00),
                    .init(color: .black.opacity(0.05), location: 0.30),
                    .init(color: .black.opacity(0.30), location: 0.55),
                    .init(color: .black.opacity(0.62), location: 0.75),
                    .init(color: .black.opacity(0.86), location: 0.90),
                    .init(color: .black, location: 1.00)
                ],
                startPoint: .top, endPoint: .bottom
            )
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                Spacer(minLength: 0)
                VStack(spacing: 13) {
                    Text(displayName)
                        .font(.system(size: 30, weight: .heavy))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.6)
                        .padding(.horizontal, 28)
                        .shadow(color: .black.opacity(0.6), radius: 8, x: 0, y: 2)

                    NuvioMetadataLine(parts: metadataParts)
                        .padding(.horizontal, 24)
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.bottom, 30)
        }
        .frame(height: heroHeight)
        .frame(maxWidth: .infinity)
        .clipped()
    }

    private var metadataParts: [String] {
        var parts: [String] = [sport.rawValue]
        if !liveGames.isEmpty { parts.append("\(liveGames.count) live") }
        if let group = standings.first, !group.rows.isEmpty { parts.append("\(group.rows.count) teams") }
        return parts
    }

    // MARK: Series (Formula 1, golf)

    /// One event at a time over a season, with no table and no fixture list —
    /// so this page shows the season instead: the calendar, and the
    /// championships where the series keeps one.
    private var isSeries: Bool { sport == .f1 || sport == .golf }

    private var availableTabs: [Tab] {
        // Live leads when there is something to lead with, for a league table
        // and a tour season alike — it is the only tab that is ever urgent.
        var tabs: [Tab] = liveGames.isEmpty ? [] : [.live]
        guard isSeries else { return tabs + [.table, .fixtures, .results] }
        tabs.append(.schedule)
        // Both while loading — the row must not rebuild itself as the page
        // arrives; an empty one is dropped once, after.
        if loading || !(season?.standings.isEmpty ?? true) { tabs.append(.drivers) }
        if loading || !(season?.constructors.isEmpty ?? true) { tabs.append(.constructors) }
        return tabs
    }

    private static let seriesDayFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MMM d"; return f
    }()

    /// The whole season: every Grand Prix or tour stop, with the one that's on
    /// marked live and everything already run dimmed.
    @ViewBuilder
    private var seasonScheduleTab: some View {
        if calendar.isEmpty {
            emptyNote("No schedule published yet")
        } else {
            VStack(spacing: 0) {
                ForEach(Array(calendar.enumerated()), id: \.element.id) { index, entry in
                    let current = entry.isCurrent()
                    let past = entry.isPast()
                    Button(action: {
                        guard SwipeTapGuard.tapsAllowed else { return }
                        // Only the event ESPN is currently serving has a card
                        // behind it; the rest of the calendar is reference.
                        guard let game = scheduleEvent(for: entry.id) else { return }
                        viewModel.triggerSelectionHaptic()
                        DetailRouter.shared.close()
                        if sport == .f1 {
                            scoreViewModel.presentRaceCard(game)
                        } else {
                            scoreViewModel.presentGolfCard(game)
                        }
                    }) {
                        HStack(spacing: 12) {
                            Text("\(index + 1)")
                                .font(.system(size: 12, weight: .black))
                                .foregroundStyle(.white.opacity(0.4))
                                .monospacedDigit()
                                .frame(width: 22, alignment: .leading)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.label)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.white.opacity(past && !current ? 0.6 : 1))
                                    .lineLimit(1)
                                if current {
                                    HStack(spacing: 5) {
                                        Circle().fill(Color.red).frame(width: 6, height: 6)
                                        Text("This week")
                                            .font(.system(size: 11, weight: .bold))
                                            .foregroundStyle(.red)
                                    }
                                }
                            }

                            Spacer(minLength: 8)

                            Text(dateRange(entry))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white.opacity(0.55))
                                .lineLimit(1)

                            if scheduleEvent(for: entry.id) != nil {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.35))
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(current ? Color.white.opacity(0.07) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if index < calendar.count - 1 {
                        Rectangle()
                            .fill(Color.white.opacity(0.06))
                            .frame(height: 0.5)
                            .padding(.leading, 14)
                    }
                }
            }
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(NuvioTheme.card)
            )
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(.horizontal, 20)
        }
    }

    private func dateRange(_ entry: SeriesCalendarService.Entry) -> String {
        guard let start = entry.start else { return "" }
        let startText = Self.seriesDayFmt.string(from: start)
        guard let end = entry.end,
              !Calendar.current.isDate(start, inSameDayAs: end) else { return startText }
        return "\(startText) – \(Self.seriesDayFmt.string(from: end))"
    }

    /// The calendar row's event, when it's one the scoreboard is serving.
    private func scheduleEvent(for id: String) -> ESPNEvent? {
        schedule.first { $0.id == id }
    }

    @ViewBuilder
    private var seriesStandingsTab: some View {
        if let drivers = season?.standings, !drivers.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(drivers.enumerated()), id: \.element.id) { index, row in
                    HStack(spacing: 10) {
                        Text(row.rank.map(String.init) ?? String(index + 1))
                            .foregroundStyle(.white.opacity(0.5))
                            .frame(width: 24, alignment: .leading)
                        if let flag = row.flag, !flag.isEmpty {
                            CachedAsyncImage(urlString: flag,
                                             size: CGSize(width: 20, height: 20),
                                             decodeSize: CGSize(width: 60, height: 60))
                                .clipShape(RoundedRectangle(cornerRadius: 2))
                        }
                        Text(row.name)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(row.points ?? "–")
                            .fontWeight(.bold)
                            .foregroundStyle(.white)
                            .monospacedDigit()
                            .frame(width: 48, alignment: .trailing)
                    }
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    if index < drivers.count - 1 {
                        Rectangle()
                            .fill(Color.white.opacity(0.06))
                            .frame(height: 0.5)
                            .padding(.leading, 14)
                    }
                }
            }
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(NuvioTheme.card)
            )
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(.horizontal, 20)
        } else {
            emptyNote("No championship standings yet")
        }
    }

    @ViewBuilder
    private var seriesConstructorsTab: some View {
        if let teams = season?.constructors, !teams.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(teams.enumerated()), id: \.element.id) { index, row in
                    HStack(spacing: 10) {
                        Text(row.rank.map(String.init) ?? String(index + 1))
                            .foregroundStyle(.white.opacity(0.5))
                            .frame(width: 24, alignment: .leading)
                        Text(row.name)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(row.points ?? "–")
                            .fontWeight(.bold)
                            .foregroundStyle(.white)
                            .monospacedDigit()
                            .frame(width: 48, alignment: .trailing)
                    }
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .overlay(alignment: .leading) {
                        if let hex = row.color,
                           let color = Color(hex: hex.hasPrefix("#") ? hex : "#\(hex)") {
                            Rectangle().fill(color).frame(width: 3)
                        }
                    }
                    if index < teams.count - 1 {
                        Rectangle()
                            .fill(Color.white.opacity(0.06))
                            .frame(height: 0.5)
                            .padding(.leading, 14)
                    }
                }
            }
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(NuvioTheme.card)
            )
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(.horizontal, 20)
        } else {
            emptyNote("No constructors' championship")
        }
    }

    // MARK: Tabs

    @ViewBuilder
    private var tableTab: some View {
        if standings.isEmpty {
            emptyNote("No table for this competition")
        } else {
            VStack(alignment: .leading, spacing: 22) {
                ForEach(standings) { group in
                    VStack(alignment: .leading, spacing: 14) {
                        // Group tables (a World Cup) each get their own title;
                        // a single league table doesn't need one.
                        if standings.count > 1 {
                            NuvioSectionHeader(title: group.name, inset: 20)
                        }
                        StandingsBoard(group: group)
                    }
                }
                StandingsLegend(rows: standings.flatMap { $0.rows })
            }
        }
    }

    @ViewBuilder
    private func fixtureList(_ games: [ESPNEvent], empty: String, newestFirst: Bool = false) -> some View {
        if games.isEmpty {
            emptyNote(empty)
        } else {
            let days = newestFirst ? grouped(games).reversed().map { $0 } : grouped(games)
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(Array(days.enumerated()), id: \.offset) { _, bucket in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(Self.dayHeaderFmt.string(from: bucket.day))
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white.opacity(0.55))
                            .padding(.horizontal, 22)
                        VStack(spacing: 10) {
                            ForEach(bucket.games) { game in
                                Button(action: {
                                    guard SwipeTapGuard.tapsAllowed else { return }
                                    viewModel.triggerSelectionHaptic()
                                    // Racing and golf open their own cards, the
                                    // same ones the hub and the home shelves
                                    // open — a live tournament tapped here has
                                    // to land on the card that can play it.
                                    let s = scoreViewModel.sportType(for: game)
                                    switch s {
                                    case .f1:   scoreViewModel.presentRaceCard(game)
                                    case .golf: scoreViewModel.presentGolfCard(game)
                                    default:
                                        scoreViewModel.deepLinkRequest = scoreViewModel.makeDetailRequest(for: game, sport: s)
                                    }
                                    DetailRouter.shared.close()
                                }) {
                                    TeamGameRow(game: game, dateFormatter: Self.dateFmt)
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        viewModel.toggleGameRecording(game: game, sport: scoreViewModel.sportType(for: game))
                                    } label: {
                                        let isScheduled = viewModel.scheduledRecording(for: game) != nil
                                        Label(isScheduled ? "Cancel Recording" : "Record",
                                              systemImage: isScheduled ? "stop.circle" : "record.circle")
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
            }
        }
    }

    private func emptyNote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.white.opacity(0.5))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 36)
    }
}
