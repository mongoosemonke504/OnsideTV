import ActivityKit
import SwiftUI
import WidgetKit

/// The "All My Games" card: every followed game on one Lock Screen card.
struct AllGamesActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AllGamesAttributes.self) { context in
            AllGamesLockScreen(games: context.state.games, isStale: context.isStale)
                .activityBackgroundTint(Color(red: 0.05, green: 0.05, blue: 0.08))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let games = context.state.games
            let lead = games.first
            return DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 0) {
                        ForEach(Array(games.enumerated()), id: \.element.id) { index, row in
                            if index > 0 {
                                Divider().overlay(Color.white.opacity(0.15)).padding(.vertical, 7)
                            }
                            AllGamesRow(row: row, logo: 20, font: 15)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 4)
                }
            } compactLeading: {
                HStack(spacing: 4) {
                    if let lead { WidgetLogo(file: lead.awayLogo, fallback: lead.away, size: 18) }
                    Text(lead.map(AllGamesRow.awayText) ?? "")
                        .font(.system(size: 14, weight: .bold).monospacedDigit())
                }
            } compactTrailing: {
                HStack(spacing: 4) {
                    Text(lead.map(AllGamesRow.homeText) ?? "")
                        .font(.system(size: 14, weight: .bold).monospacedDigit())
                    if let lead, !lead.isField { WidgetLogo(file: lead.homeLogo, fallback: lead.home, size: 18) }
                }
            } minimal: {
                Text("\(games.filter(\.isLive).count)")
                    .font(.system(size: 14, weight: .heavy))
                    .foregroundStyle(games.contains(where: \.isLive) ? .red : .white)
            }
        }
    }
}

struct AllGamesLockScreen: View {
    let games: [AllGamesAttributes.Row]
    var isStale = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("MY GAMES")
                    .font(.system(size: 11, weight: .black))
                    .kerning(1)
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
                let live = games.filter(\.isLive).count
                if live > 0 {
                    HStack(spacing: 4) {
                        Circle().fill(.red).frame(width: 6, height: 6)
                        Text("\(live) LIVE").font(.system(size: 11, weight: .black))
                    }
                    .foregroundStyle(.white)
                }
            }
            ForEach(Array(games.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Divider().overlay(Color.white.opacity(0.08)) }
                AllGamesRow(row: row, logo: games.count > 2 ? 22 : 28, font: games.count > 2 ? 17 : 20)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .opacity(isStale ? 0.7 : 1)
    }
}

/// One game: crest, short name and score each side, and where it's up to.
struct AllGamesRow: View {
    let row: AllGamesAttributes.Row
    let logo: CGFloat
    let font: CGFloat

    static func awayText(_ row: AllGamesAttributes.Row) -> String {
        row.state == "pre" || row.isHidden || row.isField ? row.away : row.awayScore
    }
    static func homeText(_ row: AllGamesAttributes.Row) -> String {
        if row.isField { return "" }
        return row.state == "pre" || row.isHidden ? row.home : row.homeScore
    }

    var body: some View {
        HStack(spacing: 8) {
            if row.isField {
                Text(row.away)
                    .font(.system(size: font - 3, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer(minLength: 6)
            } else {
                side(name: row.away, score: row.awayScore, logoFile: row.awayLogo, leads: leads(away: true))
                Text("–").foregroundStyle(.white.opacity(0.35)).font(.system(size: font - 4))
                side(name: row.home, score: row.homeScore, logoFile: row.homeLogo, leads: leads(away: false), mirrored: true)
                Spacer(minLength: 6)
            }
            status
        }
    }

    private func leads(away: Bool) -> Bool {
        guard row.state != "pre", !row.isHidden, let a = Int(row.awayScore), let h = Int(row.homeScore) else { return true }
        return away ? a >= h : h >= a
    }

    @ViewBuilder
    private func side(name: String, score: String, logoFile: String?, leads: Bool, mirrored: Bool = false) -> some View {
        HStack(spacing: 6) {
            if !mirrored { WidgetLogo(file: logoFile, fallback: name, size: logo) }
            if mirrored, showsScore { scoreText(score, leads: leads) }
            Text(name)
                .font(.system(size: font - 5, weight: .bold))
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
                .fixedSize()
            if !mirrored, showsScore { scoreText(score, leads: leads) }
            if mirrored { WidgetLogo(file: logoFile, fallback: name, size: logo) }
        }
    }

    private var showsScore: Bool { row.state != "pre" && !row.isHidden }

    private func scoreText(_ score: String, leads: Bool) -> some View {
        // Never wraps: "101" on two lines is unreadable. The status gives way.
        Text(score)
            .font(.system(size: font, weight: .heavy).monospacedDigit())
            .foregroundStyle(.white.opacity(leads ? 1 : 0.5))
            .lineLimit(1)
            .fixedSize()
    }

    @ViewBuilder
    private var status: some View {
        Group {
            if row.state == "pre" {
                Text(row.start, style: .time)
            } else if row.isLive {
                HStack(spacing: 4) {
                    Circle().fill(.red).frame(width: 5, height: 5)
                    Text(row.status)
                }
            } else {
                Text(row.status)
            }
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(row.isFinal ? .white.opacity(0.5) : .white.opacity(0.85))
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .frame(maxWidth: 96, alignment: .trailing)
        .layoutPriority(-1)
    }
}
