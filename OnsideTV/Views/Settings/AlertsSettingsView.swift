import SwiftUI
import UserNotifications

/// The three alert switches, for Settings and first-time setup.
struct AlertToggles: View {
    @AppStorage(GameAlerts.startingKey) private var starting = false
    @AppStorage(GameAlerts.scoringKey) private var scoring = false
    @AppStorage(GameAlerts.finalKey) private var final = false

    var body: some View {
        VStack(spacing: 0) {
            AlertToggleRow(title: "Game starting", detail: "10 minutes before. Works even when the app is closed.", isOn: $starting)
            Divider().background(Color.white.opacity(0.1)).padding(.leading, 16)
            AlertToggleRow(title: "Goals and scoring plays", detail: "Soccer, football, hockey and baseball.", isOn: $scoring)
            Divider().background(Color.white.opacity(0.1)).padding(.leading, 16)
            AlertToggleRow(title: "Final score", detail: "The result when a game ends.", isOn: $final)
        }
        .onChange(of: [starting, scoring, final]) { GameAlerts.shared.settingsChanged() }
    }
}

struct AlertToggleRow: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L(title))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                Text(L(detail))
                    .font(.system(size: 13))
                    .foregroundStyle(NuvioTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(.green)
        .padding(16)
    }
}

/// Settings → Game Alerts.
struct AlertsSettingsView: View {
    @AppStorage(GameAlerts.scoringKey) private var scoring = false
    @AppStorage(GameAlerts.finalKey) private var final = false
    @AppStorage(GameAlerts.keepAwakeKey) private var keepAwake = false
    @State private var isBlocked = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            AppBackground().ignoresSafeArea()
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    if isBlocked {
                        SettingsCard {
                            Button {
                                if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
                            } label: {
                                SettingsRow(icon: "bell.slash.fill", title: "Notifications are off",
                                            subtitle: "Tap to turn them on for Onside TV", iconColor: .red)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    SettingsCard { AlertToggles() }
                    if HiddenScores.shared.hidesAll {
                        note("Hide All Scores is on, so you'll be told when a game starts and finishes, but not the score.")
                    }
                    note("For your favorite teams, and any game you pin, tap the bell on, or start a Live Activity for. You won't get score alerts for a game while you're watching it, because streams run behind.")

                    SettingsCard {
                        AlertToggleRow(title: "Reliable score alerts",
                                       detail: "Keeps Onside TV running in the background while your teams play. Uses more battery.",
                                       isOn: $keepAwake)
                    }
                    .disabled(!scoring && !final)
                    .opacity(scoring || final ? 1 : 0.45)
                    note("iPhones pause apps you aren't using, so without this, scores and results can come late or not at all. Open Onside TV within three hours of the start, then leave it in the background. Swiping the app away stops score alerts.")
                }
                .padding(20)
                .padding(.bottom, 100)
            }
        }
        .navigationTitle("Game Alerts")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .onChange(of: keepAwake) { GameAlerts.shared.settingsChanged() }
        // Also after coming back from the iPhone's own settings.
        .task(id: scenePhase) {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            isBlocked = status == .denied
        }
    }

    private func note(_ text: String) -> some View {
        Text(L(text))
            .font(.system(size: 13))
            .foregroundStyle(NuvioTheme.tertiaryText)
            .padding(.horizontal, 4)
            .fixedSize(horizontal: false, vertical: true)
    }
}
