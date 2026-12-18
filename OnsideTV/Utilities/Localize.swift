import Foundation

/// A piece of the app's own wording that reaches the screen as a plain
/// `String` (a row's title, a tab name), looked up in the translations.
/// Anything not in them, like a channel or team name, comes back as it is.
nonisolated func L(_ text: String) -> String {
    Bundle.main.localizedString(forKey: text, value: text, table: nil)
}
