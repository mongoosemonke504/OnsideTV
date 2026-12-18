import SwiftUI
import UIKit

/// Pre-warms the keyboard for the search overlay. UIKit defers a keyboard
/// requested from INSIDE a view-controller transition until that transition
/// finishes — which made the keyboard trail the cover's slide-up. A hidden
/// text field in the MAIN hierarchy becomes first responder the instant the
/// search pill is tapped, so the keyboard rises WITH the cover; SearchView
/// steals focus once it lands and the keyboard simply stays up.
@MainActor
final class KeyboardSummoner {
    static let shared = KeyboardSummoner()
    weak var field: UITextField?
    /// True only during the one-time launch warm below. Outside it the
    /// pre-warm field can never become first responder, so UIKit's habit of
    /// restoring the presenting hierarchy's first responder after a cover
    /// dismisses can't resurface the keyboard behind the user's back.
    private(set) var armed = false
    private var didWarmProcess = false

    /// One-time silent become+resign in the same runloop pass. The system
    /// keyboard process loads lazily, so the FIRST becomeFirstResponder of a
    /// session stalls for a beat before the rise animation even starts —
    /// this spins it up at launch so the search field's first real focus is
    /// as instant as every later one. Back-to-back become/resign never
    /// shows the keyboard.
    func warmProcessIfNeeded() {
        guard !didWarmProcess, let field, field.window != nil else { return }
        didWarmProcess = true
        armed = true
        field.becomeFirstResponder()
        field.resignFirstResponder()
        armed = false
    }
}

struct KeyboardPrewarmField: UIViewRepresentable {
    final class PrewarmTextField: UITextField {
        override var canBecomeFirstResponder: Bool { KeyboardSummoner.shared.armed }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            // Deferred a tick: becomeFirstResponder mid-layout is ignored.
            DispatchQueue.main.async { KeyboardSummoner.shared.warmProcessIfNeeded() }
        }
    }
    func makeUIView(context: Context) -> UITextField {
        let tf = PrewarmTextField(frame: .zero)
        tf.autocorrectionType = .no
        tf.autocapitalizationType = .none
        KeyboardSummoner.shared.field = tf
        return tf
    }
    func updateUIView(_ uiView: UITextField, context: Context) {}
}

/// The Search SECTION, matching the reference design:
///   • Giant heavy "Search" title; the field itself lives in the app's
///     bottom bar (it morphs out of the dock), bound in via `queryText`.
///   • Empty query  → live games, recents, Browse grid
///   • Typing       → All / Channels / EPG / Recordings scope chips,
///                    "TOP RESULT" hero card, then section lists
struct SearchView: View {
    @ObservedObject var viewModel: ChannelViewModel
    /// Optional so the multi-view search overlay can omit it. When present, the
    /// empty-query screen surfaces live games and recent channels.
    var scoreViewModel: ScoreViewModel? = nil
    let accentColor: Color
    /// The query, owned by whoever renders the field (the main bottom bar,
    /// or the multi-view overlay's own field).
    @Binding var queryText: String
    let playAction: (StreamChannel) -> Void
    let onCategorySelect: (StreamCategory) -> Void
    let onDismiss: () -> Void
    /// Multi-view overlay: shows a circular ✕ in the chrome row.
    var showsCloseButton: Bool = false

    private enum Scope: String, CaseIterable {
        case all = "All", channels = "Channels", epg = "EPG",
             categories = "Categories", teams = "Teams", recordings = "Recordings"
    }

    /// The page the pager is on. Optional because `scrollPosition` is.
    @State private var scrolledScope: Scope? = .all
    private var scope: Scope { scrolledScope ?? .all }

    /// Live scroll depth of the ACTIVE page, driving the header slide. A LEAF,
    /// so a scroll frame moves the header and re-renders nothing else. Same
    /// mechanism as the Sports and Favorites hubs.
    @State private var headerScroll = ScrollProgress()
    /// Height of the big title — how far the header travels before the scope
    /// chips reach the top.
    @State private var bigTitleHeight: CGFloat = 56
    /// Height of the WHOLE floating header. Each page reserves exactly this,
    /// and it never changes as the header collapses (the header SLIDES, it
    /// does not resize), so the two cannot drift apart.
    @State private var headerHeight: CGFloat = 120
    /// Distance from the top of the display to the top of the header. Used
    /// only to tell the backdrop how far up to reach — never in any layout.
    @State private var safeTop: CGFloat = 112
    /// Breathing room between the chips and the first result.
    private static let headerClearance: CGFloat = 24
    /// The top content inset each scroll view applies on its own — see
    /// `reserve(insetTop:)`. Keyed by page, because the two kinds differ.
    /// Plain `@State`, unlike the per-frame scroll depth: it is written only
    /// when an inset is first learned or changes, which is once per page.
    @State private var pageInsets: [String: CGFloat] = [:]
    /// Each scope page's own scroll depth, as the Sports hub keeps them.
    @State private var pageDepths: [String: CGFloat] = [:]

