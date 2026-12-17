import AppIntents
import SwiftUI
import WidgetKit

// The app's own look, for its widgets: black, with the Live Now cards'
// diagonal split of the two clubs' colors and the game cards' big faded
// crests.

func widgetColor(_ hex: String?, or fallback: Color = Color(white: 0.16)) -> Color {
    guard let hex, let value = UInt64(hex.replacingOccurrences(of: "#", with: ""), radix: 16) else { return fallback }
    return Color(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
}

extension WidgetGames.Game {
    var link: URL { URL(string: "nebulo://game/\(id)") ?? URL(string: "nebulo://open")! }
    var isLive: Bool { state == "in" }

    /// Nil when there's no score to give.
    func shownScore(_ side: WidgetGames.Side?) -> String? {
        guard state != "pre", !isCalledOff, let side else { return nil }
        return isHidden ? "?" : side.score ?? "0"
    }

    var statusText: String {
        guard state == "pre" else {
            // "2:31 - 2nd Quarter" doesn't fit beside two teams and a score.
            return detail.replacingOccurrences(of: " Quarter", with: "").replacingOccurrences(of: " Period", with: "")
        }
        let time = start.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(start) { return time }
        if Calendar.current.isDateInTomorrow(start) { return "Tomorrow \(time)" }
        let isSoon = start.timeIntervalSinceNow < 6 * 86400
        let day = isSoon ? start.formatted(.dateTime.weekday(.abbreviated)) : start.formatted(.dateTime.month(.abbreviated).day())
        return "\(day) \(time)"
    }

    var matchup: String {
        guard let away, let home else { return title }
        return "\(away.abbrev) vs \(home.abbrev)"
    }
}

// MARK: - Backgrounds

/// The Live Now card's colors. Left out when the Home Screen is tinted or
/// clear, where any fill turns into a solid white block.
struct CardColors: View {
    let game: WidgetGames.Game
    /// The wide card's wash from both edges, rather than the diagonal split.
    var isWide = false
    @Environment(\.widgetRenderingMode) private var mode

    var body: some View {
        if mode != .fullColor {
            Color.white.opacity(0.08)
        } else if game.field == "racing" {
            fieldCard(Color(red: 0.88, green: 0.02, blue: 0.02), Color(red: 0.42, green: 0.02, blue: 0.04), Color(red: 0.10, green: 0.02, blue: 0.03), "flag.checkered")
        } else if game.field != nil {
            fieldCard(Color(red: 0.06, green: 0.20, blue: 0.44), Color(red: 0.03, green: 0.10, blue: 0.24), Color(red: 0.02, green: 0.05, blue: 0.12), "figure.golf")
        } else if isWide {
            ZStack {
                Color(white: 0.07)
                LinearGradient(stops: [
                    .init(color: away.opacity(0.90), location: 0), .init(color: away.opacity(0.35), location: 0.32),
                    .init(color: .clear, location: 0.5),
                    .init(color: home.opacity(0.35), location: 0.68), .init(color: home.opacity(0.90), location: 1)
                ], startPoint: .leading, endPoint: .trailing)
                Color.black.opacity(0.18)
            }
        } else {
            ZStack {
                LinearGradient(stops: [.init(color: away, location: 0.5), .init(color: home, location: 0.5)],
                               startPoint: UnitPoint(x: 0.02, y: 0), endPoint: UnitPoint(x: 0.98, y: 1))
                LinearGradient(stops: [.init(color: .black.opacity(0.12), location: 0.3), .init(color: .black.opacity(0.78), location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
        }
    }

    private var away: Color { widgetColor(game.away?.colorHex) }
    private var home: Color { widgetColor(game.home?.colorHex) }

    private func fieldCard(_ a: Color, _ b: Color, _ c: Color, _ symbol: String) -> some View {
        ZStack(alignment: .topTrailing) {
            LinearGradient(colors: [a, b, c], startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: symbol)
                .font(.system(size: 84, weight: .bold))
                .foregroundStyle(.white.opacity(0.10))
                .offset(x: 18, y: 14)
        }
        .clipped()
    }
}

// MARK: - Pieces

struct WidgetLogo: View {
    let file: String?
    let fallback: String
    let size: CGFloat

    var body: some View {
        if let file, let url = GameActivityAttributes.logoURL(filename: file), let image = UIImage(contentsOfFile: url.path) {
            Image(uiImage: image)
                .resizable()
                .widgetAccentedRenderingMode(.fullColor)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        } else {
            Circle()
                .fill(.white.opacity(0.16))
                .overlay { Text(fallback.prefix(2).uppercased()).font(.system(size: size * 0.38, weight: .bold)).foregroundStyle(.white) }
                .frame(width: size, height: size)
        }
    }
}

/// The dark capsule in a card's corner.
struct StatusCapsule: View {
    let game: WidgetGames.Game

    var body: some View {
        HStack(spacing: 4) {
            if game.isLive { Circle().fill(.red).frame(width: 6, height: 6) }
            Text(game.statusText)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.black.opacity(0.5), in: Capsule())
    }
}

/// When the scores are from, and a way to get newer ones. Only while there
/// are scores that could have moved.
struct RefreshCapsule: View {
    let entry: MyGamesEntry

    var body: some View {
        if let updated = entry.updated, entry.games.contains(where: { $0.isLive || ($0.state == "pre" && $0.start <= entry.date) }) {
            Button(intent: RefreshGamesIntent()) {
                ViewThatFits(in: .horizontal) {
                    label(updated)
                    label(nil)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func label(_ updated: Date?) -> some View {
        HStack(spacing: 4) {
            if let updated {
                Text(updated.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute()))
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .lineLimit(1)
                    .fixedSize()
            }
            Image(systemName: "arrow.clockwise").font(.system(size: 10, weight: .bold))
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(.black.opacity(0.5), in: Capsule())
        .contentShape(Capsule())
    }
}

struct EmptyWidget: View {
    let symbol: String
    let text: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 26, weight: .semibold)).foregroundStyle(.white.opacity(0.7))
            Text(text)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Cards

/// One game on the diagonal card: crests, scores and names, each in its half.
struct GameTile: View {
    let game: WidgetGames.Game
    let entry: MyGamesEntry

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                StatusCapsule(game: game).layoutPriority(1)
                Spacer(minLength: 0)
                RefreshCapsule(entry: entry)
            }
            Spacer(minLength: 4)
            if let away = game.away, let home = game.home {
                HStack(spacing: 0) {
                    half(away)
                    half(home)
                }
            } else {
                FieldSummary(game: game)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func half(_ side: WidgetGames.Side) -> some View {
        VStack(spacing: 3) {
            WidgetLogo(file: side.logoFile, fallback: side.abbrev, size: 44)
            if let score = game.shownScore(side) {
                Text(score)
                    .font(.system(size: 25, weight: .black).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            Text(side.abbrev)
                .font(.system(size: game.state == "pre" ? 15 : 12, weight: .bold))
                .foregroundStyle(.white.opacity(game.state == "pre" ? 1 : 0.75))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
        .frame(maxWidth: .infinity)
    }
}

/// A race weekend's or a tournament's name, with its leaders.
struct FieldSummary: View {
    let game: WidgetGames.Game
    var rows = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(game.title)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.75)
            ForEach(Array((game.board ?? []).prefix(rows).enumerated()), id: \.offset) { _, row in
                HStack(spacing: 5) {
                    Text(row.position).foregroundStyle(.white.opacity(0.6)).frame(minWidth: 14, alignment: .leading)
                    Text(row.name).foregroundStyle(.white.opacity(0.95))
                    Spacer(minLength: 2)
                    Text(row.score).foregroundStyle(.white).monospacedDigit()
                }
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The wide game card from the home screen, crests bleeding off both edges.
struct GameHero: View {
    let game: WidgetGames.Game
    let entry: MyGamesEntry
    var footer: String?

    var body: some View {
        ZStack {
            CardColors(game: game, isWide: true)
            if let away = game.away, let home = game.home {
                HStack {
                    WidgetLogo(file: away.logoFile, fallback: away.abbrev, size: 124).opacity(0.55).offset(x: -18)
                    Spacer()
                    WidgetLogo(file: home.logoFile, fallback: home.abbrev, size: 124).opacity(0.55).offset(x: 18)
                }
                HStack(spacing: 0) {
                    name(away)
                    Group {
                        if let a = game.shownScore(away), let h = game.shownScore(home) {
                            Text("\(Text(a)) \(Text("–").foregroundStyle(.white.opacity(0.4))) \(Text(h))")
                                .font(.system(size: 32, weight: .black).monospacedDigit())
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                        } else {
                            Text("vs").font(.system(size: 14, weight: .bold)).foregroundStyle(.white.opacity(0.5))
                        }
                    }
                    .frame(minWidth: 84)
                    .layoutPriority(1)
                    name(home)
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
                .padding(.horizontal, 16)
                .padding(.top, footer == nil && bottomText == nil ? 14 : 0)
            } else {
                FieldSummary(game: game, rows: 3)
                    .padding(.horizontal, 16)
                    .padding(.top, 26)
            }
        }
        .overlay(alignment: .top) {
            HStack {
                StatusCapsule(game: game)
                Spacer()
                RefreshCapsule(entry: entry)
            }
            .padding(12)
        }
        .overlay(alignment: .bottom) {
            if game.away != nil, let text = footer ?? bottomText {
                Text(text)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.4), in: Capsule())
                    .padding(.horizontal, 12)
                    .padding(.bottom, 11)
            }
        }
        .clipped()
    }

    private var bottomText: String? { game.state == "post" ? nil : game.network }

    private func name(_ side: WidgetGames.Side) -> some View {
        Text(side.name)
            .font(.system(size: 15, weight: .bold))
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity)
    }
}

/// A game on one line, for the large widgets.
struct GameLine: View {
    let game: WidgetGames.Game

    var body: some View {
        HStack(spacing: 7) {
            if let away = game.away, let home = game.home {
                WidgetLogo(file: away.logoFile, fallback: away.abbrev, size: 22)
                abbrev(away)
                if let a = game.shownScore(away), let h = game.shownScore(home) {
                    Text("\(a)–\(h)").font(.system(size: 15, weight: .heavy).monospacedDigit()).lineLimit(1).fixedSize()
                } else {
                    Text("vs").font(.system(size: 11, weight: .bold)).foregroundStyle(.white.opacity(0.45))
                }
                abbrev(home)
                WidgetLogo(file: home.logoFile, fallback: home.abbrev, size: 22)
            } else {
                Image(systemName: game.field == "golf" ? "figure.golf" : "flag.checkered")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 22)
                Text(game.title).font(.system(size: 14, weight: .bold)).lineLimit(1)
            }
            Spacer(minLength: 4)
            LineStatus(game: game)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    private func abbrev(_ side: WidgetGames.Side) -> some View {
        Text(side.abbrev).font(.system(size: 14, weight: .bold)).lineLimit(1).minimumScaleFactor(0.7)
    }
}

/// The same in two lines, for the narrow column of the medium widget.
struct GameStack: View {
    let game: WidgetGames.Game

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                if let away = game.away, let home = game.home {
                    WidgetLogo(file: away.logoFile, fallback: away.abbrev, size: 18)
                    Text(away.abbrev)
                    if let a = game.shownScore(away), let h = game.shownScore(home) {
                        Text("\(a)–\(h)").fontWeight(.heavy).monospacedDigit().layoutPriority(1)
                    } else {
                        Text("vs").font(.system(size: 11, weight: .bold)).foregroundStyle(.white.opacity(0.45))
                    }
                    Text(home.abbrev)
                    WidgetLogo(file: home.logoFile, fallback: home.abbrev, size: 18)
                } else {
                    Text(game.title)
                }
            }
            .font(.system(size: 13, weight: .bold))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            LineStatus(game: game)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct LineStatus: View {
    let game: WidgetGames.Game

    var body: some View {
        HStack(spacing: 4) {
            if game.isLive { Circle().fill(.red).frame(width: 5, height: 5) }
            Text(game.statusText)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(game.isLive ? 0.9 : 0.55))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
    }
}
