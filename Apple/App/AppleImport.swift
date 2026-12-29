import EventKit
import SwiftUI

/// What the device's Calendar and Reminders hold, copied once into the calendars and lists the person picks (`ImportFlow`).
/// The access is asked for when they are chosen there, and no section needs it.
@MainActor
enum AppleImport {
    /// One calendar or list of Apple's apps, as the page offers it.
    struct Source: Identifiable, Sendable {
        let id: String
        let title: String
        let account: String
        let rgb: [Double]
        /// Birthdays and subscriptions: shown, never copied.
        var special = false
        /// Events (a year back, a year on) or open reminders.
        var count = 0
        /// Completed reminders.
        var done = 0
        /// The calendar of this app that already holds the same events; empty for none.
        var twin = ""
    }

    /// An event as Apple's store gives it, free of the store.
    struct Item: Sendable {
        var calendarID = ""
        /// Same for all turns of a series.
        var uid = ""
        var title = "", location = "", notes = "", url = ""
        var start = Date.now, end = Date.now
        var allDay = false
        var zone = ""
        var rrule = ""
        var alarms: [Int] = []
        var free = false
        /// Where a turn of a series stood before anyone moved it.
        var slot: Date?
        var detached = false

        var key: String { AppleImport.key(title, Int64(start.timeIntervalSince1970)) }
    }

    nonisolated static func key(_ title: String, _ start: Int64) -> String {
        "\(title.trimmingCharacters(in: .whitespaces).lowercased())|\(start)"
    }

    // MARK: Access

    /// Asks only for what is to be copied.
    static func ask(reminders: Bool) async -> Bool {
        let store = CalendarStore.shared.store, kind: EKEntityType = reminders ? .reminder : .event
        if EKEventStore.authorizationStatus(for: kind) == .notDetermined { _ = try? await (reminders ? store.requestFullAccessToReminders() : store.requestFullAccessToEvents()) }
        await CalendarStore.shared.prepare()
        return EKEventStore.authorizationStatus(for: kind) == .fullAccess
    }

    // MARK: What there is

    static func calendars() async -> [Source] {
        let from = Calendar.current.date(byAdding: .year, value: -1, to: .now)!, to = Calendar.current.date(byAdding: .year, value: 1, to: .now)!
        let (found, items) = await Task.detached(priority: .userInitiated) { () -> ([Source], [Item]) in
            let store = EKEventStore()
            let all = store.calendars(for: .event)
            let sources = all.map {
                Source(id: $0.calendarIdentifier, title: $0.title, account: $0.source.title, rgb: CalendarStore.rgb($0.cgColor),
                       special: $0.type == .birthday || $0.type == .subscription)
            }
            return (sources, read(store, all, from: from, to: to))
        }.value

        // What the app's own calendars hold for the same time.
        let engine = MailStore.shared.engine
        var kept: [(title: String, uids: Set<String>, keys: Set<String>)] = []
        for source in CalendarStore.shared.sources {
            for cal in source.calendars {
                guard let p = CalendarStore.parts(of: cal.id) else { continue }
                let records = (try? engine.calendarCachedEvents(accountId: p.account, calendarIds: [p.calendar],
                                                                fromUnix: Int64(from.timeIntervalSince1970), toUnix: Int64(to.timeIntervalSince1970))) ?? []
                if !records.isEmpty { kept.append((cal.title, Set(records.map(\.uid)), Set(records.map { key($0.title, $0.startUnix) }))) }
            }
        }
        let byCalendar = Dictionary(grouping: items, by: \.calendarID)
        return found.map { s in
            var s = s
            let mine = byCalendar[s.id] ?? []
            s.count = mine.count
            let uids = Set(mine.map(\.uid)), keys = Set(mine.map(\.key))
            // The same ids, or (Exchange gives other ids here) the same names at the same hours.
            s.twin = kept.first { k in
                (!uids.isEmpty && uids.intersection(k.uids).count * 2 > uids.count)
                    || (keys.count >= 3 && keys.intersection(k.keys).count * 3 > keys.count * 2)
            }?.title ?? ""
            return s
        }
        .sorted { ($0.special ? 1 : 0, $0.account, $0.title) < ($1.special ? 1 : 0, $1.account, $1.title) }
    }

    static func lists() async -> [Source] {
        let store = CalendarStore.shared.store
        let all = Dictionary(grouping: await reminders(completed: true), by: \.listID)
        return store.calendars(for: .reminder).map {
            Source(id: $0.calendarIdentifier, title: $0.title, account: $0.source.title, rgb: CalendarStore.rgb($0.cgColor),
                   count: all[$0.calendarIdentifier]?.count { !$0.completed } ?? 0, done: all[$0.calendarIdentifier]?.count(where: \.completed) ?? 0)
        }
        .sorted { ($0.account, $0.title) < ($1.account, $1.title) }
    }

