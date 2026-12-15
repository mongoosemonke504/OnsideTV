import AppIntents

/// The refresh button on a Live Activity whose score has gone stale: fetches
/// the score and updates the card where it is, without opening the app. The
/// app and the widget each have a copy, as iOS needs; this one is what runs.
struct RefreshGameActivityIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Update Score"
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        await ScoreViewModel.shared.refreshLiveActivitiesNow()
        return .result()
    }
}
