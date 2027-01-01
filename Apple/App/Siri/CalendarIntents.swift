import AppIntents
import EventKit
import Foundation

// MARK: - Calendar access for the actions

extension CalendarStore {
    /// Events that touch a stretch of time, soonest first, from the system
    /// calendar and from calendar servers. Empty when the calendar may not be read.
    func events(from: Date, to: Date) async -> [CalEvent] {
        let cal = Calendar.current
        for year in Set([from, to].map { cal.component(.year, from: $0) }) { await ensure(around: year) }
        var seen = Set<String>()
        return days
            .filter { $0.key < to && cal.date(byAdding: .day, value: 1, to: $0.key)! > from }
            .flatMap(\.value)
            .filter { $0.end > from && $0.start < to && seen.insert("\($0.id)|\($0.start.timeIntervalSince1970)").inserted }
            .sorted { $0.start < $1.start }
    }
}

// MARK: - Calendars and events

struct CalendarEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Календарь")
    static let defaultQuery = CalendarEntityQuery()

    var id: String
    @Property(title: "Название") var title: String

    init(_ info: CalInfo) {
        id = info.id
        title = info.title
    }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
}

struct CalendarEntityQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [CalendarEntity] {
        try await all().filter { identifiers.contains($0.id) }
    }
    func suggestedEntities() async throws -> [CalendarEntity] { try await all() }
    func entities(matching string: String) async throws -> [CalendarEntity] {
        try await all().filter { $0.title.localizedCaseInsensitiveContains(string) }
    }

    @MainActor
    private func all() async throws -> [CalendarEntity] {
        let calendar = CalendarStore.shared
        return (calendar.writableCalendars + calendar.writableRemoteCalendars).map(CalendarEntity.init)
    }
}

struct CalendarEventEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Событие")
    static let defaultQuery = CalendarEventQuery()

    var id: String
    @Property(title: "Название") var title: String
    @Property(title: "Начало") var start: Date
    @Property(title: "Конец") var end: Date
    @Property(title: "Весь день") var allDay: Bool
    @Property(title: "Место") var location: String

    private static let separator = "\u{1F}"

    init(_ event: CalEvent) {
        id = [event.id, String(Int(event.start.timeIntervalSince1970))].joined(separator: Self.separator)
        title = event.title
        start = event.start
        end = event.end
        allDay = event.allDay
        location = event.location
    }

    /// The moment in the id, which says which years must be read to find the event again.
    static func start(of id: String) -> Date? {
        let parts = id.components(separatedBy: separator)
        guard parts.count == 2, let seconds = TimeInterval(parts[1]) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    static func eventID(of id: String) -> String { id.components(separatedBy: separator).first ?? id }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(title.isEmpty ? String(localized: "Без названия") : title)",
            subtitle: "\(allDay ? start.formatted(date: .abbreviated, time: .omitted) : start.formatted(date: .abbreviated, time: .shortened))",
            image: .init(systemName: "calendar"))
    }
}

struct CalendarEventQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [CalendarEventEntity] {
        var found: [CalendarEventEntity] = []
        for id in identifiers {
            if let event = try? await CalendarSiri.event(id: id) { found.append(CalendarEventEntity(event)) }
        }
        return found
    }

    /// The coming fortnight, and the last week: what a person is most likely to mean.
    func suggestedEntities() async throws -> [CalendarEventEntity] {
        let now = Date()
        let list = await CalendarStore.shared.events(from: now.addingTimeInterval(-7 * 86400), to: now.addingTimeInterval(14 * 86400))
        return list.map(CalendarEventEntity.init)
    }

    func entities(matching string: String) async throws -> [CalendarEventEntity] {
        await CalendarStore.shared.prepare()
        return await CalendarStore.shared.search(string).prefix(30).map(CalendarEventEntity.init)
    }
}

