import AppIntents
import Foundation
import GeoToolbox

// The events as Apple's schema of a calendar has them. Shortcuts goes on with the actions of `CalendarIntents`; these
// are for Siri alone, or each would stand there twice.

@available(iOS 27.0, macOS 27.0, *)
@AppEntity(schema: .calendar.calendar)
struct SiriCalendar {
    static let defaultQuery = SiriCalendarQuery()

    let id: String
    var title: String

    init(id: String, title: String) {
        self.id = id
        self.title = title
    }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)", image: .init(systemName: "calendar")) }

    struct SiriCalendarQuery: EntityStringQuery {
        func entities(for ids: [String]) async throws -> [SiriCalendar] { await all().filter { ids.contains($0.id) } }
        func suggestedEntities() async throws -> [SiriCalendar] { await all() }
        func entities(matching string: String) async throws -> [SiriCalendar] { await all().filter { $0.title.localizedStandardContains(string) } }
        @MainActor private func all() async -> [SiriCalendar] {
            let model = CalendarStore.shared
            await model.ready()
            return (model.writableCalendars + model.writableRemoteCalendars).map { SiriCalendar(id: $0.id, title: $0.title) }
        }
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppEnum(schema: .calendar.eventStatus)
enum SiriEventStatus: String {
    case confirmed, tentative, cancelled
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.confirmed: "Принято", .tentative: "Возможно", .cancelled: "Отменено"]
}

@available(iOS 27.0, macOS 27.0, *)
@AppEnum(schema: .calendar.eventSpan)
enum SiriEventSpan: String {
    case this, future, all
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.this: "Только это событие", .future: "Это и все будущие", .all: "Все"]
}

@available(iOS 27.0, macOS 27.0, *)
@AppEnum(schema: .calendar.attendeeStatus)
enum SiriAnswer: String {
    case accepted, declined, tentative
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.accepted: "Принято", .declined: "Отклонено", .tentative: "Возможно"]
}

@available(iOS 27.0, macOS 27.0, *)
@AppEnum(schema: .calendar.attendeeType)
enum SiriAttendeeKind: String {
    case person
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.person: "Контакт"]
}

@available(iOS 27.0, macOS 27.0, *)
@UnionValue
enum SiriEventLocation {
    case place(PlaceDescriptor)
    case address(String)

    var words: String { switch self { case .place(let p): SiriTalk.place(p); case .address(let a): a } }
}

@available(iOS 27.0, macOS 27.0, *)
@UnionValue
enum SiriEventAlarm {
    case duration(Duration)
    case date(Date)
}

@available(iOS 27.0, macOS 27.0, *)
@AppEntity(schema: .calendar.attendee)
struct SiriAttendee {
    static let defaultQuery = SiriAttendeeQuery()

    /// Name and address: a guest is nowhere kept apart from the event.
    let id: String
    var person: IntentPerson
    var status: SiriAnswer?
    var isAttendanceOptional: Bool
    var type: SiriAttendeeKind?

    init(name: String, email: String, status said: String = "", optional: Bool = false) {
        id = "\(name) <\(email)>"
        person = IntentPerson(identifier: .applicationDefined(email), name: .displayName(name.isEmpty ? email : name), handle: .init(emailAddress: email))
        status = switch said.uppercased() { case "ACCEPTED": .accepted; case "DECLINED": .declined; case "TENTATIVE": .tentative; default: nil }
        isAttendanceOptional = optional
        type = .person
    }

    init?(id: String) {
        guard let p = IntentSupport.people(from: id).first, let address = IntentSupport.address(of: p) else { return nil }
        self.init(name: IntentSupport.name(of: p), email: address)
    }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(IntentSupport.name(of: person))", image: .init(systemName: "person")) }

