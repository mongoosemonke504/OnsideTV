import AppIntents

/// The widget's copy of the app's RefreshGameActivityIntent, there so the
/// button can name it. A LiveActivityIntent runs in the app, so this body
/// never does.
struct RefreshGameActivityIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Update Score"
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult { .result() }
}