@MainActor
enum CalendarSiri {
    /// The event an id points at, read again from the calendars.
    static func event(id: String) async throws -> CalEvent? {
        guard let start = CalendarEventEntity.start(of: id) else { return nil }
        let cal = Calendar.current
        let list = await CalendarStore.shared.events(from: cal.startOfDay(for: start), to: cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: start))!)
        let wanted = CalendarEventEntity.eventID(of: id)
        return list.first { $0.id == wanted && abs($0.start.timeIntervalSince(start)) < 1 }
            ?? list.first { $0.eventID == wanted || $0.id == wanted }
    }

    static func spoken(_ event: CalEvent) -> String {
        let when = event.allDay
            ? event.start.formatted(.dateTime.weekday(.wide).day().month(.wide))
            : event.start.formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute())
        return event.title.isEmpty ? when : "\(event.title), \(when)"
    }

    static func ready() async throws -> CalendarStore {
        return CalendarStore.shared
    }
}

enum EventAlertChoice: String, AppEnum {
    case off, atTime, minutes5, minutes15, minutes30, hour1, day1

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Напоминание")
    static let caseDisplayRepresentations: [EventAlertChoice: DisplayRepresentation] = [
        .off: "Без напоминания", .atTime: "В момент события", .minutes5: "За 5 минут",
        .minutes15: "За 15 минут", .minutes30: "За 30 минут", .hour1: "За час", .day1: "За день",
    ]

    var choice: AlertChoice {
        switch self {
        case .off: .none
        case .atTime: .atTime
        case .minutes5: .m5
        case .minutes15: .m15
        case .minutes30: .m30
        case .hour1: .h1
        case .day1: .d1
        }
    }
}

// MARK: - Looking

struct NextEventIntent: AppIntent {
    static let title: LocalizedStringResource = "Следующее событие"
    static let description = IntentDescription("Что в календаре дальше.", categoryName: "Календарь")

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<CalendarEventEntity> & ProvidesDialog {
        let calendar = try await CalendarSiri.ready()
        let now = Date()
        let list = await calendar.events(from: now, to: now.addingTimeInterval(60 * 86400))
        guard let next = list.first(where: { !$0.allDay || $0.end > now }) else {
            throw SiriError(String(localized: "Ближайших событий нет."))
        }
        return .result(value: CalendarEventEntity(next), dialog: "\(String(localized: "Дальше: \(CalendarSiri.spoken(next))."))")
    }
}

struct EventsOnDayIntent: AppIntent {
    static let title: LocalizedStringResource = "События дня"
    static let description = IntentDescription("Что запланировано на день.", categoryName: "Календарь")

    @Parameter(title: "День") var day: Date

    static var parameterSummary: some ParameterSummary { Summary("События на \(\.$day)") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[CalendarEventEntity]> & ProvidesDialog {
        let calendar = try await CalendarSiri.ready()
        let cal = Calendar.current
        let start = cal.startOfDay(for: day)
        let list = await calendar.events(from: start, to: cal.date(byAdding: .day, value: 1, to: start)!)
        guard !list.isEmpty else { return .result(value: [], dialog: "\(String(localized: "В этот день ничего не запланировано."))") }
        let names = list.prefix(4).map { event in
            event.allDay ? event.title : "\(event.start.formatted(date: .omitted, time: .shortened)) \(event.title)"
        }.joined(separator: "; ")
        return .result(value: list.map(CalendarEventEntity.init), dialog: "\(String(localized: "Событий: \(list.count). \(names)."))")
    }
}

struct DaySummaryIntent: AppIntent {
    static let title: LocalizedStringResource = "Мой день"
    static let description = IntentDescription("События на сегодня, ближайшее событие и число непрочитанных писем.", categoryName: "Календарь")

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let store = await IntentSupport.mail()
        let unread = store.accounts.reduce(0) { $0 + Int((try? store.engine.inboxUnread(accountId: $1.id)) ?? 0) }
        var parts: [String] = []
        let calendar = CalendarStore.shared
        await calendar.prepare()
        if calendar.access == .granted {
            let cal = Calendar.current
            let start = cal.startOfDay(for: .now)
            let today = await calendar.events(from: start, to: cal.date(byAdding: .day, value: 1, to: start)!)
            if today.isEmpty {
                parts.append(String(localized: "Сегодня событий нет."))
            } else {
                parts.append(String(localized: "Событий сегодня: \(today.count)."))
                if let next = today.first(where: { $0.end > .now }) { parts.append(String(localized: "Дальше: \(CalendarSiri.spoken(next))."))}
            }
        }
        let due = ReminderSort.dueDate.sorted(await ReminderSiri.store().items.filter(SmartList.today.contains))
        if !due.isEmpty { parts.append(ReminderSiri.spoken(due)) }
        parts.append(unread == 0 ? String(localized: "Непрочитанных писем нет.") : String(localized: "Непрочитанных писем: \(unread)."))
        let said = parts.joined(separator: " ")
        return .result(value: said, dialog: "\(said)")
    }
}