    struct SiriAttendeeQuery: EntityStringQuery {
        func entities(for ids: [String]) async throws -> [SiriAttendee] { ids.compactMap(SiriAttendee.init(id:)) }
        func entities(matching string: String) async throws -> [SiriAttendee] {
            if string.contains("@") { return [SiriAttendee(name: "", email: string.trimmingCharacters(in: .whitespaces))] }
            return await PeopleSiri.find(string).compactMap { p in p.emails.first.map { SiriAttendee(name: p.name, email: $0) } }
        }
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppEntity(schema: .calendar.event)
struct SiriEvent: IndexedEntity {
    static let defaultQuery = SiriEventQuery()
    /// Written, and not yet read back from the calendar.
    static let unread = "new"

    let id: String
    var calendar: SiriCalendar
    var title: String
    var startDate: Date
    var endDate: Date
    var isAllDay: Bool
    var recurrence: Calendar.RecurrenceRule?
    var note: AttributedString?
    var travelTime: Duration?
    var location: SiriEventLocation?
    var virtualLocation: URL?
    var status: SiriEventStatus?
    var alarms: [SiriEventAlarm]
    var organizers: [IntentPerson]
    var attendees: [SiriAttendee]

    @MainActor init(_ e: CalEvent) {
        id = CalendarEventEntity(e).id
        let model = CalendarStore.shared
        calendar = SiriCalendar(id: e.calendarID, title: model.sources.lazy.flatMap(\.calendars).first { $0.id == e.calendarID }?.title ?? "")
        title = e.title
        startDate = e.start
        endDate = e.end
        isAllDay = e.allDay
        recurrence = e.remote.flatMap { SiriTalk.rule($0.rrule) }
        note = e.notes.isEmpty ? nil : AttributedString(e.notes)
        travelTime = e.remote.flatMap { $0.travelMinutes > 0 ? .seconds($0.travelMinutes * 60) : nil }
        location = e.location.isEmpty ? nil : .address(e.location)
        virtualLocation = e.remote.flatMap { URL(string: $0.url) }
        status = e.cancelled ? .cancelled : [.pending, .tentative].contains(e.reply) ? .tentative : .confirmed
        // Minutes before the start.
        alarms = [e.remote?.alarmMinutes, e.remote?.alarm2Minutes].compactMap(\.self).map { .duration(.seconds(-$0 * 60)) }
        organizers = e.organizerEmail.isEmpty ? [] : [SiriAttendee(name: e.organizer, email: e.organizerEmail).person]
        attendees = e.attendees.map { SiriAttendee(name: $0.name, email: $0.email, status: $0.status, optional: $0.role == "OPT-PARTICIPANT") }
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title.isEmpty ? String(localized: "Без названия") : title)",
                              subtitle: "\(startDate.formatted(date: .abbreviated, time: isAllDay ? .omitted : .shortened))", image: .init(systemName: "calendar"))
    }

    struct SiriEventQuery: EntityStringQuery {
        @MainActor func entities(for ids: [String]) async throws -> [SiriEvent] {
            await CalendarStore.shared.ready()
            var found: [SiriEvent] = []
            for id in ids { if let e = try? await CalendarSiri.event(id: id) { found.append(SiriEvent(e)) } }
            return found
        }
        @MainActor func suggestedEntities() async throws -> [SiriEvent] {
            await CalendarStore.shared.ready()
            return await CalendarStore.shared.events(from: .now.addingTimeInterval(-86400), to: .now.addingTimeInterval(14 * 86400)).filter { !$0.isReminder }.prefix(60).map(SiriEvent.init)
        }
        @MainActor func entities(matching string: String) async throws -> [SiriEvent] {
            await CalendarStore.shared.ready()
            return await CalendarStore.shared.search(string).filter { !$0.isReminder }.prefix(30).map(SiriEvent.init)
        }
    }
}

@available(iOS 27.0, macOS 27.0, *)
extension CalendarSiri {
    static func writable(_ id: String) -> Bool {
        let model = CalendarStore.shared
        return (model.writableCalendars + model.writableRemoteCalendars).contains { $0.id == id }
    }

