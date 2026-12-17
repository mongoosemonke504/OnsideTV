import AppIntents
import Foundation

// Siri and Shortcuts: play a channel, play the last one, hear your games,
// and record the next one. They run in the app; the ones that play open it.

// MARK: - Channels

struct ChannelEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Channel"
    static let defaultQuery = ChannelQuery()

    let id: Int
    let name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct ChannelQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [Int]) async throws -> [ChannelEntity] {
        let channels = await SiriSupport.loadedChannels()
        let wanted = Set(identifiers)
        return channels.filter { wanted.contains($0.id) }.map(SiriSupport.entity)
    }

    /// Favorites first, then what was watched lately.
    @MainActor
    func suggestedEntities() async throws -> [ChannelEntity] {
        let vm = ChannelViewModel.shared
        _ = await SiriSupport.loadedChannels()
        let byID = Dictionary(vm.channels.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<Int>()
        let list = (vm.orderedFavoriteChannels() + vm.recentIDs.compactMap { byID[$0] })
            .filter { seen.insert($0.id).inserted }
        return list.prefix(40).map(SiriSupport.entity)
    }

    /// What was said, matched against channel names. Favorites and recent
    /// channels win over the rest of a big list.
    @MainActor
    func entities(matching string: String) async throws -> [ChannelEntity] {
        let channels = await SiriSupport.loadedChannels()
        let vm = ChannelViewModel.shared
        let ranked = SiriSupport.rank(channels.filter { !vm.hiddenIDs.contains($0.id) }, for: string,
                                      favorites: vm.favoriteIDs, recents: vm.recentIDs)
        return ranked.prefix(20).map(SiriSupport.entity)
    }
}

@MainActor
enum SiriSupport {
    static func entity(_ channel: StreamChannel) -> ChannelEntity {
        ChannelEntity(id: channel.id, name: channel.name)
    }

    /// The channel list, once the app has it (a Siri launch can arrive before).
    static func loadedChannels() async -> [StreamChannel] {
        let vm = ChannelViewModel.shared
        for _ in 0..<60 where vm.channels.isEmpty {
            try? await Task.sleep(for: .milliseconds(250))
        }
        return vm.channels
    }

    /// Channel names carry prefixes and tags ("US: ESPN 2 HD"); only the
    /// words that name the channel matter, and "two" is "2".
    nonisolated static func words(_ text: String, dropTags: Bool = false) -> [String] {
        let numbers = ["one": "1", "two": "2", "three": "3", "four": "4", "five": "5",
                       "six": "6", "seven": "7", "eight": "8", "nine": "9", "ten": "10"]
        let tags: Set<String> = ["hd", "fhd", "uhd", "sd", "4k", "hevc", "h265", "raw", "backup", "vip"]
        var list = text.lowercased()
            .replacingOccurrences(of: "&", with: " and ")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .map { numbers[$0] ?? $0 }
        guard dropTags else { return list }
        // A leading country code: "US", "UK", "CA".
        if list.count > 1, let first = list.first, first.count == 2, text.contains(":") || text.contains("|") {
            list.removeFirst()
        }
        return list.filter { !tags.contains($0) }
    }

    /// Best first: every spoken word in the name, then a name that is
    /// exactly what was said, a favorite, a recent channel, and the shortest.
    nonisolated static func rank(_ channels: [StreamChannel], for spoken: String,
                                 favorites: Set<Int>, recents: [Int]) -> [StreamChannel] {
        let said = words(spoken)
        let joinedSaid = said.joined()
        guard !said.isEmpty else { return [] }
        let recentRank = Dictionary(recents.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let scored: [(StreamChannel, Int)] = channels.compactMap { channel in
            let name = words(channel.name)
            let core = words(channel.name, dropTags: true)
            let all = said.allSatisfy { w in name.contains(w) }
            guard all || name.joined().contains(joinedSaid) else { return nil }
            var score = all ? 100 : 60
            if core == said || core.joined() == joinedSaid { score += 60 }
            if favorites.contains(channel.id) { score += 25 }
            if let r = recentRank[channel.id] { score += max(0, 15 - r) }
            score -= name.count
            return (channel, score)
        }
        return scored.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.name.count < $1.0.name.count }.map(\.0)
    }

