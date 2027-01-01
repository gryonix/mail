import Foundation
import SwiftUI
import Synchronization
import UserNotifications
#if os(iOS)
import CoreLocation
#endif

/// A list of reminders, on the device or on a server.
struct ReminderList: Identifiable, Hashable, Sendable {
    /// "account|list": unique among all lists.
    let id: String
    let accountID: String
    let listID: String
    var title: String
    var rgb: [Double]
    let accountTitle: String
    var writable: Bool

    var color: Color { Color(red: rgb[0], green: rgb[1], blue: rgb[2]) }
    var isLocal: Bool { accountID == "local" }
    /// A list of the device's Reminders app (iCloud and the other iOS accounts), read through EventKit.
    var isSystem: Bool { accountID == SystemReminders.account }
    /// The lists shown under one name: Apple's come from several accounts.
    var groupID: String { isSystem ? accountID + "|" + accountTitle : accountID }
    /// The device's first list stays; the others can be removed.
    var deletable: Bool { (isLocal && listID != "reminders") || (!isLocal && writable) }
    @MainActor var icon: String { ReminderExtras.shared.icon(id) }

    static func id(_ account: String, _ list: String) -> String { "\(account)|\(list)" }
}

enum ReminderPriority: Int, CaseIterable, Identifiable, Sendable {
    case none = 0, high = 1, medium = 5, low = 9
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .none: String(localized: "Нет")
        case .low: String(localized: "Низкий")
        case .medium: String(localized: "Средний")
        case .high: String(localized: "Высокий")
        }
    }
    /// The exclamation marks Reminders draws before the title.
    var marks: String {
        switch self {
        case .none: ""
        case .low: "!"
        case .medium: "!!"
        case .high: "!!!"
        }
    }
    static var choosable: [ReminderPriority] { [.none, .low, .medium, .high] }
}

/// One reminder, and the draft the editor works on.
struct Reminder: Identifiable, Hashable, Sendable {
    var id: String { href.isEmpty ? draftID : "\(accountID)|\(listID)|\(href)" }
    var draftID = UUID().uuidString
    var accountID: String
    var listID: String
    var uid = ""
    var href = ""
    var etag = ""
    var title = ""
    var notes = ""
    var url = ""
    var due: Date?
    /// Only a day is due.
    var dueAllDay = false
    var timeZone = TimeZone.current.identifier
    var completed = false
    var completedAt: Date?
    var priority = ReminderPriority.none
    var rrule = ""
    var tags: [String] = []
    var parentUID = ""
    var flagged = false
    /// Minutes before the due time of the early alert; nil for none. The due time itself always rings.
    var alertMinutes: Int?
    /// One of Apple's lists: its early alert is kept and rung by this app.
    var ringsEarlyHere = false
    var createdAt: Date?
    /// Apple's hand-made order; 0 for none.
    var sortOrder: Int64 = 0
    /// Rings on arriving at a place or leaving it.
    var place: ReminderPlace?
    /// The person of a shared list it is given to: address and name; empty for nobody.
    var assignee = ""
    var assigneeName = ""

    var isNew: Bool { href.isEmpty }
    var listKey: String { ReminderList.id(accountID, listID) }
    var hasTime: Bool { due != nil && !dueAllDay }


    var isOverdue: Bool {
        guard let due, !completed else { return false }
        return dueAllDay ? due < Calendar.current.startOfDay(for: .now) : due < .now
    }

    init(accountID: String, listID: String) {
        self.accountID = accountID
        self.listID = listID
    }

    init(_ r: ReminderRecord) {
        accountID = r.accountId
        listID = r.listId
        uid = r.uid
        href = r.href
        etag = r.etag
        title = r.title
        notes = r.notes
        url = r.url
        due = r.hasDue ? Date(timeIntervalSince1970: TimeInterval(r.dueUnix)) : nil
        dueAllDay = r.dueAllDay
        timeZone = r.timeZone.isEmpty ? TimeZone.current.identifier : r.timeZone
        completed = r.completed
        completedAt = r.completedUnix > 0 ? Date(timeIntervalSince1970: TimeInterval(r.completedUnix)) : nil
        priority = ReminderPriority(rawValue: Int(r.priority)) ?? .none
        rrule = r.rrule
        tags = r.tags
        parentUID = r.parentUid
        flagged = r.flagged
        alertMinutes = r.alarmMinutes >= 0 ? Int(r.alarmMinutes) : nil
        createdAt = r.createdUnix > 0 ? Date(timeIntervalSince1970: TimeInterval(r.createdUnix)) : nil
        sortOrder = r.sortOrder
        place = r.hasPlace ? ReminderPlace(title: r.placeTitle, latitude: r.placeLatitude, longitude: r.placeLongitude,
                                           radius: r.placeRadius, leaving: r.placeLeaving) : nil
        assignee = r.assignee
        assigneeName = r.assigneeName
    }

    /// As Microsoft To Do can hold it: no place, no person, a flag as high priority, and an hour only as an alert.
    var forToDo: Reminder {
        var r = self
        r.place = nil
        r.assignee = ""; r.assigneeName = ""
        if r.flagged { r.flagged = false; if r.priority == .none { r.priority = .high } }
        if r.hasTime, r.alertMinutes == nil { r.alertMinutes = 0 }
        return r
    }

    var input: ReminderInput {
        ReminderInput(
            listId: listID, href: href, etag: etag, uid: uid, title: title, notes: notes, url: url,
            hasDue: due != nil, dueUnix: Int64(due?.timeIntervalSince1970 ?? 0), dueAllDay: dueAllDay,
            timeZone: timeZone, completed: completed, priority: UInt32(priority.rawValue), rrule: rrule,
            tags: tags, parentUid: parentUID, flagged: flagged, alarmMinutes: Int32(alertMinutes ?? -1),
            sortOrder: sortOrder, hasPlace: place != nil, placeTitle: place?.title ?? "",
            placeLatitude: place?.latitude ?? 0, placeLongitude: place?.longitude ?? 0,
            placeRadius: place?.radius ?? 100, placeLeaving: place?.leaving ?? false,
            assignee: assignee, assigneeName: assigneeName,
            completedUnix: completed ? Int64(completedAt?.timeIntervalSince1970 ?? 0) : 0,
            createdUnix: Int64(createdAt?.timeIntervalSince1970 ?? 0))
    }

    /// The repeat in words, as the row shows it after the date ("Weekly").
    var repeatText: String { rrule.isEmpty ? "" : ReminderRepeat(rrule: rrule).title }

    /// "Today", "Tomorrow", "Mon, 14 Dec", with the time when it has one.
    var dueText: String {
        guard let due else { return "" }
        let cal = Calendar.current
        let day: String
        if cal.isDateInToday(due) { day = String(localized: "Сегодня") }
        else if cal.isDateInTomorrow(due) { day = String(localized: "Завтра") }
        else if cal.isDateInYesterday(due) { day = String(localized: "Вчера") }
        else { day = due.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)) }
        return dueAllDay ? day : day + ", " + due.formatted(.dateTime.hour().minute())
    }

    /// "Today, 15:00", "Yesterday, 23:10", or the date and time, as Apple's Completed list writes them.
    static func dayAndTime(_ d: Date) -> String {
        let cal = Calendar.current
        let time = d.formatted(.dateTime.hour().minute())
        if cal.isDateInToday(d) { return String(localized: "Сегодня") + ", " + time }
        if cal.isDateInYesterday(d) { return String(localized: "Вчера") + ", " + time }
        return d.formatted(date: .numeric, time: .shortened)
    }

    /// Only the day, for the chip: "Today", "Tomorrow", "Mon, 14 Dec".
    var dueDayText: String {
        guard let due else { return "" }
        let cal = Calendar.current
        if cal.isDateInToday(due) { return String(localized: "Сегодня") }
        if cal.isDateInTomorrow(due) { return String(localized: "Завтра") }
        if cal.isDateInYesterday(due) { return String(localized: "Вчера") }
        return due.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }
}

/// A place a reminder rings at, as Apple's Reminders keeps it.
struct ReminderPlace: Hashable, Sendable {
    var title: String
    var latitude: Double
    var longitude: Double
    var radius: Double = 150
    var leaving = false
}

/// How the reminders of a list are ordered, per list, as in Apple's "Sort By".
enum ReminderSort: String, CaseIterable, Identifiable {
    case manual, dueDate, created, priority, title
    var id: String { rawValue }
    var title: String {
        switch self {
        case .manual: String(localized: "Вручную")
        case .dueDate: String(localized: "Дата исполнения")
        case .created: String(localized: "Дата создания")
        case .priority: String(localized: "Приоритет")
        case .title: String(localized: "Название")
        }
    }

    func sorted(_ items: [Reminder]) -> [Reminder] {
        items.sorted { a, b in
            switch self {
            case .manual:
                let x = a.sortOrder == 0 ? Int64.max : a.sortOrder, y = b.sortOrder == 0 ? Int64.max : b.sortOrder
                if x != y { return x < y }
                return (a.createdAt ?? .distantPast) < (b.createdAt ?? .distantPast)
            case .dueDate:
                return (a.due ?? .distantFuture, a.title) < (b.due ?? .distantFuture, b.title)
            case .created:
                return (a.createdAt ?? .distantPast) > (b.createdAt ?? .distantPast)
            case .priority:
                let rank = { (p: ReminderPriority) -> Int in p == .none ? 10 : p.rawValue }
                return (rank(a.priority), a.title) < (rank(b.priority), b.title)
            case .title:
                return a.title.localizedStandardCompare(b.title) == .orderedAscending
            }
        }
    }
}