    /// Points the header at a scroll depth: how far it has slid, and how far
    /// the compact title has grown in. The Sports hub's, unchanged.
    private func applyHeaderDepth(_ scrolled: CGFloat) {
        headerScroll.set(scrolled)
        titleProgress.set(min(max(scrolled / max(bigTitleHeight, 1), 0), 1))
    }

    /// How much a page must leave clear at its top, given the inset its
    /// scroll view has ALREADY applied.
    ///
    /// The header sits `safeTop` below the top of the display, and content
    /// belongs `headerHeight` + clearance below that. But the two kinds of
    /// page can start from different places: the scoped pages live inside
    /// the pager, which may hand them the window's safe area as a content
    /// inset, while the browse page is a bare scroll view that
    /// ignores the safe area and gets no inset at all. Padded identically,
    /// the browse page's content landed a whole chrome row too high — the
    /// title over the Recently Watched header. Subtracting each page's own
    /// measured inset makes both land in the same place by construction.
    private func reserve(insetTop: CGFloat) -> CGFloat {
        max(0, safeTop + headerHeight + Self.headerClearance - insetTop)
    }

    /// Teams and leagues whose names match the query, offered for one-tap
    /// following. Ranked in a `.task(id:)` rather than in the body, so typing
    /// never runs the catalog scan mid-render.
    @State private var favoritableHits: [ScoreViewModel.FavoritableHit] = []
    /// True when what was typed IS a team or league name rather than merely
    /// touching one — "arse" → Arsenal leads the results; "sports" → the
    /// channels lead and the follow rows sit below them.
    @State private var favoritableLeads = false
    /// The Coming Up row whose options are open.
    @State private var airingChoice: UpcomingAiring?
    @ObservedObject private var recordingManager = RecordingManager.shared
    @ObservedObject private var showReminders = ShowReminders.shared

    private func rankFavoritables() {
        guard let svm = scoreViewModel else {
            favoritableHits = []
            favoritableLeads = false
            return
        }
        let needle = query.lowercased()
        // Ranked deep once; the All scope shows only the head of the list and
        // the Teams chip shows the rest, so switching scopes never re-ranks.
        let hits = svm.favoritableMatches(for: needle, limit: 30)
        favoritableHits = hits
        favoritableLeads = !needle.isEmpty
            && (hits.first?.displayName.lowercased().hasPrefix(needle) ?? false)
    }

    @State private var pushTask: Task<Void, Never>? = nil
    /// True between a keystroke and the debounced hand-off, so the results
    /// area shows the skeleton instead of flashing the browse content.
    @State private var pushPending = false

    /// Browse content (live games, recents, categories) lands one runloop
    /// tick after the overlay: the first frame (nebula + title + field)
    /// presents instantly, and the heavy shelves join on the next frame —
    /// early enough that the user never registers them as missing, late
    /// enough that their build can't hold the whole presentation hostage.
    @State private var browseReady = false

    /// 0 at rest, 1 once the big "Search" title has scrolled away — same
    /// compact mode as the Sports/Favorites hubs. Drives the big title's
    /// fade-out and the compact chrome-row title's fade-in. Held in its own
    /// object so scrolling doesn't re-render the whole overlay every frame.
    @State private var titleProgress = ScrollProgress()


    // Same nebula palette as every other screen so search feels like part of
    // the app instead of a black sheet.
    @AppStorage("nebColor1") private var nebColor1 = "#1A2538"
    @AppStorage("nebColor2") private var nebColor2 = "#11101A"
    @AppStorage("nebColor3") private var nebColor3 = "#1F1A24"
    @AppStorage("nebX1") private var nebX1 = 0.5
    @AppStorage("nebY1") private var nebY1 = 0.0
    @AppStorage("nebX2") private var nebX2 = 0.5
    @AppStorage("nebY2") private var nebY2 = 0.5
    @AppStorage("nebX3") private var nebX3 = 0.5
    @AppStorage("nebY3") private var nebY3 = 1.0

    private var screenInsets: UIEdgeInsets {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.safeAreaInsets ?? .zero
    }

    private var query: String {
        queryText.trimmingCharacters(in: .whitespaces)
    }

