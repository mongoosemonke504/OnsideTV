import SwiftUI
import Combine
import UIKit
import CryptoKit

/// Holds transient EPG-update progress state in its own ObservableObject so that
/// high-frequency progress publishes (10 fps timer) only cause the tiny loading
/// banner to re-render — never the main channel list or category views.
final class EPGLoadingState: ObservableObject {
    @Published fileprivate(set) var progress: Double = 0
}

@MainActor
class ChannelViewModel: ObservableObject {
    static let shared = ChannelViewModel()
    
    @Published var categories: [StreamCategory] = []
    @Published var channels: [StreamChannel] = [] {
        didSet { resolvedEPGIDCache.removeAll(keepingCapacity: true) }
    }
    @Published var isLoading = true
    @Published var errorMessage: String? = nil
    
    
    @Published var filteredEPGChannels: [StreamChannel] = []
    /// Search: later airings whose title matches, soonest first.
    @Published var filteredUpcoming: [UpcomingAiring] = []
    @Published var filteredNameChannels: [StreamChannel] = []
    @Published var filteredCategories: [StreamCategory] = []
    @Published var recentQueries: [String] = []
    
    @Published var searchText: String = "" {
        didSet {
            performSearch()
        }
    }
    @Published var isSearching: Bool = false
    @Published var sportsConfigs: [SportConfig] = []
    @Published var sportsChannels: [String: [StreamChannel]] = [:]
    @Published var favoriteIDs: Set<Int> = []
    @Published var hiddenIDs: Set<Int> = []
    @Published var excludedSportsIDs: Set<Int> = []
    @Published var recentIDs: [Int] = []
    @Published var showRenameAlert = false
    @Published var renameInput = ""
    @Published var channelToAutoPlay: StreamChannel? = nil
    /// A channel tapped on the Home Screen widget, for the main screen to play.
    @Published var channelFromOutside: StreamChannel? = nil
    private var outsideRequest: Task<Void, Never>?
    @Published var multiViewSlots: [StreamChannel?] = [nil, nil, nil, nil]
    @Published var triggerMultiView = false
    @Published var multiViewModeActive = false
    @Published var showNoStreamsAlert = false
    /// A game search found leads but nothing that is provably the game.
    @Published var showGameNotFoundAlert = false
    @Published var suggestedChannels: [StreamChannel] = []
    @Published var showSelectionSheet = false
    @Published var isSearchingGame = false
    @Published var lastPlayedChannelID: Int? = nil
    @Published var lastSelectedHomeID: Int? = nil
    @Published var lastSourceCategory: StreamCategory? = nil
    @Published var scrollRestoreTrigger = UUID()
    @Published var draggingChannel: StreamChannel? = nil
    @Published var miniPlayerChannel: StreamChannel? = nil {
        didSet { if miniPlayerChannel == nil { miniPlayerRecording = nil } }
    }
    /// The recording behind `miniPlayerChannel`, when what was minimised was a
    /// recording rather than a live channel. Set BEFORE the channel. Expanding
    /// the mini player then brings back the recording player — with its
    /// programme name, description and scrubber — instead of a live player
    /// opened on the recording's file, which had nothing to say about it and
    /// drew a live guide bar over it. Cleared with the channel.
    var miniPlayerRecording: Recording? = nil
    @Published var currentTime: Date = Date() {
        didSet { invalidateProgramCaches() }
    }
    
    
    @Published var manualChannelOrder: [Int] = []
    
    
    @Published var epgData: [String: [EPGProgram]] = [:] {
        didSet {
            invalidateEPGLookupCaches()
            epgCoverageCache = nil
        }
    }
    private var epgNameMap: [String: String] = [:] {
        didSet { invalidateEPGLookupCaches() }
    }

    // MARK: - EPG lookup memoisation
    //
    // `getCurrentProgram(for:)` is the single most-called function in the app:
    // roughly forty call sites, nearly all of them inside row bodies, and
    // several rows ask for the same channel two or three times in ONE body
    // evaluation ("is something live?", then the title, then the description).
    // Uncached each of those calls ran `NameCleaner.clean` — twenty-six
    // case-insensitive `range(of:)` searches and a handful of String
    // allocations — and then linearly scanned a whole day of programmes.
    // Multiplied by the visible rows and repeated on every frame of a scroll,
    // that alone kept a core busy and is what made the phone warm up just
    // browsing.
    //
    // Two caches replace it, both pure memoisation — same answers, computed
    // once:
    //  • `resolvedEPGIDCache` — channel id → guide id. This is the expensive
    //    half (the name cleaning) and only depends on the channel list and the
    //    guide, so it survives the 30-second clock tick.
    //  • `currentProgramCache` — guide id → what is on now. Depends on the
    //    clock, so it is dropped on each tick.
    private var resolvedEPGIDCache: [Int: String?] = [:]
    private var currentProgramCache: [String: EPGProgram?] = [:]
    private var nextProgramCache: [String: EPGProgram?] = [:]

    /// Guide data changed underneath us — every memoised answer is suspect.
    private func invalidateEPGLookupCaches() {
        resolvedEPGIDCache.removeAll(keepingCapacity: true)
        currentProgramCache.removeAll(keepingCapacity: true)
        nextProgramCache.removeAll(keepingCapacity: true)
    }

    /// The clock moved — which programme is on has changed, but the channel →
    /// guide-id mapping has not.
    private func invalidateProgramCaches() {
        currentProgramCache.removeAll(keepingCapacity: true)
        nextProgramCache.removeAll(keepingCapacity: true)
    }
    /// Pre-computed curated carousel — one live channel per broad genre group.
    /// Populated on a background thread before isLoading flips to false so the
    /// home screen never has to compute this on first render.
    @Published var featuredChannels: [StreamChannel] = []
    /// The best-known networks this playlist carries, most-watched first —
    /// ranked once alongside the featured picks, never re-derived per render.
    @Published var popularChannels: [StreamChannel] = []

    /// Channels the user has PINNED to the hero carousel. Empty means the
    /// automatic picks; anything here replaces them wholesale, in this order.
    @Published var customHeroIDs: [Int] = [] {
        didSet {
            guard customHeroIDs != oldValue else { return }
            if let d = try? JSONEncoder().encode(customHeroIDs) {
                UserDefaults.standard.set(d, forKey: settingsPrefix + "customHeroIDs")
            }
        }
    }

    func toggleHeroChannel(_ id: Int) {
        if let idx = customHeroIDs.firstIndex(of: id) { customHeroIDs.remove(at: idx) }
        else { customHeroIDs.append(id) }
    }

    /// The themed rows of big cards, in the order the home screen shows them.
    @Published var spotlightGroups: [SpotlightGroup] = []

    /// One themed row of big cards.
    struct SpotlightGroup: Identifiable, Sendable, Equatable {
        let id: String
        let title: String
        let channels: [StreamChannel]
    }

    // MARK: - Home section order

    /// One section of the home page below the hero — either a category shelf or
    /// a row of big cards. Exists so the order can be stored as a plain list of
    /// ids and reordered on a settings screen.
    struct HomeSection: Identifiable, Hashable, Sendable {
        let id: String
        let title: String
        let isSpotlight: Bool
    }

    /// The user's chosen section order, as `HomeSection` ids. EMPTY means "the
    /// natural order" — which is the shipping default, so a fresh install and a
    /// user who has reset both get the interleave below with nothing stored.
    @Published var homeRowOrder: [String] = []

    /// Ids for a category shelf and a big-card row. The home page builds its
    /// rows with these too, so an id means the same thing in both places.
    nonisolated static func homeSectionID(categoryID: Int) -> String { "c\(categoryID)" }
    nonisolated static func homeSectionID(spotlightID: String) -> String { "s\(spotlightID)" }

    /// The home page's NATURAL section order: category shelves in threes with a
    /// row of big cards dropped in after each three, and any big-card rows still
    /// owed at the end rather than dropped.
    func naturalHomeSections() -> [HomeSection] {
        var out: [HomeSection] = []
        var groups = spotlightGroups[...]
        var sinceSpotlight = 0
        for cat in categories where !cat.isHidden {
            // `renameCategory` writes straight into `categories`, so this is
            // already the name the shelf header shows.
            out.append(HomeSection(id: Self.homeSectionID(categoryID: cat.id),
                                   title: cat.name,
                                   isSpotlight: false))
            sinceSpotlight += 1
            if sinceSpotlight == 3, let group = groups.first {
                groups = groups.dropFirst()
                out.append(HomeSection(id: Self.homeSectionID(spotlightID: group.id),
                                       title: group.title,
                                       isSpotlight: true))
                sinceSpotlight = 0
            }
        }
        for group in groups {
            out.append(HomeSection(id: Self.homeSectionID(spotlightID: group.id),
                                   title: group.title,
                                   isSpotlight: true))
        }
        return out
    }

    /// `naturalHomeSections()` with the saved order applied.
    ///
    /// Sections the saved order knows about come first, in that order; anything
    /// it doesn't — a category the playlist grew, a themed row that only just
    /// finished computing — keeps its natural relative position on the end. So a
    /// new category appears rather than vanishing, and never silently displaces
    /// an arrangement the user set by hand.
    func orderedHomeSections() -> [HomeSection] {
        let natural = naturalHomeSections()
        guard !homeRowOrder.isEmpty else { return natural }
        var rank: [String: Int] = [:]
        for (index, id) in homeRowOrder.enumerated() where rank[id] == nil {
            rank[id] = index
        }
        let known = natural.filter { rank[$0.id] != nil }
            .sorted { (rank[$0.id] ?? 0) < (rank[$1.id] ?? 0) }
        let unknown = natural.filter { rank[$0.id] == nil }
        return known + unknown
    }

    /// Drag-to-reorder from the settings screen. Stores the FULL resolved order
    /// so sections that were only implied become explicit.
    func moveHomeSection(from source: IndexSet, to destination: Int) {
        var sections = orderedHomeSections()
        sections.move(fromOffsets: source, toOffset: destination)
        homeRowOrder = sections.map(\.id)
        saveHomeRowOrder()
    }

    /// Back to the shipping arrangement.
    func resetHomeSectionOrder() {
        homeRowOrder = []
        saveHomeRowOrder()
    }

    private func saveHomeRowOrder() {
        if let data = try? JSONEncoder().encode(homeRowOrder) {
            UserDefaults.standard.set(data, forKey: settingsPrefix + "homeRowOrder")
        }
    }

    /// The themes, in home-screen order, and the words that put a channel in
    /// one. Matched against the channel's CATEGORY name first (playlists group
    /// by exactly these) and its own name second.
    nonisolated static let spotlightThemes: [(id: String, title: String, keywords: [String])] = [
        ("sports", "Sports",  ["sport", "espn", "nfl", "nba", "mlb", "nhl", "golf", "tennis",
                               "soccer", "football", "ufc", "fight", "racing", "nascar", "f1"]),
        ("usa",    "USA",     ["usa", "united states", "america", "us |", "us -", "us:"]),
        ("news",   "News",    ["news", "cnn", "msnbc", "fox news", "bbc", "sky news"]),
        ("kids",   "Kids",    ["kid", "cartoon", "children", "disney", "nick", "family", "junior"]),
        ("latino", "Latino",  ["latino", "latin", "spanish", "espanol", "español", "mexico",
                               "univision", "telemundo", "deportes"]),
        ("247",    "24/7",    ["24/7", "24-7", "247 ", " 247", "24 7"])
    ]

    /// True only while `updateEPGFromURLs` is actually fetching. Distinct from
    /// `isUpdatingEPG`, which is the BANNER's state and is set by callers.
    private var epgFetchInFlight = false

