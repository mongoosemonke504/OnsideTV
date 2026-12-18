import SwiftUI

struct LoginView: View {
    @AppStorage("isLoggedIn") private var isLoggedIn = false
    @AppStorage(TeamSetupView.neededKey) private var needsTeamSetup = false
    @AppStorage("lastSupportPopupTime") private var lastSupportPopupTime: Double = 0

    @State private var details = PlaylistDetails()
    @State private var errorMessage: String?
    /// Between the tap and the verdict: the playlist is loading, and the
    /// login screen holds until it knows whether it worked.
    @State private var isConnecting = false
    @State private var isRestoring = false
    @State private var showHelp = false

    var body: some View {
        ZStack {
            AuthBackground()
                .onTapGesture { hideKeyboard() }

            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    AuthBrand()
                        .padding(.top, 48)
                        .padding(.bottom, 60)

                    AuthHeading(title: "Welcome", subtitle: details.type == .xtream
                                ? "Sign in with the details from your TV provider."
                                : "Paste the playlist link from your TV provider.")
                        .padding(.bottom, 28)

                    PlaylistFields(details: $details, onSubmit: login)
                        .disabled(isConnecting)

                    if let errorMessage {
                        Text(L(errorMessage))
                            .font(.system(size: 13))
                            .foregroundStyle(AuthStyle.error)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 12)
                            .transition(.opacity)
                    }

                    AuthPrimaryButton(title: "Sign In", busyTitle: isConnecting ? "Loading your channels…" : nil, action: login)
                        .padding(.top, 22)

                    VStack(spacing: 2) {
                        AuthSwitchLine(question: details.type == .xtream ? "Have a playlist link?" : "Have a username and password?",
                                       answer: details.type == .xtream ? "Use M3U" : "Use Xtream") {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                details.type = details.type == .xtream ? .m3u : .xtream
                                errorMessage = nil
                            }
                        }
                        AuthSwitchLine(question: "Not sure what to enter?", answer: "Get help") { hideKeyboard(); showHelp = true }
                    }
                    .padding(.top, 14)
                    .disabled(isConnecting)

                    Button { hideKeyboard(); isRestoring = true } label: {
                        Text("Restore from a backup")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(AuthStyle.mutedText)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isConnecting)
                    .padding(.top, 26)
                }
                .frame(maxWidth: AuthStyle.columnWidth)
                .padding(.horizontal, 30)
                .padding(.bottom, 40)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollBounceBehavior(.basedOnSize)
        }
        .restoresBackup(isPresented: $isRestoring)
        .sheet(isPresented: $showHelp) { LoginHelpSheet() }
        .onChange(of: details) { if errorMessage != nil { withAnimation { errorMessage = nil } } }
    }

    private func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func fail(_ message: String) {
        ChannelViewModel.shared.triggerNotificationHaptic(.error)
        withAnimation { errorMessage = message }
    }

    private func login() {
        guard !isConnecting else { return }
        hideKeyboard()
        if let missing = details.missing { return fail(missing) }

        let entered = details
        let newAccount = Account(
            name: "My Playlist",
            type: entered.type,
            url: entered.cleanURL,
            username: entered.type == .xtream ? entered.username : "",
            password: entered.type == .xtream ? entered.password : ""
        )

        withAnimation { errorMessage = nil }
        isConnecting = true
        Task { @MainActor in
            // Saved, but NOT made current. The app leaves the login screen
            // the moment an account becomes current, and it mustn't until
            // this one has proven it works — a wrong password used to land
            // on an empty home screen with nothing to say why.
            AccountManager.shared.saveAccount(newAccount, makeActive: false)
            let loaded = await ChannelViewModel.shared.loadNewlySignedInAccount(newAccount)

            if loaded {
                let scores = ScoreViewModel.shared
                needsTeamSetup = scores.favoriteTeamIDs.isEmpty && scores.favoriteLeagueKeys.isEmpty
                // Someone seconds into the app shouldn't be asked for a
                // donation; the note waits its usual twelve hours.
                if lastSupportPopupTime == 0 { lastSupportPopupTime = Date().timeIntervalSince1970 }
                isLoggedIn = true
                // The saved copy, not the local one: saving can assign it a
                // different stable ID.
                let saved = AccountManager.shared.accounts.first { $0.id == newAccount.id } ?? newAccount
                withAnimation(.easeInOut(duration: 0.5)) { AccountManager.shared.switchToAccount(saved) }
            } else {
                AccountManager.shared.removeAccount(newAccount)
                // Only now ask the server why — on this path alone, so a good
                // login never pays for the extra request.
                let failure = await PlaylistValidator.validate(type: entered.type, url: entered.cleanURL,
                                                               username: entered.username, password: entered.password)
                fail(Self.explanation(for: failure, type: entered.type))
            }
            isConnecting = false
        }
    }

    /// What a login that loaded nothing tells the user. A wrong login is what
    /// it nearly always is, so that is the default — but a server that never
    /// answered is not a wrong password, and saying it was would send someone
    /// off re-typing a password that was right.
    private static func explanation(for failure: PlaylistValidator.Failure?, type: LoginType) -> String {
        switch failure {
        case .unreachable?, .badURL?:
            return failure?.errorDescription ?? ""
        case nil:
            // The server took the login and answered with channels, so the
            // details are right and it was the load that fell over.
            return "Your login worked, but the channel list didn't finish loading. Try again."
        default:
            return type == .xtream
                ? "No channels loaded for that username and password. Check them, and that your subscription is still active."
                : "No channels loaded from that link. Check it with your provider."
        }
    }
}

/// What the boxes on the login screen are asking for.
private struct LoginHelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 24) {
                AuthHeading(title: "Signing in",
                            subtitle: "Onside TV plays channels from an IPTV subscription you already have. It doesn't come with any channels.")
                item("server.rack", "Server, username and password",
                     "Your provider sends these when you sign up, usually by email. They may call them Xtream Codes or portal details.")
                item("link", "Playlist link",
                     "One long link, often with \"m3u\" in it. Tap Use M3U under the Sign In button, then paste it.")
                item("wand.and.stars", "Got a link with your login in it?",
                     "Paste the whole link into the server box. The username and password fill in by themselves.")
                AuthPrimaryButton(title: "Got It") { dismiss() }
                    .padding(.top, 4)
            }
            .padding(.horizontal, 30)
            .padding(.top, 36)
            .padding(.bottom, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.fraction(0.72), .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(white: 0.07))
    }

    private func item(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(AuthStyle.primaryText)
                .frame(width: 36, height: 36)
                .background(Color.white.opacity(0.08), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(L(title))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(AuthStyle.primaryText)
                Text(L(text))
                    .font(.system(size: 14))
                    .foregroundStyle(AuthStyle.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
