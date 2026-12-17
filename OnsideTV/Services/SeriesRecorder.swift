import Foundation
import Observation

/// Records every airing of a show on one channel, set from the guide.
///
/// New episodes only: an airing of an episode already recorded is skipped,
/// when the guide says which episode it is. Without that, every airing is
/// recorded. The newest few are kept, like auto-record, and each finished
/// one beyond that takes the place of the oldest.
@Observable
@MainActor
final class SeriesRecorder {
    static let shared = SeriesRecorder()
    nonisolated static let key = "seriesRecordings"
    nonisolated static let skippedKey = "seriesSkipped"

    /// How far ahead airings are put on the schedule.
    nonisolated static let lookAhead: TimeInterval = 36 * 3600
    nonisolated static let startEarly: TimeInterval = 60
    nonisolated static let endLate: TimeInterval = 2 * 60

    struct Series: Codable, Identifiable, Hashable {
        let id: UUID
        var title: String
        var channelID: Int
        var channelName: String
        var channelIcon: String?
        var keep: Int = 3
        var created = Date()
        /// Episodes already recorded, so their repeats are skipped.
        var episodes: [String] = []
    }

    private(set) var series: [Series] = []
    /// Airings removed from the schedule by hand: "<series>|<end>".
    @ObservationIgnored private var skipped: [String]
    @ObservationIgnored private var timer: Timer?

