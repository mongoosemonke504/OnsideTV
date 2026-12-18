import Foundation

/// One later airing found by Search: the show, and the channel to watch or
/// record it on.
nonisolated struct UpcomingAiring: Identifiable, Sendable {
    let channel: StreamChannel
    let program: EPGProgram
    /// How many channels carry it (HD, FHD, backup copies and the like).
    var copies: Int

    var id: String { "\(channel.id)|\(program.start.timeIntervalSince1970)|\(program.title)" }

    /// Favorites first, then the user's channel order, then the plainest name.
    static func bestChannel(_ channels: [StreamChannel], favorites: Set<Int>, order: [Int: Int]) -> StreamChannel {
        channels.min { a, b in
            let fa = favorites.contains(a.id), fb = favorites.contains(b.id)
            if fa != fb { return fa }
            let oa = order[a.id] ?? .max, ob = order[b.id] ?? .max
            if oa != ob { return oa < ob }
            return a.name.count < b.name.count
        }!
    }

    /// One row per show and start time, soonest first. Two guides often list
    /// the same channel under different ids, so the merge is by title and
    /// time, keeping the best channel and adding up the copies.
    static func merged(_ airings: [UpcomingAiring], favorites: Set<Int>, order: [Int: Int], cap: Int) -> [UpcomingAiring] {
        var byKey: [String: UpcomingAiring] = [:]
        for airing in airings {
            let key = "\(airing.program.title.lowercased())|\(Int(airing.program.start.timeIntervalSince1970 / 60))"
            if var known = byKey[key] {
                let best = bestChannel([known.channel, airing.channel], favorites: favorites, order: order)
                known = UpcomingAiring(channel: best, program: best.id == known.channel.id ? known.program : airing.program,
                                       copies: known.copies + airing.copies)
                byKey[key] = known
            } else {
                byKey[key] = airing
            }
        }
        return Array(byKey.values.sorted { a, b in
            if a.program.start != b.program.start { return a.program.start < b.program.start }
            return a.program.title < b.program.title
        }.prefix(cap))
    }
}