    private static func reminders(completed: Bool) async -> [Reminder] {
        nonisolated(unsafe) let store = CalendarStore.shared.store
        let all: [Reminder] = await withCheckedContinuation { done in
            store.fetchReminders(matching: store.predicateForReminders(in: nil)) { found in
                done.resume(returning: (found ?? []).map { e in
                    var r = SystemReminders.reminder(e)
                    r.rrule = e.recurrenceRules?.first.map(rule) ?? ""
                    // One that only rings at a moment, with no due date: here the moment is the due date.
                    if r.due == nil, let at = e.alarms?.first(where: { $0.structuredLocation == nil && $0.absoluteDate != nil })?.absoluteDate {
                        r.due = at
                    }
                    return r
                })
            }
        }
        return completed ? all : all.filter { !$0.completed }
    }

    nonisolated private static func read(_ store: EKEventStore, _ calendars: [EKCalendar], from: Date, to: Date) -> [Item] {
        guard !calendars.isEmpty else { return [] }
        var out: [Item] = []
        var seen = Set<String>()
        var a = from
        // EventKit answers for four years at most; an event across a seam is met twice.
        while a < to {
            let b = min(Calendar.current.date(byAdding: .year, value: 1, to: a) ?? to, to)
            for e in store.events(matching: store.predicateForEvents(withStart: a, end: b, calendars: calendars)) {
                if e.status == .canceled || e.attendees?.first(where: \.isCurrentUser)?.participantStatus == .declined { continue }
                let i = item(e)
                if seen.insert("\(i.calendarID)|\(i.uid)|\((i.slot ?? i.start).timeIntervalSince1970)").inserted { out.append(i) }
            }
            a = b
        }
        return out
    }

