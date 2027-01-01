#if os(iOS)
import ActivityKit
import Foundation

/// Plans the islands of the mornings. iOS starts each at its time although the app is not running; it can only be asked for
/// while the app is on the screen or an automation runs, so whatever cannot be had stays an ordinary notice.
@MainActor
enum DayIsland {
    /// It has been there long enough; whoever touches it or opens the app is done with it sooner.
    private static let stays: TimeInterval = 3600
    /// A test wants the ordinary notice.
    static var off = false
    private static var allowed: Bool { !off && CalendarIsland.master && ActivityAuthorizationInfo().areActivitiesEnabled }

    /// True: the island stands for that notice.
    static func plan(_ id: String, title: String, lines: [String], count: Int, at: Date) async -> Bool {
        let there = Activity<DayIslandAttributes>.activities.filter { $0.attributes.id == id && $0.activityState.isPending }
        guard #available(iOS 26.0, *), allowed else { for a in there { await a.end(nil, dismissalPolicy: .immediate) }; return false }
        // What the island may carry is limited, and more than this is not shown.
        let state = DayIslandAttributes.ContentState(lines: lines.prefix(6).map { String($0.prefix(120)) }, count: count)
        let content = ActivityContent(state: state, staleDate: at.addingTimeInterval(stays))
        if let a = there.first, abs(a.attributes.start.timeIntervalSince(at)) < 1, a.attributes.title == title {
            if a.content.state != state { await a.update(content) }
            return true
        }
        do {
            _ = try Activity.request(attributes: DayIslandAttributes(id: id, title: title, start: at), content: content, pushType: nil, style: .standard,
                                     alertConfiguration: AlertConfiguration(title: "\(title)", body: "\(lines.first ?? "")", sound: .default), start: at)
            for a in there { await a.end(nil, dismissalPolicy: .immediate) }
            return true
        } catch {
            for a in there { await a.end(nil, dismissalPolicy: .immediate) }
            DebugLog.write("day island: not planned, a notice instead: \(error)")
            return false
        }
    }

    /// Days that are planned no more.
    static func keep(_ ids: Set<String>) async {
        for a in Activity<DayIslandAttributes>.activities where a.activityState.isPending && a.attributes.id.hasPrefix(DayBrief.notice) && !ids.contains(a.attributes.id) { await a.end(nil, dismissalPolicy: .immediate) }
    }

    /// The day was looked at, or it is an hour ago.
    static func end(seen: Bool) {
        for a in Activity<DayIslandAttributes>.activities where !a.activityState.isPending && (seen || a.attributes.start < .now.addingTimeInterval(-stays)) {
            Task { await a.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
#endif
