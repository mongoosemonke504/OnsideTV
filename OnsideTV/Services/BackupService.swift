import Foundation
import CommonCrypto
import CryptoKit

/// Saves everything the user has set up into one file, and puts it back.
///
/// A sideloaded app sometimes has to be deleted and installed again, and that
/// takes every playlist, favourite and setting with it. The file carries the
/// playlist logins too, so all of it is encrypted with a password the user
/// picks; nothing in it can be read, or put back, without that password.
enum BackupService {

    enum Failure: LocalizedError {
        case notABackup
        case newerVersion
        case wrongPassword
        case couldNotSave

        var errorDescription: String? {
            switch self {
            case .notABackup:
                return String(localized: "That file isn't an Onside TV backup.")
            case .newerVersion:
                return String(localized: "That backup was made by a newer version of Onside TV. Update the app, then try again.")
            case .wrongPassword:
                return String(localized: "That password doesn't open this backup. Check it and try again.")
            case .couldNotSave:
                return String(localized: "The backup couldn't be made. Try again.")
            }
        }
    }

    /// What a backup holds once it is open.
    nonisolated struct Contents: Codable, Sendable {
        var created: Date
        var accounts: [Account]
        var activeAccountID: UUID?
        /// The saved settings, as a property list.
        var settings: Data
    }

    /// What is written to disk. Only `sealed` says anything about the user.
    nonisolated private struct Envelope: Codable, Sendable {
        var format: String
        var version: Int
        var salt: Data
        var rounds: Int
        var sealed: Data
    }

    nonisolated private static let format = "onside-tv-backup"
    nonisolated private static let version = 1
    nonisolated private static let rounds = 600_000
    static let minimumPasswordLength = 6

    // MARK: - What is saved

    /// The settings worth keeping. A list of what goes in rather than what
    /// stays out: caches, download times and anything else tied to this
    /// install must not follow the user onto the next one. Add a new
    /// setting's key here when it is something the user chose.
    private static let settingKeys: [String] = ChannelViewModel.channelKeyedSettings + [
        // Channels and the home screen
        "renamedCategories", "categoryColors", "savedCategories", "excludedSportsIDs",
        "sportsConfigs", "homeRowOrder", "recentQueries", "preferredLanguage",
        "preferredQuality", "hapticsEnabled",
        // Sports
        "favoriteTeamIDs", "favoriteTeamOrder", "favoriteLeagueKeys", "favoriteLeagueOrder",
        "pinnedGameIDs", "hiddenScoreGameIDs", "sportTabOrder", "hiddenSportTabs",
        "renamedSportTabs", "collapsedSportSections",
        GameAlerts.startingKey, GameAlerts.scoringKey, GameAlerts.finalKey, GameAlerts.keepAwakeKey,
        AutoRecorder.teamsKey, AutoRecorder.keepKey,
        HiddenScores.allKey, HiddenScores.revealedKey,
        AllGamesActivity.switchKey, SeriesRecorder.key, SeriesRecorder.skippedKey, ShowReminders.key, FavoriteFolders.key,
        ChannelViewModel.guideOverridesKey, ChannelViewModel.guideOriginalsKey,
        // Playback and looks
        "autoBuffer", "bufferTime", "suppressSecondConnectionWarning", "showSupportPopup",
        "customAccentHex", "accentColor", "featuredGlowStrength", "viewMode",
        "nebColor1", "nebColor2", "nebColor3",
        "nebX1", "nebY1", "nebX2", "nebY2", "nebX3", "nebY3"
    ]

    /// Says an M3U playlist's channels already use the ids they have now.
    /// Without it the favourites being restored could be taken for old ones.
    nonisolated private static func idsMovedKey(_ account: Account) -> String { "m3uStableIDs_\(account.id.uuidString)" }

    // MARK: - Making one

    static func makeBackup(password: String) async throws -> Data {
        let manager = AccountManager.shared
        let defaults = UserDefaults.standard
        // Only what has actually been set: `object(forKey:)` also answers
        // with the shipped defaults, which is harmless to keep.
        var settings: [String: Any] = [:]
        for key in settingKeys + manager.accounts.map(idsMovedKey) {
            if let value = defaults.object(forKey: key) { settings[key] = value }
        }
        guard let plist = try? PropertyListSerialization.data(fromPropertyList: settings, format: .binary, options: 0)
        else { throw Failure.couldNotSave }

        let contents = Contents(created: Date(), accounts: manager.accounts,
                                activeAccountID: manager.currentAccount?.id, settings: plist)
        return try await Task.detached(priority: .userInitiated) {
            try seal(contents, password: password)
        }.value
    }