/// The repeats Apple's Reminders offers, read from and written to an iCalendar rule.
/// The end of the repeat (`UNTIL`) is kept apart and stays when the kind changes.
enum ReminderRepeat: String, CaseIterable, Identifiable {
    case never, daily, weekdays, weekends, weekly, biweekly, monthly, quarterly, halfYearly, yearly, other
    var id: String { rawValue }

    static let menu: [ReminderRepeat] = [.daily, .weekdays, .weekends, .weekly, .monthly, .yearly]
    static let details: [ReminderRepeat] = [.daily, .weekdays, .weekends, .weekly, .biweekly, .monthly, .quarterly, .halfYearly, .yearly]

    var title: String {
        switch self {
        case .never: String(localized: "Никогда")
        case .daily: String(localized: "Ежедневно")
        case .weekdays: String(localized: "По будням")
        case .weekends: String(localized: "По выходным")
        case .weekly: String(localized: "Еженедельно")
        case .biweekly: String(localized: "Раз в 2 недели")
        case .monthly: String(localized: "Ежемесячно")
        case .quarterly: String(localized: "Раз в 3 месяца")
        case .halfYearly: String(localized: "Раз в 6 месяцев")
        case .yearly: String(localized: "Ежегодно")
        case .other: String(localized: "Другое")
        }
    }

    var rule: String {
        switch self {
        case .never, .other: ""
        case .daily: "FREQ=DAILY"
        case .weekdays: "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR"
        case .weekends: "FREQ=WEEKLY;BYDAY=SA,SU"
        case .weekly: "FREQ=WEEKLY"
        case .biweekly: "FREQ=WEEKLY;INTERVAL=2"
        case .monthly: "FREQ=MONTHLY"
        case .quarterly: "FREQ=MONTHLY;INTERVAL=3"
        case .halfYearly: "FREQ=MONTHLY;INTERVAL=6"
        case .yearly: "FREQ=YEARLY"
        }
    }

    init(rrule: String) {
        let core = ReminderRepeat.parts(rrule).filter { !$0.hasPrefix("UNTIL=") && !$0.hasPrefix("WKST=") }.sorted()
        if core.isEmpty { self = .never; return }
        self = ReminderRepeat.allCases.first { kind in
            kind != .never && kind != .other && ReminderRepeat.parts(kind.rule).sorted() == core
        } ?? .other
    }

    static func parts(_ rule: String) -> [String] {
        rule.uppercased().split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && $0 != "INTERVAL=1" }
    }

    /// The day the repeat ends, from `UNTIL`.
    static func until(_ rrule: String) -> Date? {
        guard let v = parts(rrule).first(where: { $0.hasPrefix("UNTIL=") })?.dropFirst(6) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        for format in ["yyyyMMdd'T'HHmmss'Z'", "yyyyMMdd'T'HHmmss", "yyyyMMdd"] {
            f.dateFormat = format
            if let d = f.date(from: String(v)) { return d }
        }
        return nil
    }

    /// `rrule` with its end set to the close of `day`, or taken away.
    static func with(_ rrule: String, until day: Date?) -> String {
        var p = rrule.split(separator: ";").map(String.init).filter { !$0.uppercased().hasPrefix("UNTIL=") && !$0.uppercased().hasPrefix("COUNT=") }
        guard !p.isEmpty else { return "" }
        if let day {
            let end = Calendar.current.date(bySettingHour: 23, minute: 59, second: 59, of: day) ?? day
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
            p.append("UNTIL=" + f.string(from: end))
        }
        return p.joined(separator: ";")
    }
}

extension Reminder {
    /// The kind of repeat; choosing one keeps the end day.
    var repeatKind: ReminderRepeat {
        get { ReminderRepeat(rrule: rrule) }
        set {
            guard newValue != .other else { return }
            rrule = newValue == .never ? "" : ReminderRepeat.with(newValue.rule, until: ReminderRepeat.until(rrule))
        }
    }

    var repeatEnd: Date? {
        get { ReminderRepeat.until(rrule) }
        set { rrule = ReminderRepeat.with(rrule, until: newValue) }
    }
}

/// The smart lists on top of Reminders' first screen.
enum SmartList: String, CaseIterable, Identifiable, Codable {
    case today, scheduled, all, flagged, urgent, completed, assigned
    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: String(localized: "Сегодня")
        case .scheduled: String(localized: "По расписанию")
        case .all: String(localized: "Все")
        case .flagged: String(localized: "С флажком")
        case .urgent: String(localized: "Срочные")
        case .completed: String(localized: "Завершённые")
        case .assigned: String(localized: "Назначено мне")
        }
    }

    var symbol: String {
        switch self {
        case .today: "calendar"
        case .scheduled: "calendar.badge.clock"
        case .all: "tray.fill"
        case .flagged: "flag.fill"
        case .urgent: "alarm.fill"
        case .completed: "checkmark"
        case .assigned: "person.fill"
        }
    }

    var color: Color {
        switch self {
        case .today: .blue
        case .scheduled: .red
        case .all: .gray
        case .flagged: .orange
        case .urgent: .pink
        case .completed: .gray.opacity(0.7)
        case .assigned: .green
        }
    }

    @MainActor func contains(_ r: Reminder) -> Bool {
        let cal = Calendar.current
        switch self {
        case .today:
            guard !r.completed, let due = r.due else { return false }
            return cal.isDateInToday(due) || r.isOverdue
        case .scheduled: return !r.completed && r.due != nil
        case .all: return !r.completed
        case .flagged: return !r.completed && r.flagged
        case .urgent: return !r.completed && ReminderExtras.shared.isUrgent(r.id)
        case .completed: return r.completed
        case .assigned: return !r.completed && RemindersStore.shared.isMine(r)
        }
    }
}

/// The reminders of the device and of the accounts that have them on. They are
/// read from what is kept, drawn at once, and refreshed from the servers after.
@Observable @MainActor
final class RemindersStore {
    static let shared = RemindersStore()
    @ObservationIgnored private let versions = OwnVersions()

