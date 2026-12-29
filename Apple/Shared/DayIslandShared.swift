#if os(iOS)
import ActivityKit
import Foundation

/// The overview of the morning on the Dynamic Island and the Lock Screen. The phone itself starts it
/// at the time that was planned: no server knows of it.
struct DayIslandAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// What the day holds, a line each.
        var lines: [String]
        /// Events and reminders together.
        var count: Int
    }

    /// The name of the notice it stands for.
    var id: String
    var title: String
    var start: Date
}
#endif