    static func save(_ d: EventDraft, futures: Bool) async throws {
        let model = CalendarStore.shared
        if CalendarStore.isRemote(d.calendarID) { try SiriTalk.check(await model.saveRemote(d, futures: futures)) }
        else if !model.save(d, futures: futures) { throw refused() }
    }

    /// The whole of a series cannot be changed at once here; said aloud, not done by half.
    static func futures(_ span: SiriEventSpan?, of e: CalEvent) throws -> Bool {
        let repeats = e.remote?.hasRepeat ?? CalendarStore.shared.ekEvent(for: e)?.hasRecurrenceRules ?? false
        if span == .all, repeats { throw SiriError(String(localized: "Изменить можно только это событие или это и все будущие.")) }
        return span == .future
    }

    static func refused() -> SiriError { SiriError(String(localized: "Этот календарь не позволяет менять событие.")) }

    /// The event as it stands in the calendar now; as it was asked for while the calendar still reads.
    static func entity(of d: EventDraft) async -> SiriEvent {
        let model = CalendarStore.shared, start = EventDraft.instant(d.start, in: d.zone)
        for _ in 0..<10 {
            let day = Calendar.current.startOfDay(for: start)
            if let e = await model.events(from: day, to: day.addingTimeInterval(86400)).first(where: { $0.title == d.title && (d.allDay || abs($0.start.timeIntervalSince(start)) < 60) }) { return SiriEvent(e) }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return SiriEvent(CalEvent(id: SiriEvent.unread, eventID: SiriEvent.unread, title: d.title, start: start, end: EventDraft.instant(d.end, in: d.zone), allDay: d.allDay, location: d.location, notes: d.notes,
                                  organizer: "", calendarID: d.calendarID, rgb: [0, 0, 0], reply: .none, isSpecial: false, editable: true, remote: nil))
    }

    /// An invitation is a letter to other people: never without a yes, and that comes before anything is written.
    static func guests(_ list: [SiriAttendee], ask: (IntentDialog) async throws -> Void) async throws -> [ContactSuggestions.Item] {
        let list = list.compactMap { g in IntentSupport.address(of: g.person).map { ContactSuggestions.Item(name: IntentSupport.name(of: g.person), address: $0) } }
        if !list.isEmpty { try await ask("\(String(localized: "Отправить приглашение: \(list.map { $0.name.isEmpty ? $0.address : $0.name }.joined(separator: ", "))?"))") }
        return list
    }

    static func invite(_ guests: [ContactSuggestions.Item], to d: EventDraft) async throws {
        guard !guests.isEmpty else { return }
        _ = await IntentSupport.mail()
        guard await MailStore.shared.sendInvitation(to: d, guests: guests) else { throw SiriError(String(localized: "В приложении нет ящиков. Добавьте ящик в приложении.")) }
    }
}

// MARK: - Actions

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .calendar.createEvent)
struct SiriCreateEvent {
    static let title: LocalizedStringResource = "Создать событие"
    static let isAssistantOnly = true

    var title: String
    var startDate: Date
    var endDate: Date?
    var location: SiriEventLocation?
    var calendar: SiriCalendar
    var isAllDay: Bool
    var recurrence: Calendar.RecurrenceRule?
    var attendees: [SiriAttendee]
    var note: AttributedString?

    @MainActor
    func perform() async throws -> some ReturnsValue<SiriEvent> {
        let model = CalendarStore.shared
        await model.ready()
        guard CalendarSiri.writable(calendar.id) else { throw SiriError(String(localized: "Нет календаря, в который можно писать.")) }
        let cal = Calendar.current
        let start = isAllDay ? cal.startOfDay(for: startDate) : startDate
        var d = EventDraft(start: start, end: endDate ?? (isAllDay ? start : start.addingTimeInterval(Double(Prefs.newEventMinutes) * 60)), calendarID: calendar.id)
        d.end = max(d.end, d.start)
        d.title = title
        d.allDay = isAllDay
        d.location = location?.words ?? ""
        d.notes = SiriTalk.plain(note)
        if let recurrence { d.repeatChoice = try SiriTalk.choice(recurrence, start: start) }
        let guests = try await CalendarSiri.guests(attendees) { try await requestConfirmation(dialog: $0) }
        try await CalendarSiri.save(d, futures: false)
        try await CalendarSiri.invite(guests, to: d)
        return .result(value: await CalendarSiri.entity(of: d))
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .calendar.updateEvent)
struct SiriUpdateEvent {
    static let title: LocalizedStringResource = "Событие"
    static let isAssistantOnly = true