    /// The lists that are switched on, and their reminders: what every screen, alert and calendar goes by.
    private(set) var lists: [ReminderList] = []
    private(set) var items: [Reminder] = [] { didSet { DayBrief.changed() } }
    /// With those that are switched off: for the screen that switches them, and for what must not lose or
    /// double anything (the transfer to another device).
    private(set) var allLists: [ReminderList] = []
    var allItems: [Reminder] { items + itemsOff }
    /// The reminders of the lists that are off.
    @ObservationIgnored private var itemsOff: [Reminder] = []
    /// Lists switched off in Edit on the first screen ("account|list"). Those of the Reminders app are
    /// kept by `SystemReminders.hiddenLists`, which the import from Apple writes too.
    private(set) var switchedOff: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "remindersListsOff") ?? []) {
        didSet { UserDefaults.standard.set(switchedOff.sorted(), forKey: "remindersListsOff") }
    }
    private(set) var loaded = false
    /// Rows just ticked off: they stay on screen a moment, as in Apple's Reminders, then go.
    private(set) var lingering: Set<String> = []
    /// Per list: how it is sorted and whether done ones show ("account|list" or "smart.<name>").
    var sorts: [String: ReminderSort] {
        didSet { UserDefaults.standard.set(sorts.mapValues(\.rawValue), forKey: "remindersSorts") }
    }
    var completedShown: Set<String> {
        didSet { UserDefaults.standard.set(Array(completedShown), forKey: "remindersShowCompleted") }
    }
    /// Smart lists switched off in Edit on the first screen.
    var hiddenSmart: Set<String> {
        didSet { UserDefaults.standard.set(Array(hiddenSmart), forKey: "remindersHiddenSmart") }
    }
    /// The person's own order of lists on the first screen.
    var listOrder: [String] {
        didSet { UserDefaults.standard.set(listOrder, forKey: "remindersListOrder") }
    }
    /// A reminder whose banner was tapped: the calendar opens Reminders on it.
    var pendingOpen: String?
    /// What the menu of the tab asked for.
    enum Wish: Equatable { case newList, show(SmartList), list(String) }
    var wish: Wish?
    /// The list (its key) that should open with a new row being typed: the first screen's plus.
    var newRowRequest: String?
    /// A reminder whose details should open once its list is on screen.
    var detailRequest: String?
    /// What went wrong with a change; the screens show it once and clear it.
    var notice: String?
    /// Per list on a server: the people it is shared with, and whether it is somebody else's list.
    private(set) var sharing: [String: CalendarSharing] = [:]
    @ObservationIgnored private var syncing = false

    /// Whether reminders with a due day are also drawn in the calendar.
    var showInCalendar: Bool {
        didSet {
            UserDefaults.standard.set(showInCalendar, forKey: "remindersInCalendar")
            CalendarStore.shared.remindersChanged()
        }
    }

    /// The settings came from another device: what was read at launch is read again.
    func adoptSettings() {
        let d = UserDefaults.standard
        showInCalendar = d.object(forKey: "remindersInCalendar") as? Bool ?? true
        sorts = ((d.dictionary(forKey: "remindersSorts") as? [String: String]) ?? [:]).compactMapValues(ReminderSort.init(rawValue:))
        completedShown = Set(d.stringArray(forKey: "remindersShowCompleted") ?? [])
        hiddenSmart = Set(d.stringArray(forKey: "remindersHiddenSmart") ?? [])
        listOrder = d.stringArray(forKey: "remindersListOrder") ?? []
    }

    init() {
        let d = UserDefaults.standard
        showInCalendar = d.object(forKey: "remindersInCalendar") as? Bool ?? true
        sorts = ((d.dictionary(forKey: "remindersSorts") as? [String: String]) ?? [:]).compactMapValues(ReminderSort.init(rawValue:))
        completedShown = Set(d.stringArray(forKey: "remindersShowCompleted") ?? [])
        hiddenSmart = Set(d.stringArray(forKey: "remindersHiddenSmart") ?? [])
        listOrder = d.stringArray(forKey: "remindersListOrder") ?? []
    }

    func sort(for key: String) -> ReminderSort { sorts[key] ?? (key.hasPrefix("smart.") ? .dueDate : .manual) }

    /// The lists in the person's order: the ones they placed first, the rest as they came.
    var orderedLists: [ReminderList] { ordered(lists) }

    private func ordered(_ lists: [ReminderList]) -> [ReminderList] {
        lists.sorted { a, b in
            let x = listOrder.firstIndex(of: a.id) ?? Int.max, y = listOrder.firstIndex(of: b.id) ?? Int.max
            return x < y
        }
    }

    /// "Assigned to Me" is there only once some list is shared, as in Apple's Reminders.
    var visibleSmart: [SmartList] {
        let shared = lists.contains { isShared($0) }
        return SmartList.allCases.filter { !hiddenSmart.contains($0.rawValue) && ($0 != .assigned || shared) && ($0 != .urgent || Newer.system) }
    }

    private struct Source: Sendable {
        let id: String
        let title: String
    }

    /// The app's own lists, switched off in the Settings app by whoever uses only their accounts' lists.
    static var ownOn: Bool { UserDefaults.standard.object(forKey: "ownRemindersOn") as? Bool ?? true }

    private var sources: [Source] {
        (Self.ownOn ? [Source(id: "local", title: OwnPart.reminders.name)] : [])
            + MailStore.shared.allAccounts.filter(\.useReminders).map { Source(id: $0.id, title: MailStore.shared.name(of: $0)) }
    }

    // MARK: Reading

    /// What is kept first; then, with `network`, what the servers say now.
    /// `whole`: every reminder of the system, not only what changed there; nil when the last such reading is not of this minute.
    func reload(network: Bool = true, whole: Bool? = nil) async {
        // At a cold start the mailboxes may not be read yet: without them their reminders would look
        // deleted, and their alerts would be taken back.
        if MailStore.shared.allAccounts.isEmpty { MailStore.shared.loadAccounts() }
        // The Settings app may have turned them.
        if ownListsOn != Self.ownOn { ownListsOn = Self.ownOn }
        if systemListsOn != SystemReminders.wanted { systemListsOn = SystemReminders.wanted }
        let sources = self.sources
        let engine = MailStore.shared.engine
        let kept = await Task.detached(priority: .userInitiated) { () -> ([ReminderList], [Reminder]) in
            Self.read(sources: sources, engine: engine)
        }.value
        let system = await SystemReminders.read(whole: whole ?? (SystemReminders.wholeRead.map { $0 < .now.addingTimeInterval(-60) } ?? true))
        apply((kept.0 + system.0, kept.1 + system.1))
        guard network, !syncing else { return }
        syncing = true
        await PendingTicks.shared.retry()
        defer { syncing = false }
        let fresh = await Task.detached(priority: .utility) { () -> ([ReminderList], [Reminder]) in
            var lists: [ReminderList] = [], items: [Reminder] = []
            for s in sources where s.id != "local" {
                _ = try? await engine.calendarSyncCalendars(accountId: s.id)
                let ids = ((try? engine.calendarCachedCalendars(accountId: s.id)) ?? []).filter(\.todos).map(\.id)
                _ = try? await engine.reminderSync(accountId: s.id, listIds: ids)
            }
            (lists, items) = Self.read(sources: sources, engine: engine)
            return (lists, items)
        }.value
        let systemNow = await SystemReminders.read(whole: false)
        apply((fresh.0 + systemNow.0, fresh.1 + systemNow.1))
    }

    nonisolated private static func read(sources: [Source], engine: MailEngine) -> ([ReminderList], [Reminder]) {
        var lists: [ReminderList] = [], items: [Reminder] = []
        for s in sources {
            if s.id == "local" { _ = try? engine.reminderCached(accountId: "local", listIds: []) }
            let found = ((try? engine.calendarCachedCalendars(accountId: s.id)) ?? []).filter(\.todos)
            for c in found {
                let key = ReminderList.id(s.id, c.id)
                lists.append(ReminderList(
                    id: key, accountID: s.id, listID: c.id,
                    title: CalendarOverrides.title("rem|" + key) ?? (s.id == "local" && c.id == "reminders" ? String(localized: "Напоминания") : c.name),
                    rgb: CalendarOverrides.rgb("rem|" + key) ?? CalendarStore.rgb(hex: c.colorHex),
                    accountTitle: s.title, writable: !c.readOnly))
            }
            let records = (try? engine.reminderCached(accountId: s.id, listIds: found.map(\.id))) ?? []
            items += records.map(Reminder.init)
        }
        return (lists, items)
    }

    private func apply(_ result: ([ReminderList], [Reminder])) {
        for list in result.0 where list.isSystem && sharing[list.id] != SystemReminders.sharing[list.listID] { sharing[list.id] = SystemReminders.sharing[list.listID] }
        let known = Set(sharing.keys)
        if result.0.contains(where: { !$0.isLocal && !$0.isSystem && !known.contains($0.id) }) {
            let remote = result.0.filter { !$0.isLocal && !$0.isSystem && !known.contains($0.id) }
            Task { for l in remote { await refreshSharing(l) } }
        }
        let all = result.1.filter { !PendingDeletes.shared.hides($0) }.map { PendingTicks.shared.shown($0) }
        // Read again and found the same: no screen or widget has to be made anew.
        if loaded, allLists == result.0, lists == allLists.filter(isOn), Self.same(allItems, all) { return ReminderNotifier.reschedule(items) }
        allLists = result.0
        showSwitchedOn(all)
        loaded = true
        ReminderNotifier.reschedule(items)
        CalendarStore.shared.remindersChanged()
    }

    private static func same(_ a: [Reminder], _ b: [Reminder]) -> Bool {
        // Every reading gives a new draft id; it says nothing about the reminder.
        func plain(_ all: [Reminder]) -> [String: Reminder] {
            Dictionary(all.map { r in var x = r; x.draftID = ""; return (r.id, x) }) { x, _ in x }
        }
        return a.count == b.count && plain(a) == plain(b)
    }

    // MARK: Lists on and off

    func isOn(_ list: ReminderList) -> Bool {
        list.isSystem ? !SystemReminders.hiddenLists.contains(list.listID) : !switchedOff.contains(list.id)
    }

    /// Switches lists on or off. An own list that is off keeps everything in it; it is not shown and does not ring.
    func setOn(_ which: [ReminderList], _ on: Bool) {
        for list in which {
            if list.isSystem {
                if on { SystemReminders.hiddenLists.remove(list.listID) } else { SystemReminders.hiddenLists.insert(list.listID) }
            } else if on { switchedOff.remove(list.id) } else { switchedOff.insert(list.id) }
        }
        showSwitchedOn(allItems)
        ReminderNotifier.reschedule(items)
        CalendarStore.shared.remindersChanged()
        // What was left out while it was off is read now.
        Task { await reload(network: false) }
    }

    /// A list that is only a copy of another: the reminders would stand and ring twice.
    func hideCopy(_ key: String) { switchedOff.insert(key) }

    private func showSwitchedOn(_ all: [Reminder]) {
        lists = allLists.filter(isOn)
        NoticeIcon.keep(Dictionary(allLists.map { ($0.id, $0.rgb) }) { a, _ in a })
        let on = Set(lists.map(\.id))
        items = all.filter { on.contains($0.listKey) }
        itemsOff = all.filter { !on.contains($0.listKey) }
        SpotlightIndex.changed()
    }

    /// Where lists come from, for the switches: the device first, then the Reminders app, then the accounts.
    /// The first two are there also when they are switched off as a whole.
    struct ListSource: Identifiable {
        let id: String
        let title: String
        var lists: [ReminderList]
        var on: Bool
    }

    var listSources: [ListSource] {
        var out: [ListSource] = [ListSource(id: "local", title: OwnPart.reminders.name, lists: [], on: ownListsOn)]
        for list in ordered(allLists).sorted(by: { $0.isSystem && !$1.isSystem }) {
            if let i = out.firstIndex(where: { $0.id == list.groupID }) { out[i].lists.append(list) }
            else { out.append(ListSource(id: list.groupID, title: list.accountTitle, lists: [list], on: true)) }
        }
        for i in out.indices where out[i].on && !out[i].lists.isEmpty { out[i].on = out[i].lists.contains(where: isOn) }
        return out
    }

    /// The same two switches the Settings app has.
    private(set) var ownListsOn = RemindersStore.ownOn
    private(set) var systemListsOn = SystemReminders.wanted

    /// The lasting access to Apple's Reminders.
    func setSystem(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "remindersUseSystem")
        systemListsOn = on
        Task { await reload(network: false) }
    }

    func setOn(_ source: ListSource, _ on: Bool) {
        let d = UserDefaults.standard
        if source.id == "local" { d.set(on, forKey: "ownRemindersOn"); ownListsOn = on }
        // Back on with every list off would show nothing: they come back with it. Off as a whole, the app's own
        // keep which of them were on.
        let whole = source.id == "local"
        if on ? !source.lists.contains(where: isOn) : !whole { setOn(source.lists, on) } else { Task { await reload(network: false) } }
    }

    /// The person moved a list among those of its source.
    func moveLists(of source: ListSource, from: IndexSet, to: Int) {
        var moved = source.lists.map(\.id)
        moved.move(fromOffsets: from, toOffset: to)
        var next = moved.makeIterator()
        let mine = Set(moved)
        listOrder = ordered(allLists).map { mine.contains($0.id) ? next.next() ?? $0.id : $0.id }
    }

    func list(_ key: String) -> ReminderList? { lists.first { $0.id == key } }

    @ObservationIgnored private var pendingReload: Task<Void, Never>?
    /// Something changed in the device's Reminders (a sync, another app, this app's own change).
    func reloadSoon(told: Bool = true) {
        if told { OwnCloud.shared.changed() }
        pendingReload?.cancel()
        pendingReload = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await reload(network: false, whole: false)
            readWholeSoon()
        }
    }

    @ObservationIgnored private var wholeReload: Task<Void, Never>?
    /// Once it has been quiet for a while, however much changed.
    private func readWholeSoon() {
        guard systemListsOn else { return }
        wholeReload?.cancel()
        wholeReload = Task {
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            await reload(network: false, whole: true)
        }
    }

    private var settingsKey: String {
        let d = UserDefaults.standard
        return "\(Self.ownOn)|\(SystemReminders.wanted)|\(CalendarStore.ownOn)|\(d.object(forKey: "calendarUseSystem") as? Bool ?? false)"
    }

    /// The switches of the Settings app: the device's lists, the app's own lists and calendars.
    func watchSettings() async {
        var seen = settingsKey
        for await _ in NotificationCenter.default.notifications(named: UserDefaults.didChangeNotification) {
            let now = settingsKey
            guard now != seen else { continue }
            seen = now
            await reload(network: false)
            CalendarStore.shared.settingsChanged()
        }
    }

    // MARK: Shared lists

    /// The calendar store's name of a list's collection on its server.
    static func davID(_ list: ReminderList) -> String { "dav|\(list.accountID)|\(list.listID)" }

    /// The list is shared: with people, or by somebody with this account.
    func isShared(_ list: ReminderList) -> Bool {
        guard let s = sharing[list.id] else { return false }
        return s.sharedWithMe || !s.people.isEmpty
    }

    /// The people a reminder of this list can be given to: those it is shared with, and its owner.
    func people(of list: ReminderList) -> [CalendarSharee] {
        guard let s = sharing[list.id] else { return [] }
        var out = s.people.filter { $0.status != "declined" && $0.status != "invalid" }
        if s.sharedWithMe, !s.owner.isEmpty, !out.contains(where: { $0.address.caseInsensitiveCompare(s.owner) == .orderedSame }) {
            out.insert(CalendarSharee(address: s.owner, name: "", status: "accepted", readOnly: false), at: 0)
        }
        return out
    }

    /// Ask the server again who a list is shared with.
    @discardableResult
    func refreshSharing(_ list: ReminderList) async -> CalendarSharing? {
        guard !list.isLocal, !list.isSystem else { return nil }
        let info = await CalendarStore.shared.sharing(of: Self.davID(list))
        if let info { sharing[list.id] = info }
        return info
    }

    func share(_ list: ReminderList, with address: String, readOnly: Bool) async -> String? {
        let problem = await CalendarStore.shared.share(calendar: Self.davID(list), with: address, readOnly: readOnly)
        await refreshSharing(list)
        return problem
    }

    func unshare(_ list: ReminderList, with address: String) async -> String? {
        let problem = await CalendarStore.shared.unshare(calendar: Self.davID(list), with: address)
        await refreshSharing(list)
        return problem
    }

    /// The addresses of this device's own accounts: a reminder given to one of them is "mine".
    var myAddresses: Set<String> {
        Set(MailStore.shared.allAccounts.map { $0.email.lowercased() }.filter { !$0.isEmpty })
    }

    func isMine(_ r: Reminder) -> Bool { !r.assignee.isEmpty && myAddresses.contains(r.assignee.lowercased()) }

    var defaultList: ReminderList? {
        list("local|reminders")
            ?? SystemReminders.defaultListID.flatMap { list(ReminderList.id(SystemReminders.account, $0)) }
            ?? lists.first(where: \.writable)
    }

    /// The reminders of one list, top ones with their sub-tasks after them.
    func ordered(_ source: [Reminder]) -> [(reminder: Reminder, level: Int)] {
        let uids = Set(source.map(\.uid))
        let tops = source.filter { $0.parentUID.isEmpty || !uids.contains($0.parentUID) }
        var out: [(Reminder, Int)] = []
        for t in tops {
            out.append((t, 0))
            for child in source where child.parentUID == t.uid && !t.uid.isEmpty { out.append((child, 1)) }
        }
        return out
    }

    func items(in list: ReminderList, showCompleted: Bool) -> [Reminder] {
        items.filter { $0.listKey == list.id && (showCompleted || !$0.completed || lingering.contains($0.id)) }
    }

    /// The rows of a list in its order, sub-tasks under their parent.
    func rows(in list: ReminderList) -> [(reminder: Reminder, level: Int)] {
        let shown = items(in: list, showCompleted: completedShown.contains(list.id))
        return ordered(sort(for: list.id).sorted(shown))
    }

    /// Whether a list has only done reminders left (the "All Reminders Completed" line).
    func allDone(in list: ReminderList) -> Bool {
        let mine = items.filter { $0.listKey == list.id }
        return !mine.isEmpty && mine.allSatisfy(\.completed)
    }

    /// Puts `moving` at `index` among `visible` (manual order), numbering only what has to change.
    func reorder(_ visible: [Reminder], from source: IndexSet, to destination: Int) {
        var list = visible
        list.move(fromOffsets: source, toOffset: destination)
        var changed: [Reminder] = []
        for (i, r) in list.enumerated() {
            let order = Int64(i + 1) * 1024
            if r.sortOrder != order {
                var x = r
                x.sortOrder = order
                replace(x, oldID: r.id)
                changed.append(x)
            }
        }
        Task {
            for r in changed { if let m = await save(r) { notice = m; break } }
        }
    }

    func count(_ smart: SmartList) -> Int { items.filter(smart.contains).count }
    func count(_ list: ReminderList) -> Int { items.filter { $0.listKey == list.id && !$0.completed }.count }

    // MARK: Changing

    /// Saves a new reminder or a changed one. Nil when it worked, else what to tell.
    @discardableResult
    func save(_ r: Reminder) async -> String? {
        if r.accountID == SystemReminders.account {
            do {
                let saved = try SystemReminders.save(r)
                ReminderExtras.shared.rename(r.id, to: saved.id)
                changedByHand(saved, oldID: r.id)
                replace(saved, oldID: r.id)
                ReminderNotifier.reschedule(items)
                CalendarStore.shared.remindersChanged()
                return nil
            } catch {
                await reload(network: false)
                return String(localized: "Список не принял изменения. Проверьте, что в нём можно писать.")
            }
        }
        do {
            let saved = try await write(r)
            PendingDeletes.shared.forget(saved)
            ReminderExtras.shared.rename(r.id, to: saved.id)
            changedByHand(saved, oldID: r.id)
            replace(saved, oldID: r.id)
            ReminderNotifier.reschedule(items)
            CalendarStore.shared.remindersChanged()
            return nil
        } catch {
            await reload(network: false)
            return Self.explain(error)
        }
    }

    private func write(_ r: Reminder) async throws -> Reminder {
        let engine = MailStore.shared.engine
        let account = r.accountID
        return try await inTurn(r) { etag in
            var r = r
            r.etag = etag
            let saved = Reminder(try await engine.reminderSave(accountId: account, input: r.input))
            Self.tellNear(account)
            return saved
        }
    }

    /// Saved in the editor: what it says now counts, not what it was put off to before.
    private func changedByHand(_ r: Reminder, oldID: String) {
        if let waiting = PendingTicks.shared.items.first(where: { $0.until != nil && $0.href == r.href && $0.list == r.listID && $0.account == r.accountID }) {
            PendingTicks.shared.drop(waiting)
        }
        ReminderSnoozes.forget(oldID)
        #if os(iOS)
        AnsweredRings.forget(r)
        #endif
    }

    /// Changes of one reminder one after another: a second touch before the first has reached the server
    /// must not look like a change made on another device (`OwnVersions`).
    private func inTurn(_ r: Reminder, _ work: @escaping @MainActor (String) async throws -> Reminder) async throws -> Reminder {
        guard !r.href.isEmpty else { return try await work(r.etag) }
        let key = OwnVersions.key(r.accountID, r.listID, r.href)
        let result: Result<Reminder, any Error> = await versions.turn(key) {
            let etag = self.versions.latest(key, r.etag)
            do {
                let saved = try await work(etag)
                if saved.href == r.href { self.versions.wrote(key, over: etag, now: saved.etag) }
                return .success(saved)
            } catch { return .failure(error) }
        }
        return try result.get()
    }

    func settledVersion(account: String, list: String, href: String, etag: String) async -> String {
        let key = OwnVersions.key(account, list, href)
        return await versions.turn(key) { self.versions.latest(key, etag) }
    }

    /// Moves a reminder to another list: written there first, taken from the old list only when that
    /// worked, so a refusal never loses it. Nil when it worked.
    func move(_ r: Reminder, fromList key: String) async -> String? {
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return String(localized: "Список не принял изменения. Проверьте, что в нём можно писать.") }
        if parts[0] == SystemReminders.account, r.accountID == parts[0] {
            // Between Apple's lists the reminder itself goes over, with all Apple keeps about it.
            let gone = "\(key)|\(r.href)"
            ReminderExtras.shared.rename(gone, to: r.id)
            if await save(r) == nil {
                items.removeAll { $0.id == gone }
                return nil
            }
            // Another account: it goes there as a copy, as between any two others.
            ReminderExtras.shared.rename(r.id, to: gone)
        }
        var copy = r
        let old = (account: parts[0], list: parts[1], href: r.href, etag: r.etag)
        copy.href = ""; copy.etag = ""; copy.uid = ""
        if let message = await save(copy) { return message }
        let engine = MailStore.shared.engine
        do {
            if old.account == SystemReminders.account { try SystemReminders.delete(r) }
            else { try await engine.reminderDelete(accountId: old.account, listId: old.list, href: old.href,
                                                     etag: await settledVersion(account: old.account, list: old.list, href: old.href, etag: old.etag)) }
        }
        catch { await reload(network: false); return String(localized: "Напоминание скопировано в новый список, но не убрано из прежнего. Удалите его там вручную.") }
        items.removeAll { $0.id == "\(old.account)|\(old.list)|\(old.href)" }
        ReminderNotifier.reschedule(items)
        return nil
    }

    /// The task ends when the change is written.
    @discardableResult
    func toggle(_ r: Reminder) -> Task<Void, Never> {
        var shown = r
        shown.completed.toggle()
        shown.completedAt = shown.completed ? .now : nil
        replace(shown, oldID: r.id)
        CalendarStore.shared.remindersChanged()
        if shown.completed {
            // The row stays, filled in, for a moment; then it leaves the list.
            lingering.insert(r.id)
            Task {
                try? await Task.sleep(for: .milliseconds(1400))
                withAnimation(.easeInOut(duration: 0.3)) { _ = lingering.remove(r.id) }
            }
        }
        let done = shown.completed
        // Before the server is asked: the app may be put to sleep in the middle of it.
        if done { PendingTicks.shared.add(r) } else { PendingTicks.shared.forget(r) }
        #if os(iOS)
        if done { AnsweredRings.add(r) } else { AnsweredRings.forget(r) }
        #endif
        // And what is planned for it is taken back now, not when the server has answered.
        ReminderNotifier.reschedule(items)
        #if os(iOS)
        // The app may be left right after the touch.
        let keep = BackgroundTime("tick")
        #endif
        return Task {
            #if os(iOS)
            defer { keep.end() }
            #endif
            do {
                if r.accountID == SystemReminders.account {
                    let fresh = try SystemReminders.setDone(r, done)
                    try? await Task.sleep(for: .milliseconds(done ? 600 : 0))
                    if lingering.contains(r.id), fresh.id != r.id { lingering.insert(fresh.id) }
                    replace(fresh, oldID: r.id)
                    if done, !r.rrule.isEmpty { await reload(network: false) }
                    // An "urgent" one must not ring any more.
                    ReminderNotifier.reschedule(items)
                    CalendarStore.shared.remindersChanged()
                    return
                }
                let fresh: Reminder
                if done, let turn = puttingOff[r.id], let once = try? await turn.value {
                    _ = try await setDone(once, true)
                    PendingTicks.shared.forget(r)
                    await reload(network: false)
                    return
                }
                do {
                    fresh = try await setDone(r, done)
                } catch where done && PendingTicks.passes(error) {
                    // The app may have just been woken: what it knows is old, or the network is not up yet.
                    DebugLog.write("reminder tick not taken, once more: \(error)")
                    try? await Task.sleep(for: .seconds(1))
                    try await tickAgain(PendingTicks.shared.item(r) ?? .init(account: r.accountID, list: r.listID, href: r.href, due: r.due))
                    PendingTicks.shared.forget(r)
                    await reload(network: false)
                    return
                }
                if done { PendingTicks.shared.forget(r) }
                // A repeating one is not done but moved on: show what the file now says.
                try? await Task.sleep(for: .milliseconds(done ? 600 : 0))
                if lingering.contains(r.id), fresh.id != r.id { lingering.insert(fresh.id) }
                replace(fresh, oldID: r.id)
                // The turn that was done stays behind on its day.
                if done, !r.rrule.isEmpty { await reload(network: false) }
                ReminderNotifier.reschedule(items)
                CalendarStore.shared.remindersChanged()
            } catch {
                DebugLog.write("reminder tick refused: \(error)")
                if done, PendingTicks.passes(error) {
                    // It stays done here and does not ring; the server is told later (`PendingTicks`).
                    ReminderNotifier.reschedule(items)
                    CalendarStore.shared.remindersChanged()
                    PendingTicks.shared.retrySoon()
                    return
                }
                PendingTicks.shared.forget(r)
                notice = Self.explain(error)
                await reload(network: false)
            }
        }
    }

    /// Ticks off (or puts off) what the server still has undone for that turn; nothing when it is done, moved on or gone.
    func tickAgain(_ item: PendingTicks.Item) async throws {
        let known = try await MailStore.shared.engine.reminderSync(accountId: item.account, listIds: [item.list]).map(Reminder.init)
        guard let now = known.first(where: { item.covers($0) }) else { return }
        guard let until = item.until else { _ = try await setDone(now, true); return }
        let saved = try await putOff(now, until: until)
        if saved.id != now.id { ReminderExtras.shared.copy(now.id, to: saved.id) }
        // Also when it was put off to its very next turn: that one rings with its early alert again.
        if !now.rrule.isEmpty { ReminderSnoozes.forget(now.id) }
    }

    /// The reminder with its new time. Of a repeating one only this turn is put off: it becomes a reminder of its
    /// own, and the repeating one keeps its time for the turns to come.
    private func putOff(_ r: Reminder, until: Date) async throws -> Reminder {
        if let n = PendingTicks.lost, n < 0 { throw MailError.NotFound(what: "test: refused") }
        if let n = PendingTicks.lost, n > 0 { PendingTicks.lost = n - 1; throw MailError.Network(message: "test") }
        guard !r.rrule.isEmpty else {
            var moved = r
            (moved.due, moved.dueAllDay) = (until, false)
            return try await write(moved)
        }
        let engine = MailStore.shared.engine
        let key = OwnVersions.key(r.accountID, r.listID, r.href)
        let result: Result<Reminder, any Error> = await versions.turn(key) {
            let etag = self.versions.latest(key, r.etag)
            do {
                let once = Reminder(try await engine.reminderPutOffTurn(accountId: r.accountID, listId: r.listID, href: r.href, etag: etag,
                                                                       until: Int64(until.timeIntervalSince1970)))
                let series = try? engine.reminderCached(accountId: r.accountID, listIds: [r.listID]).first { $0.href == r.href }
                if let series { self.versions.wrote(key, over: etag, now: series.etag) }
                return .success(once)
            } catch { return .failure(error) }
        }
        return try result.get()
    }

    private func setDone(_ r: Reminder, _ done: Bool) async throws -> Reminder {
        if let n = PendingTicks.lost, n > 0 { PendingTicks.lost = n - 1; throw MailError.Network(message: "test") }
        let engine = MailStore.shared.engine
        return try await inTurn(r) { etag in
            let saved = Reminder(try await engine.reminderSetDone(accountId: r.accountID, listId: r.listID, href: r.href, etag: etag, done: done))
            Self.tellNear(r.accountID)
            return saved
        }
    }

    /// The devices near read the list again; the app's own reminders go there by themselves (`OwnCloud`).
    private static func tellNear(_ account: String) {
        if let address = MailStore.shared.allAccounts.first(where: { $0.id == account })?.email { InstantLink.shared.say(.reminders(address)) }
    }

    func toggleFlag(_ r: Reminder) {
        var f = r
        f.flagged.toggle()
        replace(f, oldID: r.id)
        Task { if let m = await save(f) { notice = m } }
    }

    /// Gone from every screen at once; the server is told behind it (`PendingDeletes`).
    func delete(_ r: Reminder) {
        let children = items.filter { !r.uid.isEmpty && $0.parentUID == r.uid && $0.listKey == r.listKey }
        let all = [r] + children
        let gone = Set(all.map(\.id))
        for x in all { ReminderExtras.shared.remember(x) }
        Motion.run(Motion.snappy) { items.removeAll { gone.contains($0.id) } }
        for x in all {
            // Never written anywhere yet: there is nothing to take back.
            if x.accountID == SystemReminders.account {
                do { try SystemReminders.delete(x) } catch { deleteRefused(error) }
            } else if !x.href.isEmpty {
                PendingDeletes.shared.add(x)
            }
        }
        ReminderNotifier.reschedule(items)
        CalendarStore.shared.redrawReminders()
    }

    func deleteRefused(_ error: Error) {
        notice = Self.explain(error)
        Task { await reload(network: false) }
    }

    func reminder(id: String) -> Reminder? { items.first { $0.id == id } }

    /// The same reminder once more, still to be done. Nil when it worked, else what to tell.
    func duplicate(_ r: Reminder) async -> String? {
        var copy = r
        copy.draftID = UUID().uuidString
        copy.uid = ""; copy.href = ""; copy.etag = ""
        copy.completed = false; copy.completedAt = nil; copy.createdAt = nil
        if ReminderExtras.shared.isUrgent(r.id) { ReminderExtras.shared.setUrgent(copy.id, true) }
        return await save(copy)
    }

    /// "Urgent": rings like an alarm at its time.
    func setUrgent(_ r: Reminder, _ on: Bool) {
        guard ReminderExtras.shared.isUrgent(r.id) != on else { return }
        ReminderExtras.shared.setUrgent(r.id, on)
        Task {
            #if os(iOS)
            if on { await UrgentAlarms.askIfNeeded() }
            #endif
            ReminderNotifier.reschedule(items)
        }
    }

    /// "Snooze" on the island, the wheel or a notification: moves the due time, as Apple does. The new time counts
    /// at once and is kept before the server is asked (`PendingTicks`): the old one does not ring any more.
    func snooze(id: String, until date: Date) async {
        if !loaded { await reload(network: false) }
        if let turn = puttingOff[id], let once = try? await turn.value {
            await reload(network: false)
            return await snooze(id: once.id, until: date)
        }
        guard let old = reminder(id: id) else { return }
        #if os(iOS)
        let keep = BackgroundTime("snooze")
        defer { keep.end() }
        AnsweredRings.add(old)
        #endif
        // On the full minute, as every reminder is: a server keeps no parts of a second, and the time it gives back
        // would be another one.
        let date = Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded() * 60)
        var r = old
        r.due = date
        r.dueAllDay = false
        if r.accountID == SystemReminders.account {
            if !old.rrule.isEmpty {
                do {
                    let once = try SystemReminders.putOffTurn(old, until: date)
                    ReminderExtras.shared.copy(old.id, to: once.id)
                    #if os(iOS)
                    AnsweredRings.forget(once)
                    #endif
                    await reload(network: false)
                    return
                } catch { DebugLog.write("one turn not put off: \(error)") }
                notice = String(localized: "Список не принял изменения. Проверьте, что в нём можно писать.")
                ReminderNotifier.ringAgain(r, at: date)
                return
            }
            if let m = await save(r) {
                notice = m
                ReminderNotifier.ringAgain(r, at: date)
            } else if r.ringsEarlyHere {
                // Put off, it rings once: not also as long before the new time as it did before the old one.
                ReminderSnoozes.set(old, to: date)
                ReminderNotifier.reschedule(items)
            }
            return
        }
        ReminderSnoozes.set(old, to: date)
        #if os(iOS)
        // Put off from the early alert to the very time it is due: that ring is wanted.
        AnsweredRings.forget(r)
        #endif
        let waiting = PendingTicks.shared.add(old, until: date)
        replace(r, oldID: r.id)
        ReminderNotifier.reschedule(items)
        CalendarStore.shared.remindersChanged()
        let work = Task { try await putOff(old, until: date) }
        if !old.rrule.isEmpty { puttingOff[old.id] = work }
        defer { if puttingOff[old.id] == work { puttingOff[old.id] = nil } }
        do {
            let saved = try await work.value
            if let waiting { PendingTicks.shared.drop(waiting) }
            if !old.rrule.isEmpty {
                if saved.id != r.id { ReminderExtras.shared.copy(r.id, to: saved.id) }
                ReminderSnoozes.forget(r.id)
                #if os(iOS)
                AnsweredRings.forget(saved)
                #endif
                await reload(network: false)
                return
            }
            if saved.id != r.id {
                ReminderExtras.shared.rename(r.id, to: saved.id)
                ReminderSnoozes.forget(r.id, movedTo: saved.id)
            }
            // Ticked off or put off again meanwhile: that stays.
            replace(PendingTicks.shared.shown(saved), oldID: r.id)
            ReminderNotifier.reschedule(items)
            CalendarStore.shared.remindersChanged()
        } catch {
            DebugLog.write("reminder not put off: \(error)")
            if waiting != nil, PendingTicks.passes(error) {
                PendingTicks.shared.retrySoon()
                return
            }
            // Refused: the list keeps the old time, this device rings at the new one all the same (`ReminderSnoozes`).
            if let waiting { PendingTicks.shared.drop(waiting) }
            notice = Self.explain(error)
            await reload(network: false)
        }
    }

    /// Turns of repeating reminders on their way to becoming ones of their own: pressed again meanwhile, it is that
    /// one which is meant, and not the next turn.
    @ObservationIgnored private var puttingOff: [String: Task<Reminder, any Error>] = [:]

    /// "Mark as Completed" from a notification.
    func complete(id: String) async {
        if !loaded { await reload(network: false) }
        guard let r = reminder(id: id), !r.completed else { return }
        await toggle(r).value
    }

    private func replace(_ r: Reminder, oldID: String) {
        if let i = items.firstIndex(where: { $0.id == oldID }) { items[i] = r } else { items.append(r) }
    }

    // MARK: Lists

    func createList(name: String, rgb: [Double], accountID: String) async -> String? {
        let hex = String(format: "#%02X%02X%02X", Int(rgb[0] * 255), Int(rgb[1] * 255), Int(rgb[2] * 255))
        do {
            if accountID.split(separator: "|").first.map(String.init) == SystemReminders.account { try SystemReminders.createList(name: name, rgb: rgb, in: accountID) }
            else { _ = try await MailStore.shared.engine.reminderCreateList(accountId: accountID, name: name, colorHex: hex) }
            if accountID == "local", !Self.ownOn { UserDefaults.standard.set(true, forKey: "ownRemindersOn") }
            await reload(network: false)
            return nil
        } catch {
            return Self.explain(error)
        }
    }

    func edit(_ list: ReminderList, title: String, rgb: [Double]) {
        let hex = String(format: "#%02X%02X%02X", Int(rgb[0] * 255), Int(rgb[1] * 255), Int(rgb[2] * 255))
        if list.isLocal {
            try? MailStore.shared.engine.reminderUpdateList(listId: list.listID, name: title, colorHex: hex)
        } else if list.isSystem, list.writable {
            try? SystemReminders.editList(list.listID, title: title, rgb: rgb)
        } else {
            CalendarOverrides.set("rem|" + list.id, title: title, rgb: rgb)
        }
        Task { await reload(network: false) }
    }

    func delete(_ list: ReminderList) async -> String? {
        do {
            if list.isLocal {
                try MailStore.shared.engine.reminderDeleteList(listId: list.listID)
            } else if list.isSystem {
                try SystemReminders.deleteList(list.listID)
            } else {
                try await MailStore.shared.engine.reminderDeleteRemoteList(accountId: list.accountID, listId: list.listID)
            }
            ReminderExtras.shared.forget(list: list.id)
            switchedOff.remove(list.id)
            await reload(network: false)
            return nil
        } catch {
            return Self.explain(error)
        }
    }

    private static func explain(_ error: Error) -> String {
        if case MailError.Protocol(let message) = error, calendarIsConflict(message: message) {
            return String(localized: "Напоминание изменили на другом устройстве. Откройте его заново и повторите.")
        }
        return String(localized: "Список не принял изменения. Проверьте, что в нём можно писать.")
    }

    // MARK: In the calendar

    /// The reminders that have a due day, drawn among the events.
    func calendarEvents(years: ClosedRange<Int>, hidden: Set<String>) -> [CalEvent] {
        guard showInCalendar else { return [] }
        let cal = Calendar.current
        return items.compactMap { r in
            guard let due = r.due, years.contains(cal.component(.year, from: due)),
                  !hidden.contains("rem|" + r.listKey) else { return nil }
            let color = list(r.listKey)?.rgb ?? [0.0, 0.48, 1.0]
            let end = r.dueAllDay ? due : due.addingTimeInterval(1800)
            var e = CalEvent(id: "reminder|" + r.id, eventID: "reminder|" + r.id, title: r.title, start: due, end: end,
                             allDay: r.dueAllDay, location: "", notes: r.notes, organizer: "", calendarID: "rem|" + r.listKey,
                             rgb: color, reply: .none, isSpecial: false, editable: list(r.listKey)?.writable ?? true, remote: nil)
            e.reminderDone = r.completed
            return e
        }
    }

    func reminder(forEventID id: String) -> Reminder? {
        guard id.hasPrefix("reminder|") else { return nil }
        let key = String(id.dropFirst("reminder|".count))
        return items.first { $0.id == key }
    }
}