/// For an automation of Shortcuts, "Alarm is stopped": the overview of the day comes five minutes later.
#if os(iOS)
/// Only a `LiveActivityIntent` may put up an island while the app is not on the screen.
struct AfterAlarmIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Сводка после будильника"
    static let description = IntentDescription("Для автоматизации «Будильник»: через 5 минут после того, как он остановлен, приходит обзор дня.", categoryName: "Календарь")

    @MainActor
    func perform() async throws -> some IntentResult { await DayBrief.afterAlarm(); return .result() }
}
#else
struct AfterAlarmIntent: AppIntent {
    static let title: LocalizedStringResource = "Сводка после будильника"
    static let description = IntentDescription("Для автоматизации «Будильник»: через 5 минут после того, как он остановлен, приходит обзор дня.", categoryName: "Календарь")

    @MainActor
    func perform() async throws -> some IntentResult { await DayBrief.afterAlarm(); return .result() }
}
#endif

struct SearchEventsIntent: AppIntent {
    static let title: LocalizedStringResource = "Найти события"
    static let description = IntentDescription("Ищет события календаря по названию, месту или заметкам.", categoryName: "Календарь")

    @Parameter(title: "Что искать") var text: String

    static var parameterSummary: some ParameterSummary { Summary("Найти события «\(\.$text)»") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[CalendarEventEntity]> & ProvidesDialog {
        let calendar = try await CalendarSiri.ready()
        let found = await calendar.search(text)
        guard let first = found.first else { return .result(value: [], dialog: "\(String(localized: "Ничего не найдено."))") }
        return .result(value: found.prefix(30).map(CalendarEventEntity.init),
                       dialog: "\(String(localized: "Найдено событий: \(found.count). Первое: \(CalendarSiri.spoken(first))."))")
    }
}

// MARK: - Changing

struct CreateEventIntent: AppIntent {
    static let title: LocalizedStringResource = "Создать событие"
    static let description = IntentDescription("Добавляет событие в календарь.", categoryName: "Календарь")

    @Parameter(title: "Название") var title: String
    @Parameter(title: "Начало") var start: Date
    @Parameter(title: "Длительность, минут", default: 60, inclusiveRange: (5, 1440)) var minutes: Int
    @Parameter(title: "На весь день", default: false) var allDay: Bool
    @Parameter(title: "Место") var location: String?
    @Parameter(title: "Заметки") var notes: String?
    @Parameter(title: "Календарь") var calendar: CalendarEntity?
    @Parameter(title: "Напоминание", default: .off) var alert: EventAlertChoice