    /// The followed games, with fresh scores.
    static func followedGames() async -> [(game: ESPNEvent, sport: SportType)] {
        await ScoreViewModel.shared.fetchScores(silent: true)
        return ScoreViewModel.shared.followedGames()
    }

    static func teamName(_ c: ESPNCompetitor?) -> String {
        c?.team?.shortDisplayName ?? c?.team?.displayName ?? c?.athlete?.displayName ?? "TBD"
    }

    /// One game as a sentence Siri can read.
    static func sentence(_ game: ESPNEvent) -> String {
        let away = game.awayCompetitor, home = game.homeCompetitor
        let a = teamName(away), h = teamName(home)
        let state = game.status.type.state
        let hidden = HiddenScores.shared.hides(game.id) || RecordingManager.shared.gameIDsBeingRecorded.contains(game.id)
        switch state {
        case "in":
            if hidden || game.isFieldEvent { return "\(a) at \(h) is on now, \(game.status.type.detail)." }
            return "\(a) \(away?.score ?? "0"), \(h) \(home?.score ?? "0"), \(game.status.type.detail)."
        case "post":
            if hidden || game.isFieldEvent { return "\(a) at \(h) has finished." }
            return "Final: \(a) \(away?.score ?? "0"), \(h) \(home?.score ?? "0")."
        default:
            let when = Calendar.current.isDateInToday(game.gameDate)
                ? game.gameDate.formatted(date: .omitted, time: .shortened)
                : game.gameDate.formatted(.dateTime.weekday(.wide).hour().minute())
            return game.isFieldEvent ? "\(game.shortName) starts at \(when)." : "\(a) at \(h), \(when)."
        }
    }
}

// MARK: - Play

struct PlayChannelIntent: AppIntent {
    static let title: LocalizedStringResource = "Play a Channel"
    static let description = IntentDescription("Opens Onside TV and plays a channel.")
    static let openAppWhenRun = true

    @Parameter(title: "Channel", requestValueDialog: "Which channel?")
    var channel: ChannelEntity

    init() {}
    init(channel: ChannelEntity) { self.channel = channel }

    static var parameterSummary: some ParameterSummary { Summary("Play \(\.$channel)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        ChannelViewModel.shared.openChannelFromOutside(id: channel.id)
        return .result()
    }
}

/// Also what the Control Center button and the Action button run.
struct PlayLastChannelIntent: AppIntent {
    static let title: LocalizedStringResource = "Play Last Channel"
    static let description = IntentDescription("Opens Onside TV on the channel you watched last.")
    static let openAppWhenRun = true

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        let vm = ChannelViewModel.shared
        if let id = vm.lastPlayedChannelID ?? vm.recentIDs.first {
            vm.openChannelFromOutside(id: id)
        }
        return .result()
    }
}

// MARK: - Games

struct ShowMyGamesIntent: AppIntent {
    static let title: LocalizedStringResource = "Show My Games"
    static let description = IntentDescription("Tells you the scores and start times of the games you follow.")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let followed = await SiriSupport.followedGames().map(\.game)
        let order = ["in": 0, "pre": 1, "post": 2]
        let games = followed
            .filter { $0.status.type.state != "post" || Date().timeIntervalSince($0.gameDate) < 12 * 3600 }
            .sorted { (order[$0.status.type.state] ?? 3, $0.gameDate) < (order[$1.status.type.state] ?? 3, $1.gameDate) }
        guard !games.isEmpty else {
            return .result(dialog: "None of your teams are playing today.")
        }
        let lines = games.prefix(5).map(SiriSupport.sentence)
        let more = games.count > 5 ? " And \(games.count - 5) more." : ""
        return .result(dialog: "\(lines.joined(separator: " "))\(more)")
    }
}