/// Local alerts for reminders that have a due time: the phone rings them
/// whether the app is open or not.
@MainActor
/// Alerts of events on the app's own calendar and on servers (the system calendar's own alerts the
/// system shows itself): scheduled as local notifications, the nearest ones, whatever the screen.
enum EventNotifier {
    private static let prefix = "gm-event-"
    static let category = "gm-event"
    private static let turn = Turn()

    /// When an event's alert goes off, or nil when it has none (or was skipped, or is over). The server's
    /// own alert wins; without one the calendar's default is used. An all-day event's server alert counts
    /// from its midnight (a trigger of 15 hours before means 9:00 the day before), its default goes off at 9:00.
    static func fireDates(_ e: CalEvent) -> [Date] { allFireDates(e).filter { $0 > .now } }

    /// The same with those that have rung already; and the time the person put it off to.
    static func allFireDates(_ e: CalEvent) -> [Date] {
        guard !e.cancelled, e.reply != .declined, !EventSkips.isSkipped(e) else { return [] }
        let later = [EventSnoozes.date(EventSkips.key(e))].compactMap(\.self)
        guard CalendarAlerts.isOn(e.calendarID) else { return later }
        let cal = Calendar.current
        var at: [Date] = []
        if let minutes = e.remote?.alarmMinutes {
            at = [minutes, e.remote?.alarm2Minutes].compactMap(\.self).map { e.start.addingTimeInterval(-Double($0) * 60) }
        } else if let minutes = CalendarAlerts.defaultMinutes(e.calendarID) {
            at = [e.allDay ? (cal.date(bySettingHour: 9, minute: 0, second: 0, of: e.start) ?? e.start) : e.start.addingTimeInterval(-Double(minutes) * 60)]
        }
        return at + later
    }

