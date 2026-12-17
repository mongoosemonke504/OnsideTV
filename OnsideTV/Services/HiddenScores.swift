import Foundation
import Observation
import SwiftUI

/// The games whose scores the user doesn't want to see.
///
/// Anything that draws a game passes it through `shown(_:)` first and gets a
/// copy with no result in it, so no view has to remember to check. Being
/// observable, it redraws whatever asked when a score is hidden or shown.
@MainActor
@Observable
final class HiddenScores {
    static let shared = HiddenScores()

    /// Kept in step by `ScoreViewModel.hiddenScoreGameIDs`, which saves it.
    var ids: Set<String> = []

    private init() {}

    func hides(_ gameID: String) -> Bool { ids.contains(gameID) }

    func shown(_ game: ESPNEvent) -> ESPNEvent {
        guard hides(game.id) else { return game }
        // A race weekend reads "pre" between sessions that have results.
        guard game.isRaceEvent || game.status.type.state != "pre" else { return game }
        return game.withoutScores()
    }
}

nonisolated extension ESPNEvent {
    /// The same game with nothing in it that says how it's going.
    func withoutScores() -> ESPNEvent {
        let isRace = isRaceEvent, isField = isFieldEvent
        var copy = self
        copy.competitions = competitions.map { competition in
            var blank = competition
            blank.leaders = nil
            blank.situation = nil
            if isRace {
                // Who finished where is the whole result.
                blank.competitors = []
            } else if isField {
                // Places without names, so it's still seen to be a leaderboard.
                blank.competitors = (competition.competitors ?? []).indices.map { index in
                    ESPNCompetitor(id: "hidden-\(index)", homeAway: nil, score: "?", team: nil,
                                   athlete: ESPNAthlete(id: nil, displayName: "Hidden", headshot: nil, flag: nil,
                                                        fullName: nil, shortName: "Hidden"),
                                   order: index + 1, winner: nil, linescores: nil)
                }
            } else {
                blank.competitors = competition.competitors?.map {
                    ESPNCompetitor(id: $0.rawID, homeAway: $0.homeAway, score: "?", team: $0.team, athlete: $0.athlete,
                                   order: $0.order, winner: nil, linescores: nil, possession: nil, roster: $0.roster,
                                   curatedRank: $0.curatedRank, records: $0.records)
                }
            }
            return blank
        }
        return copy
    }
}

/// Takes the place of everything on a game's page that gives the score away.
struct HiddenScorePanel: View {
    let gameID: String

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "eye.slash.fill")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("Score hidden")
                .font(.system(size: 18, weight: .bold))
            Text("Stats and plays are hidden too.")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            NuvioPillButton(title: "Show Score", icon: "eye.fill") {
                withAnimation(.easeInOut(duration: 0.25)) { ScoreViewModel.shared.toggleHideScore(gameID) }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 34)
        .background(Color.black.opacity(0.4))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.1), lineWidth: 1))
    }
}