    /// Debounced hand-off: typing mutates only local state; the view model
    /// (and its whole observer tree) hears about it once, 250 ms after the
    /// last keystroke. Clearing pushes through immediately so the browse
    /// content snaps back without a dead beat.
    private func scheduleSearchPush(_ text: String) {
        pushTask?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            pushPending = false
            if !viewModel.searchText.isEmpty { viewModel.searchText = "" }
            return
        }
        pushPending = true
        pushTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            // Only if this is still what the field says. A result tapped
            // within the debounce closed the section and cleared the field,
            // and the hand-off then landed anyway — setting the app-wide
            // search text with no Search section open to own it.
            guard !Task.isCancelled, queryText == text else { return }
            viewModel.searchText = text
            pushPending = false
        }
    }

    /// Switches the active scope. The pager animates the page move itself, so
    /// this is only a position change — no slide direction to derive, and no
    /// separate swipe path, since the chips and the swipe drive the same
    /// scroll position. Silent: no chip row in the app buzzes.
    private func setScope(_ target: Scope) {
        guard target != scope else { return }
        withAnimation(.easeInOut(duration: 0.25)) { scrolledScope = target }
    }

    private var nameMatches: [StreamChannel] { viewModel.filteredNameChannels }
    private var epgMatches: [StreamChannel] { viewModel.filteredEPGChannels }

    /// Best hit shown in the TOP RESULT card — a live EPG match wins over a
    /// plain name match.
    private var topResult: (channel: StreamChannel, isLive: Bool)? {
        if let c = epgMatches.first { return (c, true) }
        if let c = nameMatches.first { return (c, false) }
        return nil
    }

    private var recordingMatches: [Recording] {
        guard !query.isEmpty else { return [] }
        return RecordingManager.shared.recordings.filter {
            $0.displayName.localizedCaseInsensitiveContains(query)
        }
    }

    /// One page of results. Scopes are SIBLINGS in a real pager, the same
    /// treatment the Sports and Favorites hubs got and for the same reason:
    /// with one scroll and the list swapped in by identity, only one scope
    /// ever exists, so a swipe cannot show you the one you are swiping
    /// towards. Each page tracks the finger and keeps its own scroll position.
    ///
    /// A paging scroll view, the one the game card's tabs use, rather than the
    /// hubs' `TabView(.page)`. That one drops its slide and jumps to the new
    /// page if the pages are redrawn while it moves, and here they are: every
    /// scope is a list of results, redrawn when the scope or the results
    /// change. This only moves a scroll offset, which a redraw doesn't touch.
    ///
    /// All six are always built, as Favorites' pages are: a tap then only has
    /// to slide, and never builds a page on the way. The rows inside are lazy,
    /// so a page nobody is looking at costs a screenful at most.
    private func scopePage(for s: Scope) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                if pushPending || viewModel.isSearching {
                    searchingSkeleton
                } else {
                    resultsList(for: s)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // The header's height, plus clearance. The scroll view supplies
            // the status bar and chrome row itself as a safe-area content
            // inset; `reserve` subtracts whatever it measured.
            // One inset for every scoped page: they all sit in the same pager,
            // so the pager applies the same one to each. Keyed per page, a page
            // that had never been on screen (the ones a chip jump slides past)
            // had nothing measured, laid out a chrome row too low, and snapped
            // up mid-slide when it measured, redrawing the screen as it did.
            .padding(.top, reserve(insetTop: pageInsets["pager"] ?? 0))
            // Clearance for the floating dock — results scroll behind its
            // translucent slab instead of stopping above it.
            .padding(.bottom, 118)
        }
        // The same two readings the Sports pages take. The offset alone, not
        // the whole ScrollGeometry: watching the whole thing fired on every
        // size and inset change too, which a page sliding through the pager
        // produces on every frame, and that is what made Search's slide
        // rougher than Sports'.
        .onScrollGeometryChange(for: CGFloat.self) { geo in
            geo.contentOffset.y + geo.contentInsets.top
        } action: { _, y in
            let scrolled = max(0, y)
            // Recorded for every page, so a tab change can hand the header
            // the depth of the page it lands on...
            pageDepths[s.rawValue] = scrolled
            // ...but only the page you are on may move the header.
            guard s == scope else { return }
            applyHeaderDepth(scrolled)
        }
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentInsets.top } action: { _, top in
            if pageInsets["pager"] != top { pageInsets["pager"] = top }
        }
    }

    /// The empty-query screen. One scroll, no scopes to page between.
    private var browsePage: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                if browseReady {
                    VStack(alignment: .leading, spacing: 26) {
                        liveGamesSection
                        recentChannelsSection
                        browseGrid
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, reserve(insetTop: pageInsets["browse"] ?? 0))
            .padding(.bottom, 118)
        }
        .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { _, geo in
            let y = geo.contentOffset.y + geo.contentInsets.top
            if pageInsets["browse"] != geo.contentInsets.top {
                pageInsets["browse"] = geo.contentInsets.top
            }
            let scrolled = max(0, y)
            headerScroll.set(scrolled)
            titleProgress.set(min(max(scrolled / max(bigTitleHeight, 1), 0), 1))
        }
    }

    /// Title and scope chips, floating over the pages. The title slides away
    /// with the scroll from the first pixel; the chips stop at the top.
    private var headerChrome: some View {
        VStack(alignment: .leading, spacing: 0) {
            bigTitle
                .background(
                    GeometryReader { g in
                        Color.clear
                            .onAppear { bigTitleHeight = g.size.height }
                            .onChangeCompat(of: g.size.height) { bigTitleHeight = $0 }
                    }
                )
                .modifier(HeaderFade(offset: headerScroll, over: bigTitleHeight))

            if !query.isEmpty { scopeChips }
        }
        // The same wash the hubs use: opaque at the very top of the display,
        // fading to clear below the chips.
        .background(alignment: .top) {
            HeaderFadeBackdrop(headerHeight: headerHeight, extendUp: safeTop)
        }
        .background(
            GeometryReader { g in
                Color.clear
                    .onAppear { headerHeight = g.size.height }
                    .onChangeCompat(of: g.size.height) { headerHeight = $0 }
            }
        )
        .modifier(HeaderSlide(offset: headerScroll, limit: bigTitleHeight))
    }

    var body: some View {
        ZStack {
            // Opaque nebula gradient (the Canvas paints solid black underneath
            // its blobs) — matches the rest of the app and guarantees the home
            // screen never shows through the overlay.
            NebulaBackgroundView(
                color1: Color(hex: nebColor1) ?? .purple,
                color2: Color(hex: nebColor2) ?? .blue,
                color3: Color(hex: nebColor3) ?? .pink,
                point1: UnitPoint(x: nebX1, y: nebY1),
                point2: UnitPoint(x: nebX2, y: nebY2),
                point3: UnitPoint(x: nebX3, y: nebY3)
            )
            .ignoresSafeArea()

            ZStack(alignment: .top) {
                if query.isEmpty {
                    browsePage
                        .ignoresSafeArea(.container, edges: .top)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 0) {
                            ForEach(Scope.allCases, id: \.self) { s in
                                scopePage(for: s)
                                    .containerRelativeFrame(.horizontal)
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.paging)
                    .scrollPosition(id: $scrolledScope)
                    // The pages reach the top of the display so their content
                    // passes behind the chrome row and status bar — otherwise
                    // there is nothing up there for the wash to sit over.
                    .ignoresSafeArea(.container, edges: .top)
                }

                headerChrome
            }
            .background(
                GeometryReader { g in
                    Color.clear
                        .onAppear { safeTop = g.frame(in: .global).minY }
                        .onChangeCompat(of: g.frame(in: .global).minY) { safeTop = $0 }
                }
            )
            // Chrome rides as a top inset OVER the pages: content scrolls
            // UNDER the Back pill and gear with nothing drawn behind them.
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    // Status-bar spacer (safe area is zeroed by the ancestor).
                    Color.clear.frame(height: screenInsets.top)
                    chromeRow
                }
            }
        }
        .onAppear {
            // The heavy browse shelves join one frame after the section so
            // their build can never stall the presentation itself.
            DispatchQueue.main.async {
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { browseReady = true }
            }
            // No auto-focus: the keyboard only rises when the user taps the
            // search field, exactly like the reference's search tab.
        }
        .onChangeCompat(of: queryText) { newValue in
            scheduleSearchPush(newValue)
        }
        .onChangeCompat(of: scope) { newScope in
            applyHeaderDepth(pageDepths[newScope.rawValue] ?? 0)
        }
        // The section is gone; nothing it scheduled may land after it.
        .onDisappear { pushTask?.cancel() }
        // Teams and leagues come from the already-loaded catalog, so they are
        // ranked straight off the keystroke — no need to wait out the 250 ms
        // debounce that the channel search needs.
        .task(id: queryText) { rankFavoritables() }
        // The catalog arrives after launch — re-rank once it does, so a search
        // run before it loaded doesn't sit there showing nothing to follow.
        .task(id: scoreViewModel?.teamCatalog.count ?? 0) { rankFavoritables() }
        .confirmationDialog(airingChoice?.program.title ?? "", isPresented: Binding(
            get: { airingChoice != nil }, set: { if !$0 { airingChoice = nil } }),
                            titleVisibility: .visible, presenting: airingChoice) { airing in
            if let existing = scheduledRecording(for: airing) {
                Button("Cancel This Recording", role: .destructive) {
                    viewModel.triggerHaptic(.light)
                    recordingManager.deleteRecording(existing)
                }
            } else {
                Button("Record This Episode") { recordAiring(airing) }
            }
            if let series = SeriesRecorder.shared.series(for: airing.program.title, channel: airing.channel) {
                Button("Stop Recording Series", role: .destructive) { SeriesRecorder.shared.remove(series.id) }
            } else {
                Button("Record Series") {
                    viewModel.triggerNotificationHaptic(.success)
                    SeriesRecorder.shared.add(airing.program, channel: airing.channel)
                }
            }
            if ShowReminders.shared.isSet(airing.program, on: airing.channel) {
                Button("Cancel Reminder") { ShowReminders.shared.remove(airing.program, on: airing.channel) }
            } else {
                Button("Remind Me When It Starts") { ShowReminders.shared.add(airing.program, on: airing.channel) }
            }
            Button("Watch \(airing.channel.name) Now") { playAction(airing.channel) }
            Button("Cancel", role: .cancel) {}
        } message: { airing in
            Text("\(airing.channel.name) · \(Self.airingTime(airing.program))")
        }
    }

    // MARK: - Header

    /// Minimal chrome row — the dock owns navigation now, so the row only
    /// hosts the compact "Search" title crossfading in as the big in-scroll
    /// title departs.
    ///
    /// The ✕ below is off by default and currently unused: multi-view once
    /// needed it, but that overlay now carries the real bottom bar, whose left
    /// circle leaves search the same way it does everywhere else. Kept because
    /// restoring it is a single argument if a dock-less caller wants one.
    private var chromeRow: some View {
        HStack {
            Spacer()
            if showsCloseButton {
                NuvioCircleButton(systemName: "xmark") {
                    viewModel.triggerSelectionHaptic()
                    hideKeyboard()
                    onDismiss()
                }
            }
        }
        .overlay {
            Text("Search")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .padding(.horizontal, 80)
                .scrollProgressOpacity(titleProgress) { Double($0) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
    }

    private var bigTitle: some View {
        Text("Search")
            .font(NuvioTheme.pageTitleFont)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 2)
            .padding(.bottom, 16)
    }

    /// The scope chips, built exactly like the Sports hub's chip row
    /// (`SportSelectorView`): the same chips, the same 6pt of vertical room
    /// inside the scroll view (without it the selected chip's white outline
    /// was clipped top and bottom), the same edge margins, and the same
    /// scroll-the-selected-chip-into-view behaviour.
    private var scopeChips: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(Scope.allCases, id: \.self) { s in
                        Button {
                            setScope(s)
                        } label: {
                            Text(L(s.rawValue))
                                .font(.subheadline.bold())
                                .padding(.vertical, 10)
                                .padding(.horizontal, 18)
                                .backgroundTintedChip(isSelected: scope == s)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .id(s)
                    }
                }
                .padding(.vertical, 8)
            }
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .onChangeCompat(of: scope) { s in
                withAnimation(.spring(response: 0.45, dampingFraction: 0.9)) {
                    proxy.scrollTo(s, anchor: nil)
                }
            }
            .onAppear {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { proxy.scrollTo(scope, anchor: .center) }
            }
        }
        .padding(.top, 2)
    }

    // MARK: - Live games (empty query)

    /// Live sports happening right now — the most time-sensitive thing to
    /// surface when the user opens search. Tapping resolves the best stream
    /// (same smart-search the Sports hub uses) and closes the overlay.
    @ViewBuilder
    private var liveGamesSection: some View {
        if let svm = scoreViewModel {
            let games = Array(svm.allLiveGames.prefix(12))
            if !games.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    // Nuvio underlined header + the red live-count badge.
                    HStack(alignment: .top, spacing: 8) {
                        searchHeader("Live Now", inset: 0)
                        Text("\(svm.allLiveGames.count)")
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.red))
                            .padding(.top, 3)
                    }
                    .padding(.horizontal, 20)

                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 14) {
                            ForEach(games) { game in
                                LiveEventCard(game: game, accentColor: accentColor)
                                    .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                    .onTapGesture {
                                        guard SwipeTapGuard.tapsAllowed else { return }
                                        viewModel.triggerSelectionHaptic()
                                        let h = game.homeCompetitor?.team?.shortDisplayName ?? game.homeCompetitor?.athlete?.shortName ?? ""
                                        let a = game.awayCompetitor?.team?.shortDisplayName ?? game.awayCompetitor?.athlete?.shortName ?? ""
                                        hideKeyboard()
                                        onDismiss()
                                        viewModel.runSmartSearch(gameID: game.id, home: h, away: a, sport: svm.sportType(for: game), network: game.streamNetworkHint, event: game)
                                    }
                                    .liveGameContextMenu(game: game, viewModel: viewModel, scoreViewModel: svm, beforeNavigate: {
                                        hideKeyboard()
                                        onDismiss()
                                    })
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                }
            }
        }
    }

    /// Recently-watched channels — a one-tap way back into what you were
    /// watching, without typing.
    @ViewBuilder
    private var recentChannelsSection: some View {
        let recents = viewModel.recentIDs.prefix(12).compactMap { id in
            viewModel.channels.first(where: { $0.id == id })
        }
        if !recents.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                searchHeader("Recently Watched")

                ScrollView(.horizontal, showsIndicators: false) {
                    // The same card the home shelves use, at the same size —
                    // a search result and a home shelf card are the same thing
                    // and shouldn't look like two different components.
                    LazyHStack(spacing: 10) {
                        ForEach(recents) { channel in
                            Button {
                                guard SwipeTapGuard.tapsAllowed else { return }
                                viewModel.triggerSelectionHaptic()
                                hideKeyboard()
                                playAction(channel)
                            } label: {
                                HomeChannelShelfCard(
                                    channel: channel,
                                    program: viewModel.getCurrentProgram(for: channel)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
        }
    }

    // MARK: - Browse (empty query)

    /// Section header for the search page (20pt inset to match the page's own
    /// padding).
    private func searchHeader(_ title: String, inset: CGFloat = 20) -> some View {
        Text(L(title))
            .font(NuvioTheme.sectionTitleFont)
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, inset)
    }

    private var browseGrid: some View {
        VStack(alignment: .leading, spacing: 14) {
            searchHeader("Browse")

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                ForEach(viewModel.categories.filter { !$0.isHidden }) { cat in
                    Button {
                        guard SwipeTapGuard.tapsAllowed else { return }
                        viewModel.triggerSelectionHaptic()
                        onCategorySelect(cat)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "globe")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.7))
                            Text(cat.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 19)
                        .padding(.horizontal, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(NuvioTheme.card)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(Color.white.opacity(0.06), lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
        }
        .padding(.bottom, 20)
    }

    // MARK: - Results (typing)

    private var searchingSkeleton: some View {
        VStack(alignment: .leading, spacing: 16) {
            SkeletonBox(width: 100, height: 14)
            SkeletonBox(height: 88, cornerRadius: 20).frame(maxWidth: .infinity)
            ForEach(0..<4, id: \.self) { _ in
                HStack(spacing: 12) {
                    SkeletonBox(width: 44, height: 44, cornerRadius: 10)
                    VStack(alignment: .leading, spacing: 6) {
                        SkeletonBox(width: 180, height: 14)
                        SkeletonBox(width: 120, height: 10)
                    }
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    private var noResults: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No Results")
                .font(.headline)
                .foregroundStyle(.white)
            Text("Try a different search term.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    /// The follow rows. One definition, placed either above the channel
    /// results or below them depending on `favoritableLeads`.
    @ViewBuilder
    private func favoritableSection(for scope: Scope) -> some View {
        if let svm = scoreViewModel, !favoritableHits.isEmpty {
            // Alongside everything else, only the best few — enough to catch
            // the team you meant without burying the channels. The Teams chip
            // is where the full list lives.
            let shown = scope == .teams ? favoritableHits : Array(favoritableHits.prefix(5))
            LazyVStack(alignment: .leading, spacing: 4) {
                Text("Teams & Leagues")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                ForEach(shown) { hit in
                    SearchFavoritableRow(hit: hit, scoreViewModel: svm)
                }
            }
        }
    }

    /// True when the Teams scope has nothing to show — used so that scope
    /// answers for itself the way Categories does.
    private var hasFavoritableResults: Bool { !favoritableHits.isEmpty }

    @ViewBuilder
    private func resultsList(for scope: Scope) -> some View {
        let topID = topResult?.channel.id
        VStack(alignment: .leading, spacing: 22) {
            // A channel isn't a result in any of these scopes.
            if scope != .recordings, scope != .categories, scope != .teams, let top = topResult {
                VStack(alignment: .leading, spacing: 10) {
                    Text("TOP RESULT")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .kerning(0.8)
                    topResultCard(top.channel, isLive: top.isLive)
                }
            }

            if scope == .all && favoritableLeads { favoritableSection(for: scope) }

            if scope == .all || scope == .channels {
                let rows = nameMatches.filter { $0.id != topID }
                if !rows.isEmpty {
                    section(title: "Channels", channels: rows)
                }
            }

            if scope == .all || scope == .epg {
                let rows = epgMatches.filter { $0.id != topID }
                if !rows.isEmpty {
                    section(title: "On Now", channels: rows)
                }
            }

            if scope == .all || scope == .epg {
                let later = viewModel.filteredUpcoming
                if !later.isEmpty { comingUpSection(scope == .all ? Array(later.prefix(5)) : later, total: later.count, scope: scope) }
            }

            if scope == .teams || (scope == .all && !favoritableLeads) { favoritableSection(for: scope) }

            if scope == .all || scope == .recordings {
                let recs = recordingMatches
                if !recs.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Recordings")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                        ForEach(recs) { rec in
                            HStack(spacing: 12) {
                                Image(systemName: "record.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(.red)
                                    .frame(width: 44, height: 44)
                                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.08)))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(rec.displayName)
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Text(rec.channelName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 8)
                        }
                    }
                }
            }

            // The Categories and Teams scopes answer for themselves: either
            // can be empty while channels matched, or full while nothing
            // else did.
            if scope == .categories {
                if viewModel.filteredCategories.isEmpty { noResults }
            } else if scope == .teams {
                if !hasFavoritableResults { noResults }
            } else if topResult == nil && recordingMatches.isEmpty && viewModel.filteredUpcoming.isEmpty
                        && viewModel.filteredCategories.isEmpty
                        && !hasFavoritableResults {
                noResults
            }

            if (scope == .all || scope == .categories) && !viewModel.filteredCategories.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Categories")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                    ForEach(viewModel.filteredCategories) { cat in
                        Button {
                            guard SwipeTapGuard.tapsAllowed else { return }
                            viewModel.triggerSelectionHaptic()
                            onCategorySelect(cat)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "globe")
                                    .font(.title3)
                                    .foregroundStyle(.white.opacity(0.7))
                                    .frame(width: 44, height: 44)
                                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.08)))
                                Text(cat.name)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .padding(.bottom, 20)
    }

    // MARK: - Coming up

    private func scheduledRecording(for airing: UpcomingAiring) -> Recording? {
        recordingManager.recordings.first {
            $0.channelName == airing.channel.name
                && abs($0.startTime.timeIntervalSince(airing.program.start)) < 90
                && ($0.status == .scheduled || $0.status == .recording)
        }
    }

    private func recordAiring(_ airing: UpcomingAiring) {
        guard scheduledRecording(for: airing) == nil else { return }
        viewModel.triggerNotificationHaptic(.success)
        let category = viewModel.categories.first { $0.id == airing.channel.categoryID }
        recordingManager.scheduleRecording(
            channel: airing.channel,
            startTime: airing.program.start,
            endTime: airing.program.stop,
            programTitle: airing.program.title,
            programDescription: airing.program.description,
            category: .guess(channel: airing.channel, category: category, program: airing.program),
            episode: airing.program.episode)
    }

    /// "Today 8:00 PM", "Tomorrow 8:00 PM", "Fri 8:00 PM", "Dec 30 8:00 PM".
    static func airingTime(_ program: EPGProgram) -> String {
        let cal = Calendar.current
        let time = program.start.formatted(date: .omitted, time: .shortened)
        if cal.isDateInToday(program.start) { return "Today \(time)" }
        if cal.isDateInTomorrow(program.start) { return "Tomorrow \(time)" }
        if program.start.timeIntervalSinceNow < 6 * 86_400 {
            return "\(program.start.formatted(.dateTime.weekday(.abbreviated))) \(time)"
        }
        return "\(program.start.formatted(.dateTime.month(.abbreviated).day())) \(time)"
    }

    private func comingUpSection(_ airings: [UpcomingAiring], total: Int, scope: Scope) -> some View {
        LazyVStack(alignment: .leading, spacing: 4) {
            Text("Coming Up")
                .font(.title3.weight(.bold))
                .foregroundStyle(.white)
            ForEach(airings) { airing in
                comingUpRow(airing)
            }
            if scope == .all && total > airings.count {
                Button {
                    setScope(.epg)
                } label: {
                    Text("See all \(total)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func comingUpRow(_ airing: UpcomingAiring) -> some View {
        let scheduled = scheduledRecording(for: airing) != nil
        let series = SeriesRecorder.shared.series(for: airing.program.title, channel: airing.channel) != nil
        var detail = [airing.channel.name]
        if let ep = airing.program.episode {
            let text = SeriesRecordingsView.episodeText(ep)
            if !text.isEmpty { detail.append(text) }
        }
        return Button {
            guard SwipeTapGuard.tapsAllowed else { return }
            viewModel.triggerSelectionHaptic()
            airingChoice = airing
        } label: {
            HStack(spacing: 12) {
                channelIcon(airing.channel, size: 44, cornerRadius: 10)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(airing.program.title)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if showReminders.isSet(airing.program, on: airing.channel) {
                            Image(systemName: "bell.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.yellow)
                        }
                    }
                    Text(Self.airingTime(airing.program))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                    Text(detail.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: series ? "repeat.circle.fill" : scheduled ? "checkmark.circle.fill" : "record.circle")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(series || scheduled ? .green : .white.opacity(0.65))
                    .frame(width: 40, height: 40)
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func topResultCard(_ channel: StreamChannel, isLive: Bool) -> some View {
        Button {
            guard SwipeTapGuard.tapsAllowed else { return }
            viewModel.triggerSelectionHaptic()
            playAction(channel)
        } label: {
            HStack(spacing: 14) {
                channelIcon(channel, size: 56, cornerRadius: 12)

                VStack(alignment: .leading, spacing: 4) {
                    if isLive, let program = viewModel.getCurrentProgram(for: channel) {
                        HStack(spacing: 6) {
                            Text("LIVE")
                                .font(.caption2.weight(.black))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.red))
                            Text(program.title)
                                .font(.body.weight(.bold))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                        }
                        Text("\(channel.name) · Live now")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    } else {
                        Text(channel.name)
                            .font(.body.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        if let program = viewModel.getCurrentProgram(for: channel) {
                            Text("Now: \(program.title)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 8)

                favoriteButton(channel)

                Image(systemName: "play.fill")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(.white))
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(NuvioTheme.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(Color.white.opacity(0.06), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    private func section(title: String, channels: [StreamChannel]) -> some View {
        LazyVStack(alignment: .leading, spacing: 4) {
            Text(L(title))
                .font(.title3.weight(.bold))
                .foregroundStyle(.white)
            ForEach(channels) { channel in
                Button {
                    guard SwipeTapGuard.tapsAllowed else { return }
                    viewModel.triggerSelectionHaptic()
                    playAction(channel)
                } label: {
                    HStack(spacing: 12) {
                        channelIcon(channel, size: 44, cornerRadius: 10)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(channel.name)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if let program = viewModel.getCurrentProgram(for: channel) {
                                Text("Now: \(program.title)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        favoriteButton(channel)
                    }
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// One-tap favourite toggle for a search-result row. A nested plain button
    /// so it captures its own hit area without triggering the row's play action.
    private func favoriteButton(_ channel: StreamChannel) -> some View {
        let isFav = viewModel.favoriteIDs.contains(channel.id)
        return Button {
            guard SwipeTapGuard.tapsAllowed else { return }
            viewModel.triggerSelectionHaptic()
            viewModel.toggleFavorite(channel.id)
        } label: {
            Image(systemName: isFav ? "star.fill" : "star")
                .font(.footnote.weight(.semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(isFav ? .yellow : Color.white.opacity(0.4))
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func channelIcon(_ channel: StreamChannel, size: CGFloat, cornerRadius: CGFloat) -> some View {
        if let icon = channel.icon, !icon.isEmpty {
            CachedAsyncImage(urlString: icon, size: CGSize(width: size, height: size))
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: cornerRadius).fill(Color.white.opacity(0.08)))
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            Image(systemName: "tv")
                .font(.title3)
                .foregroundStyle(.white.opacity(0.6))
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: cornerRadius).fill(Color.white.opacity(0.08)))
        }
    }

}

/// Search overlay used by MultiViewScreen to add streams — same UI as the
/// main SearchView plus its own bottom glass field (the multi-view sheet
/// has no morphing bottom bar).
/// The app's search, for the one place that cannot host the dock: multi-view
/// runs inside a full-screen cover, so the bottom bar that normally carries the
/// search field is not on screen.
///
/// Everything else is the SAME search — same `SearchView`, same scopes, same
/// results including live games, and the real `NuvioBottomBar` in its search
/// state rather than a hand-rolled field. It used to differ in two ways that
/// showed: no `scoreViewModel` was passed, and SearchView gates its whole live
/// games section on that, so those results never appeared here at all; and the
/// field was a taller capsule at different insets with no companion circle.
struct SearchOverlayView: View {
    @ObservedObject var viewModel: ChannelViewModel
    /// Required for parity: without it the live games section is skipped.
    var scoreViewModel: ScoreViewModel? = nil
    @Binding var searchText: String
    let accentColor: Color
    let playAction: (StreamChannel) -> Void
    let onCategorySelect: (StreamCategory) -> Void
    let onDismiss: () -> Void
    /// Glyph for the circle that leaves search — see NuvioBottomBar.
    var exitIcon: String = "house.fill"

    @State private var query = ""
    @FocusState private var focused: Bool

    var body: some View {
        SearchView(
            viewModel: viewModel,
            scoreViewModel: scoreViewModel,
            accentColor: accentColor,
            queryText: $query,
            playAction: playAction,
            onCategorySelect: onCategorySelect,
            onDismiss: onDismiss
        )
        .overlay(alignment: .bottom) {
            NuvioBottomBar(
                active: .search,
                // The reference bar's selected-tab blue, exactly as
                // MainViewModifiers passes it — same bar, same tint.
                tint: Color(red: 0.333, green: 0.686, blue: 0.976),
                searchMode: true,
                searchExitIcon: exitIcon,
                queryText: $query,
                fieldFocused: $focused,
                onSelect: { tab in
                    // The bar's left circle leaves search. There is no tab to
                    // switch to from inside multi-view, so anything but search
                    // itself closes the overlay — the same gesture that leaves
                    // search everywhere else.
                    guard tab != .search else { return }
                    hideKeyboard()
                    onDismiss()
                },
                onClearQuery: {
                    viewModel.triggerSelectionHaptic()
                    query = ""
                    viewModel.searchText = ""
                },
                onCancelSearch: { focused = false }
            )
        }
    }
}