    /// Takes back the alert of one skipped occurrence ("<event id>|<start>").
    static func cancel(skipKey: String) {
        guard let bar = skipKey.lastIndex(of: "|") else { return }
        let start = String(skipKey[bar...])
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { pending in
            let mine = pending.filter { $0.identifier.hasPrefix(prefix) && $0.identifier.hasSuffix(start) && $0.content.userInfo["skipKey"] as? String == skipKey }
            center.removePendingNotificationRequests(withIdentifiers: mine.map(\.identifier))
        }
    }

    static func reschedule(_ events: [CalEvent]) {
        let cal = Calendar.current
        let wanted = events.flatMap { e in
            allFireDates(e).compactMap { at -> (CalEvent, Date, String, TimeInterval)? in
                #if os(iOS)
                // Its island comes at that moment, and nothing else.
                if let key = LiveEvents.alertKey(e, at: at) { return LiveEvents.noticeDelay(key).map { (e, at, key, $0) } }
                #endif
                return (e, at, "", 0)
            }
        }
        .filter { $0.1.addingTimeInterval($0.3) > .now }
        .sorted { $0.1 < $1.1 }
        .prefix(26)   // of the 64 the system keeps per app, see `ReminderNotifier.reschedule`
        DebugLog.write("event alerts: \(wanted.count) planned, next \(wanted.first.map { "\($0.1)" } ?? "none")")
        let center = UNUserNotificationCenter.current()
        let turn = turn, mine = turn.next()
        center.getPendingNotificationRequests { pending in
            guard turn.isLast(mine) else { return }
            center.removePendingNotificationRequests(withIdentifiers: pending.map(\.identifier).filter { $0.hasPrefix(prefix) })
            for (e, at, key, wait) in wanted {
                var wait = wait, island = key
                #if os(iOS)
                if !key.isEmpty {
                    guard let now = LiveEvents.noticeDelay(key) else { continue }   // it got its island meanwhile
                    (wait, island) = (now, LiveEvents.island(of: key))
                }
                #endif
                let parts = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: at.addingTimeInterval(wait))
                center.add(UNNotificationRequest(identifier: prefix + "\(Int(at.timeIntervalSince1970))|" + e.id + "|\(Int(e.start.timeIntervalSince1970))", content: notice(e, island: island),
                                                 trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
            }
        }
    }
}

extension EventNotifier {
    /// What the alert of an event says.
    static func notice(_ e: CalEvent, island: String = "") -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = e.title.isEmpty ? String(localized: "Событие") : e.title
        var body: [String] = []
        if !e.allDay { body.append(e.start.formatted(date: .omitted, time: .shortened)) }
        if !e.location.isEmpty { body.append(e.location) }
        content.body = body.joined(separator: " · ")
        content.sound = .default
        content.categoryIdentifier = category
        content.filterCriteria = NoticeOwner.calendar(e.calendarID)
        content.userInfo = ["skipKey": EventSkips.key(e), "islandKey": island]
        return NoticeIcon.dress(content, .event, id: e.id, rgb: e.rgb)
    }
}

