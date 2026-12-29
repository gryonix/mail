import Foundation
import EventKit
import CoreLocation

/// The reminders of the device's own Reminders app (iCloud and the other accounts set up in iOS),
/// read and written through EventKit. iCloud has not served reminders over CalDAV since iOS 13, so
/// this is the only way to see them. Their lists are "system|<calendar id>".
@MainActor
enum SystemReminders {
    static let account = "system"

    /// The lasting access, switched on under "Import and export"; off until then.
    static var wanted: Bool {
        #if DEBUG
        // The tests answer "no" for the person; the page must not complain about it.
        if UITest.server != nil { return false }
        #endif
        return UserDefaults.standard.bool(forKey: "remindersUseSystem")
    }
    /// Lists of the Reminders app the person left out of this app ("Import from Apple", or the switch in Edit).
    static var hiddenLists: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "remindersHiddenSystem") ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: "remindersHiddenSystem") }
    }
    static var authorized: Bool { EKEventStore.authorizationStatus(for: .reminder) == .fullAccess }
    static var store: EKEventStore { CalendarStore.shared.store }

    /// Asks once, when the lasting access is switched on; no section asks. The answer is kept by the system.
    static func ask() async {
        guard EKEventStore.authorizationStatus(for: .reminder) == .notDetermined else { return }
        _ = try? await store.requestFullAccessToReminders()
    }

    // MARK: Reading

    /// What was read, by its version (`etag`): a change writes only the fields that differ from the version it was
    /// made on, so that what another person of a shared list changed meanwhile stays.
    private static var seen: [String: Reminder] = [:]
    /// Lists whose account keeps flags, tags and sub-tasks where the open edition can reach them (iCloud).
    private(set) static var rich: Set<String> = []
    /// Lists that Apple's Reminders sorts into aisles; known only to the open edition.
    private(set) static var groceries: Set<String> = []
    #if GM_OPEN
    private static var known: Set<String> = []
    #endif
    /// Who the lists are shared with, by list; known only to the open edition.
    private(set) static var sharing: [String: CalendarSharing] = [:]

    /// Tags, sub-tasks and the flag of this reminder reach Apple's Reminders.
    static func holdsAll(_ r: Reminder) -> Bool { r.accountID != account || rich.contains(r.listID) }

    /// The last whole reading. What changes is read on top of it (`read`).
    private static var kept: (items: [String: Reminder], whole: Date, lists: Set<String>)?

    /// Everything is read again next time: old finished reminders, and what the system keeps beside each one.
    static func forget() { kept = nil }
    static var wholeRead: Date? { kept?.whole }

    /// Written here: it is asked for again whatever its version says. An old finished one only a whole reading finds.
    private static func touched(_ r: Reminder) {
        if r.completed { forget() } else { kept?.items[r.href]?.etag = "" }
    }

    /// `whole` false: the open reminders and those finished lately are asked for; older finished ones are taken as they
    /// were, and the closed part is asked only about reminders whose version is new. A whole reading follows when it is
    /// quiet (`RemindersStore.readWholeSoon`), as the system does not promise that every change makes a new version.
    static func read(whole: Bool = true) async -> ([ReminderList], [Reminder]) {
        guard wanted, authorized else { kept = nil; return ([], []) }
        let store = self.store
        let off = hiddenLists
        // The lists that are off come too, without their reminders: they can be switched on again.
        let calendars = store.calendars(for: .reminder)
        let lists = calendars.map { c in
            let key = ReminderList.id(account, c.calendarIdentifier)
            return ReminderList(id: key, accountID: account, listID: c.calendarIdentifier,
                                title: CalendarOverrides.title("rem|" + key) ?? c.title,
                                rgb: CalendarOverrides.rgb("rem|" + key) ?? CalendarStore.rgb(c.cgColor),
                                accountTitle: title(of: c.source), writable: c.allowsContentModifications)
        }
        let shown = calendars.filter { !off.contains($0.calendarIdentifier) }
        let ids = Set(shown.map(\.calendarIdentifier))
        // Another choice of lists: what was kept does not fit it.
        let before = whole || kept?.lists != ids ? nil : kept
        let began = Date.now, since = before?.whole.addingTimeInterval(-86_400)
        var items: [Reminder] = []
        if shown.isEmpty {
        } else if let since {
            items = await fetch(store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: shown))
            items += await fetch(store.predicateForCompletedReminders(withCompletionDateStarting: since, ending: nil, calendars: shown))
        } else {
            items = await fetch(store.predicateForReminders(in: shown))
        }
        #if GM_OPEN
        let asked = before.map { b in items.filter { b.items[$0.href]?.etag != $0.etag } } ?? items
        let listIDs = before == nil || calendars.contains { !known.contains($0.calendarIdentifier) } ? calendars.map(\.calendarIdentifier) : []
        let richNow = rich
        let more = await Task.detached(priority: .userInitiated) { () -> ([String: ListExtras], [String: ItemExtras]) in
            let lists = GMAppleExtras.lists(listIDs).mapValues(ListExtras.init)
            let ids = asked.filter { lists[$0.listID]?.rich ?? richNow.contains($0.listID) }.map(\.href)
            return (lists, ids.isEmpty ? [:] : GMAppleExtras.reminders(ids).mapValues(ItemExtras.init))
        }.value
        if !listIDs.isEmpty {
            known = Set(listIDs)
            rich = Set(more.0.filter(\.value.rich).keys)
            groceries = Set(more.0.filter(\.value.groceries).keys)
            sharing = more.0.compactMapValues(\.sharing)
        }
        var uids = before?.items.mapValues(\.uid) ?? [:]
        for r in items { uids[r.href] = r.uid }
        items = items.map { r in
            if let new = more.1[r.href] { return new.put(on: r, uids: uids) }
            guard let was = before?.items[r.href], was.etag == r.etag else { return r }
            var x = r
            (x.flagged, x.tags, x.assignee, x.assigneeName, x.parentUID, x.url) = (was.flagged, was.tags, was.assignee, was.assigneeName, was.parentUID, was.url)
            return x
        }
        #endif
        if let before, let since {
            let fresh = Set(items.map(\.href))
            items += before.items.values.filter { $0.completed && !fresh.contains($0.href) && ($0.completedAt.map { $0 < since } ?? true) }
        }
        kept = (Dictionary(items.map { ($0.href, $0) }) { a, _ in a }, before?.whole ?? began, ids)
        items = items.map(withOwn)
        for r in items { seen[r.etag] = r }
        return (lists, items)
    }

    private static func fetch(_ what: NSPredicate) async -> [Reminder] {
        nonisolated(unsafe) let s = store, what = what
        return await withCheckedContinuation { done in
            s.fetchReminders(matching: what) { found in done.resume(returning: (found ?? []).map(Self.reminder)) }
        }
    }

    /// The name of the account as the system has it; what lies only on the device is Apple's own.
    static func title(of source: EKSource?) -> String {
        guard let source, source.sourceType != .local else { return AppleOwn.reminders }
        return source.title
    }

    /// With what this app keeps beside it: the flag where Apple gives none, and the early alert.
    private static func withOwn(_ r: Reminder) -> Reminder {
        var x = r
        // Also a flag set here before Apple's could be reached.
        if ReminderExtras.shared.isFlagged(r.id) { x.flagged = true }
        if let m = ReminderExtras.shared.early(r.id), r.hasTime { x.alertMinutes = m; x.ringsEarlyHere = true }
        return x
    }

    #if GM_OPEN
    private struct ListExtras: Sendable {
        let rich: Bool, groceries: Bool
        let sharing: CalendarSharing?

        init(_ d: [String: Any]) {
            rich = d["rich"] as? Bool ?? false
            groceries = d["groceries"] as? Bool ?? false
            sharing = CalendarSharing(apple: d)
        }
    }

    private struct ItemExtras: Sendable {
        var flag = false, tags: [String] = [], url = "", parent = "", assignee = "", assigneeName = ""

        init(_ d: [String: Any]) {
            flag = d["flag"] as? Bool ?? false
            tags = d["tags"] as? [String] ?? []
            url = d["url"] as? String ?? ""
            parent = d["parent"] as? String ?? ""
            assignee = d["assignee"] as? String ?? ""
            assigneeName = d["assigneeName"] as? String ?? ""
        }

        func put(on r: Reminder, uids: [String: String]) -> Reminder {
            var x = r
            (x.flagged, x.tags, x.assignee, x.assigneeName) = (flag, tags, assignee, assigneeName)
            if !url.isEmpty { x.url = url }
            x.parentUID = uids[parent] ?? ""
            return x
        }
    }
    #endif

    nonisolated static func reminder(_ e: EKReminder) -> Reminder {
        var r = Reminder(accountID: account, listID: e.calendar?.calendarIdentifier ?? "")
        r.href = e.calendarItemIdentifier
        r.uid = e.calendarItemExternalIdentifier ?? ""
        r.etag = "\(r.href)@\(e.lastModifiedDate?.timeIntervalSince1970 ?? 0)"
        r.title = e.title ?? ""
        r.notes = e.notes ?? ""
        r.url = e.url?.absoluteString ?? ""
        if let c = e.dueDateComponents {
            var parts = c
            if parts.calendar == nil { parts.calendar = Calendar.current }
            r.due = parts.date
            r.dueAllDay = c.hour == nil
            if let tz = c.timeZone { r.timeZone = tz.identifier }
        }
        r.completed = e.isCompleted
        r.completedAt = e.completionDate
        r.priority = ReminderPriority(rawValue: e.priority) ?? (e.priority == 0 ? .none : e.priority < 5 ? .high : e.priority == 5 ? .medium : .low)
        r.rrule = e.recurrenceRules?.first.map(rule) ?? ""
        r.createdAt = e.creationDate
        for a in e.alarms ?? [] {
            if let place = a.structuredLocation, let geo = place.geoLocation, a.proximity != .none {
                r.place = ReminderPlace(title: place.title ?? "", latitude: geo.coordinate.latitude,
                                        longitude: geo.coordinate.longitude, radius: place.radius > 0 ? place.radius : 100,
                                        leaving: a.proximity == .leave)
            } else if let at = a.absoluteDate, let due = r.due, at < due.addingTimeInterval(-30) {
                r.alertMinutes = Int(due.timeIntervalSince(at) / 60)
            } else if a.absoluteDate == nil, a.relativeOffset < 0 {
                r.alertMinutes = Int(-a.relativeOffset / 60)
            }
        }
        return r
    }

    // MARK: Writing

    enum Failure: Error { case noList, gone }

    private static func item(_ r: Reminder) -> EKReminder? {
        r.href.isEmpty ? nil : store.calendarItem(withIdentifier: r.href) as? EKReminder
    }

    /// Writes a new reminder or a changed one and gives back what the store now holds. Of a changed one only what the
    /// person changed is written: several alerts, rules this app has no words for and other people's changes stay.
    static func save(_ r: Reminder) throws -> Reminder {
        guard let calendar = store.calendar(withIdentifier: r.listID) else { throw Failure.noList }
        touched(r)
        var into: EKEventStore = store
        let e: EKReminder, was: Reminder?
        if r.isNew {
            #if GM_OPEN
            if !r.parentUID.isEmpty, rich.contains(r.listID),
               let parent = store.calendarItems(withExternalIdentifier: r.parentUID).first(where: { $0.calendar?.calendarIdentifier == r.listID }),
               let id = GMAppleExtras.addSubtask(r.title, to: parent.calendarItemIdentifier) {
                // Made behind the back of the store the app reads with: a new one knows it at once.
                into = EKEventStore()
                guard let made = into.calendarItem(withIdentifier: id) as? EKReminder else { throw Failure.gone }
                e = made
            } else { e = EKReminder(eventStore: store); e.calendar = calendar }
            #else
            e = EKReminder(eventStore: store)
            e.calendar = calendar
            #endif
            was = nil
        } else {
            // Deleted meanwhile, maybe by another person of the list: it is not brought back behind their back.
            guard let found = item(r) else { throw Failure.gone }
            _ = found.refresh()
            e = found
            was = seen[r.etag] ?? withOwn(reminder(found))
            if e.calendar?.calendarIdentifier != r.listID { e.calendar = calendar }
        }
        func changed<T: Equatable>(_ field: KeyPath<Reminder, T>) -> Bool { was.map { $0[keyPath: field] != r[keyPath: field] } ?? true }

        if changed(\.title) { e.title = r.title }
        if changed(\.notes) { e.notes = r.notes.isEmpty ? nil : r.notes }
        if changed(\.url) { e.url = URL(string: r.url) }
        if changed(\.priority) { e.priority = r.priority.rawValue }
        if changed(\.due) || changed(\.dueAllDay) || r.hasTime && changed(\.timeZone) { setDue(e, r) }
        if changed(\.rrule) || r.due == nil && e.hasRecurrenceRules {
            e.recurrenceRules = r.due == nil ? nil : recurrence(r.rrule).map { [$0] }
        }
        if changed(\.completed), e.isCompleted != r.completed { e.isCompleted = r.completed }
        if changed(\.alertMinutes), let due = r.due {
            // An early alert in Apple's Reminders would be shown there as the time itself, so it is kept and rung here.
            for a in e.alarms ?? [] where a.structuredLocation == nil {
                if a.absoluteDate.map({ $0 < due.addingTimeInterval(-30) }) ?? (a.relativeOffset < 0) { e.removeAlarm(a) }
            }
        }
        if changed(\.place) { setPlace(e, r.place) }
        try into.save(e, commit: true)

        var saved = reminder(e)
        (saved.flagged, saved.tags, saved.parentUID) = (r.flagged, r.tags, r.parentUID)
        (saved.assignee, saved.assigneeName) = (r.assignee, r.assigneeName)
        if !r.url.isEmpty { saved.url = r.url }
        let extras = ReminderExtras.shared
        if changed(\.alertMinutes) { extras.setEarly(saved.id, r.hasTime ? r.alertMinutes : nil) } else if let m = extras.early(r.id) { extras.setEarly(saved.id, m) }
        #if GM_OPEN
        if rich.contains(r.listID) {
            let before = was ?? Reminder(accountID: account, listID: r.listID)
            let ok = GMAppleExtras.change(saved.href, flag: before.flagged != r.flagged ? NSNumber(value: r.flagged) : nil,
                                          tags: before.tags != r.tags ? r.tags : nil, url: before.url != r.url ? r.url : nil)
            if before.flagged != r.flagged { extras.setFlagged(saved.id, false) }
            if !ok { RemindersStore.shared.notice = String(localized: "Напоминание сохранено, но флажок, теги или ссылка не дошли до «Напоминаний» Apple.") }
        } else { extras.setFlagged(saved.id, r.flagged) }
        #else
        extras.setFlagged(saved.id, r.flagged)
        #endif
        saved = withOwn(saved)
        seen[saved.etag] = saved
        return saved
    }

    /// The due day and time. The alerts at a time go along with it, those at a place stay.
    private static func setDue(_ e: EKReminder, _ r: Reminder) {
        let old = reminder(e)
        let timed = (e.alarms ?? []).filter { $0.structuredLocation == nil && $0.absoluteDate != nil }
        for a in timed { e.removeAlarm(a) }
        guard let due = r.due else { e.dueDateComponents = nil; return }
        var cal = Calendar.current
        if !r.dueAllDay, let zone = TimeZone(identifier: r.timeZone) { cal.timeZone = zone }
        var c = cal.dateComponents(r.dueAllDay ? [.year, .month, .day] : [.year, .month, .day, .hour, .minute], from: due)
        c.timeZone = r.dueAllDay ? nil : cal.timeZone
        e.dueDateComponents = c
        guard !r.dueAllDay else { return }
        var rings: Set<Date> = [due]
        if let before = old.due, old.hasTime {
            for a in timed { if let at = a.absoluteDate { rings.insert(at.addingTimeInterval(due.timeIntervalSince(before))) } }
        }
        for at in rings { e.addAlarm(EKAlarm(absoluteDate: at)) }
    }

    private static func setPlace(_ e: EKReminder, _ place: ReminderPlace?) {
        for a in e.alarms ?? [] where a.structuredLocation != nil { e.removeAlarm(a) }
        guard let p = place else { return }
        let at = EKStructuredLocation(title: p.title)
        at.geoLocation = CLLocation(latitude: p.latitude, longitude: p.longitude)
        at.radius = p.radius
        let a = EKAlarm()
        a.structuredLocation = at
        a.proximity = p.leaving ? .leave : .enter
        e.addAlarm(a)
    }

    /// Ticks a reminder off, or back on. A repeating one the system itself moves on to its next day.
    static func setDone(_ r: Reminder, _ done: Bool) throws -> Reminder {
        guard let e = item(r) else { throw Failure.gone }
        touched(r)
        _ = e.refresh()
        e.isCompleted = done
        try store.save(e, commit: true)
        var now = reminder(e)
        (now.flagged, now.tags, now.parentUID, now.assignee, now.assigneeName) = (r.flagged, r.tags, r.parentUID, r.assignee, r.assigneeName)
        if !r.url.isEmpty { now.url = r.url }
        now = withOwn(now)
        seen[now.etag] = now
        return now
    }

    /// One turn of a repeating reminder is put off: a reminder of its own with that time, while the repeating one goes
    /// on with its next turn (as `reminder_put_off_turn` does on the servers).
    static func putOffTurn(_ r: Reminder, until: Date) throws -> Reminder {
        guard let e = item(r) else { throw Failure.gone }
        var next = r.due, turns = 0
        if let rule = e.recurrenceRules?.first {
            // Which day "the last Friday" is next, only the system knows: the alert is put off on this device alone.
            guard isPlain(rule) else { throw Failure.gone }
            repeat { next = next.flatMap { nextDue(after: $0, rule: rule) }; turns += 1 } while next.map { $0 <= .now } ?? false
            if let n = rule.recurrenceEnd?.occurrenceCount, n > 0, turns >= n { next = nil }
        } else { next = nil }
        var once = r
        (once.due, once.dueAllDay, once.rrule, once.alertMinutes, once.completed) = (until, false, "", nil, false)
        guard let next else { return try save(once) }
        var series = r
        series.due = next
        series.rrule = ReminderRepeat.parts(r.rrule).map { p in
            guard p.hasPrefix("COUNT="), let n = Int(p.dropFirst(6)) else { return p }
            return "COUNT=\(max(n - turns, 1))"
        }.joined(separator: ";")
        if series.rrule == ReminderRepeat.parts(r.rrule).joined(separator: ";") { series.rrule = r.rrule }
        if !r.dueAllDay, abs(next.timeIntervalSince(until)) < 60 { return try save(series) }
        (once.href, once.uid, once.etag, once.parentUID, once.place) = ("", "", "", "", nil)
        let made = try save(once)
        do { _ = try save(series) } catch { try? delete(made); throw error }
        return made
    }

    static func delete(_ r: Reminder) throws {
        kept?.items[r.href] = nil
        guard let e = item(r) else { return }
        try store.remove(e, commit: true)
    }

    // MARK: Lists

    /// The accounts of the device that take a new list, iCloud among them.
    static var places: [(id: String, title: String)] {
        guard wanted, authorized else { return [] }
        let usual = store.defaultCalendarForNewReminders()?.source.sourceIdentifier
        return store.sources.filter { s in
            switch s.sourceType {
            case .calDAV, .exchange: !s.calendars(for: .reminder).isEmpty || s.sourceIdentifier == usual
            case .local: !s.calendars(for: .reminder).isEmpty
            default: false
            }
        }
        .sorted { a, _ in a.sourceIdentifier == usual }
        .map { (ReminderList.id(account, $0.sourceIdentifier), title(of: $0)) }
    }

    /// `place`: one of `places`; without it, where the Reminders app puts new lists.
    static func createList(name: String, rgb: [Double], in place: String) throws {
        let c = EKCalendar(for: .reminder, eventStore: store)
        c.title = name
        c.cgColor = CGColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        guard let source = store.sources.first(where: { ReminderList.id(account, $0.sourceIdentifier) == place })
                ?? store.defaultCalendarForNewReminders()?.source else { throw Failure.noList }
        c.source = source
        try store.saveCalendar(c, commit: true)
    }

    static func editList(_ id: String, title: String, rgb: [Double]) throws {
        guard let c = store.calendar(withIdentifier: id) else { throw Failure.noList }
        if c.title != title { c.title = title }
        if zip(CalendarStore.rgb(c.cgColor), rgb).contains(where: { abs($0 - $1) > 0.01 }) {
            c.cgColor = CGColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        }
        try store.saveCalendar(c, commit: true)
    }

    static func deleteList(_ id: String) throws {
        guard let c = store.calendar(withIdentifier: id) else { return }
        try store.removeCalendar(c, commit: true)
    }

    /// The list new reminders go to in the Reminders app.
    static var defaultListID: String? { authorized && wanted ? store.defaultCalendarForNewReminders()?.calendarIdentifier : nil }

    // MARK: Repeats

    nonisolated private static let days: [(EKWeekday, String)] = [(.sunday, "SU"), (.monday, "MO"), (.tuesday, "TU"), (.wednesday, "WE"),
                                                      (.thursday, "TH"), (.friday, "FR"), (.saturday, "SA")]

    nonisolated static func rule(_ r: EKRecurrenceRule) -> String {
        var p: [String] = []
        switch r.frequency {
        case .daily: p.append("FREQ=DAILY")
        case .weekly: p.append("FREQ=WEEKLY")
        case .monthly: p.append("FREQ=MONTHLY")
        case .yearly: p.append("FREQ=YEARLY")
        @unknown default: p.append("FREQ=DAILY")
        }
        if r.interval > 1 { p.append("INTERVAL=\(r.interval)") }
        if let d = r.daysOfTheWeek, !d.isEmpty {
            p.append("BYDAY=" + d.compactMap { w in days.first { $0.0 == w.dayOfTheWeek }.map { (w.weekNumber == 0 ? "" : "\(w.weekNumber)") + $0.1 } }.joined(separator: ","))
        }
        for (name, numbers) in [("BYMONTHDAY", r.daysOfTheMonth), ("BYMONTH", r.monthsOfTheYear), ("BYWEEKNO", r.weeksOfTheYear),
                                ("BYYEARDAY", r.daysOfTheYear), ("BYSETPOS", r.setPositions)] {
            if let numbers, !numbers.isEmpty { p.append(name + "=" + numbers.map(\.stringValue).joined(separator: ",")) }
        }
        if let n = r.recurrenceEnd?.occurrenceCount, n > 0 { p.append("COUNT=\(n)") }
        if let end = r.recurrenceEnd?.endDate {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
            p.append("UNTIL=" + f.string(from: end))
        }
        return p.joined(separator: ";")
    }

    static func recurrence(_ rrule: String) -> EKRecurrenceRule? {
        let parts = ReminderRepeat.parts(rrule)
        guard let freq = parts.first(where: { $0.hasPrefix("FREQ=") })?.dropFirst(5) else { return nil }
        let frequency: EKRecurrenceFrequency
        switch freq {
        case "DAILY": frequency = .daily
        case "WEEKLY": frequency = .weekly
        case "MONTHLY": frequency = .monthly
        case "YEARLY": frequency = .yearly
        default: return nil
        }
        let interval = parts.first { $0.hasPrefix("INTERVAL=") }.flatMap { Int($0.dropFirst(9)) } ?? 1
        let byDay = parts.first { $0.hasPrefix("BYDAY=") }.map { v in
            v.dropFirst(6).split(separator: ",").compactMap { code in
                days.first { code.hasSuffix($0.1) }.map { EKRecurrenceDayOfWeek($0.0, weekNumber: Int(code.dropLast(2)) ?? 0) }
            }
        }
        func numbers(_ name: String) -> [NSNumber]? {
            parts.first { $0.hasPrefix(name + "=") }.map { $0.dropFirst(name.count + 1).split(separator: ",").compactMap { Int($0).map(NSNumber.init) } }
        }
        let count = parts.first { $0.hasPrefix("COUNT=") }.flatMap { Int($0.dropFirst(6)) }
        let end = count.map { EKRecurrenceEnd(occurrenceCount: max($0, 1)) } ?? ReminderRepeat.until(rrule).map { EKRecurrenceEnd(end: $0) }
        return EKRecurrenceRule(recurrenceWith: frequency, interval: interval, daysOfTheWeek: byDay, daysOfTheMonth: numbers("BYMONTHDAY"),
                                monthsOfTheYear: numbers("BYMONTH"), weeksOfTheYear: numbers("BYWEEKNO"), daysOfTheYear: numbers("BYYEARDAY"),
                                setPositions: numbers("BYSETPOS"), end: end)
    }

    /// `nextDue` can tell its next day.
    private static func isPlain(_ r: EKRecurrenceRule) -> Bool {
        let own: [[NSNumber]?] = [r.daysOfTheMonth, r.monthsOfTheYear, r.weeksOfTheYear, r.daysOfTheYear, r.setPositions]
        return own.allSatisfy { ($0 ?? []).isEmpty } && (r.frequency == .weekly || (r.daysOfTheWeek ?? []).isEmpty)
    }

    /// The next day of a repeat after `due`, or nil when it has ended.
    static func nextDue(after due: Date, rule: EKRecurrenceRule) -> Date? {
        let cal = Calendar.current
        let n = max(rule.interval, 1)
        var next: Date?
        if let days = rule.daysOfTheWeek, !days.isEmpty, rule.frequency == .weekly {
            let wanted = Set(days.map { $0.dayOfTheWeek.rawValue })
            var d = due
            for _ in 0..<(7 * n + 7) {
                d = cal.date(byAdding: .day, value: 1, to: d) ?? d
                if wanted.contains(cal.component(.weekday, from: d)) { next = d; break }
            }
        } else {
            let unit: Calendar.Component = switch rule.frequency {
            case .daily: .day
            case .weekly: .weekOfYear
            case .monthly: .month
            default: .year
            }
            next = cal.date(byAdding: unit, value: n, to: due)
        }
        if let end = rule.recurrenceEnd?.endDate, let n = next, n > end { return nil }
        return next
    }
}

#if GM_OPEN
extension CalendarSharing {
    /// As `GMAppleExtras` tells it; nil when it is not shared. Changing it is left to Apple's app.
    init?(apple d: [String: Any]) {
        guard d["shared"] as? Bool == true else { return nil }
        let people = (d["people"] as? [[String: String]] ?? []).map {
            CalendarSharee(address: $0["address"] ?? "", name: $0["name"] ?? "", status: "", readOnly: false)
        }
        self.init(supported: false, publishSupported: false, sharedWithMe: d["toMe"] as? Bool ?? false,
                  owner: d["owner"] as? String ?? "", publicUrl: "", people: people)
    }
}
#endif
