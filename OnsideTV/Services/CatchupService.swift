import Foundation

extension Notification.Name {
    /// A past show started playing; carries its start as the object.
    static let nebuloCatchupStarted = Notification.Name("nebuloCatchupStarted")
}

/// A show the provider has kept.
struct CatchupShow: Identifiable, Hashable {
    let id: String
    let title: String
    let description: String?
    let start: Date
    let stop: Date

    var asProgram: EPGProgram { EPGProgram(channelID: "", title: title, description: description, start: start, stop: stop) }
}

/// Playing shows that have already aired, on providers that keep them.
///
/// Only for providers that use the usual Xtream layout, which is where a
/// channel's "catch-up" flag comes from. The provider lists what it has kept
/// for each channel, and plays a show from an address naming its start in
/// the server's own time, so that time zone is worked out from the list.
@MainActor
final class CatchupService {
    static let shared = CatchupService()

    struct Line {
        let server: String
        let user: String
        let pass: String
        let streamID: String
        /// As they appear in a stream address, already escaped.
        let rawUser: String
        let rawPass: String
    }

    private var lists: [Int: (at: Date, shows: [CatchupShow])] = [:]
    /// Seconds the server's clock is ahead of UTC, for each server.
    private var offsets: [String: TimeInterval]
    /// Where each catch-up address starts, for the player's progress bar.
    private var starts: [String: Date] = [:]

    private static let offsetsKey = "catchupServerOffsets"

    private init() {
        offsets = UserDefaults.standard.dictionary(forKey: Self.offsetsKey) as? [String: TimeInterval] ?? [:]
    }

    nonisolated static func line(for channel: StreamChannel) -> Line? {
        guard let url = URL(string: channel.streamURL), let scheme = url.scheme, let host = url.host else { return nil }
        // Still escaped: the stream address is built from the same pieces.
        let parts = url.path(percentEncoded: true).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 4, parts[parts.count - 4] == "live" else { return nil }
        let prefix = parts.dropLast(4).joined(separator: "/")
        let port = url.port.map { ":\($0)" } ?? ""
        let server = "\(scheme)://\(host)\(port)" + (prefix.isEmpty ? "" : "/\(prefix)")
        let rawUser = parts[parts.count - 3], rawPass = parts[parts.count - 2]
        let streamID = parts[parts.count - 1].components(separatedBy: ".").first ?? ""
        guard !streamID.isEmpty else { return nil }
        return Line(server: server, user: rawUser.removingPercentEncoding ?? rawUser, pass: rawPass.removingPercentEncoding ?? rawPass,
                    streamID: streamID, rawUser: rawUser, rawPass: rawPass)
    }

    func isAvailable(_ channel: StreamChannel) -> Bool {
        channel.hasArchive && Self.line(for: channel) != nil
    }

    /// How far back the provider keeps this channel.
    func window(_ channel: StreamChannel) -> TimeInterval {
        Double(max(channel.archiveDays ?? 1, 1)) * 86400
    }

    /// Whether a show from the guide can be played from its start.
    func canPlay(_ channel: StreamChannel, start: Date, stop: Date, now: Date = Date()) -> Bool {
        guard isAvailable(channel), start < now.addingTimeInterval(-60) else { return false }
        if let list = lists[channel.id]?.shows, !list.isEmpty {
            return list.contains { abs($0.start.timeIntervalSince(start)) < 120 } || start > now.addingTimeInterval(-3 * 3600)
        }
        return start > now.addingTimeInterval(-window(channel))
    }

    // MARK: - The provider's list

    private struct Listing: Decodable {
        let id: String?
        let title: String?
        let description: String?
        let start: String?
        let startStamp: Double?
        let stopStamp: Double?
        let hasArchive: Bool

        enum CodingKeys: String, CodingKey {
            case id, title, description, start, startStamp = "start_timestamp", stopStamp = "stop_timestamp", hasArchive = "has_archive"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func text(_ key: CodingKeys) -> String? {
                (try? c.decodeIfPresent(String.self, forKey: key)) ?? (try? c.decodeIfPresent(Int.self, forKey: key)).flatMap { $0.map(String.init) }
            }
            func number(_ key: CodingKeys) -> Double? {
                (try? c.decodeIfPresent(Double.self, forKey: key)) ?? text(key).flatMap(Double.init)
            }
            id = text(.id)
            title = text(.title)
            description = text(.description)
            start = text(.start)
            startStamp = number(.startStamp)
            stopStamp = number(.stopStamp)
            hasArchive = number(.hasArchive) == 1
        }
    }

