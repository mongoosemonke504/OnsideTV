import Foundation
import ActivityKit

/// The "All My Games" Live Activity: one card listing every followed game.
/// Kept identical in the app and the widget extension.
struct AllGamesAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var games: [Row]
    }

    public struct Row: Codable, Hashable, Identifiable {
        var id: String
        var away: String
        var home: String
        var awayScore: String
        var homeScore: String
        /// "Q3 4:12", "Final", or for one to come, empty: `start` says when.
        var status: String
        /// "pre", "in" or "post".
        var state: String
        var start: Date
        var awayLogo: String?
        var homeLogo: String?
        var awayColor: String?
        var homeColor: String?
        /// The score is hidden for this one.
        var isHidden: Bool
        /// A tournament or race: `away` is its name and there are no sides.
        var isField: Bool

        var isLive: Bool { state == "in" }
        var isFinal: Bool { state == "post" }
    }

    var title: String = "My Games"
}
