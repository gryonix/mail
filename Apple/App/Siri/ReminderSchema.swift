import AppIntents
import Foundation
import GeoToolbox
import MapKit

// The reminders as Apple's schema of a reminders app has them: Siri makes, changes, ticks off and finds them in
// whatever words they are asked for.

@available(iOS 27.0, macOS 27.0, *)
@AppEnum(schema: .reminders.listType)
enum SiriListKind: String {
    case standard
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.standard: "Список"]
}

@available(iOS 27.0, macOS 27.0, *)
@AppEntity(schema: .reminders.list)
struct SiriReminderList {
    static let defaultQuery = SiriReminderListQuery()

    let id: String
    var name: String
    var type: SiriListKind
    var account: String

    init(_ l: ReminderList) {
        id = l.id
        account = l.accountTitle
        name = l.title
        type = .standard
    }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)", subtitle: "\(account)", image: .init(systemName: "list.bullet")) }

    struct SiriReminderListQuery: EntityStringQuery {
        func entities(for ids: [String]) async throws -> [SiriReminderList] { await ReminderSiri.store().lists.filter { ids.contains($0.id) }.map(SiriReminderList.init) }
        func suggestedEntities() async throws -> [SiriReminderList] { await ReminderSiri.store().orderedLists.map(SiriReminderList.init) }
        func entities(matching string: String) async throws -> [SiriReminderList] {
            await ReminderSiri.store().orderedLists.filter { $0.title.localizedStandardContains(string) }.map(SiriReminderList.init)
        }
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppEntity(schema: .reminders.section)
struct SiriReminderSection {
    static let defaultQuery = SiriReminderSectionQuery()

    let id: String
    var name: String
    var list: SiriReminderList

    init(_ s: ReminderExtras.Section, _ l: ReminderList) {
        id = s.id
        name = s.title
        list = SiriReminderList(l)
    }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)", subtitle: "\(list.name)") }

    struct SiriReminderSectionQuery: EntityStringQuery {
        func entities(for ids: [String]) async throws -> [SiriReminderSection] { await all().filter { ids.contains($0.id) } }
        func suggestedEntities() async throws -> [SiriReminderSection] { await all() }
        func entities(matching string: String) async throws -> [SiriReminderSection] { await all().filter { $0.name.localizedStandardContains(string) } }
        @MainActor private func all() async -> [SiriReminderSection] {
            await ReminderSiri.store().orderedLists.flatMap { l in ReminderExtras.shared.sections(l.id).map { SiriReminderSection($0, l) } }
        }
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppEnum(schema: .reminders.locationTriggerEvent)
enum SiriPlaceMoment: String {
    case arrive, depart
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.arrive: "При прибытии", .depart: "При убытии"]
}

@available(iOS 27.0, macOS 27.0, *)
@AppEntity(schema: .reminders.locationTrigger)
struct SiriReminderPlace {
    static let defaultQuery = SiriReminderPlaceQuery()

    /// Everything about the place: it is nowhere kept on its own.
    let id: String
    var place: PlaceDescriptor
    var event: SiriPlaceMoment

    init(_ p: ReminderPlace) {
        id = [String(p.latitude), String(p.longitude), String(p.radius), p.leaving ? "1" : "0", p.title].joined(separator: "|")
        place = PlaceDescriptor(representations: [.coordinate(.init(latitude: p.latitude, longitude: p.longitude))], commonName: p.title)
        event = p.leaving ? .depart : .arrive
    }

    init?(id: String) {
        let p = id.split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
        guard p.count == 5, let a = Double(p[0]), let b = Double(p[1]) else { return nil }
        self.init(ReminderPlace(title: p[4], latitude: a, longitude: b, radius: Double(p[2]) ?? 100, leaving: p[3] == "1"))
    }

    var kept: ReminderPlace? {
        for case .coordinate(let c) in place.representations {
            return ReminderPlace(title: place.commonName ?? "", latitude: c.latitude, longitude: c.longitude, leaving: event == .depart)
        }
        return nil
    }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(place.commonName ?? "")", image: .init(systemName: "mappin")) }

    struct SiriReminderPlaceQuery: EntityStringQuery {
        func entities(for ids: [String]) async throws -> [SiriReminderPlace] { ids.compactMap(SiriReminderPlace.init(id:)) }
        /// Words said for a place: what the map finds first.
        func entities(matching string: String) async throws -> [SiriReminderPlace] {
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = string
            return ((try? await MKLocalSearch(request: request).start().mapItems) ?? []).prefix(5).map {
                SiriReminderPlace(ReminderPlace(title: $0.name ?? string, latitude: $0.location.coordinate.latitude, longitude: $0.location.coordinate.longitude))
            }
        }
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppEntity(schema: .reminders.reminder)
struct SiriReminder: IndexedEntity {
    static let defaultQuery = SiriReminderQuery()

    let id: String
    var title: String
    var note: AttributedString?
    var tags: Set<String>
    var urls: [URL]
    var dueDate: DateComponents?
    var recurrence: Calendar.RecurrenceRule?
    var isCompleted: Bool
    var isFlagged: Bool?
    var creationDate: Date?
    var completionDate: Date?
    var list: SiriReminderList
    var locationTrigger: SiriReminderPlace?
    var due: String

    init(_ r: Reminder, _ l: ReminderList) {
        id = r.id
        due = r.dueText
        title = r.title
        note = r.notes.isEmpty ? nil : AttributedString(r.notes)
        tags = Set(r.tags)
        urls = URL(string: r.url).map { [$0] } ?? []
        dueDate = r.due.map { SiriTalk.components($0, allDay: r.dueAllDay) }
        recurrence = SiriTalk.rule(r.rrule)
        isCompleted = r.completed
        isFlagged = r.flagged
        creationDate = r.createdAt
        completionDate = r.completedAt
        list = SiriReminderList(l)
        locationTrigger = r.place.map(SiriReminderPlace.init)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: due.isEmpty ? "\(list.name)" : "\(due)", image: .init(systemName: isCompleted ? "checkmark.circle.fill" : "circle"))
    }

    struct SiriReminderQuery: EntityStringQuery {
        func entities(for ids: [String]) async throws -> [SiriReminder] {
            let wanted = Set(ids)
            return await ReminderSiri.entities(ReminderSiri.store().items.filter { wanted.contains($0.id) })
        }
        /// What is due comes first: that is what is mostly meant.
        func suggestedEntities() async throws -> [SiriReminder] {
            let open = await ReminderSiri.store().items.filter { !$0.completed }
            return await ReminderSiri.entities(Array(ReminderSort.dueDate.sorted(open).prefix(50)))
        }
        func entities(matching string: String) async throws -> [SiriReminder] {
            let all = await ReminderSiri.store().items.filter { $0.title.localizedStandardContains(string) || $0.notes.localizedStandardContains(string) }
            return await ReminderSiri.entities(Array(all.sorted { !$0.completed && $1.completed }.prefix(50)))
        }
    }
}

@MainActor
enum ReminderSiri {
    /// Read from this device; the servers are not waited for.
    static func store() async -> RemindersStore {
        let store = RemindersStore.shared
        if !store.loaded {
            _ = await IntentSupport.mail()
            await store.reload(network: false)
        }
        return store
    }

    static func gone() -> SiriError { SiriError(String(localized: "Ничего не найдено.")) }

    @available(iOS 27.0, macOS 27.0, *)
    static func entities(_ list: [Reminder]) -> [SiriReminder] {
        list.compactMap { r in RemindersStore.shared.list(r.listKey).map { SiriReminder(r, $0) } }
    }

    @available(iOS 27.0, macOS 27.0, *)
    static func entity(_ r: Reminder) throws -> SiriReminder {
        guard let e = entities([r]).first else { throw gone() }
        return e
    }

    /// Saved, and found again under the id it has now.
    static func save(_ r: Reminder) async throws -> Reminder {
        let store = RemindersStore.shared, before = Set(store.items.map(\.id))
        try SiriTalk.check(await store.save(r))
        guard let now = store.reminder(id: r.id) ?? store.items.first(where: { !before.contains($0.id) && $0.title == r.title }) else { throw gone() }
        return now
    }

    /// The first address has a field of its own; more of them stand under the notes.
    static func put(_ urls: [URL], into r: inout Reminder) {
        r.url = urls.first?.absoluteString ?? ""
        let more = urls.dropFirst().map(\.absoluteString).filter { !r.notes.contains($0) }
        if !more.isEmpty { r.notes = ([r.notes] + more).filter { !$0.isEmpty }.joined(separator: "\n") }
    }

    @available(iOS 27.0, macOS 27.0, *)
    static func place(_ p: SiriReminderPlace) throws -> ReminderPlace {
        guard let kept = p.kept else { throw SiriError(String(localized: "Адрес не найден")) }
        return kept
    }

    static func rule(_ rule: Calendar.RecurrenceRule) throws -> String {
        guard let text = SiriTalk.rrule(rule) else { throw SiriError(String(localized: "Такой повтор можно задать только в самом приложении.")) }
        return text
    }
}

// MARK: - Actions

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .reminders.createReminder)
struct SiriCreateReminder {
    static let title: LocalizedStringResource = "Создать напоминание"

    var title: String
    var list: SiriReminderList?
    var note: AttributedString?
    var isFlagged: Bool?
    var images: [IntentFile]
    var tags: Set<String>
    var urls: [URL]
    var dueDate: DateComponents?
    var recurrence: Calendar.RecurrenceRule?
    var locationTrigger: SiriReminderPlace?
    var section: SiriReminderSection?

    @MainActor
    func perform() async throws -> some ReturnsValue<SiriReminder> {
        guard images.isEmpty else { throw SiriError(String(localized: "Такие вложения здесь не хранятся.")) }
        let store = await ReminderSiri.store()
        guard let home = (list?.id ?? section?.list.id).flatMap(store.list) ?? store.defaultList else { throw SiriError(String(localized: "Список не принял изменения. Проверьте, что в нём можно писать.")) }
        var r = Reminder(accountID: home.accountID, listID: home.listID)
        r.title = title
        r.notes = SiriTalk.plain(note)
        r.flagged = isFlagged ?? false
        r.tags = tags.sorted()
        ReminderSiri.put(urls, into: &r)
        if let due = dueDate.flatMap(SiriTalk.due) { (r.due, r.dueAllDay) = due }
        if let recurrence {
            r.rrule = try ReminderSiri.rule(recurrence)
            // What repeats has to begin some day.
            if r.due == nil { (r.due, r.dueAllDay) = (Calendar.current.startOfDay(for: .now), true) }
        }
        r.place = try locationTrigger.map(ReminderSiri.place)
        let saved = try await ReminderSiri.save(r)
        if let section, section.list.id == home.id { ReminderExtras.shared.place(saved.id, in: section.id) }
        return .result(value: try ReminderSiri.entity(saved))
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .reminders.updateReminder)
struct SiriUpdateReminder {
    static let title: LocalizedStringResource = "Изменить напоминание"

    var target: SiriReminder
    var title: String?
    var note: AttributedString?
    var tags: Set<String>?
    var urls: [URL]?
    var dueDate: DateComponents?
    var recurrence: Calendar.RecurrenceRule?
    var isCompleted: Bool?
    var isFlagged: Bool?
    var list: SiriReminderList?
    var locationTrigger: SiriReminderPlace?

    @MainActor
    func perform() async throws -> some ReturnsValue<SiriReminder> {
        let store = await ReminderSiri.store()
        guard let was = store.reminder(id: target.id) else { throw ReminderSiri.gone() }
        var r = was
        if let title { r.title = title }
        if let note { r.notes = SiriTalk.plain(note) }
        if let tags { r.tags = tags.sorted() }
        if let urls { ReminderSiri.put(urls, into: &r) }
        if let due = dueDate.flatMap(SiriTalk.due) { (r.due, r.dueAllDay) = due }
        if let recurrence { r.rrule = try ReminderSiri.rule(recurrence) }
        if let isFlagged { r.flagged = isFlagged }
        if let locationTrigger { r.place = try ReminderSiri.place(locationTrigger) }
        if let to = list.flatMap({ store.list($0.id) }), to.id != was.listKey {
            let before = Set(store.items.map(\.id))
            (r.accountID, r.listID) = (to.accountID, to.listID)
            try SiriTalk.check(await store.move(r, fromList: was.listKey))
            guard let moved = store.items.first(where: { $0.listKey == to.id && !before.contains($0.id) }) else { throw ReminderSiri.gone() }
            r = moved
        } else if r != was {
            r = try await ReminderSiri.save(r)
        }
        guard let isCompleted, isCompleted != r.completed else { return .result(value: try ReminderSiri.entity(r)) }
        await store.toggle(r).value
        // One that repeats goes on to its next turn.
        return .result(value: try ReminderSiri.entity(store.reminder(id: r.id) ?? r))
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .reminders.deleteReminders)
struct SiriDeleteReminders: DeleteIntent {
    static let title: LocalizedStringResource = "Удалить напоминание"

    var entities: [SiriReminder]

    @MainActor
    func perform() async throws -> some IntentResult {
        let store = await ReminderSiri.store()
        let found = entities.compactMap { store.reminder(id: $0.id) }
        guard !found.isEmpty else { throw ReminderSiri.gone() }
        try await requestConfirmation(conditions: [], actionName: .custom(acceptLabel: "Удалить", acceptAlternatives: [], denyLabel: "Отмена", denyAlternatives: [], destructive: true),
                                      dialog: "\(String(localized: "Удалить «\(found.map(\.title).joined(separator: ", "))»?"))")
        for r in found { store.delete(r) }
        return .result()
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .reminders.createList)
struct SiriCreateReminderList {
    static let title: LocalizedStringResource = "Создать список напоминаний"

    var type: SiriListKind
    var name: String

    @MainActor
    func perform() async throws -> some ReturnsValue<SiriReminderList> {
        let store = await ReminderSiri.store(), before = Set(store.lists.map(\.id))
        try SiriTalk.check(await store.createList(name: name, rgb: [0, 0.48, 1], accountID: "local"))
        guard let made = store.lists.first(where: { !before.contains($0.id) }) else { throw SiriError(String(localized: "Список не принял изменения. Проверьте, что в нём можно писать.")) }
        return .result(value: SiriReminderList(made))
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .reminders.createSection)
struct SiriCreateReminderSection {
    static let title: LocalizedStringResource = "Новый раздел"

    var name: String
    var list: SiriReminderList

    @MainActor
    func perform() async throws -> some ReturnsValue<SiriReminderSection> {
        guard let home = await ReminderSiri.store().list(list.id) else { throw SiriError(String(localized: "Список не принял изменения. Проверьте, что в нём можно писать.")) }
        return .result(value: SiriReminderSection(ReminderExtras.shared.addSection(home.id, title: name), home))
    }
}

@available(iOS 27.0, macOS 27.0, *)
struct TodayRemindersIntent: AppIntent {
    static let title: LocalizedStringResource = "Дела на сегодня"

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[SiriReminder]> & ProvidesDialog {
        let list = ReminderSort.dueDate.sorted(await ReminderSiri.store().items.filter(SmartList.today.contains))
        return .result(value: ReminderSiri.entities(list), dialog: "\(ReminderSiri.spoken(list))")
    }
}

extension ReminderSiri {
    static func spoken(_ list: [Reminder]) -> String {
        guard !list.isEmpty else { return String(localized: "На сегодня дел нет.") }
        return String(localized: "Дел на сегодня: \(list.count). \(list.prefix(5).map(\.title).joined(separator: "; ")).")
    }
}

@available(iOS 27.0, macOS 27.0, *)
struct OpenReminderListIntent: OpenIntent {
    static let title: LocalizedStringResource = "Открыть «Напоминания»"
    static let supportedModes: IntentModes = .foreground

    @Parameter(title: "Список") var target: SiriReminderList

    @MainActor
    func perform() async throws -> some IntentResult {
        MailStore.shared.requestedTab = "reminders"
        _ = await ReminderSiri.store()
        RemindersStore.shared.wish = .list(target.id)
        return .result()
    }
}

@available(iOS 27.0, macOS 27.0, *)
struct OpenReminderIntent: OpenIntent {
    static let title: LocalizedStringResource = "Показать в Напоминаниях"
    static let supportedModes: IntentModes = .foreground

    @Parameter(title: "Напоминание") var target: SiriReminder

    @MainActor
    func perform() async throws -> some IntentResult {
        MailStore.shared.requestedTab = "reminders"
        RemindersStore.shared.pendingOpen = target.id
        return .result()
    }
}