    private struct Table: Decodable { let epg_listings: [Listing]? }

    nonisolated private static func unbase64(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        guard let data = Data(base64Encoded: text, options: .ignoreUnknownCharacters),
              let decoded = String(data: data, encoding: .utf8) else { return text }
        let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated private static let serverClock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    /// The shows kept for a channel, newest first.
    func shows(for channel: StreamChannel, refresh: Bool = false) async -> [CatchupShow] {
        if !refresh, let cached = lists[channel.id], Date().timeIntervalSince(cached.at) < 600 { return cached.shows }
        guard isAvailable(channel), let line = Self.line(for: channel),
              var parts = URLComponents(string: "\(line.server)/player_api.php") else { return [] }
        // Escaped by hand: left alone, a "+" in a password reads as a space.
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        func escaped(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: safe) ?? text }
        parts.percentEncodedQuery = "username=\(escaped(line.user))&password=\(escaped(line.pass))&action=get_simple_data_table&stream_id=\(escaped(line.streamID))"
        guard let url = parts.url,
              let (data, _) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 15)),
              let table = try? JSONDecoder().decode(Table.self, from: data) else { return lists[channel.id]?.shows ?? [] }

        let listings = table.epg_listings ?? []
        // The server writes start times in its own zone beside the true moment.
        if let sample = listings.first(where: { $0.start != nil && $0.startStamp != nil }),
           let local = Self.serverClock.date(from: sample.start ?? ""), let stamp = sample.startStamp {
            let offset = ((local.timeIntervalSince1970 - stamp) / 900).rounded() * 900
            if offsets[line.server] != offset {
                offsets[line.server] = offset
                UserDefaults.standard.set(offsets, forKey: Self.offsetsKey)
            }
        }
        let now = Date()
        let shows = listings.compactMap { item -> CatchupShow? in
            guard item.hasArchive, let a = item.startStamp, let b = item.stopStamp, b > a else { return nil }
            let start = Date(timeIntervalSince1970: a), stop = Date(timeIntervalSince1970: b)
            guard start < now.addingTimeInterval(-60) else { return nil }
            return CatchupShow(id: item.id ?? "\(Int(a))", title: Self.unbase64(item.title) ?? "Untitled",
                               description: Self.unbase64(item.description), start: start, stop: stop)
        }
        .sorted { $0.start > $1.start }
        lists[channel.id] = (now, shows)
        return shows
    }

    /// The kept show airing at a moment, from the list fetched last.
    func show(on channel: StreamChannel, at date: Date) -> CatchupShow? {
        lists[channel.id]?.shows.first { $0.start <= date && date < $0.stop }
    }

    // MARK: - Playing

    /// The address that plays a channel from `start`, for as long as the show
    /// runs. Nil for a channel without catch-up.
    func url(for channel: StreamChannel, from start: Date, to stop: Date) async -> URL? {
        guard let line = Self.line(for: channel) else { return nil }
        // The server's zone is learned from its list, the first time.
        if offsets[line.server] == nil, channel.hasArchive { _ = await shows(for: channel) }
        let offset = offsets[line.server] ?? 0
        let minutes = max(1, Int((max(stop.timeIntervalSince(start), 60) / 60).rounded(.up)))
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd:HH-mm"
        let stamp = f.string(from: start.addingTimeInterval(offset))
        guard let url = URL(string: "\(line.server)/timeshift/\(line.rawUser)/\(line.rawPass)/\(minutes)/\(stamp)/\(line.streamID).ts") else { return nil }
        starts[url.absoluteString] = start
        return url
    }

    func start(of url: URL) -> Date? { starts[url.absoluteString] }

    /// A past show picked from the Guide, played once the player opens.
    struct Pending { let channelID: Int; let start: Date; let stop: Date }
    var pending: Pending?

    /// Takes the Guide's pick for this channel, if it is still fresh.
    func takePending(for channel: StreamChannel) -> Pending? {
        defer { pending = nil }
        guard let pending, pending.channelID == channel.id else { return nil }
        return pending
    }

    /// Plays a past show in the open player.
    func play(_ channel: StreamChannel, from start: Date, to stop: Date) {
        Task {
            guard let url = await url(for: channel, from: start, to: stop) else { return }
            PlayerEngine.shared.play(url: url)
            NotificationCenter.default.post(name: .nebuloCatchupStarted, object: start)
        }
    }
}
