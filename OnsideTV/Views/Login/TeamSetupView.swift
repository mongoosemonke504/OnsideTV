import SwiftUI

/// Between a first login and the app: pick the teams to follow, then which
/// alerts to get for them. Skipping the first skips the second.
/// Favourites drive the home screen, and a new user had no way of knowing
/// they existed. The guide keeps loading behind this.
struct TeamSetupView: View {
    /// Set by the login screen, cleared when this is finished. Saved, so
    /// closing the app halfway through comes back here.
    static let neededKey = "needsTeamSetup"

    @ObservedObject var scoreViewModel: ScoreViewModel
    let onDone: () -> Void

    private struct Section: Identifiable, Equatable {
        let label: String
        let logo: String?
        let league: ScoreViewModel.FavoritableHit
        var teams: [ScoreViewModel.FavoritableHit]
        var id: String { label }
    }

    @State private var sections: [Section] = []
    @State private var selected: String?
    @State private var search = ""
    @State private var isChoosingAlerts = false
    @FocusState private var isSearching: Bool

    private var count: Int { scoreViewModel.favoriteTeamIDs.count + scoreViewModel.favoriteLeagueKeys.count }
    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var current: Section? { sections.first { $0.id == selected } ?? sections.first }

    var body: some View {
        ZStack {
            AuthBackground()
            if isChoosingAlerts {
                alertsPage.transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                teamsPage.transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        // The catalog arrives from the network a moment after a first launch,
        // and grows again when the scoreboards land.
        .task(id: scoreViewModel.allKnownTeams().count) { buildSections() }
    }

    private var alertsPage: some View {
        VStack(spacing: 0) {
            AuthHeading(title: "Get alerts", subtitle: "Choose what you want to hear about. You can change these in Settings.")
                .padding(.bottom, 24)
            AlertToggles()
                .background(AuthStyle.fieldFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(AuthStyle.fieldBorder, lineWidth: 1))
            Spacer()
            AuthPrimaryButton(title: "Continue", action: onDone)
                .padding(.bottom, 8)
        }
        .padding(.horizontal, 24)
        .padding(.top, 28)
    }

    private var teamsPage: some View {
        ZStack {
            VStack(spacing: 0) {
                VStack(spacing: 18) {
                    AuthHeading(title: "Pick your teams",
                                subtitle: "Their games and scores show up first. You can change these any time in Favorites.")
                    searchBar
                }
                .padding(.horizontal, 24)
                .padding(.top, 28)
                .padding(.bottom, 14)

                if sections.isEmpty {
                    Spacer()
                    ProgressView().tint(.white)
                    Text("Loading teams…")
                        .font(.system(size: 14))
                        .foregroundStyle(AuthStyle.secondaryText)
                        .padding(.top, 10)
                    Spacer()
                } else {
                    if query.isEmpty { leagueBar }
                    grid
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            AuthPrimaryButton(title: count == 0 ? "Skip for Now" : "Continue") {
                // Alerts go by team, so with only leagues picked there are none.
                if scoreViewModel.favoriteTeamIDs.isEmpty { onDone(); return }
                isSearching = false
                withAnimation(.easeInOut(duration: 0.3)) { isChoosingAlerts = true }
            }
                .padding(.horizontal, 24)
                .padding(.top, 14)
                .padding(.bottom, 8)
                .background {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.35))
                        .ignoresSafeArea()
                }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AuthStyle.mutedText)
            TextField("", text: $search, prompt: Text("Search teams and leagues").foregroundStyle(AuthStyle.mutedText))
                .font(.system(size: 16))
                .foregroundStyle(AuthStyle.primaryText)
                .tint(AuthStyle.primaryText)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($isSearching)
            if !search.isEmpty {
                Button { search = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(AuthStyle.mutedText)
                        .frame(width: 32, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 48)
        .background(AuthStyle.fieldFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(AuthStyle.fieldBorder, lineWidth: 1))
    }

    private var leagueBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(sections) { section in
                    let isOn = section.id == current?.id
                    Button {
                        ChannelViewModel.shared.triggerSelectionHaptic()
                        selected = section.id
                    } label: {
                        Text(L(section.label))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(isOn ? Color.black : AuthStyle.primaryText)
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .background(isOn ? Color(white: 0.96) : Color.white.opacity(0.08), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isOn ? .isSelected : [])
                }
            }
            .padding(.horizontal, 24)
        }
        .padding(.bottom, 6)
    }

    private var grid: some View {
        let hits: [ScoreViewModel.FavoritableHit] = query.isEmpty
            ? (current.map { [$0.league] + $0.teams } ?? [])
            : scoreViewModel.favoritableMatches(for: query, limit: 60)
        return ScrollView(showsIndicators: false) {
            if hits.isEmpty {
                Text(query.count < 2 ? "Keep typing…" : "No teams match that.")
                    .font(.system(size: 14))
                    .foregroundStyle(AuthStyle.secondaryText)
                    .padding(.top, 40)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 3), spacing: 18) {
                ForEach(hits) { hit in
                    let isOn = scoreViewModel.isFavorite(hit)
                    Button { scoreViewModel.toggleFavorite(hit) } label: { tile(hit, isOn: isOn) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(hit.kind == .league ? "All of \(hit.displayName)" : hit.displayName)
                        .accessibilityAddTraits(isOn ? .isSelected : [])
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 12)
            .padding(.bottom, 30)
        }
        // A new league starts at its top, not wherever the last was left.
        .id(query.isEmpty ? (current?.id ?? "") : "search")
        .scrollDismissesKeyboard(.immediately)
    }

    private func tile(_ hit: ScoreViewModel.FavoritableHit, isOn: Bool) -> some View {
        VStack(spacing: 8) {
            FavoriteSquareLogo(logo: hit.logo, abbreviation: hit.team?.abbreviation ?? hit.displayName, color: hit.color)
                .scaleEffect(68 / 56)
                .frame(width: 68, height: 68)
                .padding(5)
                .overlay {
                    RoundedRectangle(cornerRadius: 19, style: .continuous)
                        .stroke(Color.white, lineWidth: isOn ? 2.5 : 0)
                }
                .overlay(alignment: .topTrailing) {
                    if isOn {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 22))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.black, .white)
                            .offset(x: 6, y: -6)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
            Text(hit.kind == .league ? "All \(hit.displayName)" : hit.displayName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isOn ? AuthStyle.primaryText : AuthStyle.secondaryText)
                .multilineTextAlignment(.center)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .animation(.spring(response: 0.25, dampingFraction: 0.75), value: isOn)
    }

    // MARK: - Sections

    private func buildSections() {
        var byLabel: [String: Section] = [:]
        for hit in scoreViewModel.allKnownTeams() where !SportType.retired.contains(hit.sport) {
            guard let name = hit.team.displayName ?? hit.team.shortDisplayName, !name.isEmpty else { continue }
            let label = hit.leagueLabel ?? hit.sport.rawValue
            let team = ScoreViewModel.FavoritableHit(
                kind: .team, key: ScoreViewModel.teamKey(sport: hit.sport, teamID: hit.team.id),
                displayName: name, subtitle: label, logo: hit.team.logo, color: hit.team.color,
                sport: hit.sport, leagueLabel: hit.leagueLabel, team: hit.team)
            if byLabel[label] == nil {
                let logo = LeagueLogoURL.url(sport: hit.sport, leagueLabel: hit.leagueLabel)
                byLabel[label] = Section(
                    label: label, logo: logo,
                    league: ScoreViewModel.FavoritableHit(
                        kind: .league, key: ScoreViewModel.leagueKey(sport: hit.sport, leagueLabel: hit.leagueLabel),
                        displayName: label, subtitle: hit.sport.rawValue, logo: logo, color: nil,
                        sport: hit.sport, leagueLabel: hit.leagueLabel, team: nil),
                    teams: [])
            }
            byLabel[label]?.teams.append(team)
        }
        let order = Self.leagueOrder
        sections = byLabel.values.sorted {
            let a = order[$0.label] ?? Int.max, b = order[$1.label] ?? Int.max
            return a == b ? $0.label < $1.label : a < b
        }
        if selected == nil { selected = sections.first?.id }
    }

    /// Big leagues first, starting with the ones most followed where the
    /// phone is set to live: American sports there, soccer everywhere else.
    private static var leagueOrder: [String: Int] {
        let american = [SportType.nfl, .nba, .mlb, .nhl, .cfb, .cbb, .wnba].map(\.rawValue)
        let soccer = SportType.soccerCompetitionGroups.flatMap { $0.competitions.map(\.name) }
        let topSoccer = Array(soccer.prefix(6)), otherSoccer = Array(soccer.dropFirst(6))
        let others = [SportType.f1, .tennis, .golf, .mma].map(\.rawValue)
        let region = Locale.current.region?.identifier ?? "US"
        let all = ["US", "CA"].contains(region)
            ? american + topSoccer + others + otherSoccer
            : topSoccer + others + american + otherSoccer
        return Dictionary(all.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    }
}
