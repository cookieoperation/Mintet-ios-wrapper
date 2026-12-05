import ActivityKit
import Foundation

/// Shared between the app and the widget extension. The same file is compiled
/// into both targets so the attributes type is identical on both sides.
struct MintetGameActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// "Pacman Rush" or "Money Quest".
        var game: String
        /// Short status line: "Playing", "Waiting for players", "Question time".
        var status: String
        /// Clock as rendered by the web app, e.g. "12:34".
        var timer: String
        /// When the clock reaches zero. The widget counts down on its own, so
        /// the app does not have to push an update every second.
        var timerEndsAt: Date?
        /// The player's own score (fruit for Pacman Rush, gold for Money Quest).
        var score: Int
        /// How the score is labelled: "fruit" or "gold".
        var scoreLabel: String
        /// Players in the room.
        var players: Int
        /// Optional extra line such as a game event.
        var detail: String?
        /// Last time the app pushed this state.
        var updatedAt: Date
    }

    /// Fixed for the lifetime of the activity.
    var gameName: String
}