    nonisolated private static func item(_ e: EKEvent) -> Item {
        var i = Item()
        i.calendarID = e.calendar.calendarIdentifier
        // A turn that was changed carries the id of its series and "/RID=…" after it.
        let id = e.calendarItemExternalIdentifier ?? e.calendarItemIdentifier
        i.uid = id.components(separatedBy: "/RID=")[0]
        i.title = e.title ?? ""
        i.location = e.location ?? ""
        i.notes = e.notes ?? ""
        i.url = e.url?.absoluteString ?? ""
        i.start = e.startDate
        i.end = e.endDate ?? e.startDate
        i.allDay = e.isAllDay
        if e.isAllDay {
            let cal = Calendar.current
            i.start = cal.startOfDay(for: e.startDate)
            i.end = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: max(i.end.addingTimeInterval(-1), i.start))) ?? i.end
        }
        i.zone = (e.isAllDay ? nil : e.timeZone?.identifier) ?? TimeZone.current.identifier
        i.rrule = e.recurrenceRules?.first.map(rule) ?? ""
        i.alarms = Set((e.alarms ?? []).compactMap { a -> Int? in
            guard a.structuredLocation == nil else { return nil }
            let before = a.absoluteDate.map { e.startDate.timeIntervalSince($0) } ?? -a.relativeOffset
            return before >= 0 ? Int(before / 60) : nil
        }).sorted(by: >)
        i.free = e.availability == .free
        i.detached = e.isDetached
        if e.isDetached || !i.rrule.isEmpty { i.slot = e.occurrenceDate ?? e.startDate }
        return i
    }

    /// The whole repeat rule, as iCalendar writes it.
    nonisolated static func rule(_ r: EKRecurrenceRule) -> String {
        let names = ["", "SU", "MO", "TU", "WE", "TH", "FR", "SA"]
        var p: [String]
        switch r.frequency {
        case .weekly: p = ["FREQ=WEEKLY"]
        case .monthly: p = ["FREQ=MONTHLY"]
        case .yearly: p = ["FREQ=YEARLY"]
        default: p = ["FREQ=DAILY"]
        }
        if r.interval > 1 { p.append("INTERVAL=\(r.interval)") }
        func add(_ name: String, _ list: [NSNumber]?) {
            if let list, !list.isEmpty { p.append("\(name)=" + list.map(\.stringValue).joined(separator: ",")) }
        }
        if let d = r.daysOfTheWeek, !d.isEmpty {
            p.append("BYDAY=" + d.map { ($0.weekNumber == 0 ? "" : "\($0.weekNumber)") + names[$0.dayOfTheWeek.rawValue] }.joined(separator: ","))
        }
        add("BYMONTHDAY", r.daysOfTheMonth)
        add("BYMONTH", r.monthsOfTheYear)
        add("BYWEEKNO", r.weeksOfTheYear)
        add("BYYEARDAY", r.daysOfTheYear)
        add("BYSETPOS", r.setPositions)
        if (1...7).contains(r.firstDayOfTheWeek) { p.append("WKST=\(names[r.firstDayOfTheWeek])") }
        if let end = r.recurrenceEnd {
            if end.occurrenceCount > 0 { p.append("COUNT=\(end.occurrenceCount)") }
            else if let day = end.endDate {
                let f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX")
                f.timeZone = TimeZone(identifier: "UTC")
                f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
                p.append("UNTIL=" + f.string(from: day))
            }
        }
        return p.joined(separator: ";")
    }

    // MARK: Copying

    /// Calendars that can take a copy: the app's own and those of every account, Exchange and Microsoft too.
    static var targets: [CalSource] {
        CalendarStore.shared.writableSources.compactMap { s in
            let ok = s.calendars.filter { CalendarStore.parts(of: $0.id) != nil }
            return ok.isEmpty ? nil : CalSource(id: s.id, title: s.title, calendars: ok)
        }
    }

    static var listTargets: [ReminderList] { RemindersStore.shared.lists.filter { $0.writable && !$0.isSystem } }

    /// Copies all events of `ids` into one calendar, from 1990 to ten years ahead (EventKit wants to be
    /// told a span).
    static func copyEvents(from ids: Set<String>, to target: String, step: @escaping (Int, Int) -> Void) async -> IcsTransfer.Outcome {
        guard !ids.isEmpty else { return .init() }
        let from = Calendar.current.date(from: DateComponents(year: 1990, month: 1, day: 1))!, until = Calendar.current.date(byAdding: .year, value: 10, to: .now)!
        let (singles, series) = await Task.detached(priority: .userInitiated) { () -> ([Item], [EventCopy.Series]) in
            let store = EKEventStore()
            let items = read(store, store.calendars(for: .event).filter { ids.contains($0.calendarIdentifier) }, from: from, to: until)
            var singles: [Item] = [], series: [EventCopy.Series] = []
            for (_, group) in Dictionary(grouping: items, by: { "\($0.calendarID)|\($0.uid)" }) {
                guard let turn = group.first(where: { !$0.detached && !$0.rrule.isEmpty }) else {
                    singles += group
                    continue
                }
                // The series itself, with its first day, which may be long before what was read.
                let first = store.calendarItems(withExternalIdentifier: turn.uid).compactMap { $0 as? EKEvent }
                    .filter { !$0.isDetached && $0.calendar.calendarIdentifier == turn.calendarID }
                    .min { $0.startDate < $1.startDate }.map(item)
                series.append((first ?? turn, group))
            }
            return (singles.sorted { $0.start < $1.start }, series.sorted { $0.first.start < $1.first.start })
        }.value

        return await EventCopy.write(singles, series, to: target, from: from, until: until, step: step)
    }

    static func copyReminders(from ids: Set<String>, to key: String, completed: Bool, step: @escaping (Int, Int) -> Void) async -> IcsTransfer.Outcome {
        var result = IcsTransfer.Outcome()
        let store = RemindersStore.shared, engine = MailStore.shared.engine
        guard !ids.isEmpty else { return result }
        await store.reload(network: false)
        guard let list = store.list(key) else { return result }
        let items = await reminders(completed: completed).filter { ids.contains($0.listID) }
        // By the id alone: ten bought "Milk" of last year are ten reminders, not one.
        let held = store.items.filter { $0.listKey == key }, uids = Set(held.map(\.uid)), microsoft = MailStore.shared.isMicrosoft(list.accountID)
        // Microsoft gives ids of its own: there each one that is held stands for one of the same name and day.
        func look(_ r: Reminder) -> String { "\(r.title.trimmingCharacters(in: .whitespaces))|\(r.due.map { Int(Calendar.current.startOfDay(for: $0).timeIntervalSince1970) } ?? 0)|\(r.completed)" }
        var alike = microsoft ? Dictionary(held.map { (look($0), 1) }, uniquingKeysWith: +) : [:]
        var inputs: [ReminderInput] = []
        for r in items {
            let uid = EventCopy.copyID(r.uid.isEmpty ? r.href : r.uid)
            if uids.contains(uid) || uids.contains(r.uid) { result.already += 1; continue }
            if let n = alike[look(r)], n > 0 { alike[look(r)] = n - 1; result.already += 1; continue }
            var copy = r
            copy.flagged = ReminderExtras.shared.isFlagged(r.id)
            copy.accountID = list.accountID; copy.listID = list.listID
            copy.href = ""; copy.etag = ""; copy.uid = uid; copy.parentUID = ""
            inputs.append((microsoft ? copy.forToDo : copy).input)
        }
        // Years of completed ones are thousands: a few at a time go to a server.
        let account = list.accountID, width = list.isLocal ? 1 : 4
        var next = 0, done = result.already
        await withTaskGroup(of: EventCopy.Missed?.self) { group in
            func add() {
                guard next < inputs.count, !Task.isCancelled else { return }
                let input = inputs[next]
                next += 1
                group.addTask {
                    do { _ = try await engine.reminderSave(accountId: account, input: input); return nil } catch {
                        DebugLog.write("apple import: reminder failed: \(error)")
                        return .init(title: input.title, day: input.hasDue ? Date(timeIntervalSince1970: Double(input.dueUnix)) : nil, why: EventCopy.why(error))
                    }
                }
            }
            for _ in 0..<width { add() }
            while let missed = await group.next() {
                if let missed { result.failed += 1; result.missed.append(missed) } else { result.reminders += 1 }
                done += 1
                if done % 10 == 0 || done == items.count { step(done, items.count) }
                add()
            }
        }
        return result
    }
}