    private var epgProgress: Double = 0          // internal only — not published
    @Published var isUpdatingEPG: Bool = false
    @Published var loadingStatus: String = "Loading..."
    @Published var categoryColors: [Int: String] = [:]
    private var lastFetchedEPGUrls: [URL] = []
    /// Which guide addresses the saved guide came from, kept between launches.
    /// Only a fingerprint, so the logins inside the addresses aren't stored
    /// twice. The list above starts empty at every launch, which made every
    /// launch look like a change of guide and download it again.
    private var savedEPGSourcesKey: String? {
        get { UserDefaults.standard.string(forKey: settingsPrefix + "epgSourcesKey") }
        set { UserDefaults.standard.set(newValue, forKey: settingsPrefix + "epgSourcesKey") }
    }
    private static func epgSourcesKey(_ urls: [URL]) -> String {
        let joined = urls.map(\.absoluteString).sorted().joined(separator: "\n")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    
    
    @Published var preferredLanguage: LanguagePreference = .english {
        didSet { 
            UserDefaults.standard.set(preferredLanguage.rawValue, forKey: settingsPrefix + "preferredLanguage")
            self.preResolvedCache.removeAll()
        }
    }
    @Published var hapticsEnabled: Bool = true {
        didSet { UserDefaults.standard.set(hapticsEnabled, forKey: settingsPrefix + "hapticsEnabled") }
    }
    @Published var preferredQuality: StreamQuality = .best {
        didSet { 
            UserDefaults.standard.set(preferredQuality.rawValue, forKey: settingsPrefix + "preferredQuality")
            self.preResolvedCache.removeAll()
        }
    }
    
    
    private var lastFullLoadTime: Date? {
        get {
            guard let interval = UserDefaults.standard.object(forKey: settingsPrefix + "lastFullLoadTime") as? TimeInterval else { return nil }
            return Date(timeIntervalSince1970: interval)
        }
        set {
            if let date = newValue {
                UserDefaults.standard.set(date.timeIntervalSince1970, forKey: settingsPrefix + "lastFullLoadTime")
            } else {
                UserDefaults.standard.removeObject(forKey: settingsPrefix + "lastFullLoadTime")
            }
        }
    }
    
    
    var activeAccountsMap: [UUID: Account] = [:]
    
    private var currentLoadTask: Task<Void, Never>? 
    private var currentLoadID: UUID?
    
    /// The guide is updated when it is this old, whatever else.
    static let epgMaxAge: TimeInterval = 48 * 3600
    /// Or sooner, once the listings run out within this long.
    static let epgMinAhead: TimeInterval = 24 * 3600
    /// Never sooner than this after the last update: a provider that only
    /// lists a few hours ahead would otherwise update on every open.
    static let epgMinGap: TimeInterval = 6 * 3600

    /// Whether the guide needs downloading again.
    ///
    /// It used to be twelve hours old, which for someone who opens the app
    /// once a day was every time. Now it goes by what the guide still covers:
    /// a guide that runs days ahead is kept until it has under a day left, or
    /// is two days old, so schedule changes still come in.
    var isEPGStale: Bool { isEPGStale(at: Date()) }

    func isEPGStale(at now: Date) -> Bool {
        // A download that failed is tried again in an hour, not at every open.
        if let retry = epgRetryAfter, now < retry { return false }
        guard let last = lastEPGUpdateTime, !epgData.isEmpty else { return true }
        let age = now.timeIntervalSince(last)
        if age >= Self.epgMaxAge { return true }
        if age < Self.epgMinGap { return false }
        guard let end = epgCoverageEnd else { return true }
        return end.timeIntervalSince(now) < Self.epgMinAhead
    }

    /// When the guide will next need downloading, for the background refresh.
    var nextEPGUpdateDate: Date {
        if let retry = epgRetryAfter, retry > Date() { return retry }
        guard let last = lastEPGUpdateTime else { return Date() }
        var next = last.addingTimeInterval(Self.epgMaxAge)
        if let end = epgCoverageEnd {
            next = min(next, max(end.addingTimeInterval(-Self.epgMinAhead), last.addingTimeInterval(Self.epgMinGap)))
        }
        return next
    }

    /// How far ahead the guide goes: the middle of every channel's last
    /// listing, so a few channels listed weeks ahead, or not at all, don't
    /// decide it.
    private var epgCoverageEnd: Date? {
        if let cached = epgCoverageCache { return cached }
        var ends: [Date] = []
        ends.reserveCapacity(epgData.count)
        for programs in epgData.values {
            if let last = programs.lazy.map(\.stop).max() { ends.append(last) }
        }
        guard !ends.isEmpty else { return nil }
        ends.sort()
        let end = ends[ends.count / 2]
        epgCoverageCache = end
        return end
    }
    /// Cleared whenever the guide changes.
    private var epgCoverageCache: Date?

    private var epgRetryAfter: Date? {
        get {
            (UserDefaults.standard.object(forKey: settingsPrefix + "epgRetryAfter") as? TimeInterval)
                .map(Date.init(timeIntervalSince1970:))
        }
        set {
            if let date = newValue {
                UserDefaults.standard.set(date.timeIntervalSince1970, forKey: settingsPrefix + "epgRetryAfter")
            } else {
                UserDefaults.standard.removeObject(forKey: settingsPrefix + "epgRetryAfter")
            }
        }
    }

    private var lastEPGUpdateTime: Date? {
        get {
            guard let interval = UserDefaults.standard.object(forKey: settingsPrefix + "lastEPGUpdate") as? TimeInterval else { return nil }
            return Date(timeIntervalSince1970: interval)
        }
        set {
            if let date = newValue {
                UserDefaults.standard.set(date.timeIntervalSince1970, forKey: settingsPrefix + "lastEPGUpdate")
            } else {
                UserDefaults.standard.removeObject(forKey: settingsPrefix + "lastEPGUpdate")
            }
        }
    }

    /// Read-only view of the last successful EPG refresh, for the background
    /// scheduler to compute the next earliest run.
    var lastEPGUpdateDate: Date? { lastEPGUpdateTime }

    /// How long a fetched playlist is trusted before a return to the app
    /// re-downloads it. Channel line-ups change on the order of days; the
    /// guide is what goes stale within one, and it has its own 12-hour rule.
    static let playlistMaxAge: TimeInterval = 30 * 60

    /// When every account's playlist last came back from the network, in
    /// memory only — a relaunch always fetches.
    private var lastPlaylistLoadTime: Date?
    
    
    private var visualProgress: Double = 0        // internal only — not published
    private var epgClockTimer: AnyCancellable?
    private var smoothingTimer: AnyCancellable?

    /// Observed only by the loading banner — isolates high-frequency progress
    /// updates from the rest of the view hierarchy.
    let epgState = EPGLoadingState()
    
    private var onRenameConfirm: ((String) -> Void)?
    private var renamedChannels: [Int: String] = [:]
    private var renamedCategories: [Int: String] = [:]
    /// Bumped whenever a category's NAME changes (rename). The home shelves
    /// cache their grouped categories keyed on `categories.count`, which a
    /// rename doesn't change — so without a separate signal the renamed name
    /// only appeared after a relaunch rebuilt the cache from scratch.
    @Published var categoryRevision: Int = 0
    /// Bumped whenever a channel's CONTENT changes without the list's length
    /// changing — a rename, principally.
    ///
    /// The home screen caches its derived lists (`idToChannel`, the shelves,
    /// Continue Watching) behind `.task(id:)` keys built from
    /// `channels.count`. A rename leaves the count alone, so none of those
    /// keys moved and every cached shelf kept showing the OLD name — the
    /// rename landed in the model and nothing on screen changed. Anything
    /// keyed on the channel list keys on this too.
    @Published var channelRevision: Int = 0
    private var searchTask: Task<Void, Never>?
    private var settingsPrefix: String = ""
    var activeMultiViewCount: Int { multiViewSlots.compactMap { $0 }.count }
    
    private var cancellables = Set<AnyCancellable>()
    private var lastKnownAccountCount: Int = 0
    
    init() {
        loadSettings()
        startEPGClock()
        
        
        // Seed with the current count and skip the publisher's replay of the
        // existing value: without dropFirst, every app launch looked like a
        // freshly-added account and kicked off a forced full reload + EPG
        // update that raced the normal startup load — the loser's cleanup was
        // discarded (stale loadID), leaving the "Loading Playlists…" pill
        // spinning forever.
        lastKnownAccountCount = AccountManager.shared.accounts.count
        AccountManager.shared.$accounts
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] newAccounts in
                guard let self = self else { return }
                let accountAdded = newAccounts.count > self.lastKnownAccountCount
                self.lastKnownAccountCount = newAccounts.count
                DispatchQueue.main.async {
                    if accountAdded {
                        // New login — force a full reload including EPG so the
                        // freshly-added account's guide data loads immediately.
                        Task { await self.loadActiveAccounts(force: true, performEpgCheck: true) }
                    } else {
                        Task { await self.loadActiveAccounts() }
                    }
                }
            }
            .store(in: &cancellables)
            
        
        Task { await loadActiveAccounts() }
    }
    
    func handleAppActivation() async {
        let now = Date()

        // An update already running owns the progress. Coming back to the app
        // used to call straight through to `loadActiveAccounts`, which cancels
        // the in-flight load and starts another — and the new one resets both
        // `epgProgress` and `visualProgress` to zero. The banner was not
        // counting backwards so much as starting over, which looks the same.
        if isUpdatingEPG {
            print("⏳ [ChannelViewModel] EPG update already running — leaving it alone.")
            return
        }
        
        
        if self.channels.isEmpty {
            print("🔄 [ChannelViewModel] No channels found, triggering immediate load...")
            await loadActiveAccounts(silent: false, performEpgCheck: true)
            return
        }

        
        if !isEPGStale(at: now) {
            print("✅ [ChannelViewModel] EPG is fresh. Skipping update.")

            // The guide is fresh; the only question left is the playlist, and
            // it is trusted for half an hour. This used to fall through to a
            // silent reload unconditionally, so EVERY return to the app —
            // after glancing at a message, say — re-downloaded every account's
            // full playlist, re-parsed it and swapped the channel list, which
            // in turn dropped every cache built on it and rebuilt the home
            // screen. A trip away that short changes nothing worth fetching.
            if let loaded = lastPlaylistLoadTime, now.timeIntervalSince(loaded) < Self.playlistMaxAge {
                print("✅ [ChannelViewModel] Playlist is fresh (< 30m). Nothing to reload.")
                return
            }

            await loadActiveAccounts(silent: true, performEpgCheck: false)
            return
        }

        print("🔄 [ChannelViewModel] EPG is stale. Updating it behind the home screen...")
        await loadActiveAccounts(silent: false, performEpgCheck: true)
    }

    func loadActiveAccounts(silent: Bool = false, force: Bool = false, performEpgCheck: Bool = false) async {
        
        if isLoading && silent { return }
        
        
        var shouldUpdateEPG = performEpgCheck
        let now = Date()
        // At a cold start the saved guide isn't read in yet, and an empty
        // guide always counts as old. Read it first so the check below sees
        // what is really saved.
        if performEpgCheck && !force && epgData.isEmpty,
           let cached = await Task.detached(priority: .userInitiated, operation: {
               await EPGService().loadFromDisk()
           }).value, !cached.epg.isEmpty, epgData.isEmpty {
            epgData = cached.epg
            epgNameMap = cached.map
        }
        if performEpgCheck && !force {
            if !isEPGStale(at: now) {
                print("✅ [ChannelViewModel] EPG is fresh. Suppressing EPG update.")
                shouldUpdateEPG = false
            }
        }
        
        currentLoadTask?.cancel()
        let loadID = UUID()
        self.currentLoadID = loadID
        
        // What is on screen now (or, at a cold start, saved), for any account
        // that can't be reached this time to keep.
        let previous: (channels: [StreamChannel], categories: [StreamCategory]) =
            !channels.isEmpty ? (channels, categories) : (loadFromCache() ?? ([], []))
        currentLoadTask = Task {
            let startTime = Date()
            var hadCachedChannels = false
            
            
            await MainActor.run {
                
                if !silent {
                    self.isLoading = true
                    self.loadingStatus = "Loading Playlists..."
                }
                
                
                if force {
                    self.channels = []
                }
                
                if !silent && !force {
                    if let (cachedChans, cachedCats) = self.loadFromCache() {
                        if !cachedChans.isEmpty {
                            hadCachedChannels = true
                            self.channels = Self.applyingGuideOverrides(cachedChans)
                            self.categories = cachedCats
                            self.categorizeSports()
                        }
                    }
                }

                // Restore the guide from disk straight away (in parallel with
                // the network fetch) so programme info is on screen at launch
                // instead of appearing only after the full reload finishes.
                if self.epgData.isEmpty {
                    Task {
                        let loaded = await Task.detached(priority: .userInitiated) {
                            await EPGService().loadFromDisk()
                        }.value
                        if let cached = loaded, !cached.epg.isEmpty {
                            await MainActor.run {
                                if self.epgData.isEmpty {
                                    self.epgData = cached.epg
                                    self.epgNameMap = cached.map
                                }
                            }
                        }
                    }
                }
                
                
                if shouldUpdateEPG {
                    self.isUpdatingEPG = true
                    self.loadingStatus = "Checking for updates..."
                    self.startSmoothingTimer()
                } else if self.isUpdatingEPG {
                    // A previous load was cancelled mid-EPG-update (its cleanup
                    // is discarded once currentLoadID changes). This load owns
                    // the state now — clear the stale banner.
                    self.isUpdatingEPG = false
                    self.stopSmoothingTimer()
                }
            }

            // A launch before the phone's first unlock can't read passwords yet.
            AccountManager.shared.restorePasswords()
            let accounts = AccountManager.shared.accounts.filter { $0.isActive }
            if accounts.isEmpty {
                await MainActor.run {
                    guard self.currentLoadID == loadID else { return }
                    self.isUpdatingEPG = false
                    self.stopSmoothingTimer()
                    self.isLoading = false
                }
                return
            }
            if Task.isCancelled {
                await MainActor.run { 
                    guard self.currentLoadID == loadID else { return }
                    self.isUpdatingEPG = false; self.stopSmoothingTimer() 
                }
                return
            }
            
            if self.channels.isEmpty {
                await MainActor.run {
                    if !silent { self.isLoading = true }
                }
            }
            
            await MainActor.run {
                self.activeAccountsMap = Dictionary(firstWins: accounts.map { ($0.id, $0) })
            }
            
            var allChannels: [StreamChannel] = []
            var allCategories: [StreamCategory] = []
            var epgUrls: [URL] = []
            var unreachable: Set<UUID> = []
            var guideWaits = false
            
            await withTaskGroup(of: AccountLoad.self) { group in
                for account in accounts {
                    group.addTask {
                        if Task.isCancelled { return AccountLoad(account: account.id, ok: false) }
                        return await self.fetchAccountData(account)
                    }
                }
                
                for await load in group {
                    if load.ok {
                        allChannels.append(contentsOf: load.channels)
                        allCategories.append(contentsOf: load.categories)
                        epgUrls.append(contentsOf: load.guides)
                    } else {
                        unreachable.insert(load.account)
                    }
                }
            }

            // A provider that is down, or a connection that dropped, says
            // nothing about the channels: keep what that account had rather
            // than emptying the home screen and the saved copy with it.
            if !unreachable.isEmpty {
                let kept = previous.channels.filter { $0.accountID.map(unreachable.contains) ?? false }
                let keptCategoryIDs = Set(kept.map(\.categoryID))
                allChannels.append(contentsOf: kept)
                allCategories.append(contentsOf: previous.categories.filter { keptCategoryIDs.contains($0.id) })
                // Its guide address is unknown this time; the guide waits for a
                // load with every account in.
                guideWaits = true
            }
            
            if Task.isCancelled {
                await MainActor.run { 
                    guard self.currentLoadID == loadID else { return }
                    self.isUpdatingEPG = false; self.stopSmoothingTimer() 
                }
                return
            }
            
            await MainActor.run {
                self.channels = Self.applyingGuideOverrides(allChannels)
                self.categories = allCategories.sorted { $0.order < $1.order }
                self.categorizeSports()
                if !allChannels.isEmpty { self.saveToCache() }
                // Try again soon, not in half an hour, when something was missing.
                if unreachable.isEmpty { self.lastPlaylistLoadTime = Date() }
            }
            
            let shouldUpdateEPG = shouldUpdateEPG && !guideWaits
            
            
            if shouldUpdateEPG && allChannels.isEmpty {
                // Nothing loaded — a rejected login, a dead server. There is
                // no guide worth fetching for no channels, and a fetch left in
                // flight here makes the NEXT attempt's fetch stand down (see
                // `epgFetchInFlight`): fix the password, sign in again, and the
                // guide never arrived.
                await MainActor.run {
                    guard self.currentLoadID == loadID else { return }
                    self.isUpdatingEPG = false
                    self.stopSmoothingTimer()
                }
            } else if shouldUpdateEPG {
                print("🔄 [ChannelViewModel] Starting Full EPG Update...")
                // NOT awaited before the home screen is released. A full guide
                // download and parse is the ten seconds people were staring at
                // a skeleton for, and the home screen does not need it: the
                // channels are already in, and the guide only fills in what is
                // ON each of them. The banner exists to report exactly this, so
                // the page appears immediately with the update running behind
                // it and the programme lines landing as it finishes.
                //
                // The disk cache below is still awaited — it is a local read,
                // it is quick, and having yesterday's guide beats having none
                // while the new one downloads.
                if self.epgData.isEmpty, let cached = await Task.detached(priority: .userInitiated, operation: {
                    await EPGService().loadFromDisk()
                }).value, !cached.epg.isEmpty {
                    await MainActor.run {
                        self.epgData = cached.epg
                        self.epgNameMap = cached.map
                    }
                }
                // Whether the home screen can show what is on now without the
                // new guide. When the saved one still covers the next couple
                // of hours, the update runs behind the banner and the app opens
                // as soon as the channels are in. When it doesn't, the screen
                // would be half empty, so the loading screen stays up until the
                // guide is in.
                let guideCoversNow = await MainActor.run { () -> Bool in
                    guard !self.epgData.isEmpty, let end = self.epgCoverageEnd else { return false }
                    return end.timeIntervalSinceNow > 2 * 3600
                }
                if !silent && !guideCoversNow {
                    await self.updateEPGFromURLs(epgUrls, force: force, silent: false)
                } else {
                    Task { [weak self] in
                        guard let self else { return }
                        await self.updateEPGFromURLs(epgUrls, force: force, silent: true)
                    }
                }
            } else {
                print("✅ [ChannelViewModel] Skipping EPG Update (Fresh or Not Requested).")
                
                
                if self.epgData.isEmpty {
                    let loaded = await Task.detached(priority: .userInitiated) {
                        return await EPGService().loadFromDisk()
                    }.value
                    
                    if let cached = loaded, !cached.epg.isEmpty {
                        print("📂 [ChannelViewModel] Loaded EPG from disk cache.")
                        await MainActor.run {
                            self.epgData = cached.epg
                            self.epgNameMap = cached.map
                        }
                    }
                }
            }
            // Pre-warm the featured carousel before the home screen appears.
            // refreshFeaturedChannels snapshots data on the main actor then
            // does the heavy O(channels) scan on a background thread, so this
            // await does NOT block the main thread — it just suspends the load
            // task until the background work finishes. isLoading = false fires
            // only after the result is ready, so the home screen is smooth
            // on first paint with no carousel pop-in.
            if !Task.isCancelled && self.currentLoadID == loadID {
                await self.refreshFeaturedChannels()
            }

            await MainActor.run {
                guard self.currentLoadID == loadID else { return }

                self.lastFullLoadTime = Date()
                self.isLoading = false
                // The EPG update is no longer part of this load, so its banner
                // is left alone here — `updateEPGFromURLs` lowers it when the
                // guide is actually in.
            }
            
            if !silent && self.isLoading {
                let elapsed = Date().timeIntervalSince(startTime)
                if elapsed < 1.5 {
                    let remaining = 1.5 - elapsed
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                }
            }
            
            if Task.isCancelled {
                await MainActor.run { 
                    guard self.currentLoadID == loadID else { return }
                    self.isUpdatingEPG = false; self.stopSmoothingTimer() 
                }
                return
            }
        }
        
        await currentLoadTask?.value
    }
    
    
    // MARK: - Recordings

    /// The live channel a recording was made from. By stream URL first — the
    /// one thing a recording carries that is unambiguous — then by name, the
    /// way the recording player's info panel has always found it.
    func liveChannel(for recording: Recording) -> StreamChannel? {
        if let address = RecordingManager.shared.playableURL(for: recording),
           let exact = channels.first(where: { $0.streamURL == address }) { return exact }
        return channels.first {
            $0.name.caseInsensitiveCompare(recording.channelName) == .orderedSame
        } ?? channels.first {
            $0.name.localizedCaseInsensitiveContains(recording.channelName) ||
            recording.channelName.localizedCaseInsensitiveContains($0.name)
        }
    }

    // MARK: - Connection limit

    /// How many streams each line may hold open at once, when its provider
    /// says: Xtream's `user_info.max_connections`, keyed by account. An M3U
    /// line never says. Read before the app opens a SECOND connection — a
    /// live stream while a recording is running, which on a one-connection
    /// line is one too many — so the warning can be specific where the
    /// number is known and only a caution where it isn't.
    @Published private(set) var connectionLimits: [UUID: Int] = ChannelViewModel.loadConnectionLimits()

    private static let connectionLimitsKey = "connectionLimits"

    private static func loadConnectionLimits() -> [UUID: Int] {
        guard let data = UserDefaults.standard.data(forKey: connectionLimitsKey),
              let decoded = try? JSONDecoder().decode([UUID: Int].self, from: data) else { return [:] }
        return decoded
    }

    private func setConnectionLimit(_ limit: Int, for accountID: UUID) {
        guard connectionLimits[accountID] != limit else { return }
        connectionLimits[accountID] = limit
        if let data = try? JSONEncoder().encode(connectionLimits) {
            UserDefaults.standard.set(data, forKey: Self.connectionLimitsKey)
        }
    }

    /// The limit for the line a channel comes from, or nil when its provider
    /// never said.
    func connectionLimit(for channel: StreamChannel) -> Int? {
        guard let id = channel.accountID else { return nil }
        return connectionLimits[id]
    }

    /// Whether playing this channel now would put a second stream on a line
    /// that may not allow one: a recording is running, and the line is either
    /// known to allow a single connection or has never said. A line known to
    /// allow more is never warned about.
    func secondConnectionRisk(for channel: StreamChannel) -> Bool {
        guard RecordingManager.shared.recordings.contains(where: { $0.status == .recording }) else { return false }
        guard let limit = connectionLimit(for: channel) else { return true }
        return limit <= 1
    }

    /// `player_api.php` with no action answers with the account itself,
    /// `max_connections` included — as a number or, more often, a string.
    nonisolated private static func fetchConnectionLimit(base: URL, user: String, pass: String) async -> Int? {
        var components = URLComponents(url: base.appendingPathComponent("player_api.php"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "username", value: user), URLQueryItem(name: "password", value: pass)]
        guard let url = components?.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = object["user_info"] as? [String: Any] else { return nil }
        if let number = info["max_connections"] as? Int { return number }
        if let text = info["max_connections"] as? String, let number = Int(text.trimmingCharacters(in: .whitespaces)) { return number }
        return nil
    }

    /// One account's part of a load. `ok` is false when the provider couldn't
    /// be reached or answered with nothing, which is not the same as having no
    /// channels: the account keeps what it had.
    nonisolated struct AccountLoad: Sendable {
        let account: UUID
        var ok: Bool
        var channels: [StreamChannel] = []
        var categories: [StreamCategory] = []
        var guides: [URL] = []
    }

    func fetchAccountData(_ account: Account) async -> AccountLoad {
        let offset = account.stableID * 100_000_000
        let prefix = "acc_\(account.stableID)_" 
        var load = AccountLoad(account: account.id, ok: false)
        // Added by hand in Settings, for any kind of playlist. They used to be
        // left out of every refresh but the one made on that settings page.
        let extraGuides = account.externalEPGUrls.compactMap { URL(string: $0.trimmingCharacters(in: .whitespaces)) }
        
        do {
            if account.type == .xtream {
                guard let baseURL = URL(string: account.url) else { return load }
                let user = account.username ?? ""
                let pass = account.password ?? ""

                // Alongside the playlist, never blocking it: a limit that
                // fails to arrive just leaves the warning cautious.
                Task { [weak self] in
                    if let limit = await Self.fetchConnectionLimit(base: baseURL, user: user, pass: pass) {
                        self?.setConnectionLimit(limit, for: account.id)
                    }
                }
                
                let catUrl = try await ChannelViewModel.buildApiUrl(base: baseURL, user: user, pass: pass, action: "get_live_categories")
                let streamUrl = try await ChannelViewModel.buildApiUrl(base: baseURL, user: user, pass: pass, action: "get_live_streams")
                let (cData, _) = try await URLSession.shared.data(from: catUrl)
                let (sData, _) = try await URLSession.shared.data(from: streamUrl)
                // Off the main thread: a big line is tens of thousands of
                // channels, and decoding them there froze the screen.
                let accountID = account.id
                let safeURL = account.url
                let (channels, categories) = try await Task.detached(priority: .userInitiated) {
                    let cats = try JSONDecoder().decode([Lossy<StreamCategory>].self, from: cData).compactMap(\.value)
                    let raw = try JSONDecoder().decode([Lossy<StreamChannel>].self, from: sData).compactMap(\.value)
                    let processedCats = await ChannelViewModel.processCategories(cats, prefix: prefix, idOffset: offset)
                    let processedChans = await ChannelViewModel.processChannels(raw, safeURL: safeURL, user: user, pass: pass, prefix: prefix, idOffset: offset, accountID: accountID)
                    return (processedChans, processedCats)
                }.value
                load.channels = channels
                load.categories = categories
                
                let epgUrl = baseURL.appendingPathComponent("xmltv.php")
                var c = URLComponents(url: epgUrl, resolvingAgainstBaseURL: false)
                c?.queryItems = [URLQueryItem(name: "username", value: user), URLQueryItem(name: "password", value: pass)]
                if let finalEPG = c?.url { load.guides.append(finalEPG) }
                
            } else {
                guard let baseURL = URL(string: account.url) else { return load }
                let (data, response) = try await URLSession.shared.data(from: baseURL)
                // An error page is not a playlist with nothing in it.
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return load }
                let accountID = account.id
                let (channels, categories, guides, moved) = await Task.detached(priority: .userInitiated) {
                    // Plenty of playlists aren't UTF-8; Latin-1 reads any bytes.
                    let content = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
                    let text = content.contains("#EXTINF") ? content : (String(data: data, encoding: .isoLatin1) ?? content)
                    let (pChannels, pCategories, epgUrl, legacy) = await ChannelViewModel.parseM3U(content: text, idOffset: offset, accountID: accountID)
                    // Before renames are read, so they're found under the new ids.
                    let moved = ChannelViewModel.moveM3USettings(account: account, legacy: legacy)
                    // parseM3U builds its channels directly, so unlike the
                    // Xtream path nothing here had ever applied the user's
                    // renames. Names typed on an M3U playlist reverted on the
                    // next load every time.
                    let channels = ChannelViewModel.applyChannelRenames(pChannels)
                    let categories = await ChannelViewModel.processCategories(pCategories, prefix: prefix, idOffset: offset)
                    let guides = (epgUrl ?? "").split(separator: ",")
                        .compactMap { URL(string: $0.trimmingCharacters(in: .whitespaces)) }
                    return (channels, categories, guides, moved)
                }.value
                if moved { reloadChannelKeyedSettings() }
                load.channels = channels
                load.categories = categories
                load.guides = guides
            }
            
        } catch {
            print("Error fetching account \(account.name): \(error.localizedDescription)")
            return load
        }
        load.guides.append(contentsOf: extraGuides)
        // A line that answers with no channels at all is almost always a hiccup
        // at the provider (or a login it has just stopped taking).
        load.ok = !load.channels.isEmpty
        return load
    }
    
    /// The channel list for a cold start, saved as files rather than in the
    /// app's settings: tens of thousands of channels made the settings file
    /// slow to load at every launch, and every channel address carries the
    /// login. Kept out of device backups and locked until the phone's first
    /// unlock.
    nonisolated private static func cacheFile(_ name: String) -> URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        var folder = support.appendingPathComponent("ChannelCache", isDirectory: true)
        if !FileManager.default.fileExists(atPath: folder.path) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
        }
        return folder.appendingPathComponent(name)
    }

    private func saveToCache() {
        let prefix = self.settingsPrefix
        let channelsToCache = self.channels
        let categoriesToCache = self.categories
        
        Task.detached(priority: .background) {
            for (name, data) in [("channels", try? JSONEncoder().encode(channelsToCache)),
                                 ("categories", try? JSONEncoder().encode(categoriesToCache))] {
                guard let data, let file = ChannelViewModel.cacheFile(prefix + name + ".json") else { continue }
                if (try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil {
                    UserDefaults.standard.removeObject(forKey: prefix + "cached_\(name)_v2")
                }
            }
        }
    }
    
    private func loadFromCache() -> ([StreamChannel], [StreamCategory])? {
        let prefix = self.settingsPrefix
        func read(_ name: String) -> Data? {
            if let file = Self.cacheFile(prefix + name + ".json"), let data = try? Data(contentsOf: file) { return data }
            // Where the cache lived before.
            return UserDefaults.standard.data(forKey: prefix + "cached_\(name)_v2")
        }
        guard let channelsData = read("channels"), let categoriesData = read("categories") else { return nil }
        
        let channels = (try? JSONDecoder().decode([StreamChannel].self, from: channelsData)) ?? []
        let categories = (try? JSONDecoder().decode([StreamCategory].self, from: categoriesData)) ?? []
        
        if channels.isEmpty { return nil }
        // Re-apply renames on the way out of the cache too. A rename only
        // mutates the in-memory list, so a cache written before it still
        // holds the old name — and this is the list a cold launch shows
        // first, before any network refresh runs.
        // The saved copy holds names only, so the hidden flags and the order
        // come from the category settings, as they do on a full load.
        return (ChannelViewModel.applyChannelRenames(channels), Self.applySavedCategorySettings(categories))
    }

    /// Hidden flags and order, as Settings saved them.
    nonisolated static func applySavedCategorySettings(_ categories: [StreamCategory]) -> [StreamCategory] {
        guard let saved = savedCategorySettings(prefix: "") else { return categories }
        return categories.enumerated().map { i, category in
            var c = category
            if let s = saved[c.id] {
                c.isHidden = s.isHidden
                c.order = s.order
            } else {
                c.order = 9999 + i
            }
            return c
        }.sorted { $0.order < $1.order }
    }

    nonisolated struct SavedCategory: Codable, Sendable { let id: Int; var name: String; var isHidden: Bool; var order: Int }

    /// `saveCategorySettings` writes under the app-wide key; a per-account one
    /// is read first in case one was ever written.
    nonisolated static func savedCategorySettings(prefix: String) -> [Int: SavedCategory]? {
        guard let data = UserDefaults.standard.data(forKey: prefix + "savedCategories")
                ?? UserDefaults.standard.data(forKey: "savedCategories"),
              let saved = try? JSONDecoder().decode([SavedCategory].self, from: data) else { return nil }
        return Dictionary(firstWins: saved.map { ($0.id, $0) })
    }
    
    func reset() {
        self.channels = []; self.categories = []; self.filteredEPGChannels = []; self.filteredUpcoming = []; self.filteredNameChannels = []; self.filteredCategories = []; self.sportsChannels = [:]
        self.searchText = ""; self.errorMessage = nil; self.isLoading = false; self.isSearchingGame = false
        self.multiViewSlots = [nil, nil, nil, nil]; self.multiViewModeActive = false; self.suggestedChannels = []
        self.showSelectionSheet = false; self.epgData = [:]
    }
    
    /// Takes on the settings a backup just put back, and drops what belonged
    /// to the playlists it replaced. The accounts are changed right after
    /// this, and that starts the load.
    func prepareForRestoredAccounts() {
        currentLoadTask?.cancel()
        reset()
        loadSettings()
        // Makes the account change count as a new login whatever the number of
        // playlists was before: everything loads afresh, guide included.
        lastKnownAccountCount = -1
    }

    func prewarmChannel(_ channel: StreamChannel) {
        if let url = URL(string: channel.streamURL) {
            PlayerEngine.shared.prepareNextChannel(url: url)
        }
    }

    func backgroundFetch() async -> UIBackgroundFetchResult {
        // The guides of every account in use. This read the old single-login
        // settings, which nothing has written since accounts arrived, so the
        // background refresh never fetched anything.
        var urls = lastFetchedEPGUrls
        if urls.isEmpty {
            for account in AccountManager.shared.accounts where account.isActive {
                if account.type == .xtream, let base = URL(string: account.url) {
                    var c = URLComponents(url: base.appendingPathComponent("xmltv.php"), resolvingAgainstBaseURL: false)
                    c?.queryItems = [URLQueryItem(name: "username", value: account.username ?? ""),
                                     URLQueryItem(name: "password", value: account.password ?? "")]
                    if let url = c?.url { urls.append(url) }
                }
                urls.append(contentsOf: account.externalEPGUrls.compactMap { URL(string: $0) })
            }
        }
        guard !urls.isEmpty else { return .noData }
        await updateEPGFromURLs(urls, silent: true)
        return .newData
    }

    private func startEPGClock() {
        epgClockTimer = Timer.publish(every: 30, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.currentTime = Date() }
    }

    /// Channel → guide id, memoised. The uncached path cleans the channel
    /// name (twenty-six case-insensitive searches), so this is the half worth
    /// remembering; the answer only changes when the playlist or the guide
    /// does, and both invalidate the cache.
    private func resolvedEPGID(for channel: StreamChannel) -> String? {
        if let cached = resolvedEPGIDCache[channel.id] { return cached }

        let resolved: String? = {
            if let picked = Self.guideOverrides[String(channel.id)], epgData[picked] != nil { return picked }
            if let id = channel.epgID, epgData[id] != nil { return id }
            if let direct = epgNameMap[channel.searchNormalizedName] { return direct }
            let cleaned = NameCleaner.clean(channel.name).lowercased()
            return epgNameMap[cleaned]
        }()

        resolvedEPGIDCache[channel.id] = resolved
        return resolved
    }

    // MARK: - Guide picked by hand

    static let guideOverridesKey = "guideOverrides"

    /// Channel id → the guide entry the user chose for it.
    static var guideOverrides: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: guideOverridesKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: guideOverridesKey) }
    }

    /// What a channel's guide id was before one was picked, so Automatic
    /// can put it back. "" when the playlist gave none.
    static let guideOriginalsKey = "guideOverrideOriginals"
    static var guideOriginals: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: guideOriginalsKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: guideOriginalsKey) }
    }

    /// The channels, each pointed at the guide the user picked for it, so
    /// every screen (search, widgets, game finding) reads the same guide.
    static func applyingGuideOverrides(_ list: [StreamChannel]) -> [StreamChannel] {
        let picks = guideOverrides
        guard !picks.isEmpty else { return list }
        var originals = guideOriginals
        let fixed = list.map { channel -> StreamChannel in
            let key = String(channel.id)
            guard let picked = picks[key] else { return channel }
            if originals[key] == nil { originals[key] = channel.epgID ?? "" }
            var copy = channel
            copy.epgID = picked
            return copy
        }
        guideOriginals = originals
        return fixed
    }

    /// The guide entry a channel shows now, picked or found.
    func guideID(for channel: StreamChannel) -> String? { resolvedEPGID(for: channel) }

    func guideOverride(for channel: StreamChannel) -> String? { Self.guideOverrides[String(channel.id)] }

    /// Points a channel at a guide entry, or back to automatic with nil.
    func setGuide(_ id: String?, for channel: StreamChannel) {
        let key = String(channel.id)
        var picks = Self.guideOverrides
        var originals = Self.guideOriginals
        let newID: String?
        if let id {
            if originals[key] == nil { originals[key] = channel.epgID ?? "" }
            picks[key] = id
            newID = id
        } else {
            picks[key] = nil
            let original = originals.removeValue(forKey: key)
            newID = (original?.isEmpty ?? true) ? (original == nil ? channel.epgID : nil) : original
        }
        Self.guideOverrides = picks
        Self.guideOriginals = originals
        for i in channels.indices where channels[i].id == channel.id { channels[i].epgID = newID }
        invalidateEPGLookupCaches()
        triggerNotificationHaptic(.success)
    }

    struct GuideEntry: Identifiable, Hashable {
        let id: String
        let name: String
        let now: String?
    }

    /// Every channel in the guide, named as the guide names it, with what's
    /// on it now to tell look-alikes apart.
    func guideEntries() -> [GuideEntry] {
        var names: [String: String] = [:]
        for (name, id) in epgNameMap where names[id] == nil || name.count < names[id]!.count { names[id] = name }
        let now = currentTime
        return epgData.map { id, schedule in
            let current = schedule.first { now >= $0.start && now <= $0.stop }?.title
            let name = names[id].map { $0.split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ") } ?? id
            return GuideEntry(id: id, name: name, now: current)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func getCurrentProgram(for channel: StreamChannel) -> EPGProgram? {
        guard let id = resolvedEPGID(for: channel) else { return nil }
        if let cached = currentProgramCache[id] { return cached }

        let program = epgData[id]?.first { currentTime >= $0.start && currentTime <= $0.stop }
        currentProgramCache[id] = program
        return program
    }

    /// The programme airing on `channel` at `date` — `getCurrentProgram` for
    /// a moment other than now. Uncached: it is asked once, when a recording
    /// is set up, not from a view body.
    func program(for channel: StreamChannel, at date: Date) -> EPGProgram? {
        guard let id = resolvedEPGID(for: channel) else { return nil }
        return epgData[id]?.first { date >= $0.start && date < $0.stop }
    }

    /// Everything the guide lists for a channel.
    func schedule(for channel: StreamChannel) -> [EPGProgram] {
        guard let id = resolvedEPGID(for: channel) else { return [] }
        return epgData[id] ?? []
    }

    func getNextProgram(for channel: StreamChannel) -> EPGProgram? {
        guard let id = resolvedEPGID(for: channel) else { return nil }
        if let cached = nextProgramCache[id] { return cached }

        let program: EPGProgram? = {
            guard let schedule = epgData[id] else { return nil }
            // One pass instead of filter-then-sort over the whole day: the
            // "next" programme is just the earliest start after the cutoff,
            // and the cutoff is the end of what's on now (or now itself, when
            // the channel is between listings).
            var current: EPGProgram? = nil
            for p in schedule where currentTime >= p.start && currentTime <= p.stop {
                current = p
                break
            }
            let cutoff = current?.stop ?? currentTime
            var best: EPGProgram? = nil
            for p in schedule where p.start >= cutoff {
                if best == nil || p.start < best!.start { best = p }
            }
            return best
        }()

        nextProgramCache[id] = program
        return program
    }

    /// Re-computes the curated featured carousel on a background thread.
    /// All required data is snapshotted on the main actor before the detached
    /// task starts — the closure therefore needs no actor isolation.
    /// Awaiting this before `isLoading = false` guarantees the carousel is
    /// ready the instant the home screen first appears.
    func refreshFeaturedChannels() async {
        // Snapshot everything needed — avoids actor-crossing inside the detached task.
        let channels    = self.channels
        let hiddenIDs   = self.hiddenIDs
        let categories  = self.categories
        let epgData     = self.epgData
        let epgNameMap  = self.epgNameMap
        let currentTime = self.currentTime
        let favoriteIDs = self.favoriteIDs
        let recentIDs   = self.recentIDs
        let pinnedHero  = self.customHeroIDs

        let picked = await Task.detached(priority: .userInitiated) { () -> (channels: [StreamChannel], popular: [StreamChannel], groups: [ChannelViewModel.SpotlightGroup]) in
            // Fast lookups
            let catLookup = Dictionary(firstWins: categories.map { ($0.id, $0) })
            let chanByID  = Dictionary(firstWins: channels.map { ($0.id, $0) })
            let visible   = channels.filter { !hiddenIDs.contains($0.id) }

            // Inline EPG check — operates entirely on snapshotted value-types.
            @inline(__always)
            func hasLiveProgram(_ channel: StreamChannel) -> Bool {
                let eID: String? = {
                    if let id = channel.epgID, epgData[id] != nil { return id }
                    if let d = epgNameMap[channel.name.lowercased()]  { return d }
                    let c = NameCleaner.clean(channel.name).lowercased()
                    return epgNameMap[c]
                }()
                guard let id = eID, let sched = epgData[id] else { return false }
                return sched.first { currentTime >= $0.start && currentTime <= $0.stop } != nil
            }

            @inline(__always)
            func groupOf(_ channel: StreamChannel) -> HomeCategoryGroup {
                catLookup[channel.categoryID]
                    .map { HomeCategoryGroup.classify($0) } ?? .other
            }

            // ── Personalization: weight genres by recency-ranked watch history.
            // Most-recent watch gets the highest weight (1/(rank+1)). Bias toward
            // genres the user actually watches without rigidly excluding others.
            var genreScores: [HomeCategoryGroup: Double] = [:]
            for (rank, id) in recentIDs.enumerated() {
                guard let ch = chanByID[id], !hiddenIDs.contains(id) else { continue }
                let g = groupOf(ch)
                guard g != .other else { continue }
                genreScores[g, default: 0] += 1.0 / Double(rank + 1)
            }

            // Cold-start defaults: popular news / local-broadcast / sports / kids,
            // padded with movies/docs/lifestyle so the carousel still has variety
            // for users with sparse libraries.
            //
            // Note: "local" channels (US ABC/NBC/CBS/Fox affiliates, regional UK,
            // etc.) classify as `.news` via the broadcast-network keywords in
            // HomeCategoryGroup.classify, so .news doubles as the local bucket.
            let defaultGenres: [HomeCategoryGroup] = [.news, .sports, .kids, .lifestyle, .movies, .documentary, .international]

            // Trigger personalization once the user has watched roughly three
            // channels (weighted: 1 + 1/2 + 1/3 ≈ 1.83). Below that, defaults win.
            let hasHistory = genreScores.values.reduce(0, +) >= 1.5

            // Hero slots allocated PROPORTIONALLY to watch share: a user
            // who mostly watches sports gets several sports cards, not one
            // card per genre. Capped at 4 per genre so the carousel always
            // keeps some variety; remaining slots fill from the defaults.
            var slotGenres: [HomeCategoryGroup]
            if hasHistory {
                let total = genreScores.values.reduce(0, +)
                var slots: [HomeCategoryGroup] = []
                for (genre, score) in genreScores.sorted(by: { $0.value > $1.value }) {
                    let share = score / max(total, 0.001)
                    let count = min(4, max(1, Int((share * 6).rounded())))
                    slots.append(contentsOf: Array(repeating: genre, count: count))
                    if slots.count >= 6 { break }
                }
                slots = Array(slots.prefix(6))
                for g in defaultGenres where slots.count < 6 && !slots.contains(g) {
                    slots.append(g)
                }
                slotGenres = slots
            } else {
                slotGenres = defaultGenres
            }

            // ── ONE ranking pass over the playlist.
            // Everything below reads this map instead of re-deriving a rank,
            // because ranking inside a sort comparator meant re-cleaning every
            // channel name tens of thousands of times — enough to hang a big
            // playlist on the loading screen.
            var rankOf: [Int: Int] = [:]
            var bestForNetwork: [Int: StreamChannel] = [:]
            for ch in visible {
                guard let rank = ChannelViewModel.popularityRank(of: ch.name) else { continue }
                rankOf[ch.id] = rank
                // One channel per network: prefer the feed the guide covers.
                if let existing = bestForNetwork[rank] {
                    if !hasLiveProgram(existing), hasLiveProgram(ch) { bestForNetwork[rank] = ch }
                } else {
                    bestForNetwork[rank] = ch
                }
            }
            let popularPicks = bestForNetwork.keys.sorted().compactMap { bestForNetwork[$0] }

            // Bucket all visible channels by genre once — avoids repeatedly
            // scanning the full channel list for each preferred genre.
            //
            // Each bucket is then sorted by how well-known the channel is,
            // because picking `pool.first` meant picking whatever sorted first
            // in the PLAYLIST — i.e. alphabetically, which is how the hero
            // ended up leading with Australian channels beginning with "A".
            var byGenre: [HomeCategoryGroup: [StreamChannel]] = [:]
            for ch in visible {
                let g = groupOf(ch)
                byGenre[g, default: []].append(ch)
            }
            for (genre, pool) in byGenre {
                byGenre[genre] = pool.sorted { a, b in
                    let ra = rankOf[a.id] ?? Int.max
                    let rb = rankOf[b.id] ?? Int.max
                    if ra != rb { return ra < rb }
                    // Among equally unknown channels, one with a logo beats one
                    // without — still deterministic, just not alphabetical.
                    let la = !(a.icon ?? "").isEmpty
                    let lb = !(b.icon ?? "").isEmpty
                    if la != lb { return la }
                    return a.id < b.id
                }
            }

            var result: [StreamChannel] = []
            var seen = Set<Int>()
            // Brands already on a hero card. "ESPN", "ESPN News", "ESPNU" and
            // "Latino ESPN" are all the same brand, and a carousel of four of
            // them is what this exists to prevent — the genre slots pull
            // several channels from one bucket, and that bucket is sorted by
            // popularity, so the ESPN family sat at the front of it together.
            var usedRoots = Set<String>()

            @inline(__always)
            func brandRoot(_ channel: StreamChannel) -> String {
                var cleaned = NameCleaner.clean(channel.name).lowercased()
                // NameCleaner strips "US:" but not "US :", and this playlist
                // writes the spaced form — which left EVERY channel sharing the
                // brand root "us", so the hero could accept exactly one of
                // them. Drop a leading country token before anything else.
                cleaned = cleaned.replacingOccurrences(
                    of: "^[a-z]{2,3}\\s*[:|\\-]\\s*",
                    with: "",
                    options: [.regularExpression]
                )
                // LONGEST match wins, so "US: Fox News HD" resolves to
                // "fox news" and not to "fox" — taking the first match in list
                // order collapsed the two, which both broke the hero's
                // exclusion list and stopped FOX and Fox News being told apart.
                var best: String?
                for target in ChannelViewModel.popularNetworksLower
                where ChannelViewModel.matches(cleaned: cleaned, target: target) {
                    if best == nil || target.count > best!.count { best = target }
                }
                if let best { return best }
                // No word-boundary match: fold a suffixed variant onto its
                // parent brand, which is what makes "espnu" the same brand as
                // "espn". Longest first, for the same reason as above.
                let first = cleaned.split(separator: " ").first.map(String.init) ?? cleaned
                var prefixed: String?
                for target in ChannelViewModel.popularNetworksLower where first.hasPrefix(target) {
                    if prefixed == nil || target.count > prefixed!.count { prefixed = target }
                }
                return prefixed ?? first
            }

            /// Takes a channel for the hero unless its brand is already there.
            @discardableResult
            @inline(__always)
            func accept(_ channel: StreamChannel) -> Bool {
                guard !seen.contains(channel.id) else { return false }
                let root = brandRoot(channel)
                guard !ChannelViewModel.heroExcludedNetworks.contains(root) else { return false }
                guard usedRoots.insert(root).inserted else { return false }
                seen.insert(channel.id)
                result.append(channel)
                return true
            }

            // ── Cold start: the BIG networks lead.
            // With no watch history there's nothing to personalise from, and
            // "one channel per genre" surfaced whatever happened to sort first
            // in each bucket. Lead with the networks people actually watch
            // instead — ranked by 2024-2026 Nielsen total-viewer standings
            // (CBS/NBC/ABC/Fox, then Fox News/ESPN, then the big cable
            // entertainment and sports nets), matched against the playlist by
            // name. Anything not carried is simply skipped, and the genre
            // logic below fills whatever's left.
            if !hasHistory {
                // Variety matters more than rank order here: taken straight,
                // the list opens with several sports networks in a row. One
                // card per genre, on top of the brand-root rule below.
                var usedGenres = Set<HomeCategoryGroup>()
                for pick in popularPicks {
                    guard result.count < 6 else { break }
                    guard usedGenres.insert(groupOf(pick)).inserted else { continue }
                    guard accept(pick) else { continue }
                }
            }

            // Pick: one channel per slot (a genre with 3 slots contributes
            // its 3 best channels), live programming first, falling back to
            // any visible channel in the genre. Cap 6.
            for genre in slotGenres {
                guard let pool = byGenre[genre], !pool.isEmpty else { continue }
                // `accept` rejects a repeat brand, so keep walking the bucket
                // until a genuinely different channel takes the slot.
                if !pool.filter({ hasLiveProgram($0) }).contains(where: { accept($0) }) {
                    _ = pool.contains { accept($0) }
                }
                if result.count >= 6 { break }
            }

            // Pad to ≥5 with any other live channel (genre-agnostic) so the
            // carousel still has hero-card-worthy content even when the user's
            // top genres are sparse.
            if result.count < 5 {
                for ch in visible {
                    guard hasLiveProgram(ch) else { continue }
                    _ = accept(ch)
                    if result.count >= 5 { break }
                }
            }

            // The big home cards want the best-known channels the playlist
            // carries, capped — the same ranking, no second pass.
            let popular = Array(popularPicks.prefix(8))

            // ── Themed rows, built from the SAME single pass.
            // Each channel is filed under a theme by its category name (which
            // is how playlists are organised) or its own name, then the theme's
            // channels are ordered by the popularity rank already computed and
            // thinned to one per brand so a Sports row isn't four ESPNs.
            var themeBuckets: [String: [StreamChannel]] = [:]
            for ch in visible {
                let haystack = ((catLookup[ch.categoryID]?.name ?? "") + " " + ch.name).lowercased()
                for theme in ChannelViewModel.spotlightThemes
                where theme.keywords.contains(where: { haystack.contains($0) }) {
                    themeBuckets[theme.id, default: []].append(ch)
                    break
                }
            }

            var groups: [ChannelViewModel.SpotlightGroup] = []
            if !popular.isEmpty {
                groups.append(.init(id: "popular", title: "Popular Channels", channels: popular))
            }
            for theme in ChannelViewModel.spotlightThemes {
                guard let bucket = themeBuckets[theme.id], !bucket.isEmpty else { continue }
                let ordered = bucket.sorted { a, b in
                    let ra = rankOf[a.id] ?? Int.max
                    let rb = rankOf[b.id] ?? Int.max
                    if ra != rb { return ra < rb }
                    let la = hasLiveProgram(a), lb = hasLiveProgram(b)
                    if la != lb { return la }
                    return a.id < b.id
                }
                var picks: [StreamChannel] = []
                var roots = Set<String>()
                for ch in ordered {
                    guard picks.count < 8 else { break }
                    let cleaned = NameCleaner.clean(ch.name).lowercased()
                    let root = cleaned.split(separator: " ").first.map(String.init) ?? cleaned
                    guard roots.insert(root).inserted else { continue }
                    picks.append(ch)
                }
                guard picks.count >= 3 else { continue }
                groups.append(.init(id: theme.id, title: theme.title, channels: picks))
            }

            // ── The user's own choice wins outright.
            // Settings -> Content Management -> Hero Channels pins an explicit
            // list; when it's set, none of the ranking above applies to the
            // carousel. Live games still lead it — that's decided on the home
            // screen, not here — and the themed rows are unaffected.
            if !pinnedHero.isEmpty {
                let byID = Dictionary(firstWins: visible.map { ($0.id, $0) })
                let chosen = pinnedHero.compactMap { byID[$0] }
                if !chosen.isEmpty { return (chosen, popular, groups) }
            }

            // Last resort — surface favourites for users with no EPG at all.
            if result.isEmpty {
                return (Array(channels.filter { favoriteIDs.contains($0.id) }.prefix(5)), popular, groups)
            }
            return (result, popular, groups)
        }.value

        // Prefetch carousel icons before flipping isLoading off so the home
        // screen never appears with empty/loading hero cards. Bounded by a
        // 2-second wall clock so a single slow CDN icon can't hold the
        // loading screen forever — anything not back in time will just
        // pop in once it does, but the home view appears on schedule.
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            group.addTask {
                await withTaskGroup(of: Void.self) { inner in
                    for channel in picked.channels {
                        guard let url = channel.icon, !url.isEmpty else { continue }
                        inner.addTask {
                            await ImageCache.prefetchAndWait(urlString: url)
                        }
                    }
                }
            }
            // Whichever finishes first wins — either all icons cached, or
            // the 2s timeout fires.
            await group.next()
            group.cancelAll()
        }

        // Also prefetch a few Continue Watching icons so the second shelf
        // is ready by the time the user scrolls past the carousel.
        let recentIcons = self.recentIDs.prefix(8).compactMap { id in
            channels.first(where: { $0.id == id })?.icon
        }
        Task.detached(priority: .background) {
            await withTaskGroup(of: Void.self) { group in
                for url in recentIcons where !url.isEmpty {
                    group.addTask { await ImageCache.prefetchAndWait(urlString: url) }
                }
            }
        }

        self.featuredChannels = picked.channels
        self.popularChannels = picked.popular
        self.spotlightGroups = picked.groups
    }


    /// The networks a brand-new user's hero carousel leads with, most-watched
    /// first. Ranked from Nielsen total-viewer standings — the four broadcast
    /// networks and Fox News/ESPN top every published table — then the biggest
    /// cable news, sports and entertainment channels.
    ///
    /// Order matters twice over: the first six that the playlist actually
    /// carries are the ones that get hero cards, and a network is consumed
    /// once, so the SPECIFIC names (Fox News, Fox Sports 1) deliberately come
    /// before the generic ones (FOX) — otherwise "Fox Sports 1" would be
    /// claimed by "FOX".
    nonisolated static let popularNetworks: [String] = [
        "ESPN", "CBS", "Fox News", "NBC", "CNN", "ABC",
        "Fox Sports 1", "FS1", "TNT", "USA Network", "FOX", "MSNBC",
        "TBS", "HGTV", "Discovery", "History", "Food Network", "TLC",
        "AMC", "A&E", "Bravo", "FX", "Paramount Network", "Comedy Central",
        "NFL Network", "NBA TV", "MLB Network", "Golf Channel", "CBS Sports Network",
        "National Geographic", "Syfy", "Lifetime", "Hallmark Channel",
        "Cartoon Network", "Nickelodeon", "Disney Channel", "CNBC",
        "Sky Sports Main Event", "TSN", "BBC One", "ITV1"
    ]

    /// Country codes playlists prefix names with. Used to keep the US-centric
    /// popular list from claiming another country's channel of the same name —
    /// "AU: ABC" is the Australian broadcaster, not the American one, and it is
    /// exactly what "ABC" was matching before this existed.
    nonisolated static let foreignPrefixes: [String] = [
        "au", "uk", "gb", "ca", "nz", "ie", "za", "in", "ph", "sg", "my",
        "de", "fr", "es", "it", "nl", "pt", "br", "mx", "ar", "pl", "ro",
        "tr", "gr", "se", "no", "dk", "fi", "ru", "ua", "ar", "ae", "sa"
    ]

    /// The country marker a playlist name carries, lowercased, or nil.
    /// Recognises "US: Foo", "US| Foo", "(US) Foo", "[US] Foo", "USA - Foo".
    nonisolated static func countryMarker(of name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces).lowercased()
        for sep in [":", "|", ")", "]", " -"] {
            guard let idx = trimmed.firstIndex(of: sep.last!) else { continue }
            let head = trimmed[trimmed.startIndex..<idx]
                .trimmingCharacters(in: CharacterSet(charactersIn: "([| -"))
            guard head.count >= 2, head.count <= 3,
                  head.allSatisfy({ $0.isLetter }) else { continue }
            return head
        }
        return nil
    }

    /// `popularNetworks` lowercased once, so matching never re-lowercases
    /// forty strings per channel.
    nonisolated static let popularNetworksLower: [String] = popularNetworks.map { $0.lowercased() }

    /// Word-boundary match against an ALREADY cleaned, lowercased name:
    /// "espn hd" matches "espn", "espn2" does not.
    nonisolated static func matches(cleaned: String, target: String) -> Bool {
        if cleaned == target { return true }
        return cleaned.hasPrefix(target + " ")
            || cleaned.hasSuffix(" " + target)
            || cleaned.contains(" " + target + " ")
    }

    /// How well-known a channel is: its index in `popularNetworks`, or nil if
    /// it isn't one of them. Lower is more popular.
    ///
    /// The name is cleaned ONCE here and then compared against every network.
    /// Doing it the other way round — asking "does this channel match network
    /// N?" forty times — re-ran the cleaner forty times per channel, which on
    /// a ten-thousand-channel playlist was minutes of work and hung the app on
    /// its loading screen.
    nonisolated static func popularityRank(of channelName: String) -> Int? {
        // A non-US country marker disqualifies the channel outright: "AU: ABC"
        // is the Australian broadcaster, not the American one.
        if let marker = countryMarker(of: channelName),
           marker != "us", marker != "usa",
           foreignPrefixes.contains(marker) {
            return nil
        }
        let cleaned = NameCleaner.clean(channelName).lowercased()
        for (idx, target) in popularNetworksLower.enumerated()
        where matches(cleaned: cleaned, target: target) { return idx }
        return nil
    }

    /// Networks that are popular enough to belong in the Popular Channels row
    /// and the themed rows, but that the user does not want the hero carousel
    /// opening on.
    nonisolated static let heroExcludedNetworks: Set<String> = ["fox news"]

    /// Whether a playlist channel IS the given US network. Convenience over
    /// `popularityRank` for the rare one-off check — never call this in a loop
    /// over the whole playlist.
    nonisolated static func channelMatches(_ channelName: String, network: String) -> Bool {
        if let marker = countryMarker(of: channelName),
           marker != "us", marker != "usa",
           foreignPrefixes.contains(marker) {
            return false
        }
        return matches(cleaned: NameCleaner.clean(channelName).lowercased(),
                       target: network.lowercased())
    }

    /// Maximum number of results returned per result bucket (EPG matches and
    /// channel-name matches). The UI never shows more than this and computing
    /// past the cap just heats the device — a phone with a 10k-channel
    /// playlist was previously scanning the entire list on every keystroke.
    private static let searchResultCap: Int = 80

    /// Minimum query length that triggers a full search. Single-character
    /// queries match thousands of channels and are almost never useful — we
    /// short-circuit them so typing the first letter doesn't kick off a
    /// 10k-channel scan that gets cancelled on the second letter anyway.
    private static let searchMinChars: Int = 2

    private func performSearch() {
        searchTask?.cancel()

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

        // Empty query — clear everything and bail. (Don't show a spinner.)
        if query.isEmpty {
            self.filteredEPGChannels = []
            self.filteredUpcoming = []
            self.filteredNameChannels = []
            self.filteredCategories = []
            self.isSearching = false
            return
        }

        // Sub-threshold query — clear results but keep `isSearching` false so
        // the empty-results panel doesn't flash a skeleton. The user will hit
        // the threshold on the next keystroke and we'll run for real then.
        if query.count < Self.searchMinChars {
            self.filteredEPGChannels = []
            self.filteredUpcoming = []
            self.filteredNameChannels = []
            self.filteredCategories = []
            self.isSearching = false
            return
        }

        self.isSearching = true
        let searchQuery = query
        let resultCap = Self.searchResultCap

        searchTask = Task.detached(priority: .userInitiated) { [weak self, searchQuery, resultCap] in
            guard let self = self else { return }

            // Light debounce only — SearchView already debounces keystrokes
            // for 250 ms before handing the query over, so this just absorbs
            // programmatic double-sets.
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }

            let allChannels   = await self.channels
            let allCategories = await self.categories
            let hidden        = await self.hiddenIDs
            let epg           = await self.epgData
            let now           = await self.currentTime
            let manualOrder   = await self.manualChannelOrder
            let favorites     = await self.favoriteIDs
            let tokens        = searchQuery.lowercased()
                                    .components(separatedBy: " ")
                                    .filter { !$0.isEmpty }

            var orderMap: [Int: Int] = [:]
            for (index, id) in manualOrder.enumerated() { orderMap[id] = index }

            var epgMatches:  [StreamChannel] = []
            var nameMatches: [StreamChannel] = []
            var catMatches:  [StreamCategory] = []
            var upcoming:    [UpcomingAiring] = []
            // The guide is read once per channel id: copies of a channel share it.
            var scannedGuides = Set<String>()
            var guideOwners: [String: [StreamChannel]] = [:]

            // Cap-aware scan — once both buckets are full we can stop scanning
            // entirely. Categories are tiny so we always finish those.
            for channel in allChannels {
                if hidden.contains(channel.id) { continue }

                let lowerName = channel.searchNormalizedName
                let nameMatch = tokens.allSatisfy { lowerName.contains($0) }

                // Skip the EPG dictionary lookup unless the channel has an
                // EPG id at all — saves a hash probe per channel for
                // playlists that don't ship guide data for every entry.
                var guideMatch = false
                if let eID = channel.epgID,
                   let schedule = epg[eID],
                   let program = schedule.first(where: { now >= $0.start && now <= $0.stop }) {
                    let lowerGuide = program.title.lowercased()
                    guideMatch = tokens.allSatisfy { lowerGuide.contains($0) }
                }

                if let eID = channel.epgID, epg[eID] != nil { guideOwners[eID, default: []].append(channel) }

                if guideMatch {
                    if epgMatches.count < resultCap { epgMatches.append(channel) }
                } else if nameMatch {
                    if nameMatches.count < resultCap { nameMatches.append(channel) }
                }

            }

            // Later airings. Every channel sharing a guide shows the same
            // thing, so each guide is read once and the best copy is kept.
            if !Task.isCancelled {
                let horizon = now.addingTimeInterval(14 * 86_400)
                for (eID, owners) in guideOwners where scannedGuides.insert(eID).inserted {
                    guard let schedule = epg[eID] else { continue }
                    var hits: [EPGProgram] = []
                    for program in schedule where program.start > now && program.start < horizon {
                        let lower = program.title.lowercased()
                        if tokens.allSatisfy({ lower.contains($0) }) { hits.append(program) }
                    }
                    guard !hits.isEmpty else { continue }
                    let best = UpcomingAiring.bestChannel(owners, favorites: favorites, order: orderMap)
                    for program in hits {
                        upcoming.append(UpcomingAiring(channel: best, program: program, copies: owners.count))
                    }
                }
                upcoming = UpcomingAiring.merged(upcoming, favorites: favorites, order: orderMap, cap: 60)
            }

            for cat in allCategories where !cat.isHidden {
                let lowerCat = cat.name.lowercased()
                if tokens.allSatisfy({ lowerCat.contains($0) }) {
                    catMatches.append(cat)
                }
            }

            let sortedEPG  = ChannelViewModel.prioritySort(epgMatches,  order: manualOrder, precomputedOrderMap: orderMap)
            let sortedName = ChannelViewModel.prioritySort(nameMatches, order: manualOrder, precomputedOrderMap: orderMap)

            guard !Task.isCancelled else { return }

            let finalCatMatches = catMatches
            let finalUpcoming = upcoming
            await MainActor.run {
                self.filteredEPGChannels  = sortedEPG
                self.filteredUpcoming     = finalUpcoming
                self.filteredNameChannels = sortedName
                self.filteredCategories   = finalCatMatches
                self.isSearching = false

                // Only persist queries the user clearly committed to — skip
                // the partial-typing noise that fired on every keystroke.
                if (!sortedEPG.isEmpty || !sortedName.isEmpty || !finalCatMatches.isEmpty || !finalUpcoming.isEmpty) && searchQuery.count > 2 {
                    self.addRecentQuery(searchQuery)
                }
            }
        }
    }

    func addRecentQuery(_ query: String) {
        let clean = query.lowercased().trimmingCharacters(in: .whitespaces)
        if let idx = recentQueries.firstIndex(of: clean) { recentQueries.remove(at: idx) }
        recentQueries.insert(clean, at: 0)
        if recentQueries.count > 10 { recentQueries = Array(recentQueries.prefix(10)) }
        UserDefaults.standard.set(recentQueries, forKey: settingsPrefix + "recentQueries")
    }
    
    func removeRecentQuery(_ query: String) {
        recentQueries.removeAll { $0 == query }
        UserDefaults.standard.set(recentQueries, forKey: settingsPrefix + "recentQueries")
    }
    
    func clearRecentQueries() {
        recentQueries = []
        UserDefaults.standard.removeObject(forKey: settingsPrefix + "recentQueries")
    }

    nonisolated static func prioritySort(_ channels: [StreamChannel], order: [Int], precomputedOrderMap: [Int: Int]? = nil, scores: [Int: Int]? = nil) -> [StreamChannel] {
        
        let orderMap: [Int: Int]
        if let p = precomputedOrderMap {
            orderMap = p
        } else {
            var map: [Int: Int] = [:]
            for (index, id) in order.enumerated() { map[id] = index }
            orderMap = map
        }
        
        return channels.sorted { a, b in
            let idxA = orderMap[a.id]
            let idxB = orderMap[b.id]
            
            
            if let iA = idxA, let iB = idxB { return iA < iB }
            
            if idxA != nil { return true }
            if idxB != nil { return false }
            
            if let scores = scores {
                let sA = scores[a.id] ?? 0
                let sB = scores[b.id] ?? 0
                if sA != sB { return sA > sB }
            }
            
            
            if a.qualityScore != b.qualityScore { return a.qualityScore > b.qualityScore }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    
    // Not @Published: this is a private resolver cache read only inside this
    // view model (see runSmartSearch / preResolveGames). Publishing it made
    // every pre-resolved game emit objectWillChange, needlessly re-rendering
    // the whole channel UI while the Sports hub warmed matchups in the
    // background.
    var preResolvedCache: [String: StreamChannel] = [:]

    /// Other channels showing the same game, at the same quality, for a
    /// channel opened from a game card: where the player goes when a stream
    /// is too crowded to play. Keyed by the channel playing it.
    var gameBackups: [Int: [StreamChannel]] = [:]
    /// The channel last opened from a game card. Only that one switches to a
    /// backup: a channel opened any other way behaves as it always did.
    var activeGameChannelID: Int?

    /// The next copy of this channel's game to try, taken off the list so
    /// the same one isn't tried twice. Nil when there is none left.
    func takeGameBackup(for channelID: Int) -> StreamChannel? {
        guard var left = gameBackups[channelID], !left.isEmpty else { return nil }
        let next = left.removeFirst()
        gameBackups[channelID] = nil
        gameBackups[next.id] = left
        activeGameChannelID = next.id
        launchedGameIDs[next.id] = launchedGameIDs[channelID]
        return next
    }

    /// Other channels provably showing `game`, for when the one playing it
    /// freezes: the same quality as `current` first, none already tried.
    func backupChannels(for game: ESPNEvent, current: StreamChannel, excluding tried: Set<Int>) -> [StreamChannel] {
        if let saved = gameBackups[current.id]?.filter({ !tried.contains($0.id) }), !saved.isEmpty { return saved }
        guard !(game.isFieldEvent && !game.isRaceEvent) else { return [] }
        let search = gameSearch(for: game)
        let matches = Self.matchGame(
            home: search.home, away: search.away, awayIsEmpty: search.awayIsEmpty,
            network: search.network, gameStart: search.start,
            channels: channels, hiddenIDs: hiddenIDs,
            hiddenCatIDs: Set(categories.filter { $0.isHidden }.map { $0.id }),
            epg: epgData, now: currentTime,
            preferredLanguage: preferredLanguage, preferredQuality: preferredQuality)
        return Self.gameBackups(for: current, in: matches).filter { !tried.contains($0.id) }
    }

    /// The channels that are provably the same game as `winner`, those at its
    /// quality first, best first. Only a proven match counts: a channel merely
    /// carrying the same broadcaster could be showing anything.
    nonisolated static func gameBackups(for winner: StreamChannel, in matches: [GameMatch]) -> [StreamChannel] {
        func quality(_ channel: StreamChannel) -> StreamQuality {
            SmartSearchLogic.detectQuality(channel.name, width: channel.width, height: channel.height)
        }
        let target = quality(winner)
        let others = matches
            .filter { $0.isGame && $0.channel.id != winner.id && $0.channel.streamURL != winner.streamURL }
            .map(\.channel)
        // The same quality first. Another quality only after those, so a game
        // whose every copy at that quality is down still plays.
        let same = others.filter { quality($0) == target }
        let rest = others.filter { quality($0) != target }
        return Array((same + rest).prefix(4))
    }
    /// Channel → the game it was opened for, set whenever a game tap plays a
    /// channel. The player shows THIS game's score rather than guessing one
    /// from the channel and the guide, which once put a Kraken score on a
    /// Bengals stream.
    var launchedGameIDs: [Int: String] = [:]

    /// One game to resolve in the background, worked out on the main actor
    /// where the event's properties live.
    private struct GameSearch: Sendable {
        let id: String
        let home: SmartSearchLogic.SideNames
        let away: SmartSearchLogic.SideNames
        let awayIsEmpty: Bool
        let network: String?
        let start: Date?
    }

    func preResolveGames(_ games: [ESPNEvent]) {
        // Golf has its own search (runGolfSearch) and no two sides to prove.
        let searches: [GameSearch] = games.compactMap { game in
            guard !(game.isFieldEvent && !game.isRaceEvent), preResolvedCache[game.id] == nil else { return nil }
            return gameSearch(for: game)
        }
        guard !searches.isEmpty else { return }

        let inputChannels = self.channels
        let inputHidden = self.hiddenIDs
        let hiddenCatIDs = Set(self.categories.filter { $0.isHidden }.map { $0.id })
        let currentEPG = self.epgData
        let now = self.currentTime
        let pLang = self.preferredLanguage
        let pQual = self.preferredQuality

        Task.detached(priority: .utility) { [weak self, inputChannels, inputHidden, hiddenCatIDs, currentEPG, now, searches, pLang, pQual] in
            guard let self = self else { return }
            for search in searches {
                if await self.preResolvedCache[search.id] != nil { continue }
                let matches = ChannelViewModel.matchGame(
                    home: search.home, away: search.away, awayIsEmpty: search.awayIsEmpty,
                    network: search.network, gameStart: search.start,
                    channels: inputChannels, hiddenIDs: inputHidden, hiddenCatIDs: hiddenCatIDs,
                    epg: currentEPG, now: now, preferredLanguage: pLang, preferredQuality: pQual)
                guard let best = ChannelViewModel.provenChannel(matches) else { continue }
                let backups = ChannelViewModel.gameBackups(for: best, in: matches)
                await MainActor.run {
                    self.preResolvedCache[search.id] = best
                    self.gameBackups[best.id] = backups
                    self.prewarmChannel(best)
                }
            }
        }
    }

    private func gameSearch(for game: ESPNEvent) -> GameSearch {
        let terms = game.searchTerms
        let sides = Self.gameSides(game, home: terms.home, away: terms.away)
        return GameSearch(id: game.id, home: sides.home, away: sides.away, awayIsEmpty: sides.awayIsEmpty,
                          network: game.streamNetworkHint,
                          start: game.gameDate == .distantFuture ? nil : game.gameDate)
    }

    /// Every spelling of each side. A team from the feed brings its full name,
    /// short name, place, nickname and abbreviation; a side given as text (a
    /// surname, a race weekend) brings that text.
    static func gameSides(_ event: ESPNEvent?, home: String, away: String)
        -> (home: SmartSearchLogic.SideNames, away: SmartSearchLogic.SideNames, awayIsEmpty: Bool) {
        let isField = event?.isFieldEvent ?? false
        let homeSide: SmartSearchLogic.SideNames = {
            if let team = event?.homeCompetitor?.team, !isField { return .team(team) }
            return .text(home)
        }()
        let awaySide: SmartSearchLogic.SideNames = {
            if let team = event?.awayCompetitor?.team, !isField { return .team(team) }
            return .text(away)
        }()
        let awayIsEmpty = away.trimmingCharacters(in: .whitespaces).isEmpty && event?.awayCompetitor?.team == nil
        return (homeSide, awaySide, awayIsEmpty)
    }

    /// How one channel scored for one game.
    nonisolated struct GameMatch: Sendable {
        let channel: StreamChannel
        /// Everything, for ranking, including the language and quality
        /// preferences.
        let score: Int
        /// What the channel actually matched: the matchup and the
        /// broadcaster.
        let confidence: Int
        /// Proof it IS the game: both sides named together in one guide entry
        /// around the game's time, or in the channel's own name, with at
        /// least one of them spelled in full. For a one-name event (a race,
        /// a fighter), that name in full. The broadcaster never counts as
        /// proof: "ESPN" names "24/7 ESPN 30 for 30" as surely as the channel
        /// showing the game, and that is how 30 for 30 got played for a
        /// Bengals game.
        let isGame: Bool
        let isNetworkMatch: Bool
        let isContentMatch: Bool
    }

    /// Scores every channel for one game. The one matcher behind tapping a
    /// game, the background pre-resolve, the home hero, Multi-View and
    /// scheduled game recordings, so they all agree on what the game is.
    /// Returns matches best-first.
    nonisolated static func matchGame(home homeSide: SmartSearchLogic.SideNames,
                                      away awaySide: SmartSearchLogic.SideNames,
                                      awayIsEmpty: Bool, network: String?, gameStart: Date?,
                                      channels: [StreamChannel], hiddenIDs: Set<Int>, hiddenCatIDs: Set<Int>,
                                      epg: [String: [EPGProgram]], now: Date,
                                      preferredLanguage pLang: LanguagePreference,
                                      preferredQuality pQual: StreamQuality) -> [GameMatch] {
        let networkWords = Set(SmartSearchLogic.words(network ?? ""))
        let targetNetwork = (network ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // A cheap first look: a text that contains none of these can't name
        // either side, so it isn't worth splitting into words.
        let needles: [String] = {
            var out = Set<String>()
            for variant in homeSide.variants + (awayIsEmpty ? [] : awaySide.variants) {
                if let first = variant.tokens.first, first.count >= 2 { out.insert(first) }
            }
            return Array(out)
        }()
        func mightName(_ text: String) -> Bool {
            guard !text.isEmpty else { return false }
            let lower = text.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            return needles.contains { lower.contains($0) }
        }

        typealias SideMatch = SmartSearchLogic.SideMatch
        /// What one text is worth for the matchup. Both sides in it is the
        /// signal; one side is a lead.
        func matchupScore(_ text: String, weight: Double) -> (score: Int, matched: Bool, proof: Bool) {
            guard mightName(text) else { return (0, false, false) }
            let words = SmartSearchLogic.words(text)
            guard !words.isEmpty else { return (0, false, false) }
            let h = SmartSearchLogic.sideMatch(words, homeSide)
            let a: SideMatch = awayIsEmpty ? .none : SmartSearchLogic.sideMatch(words, awaySide)
            var score = 0.0
            var proof = false
            if h != .none && a != .none {
                // Two whole spellings, or one whole and a partial ("Lakers at
                // BOS"), is the game. Two partials ("LAL @ BOS", two towns)
                // is a lead, not proof: two other teams share those towns.
                proof = h == .full || a == .full
                score = proof ? 2500 : 900
                if h == .full && a == .full { score += 200 }
            } else if h == .full || a == .full {
                score = 700
            } else if h == .partial || a == .partial {
                score = 350
            }
            return (Int(score * weight), score > 0, proof)
        }

        /// The guide entries worth reading: what's on now, and anything
        /// airing from a little before the game's start to well after.
        func candidatePrograms(_ schedule: [EPGProgram]) -> [EPGProgram] {
            var out: [EPGProgram] = []
            if let current = schedule.first(where: { now >= $0.start && now <= $0.stop }) { out.append(current) }
            if let gameStart {
                let windowStart = gameStart.addingTimeInterval(-45 * 60)
                let windowEnd = gameStart.addingTimeInterval(4 * 3600)
                for program in schedule where program.stop > windowStart && program.start < windowEnd {
                    if !out.contains(where: { $0.id == program.id }) { out.append(program) }
                }
            }
            return out
        }

        var results: [GameMatch] = []
        for channel in channels {
            if hiddenIDs.contains(channel.id) || hiddenCatIDs.contains(channel.categoryID) { continue }
            if SmartSearchLogic.isBanner(channel.name) { continue }

            var score = 0
            var isNetMatch = false
            var isContMatch = false
            var isGame = false

            // The broadcaster's name on the channel: a lead for ranking and
            // for the stream list, never proof.
            if !targetNetwork.isEmpty {
                let nameWords = Set(SmartSearchLogic.words(channel.name))
                if !networkWords.isEmpty, networkWords.isSubset(of: nameWords) {
                    score += 1000
                    isNetMatch = true
                } else if channel.name.localizedCaseInsensitiveContains(targetNetwork) {
                    score += 500
                    isNetMatch = true
                }
            }

            var bestGuide = 0
            var guideTitle = ""
            var guideDesc = ""
            if let eID = channel.epgID, let schedule = epg[eID] {
                for program in candidatePrograms(schedule) {
                    let title = matchupScore(program.title, weight: 1.0)
                    let desc = matchupScore(program.description ?? "", weight: 0.72)
                    if title.proof || desc.proof { isGame = true }
                    var entry = max(title.score, desc.score)
                    if entry > 0 {
                        if let gameStart, abs(program.start.timeIntervalSince(gameStart)) <= 30 * 60 {
                            entry += 300
                        } else if now >= program.start && now <= program.stop {
                            entry += 100
                        }
                    }
                    if entry > bestGuide {
                        bestGuide = entry
                        guideTitle = program.title
                        guideDesc = program.description ?? ""
                    }
                }
            }
            if bestGuide > 0 { score += bestGuide; isContMatch = true }

            // Event channels are named for the matchup ("NBA 03: Lakers @
            // Celtics").
            let named = matchupScore(channel.name, weight: 0.85)
            if named.matched { score += named.score; isContMatch = true }
            if named.proof { isGame = true }

            // A one-name event is identified by that name, in full, anywhere
            // on the channel.
            if awayIsEmpty {
                let text = "\(channel.name) \(guideTitle) \(guideDesc)"
                if mightName(text), SmartSearchLogic.sideMatch(SmartSearchLogic.words(text), homeSide) == .full {
                    score += 800
                    isContMatch = true
                    isGame = true
                }
            }

            guard score > 0 || isNetMatch else { continue }
            let confidence = score
            let fullInfo = "\(channel.name) \(guideTitle) \(guideDesc)"

            if score > 0 {
                if SmartSearchLogic.checkLanguageMatch(fullInfo, preference: pLang) {
                    score += 2000
                } else if pLang != .any, let detected = SmartSearchLogic.detectLanguage(fullInfo) {
                    let bothEnglish = pLang == .english && detected == .english
                    if detected != pLang && !bothEnglish { score -= 2000 }
                }
                if pLang != .any, let code = pLang.searchTokens.first {
                    let lower = channel.name.lowercased()
                    if lower.hasPrefix(code + ":") || lower.contains(" " + code + ":") || lower.hasPrefix("[" + code + "]") {
                        score += 5000
                    }
                }
            }

            let q = SmartSearchLogic.detectQuality(fullInfo, width: channel.width, height: channel.height)
            if pQual == .best {
                if q == .fourK { score += 40 } else if q == .fhd { score += 30 } else if q == .hd { score += 20 }
            } else if q == pQual {
                score += 50
            }
            score += channel.qualityScore

            results.append(GameMatch(channel: channel, score: score, confidence: confidence, isGame: isGame,
                                     isNetworkMatch: isNetMatch, isContentMatch: isContMatch))
        }
        results.sort { $0.score > $1.score }
        return results
    }

    /// The channel to play without asking: the best of those that are
    /// provably the game, or nil when none is.
    nonisolated static func provenChannel(_ matches: [GameMatch]) -> StreamChannel? {
        matches.first(where: { $0.isGame })?.channel
    }

    /// The proven channel for a game, synchronously, for the home hero,
    /// Multi-View and game recordings. Cached per game.
    func provenChannel(for game: ESPNEvent) -> StreamChannel? {
        if let cached = preResolvedCache[game.id] { return cached }
        if game.isFieldEvent && !game.isRaceEvent { return nil }
        let search = gameSearch(for: game)
        let matches = Self.matchGame(
            home: search.home, away: search.away, awayIsEmpty: search.awayIsEmpty,
            network: search.network, gameStart: search.start,
            channels: channels, hiddenIDs: hiddenIDs,
            hiddenCatIDs: Set(categories.filter { $0.isHidden }.map { $0.id }),
            epg: epgData, now: currentTime,
            preferredLanguage: preferredLanguage, preferredQuality: preferredQuality)
        guard let winner = Self.provenChannel(matches) else { return nil }
        preResolvedCache[game.id] = winner
        return winner
    }

    func resolveChannel(forGame game: ESPNEvent) -> StreamChannel? {
        provenChannel(for: game)
    }

    /// Finds the stream for a game.
    ///
    /// `event` is the game itself when the caller has it. From it the search
    /// takes every spelling of both teams (see `SmartSearchLogic.SideNames`)
    /// and the game's start time; without it, `home` and `away` are the only
    /// names it has, and "now" is the only time.
    ///
    /// What it looks for, in order of what it's worth: BOTH teams named in
    /// one guide entry that airs around the game's start — that is the game,
    /// and it plays without asking. One team in a guide entry, or the
    /// broadcaster's name on the channel, is a lead; either alone goes to
    /// the pick-a-stream sheet, the two together play.
    ///
    /// The guide is read around the GAME's time, not just whatever is on at
    /// the moment of the tap: the entry for a 7:30 tip-off is what a 7:10
    /// search needs to find, and the entry still running at 9:40 is the same
    /// game. Both words of the guide entry count — the title, and the
    /// description, where many guides put the matchup ("Coverage of the
    /// Lakers' visit to Boston") under a generic title ("NBA Basketball").
    func runSmartSearch(gameID: String? = nil, home: String, away: String, sport: SportType, network: String? = nil, event: ESPNEvent? = nil) {
        // Golf has its own search, and it goes FIRST — ahead of the resolved
        // cache, which the generic resolver may have filled with a channel
        // picked for carrying the right broadcaster rather than the right
        // event. One delegation here covers every caller in the app.
        if sport == .golf {
            runGolfSearch(tournament: home, gameID: gameID)
            return
        }

        if let gid = gameID, let cached = preResolvedCache[gid] {
            launchedGameIDs[cached.id] = gid
            activeGameChannelID = cached.id
            self.isSearchingGame = false
            withAnimation(.easeInOut(duration: 0.4)) { self.channelToAutoPlay = cached }
            self.prewarmChannel(cached)
            return
        }
    
        let inputChannels = self.channels
        let inputHidden = self.hiddenIDs
        let hiddenCatIDs = Set(self.categories.filter { $0.isHidden }.map { $0.id })
        let currentEPG = self.epgData
        let now = self.currentTime
        let manualOrder = self.manualChannelOrder
        let pLang = self.preferredLanguage
        let pQual = self.preferredQuality
        // The game's start, when known and sane; nil leaves "now" as the
        // only time the guide is read at.
        let gameStart: Date? = {
            guard let event, event.gameDate != .distantFuture else { return nil }
            return event.gameDate
        }()
        let (homeSide, awaySide, awayIsEmpty) = Self.gameSides(event, home: home, away: away)
        
        self.isSearchingGame = true; self.suggestedChannels = []; self.channelToAutoPlay = nil
        
        Task.detached(priority: .userInitiated) { [weak self, inputChannels, inputHidden, hiddenCatIDs, currentEPG, now, manualOrder, pLang, pQual, homeSide, awaySide, gameStart, awayIsEmpty] in
            guard let self = self else { return }

            var orderMap: [Int: Int] = [:]
            for (index, id) in manualOrder.enumerated() { orderMap[id] = index }

            let scoredChannels = ChannelViewModel.matchGame(
                home: homeSide, away: awaySide, awayIsEmpty: awayIsEmpty,
                network: network, gameStart: gameStart,
                channels: inputChannels, hiddenIDs: inputHidden, hiddenCatIDs: hiddenCatIDs,
                epg: currentEPG, now: now, preferredLanguage: pLang, preferredQuality: pQual)

            // Plays without asking only a channel that is provably the game.
            if let winner = ChannelViewModel.provenChannel(scoredChannels) {
                let backups = ChannelViewModel.gameBackups(for: winner, in: scoredChannels)
                await MainActor.run {
                    self.gameBackups[winner.id] = backups
                    self.activeGameChannelID = winner.id
                    self.isSearchingGame = false
                    self.suggestedChannels = [winner]
                    withAnimation(.easeInOut(duration: 0.4)) { self.channelToAutoPlay = winner }
                    self.prewarmChannel(winner)
                    if let gid = gameID {
                        self.preResolvedCache[gid] = winner
                        self.launchedGameIDs[winner.id] = gid
                    }
                }
                return
            }


            let networkMatches = scoredChannels.filter { $0.isNetworkMatch }
            let contentMatches = scoredChannels.filter { $0.isContentMatch && !$0.isNetworkMatch } 
            
            var finalSelection: [StreamChannel] = []
            var usedIDs = Set<Int>()
            
            
            for item in networkMatches.prefix(3) {
                finalSelection.append(item.channel)
                usedIDs.insert(item.channel.id)
            }
            
            
            var addedContent = 0
            for item in contentMatches {
                if addedContent >= 2 { break }
                if !usedIDs.contains(item.channel.id) {
                    finalSelection.append(item.channel)
                    usedIDs.insert(item.channel.id)
                    addedContent += 1
                }
            }
            
            
            if finalSelection.count < 5 {
                for item in scoredChannels {
                    if finalSelection.count >= 5 { break }
                    if !usedIDs.contains(item.channel.id) {
                        finalSelection.append(item.channel)
                        usedIDs.insert(item.channel.id)
                    }
                }
            }
            
            
            let finalSorted = ChannelViewModel.prioritySort(finalSelection, order: manualOrder, precomputedOrderMap: orderMap)
            
            await MainActor.run {
                self.isSearchingGame = false
                if finalSorted.isEmpty {
                    self.showNoStreamsAlert = true
                } else {
                    // Nothing is provably the game. Say so, rather than play a
                    // channel that only shares the broadcaster's name, and
                    // offer the leads from the alert.
                    self.suggestedChannels = finalSorted
                    self.showGameNotFoundAlert = true
                    for ch in finalSorted.prefix(3) {
                        self.prewarmChannel(ch)
                    }
                }
            }
        }
    }
    
    /// Finds the stream for a golf tournament, on its own terms.
    ///
    /// The general smart search is built around two named sides and scores a
    /// channel on how many of them it can find. Golf has no sides — it has one
    /// event, whose name lives in the GUIDE rather than in a channel called
    /// "Golf Channel" — so that search kept topping out on the generic sport
    /// match and never reached the confidence needed to play anything. This
    /// looks for the one thing that actually identifies the broadcast: the
    /// tournament's name, in the channel name, the programme title, or the
    /// programme description.
    ///
    /// Ranked strictly, best first:
    ///   1. the full name as a PHRASE in the programme title
    ///   2. every word of it in the title
    ///   3. the phrase in the description
    ///   4. every word of it in the description
    ///   5. the phrase, or every word, in the channel's own name
    ///   6. failing all of that, a channel that is simply about golf
    /// Anything in the first five is specific enough to play outright; a bare
    /// golf channel is offered as a choice instead of guessed at.
    func runGolfSearch(tournament: String, gameID: String? = nil) {
        let phrase = tournament.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let words = SmartSearchLogic.tokenize(tournament)
        guard !phrase.isEmpty || !words.isEmpty else { return }

        let inputChannels = self.channels
        let inputHidden = self.hiddenIDs
        let hiddenCatIDs = Set(self.categories.filter { $0.isHidden }.map { $0.id })
        let currentEPG = self.epgData
        let now = self.currentTime

        self.isSearchingGame = true
        self.suggestedChannels = []
        self.channelToAutoPlay = nil

        Task.detached(priority: .userInitiated) { [weak self, inputChannels, inputHidden, hiddenCatIDs, currentEPG, now] in
            guard let self else { return }

            func allWords(in text: String) -> Bool {
                guard !words.isEmpty else { return false }
                let lower = text.lowercased()
                return words.allSatisfy { lower.contains($0) }
            }
            func hasPhrase(in text: String) -> Bool {
                guard phrase.count > 3 else { return false }
                return text.lowercased().contains(phrase)
            }

            var ranked: [(channel: StreamChannel, rank: Int)] = []
            for channel in inputChannels {
                if inputHidden.contains(channel.id) || hiddenCatIDs.contains(channel.categoryID) { continue }
                if SmartSearchLogic.isBanner(channel.name) { continue }

                var title = ""
                var desc = ""
                if let eID = channel.epgID, let schedule = currentEPG[eID],
                   let programme = schedule.first(where: { now >= $0.start && now <= $0.stop }) {
                    title = programme.title
                    desc = programme.description ?? ""
                }

                let rank: Int
                if hasPhrase(in: title)            { rank = 6 }
                else if allWords(in: title)        { rank = 5 }
                else if hasPhrase(in: desc)        { rank = 4 }
                else if allWords(in: desc)         { rank = 3 }
                else if hasPhrase(in: channel.name) || allWords(in: channel.name) { rank = 2 }
                else if channel.name.localizedCaseInsensitiveContains("golf")
                            || title.localizedCaseInsensitiveContains("golf") { rank = 1 }
                else { continue }

                ranked.append((channel, rank))
            }

            // Best rank first, then the app's usual quality preference.
            let sorted = ranked.sorted {
                $0.rank != $1.rank ? $0.rank > $1.rank : $0.channel.qualityScore > $1.channel.qualityScore
            }

            await MainActor.run {
                self.isSearchingGame = false
                guard let best = sorted.first else {
                    self.showNoStreamsAlert = true
                    return
                }
                let picks = Array(sorted.prefix(15).map(\.channel))
                self.suggestedChannels = picks
                for channel in picks.prefix(3) { self.prewarmChannel(channel) }

                // ALWAYS plays the top of the ranking, including the bare
                // golf-channel tier. Holding that tier back for the picker was
                // the remaining reason golf did not play by itself: plenty of
                // providers carry a tournament on a channel whose guide entry
                // says nothing more specific than "PGA TOUR Golf", and there is
                // no better answer to offer than the best of those. The rest of
                // the ranking is still in `suggestedChannels`, so Stream List
                // shows the alternatives.
                withAnimation(.easeInOut(duration: 0.4)) { self.channelToAutoPlay = best.channel }
                if let gameID { self.preResolvedCache[gameID] = best.channel }
            }
        }
    }

    func showStreamOptions(home: String, away: String, sport: SportType, network: String? = nil) {
        
        let inputChannels = self.channels
        let inputHidden = self.hiddenIDs
        let hiddenCatIDs = Set(self.categories.filter { $0.isHidden }.map { $0.id })
        let currentEPG = self.epgData
        let now = self.currentTime
        let manualOrder = self.manualChannelOrder
        let pLang = self.preferredLanguage
        let pQual = self.preferredQuality
        
        self.isSearchingGame = true; self.suggestedChannels = []; self.channelToAutoPlay = nil
        
        Task.detached(priority: .userInitiated) { [weak self, inputChannels, inputHidden, hiddenCatIDs, currentEPG, now, manualOrder, pLang, pQual] in
            guard let self = self else { return }
            let homeTokens = SmartSearchLogic.tokenize(home)
            let awayTokens = SmartSearchLogic.tokenize(away)
            let targetNetwork = (network ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            
            var orderMap: [Int: Int] = [:]
            for (index, id) in manualOrder.enumerated() { orderMap[id] = index }
            
            func matchCount(_ text: String, tokens: [String]) -> Int {
                let lower = text.lowercased()
                return tokens.filter { lower.contains($0) }.count
            }
            
            struct ChannelScore {
                let channel: StreamChannel
                let score: Int
                let isNetworkMatch: Bool
                let isContentMatch: Bool
            }
            
            var scoredChannels: [ChannelScore] = []
            
            for channel in inputChannels {
                if inputHidden.contains(channel.id) || hiddenCatIDs.contains(channel.categoryID) { continue }
                if SmartSearchLogic.isBanner(channel.name) { continue }
                
                var score = 0
                var isNetMatch = false 
                var isContMatch = false
                
                if !targetNetwork.isEmpty && channel.name.localizedCaseInsensitiveContains(targetNetwork) {
                    score += 1000
                    isNetMatch = true 
                }
                
                var epgTitle = ""
                var epgDesc = ""
                
                if let eID = channel.epgID, let schedule = currentEPG[eID],
                   let program = schedule.first(where: { now >= $0.start && now <= $0.stop }) {
                    epgTitle = program.title
                    epgDesc = program.description ?? ""
                }
                
                let nameH = matchCount(channel.name, tokens: homeTokens)
                let nameA = matchCount(channel.name, tokens: awayTokens)
                let titleH = matchCount(epgTitle, tokens: homeTokens)
                let titleA = matchCount(epgTitle, tokens: awayTokens)
                let descH = matchCount(epgDesc, tokens: homeTokens)
                let descA = matchCount(epgDesc, tokens: awayTokens)
                
                // Weighted by how MANY of the query's words the guide entry
                // carries, not merely whether one did. A golf search is the
                // tournament's name plus the sport, and every golf channel
                // matches "golf" — so a flat bonus left the channel actually
                // showing the tournament level with one showing anything else.
                // The per-word bonus is what separates them.
                if titleH > 0 { score += 500 + 120 * min(titleH - 1, 3); isContMatch = true }
                if titleA > 0 { score += 500; isContMatch = true }
                if descH > 0 { score += 300 + 90 * min(descH - 1, 3); isContMatch = true }
                if descA > 0 { score += 300; isContMatch = true }
                if nameH > 0 { score += 200; isContMatch = true }
                if nameA > 0 { score += 200; isContMatch = true }
                
                let totalH = nameH + titleH + descH
                let totalA = nameA + titleA + descA
                if totalH > 0 && totalA > 0 { score += 300 }
                

                // Same exact-name signal as the smart search above: every word
                // of the event's name present on this channel is what marks it
                // as the one, rather than a generic sport match.
                let haystack = "\(channel.name) \(epgTitle) \(epgDesc)".lowercased()
                if !homeTokens.isEmpty, homeTokens.allSatisfy({ haystack.contains($0) }) {
                    score += 800
                    isContMatch = true
                }

                let fullInfo = "\(channel.name) \(epgTitle) \(epgDesc)"
                
                if score > 0 {
                    if SmartSearchLogic.checkLanguageMatch(fullInfo, preference: pLang) {
                        score += 2000
                    } else if pLang != .any {
                        if let detected = SmartSearchLogic.detectLanguage(fullInfo) {
                            let isEnglishPref = (pLang == .english)
                            let isEnglishDet = (detected == .english)
                            
                            if detected != pLang && !(isEnglishPref && isEnglishDet) {
                                score -= 2000
                            }
                        }
                    }
                    
                    if pLang != .any, let code = pLang.searchTokens.first {
                        let lower = channel.name.lowercased()
                        if lower.hasPrefix(code + ":") || lower.contains(" " + code + ":") || lower.hasPrefix("[" + code + "]") {
                            score += 5000
                        }
                    }
                }
                
                let q = SmartSearchLogic.detectQuality(fullInfo, width: channel.width, height: channel.height)
                if pQual == .best {
                    if q == .fourK { score += 40 }
                    else if q == .fhd { score += 30 }
                    else if q == .hd { score += 20 }
                } else {
                    if q == pQual { score += 50 }
                }
                
                score += channel.qualityScore
                
                if score > 0 || isNetMatch {
                    scoredChannels.append(ChannelScore(channel: channel, score: score, isNetworkMatch: isNetMatch, isContentMatch: isContMatch))
                }
            }
            
            scoredChannels.sort { $0.score > $1.score }
            
            let networkMatches = scoredChannels.filter { $0.isNetworkMatch }
            let contentMatches = scoredChannels.filter { $0.isContentMatch && !$0.isNetworkMatch } 
            
            var finalSelection: [StreamChannel] = []
            var usedIDs = Set<Int>()
            
            for item in networkMatches.prefix(10) {
                finalSelection.append(item.channel)
                usedIDs.insert(item.channel.id)
            }
            
            var addedContent = 0
            for item in contentMatches {
                if addedContent >= 10 { break }
                if !usedIDs.contains(item.channel.id) {
                    finalSelection.append(item.channel)
                    usedIDs.insert(item.channel.id)
                    addedContent += 1
                }
            }
            
            if finalSelection.count < 20 {
                for item in scoredChannels {
                    if finalSelection.count >= 20 { break }
                    if !usedIDs.contains(item.channel.id) {
                        finalSelection.append(item.channel)
                        usedIDs.insert(item.channel.id)
                    }
                }
            }
            
            
            
            
            
            
            
            let sortedByScore = finalSelection
            let scores = Dictionary(firstWins: scoredChannels.map { ($0.channel.id, $0.score) })
            
            let finalSorted = sortedByScore.sorted { a, b in
                let idxA = orderMap[a.id]
                let idxB = orderMap[b.id]
                
                
                if let iA = idxA, let iB = idxB { return iA < iB }
                if idxA != nil { return true }
                if idxB != nil { return false }
                
                
                let sA = scores[a.id] ?? 0
                let sB = scores[b.id] ?? 0
                if sA != sB { return sA > sB }
                
                
                if a.qualityScore != b.qualityScore { return a.qualityScore > b.qualityScore }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
            
            await MainActor.run {
                self.isSearchingGame = false
                if finalSorted.isEmpty {
                    self.showNoStreamsAlert = true
                } else {
                    self.suggestedChannels = finalSorted
                    self.showSelectionSheet = true
                    
                    for ch in finalSorted.prefix(3) {
                        self.prewarmChannel(ch)
                    }
                }
            }
        }
    }
    
    func autoAddGameToMultiView(home: String, away: String, network: String? = nil) {
        let inputChannels = self.channels
        let inputHidden = self.hiddenIDs
        let hiddenCatIDs = Set(self.categories.filter { $0.isHidden }.map { $0.id })
        let currentEPG = self.epgData
        let now = self.currentTime
        let pLang = self.preferredLanguage
        
        Task.detached(priority: .userInitiated) { [weak self, inputChannels, inputHidden, hiddenCatIDs, currentEPG, now, pLang] in
            guard let self = self else { return }
            let homeTokens = SmartSearchLogic.tokenize(home)
            let awayTokens = SmartSearchLogic.tokenize(away)
            let targetNetwork = (network ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            
            func matchCount(_ text: String, tokens: [String]) -> Int {
                let lower = text.lowercased()
                return tokens.filter { lower.contains($0) }.count
            }
            
            struct ChannelScore { let channel: StreamChannel; let score: Int }
            var scoredChannels: [ChannelScore] = []
            
            for channel in inputChannels {
                if inputHidden.contains(channel.id) || hiddenCatIDs.contains(channel.categoryID) { continue }
                if SmartSearchLogic.isBanner(channel.name) { continue }
                
                var score = 0
                if !targetNetwork.isEmpty && channel.name.localizedCaseInsensitiveContains(targetNetwork) { score += 1000 }
                
                var epgTitle = ""
                var epgDesc = ""
                if let eID = channel.epgID, let schedule = currentEPG[eID], let program = schedule.first(where: { now >= $0.start && now <= $0.stop }) { 
                    epgTitle = program.title
                    epgDesc = program.description ?? ""
                }
                
                let nameH = matchCount(channel.name, tokens: homeTokens); let nameA = matchCount(channel.name, tokens: awayTokens)
                let titleH = matchCount(epgTitle, tokens: homeTokens); let titleA = matchCount(epgTitle, tokens: awayTokens)
                
                if titleH > 0 { score += 500 }; if titleA > 0 { score += 500 }
                if nameH > 0 { score += 200 }; if nameA > 0 { score += 200 }
                

                let fullInfo = "\(channel.name) \(epgTitle) \(epgDesc)"
                
                if score > 0 {
                    if SmartSearchLogic.checkLanguageMatch(fullInfo, preference: pLang) {
                        score += 2000
                    } else if pLang != .any {
                        if let detected = SmartSearchLogic.detectLanguage(fullInfo) {
                            let isEnglishPref = (pLang == .english)
                            let isEnglishDet = (detected == .english)
                            if detected != pLang && !(isEnglishPref && isEnglishDet) { score -= 2000 }
                        }
                    }
                    
                    if pLang != .any, let code = pLang.searchTokens.first {
                        let lower = channel.name.lowercased()
                        if lower.hasPrefix(code + ":") || lower.contains(" " + code + ":") || lower.hasPrefix("[" + code + "]") {
                            score += 5000
                        }
                    }
                }
                
                if score > 0 { scoredChannels.append(ChannelScore(channel: channel, score: score)) }
            }
            
            scoredChannels.sort { $0.score > $1.score }
            
            if let best = scoredChannels.first {
                await MainActor.run { self.addToMultiView(best.channel); self.triggerMultiView = true }
            } else {
                 await MainActor.run { self.showNoStreamsAlert = true }
            }
        }
    }

    func moveChannelInSearch(from source: StreamChannel, to destination: StreamChannel, save: Bool = true) {
        
        var isNameList = false
        if let _ = filteredNameChannels.firstIndex(of: source) { isNameList = true }
        else if filteredEPGChannels.firstIndex(of: source) == nil { return } 
        
        
        withAnimation {
            if isNameList {
                guard let fromIdx = filteredNameChannels.firstIndex(of: source),
                      let toIdx = filteredNameChannels.firstIndex(of: destination) else { return }
                
                if fromIdx != toIdx {
                    var list = filteredNameChannels
                    let item = list.remove(at: fromIdx)
                    list.insert(item, at: toIdx)
                    filteredNameChannels = list
                }
            } else {
                guard let fromIdx = filteredEPGChannels.firstIndex(of: source),
                      let toIdx = filteredEPGChannels.firstIndex(of: destination) else { return }
                if fromIdx != toIdx {
                    var list = filteredEPGChannels
                    let item = list.remove(at: fromIdx)
                    list.insert(item, at: toIdx)
                    filteredEPGChannels = list
                }
            }
        }
        
        
        var currentOrder = manualChannelOrder
        
        
        if let idx = currentOrder.firstIndex(of: source.id) { currentOrder.remove(at: idx) }
        
        
        if let destIdx = currentOrder.firstIndex(of: destination.id) {
            
            currentOrder.insert(source.id, at: destIdx)
        } else {
            
            currentOrder.append(destination.id)
            currentOrder.insert(source.id, at: currentOrder.count - 1)
        }
        
        manualChannelOrder = currentOrder
        if save {
            UserDefaults.standard.set(manualChannelOrder, forKey: settingsPrefix + "manualChannelOrder")
        }
    }
    
    func commitChannelOrder() {
        UserDefaults.standard.set(manualChannelOrder, forKey: settingsPrefix + "manualChannelOrder")
    }

    func updateMultiViewSlot(index: Int, channel: StreamChannel?) { guard index >= 0 && index < 4 else { return }; multiViewSlots[index] = channel }
    func swapMultiViewSlots(from sourceIndex: Int, to destIndex: Int) {
        guard sourceIndex >= 0, sourceIndex < 4, destIndex >= 0, destIndex < 4, sourceIndex != destIndex else { return }
        let temp = multiViewSlots[sourceIndex]
        multiViewSlots[sourceIndex] = multiViewSlots[destIndex]
        multiViewSlots[destIndex] = temp
    }
    func addToMultiView(_ channel: StreamChannel) { if let firstEmpty = multiViewSlots.firstIndex(where: { $0 == nil }) { multiViewSlots[firstEmpty] = channel } else { multiViewSlots[3] = channel } }
    func triggerMultiViewFromPlayer(with channel: StreamChannel) { if let firstEmpty = multiViewSlots.firstIndex(where: { $0 == nil }) { multiViewSlots[firstEmpty] = channel } else { multiViewSlots[0] = channel }; triggerMultiView = true }
    func promptRename(name: String, onConfirm: @escaping (String) -> Void) { self.renameInput = name; self.onRenameConfirm = onConfirm; self.showRenameAlert = true }
    /// Commits a rename with the text the alert actually collected.
    ///
    /// The no-argument version read `renameInput`, which the alert's TextField
    /// was supposed to be writing into — but binding a live text field to a
    /// `@Published` property meant every keystroke rebuilt the alert and
    /// discarded the edit, so this read back the ORIGINAL name and the rename
    /// silently did nothing. The view now owns the draft and passes it here.
    func confirmRename(with newName: String) {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        showRenameAlert = false
        renameInput = ""
        guard !clean.isEmpty else { return }
        onRenameConfirm?(clean)
    }

    func confirmRename() { confirmRename(with: renameInput) }
    func triggerRenameChannel(_ c: StreamChannel) { promptRename(name: c.name) { [weak self] n in self?.renameChannel(id: c.id, newName: n) } }
    func triggerRenameCategory(_ c: StreamCategory) { promptRename(name: c.name) { [weak self] n in self?.renameCategory(id: c.id, newName: n) } }
    
    func categorizeSports() {
        let currentChannels = self.channels
        let currentConfigs = self.sportsConfigs
        let currentExclusions = self.excludedSportsIDs
        
        let currentEPG = self.epgData
        let currentMap = self.epgNameMap
        let now = self.currentTime
        
        Task.detached(priority: .utility) { [weak self] in
            var localGroups: [String: [StreamChannel]] = [:]
            for channel in currentChannels {
                if currentExclusions.contains(channel.id) { continue }
                let searchName = (channel.originalName ?? channel.name)
                for config in currentConfigs {
                    if config.keywords.contains(where: { searchName.localizedCaseInsensitiveContains($0) }) { localGroups[config.id, default: []].append(channel); break }
                }
            }
            
            
            func getSortDate(for channel: StreamChannel) -> Date {
                let eID = channel.epgID ?? currentMap[channel.name.lowercased()]
                guard let id = eID, let schedule = currentEPG[id] else { return Date.distantFuture }
                
                
                if let current = schedule.first(where: { now >= $0.start && now <= $0.stop }) {
                    return current.start
                }
                
                if let next = schedule.first(where: { $0.start > now }) {
                    return next.start
                }
                
                return Date.distantFuture
            }
            
            for (key, list) in localGroups {
                localGroups[key] = list.sorted { a, b in
                    let dateA = getSortDate(for: a)
                    let dateB = getSortDate(for: b)
                    
                    
                    if dateA != Date.distantFuture || dateB != Date.distantFuture {
                        if dateA != dateB { return dateA < dateB }
                    }
                    
                    
                    let aLive = NameCleaner.isLiveGameOrPPV(a.name)
                    let bLive = NameCleaner.isLiveGameOrPPV(b.name)
                    if aLive != bLive { return aLive }
                    
                    return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
                }
            }
            let finalGroups = localGroups
            await MainActor.run { [weak self] in self?.sportsChannels = finalGroups }
        }
    }
    
    func loadData(url: String, user: String, pass: String, type: LoginType, silent: Bool = false) async {
        
        if !AccountManager.shared.accounts.isEmpty {
            // With the guide check. Without it this load never fetched the
            // guide at all — and it races `handleAppActivation` at launch, so
            // whichever of the two ran second decided whether the guide was
            // refreshed.
            await loadActiveAccounts(silent: silent, performEpgCheck: true)
            return
        }
        
        
        // Nothing to make an account from.
        guard !url.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let tempAccount = Account(name: "Main", type: type, url: url, username: user, password: pass, isActive: true, stableID: 0)
        
        
        await MainActor.run {
            AccountManager.shared.saveAccount(tempAccount, makeActive: true)
        }
    }

    /// The first load of a playlist the user has just signed in with, run
    /// from the login screen before it lets them in.
    ///
    /// Forced, and with the guide: the channels load from nothing, and the
    /// guide starts downloading the moment they're in rather than on the next
    /// return to the app. `lastEPGUpdate` is one app-wide timestamp, so after
    /// signing out of one provider and into another it vouched for the old
    /// provider's guide, and a new login opened with no programme information.
    ///
    /// Returns whether THIS account produced channels — judged by the
    /// channels' own account, so anything else in the account list can't make
    /// a failed login look like a good one.
    func loadNewlySignedInAccount(_ account: Account) async -> Bool {
        reset()
        await loadActiveAccounts(silent: false, force: true, performEpgCheck: true)
        // Saving the account set off a load of its own (the `$accounts`
        // observer in init) a moment after this one began, and every load
        // cancels the one before it — so the load above ends early, cancelled,
        // with nothing in, and judging by it turned every correct login into
        // "Login Incorrect". The verdict belongs to the load that finishes
        // last: follow each replacement until the newest one is done.
        var awaited: Task<Void, Never>?
        while let latest = currentLoadTask, latest != awaited {
            awaited = latest
            await latest.value
        }
        return channels.contains { $0.accountID == account.id }
    }

    func updateEPG(baseURL: URL, user: String, pass: String, force: Bool = false, silent: Bool = false) async {
        let isStale = isEPGStale

        if !force && !isStale {
            if let cached = EPGService().loadFromDisk(), !cached.epg.isEmpty {
                await MainActor.run { 
                    self.epgData = cached.epg
                    self.epgNameMap = cached.map
                }
                return
            }
        }

        
        var urls: [URL] = []
        let epgUrl = baseURL.appendingPathComponent("xmltv.php")
        var c = URLComponents(url: epgUrl, resolvingAgainstBaseURL: false)
        c?.queryItems = [URLQueryItem(name: "username", value: user), URLQueryItem(name: "password", value: pass)]
        if let finalEPG = c?.url { urls.append(finalEPG) }
        
        if let current = AccountManager.shared.currentAccount {
            for ext in current.externalEPGUrls {
                if let u = URL(string: ext) { urls.append(u) }
            }
        }
        
        await updateEPGFromURLs(urls, silent: silent)
    }
    
    func updateEPGFromURLs(_ urls: [URL], force: Bool = false, silent: Bool = false) async {
        // Two fetches must never share one progress value, but the flag for
        // that CANNOT be `isUpdatingEPG`: callers set that themselves to raise
        // the banner before calling in, so keying off it made this refuse the
        // very work the banner was announcing. This one is owned here alone.
        if await MainActor.run(body: { self.epgFetchInFlight }) {
            print("⏳ [EPG] A fetch is already in flight — skipping this one.")
            return
        }
        lastFetchedEPGUrls = urls
        let sourcesKey = Self.epgSourcesKey(urls)
        let urlsChanged = savedEPGSourcesKey != sourcesKey
        let shouldForce = force || urlsChanged

        if self.epgData.isEmpty {
             if let cached = EPGService().loadFromDisk(), !cached.epg.isEmpty {
                await MainActor.run {
                    self.epgData = cached.epg
                    self.epgNameMap = cached.map
                }
            }
        }
        // After the saved guide is read in: an empty guide always counts as old.
        let isStale = isEPGStale
        
        
        if !shouldForce && !isStale && !self.epgData.isEmpty {
            print("✅ [EPG] Data is fresh. Skipping network fetch.")
            // The caller raises the banner before calling in, so lower it again
            // rather than leaving "Checking for updates..." on screen forever.
            await MainActor.run {
                if self.isUpdatingEPG {
                    self.isUpdatingEPG = false
                    self.stopSmoothingTimer()
                }
            }
            return
        }
        
        
        
        let effectivelySilent = silent || (!self.epgData.isEmpty && !shouldForce)
        
        await MainActor.run {
            self.epgFetchInFlight = true

            if !silent {
                self.isLoading = true
            }
            
            self.visualProgress = 0
            self.epgProgress = 0
            self.loadingStatus = "Updating Guide..."
            
            
            if !effectivelySilent {
                withAnimation(.spring()) { self.isUpdatingEPG = true }
                self.startSmoothingTimer()
            }
        }
        
        let result = await EPGService().fetchAndMergeEPGs(urls: urls) { progress in
            Task { @MainActor in
                self.epgProgress = progress
            }
        }
        
        await MainActor.run {
            self.epgFetchInFlight = false
            self.epgProgress = 1.0
            self.visualProgress = 1.0
            self.epgState.progress = 1.0   // ensure banner shows 100%
            var epg = result.epg
            var map = result.map
            if result.failed > 0 {
                // A guide that didn't come keeps the programmes it had: an
                // outage used to replace a full guide with an empty one and
                // then wait twelve hours before trying again.
                for (id, programs) in self.epgData where epg[id] == nil { epg[id] = programs }
                for (name, id) in self.epgNameMap where map[name] == nil { map[name] = id }
                // Again in an hour, not in two days.
                self.epgRetryAfter = Date().addingTimeInterval(3600)
            } else {
                self.lastEPGUpdateTime = Date()
                self.epgRetryAfter = nil
                self.savedEPGSourcesKey = sourcesKey
            }
            if !epg.isEmpty {
                self.epgData = epg
                self.epgNameMap = map
                Task.detached(priority: .background) { await EPGService().saveToDisk(epg: epg, map: map) }
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                withAnimation(.spring()) { self.isUpdatingEPG = false }
                self.stopSmoothingTimer()
                self.epgState.progress = 0
            }

            self.isLoading = false
        }
    }
    
    
    func updateEPGFromURL(_ url: URL, silent: Bool = false) async {
        await updateEPGFromURLs([url], force: false, silent: silent)
    }
    
    
    var displayEPGProgress: Double {
        return epgState.progress
    }

    func loadSettings() {
        func load<T: Decodable>(_ key: String, type: T.Type) -> T? {
            guard let data = UserDefaults.standard.data(forKey: settingsPrefix + key) else { return nil }
            return try? JSONDecoder().decode(type, from: data)
        }
        self.customHeroIDs = load("customHeroIDs", type: [Int].self) ?? []
        self.renamedChannels = load("renamedChannels", type: [Int: String].self) ?? [:]
        self.renamedCategories = load("renamedCategories", type: [Int: String].self) ?? [:]
        self.categoryColors = load("categoryColors", type: [Int: String].self) ?? [:]
        self.excludedSportsIDs = Set(load("excludedSportsIDs", type: [Int].self) ?? [])
        self.favoriteIDs = Set(load("favoriteChannelIDs", type: [Int].self) ?? [])
        self.hiddenIDs = Set(load("hiddenChannelIDs", type: [Int].self) ?? [])
        
        let loadedRecents = load("recentChannelIDs", type: [Int].self) ?? []
        self.recentIDs = loadedRecents.reduce(into: [Int]()) { if !$0.contains($1) { $0.append($1) } }
        self.manualChannelOrder = savedManualChannelOrder()
        // Empty is the shipping default — see `homeRowOrder`.
        self.homeRowOrder = load("homeRowOrder", type: [String].self) ?? []
        self.recentQueries = UserDefaults.standard.stringArray(forKey: settingsPrefix + "recentQueries") ?? []
        
        if let langRaw = UserDefaults.standard.string(forKey: settingsPrefix + "preferredLanguage"), let lang = LanguagePreference(rawValue: langRaw) { self.preferredLanguage = lang }
        if let qualRaw = UserDefaults.standard.string(forKey: settingsPrefix + "preferredQuality"), let qual = StreamQuality(rawValue: qualRaw) { self.preferredQuality = qual }
        self.hapticsEnabled = UserDefaults.standard.object(forKey: settingsPrefix + "hapticsEnabled") as? Bool ?? true
        
        if let saved = load("sportsConfigs", type: [SportConfig].self) {
            self.sportsConfigs = saved.filter { $0.id != "Other" }.sorted { $0.order < $1.order }
        } else {
            self.sportsConfigs = [
                SportConfig(id: "NFL", name: "NFL", keywords: ["NFL"], order: 0),
                SportConfig(id: "NBA", name: "NBA", keywords: ["NBA"], order: 1),
                SportConfig(id: "MLB", name: "MLB", keywords: ["MLB"], order: 2),
                SportConfig(id: "NHL", name: "NHL", keywords: ["NHL"], order: 3),
                SportConfig(id: "Soccer", name: "Soccer", keywords: ["Soccer", "Premier League", "La Liga", "MLS", "Bundesliga", "Serie A"], order: 4)
            ]
        }
    }
    
    func saveCategorySettings() {
        // Nothing loaded, nothing to say: Settings saves as it closes, and
        // doing that mid-reload wiped the saved order and hidden flags.
        guard !categories.isEmpty else { return }
        struct Wrapper: Codable { let id: Int; var name: String; var isHidden: Bool; var order: Int }
        let wrappers = categories.map { Wrapper(id: $0.id, name: $0.name, isHidden: $0.isHidden, order: $0.order) }
        if let encoded = try? JSONEncoder().encode(wrappers) { UserDefaults.standard.set(encoded, forKey: settingsPrefix + "savedCategories") }
        // Reordering or hiding a category changes neither the category COUNT
        // nor any name, so without this the home shelves kept their old order
        // until the next launch. Every caller of this is a deliberate save, so
        // it's the right place to tell the home screen to rebuild.
        categoryRevision += 1
    }
    
    func saveSportsConfigs() {
        if let encoded = try? JSONEncoder().encode(sportsConfigs) { UserDefaults.standard.set(encoded, forKey: settingsPrefix + "sportsConfigs") }
    }

    func renameChannel(id: Int, newName: String) {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        renamedChannels[id] = clean
        if let encoded = try? JSONEncoder().encode(renamedChannels) { UserDefaults.standard.set(encoded, forKey: settingsPrefix + "renamedChannels") }
        if let index = channels.firstIndex(where: { $0.id == id }) {
            channels[index].name = clean
            applyRenameToCachedCopies(id: id, newName: clean)
            channelRevision += 1
            performSearch(); categorizeSports(); objectWillChange.send()
            // Push the new name into the channel cache as well, so the list a
            // cold launch shows is already correct rather than relying on the
            // rename being re-applied on the way out.
            saveToCache()
        }
    }
    
    /// Rewrites a renamed channel in the derived lists the HOME screen draws
    /// from.
    ///
    /// `featuredChannels`, `popularChannels` and `spotlightGroups` hold
    /// COPIES of the structs — snapshots taken by `refreshFeaturedChannels`,
    /// not references into `channels`. Renaming updated the master list and
    /// nothing else, so the category page (which reads `channels` directly)
    /// showed the new name while every home shelf and the hero kept the old
    /// one. Patching the copies here is instant; rebuilding them would mean
    /// re-running the whole carousel pick for a rename.
    private func applyRenameToCachedCopies(id: Int, newName: String) {
        for i in featuredChannels.indices where featuredChannels[i].id == id {
            featuredChannels[i].name = newName
        }
        for i in popularChannels.indices where popularChannels[i].id == id {
            popularChannels[i].name = newName
        }
        for gi in spotlightGroups.indices {
            guard spotlightGroups[gi].channels.contains(where: { $0.id == id }) else { continue }
            var updated = spotlightGroups[gi].channels
            for ci in updated.indices where updated[ci].id == id { updated[ci].name = newName }
            spotlightGroups[gi] = SpotlightGroup(id: spotlightGroups[gi].id,
                                                 title: spotlightGroups[gi].title,
                                                 channels: updated)
        }
        for (key, list) in sportsChannels {
            guard list.contains(where: { $0.id == id }) else { continue }
            var updated = list
            for ci in updated.indices where updated[ci].id == id { updated[ci].name = newName }
            sportsChannels[key] = updated
        }
        for i in multiViewSlots.indices where multiViewSlots[i]?.id == id {
            multiViewSlots[i]?.name = newName
        }
        if miniPlayerChannel?.id == id { miniPlayerChannel?.name = newName }
    }

    func renameCategory(id: Int, newName: String) {
        renamedCategories[id] = newName
        if let encoded = try? JSONEncoder().encode(renamedCategories) { UserDefaults.standard.set(encoded, forKey: settingsPrefix + "renamedCategories") }
        if let index = categories.firstIndex(where: { $0.id == id }) { categories[index].name = newName; objectWillChange.send() }
        categoryRevision += 1
    }
    
    func toggleFavorite(_ id: Int) {
        if favoriteIDs.contains(id) {
            triggerHaptic(.light)
            favoriteIDs.remove(id)
            FavoriteFolders.shared.removeEverywhere(id)
        } else {
            triggerHaptic(.medium)
            favoriteIDs.insert(id)
        }
        saveFavoriteIDs()
    }

    /// Favorites a channel without a haptic, for adding it to a folder.
    func addFavoriteQuietly(_ id: Int) {
        guard !favoriteIDs.contains(id) else { return }
        favoriteIDs.insert(id)
        saveFavoriteIDs()
    }

    private func saveFavoriteIDs() {
        if let d = try? JSONEncoder().encode(Array(favoriteIDs)) { UserDefaults.standard.set(d, forKey: settingsPrefix + "favoriteChannelIDs") }
    }
    func hideChannel(_ id: Int) { hiddenIDs.insert(id); if let d = try? JSONEncoder().encode(Array(hiddenIDs)) { UserDefaults.standard.set(d, forKey: settingsPrefix + "hiddenChannelIDs") } }
    func unhideChannel(_ id: Int) { hiddenIDs.remove(id); if let d = try? JSONEncoder().encode(Array(hiddenIDs)) { UserDefaults.standard.set(d, forKey: settingsPrefix + "hiddenChannelIDs") } }
    func hideCategory(_ id: Int) { if let idx = categories.firstIndex(where: { $0.id == id }) { categories[idx].isHidden = true; saveCategorySettings() } }
    func categoryColor(for id: Int) -> Color? { guard let hex = categoryColors[id] else { return nil }; return Color(hex: hex) }
    func setCategoryColor(id: Int, hex: String?) { if let hex { categoryColors[id] = hex } else { categoryColors.removeValue(forKey: id) }; if let d = try? JSONEncoder().encode(categoryColors) { UserDefaults.standard.set(d, forKey: settingsPrefix + "categoryColors") } }
    func addToRecent(_ id: Int) { recentIDs.removeAll { $0 == id }; recentIDs.insert(id, at: 0); if recentIDs.count > 20 { recentIDs = Array(recentIDs.prefix(20)) }; if let d = try? JSONEncoder().encode(recentIDs) { UserDefaults.standard.set(d, forKey: settingsPrefix + "recentChannelIDs") } }
    func removeFromRecent(_ id: Int) { if let idx = recentIDs.firstIndex(of: id) { recentIDs.remove(at: idx); if let d = try? JSONEncoder().encode(recentIDs) { UserDefaults.standard.set(d, forKey: settingsPrefix + "recentChannelIDs") } } }
    
    nonisolated static func parseM3U(content: String, idOffset: Int, accountID: UUID) async -> ([StreamChannel], [StreamCategory], String?, [Int: Int]) {
        var channels: [StreamChannel] = []; var categories: [StreamCategory] = []; var catNames = Set<String>()
        // Line-number id the last build gave each channel -> the id it has now.
        var legacy: [Int: Int] = [:]
        var seenKeys: [String: Int] = [:]
        var usedIDs = Set<Int>()
        var epgUrl: String? = nil
        let lines = content.components(separatedBy: .newlines); var current: StreamChannel? = nil
        
        for i in 0..<lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXTM3U") {
                // Both spellings are in use, and either can list several guides.
                if let urlRange = line.range(of: "(x-tvg-url|url-tvg)=\"[^\"]*\"", options: .regularExpression) {
                    let attribute = line[urlRange]
                    epgUrl = attribute.drop(while: { $0 != "\"" }).dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                }
            } else if line.hasPrefix("#EXTINF") {
                var name = "Unknown Channel"; var logo: String? = nil; var group = "Uncategorized"; var eID: String? = nil
                if let comma = line.lastIndex(of: ",") { name = String(line[comma...].dropFirst()).trimmingCharacters(in: .whitespaces) }
                if let gr = line.range(of: "group-title=\"(.*?)\"", options: .regularExpression) { group = String(line[gr]).replacingOccurrences(of: "group-title=\"", with: "").replacingOccurrences(of: "\"", with: "") }
                if let lo = line.range(of: "tvg-logo=\"(.*?)\"", options: .regularExpression) { logo = String(line[lo]).replacingOccurrences(of: "tvg-logo=\"", with: "").replacingOccurrences(of: "\"", with: "") }
                if let tid = line.range(of: "tvg-id=\"(.*?)\"", options: .regularExpression) { eID = String(line[tid]).replacingOccurrences(of: "tvg-id=\"", with: "").replacingOccurrences(of: "\"", with: "") }
                // Stable from one launch to the next. `hashValue` is not: it
                // changes on every launch, so an M3U group's hidden flag,
                // colour and position were lost each time.
                let catID = ChannelViewModel.stableID(for: group)
                if !catNames.contains(group) { categories.append(StreamCategory(id: catID, name: group)); catNames.insert(group) }
                
                
                // Where a channel sat in the file used to be its id, so a
                // provider adding one line moved every favourite onto the
                // channel next to it. The id now comes from the channel itself.
                var key = "\(eID ?? "")|\(group)|\(name)"
                let repeats = seenKeys[key, default: 0]
                seenKeys[key] = repeats + 1
                if repeats > 0 { key += "#\(repeats)" }
                let originalID = ChannelViewModel.m3uLocalID(for: key, avoiding: &usedIDs)
                legacy[i + idOffset] = originalID + idOffset
                current = StreamChannel(id: originalID + idOffset, name: name, streamURL: "", icon: logo, categoryID: catID + idOffset, originalName: name, epgID: eID, hasArchive: false, originalID: originalID, accountID: accountID)
            } else if !line.hasPrefix("#") && !line.isEmpty && current != nil {
                var fin = current!; fin.streamURL = line; fin.name = NameCleaner.clean(fin.name); channels.append(fin); current = nil
            }
        }
        return (channels, categories, epgUrl, legacy)
    }

    /// An M3U channel's id within its account: the same for the same channel
    /// on every load, and below the 100,000,000 each account is given.
    nonisolated static func m3uLocalID(for key: String, avoiding used: inout Set<Int>) -> Int {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        var id = Int(hash % 99_999_999) + 1
        while used.contains(id) { id = id % 99_999_999 + 1 }
        used.insert(id)
        return id
    }

    /// Picks up the settings `moveM3USettings` just rewrote.
    private func reloadChannelKeyedSettings() {
        func load<T: Decodable>(_ key: String, type: T.Type) -> T? {
            guard let data = UserDefaults.standard.data(forKey: settingsPrefix + key) else { return nil }
            return try? JSONDecoder().decode(type, from: data)
        }
        favoriteIDs = Set(load("favoriteChannelIDs", type: [Int].self) ?? [])
        hiddenIDs = Set(load("hiddenChannelIDs", type: [Int].self) ?? [])
        recentIDs = load("recentChannelIDs", type: [Int].self) ?? []
        customHeroIDs = load("customHeroIDs", type: [Int].self) ?? []
        renamedChannels = load("renamedChannels", type: [Int: String].self) ?? [:]
        manualChannelOrder = savedManualChannelOrder()
    }

    /// Saved as a plain list, but only ever read back as JSON, so a custom
    /// channel order was lost on every launch. Reads both.
    private func savedManualChannelOrder() -> [Int] {
        let key = settingsPrefix + "manualChannelOrder"
        if let ids = UserDefaults.standard.array(forKey: key) as? [Int] { return ids }
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([Int].self, from: data)) ?? []
    }

    /// The saved settings that name channels by id.
    nonisolated static let channelKeyedSettings = [
        "favoriteChannelIDs", "favoriteChannelOrder", "hiddenChannelIDs",
        "recentChannelIDs", "manualChannelOrder", "customHeroIDs", "renamedChannels"
    ]

    /// Moves one M3U account's saved favourites, hidden channels, renames and
    /// orders from the old line-number ids to the new ones, once. The old
    /// values are kept under a backup key. Returns whether anything moved.
    nonisolated static func moveM3USettings(account: Account, legacy: [Int: Int]) -> Bool {
        let defaults = UserDefaults.standard
        let done = "m3uStableIDs_\(account.id.uuidString)"
        guard !defaults.bool(forKey: done), !legacy.isEmpty else { return false }
        let low = account.stableID * 100_000_000, high = low + 100_000_000
        // Anything not found is left alone rather than thrown away.
        func move(_ id: Int) -> Int? {
            guard (low..<high).contains(id) else { return id }
            return legacy[id] ?? id
        }
        func moveList(_ ids: [Int]) -> [Int] {
            var seen = Set<Int>()
            return ids.compactMap(move).filter { seen.insert($0).inserted }
        }
        var backup: [String: Any] = [:]
        var changed = false
        for key in channelKeyedSettings {
            guard let stored = defaults.object(forKey: key) else { continue }
            backup[key] = stored
            if let data = stored as? Data {
                if key == "renamedChannels" {
                    guard let names = try? JSONDecoder().decode([Int: String].self, from: data) else { continue }
                    var moved: [Int: String] = [:]
                    for (id, name) in names { if let new = move(id) { moved[new] = name } }
                    if let out = try? JSONEncoder().encode(moved) { defaults.set(out, forKey: key); changed = true }
                } else if let ids = try? JSONDecoder().decode([Int].self, from: data),
                          let out = try? JSONEncoder().encode(moveList(ids)) {
                    defaults.set(out, forKey: key); changed = true
                }
            } else if let ids = stored as? [Int] {
                defaults.set(moveList(ids), forKey: key); changed = true
            }
        }
        defaults.set(backup, forKey: "m3uIDBackup_\(account.id.uuidString)")
        defaults.set(true, forKey: done)
        return changed
    }
    
    /// 48 bits of FNV-1a: the same for the same text on every launch, and far
    /// above any id a provider hands out, so the two never meet.
    nonisolated static func stableID(for text: String) -> Int {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return Int(hash & 0x0000_FFFF_FFFF_FFFF) | (1 << 48)
    }

    /// A username or password as one segment of a stream address. Ordinary
    /// ones come back unchanged; a `/`, `?` or `#` in one broke every address.
    nonisolated static func pathSegment(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#;%"))) ?? text
    }

    nonisolated static private func buildApiUrl(base: URL, user: String, pass: String, action: String) async throws -> URL {
        var c = URLComponents(url: base.appendingPathComponent("player_api.php"), resolvingAgainstBaseURL: false)
        c?.queryItems = [URLQueryItem(name: "username", value: user), URLQueryItem(name: "password", value: pass), URLQueryItem(name: "action", value: action)]
        guard let url = c?.url else { throw URLError(.badURL) }
        return url
    }
    
    nonisolated static func processCategories(_ loadedCats: [StreamCategory], prefix: String, idOffset: Int) async -> [StreamCategory] {
        // Renames are written by renameCategory under the GLOBAL key (its
        // settingsPrefix is empty), keyed by the displayed category id
        // (originalID + idOffset). Reading them here under the account-prefixed
        // key is why renames never survived a reload — the two keys never
        // matched. Read the same global key the write uses.
        var mutable = loadedCats; let data = UserDefaults.standard.data(forKey: "renamedCategories") ?? Data()
        let renames = (try? JSONDecoder().decode([Int: String].self, from: data)) ?? [:]
        
        
        // Read from the key `saveCategorySettings` writes. Only a per-account
        // key was read here, which nothing writes, so hidden categories came
        // back and the order reset on every reload.
        if let savedMap = savedCategorySettings(prefix: prefix) {
            
            for i in 0..<mutable.count {
                let originalID = mutable[i].id
                
                mutable[i] = StreamCategory(id: originalID + idOffset, name: mutable[i].name)
                
                // Saved under the DISPLAYED id (raw + idOffset), which is what
                // saveCategorySettings writes, so look it up the same way.
                if let s = savedMap[originalID + idOffset] {
                    var c = mutable[i]
                    c.isHidden = s.isHidden
                    c.order = s.order
                    
                    // The provider's current name unless the user renamed it.
                    if let custom = renames[originalID + idOffset] { c.name = custom }
                    mutable[i] = c
                } else {
                    if let custom = renames[originalID + idOffset] { mutable[i].name = custom }
                    mutable[i].order = 9999 + i
                }
            }
            
             return mutable.sorted { $0.order < $1.order }
        }
        
        for i in 0..<mutable.count { 
            let originalID = mutable[i].id
            
            mutable[i] = StreamCategory(id: originalID + idOffset, name: mutable[i].name)
            // Renames are stored under the DISPLAYED id (raw + idOffset) — the
            // same id renameCategory is handed. Looking them up under the raw
            // id here meant a rename made before the first saveCategorySettings
            // was dropped on the next launch.
            if let custom = renames[originalID + idOffset] { mutable[i].name = custom }
            mutable[i].order = i + idOffset
        }
        return mutable.sorted { $0.order < $1.order }
    }
    
    /// The user's saved channel renames, exactly as `renameChannel` writes
    /// them: under the GLOBAL key (its `settingsPrefix` is empty), keyed by
    /// the DISPLAYED id (raw + idOffset).
    ///
    /// Both halves used to be wrong on the read side — an account-prefixed
    /// key that nothing ever writes, looked up by the provider's raw id — so
    /// a channel rename never survived a reload. `processCategories` above
    /// carries the same two fixes for categories; channels were missed.
    nonisolated static func loadChannelRenames() -> [Int: String] {
        let data = UserDefaults.standard.data(forKey: "renamedChannels") ?? Data()
        return (try? JSONDecoder().decode([Int: String].self, from: data)) ?? [:]
    }

    /// Looks a rename up for a processed channel. The raw-id fallback honours
    /// anything stored by a build that keyed on the provider's own id.
    nonisolated static func renamedName(for channel: StreamChannel, in renames: [Int: String]) -> String? {
        renames[channel.id] ?? channel.originalID.flatMap { renames[$0] }
    }

    /// Applies saved renames to already-processed channels. Used by the M3U
    /// path, which builds its channels in `parseM3U` and so never went
    /// through `processChannels` — meaning renames were not merely lost on
    /// reload there, they were never applied at all.
    nonisolated static func applyChannelRenames(_ channels: [StreamChannel]) -> [StreamChannel] {
        let renames = loadChannelRenames()
        guard !renames.isEmpty else { return channels }
        return channels.map { channel in
            guard let custom = renamedName(for: channel, in: renames) else { return channel }
            var c = channel
            c.name = custom
            return c
        }
    }

    nonisolated static func processChannels(_ raw: [StreamChannel], safeURL: String, user: String, pass: String, prefix: String, idOffset: Int, accountID: UUID) async -> [StreamChannel] {
        let renames = loadChannelRenames()
        let user = pathSegment(user), pass = pathSegment(pass)
        return raw.map { 
            var c = $0
            c.originalID = c.id
            c.accountID = accountID
            c.id = c.id + idOffset 
            c.categoryID = c.categoryID + idOffset 
            c.streamURL = "\(safeURL)/live/\(user)/\(pass)/\($0.id).m3u8"
            c.originalName = c.name
            if let custom = ChannelViewModel.renamedName(for: c, in: renames) { c.name = custom }
            else { c.name = NameCleaner.clean(c.name) }
            return c 
        }
    }
    
    func buildTimeshiftURL(channel: StreamChannel, targetDate: Date, program: EPGProgram) async -> URL? {
        await CatchupService.shared.url(for: channel, from: targetDate, to: max(program.stop, targetDate.addingTimeInterval(60)))
    }
    
    private func startSmoothingTimer() {
        stopSmoothingTimer()
        self.visualProgress = 0
        self.epgProgress = 0
        self.epgState.progress = 0
        // 10 fps is imperceptibly smooth for a progress ring and avoids
        // flooding ChannelViewModel.objectWillChange (which would force
        // re-renders of every channel list, category grid, etc.).
        smoothingTimer = Timer.publish(every: 0.1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self = self, self.isUpdatingEPG else { return }
                let diff = self.epgProgress - self.visualProgress
                if abs(diff) > 0.001 {
                    self.visualProgress += diff * 0.25   // faster catch-up at 10 fps
                } else {
                    self.visualProgress = self.epgProgress
                }
                // Write only to the isolated state object — never to self.
                self.epgState.progress = self.visualProgress
            }
    }

    func triggerHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        if hapticsEnabled {
            let generator = UIImpactFeedbackGenerator(style: style)
            generator.impactOccurred()
        }
    }
    
    func triggerSelectionHaptic() {
        if hapticsEnabled {
            let generator = UISelectionFeedbackGenerator()
            generator.selectionChanged()
        }
    }
    
    func triggerNotificationHaptic(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        if hapticsEnabled {
            let generator = UINotificationFeedbackGenerator()
            generator.notificationOccurred(type)
        }
    }

    private func stopSmoothingTimer() {
        smoothingTimer?.cancel()
        smoothingTimer = nil
    }

    /// A tap on the Channels widget. From a cold start the channels have to
    /// load first.
    func openChannelFromOutside(id: Int) {
        outsideRequest?.cancel()
        outsideRequest = Task {
            for _ in 0..<120 {
                if !isLoading, let channel = channels.first(where: { $0.id == id }) {
                    // Closes whatever is over the main screen.
                    NotificationCenter.default.post(name: .nebuloDeepLinkWillPresent, object: nil)
                    try? await Task.sleep(for: .milliseconds(450))
                    guard !Task.isCancelled else { return }
                    channelFromOutside = channel
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
            }
        }
    }

    func orderedFavoriteChannels() -> [StreamChannel] {
        let favOrder = UserDefaults.standard.array(forKey: settingsPrefix + "favoriteChannelOrder") as? [Int] ?? []
        let favSet = favoriteIDs
        var orderMap: [Int: Int] = [:]
        for (i, id) in favOrder.enumerated() { orderMap[id] = i }

        return channels
            .filter { favSet.contains($0.id) }
            .sorted { a, b in
                let ia = orderMap[a.id]
                let ib = orderMap[b.id]
                if let ia = ia, let ib = ib { return ia < ib }
                if ia != nil { return true }
                if ib != nil { return false }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
    }

    func moveFavoriteChannels(from source: IndexSet, to destination: Int) {
        var ordered = orderedFavoriteChannels()
        ordered.move(fromOffsets: source, toOffset: destination)
        let newOrder = ordered.map { $0.id }
        UserDefaults.standard.set(newOrder, forKey: settingsPrefix + "favoriteChannelOrder")
        objectWillChange.send()
    }

    func scheduledRecording(for game: ESPNEvent) -> Recording? {
        // By title for those set before recordings knew their game.
        let titles = [Self.recordingTitle(for: game).lowercased(), game.shortName.lowercased()]
        return RecordingManager.shared.recordings.first { rec in
            guard rec.status == .scheduled else { return false }
            if let id = rec.gameID { return id == game.id }
            return titles.contains((rec.programTitle ?? "").lowercased())
                && abs(rec.startTime.timeIntervalSince(game.gameDate)) < 12 * 3600
        }
    }

    /// Full team names ("Los Angeles Lakers at Boston Celtics") rather than
    /// the three-letter shortName.
    static func recordingTitle(for game: ESPNEvent) -> String {
        let away = game.awayCompetitor?.team?.displayName ?? game.awayCompetitor?.athlete?.displayName
        let home = game.homeCompetitor?.team?.displayName ?? game.homeCompetitor?.athlete?.displayName
        if let away, let home, !away.isEmpty, !home.isEmpty { return "\(away) at \(home)" }
        return game.shortName
    }

    func toggleGameRecording(game: ESPNEvent, sport: SportType) {
        if let existing = scheduledRecording(for: game) {
            triggerHaptic(.light)
            RecordingManager.shared.deleteRecording(existing)
            return
        }
        // Under way already: a second copy would only take another connection.
        if RecordingManager.shared.gameIDsBeingRecorded.contains(game.id) {
            triggerHaptic(.light)
            return
        }

        guard let channel = provenChannel(for: game) else {
            triggerNotificationHaptic(.error)
            showNoStreamsAlert = true
            return
        }

        let startTime = game.gameDate
        let endTime = startTime.addingTimeInterval(3 * 3600)

        // A recording got armed — the one state change here that deserves
        // the full "success" tap.
        triggerNotificationHaptic(.success)
        RecordingManager.shared.scheduleRecording(
            channel: channel,
            startTime: startTime,
            endTime: endTime,
            programTitle: Self.recordingTitle(for: game),
            category: .sports,
            gameID: game.id
        )
    }
}
