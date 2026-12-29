#if os(iOS)
import ActivityKit
import SwiftUI
import WidgetKit

/// A calendar event on the Dynamic Island and the Lock Screen: a countdown to its start, then the
/// time left, and the lines the person chose (title, time, place, notes) in the order they chose.
/// The numbers count by themselves; the activity turns stale at the event's start, which is what
/// switches the words from "Starts in" to "Ends in". The drawing is in `Shared/LiveEventViews.swift`
/// (the settings preview draws the same views).
struct EventLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CalendarEventAttributes.self) { context in
            let content = IslandContent(context.attributes, state: context.state, stale: context.isStale)
            Group {
                if content.isShort { ShortIslandBanner(content: content) } else { IslandBanner(content: content) }
            }
                .widgetURL(eventURL(content.eventID ?? context.attributes.eventID))
                .activityBackgroundTint(.black.opacity(0.35))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let _ = IslandDrawn.quiet(context.attributes)
            let content = IslandContent(context.attributes, state: context.state, stale: context.isStale)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    if content.isShort { ShortIslandLeading(content: content).padding(.leading, 4) }
                    else { IslandSkipButton(content: content).padding(.leading, 4) }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if content.isShort { IslandWheelLink(content: content).padding(.trailing, 4) }
                    else { IslandTrailingBlock(content: content, inIsland: true) }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if content.isShort { ShortIslandBody(content: content, inIsland: true) }
                    else { IslandLines(content: content, inIsland: true) }
                }
            } compactLeading: {
                if content.isReminder { ReminderCompactSide(content: content, edge: .leading) }
                else { IslandCompactSide(content: content, edge: .leading) }
            } compactTrailing: {
                if content.isReminder { ReminderCompactSide(content: content, edge: .trailing) }
                else { IslandCompactSide(content: content, edge: .trailing) }
            } minimal: {
                if content.isReminder { Image(systemName: "checklist").foregroundStyle(content.tint) }
                else { IslandCompactLeading(content: content) }
            }
            .keylineTint(content.tint)
            .widgetURL(eventURL(content.eventID ?? context.attributes.eventID))
        }
    }
}

/// Touching the island or the banner opens the event it shows (the app answers `gryonixmail://event`),
/// or the reminder (`gryonixmail://reminder`).
private func eventURL(_ id: String) -> URL? {
    var parts = URLComponents()
    parts.scheme = "gryonixmail"
    parts.host = id.hasPrefix(ReminderIsland.prefix) ? "reminder" : "event"
    parts.queryItems = [URLQueryItem(name: "id", value: id)]
    return parts.url
}

/// The island is drawn, so the ordinary notification planned for the same ring steps back, also when iOS
/// has not started the app for it.
private enum IslandDrawn {
    static func quiet(_ a: CalendarEventAttributes) {
        guard !a.eventID.hasPrefix("sample|"), a.islandEnd > .now else { return }
        IslandTrace.sweep(a.eventID)
    }
}
#endif