/// Events whose alert the person put off: "<event id>|<start>" and when it rings again.
enum EventSnoozes {
    private static let store = "eventSnoozes"
    private static var all: [String: Double] { UserDefaults.standard.dictionary(forKey: store) as? [String: Double] ?? [:] }
    static func date(_ key: String) -> Date? { all[key].map(Date.init(timeIntervalSince1970:)) }
    static func set(_ key: String, at: Date) {
        var now = all.filter { $0.value > Date.now.timeIntervalSince1970 - 86_400 }
        now[key] = at.timeIntervalSince1970
        UserDefaults.standard.set(now, forKey: store)
    }
}

/// The ordinary notifications beside islands. A reminder's or an event's ring has none: it is the island
/// alone. One is planned only for a ring that nobody could take, neither the phone nor
/// the relay, so that it is not lost; should an island come after all, it is taken off. A letter whose
/// mailbox has only the island leaves a silent line in Notification Center.
enum LateNotice {
    static let prefix = "gm-late-"   // the same in `IslandTrace`

    #if os(iOS)
    private static func name(_ key: String) -> String { IslandTrace.name(key) }
    private static func pending(_ act: @escaping @Sendable ([UNNotificationRequest]) -> Void) {
        UNUserNotificationCenter.current().getPendingNotificationRequests(completionHandler: act)
    }
    /// The island is up: what was planned for the same ring is taken off.
    static func stepBack(_ key: String) {
        IslandTrace.sweep(key)
        // The app may be planning its notifications at this very moment (it has just been started).
        Task {
            for wait in [1, 3, 8] {
                try? await Task.sleep(for: .seconds(wait))
                IslandTrace.sweep(key)
            }
        }
    }

