import SwiftUI

/// The look shared by the login screen, first-time setup and the Add Playlist
/// sheet: a black page lit from one corner, with soft outlined fields.
enum AuthStyle {
    static let primaryText = Color(white: 0.96)
    static let secondaryText = Color(white: 0.62)
    static let mutedText = Color(white: 0.46)
    static let fieldFill = Color.white.opacity(0.04)
    static let fieldBorder = Color.white.opacity(0.09)
    static let error = Color(red: 1, green: 0.45, blue: 0.42)
    /// Wide enough for the biggest iPhone, and no wider.
    static let columnWidth: CGFloat = 400
}

/// Pitch green in the top corner, fading to black before the form is reached.
struct AuthBackground: View {
    var body: some View {
        ZStack {
            Color.black
            LinearGradient(stops: [
                .init(color: Color(red: 0.07, green: 0.25, blue: 0.15), location: 0),
                .init(color: Color(red: 0.05, green: 0.17, blue: 0.10), location: 0.20),
                .init(color: Color(red: 0.02, green: 0.07, blue: 0.04), location: 0.40),
                .init(color: .black, location: 0.62)
            ], startPoint: .topLeading, endPoint: UnitPoint(x: 0.75, y: 1))
        }
        .ignoresSafeArea()
    }
}

struct AuthBrand: View {
    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 11) {
                Image("IconPreview-Default")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 42, height: 42)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                Text("Onside TV")
                    .font(.system(size: 30, weight: .heavy))
                    .foregroundStyle(AuthStyle.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            Text("Live TV and every game, in one place")
                .font(.system(size: 14))
                .foregroundStyle(AuthStyle.secondaryText)
                .multilineTextAlignment(.center)
        }
        .accessibilityElement(children: .combine)
    }
}

struct AuthHeading: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L(title))
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(AuthStyle.primaryText)
                .accessibilityAddTraits(.isHeader)
            Text(L(subtitle))
                .font(.system(size: 15))
                .foregroundStyle(AuthStyle.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentTransition(.opacity)
    }
}

/// One field. A secure one gets an eye to show what was typed: provider
/// passwords are long and random, and a typo in one looks like a bad login.
struct AuthField: View {
    let icon: String
    let placeholder: String
    @Binding var text: String
    var isSecure = false
    var keyboard: UIKeyboardType = .default
    @State private var isRevealed = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(AuthStyle.mutedText)
                .frame(width: 20)
                .accessibilityHidden(true)

            Group {
                if isSecure && !isRevealed {
                    SecureField("", text: $text, prompt: prompt)
                } else {
                    TextField("", text: $text, prompt: prompt)
                }
            }
            .font(.system(size: 16))
            .foregroundStyle(AuthStyle.primaryText)
            .tint(AuthStyle.primaryText)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .keyboardType(keyboard)
            .frame(maxHeight: .infinity)
            .accessibilityLabel(placeholder)

            if isSecure {
                Button { isRevealed.toggle() } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(AuthStyle.secondaryText)
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isRevealed ? "Hide password" : "Show password")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, isSecure ? 8 : 16)
        .frame(height: 56)
        .background(AuthStyle.fieldFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(AuthStyle.fieldBorder, lineWidth: 1))
    }

    private var prompt: Text { Text(L(placeholder)).foregroundStyle(AuthStyle.mutedText) }
}

struct AuthPrimaryButton: View {
    let title: String
    /// Shown beside a spinner while set; the button can't be pressed.
    var busyTitle: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if let busyTitle {
                    CustomSpinner(color: .black.opacity(0.7), lineWidth: 2, size: 18)
                    Text(L(busyTitle))
                } else {
                    Text(L(title))
                }
            }
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(Color(white: 0.07))
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .background(Color(white: 0.96), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busyTitle != nil)
    }
}

/// "Have a playlist link? Use that instead": the grey question and the white
/// answer, the whole line tappable.
struct AuthSwitchLine: View {
    let question: String
    let answer: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("\(Text(L(question)).foregroundStyle(AuthStyle.secondaryText)) \(Text(L(answer)).foregroundStyle(AuthStyle.primaryText).fontWeight(.semibold))")
                .font(.system(size: 14))
                .frame(maxWidth: .infinity, minHeight: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// What was typed into a playlist form, tidied up.
struct PlaylistDetails: Equatable {
    var type: LoginType = .xtream
    var url = ""
    var username = ""
    var password = ""

    /// The address ready to use. Most people copy it without the `http://`,
    /// which makes it no address at all.
    var cleanURL: String {
        var clean = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasSuffix("/") { clean.removeLast() }
        if !clean.isEmpty, !clean.contains("://") { clean = "http://" + clean }
        return clean
    }

    var missing: String? {
        switch type {
        case .xtream where cleanURL.isEmpty || username.isEmpty || password.isEmpty:
            return "Fill in the server, username and password."
        case .m3u where cleanURL.isEmpty:
            return "Paste your playlist link first."
        default:
            return nil
        }
    }

    /// A whole playlist link pasted into the server box has the login inside
    /// it. Splits it into the three boxes.
    mutating func splitPastedLink() {
        guard type == .xtream, url.contains("username="), url.contains("password="),
              let parts = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme, let host = parts.host else { return }
        func value(_ name: String) -> String? { parts.queryItems?.first { $0.name == name }?.value }
        if let user = value("username") { username = user }
        if let pass = value("password") { password = pass }
        url = "\(scheme)://\(host)" + (parts.port.map { ":\($0)" } ?? "")
    }
}

/// The fields themselves, for whichever kind of playlist is chosen.
struct PlaylistFields: View {
    @Binding var details: PlaylistDetails
    let onSubmit: () -> Void
    @FocusState private var focus: Field?
    private enum Field { case url, username, password }

    var body: some View {
        VStack(spacing: 14) {
            AuthField(icon: "link", placeholder: details.type == .xtream ? "Server address" : "Playlist link",
                      text: $details.url, keyboard: .URL)
                .focused($focus, equals: .url)
                .submitLabel(details.type == .xtream ? .next : .go)
                .onSubmit { if details.type == .xtream { focus = .username } else { onSubmit() } }
            if details.type == .xtream {
                AuthField(icon: "person", placeholder: "Username", text: $details.username)
                    .focused($focus, equals: .username)
                    .submitLabel(.next)
                    .onSubmit { focus = .password }
                AuthField(icon: "lock", placeholder: "Password", text: $details.password, isSecure: true)
                    .focused($focus, equals: .password)
                    .submitLabel(.go)
                    .onSubmit(onSubmit)
            }
        }
        .onChange(of: details.url) { details.splitPastedLink() }
    }
}
