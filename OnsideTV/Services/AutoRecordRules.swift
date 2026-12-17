import Foundation

/// The decisions behind automatic recording, kept apart from everything that
/// acts on them.
nonisolated enum AutoRecordRules {
    /// How far ahead a game is put on the schedule. Guides rarely reach past
    /// this, and the channel comes from the guide.
    static let lookAhead: TimeInterval = 36 * 3600
    /// How long before an automatic recording the app is kept running for it.
    /// A team plays all season; holding the app awake between its games would
    /// cost more battery than the games themselves.
    static let awakeLead: TimeInterval = 12 * 3600
    static let plannedLength: TimeInterval = 3 * 3600
    /// However long a game goes on.
    static let longest: TimeInterval = 6 * 3600
    /// Left on after the result, as the stream runs behind the score.
    static let afterFinal: TimeInterval = 5 * 60

    static let spaceToStart: Int64 = 5_000_000_000
    static let spaceToContinue: Int64 = 1_000_000_000

    /// Whether a game should be on the schedule now.
    static func isDue(start: Date, state: String, turnedOn: Date, now: Date) -> Bool {
        // One already under way when the switch was flipped is left alone:
        // it is probably being watched, on what may be the only connection.
        state != "post" && start >= turnedOn && start < now.addingTimeInterval(lookAhead)
            && now < start.addingTimeInterval(plannedLength)
    }

    /// The new end for a game being recorded, or nil to leave it.
    static func newEnd(for recording: Recording, state: String, completed: Bool, now: Date) -> Date? {
        if state == "post" {
            // One he set himself runs for the time it was set to.
            guard completed, recording.autoTeam != nil else { return nil }
            let end = now.addingTimeInterval(afterFinal)
            return recording.endTime > end ? end : nil
        }
        guard recording.endTime.timeIntervalSince(now) < 10 * 60 else { return nil }
        let end = min(now.addingTimeInterval(20 * 60), recording.startTime.addingTimeInterval(longest))
        return end > recording.endTime ? end : nil
    }

    /// The finished automatic recordings of a team beyond the newest `keep`.
    /// Never one the user made.
    static func surplus(_ recordings: [Recording], team: String, keep: Int) -> [Recording] {
        Array(recordings.filter { $0.autoTeam == team && $0.status == .completed }
            .sorted { $0.startTime > $1.startTime }
            .dropFirst(max(1, keep)))
    }

    /// Whether the playlist has a connection free for one more recording then.
    static func hasRoom(_ recordings: [Recording], account: UUID?, start: Date, end: Date, limit: Int?) -> Bool {
        guard let limit, limit > 0, let account else { return true }
        return recordings.filter {
            ($0.status == .scheduled || $0.status == .recording) && $0.accountID == account
                && $0.startTime < end && $0.endTime > start
        }.count < limit
    }
}