    /// Answered on the island, or what it was about is gone.
    static func drop(_ key: String) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [name(key)])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [name(key)])
        guard var badge = IconBadge.load(), badge.missed?.removeValue(forKey: key) != nil else { return }
        badge.save()
        UNUserNotificationCenter.current().setBadgeCount(badge.total())
        recount()
    }

    /// The app was opened, or is being left: nothing is unseen any more. Whoever calls counts the icon anew.
    static func appOpened() {
        if var badge = IconBadge.load(), badge.missed?.isEmpty == false {
            badge.missed = nil
            badge.save()
        }
        pending { list in
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: list.map(\.identifier).filter { $0.hasPrefix(prefix) })
        }
    }

    /// The number of unread letters changed: the traces still to come carry the new one.
    static func recount() {
        pending { list in
            guard let badge = IconBadge.load() else { return }
            for r in list where r.identifier.hasPrefix(prefix) && r.content.badge != nil {
                guard let key = r.content.userInfo["islandKey"] as? String, let at = badge.missed?[key], at > .now,
                      r.content.badge?.intValue != badge.total(at: at) else { continue }
                IslandTrace.quiet(r.content, id: r.identifier, at: at, counts: key)
            }
        }
    }

    static func letter(_ a: MailIslandAttributes, end: Date) {
        let c = UNMutableNotificationContent()
        c.title = a.sender
        c.subtitle = a.subject
        c.body = a.preview
        c.threadIdentifier = a.acct
        c.userInfo = ["account": a.acct, "mailbox": a.mailbox, "uid": a.uid, "subj": a.subject, "from": a.sender]
        IslandTrace.quiet(c, id: PushLate.id(account: a.acct, uid: a.uid), at: end, counts: nil)
    }
    #endif
}

/// Plans made one after another: only the last one counts.
final class Turn: Sendable {
    private let count = Mutex(0)
    func next() -> Int { count.withLock { $0 += 1; return $0 } }
    func isLast(_ n: Int) -> Bool { count.withLock { $0 == n } }
}

/// Alerts of reminders, as Apple's Reminders rings them: at the due time when it has one, at 9:00 on
/// the day when it has only a day, earlier as well when an early alert is set, and on arriving at a
/// place or leaving it. Each banner offers to tick it off or to be reminded later.
enum ReminderNotifier {
    private static let prefix = "gm-reminder-"
    /// "Remind me in an hour" that could not be written to the list: kept by the phone alone.
    static let snoozePrefix = "gm-snooze-"
    /// Put off on the island while the reminder itself could not be found, and what names the island then.
    static let againPrefix = "gm-again-", againFor = "againFor"
    private static let turn = Turn()
    static let category = "gm-reminder"
    static let completeAction = "reminder-complete"
    static let hourAction = "reminder-hour"
    static let tomorrowAction = "reminder-tomorrow"
    /// "Snooze": opens the app with the wheel. On an event's alert too.
    static let wheelAction = "snooze-wheel"

    /// Asks once, when the person first gives a reminder a day.
    static func askIfNeeded() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    /// The three buttons of a reminder banner, next to the categories other parts of the app set.
    static func registerCategory() {
        let center = UNUserNotificationCenter.current()
        let done = UNNotificationAction(identifier: completeAction, title: String(localized: "Отметить как выполненное"),
                                        options: [], icon: UNNotificationActionIcon(systemImageName: "checkmark.circle"))
        let hour = UNNotificationAction(identifier: hourAction, title: String(localized: "Напомнить через час"),
                                        options: [], icon: UNNotificationActionIcon(systemImageName: "clock"))
        let wheel = UNNotificationAction(identifier: wheelAction, title: String(localized: "Отложить"),
                                         options: [.foreground], icon: UNNotificationActionIcon(systemImageName: "timer"))
        let tomorrow = UNNotificationAction(identifier: tomorrowAction, title: String(localized: "Напомнить завтра"),
                                            options: [], icon: UNNotificationActionIcon(systemImageName: "calendar"))
        let c = UNNotificationCategory(identifier: category, actions: [done, wheel, hour, tomorrow], intentIdentifiers: [], options: [])
        let event = UNNotificationCategory(identifier: EventNotifier.category, actions: [wheel], intentIdentifiers: [], options: [])
        center.getNotificationCategories { have in
            center.setNotificationCategories(have.filter { $0.identifier != category && $0.identifier != EventNotifier.category }.union([c, event]))
        }
    }