    private init() {
        let d = UserDefaults.standard
        series = d.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Series].self, from: $0) } ?? []
        skipped = d.stringArray(forKey: Self.skippedKey) ?? []
    }

    func reload() {
        let d = UserDefaults.standard
        series = d.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Series].self, from: $0) } ?? []
        skipped = d.stringArray(forKey: Self.skippedKey) ?? []
        update()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(series), forKey: Self.key)
    }

    // MARK: - Matching

    /// The same show whatever the guide adds around its name: "New:",
    /// "(Live)", stray punctuation and case.
    nonisolated static func normalized(_ title: String) -> String {
        var t = title.lowercased()
        for prefix in ["new:", "new -", "live:", "premiere:"] where t.hasPrefix(prefix) {
            t.removeFirst(prefix.count)
        }
        for suffix in ["(new)", "(live)", "[new]", "*"] where t.hasSuffix(suffix) {
            t.removeLast(suffix.count)
        }
        let kept = t.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    func series(for title: String, channel: StreamChannel) -> Series? {
        let key = Self.normalized(title)
        return series.first { $0.channelID == channel.id && $0.title == key }
    }

    // MARK: - Choosing

    /// The airings to put on the schedule now.
    nonisolated static func due(_ programs: [EPGProgram], for show: Series, alreadySet: [(stop: Date, episode: String?)],
                                skipped: Set<String>, now: Date) -> [EPGProgram] {
        var wantedEpisodes = Set(show.episodes)
        for set in alreadySet { if let e = set.episode { wantedEpisodes.insert(e) } }
        var picked: [EPGProgram] = []
        for program in programs.sorted(by: { $0.start < $1.start }) {
            guard normalized(program.title) == show.title,
                  program.stop > now.addingTimeInterval(5 * 60),
                  program.start < now.addingTimeInterval(lookAhead),
                  !skipped.contains(skipKey(show.id, program.stop)),
                  // By the end: one set after the start begins later than it.
                  !alreadySet.contains(where: { abs($0.stop.timeIntervalSince(program.stop)) < 120 })
            else { continue }
            if let episode = program.episode {
                // A repeat of one it has, or one already on the schedule.
                guard wantedEpisodes.insert(episode).inserted else { continue }
            }
            picked.append(program)
        }
        return picked
    }

    nonisolated static func skipKey(_ id: UUID, _ stop: Date) -> String {
        "\(id.uuidString)|\(Int((stop.timeIntervalSince1970 / 60).rounded()))"
    }

    // MARK: - Changing

    func add(_ program: EPGProgram, channel: StreamChannel) {
        if series(for: program.title, channel: channel) != nil { return }
        let show = Series(id: UUID(), title: Self.normalized(program.title), channelID: channel.id,
                          channelName: channel.name, channelIcon: channel.icon)
        series.append(show)
        save()
        update()
    }

    /// Stops recording it. What was recorded stays, and so does what is
    /// already on the schedule unless `removeScheduled`.
    func remove(_ id: UUID, removeScheduled: Bool = true) {
        series.removeAll { $0.id == id }
        save()
        guard removeScheduled else { return }
        let manager = RecordingManager.shared
        for rec in manager.recordings where rec.seriesID == id && rec.status == .scheduled {
            manager.deleteRecording(rec, byUser: false)
        }
    }

    func setKeep(_ keep: Int, for id: UUID) {
        guard let i = series.firstIndex(where: { $0.id == id }) else { return }
        series[i].keep = max(1, min(keep, 20))
        save()
    }

    /// One taken off the schedule by hand is not put back.
    func skip(_ recording: Recording) {
        guard let id = recording.seriesID, recording.status == .scheduled else { return }
        skipped = Array((skipped + [Self.skipKey(id, recording.endTime.addingTimeInterval(-Self.endLate))]).suffix(300))
        UserDefaults.standard.set(skipped, forKey: Self.skippedKey)
    }

    // MARK: - Keeping up

    /// Every ten minutes while the app runs, and whenever it is asked.
    func startWatching() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { _ in
            Task { @MainActor in SeriesRecorder.shared.update() }
        }
        update()
    }

    func update() {
        guard !series.isEmpty else { return }
        let manager = RecordingManager.shared
        let model = ChannelViewModel.shared
        let now = Date()
        var changed = false

        // Episodes that finished recording count as had.
        for index in series.indices {
            let had = manager.recordings.filter {
                $0.seriesID == series[index].id && $0.status == .completed && $0.episode != nil
            }.compactMap(\.episode)
            let new = had.filter { !series[index].episodes.contains($0) }
            if !new.isEmpty {
                series[index].episodes = Array((series[index].episodes + new).suffix(500))
                changed = true
            }
        }
        if changed { save() }

        let skippedSet = Set(skipped)
        for show in series {
            guard let channel = model.channels.first(where: { $0.id == show.channelID })
                    ?? model.channels.first(where: { $0.name == show.channelName }) else { continue }
            let alreadySet = manager.recordings
                .filter { $0.channelName == channel.name && ($0.status == .scheduled || $0.status == .recording) }
                .map { (stop: $0.seriesID != nil ? $0.endTime.addingTimeInterval(-Self.endLate) : $0.endTime,
                        episode: $0.seriesID == show.id ? $0.episode : nil) }
            let category = model.categories.first { $0.id == channel.categoryID }
            for program in Self.due(model.schedule(for: channel), for: show, alreadySet: alreadySet,
                                    skipped: skippedSet, now: now) {
                manager.scheduleRecording(
                    channel: channel,
                    startTime: max(program.start.addingTimeInterval(-Self.startEarly), now),
                    endTime: program.stop.addingTimeInterval(Self.endLate),
                    programTitle: program.title,
                    programDescription: program.description,
                    category: .guess(channel: channel, category: category, program: program),
                    seriesID: show.id,
                    episode: program.episode)
            }
        }
        removeSurplus()
    }

    /// The oldest finished ones beyond how many to keep.
    nonisolated static func surplus(_ recordings: [Recording], series id: UUID, keep: Int) -> [Recording] {
        let done = recordings.filter { $0.seriesID == id && $0.status == .completed }
            .sorted { $0.startTime > $1.startTime }
        return Array(done.dropFirst(keep))
    }

    private func removeSurplus() {
        let manager = RecordingManager.shared
        let playing = PlayerEngine.shared.hasOpenStream ? PlayerEngine.shared.currentURL?.lastPathComponent : nil
        for show in series {
            for old in Self.surplus(manager.recordings, series: show.id, keep: show.keep)
            where playing?.hasPrefix(old.id.uuidString) != true {
                manager.deleteRecording(old, byUser: false)
            }
        }
    }

    /// What is on the schedule for a series.
    func upcoming(_ id: UUID) -> [Recording] {
        RecordingManager.shared.recordings.filter { $0.seriesID == id && ($0.status == .scheduled || $0.status == .recording) }
            .sorted { $0.startTime < $1.startTime }
    }

    func kept(_ id: UUID) -> Int {
        RecordingManager.shared.recordings.filter { $0.seriesID == id && $0.status == .completed }.count
    }
}