struct RecordNextGameIntent: AppIntent {
    static let title: LocalizedStringResource = "Record Next Game"
    static let description = IntentDescription("Records the next game you follow, on the channel showing it.")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let channels = ChannelViewModel.shared
        let manager = RecordingManager.shared
        let followed = await SiriSupport.followedGames().map(\.game)
        let next = followed
            .filter { $0.status.type.state == "in" || ($0.status.type.state == "pre" && $0.gameDate > Date().addingTimeInterval(-3600)) }
            .sorted { $0.gameDate < $1.gameDate }
        guard !next.isEmpty else {
            return .result(dialog: "None of your teams have a game coming up today.")
        }
        // The first one that isn't set to record already.
        guard let game = next.first(where: {
            channels.scheduledRecording(for: $0) == nil && !manager.gameIDsBeingRecorded.contains($0.id)
        }) else {
            return .result(dialog: "\(ChannelViewModel.recordingTitle(for: next[0])) is already set to record.")
        }
        let title = ChannelViewModel.recordingTitle(for: game)
        _ = await SiriSupport.loadedChannels()
        for _ in 0..<40 where channels.isLoading { try? await Task.sleep(for: .milliseconds(250)) }
        guard let channel = channels.resolveChannel(forGame: game) else {
            return .result(dialog: "I couldn't find a channel showing \(title) yet. Try again closer to the start.")
        }
        manager.scheduleRecording(
            channel: channel,
            startTime: max(game.gameDate, Date()),
            endTime: game.gameDate.addingTimeInterval(3 * 3600),
            programTitle: title,
            category: .sports,
            gameID: game.id)
        let when = game.status.type.state == "in" ? "now"
            : Calendar.current.isDateInToday(game.gameDate) ? "at \(game.gameDate.formatted(date: .omitted, time: .shortened))"
            : game.gameDate.formatted(.dateTime.weekday(.wide).hour().minute())
        return .result(dialog: "Recording \(title) on \(channel.name), \(when).")
    }
}

// MARK: - Phrases

extension SiriSupport {
    /// Teaches Siri the channel names ("Play ESPN in Onside TV") once the
    /// list is loaded.
    static func refreshPhrases() {
        Task {
            _ = await loadedChannels()
            OnsideShortcuts.updateAppShortcutParameters()
        }
    }
}

struct OnsideShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PlayChannelIntent(), phrases: [
            "Play \(\.$channel) in \(.applicationName)",
            "Watch \(\.$channel) in \(.applicationName)",
            "Play \(\.$channel) on \(.applicationName)",
            "Watch \(\.$channel) on \(.applicationName)",
            "Play a channel in \(.applicationName)",
            "Watch a channel on \(.applicationName)"
        ], shortTitle: "Play a Channel", systemImageName: "play.tv")
        AppShortcut(intent: PlayLastChannelIntent(), phrases: [
            "Play my last channel in \(.applicationName)",
            "Play my last channel on \(.applicationName)",
            "Resume \(.applicationName)",
            "Open my last channel in \(.applicationName)"
        ], shortTitle: "Last Channel", systemImageName: "arrow.uturn.backward.circle")
        AppShortcut(intent: ShowMyGamesIntent(), phrases: [
            "Show my games in \(.applicationName)",
            "Show my games on \(.applicationName)",
            "What are my scores in \(.applicationName)",
            "How are my teams doing in \(.applicationName)",
            "\(.applicationName) scores"
        ], shortTitle: "My Games", systemImageName: "sportscourt")
        AppShortcut(intent: RecordNextGameIntent(), phrases: [
            "Record my next game in \(.applicationName)",
            "Record my next game on \(.applicationName)",
            "Record the next game in \(.applicationName)"
        ], shortTitle: "Record Next Game", systemImageName: "record.circle")
    }
}