    var event: SiriEvent
    var title: String?
    var attendees: [SiriAttendee]?
    var startDate: Date?
    var endDate: Date?
    var isAllDay: Bool?
    var calendar: SiriCalendar?
    var recurrence: Calendar.RecurrenceRule?
    var note: String?
    var location: SiriEventLocation?
    var span: SiriEventSpan?

    @MainActor
    func perform() async throws -> some ReturnsValue<SiriEvent> {
        let model = CalendarStore.shared
        await model.ready()
        guard let was = try await CalendarSiri.event(id: event.id) else { throw SiriError(String(localized: "Это событие уже не найти.")) }
        guard was.editable, was.remote?.readOnly != true else { throw CalendarSiri.refused() }
        let futures = try CalendarSiri.futures(span, of: was)
        var d: EventDraft
        if was.remote != nil { d = EventDraft(remote: was) } else if let own = model.ekEvent(for: was) { d = EventDraft(own, occurrence: was.start) } else { throw CalendarSiri.refused() }
        if let title { d.title = title }
        if let location { d.location = location.words }
        if let note { d.notes = note }
        if let isAllDay { d.allDay = isAllDay }
        if let startDate {
            // Moved: it stays as long as it was, unless its end was said too.
            let length = d.end.timeIntervalSince(d.start)
            d.start = EventDraft.wall(startDate, in: d.zone)
            d.end = d.start.addingTimeInterval(length)
        }
        if let endDate { d.end = EventDraft.wall(endDate, in: d.zone) }
        guard d.end >= d.start else { throw SiriError(String(localized: "Событие не может закончиться раньше, чем началось.")) }
        if let recurrence { d.repeatChoice = try SiriTalk.choice(recurrence, start: d.start) }
        let known = Set(was.attendees.map { $0.email.lowercased() })
        let guests = try await CalendarSiri.guests((attendees ?? []).filter { !known.contains((IntentSupport.address(of: $0.person) ?? "").lowercased()) }) { try await requestConfirmation(dialog: $0) }
        if let to = calendar?.id, to != was.calendarID {
            guard CalendarSiri.writable(to) else { throw CalendarSiri.refused() }
            d.calendarID = to
            try SiriTalk.check(await model.move(d))
        } else {
            try await CalendarSiri.save(d, futures: futures)
        }
        try await CalendarSiri.invite(guests, to: d)
        return .result(value: await CalendarSiri.entity(of: d))
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .calendar.deleteEvent)
struct SiriDeleteEvent {
    static let title: LocalizedStringResource = "Удалить событие"
    static let isAssistantOnly = true

    var entity: SiriEvent
    var span: SiriEventSpan?

    @MainActor
    func perform() async throws -> some IntentResult {
        await CalendarStore.shared.ready()
        guard let found = try await CalendarSiri.event(id: entity.id) else { throw SiriError(String(localized: "Это событие уже не найти.")) }
        let futures = try CalendarSiri.futures(span, of: found)
        try await requestConfirmation(conditions: [], actionName: .custom(acceptLabel: "Удалить", acceptAlternatives: [], denyLabel: "Отмена", denyAlternatives: [], destructive: true),
                                      dialog: "\(String(localized: "Удалить событие: \(CalendarSiri.spoken(found))?"))")
        guard CalendarStore.shared.delete(found, futures: futures) else { throw SiriError(String(localized: "Этот календарь не позволяет удалять события.")) }
        return .result()
    }
}