    static var parameterSummary: some ParameterSummary {
        Summary("Создать событие \(\.$title) \(\.$start)") { \.$minutes; \.$allDay; \.$location; \.$notes; \.$calendar; \.$alert }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<CalendarEventEntity> & ProvidesDialog {
        let model = try await CalendarSiri.ready()
        let remote = model.writableRemoteCalendars
        let target = calendar?.id
            ?? model.store.defaultCalendarForNewEvents?.calendarIdentifier
            ?? model.writableCalendars.first?.id
            ?? remote.first?.id ?? ""
        guard !target.isEmpty else { throw SiriError(String(localized: "Нет календаря, в который можно писать.")) }
        var draft = EventDraft(start: start, end: start.addingTimeInterval(Double(minutes) * 60), calendarID: target)
        draft.title = title
        draft.allDay = allDay
        draft.location = location ?? ""
        draft.notes = notes ?? ""
        draft.alert = alert.choice
        if remote.contains(where: { $0.id == target }) {
            if let problem = await model.saveRemote(draft, futures: false) { throw SiriError(problem) }
        } else if !model.save(draft, futures: false) {
            throw SiriError(String(localized: "Календарь не принял событие."))
        }
        let made = CalEvent(id: "new", eventID: "new", title: title, start: start, end: draft.end, allDay: allDay,
                            location: location ?? "", notes: notes ?? "", organizer: "", calendarID: target, rgb: [0, 0, 0],
                            reply: .none, isSpecial: false, editable: true, remote: nil)
        return .result(value: CalendarEventEntity(made), dialog: "\(String(localized: "Событие добавлено: \(CalendarSiri.spoken(made))."))")
    }
}

struct RescheduleEventIntent: AppIntent {
    static let title: LocalizedStringResource = "Перенести событие"
    static let description = IntentDescription("Переносит событие на другое время, сохраняя его длительность.", categoryName: "Календарь")

    @Parameter(title: "Событие") var event: CalendarEventEntity
    @Parameter(title: "Новое начало") var start: Date

    static var parameterSummary: some ParameterSummary { Summary("Перенести \(\.$event) на \(\.$start)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = try await CalendarSiri.ready()
        guard let found = try await CalendarSiri.event(id: event.id) else {
            throw SiriError(String(localized: "Это событие уже не найти."))
        }
        guard found.editable, model.reschedule(found, start: start, end: start.addingTimeInterval(found.end.timeIntervalSince(found.start))) else {
            throw SiriError(String(localized: "Этот календарь не позволяет менять событие."))
        }
        return .result(dialog: "\(String(localized: "Событие перенесено: \(start.formatted(date: .complete, time: .shortened))."))")
    }
}

struct DeleteEventIntent: AppIntent {
    static let title: LocalizedStringResource = "Удалить событие"
    static let description = IntentDescription("Удаляет событие из календаря. Спрашивает подтверждение.", categoryName: "Календарь")

    @Parameter(title: "Событие") var event: CalendarEventEntity

    static var parameterSummary: some ParameterSummary { Summary("Удалить \(\.$event)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = try await CalendarSiri.ready()
        guard let found = try await CalendarSiri.event(id: event.id) else {
            throw SiriError(String(localized: "Это событие уже не найти."))
        }
        try await requestConfirmation(conditions: [], actionName: .custom(acceptLabel: "Удалить", acceptAlternatives: [], denyLabel: "Отмена", denyAlternatives: [], destructive: true),
                                      dialog: "\(String(localized: "Удалить событие: \(CalendarSiri.spoken(found))?"))")
        guard model.delete(found, futures: false) else {
            throw SiriError(String(localized: "Этот календарь не позволяет удалять события."))
        }
        return .result(dialog: "\(String(localized: "Событие удалено."))")
    }
}

// MARK: - Opening

struct OpenCalendarDayIntent: AppIntent {
    static let title: LocalizedStringResource = "Открыть день в календаре"
    static let description = IntentDescription("Открывает календарь на выбранном дне.", categoryName: "Открыть")
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground }
    static let openAppWhenRun = true

    @Parameter(title: "День") var day: Date

    static var parameterSummary: some ParameterSummary { Summary("Открыть календарь на \(\.$day)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        let store = MailStore.shared
        store.requestedTab = "calendar"
        CalendarStore.shared.requestedDay = day
        return .result()
    }
}

struct OpenEventIntent: AppIntent, OpenIntent {
    static let title: LocalizedStringResource = "Открыть событие"
    static let description = IntentDescription("Открывает календарь на дне события.", categoryName: "Открыть")
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground }
    static let openAppWhenRun = true

    @Parameter(title: "Событие") var target: CalendarEventEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        MailStore.shared.requestedTab = "calendar"
        CalendarStore.shared.requestedDay = target.start
        return .result()
    }
}
