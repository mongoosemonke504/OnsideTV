import SwiftUI

/// Recordings → Auto-Record: which teams, how many games to keep, and what is
/// coming up.
struct AutoRecordView: View {
    @ObservedObject private var recorder = AutoRecorder.shared
    @AppStorage(AutoRecorder.keepKey) private var keep = 3
    @Environment(\.dismiss) private var dismiss

    private struct Row: Identifiable {
        let id: String
        let name: String
        let logo: String?
        let team: ESPNTeam?
        let sport: SportType?
        let leagueLabel: String?
    }
    /// Worked out once: resolving the favorites goes through every team known.
    @State private var rows: [Row] = []

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground().ignoresSafeArea()
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        teamsCard
                        keepCard
                        if !recorder.upcoming.isEmpty { upcomingCard }
                        note("Open Onside TV on the day of a game, then leave it in the background. If you swipe it away, it can't record. You'll get a reminder just before the start if it needs to be opened.")
                        note("A game can take several GB. Recording stops if your iPhone is almost full. Each recording also uses one of your playlist's connections.")
                    }
                    .padding(20)
                    .padding(.bottom, 40)
                }
            }
            .navigationTitle("Auto-Record")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
        .onAppear(perform: buildRows)
    }

    private var teamsCard: some View {
        SettingsCard {
            if rows.isEmpty {
                Text("Add a team to your favorites first, or open a team's page and tap Record.")
                    .font(.system(size: 14))
                    .foregroundStyle(NuvioTheme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            } else {
                VStack(spacing: 0) {
                    ForEach(rows) { row in
                        if row.id != rows.first?.id { divider }
                        Toggle(isOn: binding(for: row)) {
                            HStack(spacing: 12) {
                                CachedAsyncImage(urlString: row.logo ?? "", size: CGSize(width: 30, height: 30))
                                    .frame(width: 30, height: 30)
                                Text(row.name)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                            }
                        }
                        .tint(.green)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                    }
                }
            }
        }
    }

    private var keepCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsCard {
                Stepper(value: $keep, in: 1...20) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Keep the last \(keep)")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                        Text(keep == 1 ? "Game for each team" : "Games for each team")
                            .font(.system(size: 13))
                            .foregroundStyle(NuvioTheme.secondaryText)
                    }
                }
                .padding(16)
            }
            note("When a new game finishes recording, the oldest is deleted. Recordings you make yourself are never deleted.")
        }
    }

    private var upcomingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Coming up")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
            SettingsCard {
                VStack(spacing: 0) {
                    ForEach(recorder.upcoming) { game in
                        if game.id != recorder.upcoming.first?.id { divider }
                        HStack(spacing: 10) {
                          VStack(alignment: .leading, spacing: 3) {
                            Text(game.title)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(game.date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()))
                                .font(.system(size: 13))
                                .foregroundStyle(NuvioTheme.secondaryText)
                            Text(Self.text(for: game.status))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Self.color(for: game.status))
                                .lineLimit(1)
                          }
                          .frame(maxWidth: .infinity, alignment: .leading)
                          if game.status == .skipped {
                              Button("Record") { recorder.unskip(game.id) }
                                  .font(.system(size: 14, weight: .bold))
                                  .buttonStyle(.bordered)
                                  .buttonBorderShape(.capsule)
                          }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                    }
                }
            }
        }
    }

    private static func text(for status: AutoRecorder.Upcoming.Status) -> String {
        switch status {
        case .scheduled(let channel): "Will record on \(channel)"
        case .waiting: "Waiting for a channel in the guide"
        case .noRoom: "Not enough connections, another game is recording"
        case .skipped: "Skipped. You cancelled this one"
        }
    }

    private static func color(for status: AutoRecorder.Upcoming.Status) -> Color {
        switch status {
        case .scheduled: .green
        case .noRoom: .orange
        case .waiting, .skipped: NuvioTheme.tertiaryText
        }
    }

    private var divider: some View {
        Divider().background(Color.white.opacity(0.1)).padding(.leading, 16)
    }

    private func note(_ text: String) -> some View {
        Text(L(text))
            .font(.system(size: 13))
            .foregroundStyle(NuvioTheme.tertiaryText)
            .padding(.horizontal, 4)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func binding(for row: Row) -> Binding<Bool> {
        Binding(get: { recorder.isOn(row.id) }, set: { on in
            if !on { recorder.turnOff(row.id) }
            else if let team = row.team, let sport = row.sport { recorder.turnOn(team, sport: sport, leagueLabel: row.leagueLabel) }
        })
    }

    /// The teams already on, then the rest of the favorites.
    private func buildRows() {
        let favorites = ScoreViewModel.shared.resolvedFavoriteTeams().compactMap { hit -> Row? in
            guard AutoRecorder.canRecord(hit.sport), let name = hit.team.displayName ?? hit.team.shortDisplayName else { return nil }
            return Row(id: ScoreViewModel.teamKey(sport: hit.sport, teamID: hit.team.id), name: name, logo: hit.team.logo,
                       team: hit.team, sport: hit.sport, leagueLabel: hit.leagueLabel)
        }
        let known = Set(favorites.map(\.id))
        let others = recorder.teams.filter { !known.contains($0.key) }.map { team in
            // Kept whole, so one turned off by mistake can go back on.
            let parts = ScoreViewModel.decodeTeamKey(team.key)
            return Row(id: team.key, name: team.name, logo: team.logo,
                       team: ESPNTeam(id: parts.teamID, abbreviation: nil, displayName: team.name, shortDisplayName: nil, logo: team.logo, color: nil),
                       sport: parts.sport, leagueLabel: team.leagueLabel)
        }
        rows = (favorites + others).sorted { recorder.isOn($0.id) && !recorder.isOn($1.id) }
    }
}

/// On a team's page: record everything they play.
struct AutoRecordButton: View {
    let team: ESPNTeam
    let name: String
    let sport: SportType
    let leagueLabel: String?
    @ObservedObject private var recorder = AutoRecorder.shared
    @AppStorage(AutoRecorder.keepKey) private var keep = 3
    @State private var isAsking = false

    private var key: String { ScoreViewModel.teamKey(sport: sport, teamID: team.id) }

    var body: some View {
        let isOn = recorder.isOn(key)
        Button {
            guard SwipeTapGuard.tapsAllowed else { return }
            ChannelViewModel.shared.triggerSelectionHaptic()
            isAsking = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isOn ? "checkmark" : "record.circle")
                    .font(.system(size: 14, weight: .bold))
                Text(isOn ? "Recording On" : "Record")
                    .font(.system(size: 16, weight: .bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(Capsule().fill(Color.white.opacity(0.18)))
            .contentShape(Capsule())
        }
        .buttonStyle(PressableCardStyle())
        .alert(isOn ? "Stop recording \(name)?" : "Record every \(name) game?", isPresented: $isAsking) {
            if isOn {
                Button("Stop Recording", role: .destructive) { recorder.turnOff(key) }
            } else {
                Button("Record Games") { recorder.turnOn(team, sport: sport, leagueLabel: leagueLabel) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(isOn
                 ? "Games you've already recorded are kept."
                 : "Onside TV keeps the last \(keep) and deletes older ones. Open it on the day of a game and leave it in the background. You can change this in Recordings.")
        }
    }
}