    // MARK: - Opening one

    /// Whether this is a backup at all, so a wrong file is turned away before
    /// anyone is asked for its password.
    static func check(_ file: Data) throws { _ = try envelope(from: file) }

    static func open(_ file: Data, password: String) async throws -> Contents {
        try await Task.detached(priority: .userInitiated) {
            try unseal(file, password: password)
        }.value
    }

    // MARK: - Putting one back

    /// Replaces the playlists and settings on this phone with the backup's.
    /// Recordings already here are left alone.
    static func restore(_ contents: Contents) throws {
        guard let settings = (try? PropertyListSerialization.propertyList(from: contents.settings, format: nil)) as? [String: Any]
        else { throw Failure.notABackup }

        let defaults = UserDefaults.standard
        let allowed = settingKeys + contents.accounts.map(idsMovedKey)
        for key in allowed {
            // Something never set when the backup was made goes back to unset.
            if let value = settings[key] { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }

        // The backup brings its own favourites.
        defaults.removeObject(forKey: TeamSetupView.neededKey)

        // The settings before the accounts: changing the accounts starts the
        // channel load, which applies the renames and hidden flags as it goes.
        ScoreViewModel.shared.reloadSavedSettings()
        ChannelViewModel.shared.prepareForRestoredAccounts()
        AccountManager.shared.replaceAccounts(with: contents.accounts, active: contents.activeAccountID)
        GameAlerts.shared.settingsChanged()
        AutoRecorder.shared.reload()
        if !contents.accounts.isEmpty { defaults.set(true, forKey: "isLoggedIn") }
    }

    // MARK: - Encryption

    nonisolated private static func envelope(from file: Data) throws -> Envelope {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: file), envelope.format == format
        else { throw Failure.notABackup }
        guard envelope.version <= version else { throw Failure.newerVersion }
        // A damaged file mustn't be able to ask for hours of work.
        guard !envelope.salt.isEmpty, (1...5_000_000).contains(envelope.rounds) else { throw Failure.notABackup }
        return envelope
    }

    nonisolated static func seal(_ contents: Contents, password: String) throws -> Data {
        var salt = Data(count: 16)
        let status = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard status == errSecSuccess,
              let key = key(password: password, salt: salt, rounds: rounds),
              let plain = try? JSONEncoder().encode(contents),
              let sealed = try? AES.GCM.seal(plain, using: key).combined,
              let file = try? JSONEncoder().encode(Envelope(format: format, version: version, salt: salt, rounds: rounds, sealed: sealed))
        else { throw Failure.couldNotSave }
        return file
    }

    nonisolated static func unseal(_ file: Data, password: String) throws -> Contents {
        let envelope = try envelope(from: file)
        guard let box = try? AES.GCM.SealedBox(combined: envelope.sealed),
              let key = key(password: password, salt: envelope.salt, rounds: envelope.rounds)
        else { throw Failure.notABackup }
        // The seal only opens with the right key, so this is the password check.
        guard let plain = try? AES.GCM.open(box, using: key) else { throw Failure.wrongPassword }
        guard let contents = try? JSONDecoder().decode(Contents.self, from: plain) else { throw Failure.notABackup }
        return contents
    }

    /// PBKDF2, slow on purpose: it makes guessing the password expensive.
    nonisolated private static func key(password: String, salt: Data, rounds: Int) -> SymmetricKey? {
        // The same letters can be typed as different bytes (é as one character
        // or two), depending on the keyboard.
        let secret = Array(password.precomposedStringWithCanonicalMapping.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = secret.withUnsafeBytes { secretBytes in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                     secretBytes.bindMemory(to: CChar.self).baseAddress, secret.count,
                                     saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(rounds),
                                     &derived, derived.count)
            }
        }
        return status == kCCSuccess ? SymmetricKey(data: derived) : nil
    }
}
