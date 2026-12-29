import AppIntents
import EventKit
import WidgetKit

/// A calendar to pick in a widget's settings, listed by the account it belongs to.
struct CalendarChoice: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Календарь" }
    static var defaultQuery = CalendarChoiceQuery()

    let id: String
    let title: String
    let account: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(account)")
    }
}

struct CalendarChoiceQuery: EntityQuery {
    private func all() -> [CalendarChoice] {
        // The app's own calendars first (they need no access), then the iPhone's.
        let own = SharedCalendarEvents.load().calendars.map { CalendarChoice(id: $0.id, title: $0.title, account: $0.account) }
        guard CalendarData.readsSystem else { return own }
        let store = EKEventStore()
        return own + store.calendars(for: .event).map {
            CalendarChoice(id: $0.calendarIdentifier, title: $0.title, account: $0.source.title)
        }
        .sorted { ($0.account, $0.title) < ($1.account, $1.title) }
    }
    func entities(for identifiers: [String]) async throws -> [CalendarChoice] {
        all().filter { identifiers.contains($0.id) }
    }
    func suggestedEntities() async throws -> [CalendarChoice] { all() }
}

/// The settings every calendar widget has, as in the system calendar's widgets.
struct CalendarWidgetIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource { "Календарь" }
    static var description: IntentDescription { "Какие календари показывать." }

    @Parameter(title: "Как в приложении", default: true)
    var mirror: Bool

    @Parameter(title: "Календари")
    var calendars: [CalendarChoice]?

    @Parameter(title: "Скрыть события на весь день", default: false)
    var hideAllDay: Bool

    static var parameterSummary: some ParameterSummary {
        When(\.$mirror, .equalTo, true) {
            Summary {
                \.$mirror
                \.$hideAllDay
            }
        } otherwise: {
            Summary {
                \.$mirror
                \.$calendars
                \.$hideAllDay
            }
        }
    }

    /// What the widget shows after these settings.
    var filter: CalendarFilter {
        CalendarFilter(mirror: mirror, chosen: Set((calendars ?? []).map(\.id)), hideAllDay: hideAllDay)
    }
}

struct CalendarFilter {
    var mirror = true
    var chosen: Set<String> = []
    var hideAllDay = false

    /// Calendars the app has switched off, read from the group the app writes to.
    static var appHidden: Set<String> {
        SharedCalendarPrefs.hidden()
    }

    func allows(_ calendarID: String, allDay: Bool) -> Bool {
        if hideAllDay && allDay { return false }
        if mirror { return !Self.appHidden.contains(calendarID) }
        return chosen.isEmpty || chosen.contains(calendarID)
    }
}
