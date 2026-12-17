import AppIntents
import SwiftUI
import WidgetKit

/// The widget's copy of the app's PlayLastChannelIntent, there so the
/// Control Center button can name it. It opens the app, and the app's copy is
/// what runs.
struct PlayLastChannelIntent: AppIntent {
    static let title: LocalizedStringResource = "Play Last Channel"
    static let description = IntentDescription("Opens Onside TV on the channel you watched last.")
    static let openAppWhenRun = true

    init() {}

    func perform() async throws -> some IntentResult { .result() }
}

/// A Control Center, Lock Screen and Action button control that reopens the
/// last channel.
struct LastChannelControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "tv.onside.lastchannel") {
            ControlWidgetButton(action: PlayLastChannelIntent()) {
                Label("Last Channel", systemImage: "play.tv.fill")
            }
        }
        .displayName("Last Channel")
        .description("Opens Onside TV on the channel you watched last.")
    }
}