    /// When the reminder rings for its day: the due time, or 9:00 for a day without one.
    static func dueAlert(_ r: Reminder) -> Date? {
        guard let due = r.due else { return nil }
        return r.dueAllDay ? Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: due) : due
    }

    /// Every moment a reminder rings for its day: the early alert, if there is one, and the due time.
    static func rings(_ r: Reminder) -> [(kind: String, at: Date)] {
        guard let at = dueAlert(r) else { return [] }
        if let later = ReminderSnoozes.time(r) { return [("due", later)] }
        guard let early = r.alertMinutes, early > 0 else { return [("due", at)] }
        return [("early", at.addingTimeInterval(-Double(early) * 60)), ("due", at)]
    }

    /// When it is due, as its island says it: the time alone when it rings on that day.
    static func dueText(_ r: Reminder, ringing at: Date) -> String {
        guard let due = r.due else { return "" }
        if Calendar.current.isDate(due, inSameDayAs: at) { return r.dueAllDay ? "" : due.formatted(date: .omitted, time: .shortened) }
        return due.formatted(date: .abbreviated, time: r.dueAllDay ? .omitted : .shortened)
    }

    /// `sync`: also tell the relay (not when the relay's answer is what brought this).
    static func reschedule(_ items: [Reminder], sync: Bool = true) {
        #if os(iOS)
        if sync, ReminderIsland.on { Task { @MainActor in LiveEvents.scheduleSync(after: .milliseconds(100)) } }
        #endif
        registerCategory()
        let center = UNUserNotificationCenter.current()
        var timed: [(id: String, r: Reminder, at: Date, key: String)] = []
        let all = items
        Task { @MainActor in UrgentAlarms.reschedule(all) }
        // The device's Reminders app rings its own reminders; ringing them here as well would ring twice. Their early
        // alerts it knows nothing of.
        let items = items.filter { $0.accountID != SystemReminders.account || $0.ringsEarlyHere }
        for r in items where !r.completed {
            for ring in rings(r) where !r.ringsEarlyHere || ring.kind == "early" {
                let at = ring.at
                var key = "", wait: TimeInterval = 0
                #if os(iOS)
                if UrgentAlarms.rings(r.id, at: ring.at) { continue }
                key = ReminderIsland.key(r.id, at: ring.at)
                if ReminderIsland.on {
                    guard let after = LiveEvents.noticeDelay(key) else { continue }
                    wait = after
                }
                #endif
                if at.addingTimeInterval(wait) > .now { timed.append(("\(r.id)|\(ring.kind)", r, at, key)) }
            }
        }
        let soonest = timed.sorted { $0.at < $1.at }.prefix(24)
        // The system keeps 64 per app and drops the rest without a word: 26 for events, 24 and 10 for
        // reminders, a few left for snoozed ones and new mail.
        #if os(iOS)
        let places = Array(items.filter { !$0.completed && $0.place != nil && !$0.ringsEarlyHere }.prefix(10))   // the system watches 20 regions per app
        if !places.isEmpty { Task { @MainActor in PlaceAlerts.needed() } }
        #endif
        // A reminder ticked off or deleted (here or on another device) leaves Notification Center too.
        let open = Set(all.filter { !$0.completed }.map(\.id))
        let mine = turn.next()
        center.getDeliveredNotifications { shown in
            let over = shown.filter { n in
                guard let id = n.request.content.userInfo["reminderID"] as? String else { return false }
                return !open.contains(id)
            }
            center.removeDeliveredNotifications(withIdentifiers: over.map(\.request.identifier))
        }
        center.getPendingNotificationRequests { pending in
            // Planned anew meanwhile: this list may still hold what has just been ticked off.
            guard turn.isLast(mine) else { return }
            #if os(iOS)
            let again = pending.filter { $0.identifier.hasPrefix(againPrefix) }
            if !again.isEmpty {
                let done = Set(all.filter(\.completed).map { ShortIsland.digest($0.id) })
                let over = again.filter { r in (r.content.userInfo[againFor] as? String).flatMap(ReminderIsland.digest).map(done.contains) ?? false }
                center.removePendingNotificationRequests(withIdentifiers: over.map(\.identifier))
            }
            #endif
            // A place already watched is left alone. Watched anew, iOS takes where the device is now for the beginning:
            // who had just arrived when a letter came was "there already", and the reminder kept silent.
            var watched: Set<String> = []
            #if os(iOS)
            let marks = Dictionary(places.map { (prefix + $0.id + "|place", placeMark($0)) }) { a, _ in a }
            watched = Set(pending.filter { marks[$0.identifier] != nil && $0.content.userInfo["placeMark"] as? String == marks[$0.identifier] }.map(\.identifier))
            #endif
            let old = pending.filter {
                !watched.contains($0.identifier) && ($0.identifier.hasPrefix(prefix) || ($0.identifier.hasPrefix(snoozePrefix) || $0.identifier.hasPrefix(LateNotice.prefix) && $0.content.userInfo["reminderID"] != nil) && !open.contains($0.content.userInfo["reminderID"] as? String ?? ""))
            }.map(\.identifier)
            // Even for an empty list iOS starts to watch every place anew.
            if !old.isEmpty { center.removePendingNotificationRequests(withIdentifiers: old) }
            for t in soonest {
                var wait: TimeInterval = 0, island = t.key
                #if os(iOS)
                if ReminderIsland.on {
                    guard let after = LiveEvents.noticeDelay(t.key) else { continue }   // it got its island meanwhile
                    (wait, island) = (after, LiveEvents.island(of: t.key))
                }
                #endif
                let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: t.at.addingTimeInterval(wait))
                let c = content(t.r, island: island)
                center.add(UNNotificationRequest(identifier: prefix + t.id, content: c,
                                                 trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
            }
            #if os(iOS)
            // Counts only: a place that keeps silent on the phone can be looked into with it.
            if !places.isEmpty { DebugLog.write("reminder places: \(places.count), already watched \(watched.count)") }
            for r in places {
                guard let p = r.place, !watched.contains(prefix + r.id + "|place") else { continue }
                let region = CLCircularRegion(center: CLLocationCoordinate2D(latitude: p.latitude, longitude: p.longitude),
                                              radius: max(p.radius, 100), identifier: prefix + r.id + "|place")
                region.notifyOnEntry = !p.leaving
                region.notifyOnExit = p.leaving
                let c = (content(r).mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
                c.userInfo["placeMark"] = placeMark(r)
                // Until it is ticked off: the next time one comes there too, whether or not the app ran in between.
                center.add(UNNotificationRequest(identifier: prefix + r.id + "|place", content: c,
                                                 trigger: UNLocationNotificationTrigger(region: region, repeats: true))) { error in
                    if let error { DebugLog.write("reminder place not watched: \(error)") }
                }
            }
            #endif
        }
    }

    #if os(iOS)
    /// What the banner says and where it rings: when this is the same, the system watches the right thing.
    private static func placeMark(_ r: Reminder) -> String {
        guard let p = r.place else { return "" }
        return "\(p.latitude)|\(p.longitude)|\(p.radius)|\(p.leaving)|\(p.title)|\(r.title)|\(r.notes)|\(r.due?.timeIntervalSince1970 ?? 0)|\(r.listKey)"
    }
    #endif

    static func content(_ r: Reminder, island: String = "") -> UNNotificationContent {
        let c = UNMutableNotificationContent()
        c.title = r.title.isEmpty ? String(localized: "Напоминание") : r.title
        var lines: [String] = []
        // When it is due ("Today, 14:00"): an early alert would otherwise not say it.
        if let due = r.due {
            let f = DateFormatter()
            f.dateStyle = .medium
            f.timeStyle = r.dueAllDay ? .none : .short
            f.doesRelativeDateFormatting = true
            lines.append(f.string(from: due))
        }
        if !r.notes.isEmpty { lines.append(r.notes) }
        if let p = r.place, !p.title.isEmpty {
            lines.append(p.leaving ? String(localized: "При выходе: \(p.title)") : String(localized: "При прибытии: \(p.title)"))
        }
        c.body = lines.joined(separator: "\n")
        c.sound = .default
        c.categoryIdentifier = category
        c.threadIdentifier = "reminders"
        c.interruptionLevel = .timeSensitive
        c.userInfo = ["reminderID": r.id]
        if !island.isEmpty { c.userInfo["islandKey"] = island }
        return NoticeIcon.dress(c, .reminder, id: r.id, rgb: NoticeIcon.colour(ofList: r.listKey))
    }

    /// Rings again at `date` without touching the list (its server could not be reached).
    static func ringAgain(_ r: Reminder, at date: Date) {
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: snoozePrefix + r.id, content: content(r),
                                                                     trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
    }

    /// Woken by a button with no screen: the accounts are not read or signed in yet.
    @MainActor static func wake() async {
        guard !MailStore.shared.hasStarted else { return }
        MailStore.shared.loadAccounts()
        MailStore.shared.unlockAll()
        await MailStore.shared.refreshOAuth()
    }

    /// What a pressed banner button does. Runs on the main actor, and ends only when the change is
    /// written: the system puts the app to sleep right after.
    @MainActor static func handle(action: String, reminderID: String) async {
        let store = RemindersStore.shared
        await wake()
        if store.reminder(id: reminderID) == nil { await store.reload(network: false) }
        switch action {
        case completeAction:
            await store.complete(id: reminderID)
        case hourAction:
            await store.snooze(id: reminderID, until: Date.now.addingTimeInterval(3600))
        case tomorrowAction:
            let cal = Calendar.current
            let base = store.reminder(id: reminderID).flatMap { $0.dueAllDay ? nil : $0.due } ?? .now
            let t = cal.dateComponents([.hour, .minute], from: base)
            let day = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: .now)) ?? .now
            let at = cal.date(bySettingHour: t.hour ?? 9, minute: t.minute ?? 0, second: 0, of: day) ?? day
            await store.snooze(id: reminderID, until: at)
        default:
            break
        }
    }
}
