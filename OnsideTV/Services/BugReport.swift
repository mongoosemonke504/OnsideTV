import Foundation
import UIKit

// MARK: - The app's log

/// Every `print` in the app comes through here: it still goes to the Xcode
/// console, and it is also kept in a small file so a bug report can include
/// what happened before the problem. Defined at module level, it stands in
/// for Swift's own `print` everywhere in the app without changing any caller.
nonisolated func print(_ items: Any..., separator: String = " ", terminator: String = "\n") {
    let line = items.map { "\($0)" }.joined(separator: separator)
    Swift.print(line, terminator: terminator)
    AppLog.append(line)
}

nonisolated enum AppLog {
    private static let queue = DispatchQueue(label: "tv.onside.applog", qos: .utility)
    /// Plenty for the last few sessions; trimmed back when it grows past this.
    private static let maxBytes = 400_000
    private static let keepBytes = 150_000
    nonisolated(unsafe) private static var handle: FileHandle?

    static var fileURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("app-log.txt")
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    static func append(_ line: String) {
        let now = Date()
        queue.async {
            if handle == nil { open() }
            let text = "\(stamp.string(from: now)) \(line)\n"
            if let data = text.data(using: .utf8) { try? handle?.write(contentsOf: data) }
        }
    }

    /// Marks a new launch, so a report shows where each session began.
    static func startSession() {
        let info = Bundle.main.infoDictionary
        append("── Launch: Onside TV \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?")), iOS \(UIDevice.current.systemVersion)")
    }

    private static func open() {
        let fm = FileManager.default
        let url = fileURL
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        // Too big: keep only the newest part.
        if let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int), size > maxBytes,
           let data = try? Data(contentsOf: url) {
            try? Data(data.suffix(keepBytes)).write(to: url)
        }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    /// The last `lines` lines written.
    static func tail(_ lines: Int) -> [String] {
        queue.sync {
            try? handle?.synchronize()
            guard let data = try? Data(contentsOf: fileURL), let text = String(data: data.suffix(120_000), encoding: .utf8) else { return [] }
            return Array(text.split(separator: "\n", omittingEmptySubsequences: true).suffix(lines).map(String.init))
        }
    }
}

// MARK: - The report

@MainActor
enum BugReport {
    static let repo = "mongoosemonke504/OnsideTV"
    /// GitHub turns away addresses much longer than this.
    static let maxURLLength = 7_500

    /// Logins, passwords and personal addresses taken out of `text`.
    static func scrub(_ text: String, secrets: [String]) -> String {
        var out = text
        for secret in secrets where secret.count >= 3 {
            out = out.replacingOccurrences(of: secret, with: "•••")
        }
        // Xtream-style paths and query strings that carry a login.
        let patterns = [
            #"(?i)(username|password|user|pass|token|key)=[^&\s"']+"#,
            #"(?i)/(live|movie|series|timeshift)/[^/\s]+/[^/\s]+/"#,
            #"[A-Z0-9a-z._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#
        ]
        let replacements = ["$1=•••", "/$1/•••/•••/", "•••@•••"]
        for (pattern, replacement) in zip(patterns, replacements) {
            out = out.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return out
    }

    private static var secrets: [String] {
        AccountManager.shared.accounts.flatMap { account in
            [account.username, account.password, URL(string: account.url)?.host, account.url].compactMap { $0 }
        }
        .sorted { $0.count > $1.count }
    }

    static var deviceModel: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// What's useful to know about the setup, without anything personal.
    static func details() -> [String] {
        let info = Bundle.main.infoDictionary
        let vm = ChannelViewModel.shared
        let kinds = AccountManager.shared.accounts.map { ($0.username?.isEmpty == false) ? "Xtream" : "M3U" }
        return [
            "App: \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))",
            "iOS: \(UIDevice.current.systemVersion)",
            "Device: \(deviceModel)",
            "Playlists: \(kinds.isEmpty ? "none" : kinds.joined(separator: ", "))",
            "Channels: \(vm.channels.count), guide channels: \(vm.epgData.count)",
        ]
    }

    /// The issue's text: what the user wrote, the setup, and as much of the
    /// recent log as fits in an address GitHub will take.
    static func body(description: String, includeLog: Bool) -> String {
        let head = """
        **What happened**
        \(description.isEmpty ? "_No description_" : description)

        **Details**
        \(details().map { "- \($0)" }.joined(separator: "\n"))
        """
        guard includeLog else { return head }
        let log = scrub(AppLog.tail(200).joined(separator: "\n"), secrets: secrets)
        var lines = log.split(separator: "\n").map(String.init)
        func assemble() -> String {
            head + "\n\n<details><summary>Recent log</summary>\n\n```\n" + lines.joined(separator: "\n") + "\n```\n</details>"
        }
        var text = assemble()
        // Oldest lines go first until the address fits.
        while !lines.isEmpty, (url(title: "x", body: text)?.absoluteString.count ?? .max) > maxURLLength {
            lines.removeFirst(max(1, lines.count / 8))
            text = assemble()
        }
        return lines.isEmpty ? head : text
    }

    static func url(title: String, body: String) -> URL? {
        var parts = URLComponents(string: "https://github.com/\(repo)/issues/new")
        parts?.queryItems = [
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "body", value: body),
            URLQueryItem(name: "labels", value: "bug")
        ]
        return parts?.url
    }
}
