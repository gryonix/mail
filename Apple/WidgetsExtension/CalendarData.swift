import EventKit
import SwiftUI
import WidgetKit

/// One event as a widget needs it.
struct WidgetEvent: Identifiable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let allDay: Bool
    let color: Color
    var calendarID = ""
    /// Birthdays and holidays are drawn with an icon of their own.
    var symbol: String? = nil
    /// Drawn as in the app: a thin circle to tick, and one time instead of two.
    var isReminder = false
    var isDone = false
    /// Opens it in the app; nil for the gallery's made-up ones.
    var link: URL?
}

/// What a widget draws at one moment.
struct CalendarEntry: TimelineEntry {
    let date: Date
    /// Events that have not ended yet at `date`, soonest first.
    let events: [WidgetEvent]
    /// Days of the month that have an event (month widget).
    let busyDays: Set<Int>
    let granted: Bool
}

/// Reads what the app shows: the calendars the app keeps itself (its own,
/// subscriptions, servers), which the app hands over through the shared
/// Keychain, and the calendars of the iPhone (EventKit) when the app was let read
/// them and shows them itself. The widget never asks for anything itself.
enum CalendarData {
    static var readsSystem: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess && SharedCalendarPrefs.system }

    /// An invitation the person declined is off the app's calendar.
    private static func declined(_ e: EKEvent) -> Bool { e.attendees?.first { $0.isCurrentUser }?.participantStatus == .declined }

    private static func endOfDay(_ d: Date) -> Date {
        let cal = Calendar.current
        return cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: d)) ?? d
    }

    private static func rgb(_ color: CGColor) -> [Double] {
        guard let c = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components, c.count >= 3 else { return [0.5, 0.5, 0.5] }
        return c.prefix(3).map(Double.init)
    }

    static func events(from: Date, to: Date, filter: CalendarFilter = CalendarFilter()) -> [WidgetEvent] {
        let shared = SharedCalendarEvents.load()
        var out: [WidgetEvent] = shared.events
            .filter { $0.end > from && $0.start < to && filter.allows($0.calendarID, allDay: $0.allDay) }
            .map {
                WidgetEvent(id: $0.id, title: $0.title.isEmpty ? String(localized: "Без названия") : $0.title,
                            // A reminder stays until its day ends: not done is not over, and done is still seen.
                            start: $0.start, end: $0.reminder == true && !$0.allDay ? endOfDay($0.start) : $0.end, allDay: $0.allDay,
                            color: EventColors.color($0.rgb),
                            calendarID: $0.calendarID, symbol: $0.reminder == true ? ($0.done == true ? "circle.inset.filled" : "circle") : $0.sign,
                            isReminder: $0.reminder == true, isDone: $0.done == true, link: CalendarLink.event($0.id))
            }
        if readsSystem {
            let store = EKEventStore()
            out += store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: nil))
                .filter { $0.status != .canceled && !declined($0) && filter.allows($0.calendar.calendarIdentifier, allDay: $0.isAllDay) }
                .map {
                    WidgetEvent(id: $0.eventIdentifier + "\($0.startDate.timeIntervalSince1970)",
                                title: ($0.title ?? "").isEmpty ? String(localized: "Без названия") : $0.title,
                                start: $0.startDate, end: $0.endDate, allDay: $0.isAllDay,
                                color: EventColors.color(rgb($0.calendar.cgColor)), calendarID: $0.calendar.calendarIdentifier,
                                symbol: !$0.isAllDay ? nil : $0.calendar.type == .birthday ? AllDaySign.birthday
                                    : !$0.calendar.allowsContentModifications && AllDaySign.holdsHolidays($0.calendar.title) ? AllDaySign.holiday : nil,
                                link: CalendarLink.event("\($0.eventIdentifier ?? "")|\(Int($0.startDate.timeIntervalSince1970))"))
                }
        }
        return out.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            if $0.allDay != $1.allDay { return $0.allDay }
            return $0.title < $1.title
        }
    }

    /// A timeline that moves on each time an event ends (the next one is then
    /// the "up next"), and at midnight.
    static func timeline(days: Int, filter: CalendarFilter = CalendarFilter()) -> Timeline<CalendarEntry> {
        let cal = Calendar.current
        let now = Date()
        let all = events(from: cal.startOfDay(for: now), to: cal.date(byAdding: .day, value: days, to: cal.startOfDay(for: now)) ?? now, filter: filter)
        let ok = true
        let month = Set<Int>()

        var moments: [Date] = [now]
        for e in all where e.end > now && e.end < now.addingTimeInterval(86_400) && !e.allDay { moments.append(e.end) }
        if let midnight = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now)) { moments.append(midnight) }
        let sorted = Array(Set(moments)).sorted().prefix(12)

        let entries = sorted.map { moment in
            CalendarEntry(date: moment, events: all.filter { $0.end > moment || ($0.allDay && cal.isDate($0.start, inSameDayAs: moment)) },
                          busyDays: month, granted: ok)
        }
        // New events can appear any time: look again in a while.
        return Timeline(entries: entries, policy: .after(now.addingTimeInterval(30 * 60)))
    }

    /// Days of the month of `day` that have an event.
    static func busy(in day: Date) -> Set<Int> {
        let cal = Calendar.current
        guard let start = cal.date(from: cal.dateComponents([.year, .month], from: day)),
              let end = cal.date(byAdding: .month, value: 1, to: start) else { return [] }
        var days = Set<Int>()
        for e in events(from: start, to: end) {
            var d = max(cal.startOfDay(for: e.start), start)
            let last = min(e.allDay ? e.end.addingTimeInterval(-1) : e.end, end.addingTimeInterval(-1))
            while d <= last {
                days.insert(cal.component(.day, from: d))
                guard let next = cal.date(byAdding: .day, value: 1, to: d) else { break }
                d = next
            }
        }
        return days
    }

    static var sample: CalendarEntry {
        let now = Date()
        let cal = Calendar.current
        func at(_ h: Int, _ m: Int = 0) -> Date { cal.date(bySettingHour: h, minute: m, second: 0, of: now) ?? now }
        return CalendarEntry(date: now, events: [
            WidgetEvent(id: "1", title: "Review", start: at(10), end: at(11), allDay: false, color: .blue),
            WidgetEvent(id: "2", title: "Lunch", start: at(13), end: at(14), allDay: false, color: .green),
            WidgetEvent(id: "3", title: "Call", start: at(16, 30), end: at(17), allDay: false, color: .orange),
        ], busyDays: [3, 9, 14, 20, 26], granted: true)
    }
}

struct CalendarProvider: AppIntentTimelineProvider {
    var days = 7
    func placeholder(in context: Context) -> CalendarEntry { CalendarData.sample }
    func snapshot(for configuration: CalendarWidgetIntent, in context: Context) async -> CalendarEntry {
        context.isPreview ? CalendarData.sample : CalendarData.timeline(days: days, filter: configuration.filter).entries[0]
    }
    func timeline(for configuration: CalendarWidgetIntent, in context: Context) async -> Timeline<CalendarEntry> {
        CalendarData.timeline(days: days, filter: configuration.filter)
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
