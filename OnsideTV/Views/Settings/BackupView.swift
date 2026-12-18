import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// Declared in the app's Info.plist.
    static let onsideBackup = UTType(exportedAs: "tv.onside.app.backup", conformingTo: .data)
}

/// The finished file, handed to the system's save screen.
nonisolated struct BackupDocument: FileDocument {
    static let readableContentTypes: [UTType] = [UTType("tv.onside.app.backup") ?? .data]
    let data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

/// Settings → Backup & Restore.
struct BackupView: View {
    @State private var password = ""
    @State private var confirmation = ""
    @State private var isWorking = false
    @State private var document: BackupDocument?
    @State private var isSaving = false
    @State private var isRestoring = false
    @State private var showSaved = false
    @State private var errorMessage: String?
    @AppStorage("lastBackupDate") private var lastBackupDate: Double = 0
    @FocusState private var focus: Field?

    private enum Field { case password, confirmation }

    /// What is wrong with the passwords, once there is something to say.
    private var problem: String? {
        if !password.isEmpty, password.count < BackupService.minimumPasswordLength, focus != .password {
            return "Use at least \(BackupService.minimumPasswordLength) characters."
        }
        if !confirmation.isEmpty, confirmation != password, focus != .confirmation {
            return "The passwords don't match."
        }
        return nil
    }

    private var canSave: Bool {
        password.count >= BackupService.minimumPasswordLength && password == confirmation && !isWorking
    }

    var body: some View {
        ZStack {
            AppBackground().ignoresSafeArea()
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    SettingsSectionHeader(title: "Back Up")
                    SettingsCard {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Saves your playlists and logins, favorites, channel names, hidden channels, home layout and settings to one file. Recordings aren't included.")
                                .font(.system(size: 14))
                                .foregroundStyle(NuvioTheme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)

                            field("Choose a password", text: $password, field: .password)
                            field("Type it again", text: $confirmation, field: .confirmation)

                            if let problem {
                                Text(L(problem))
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.red)
                            }

                            Button(action: makeBackup) {
                                HStack(spacing: 10) {
                                    if isWorking { ProgressView().tint(.black) }
                                    Text(isWorking ? "Making Backup…" : "Save Backup")
                                        .font(.system(size: 16, weight: .semibold))
                                }
                                .foregroundStyle(.black)
                                .frame(maxWidth: .infinity)
                                .frame(height: 50)
                                .background(Color.white.opacity(canSave || isWorking ? 1 : 0.35), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(!canSave)

                            Text("You'll need this password to restore. It can't be reset, so keep it somewhere safe.")
                                .font(.system(size: 13))
                                .foregroundStyle(NuvioTheme.tertiaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(16)
                    }
                    Text(L(footnote))
                        .font(.system(size: 13))
                        .foregroundStyle(NuvioTheme.tertiaryText)
                        .padding(.horizontal, 4)
                        .fixedSize(horizontal: false, vertical: true)

                    SettingsSectionHeader(title: "Restore")
                        .padding(.top, 12)
                    SettingsCard {
                        Button { focus = nil; isRestoring = true } label: {
                            SettingsRow(icon: "arrow.counterclockwise", title: "Restore from a Backup",
                                        subtitle: "Replaces what's set up on this phone", iconColor: .white)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(20)
                .padding(.bottom, 100)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .navigationTitle("Backup & Restore")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .tint(.white)
        .fileExporter(isPresented: $isSaving, document: document, contentType: .onsideBackup,
                      defaultFilename: "Onside TV Backup \(Self.fileDate)") { result in
            document = nil
            switch result {
            case .success:
                lastBackupDate = Date().timeIntervalSince1970
                password = ""; confirmation = ""
                showSaved = true
            case .failure(let error):
                // Closing the save screen is not a failure worth an alert.
                if (error as? CocoaError)?.code != .userCancelled {
                    errorMessage = BackupService.Failure.couldNotSave.errorDescription
                }
            }
        }
        .restoresBackup(isPresented: $isRestoring)
        .alert("Backup Saved", isPresented: $showSaved) {
            Button("OK", role: .cancel) {}
        }
        .alert("Couldn't Back Up", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var footnote: String {
        let place = "Save it to iCloud Drive or anywhere outside the Onside TV folder. That folder is deleted along with the app."
        guard lastBackupDate > 0 else { return place }
        let date = Date(timeIntervalSince1970: lastBackupDate).formatted(date: .abbreviated, time: .shortened)
        return "\(place)\n\nLast backup: \(date)"
    }

    /// Year first, so a folder of them sorts by age.
    private static var fileDate: String {
        Date().formatted(.iso8601.year().month().day())
    }

    private func field(_ prompt: String, text: Binding<String>, field: Field) -> some View {
        SecureField("", text: text, prompt: Text(L(prompt)).foregroundStyle(NuvioTheme.tertiaryText))
            .font(.system(size: 16))
            .foregroundStyle(.white)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused($focus, equals: field)
            .submitLabel(field == .password ? .next : .done)
            .onSubmit { focus = field == .password ? .confirmation : nil }
            .padding(.horizontal, 14)
            .frame(height: 50)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
    }

    private func makeBackup() {
        guard canSave else { return }
        focus = nil
        isWorking = true
        let chosen = password
        Task {
            do {
                document = BackupDocument(data: try await BackupService.makeBackup(password: chosen))
                isSaving = true
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }
}

// MARK: - Restoring

extension View {
    /// Picks a backup file, asks for its password and puts it back. Used by
    /// Settings and by the login screen, which is where it matters most.
    func restoresBackup(isPresented: Binding<Bool>) -> some View {
        modifier(RestoreBackupFlow(isPicking: isPresented))
    }
}

private struct RestoreBackupFlow: ViewModifier {
    @Binding var isPicking: Bool
    @State private var file: Data?
    @State private var password = ""
    @State private var askPassword = false
    @State private var isOpening = false
    @State private var opened: BackupService.Contents?
    @State private var errorMessage: String?
    /// The password was wrong, so the alert leads back to asking again.
    @State private var canRetry = false
    @State private var showRestored = false

    func body(content: Content) -> some View {
        content
            // Any file: a backup that has been through a chat app or a cloud
            // drive can lose its type, and the check below is the real one.
            .fileImporter(isPresented: $isPicking, allowedContentTypes: [.onsideBackup, .data]) { picked($0) }
            .alert("Backup Password", isPresented: $askPassword) {
                SecureField("Password", text: $password)
                Button("Cancel", role: .cancel) { clear() }
                Button("Open") { open() }
            } message: {
                Text("Enter the password you chose when you saved this backup.")
            }
            .alert("Restore This Backup?", isPresented: Binding(get: { opened != nil }, set: { if !$0 { opened = nil } }), presenting: opened) { contents in
                Button("Cancel", role: .cancel) { clear() }
                Button("Restore", role: .destructive) { restore(contents) }
            } message: { contents in
                Text("From \(contents.created.formatted(date: .abbreviated, time: .shortened)). It replaces the playlists, favorites and settings on this phone. Your recordings stay.")
            }
            .alert("Couldn't Restore", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                if canRetry {
                    Button("Try Again") {
                        password = ""
                        afterAlert { askPassword = true }
                    }
                    Button("Cancel", role: .cancel) { clear() }
                } else {
                    Button("OK", role: .cancel) { clear() }
                }
            } message: {
                Text(errorMessage ?? "")
            }
            .alert("Backup Restored", isPresented: $showRestored) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Your channels are loading now.")
            }
            .overlay {
                if isOpening {
                    ZStack {
                        Color.black.opacity(0.45).ignoresSafeArea()
                        ProgressView().controlSize(.large).tint(.white)
                    }
                }
            }
    }

    private func afterAlert(_ action: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: action)
    }

    private func picked(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            // A backup is a few hundred kilobytes. Anything huge was picked by
            // mistake, and reading a recording into memory would end the app.
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard size < 50_000_000, let data = try? Data(contentsOf: url) else { throw BackupService.Failure.notABackup }
            try BackupService.check(data)
            file = data
            password = ""
            // The file picker has to be gone before an alert can appear.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { askPassword = true }
        } catch {
            canRetry = false
            let message = error.localizedDescription
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { errorMessage = message }
        }
    }

    private func open() {
        guard let file else { return }
        let typed = password
        isOpening = true
        Task {
            // Lets the password alert finish closing: one raised while another
            // is on its way out never appears.
            try? await Task.sleep(for: .milliseconds(450))
            do {
                opened = try await BackupService.open(file, password: typed)
            } catch {
                canRetry = (error as? BackupService.Failure) == .wrongPassword
                errorMessage = error.localizedDescription
            }
            isOpening = false
        }
    }

    private func restore(_ contents: BackupService.Contents) {
        // From the login screen the app itself appearing says it worked.
        let wasSignedIn = AccountManager.shared.isLoggedIn
        do {
            try BackupService.restore(contents)
            clear()
            if wasSignedIn { afterAlert { showRestored = true } }
        } catch {
            canRetry = false
            errorMessage = error.localizedDescription
        }
    }

    private func clear() {
        file = nil
        password = ""
        opened = nil
        canRetry = false
    }
}
