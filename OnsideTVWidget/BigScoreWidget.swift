import SwiftUI
import WidgetKit

/// One game, as big as it goes: made for StandBy (the phone on its side,
/// charging), where a small widget fills half the screen. The game on now,
/// or else the next one, or else the last result.
struct BigScoreWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "tv.onside.bigscore", provider: MyGamesProvider()) { entry in
            BigScoreView(entry: entry)
        }
        .configurationDisplayName("Big Score")
        .description("Your most important game in big numbers. Made for StandBy.")
        .supportedFamilies([.systemSmall])
        .contentMarginsDisabled()
    }
}

extension MyGamesEntry {
    /// Live first (the one followed by itself before a team's), then the
    /// next to start, then the latest result.
    var bigGame: WidgetGames.Game? {
        let live = games.filter(\.isLive)
        if let game = live.first(where: { $0.isPicked == true }) ?? live.first { return game }
        let next = games.filter { $0.state == "pre" && !$0.isCalledOff }.min { $0.start < $1.start }
        if let next { return next }
        return games.filter { $0.state == "post" }.max { $0.start < $1.start }
    }
}

struct BigScoreView: View {
    let entry: MyGamesEntry
    @Environment(\.widgetRenderingMode) private var mode

    var body: some View {
        Group {
            if let game = entry.bigGame {
                Group {
                    if game.away != nil, game.home != nil {
                        if game.state == "pre" { upcoming(game) } else { score(game) }
                    } else {
                        field(game)
                    }
                }
                .widgetURL(game.link)
            } else {
                EmptyWidget(symbol: "sportscourt.fill", text: !entry.hasOpenedApp ? "Open Onside TV to load your games"
                            : entry.isFollowing ? "No games coming up" : "Add a favorite team in Onside TV")
            }
        }
        .foregroundStyle(.white)
        .containerBackground(for: .widget) {
            // StandBy drops the background and shows the numbers on black.
            if let game = entry.bigGame, mode == .fullColor { CardColors(game: game) } else { Color.black }
        }
    }

    // MARK: - Under way or finished

    private func score(_ game: WidgetGames.Game) -> some View {
        let away = game.away!, home = game.home!
        let a = game.shownScore(away) ?? "0", h = game.shownScore(home) ?? "0"
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                team(away)
                Spacer(minLength: 4)
                team(home)
            }
            Spacer(minLength: 0)
            // The score itself, as large as the width allows.
            HStack(spacing: 6) {
                digits(a, leading: winning(game, away, home))
                Text("–")
                    .font(.system(size: 40, weight: .heavy))
                    .opacity(0.5)
                digits(h, leading: winning(game, home, away))
            }
            .lineLimit(1)
            .minimumScaleFactor(0.4)
            Spacer(minLength: 0)
            status(game)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
    }

    private func digits(_ text: String, leading: Bool) -> some View {
        Text(text)
            .font(.system(size: 64, weight: .black, design: .rounded).monospacedDigit())
            .opacity(leading ? 1 : 0.82)
    }

    /// Whether `side` is ahead, so the leader reads a touch brighter.
    private func winning(_ game: WidgetGames.Game, _ side: WidgetGames.Side, _ other: WidgetGames.Side) -> Bool {
        guard !game.isHidden, let s = Double(side.score ?? ""), let o = Double(other.score ?? "") else { return true }
        return s >= o
    }

    private func team(_ side: WidgetGames.Side) -> some View {
        HStack(spacing: 5) {
            WidgetLogo(file: side.logoFile, fallback: side.abbrev, size: 26)
            Text(side.abbrev)
                .font(.system(size: 15, weight: .heavy))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
    }

    private func status(_ game: WidgetGames.Game) -> some View {
        HStack(spacing: 5) {
            if game.isLive {
                Circle().fill(mode == .fullColor ? Color.red : Color.white).frame(width: 7, height: 7)
            }
            Text(game.isLive ? game.statusText : game.isCalledOff ? game.detail : "Final")
                .font(.system(size: 15, weight: .bold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .opacity(0.9)
    }

    // MARK: - Coming up

    private func upcoming(_ game: WidgetGames.Game) -> some View {
        let away = game.away!, home = game.home!
        let isToday = Calendar.current.isDateInToday(game.start)
        return VStack(spacing: 0) {
            Text(isToday ? "TODAY" : Calendar.current.isDateInTomorrow(game.start) ? "TOMORROW"
                 : game.start.formatted(.dateTime.weekday(.wide)).uppercased())
                .font(.system(size: 12, weight: .heavy))
                .kerning(1)
                .opacity(0.7)
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                WidgetLogo(file: away.logoFile, fallback: away.abbrev, size: 40)
                Text("vs").font(.system(size: 14, weight: .bold)).opacity(0.6)
                WidgetLogo(file: home.logoFile, fallback: home.abbrev, size: 40)
            }
            Spacer(minLength: 0)
            let time = Self.time(game.start)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(time.clock)
                    .font(.system(size: 50, weight: .black, design: .rounded).monospacedDigit())
                if let half = time.half {
                    Text(half).font(.system(size: 16, weight: .heavy)).opacity(0.8)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            Text("\(away.abbrev) at \(home.abbrev)\(game.network.map { " · \($0)" } ?? "")")
                .font(.system(size: 13, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .opacity(0.8)
        }
        .padding(12)
    }

    /// "4:42" and "PM", in the phone's own 12 or 24 hour style.
    static func time(_ date: Date) -> (clock: String, half: String?) {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("jmm")
        let text = f.string(from: date)
        let marks = [f.amSymbol, f.pmSymbol].compactMap { $0 }.filter { text.contains($0) }
        guard let mark = marks.first else { return (text, nil) }
        let clock = text.replacingOccurrences(of: mark, with: "").trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{202F}")))
        return (clock, mark)
    }

    // MARK: - Races and tournaments

    private func field(_ game: WidgetGames.Game) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                StatusCapsule(game: game)
                Spacer(minLength: 0)
            }
            Text(game.title)
                .font(.system(size: 17, weight: .heavy))
                .lineLimit(2)
                .minimumScaleFactor(0.7)
            if let leader = game.board?.first, !game.isHidden {
                Spacer(minLength: 0)
                Text(leader.name)
                    .font(.system(size: 15, weight: .bold))
                    .lineLimit(1)
                    .opacity(0.8)
                Text(leader.score)
                    .font(.system(size: 40, weight: .black, design: .rounded).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
            } else {
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
    }
}
