import SwiftUI

struct AddPlaylistSheet: View {
    @Environment(\.dismiss) private var dismiss
    var accountToEdit: Account? = nil

    @State private var name = ""
    @State private var details = PlaylistDetails()
    @State private var errorMessage: String?
    /// True while the source is being checked, so the button can say so and
    /// cannot be pressed twice.
    @State private var isValidating = false

    var body: some View {
        NavigationStack {
            ZStack {
                AuthBackground()
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        AuthHeading(title: accountToEdit != nil ? "Edit playlist" : "Add a playlist",
                                    subtitle: details.type == .xtream
                                    ? "Use the details from your TV provider."
                                    : "Paste the playlist link from your TV provider.")
                            .padding(.top, 24)
                            .padding(.bottom, 28)

                        VStack(spacing: 14) {
                            AuthField(icon: "tag", placeholder: "Name (optional)", text: $name)
                            PlaylistFields(details: $details, onSubmit: save)
                        }
                        .disabled(isValidating)

                        if let errorMessage {
                            Text(L(errorMessage))
                                .font(.system(size: 13))
                                .foregroundStyle(AuthStyle.error)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 12)
                                .transition(.opacity)
                        }

                        AuthPrimaryButton(title: accountToEdit != nil ? "Save Changes" : "Add Playlist",
                                          busyTitle: isValidating ? "Checking playlist…" : nil, action: save)
                            .padding(.top, 22)

                        AuthSwitchLine(question: details.type == .xtream ? "Have a playlist link?" : "Have a username and password?",
                                       answer: details.type == .xtream ? "Use M3U" : "Use Xtream") {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                details.type = details.type == .xtream ? .m3u : .xtream
                                errorMessage = nil
                            }
                        }
                        .padding(.top, 14)
                        .disabled(isValidating)
                    }
                    .frame(maxWidth: AuthStyle.columnWidth)
                    .padding(.horizontal, 30)
                    .padding(.bottom, 40)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                .scrollBounceBehavior(.basedOnSize)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(.primary)
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .onChange(of: details) { if errorMessage != nil { withAnimation { errorMessage = nil } } }
            .onAppear {
                guard let account = accountToEdit else { return }
                name = account.name
                details = PlaylistDetails(type: account.type, url: account.url,
                                          username: account.username ?? "", password: account.password ?? "")
            }
        }
        .preferredColorScheme(.dark)
    }

    private func save() {
        guard !isValidating else { return }
        if let missing = details.missing { withAnimation { errorMessage = missing }; return }
        let entered = details

        // Ask the source for its channels BEFORE saving it. Details that are
        // merely well-formed still save an account that loads nothing, and the
        // app then sits on an empty home screen with no explanation.
        withAnimation { errorMessage = nil }
        isValidating = true
        Task { @MainActor in
            let failure = await PlaylistValidator.validate(type: entered.type, url: entered.cleanURL,
                                                           username: entered.username, password: entered.password)
            isValidating = false
            if let failure {
                withAnimation { errorMessage = failure.errorDescription ?? "Couldn't load that playlist." }
                return
            }
            commit(entered)
        }
    }

    /// Writes the account. Only reached once the source has answered with
    /// something to play.
    private func commit(_ details: PlaylistDetails) {
        let safe = details.cleanURL
        let username = details.type == .xtream ? details.username : ""
        let password = details.type == .xtream ? details.password : ""
        if let existing = accountToEdit {
            var updated = existing
            updated.name = name.isEmpty ? "Playlist" : name
            updated.type = details.type
            updated.url = safe
            updated.username = username
            updated.password = password

            AccountManager.shared.saveAccount(updated, makeActive: false)
        } else {
            
            let newAccount = Account(
                name: name.isEmpty ? "Playlist \(Int.random(in: 1...100))" : name,
                type: details.type,
                url: safe,
                username: username,
                password: password
            )
            AccountManager.shared.saveAccount(newAccount, makeActive: true)
        }
        dismiss()
    }
}
