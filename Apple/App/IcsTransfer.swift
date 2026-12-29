import EventKit
import Foundation

/// Moving events and reminders in and out of the app as `.ics` files (iCalendar),
/// the format every calendar and reminders app reads.
@MainActor
enum IcsTransfer {
    struct Outcome {
        var events = 0
        var reminders = 0
        var failed = 0
        var already = 0
        var problem: String?
        /// Those that did not arrive, each with its reason.
        var missed: [EventCopy.Missed] = []

        mutating func add(_ o: Outcome) {
            events += o.events; reminders += o.reminders; failed += o.failed; already += o.already; missed += o.missed
            if events + reminders + already == 0 { problem = o.problem ?? problem } else { problem = nil }
        }

        var summary: String {
            if let problem { return problem }
            var parts: [String] = []
            if events > 0 { parts.append(String(localized: "Событий: \(events)")) }
            if reminders > 0 { parts.append(String(localized: "Напоминаний: \(reminders)")) }
            if already > 0 { parts.append(String(localized: "Уже было: \(already)")) }
            if failed > 0 { parts.append(String(localized: "Не удалось: \(failed)")) }
            return parts.isEmpty ? String(localized: "В файле нет событий и напоминаний.") : parts.joined(separator: " · ")
        }
    }

    // MARK: Export

    /// Every calendar shown and every reminder, in one file in the temporary folder.
    static func exportEverything() async -> URL? {
        var body: [String] = []
        let calendars = CalendarStore.shared
        for source in calendars.sources {
            for cal in source.calendars where !cal.id.hasPrefix("rem|") {
                if let p = CalendarStore.parts(of: cal.id) {
                    if let ics = try? MailStore.shared.engine.calendarExport(accountId: p.account, calendarId: p.calendar) {
                        body += inner(ics)
                    }
                } else if let ek = calendars.store.calendar(withIdentifier: cal.id) {
                    body += systemEvents(in: ek)
                }
            }
        }
        body += RemindersStore.shared.items.flatMap(todo)
        return write(body, name: String(localized: "Календари и напоминания"))
    }

    /// One list of reminders as a file.
    static func export(list: ReminderList) -> URL? {
        let items = RemindersStore.shared.items.filter { $0.listKey == list.id }
        return write(items.flatMap(todo), name: list.title)
    }

    private static func write(_ lines: [String], name: String) -> URL? {
        var out = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//gryonix//gryonixMail//EN"]
        out += lines
        out.append("END:VCALENDAR")
        let text = out.map(fold).joined(separator: "\r\n") + "\r\n"
        let safe = name.replacingOccurrences(of: "/", with: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safe).ics")
        do { try text.write(to: url, atomically: true, encoding: .utf8) } catch { return nil }
        return url
    }

    /// What is inside a file's VCALENDAR: its events and time zones.
    private static func inner(_ ics: String) -> [String] {
        unfold(ics).filter { l in
            let u = l.uppercased()
            return !(u == "BEGIN:VCALENDAR" || u == "END:VCALENDAR" || u.hasPrefix("VERSION:") || u.hasPrefix("PRODID:") || u.hasPrefix("METHOD:") || u.hasPrefix("CALSCALE:"))
        }
    }

    private static func systemEvents(in calendar: EKCalendar) -> [String] {
        let store = CalendarStore.shared.store
        let from = Calendar.current.date(byAdding: .year, value: -2, to: .now)!
        let to = Calendar.current.date(byAdding: .year, value: 2, to: .now)!
        var out: [String] = []
        var seen = Set<String>()
        // The system hands repeating events out once per turn; the file keeps the rule once.
        for e in store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: [calendar])) {
            let uid = e.calendarItemExternalIdentifier ?? e.calendarItemIdentifier
            if e.hasRecurrenceRules, seen.contains(uid) { continue }
            seen.insert(uid)
            out.append("BEGIN:VEVENT")
            out.append("UID:\(uid)")
            out.append("DTSTAMP:\(utc(.now))")
            if e.isAllDay {
                out.append("DTSTART;VALUE=DATE:\(day(e.startDate))")
                out.append("DTEND;VALUE=DATE:\(day(Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: e.endDate))!))")
            } else {
                out.append("DTSTART:\(utc(e.startDate))")
                out.append("DTEND:\(utc(e.endDate))")
            }
            out.append("SUMMARY:\(escape(e.title ?? ""))")
            if let l = e.location, !l.isEmpty { out.append("LOCATION:\(escape(l))") }
            if let n = e.notes, !n.isEmpty { out.append("DESCRIPTION:\(escape(n))") }
            if let u = e.url { out.append("URL:\(u.absoluteString)") }
            if let rule = e.recurrenceRules?.first, e.hasRecurrenceRules {
                let r = SystemReminders.rule(rule)
                if !r.isEmpty { out.append("RRULE:\(r)") }
            }
            out.append("END:VEVENT")
        }
        return out
    }

    private static func todo(_ r: Reminder) -> [String] {
        var out = ["BEGIN:VTODO", "UID:\(r.uid.isEmpty ? r.id : r.uid)", "DTSTAMP:\(utc(.now))", "SUMMARY:\(escape(r.title))"]
        if !r.notes.isEmpty { out.append("DESCRIPTION:\(escape(r.notes))") }
        if !r.url.isEmpty { out.append("URL:\(r.url)") }
        if let due = r.due {
            out.append(r.dueAllDay ? "DUE;VALUE=DATE:\(day(due))" : "DUE:\(utc(due))")
        }
        if r.priority != .none { out.append("PRIORITY:\(r.priority.rawValue)") }
        if !r.rrule.isEmpty { out.append("RRULE:\(r.rrule)") }
        if !r.parentUID.isEmpty { out.append("RELATED-TO:\(r.parentUID)") }
        if r.flagged { out.append("X-APPLE-FLAGGED:TRUE") }
        if r.completed {
            out.append("STATUS:COMPLETED")
            out.append("COMPLETED:\(utc(r.completedAt ?? .now))")
        } else {
            out.append("STATUS:NEEDS-ACTION")
        }
        if let m = r.alertMinutes, r.due != nil {
            out += ["BEGIN:VALARM", "ACTION:DISPLAY", "DESCRIPTION:\(escape(r.title))", "TRIGGER:-PT\(m)M", "END:VALARM"]
        }
        out.append("END:VTODO")
        return out
    }

    // MARK: Import

    /// A file with a calendar, read and looked at, before it is said where it goes.
    struct File: Identifiable, Sendable {
        let id: String, title: String, text: String
        let events: Int, todos: Int
    }

    /// Nil when it is none.
    static func look(_ url: URL) async -> File? {
        guard let text = read(url) else { return nil }
        let lines = unfold(text)
        guard lines.contains(where: { $0.uppercased() == "BEGIN:VCALENDAR" }) else { return nil }
        let (_, events, todos) = split(lines)
        let name = unescape(value("X-WR-CALNAME", in: lines) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return File(id: url.absoluteString, title: name.isEmpty ? url.deletingPathExtension().lastPathComponent : name, text: text, events: events.count, todos: todos.count)
    }

    private static func read(_ url: URL) -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    /// Events go to `calendarID` (a calendar the app keeps), reminders to `listKey`.
    static func importFile(_ url: URL, calendarID: String?, listKey: String?) async -> Outcome {
        guard let text = read(url) else {
            return Outcome(problem: String(localized: "Файл не открылся."))
        }
        return await importText(text, calendarID: calendarID, listKey: listKey)
    }

    enum Only { case events, todos }

    /// `skip`: the ids of events that are there already and stay as they are.
    static func importText(_ text: String, calendarID: String?, listKey: String?, only: Only? = nil, skip: Set<String> = []) async -> Outcome {
        let lines = unfold(text)
        guard lines.contains(where: { $0.uppercased() == "BEGIN:VCALENDAR" }) else {
            return Outcome(problem: String(localized: "Это не файл календаря (.ics)."))
        }
        var outcome = Outcome()
        var (zones, events, todos) = split(lines)
        if only == .events { todos = [] }
        if only == .todos { events = [] }

        if !events.isEmpty {
            if let calendarID, let to = CalendarStore.parts(of: calendarID), CalendarStore.isExchange(account: to.account, calendar: to.calendar) {
                // It takes events and no files.
                let whole = ["BEGIN:VCALENDAR", "VERSION:2.0"] + zones + events.flatMap(\.1) + ["END:VCALENDAR"]
                outcome.add(await EventCopy.write(ics: whole.joined(separator: "\r\n") + "\r\n", to: calendarID))
            } else if let calendarID {
                // One file per event (with its changed turns), as a calendar server keeps them.
                for (uid, group) in events {
                    if Task.isCancelled { break }
                    if skip.contains(uid) { outcome.already += 1; continue }
                    let ics = (["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//gryonix//gryonixMail//EN"] + zones + group + ["END:VCALENDAR"]).joined(separator: "\r\n") + "\r\n"
                    do { _ = try await CalendarStore.shared.keep(ics, into: calendarID); outcome.events += 1 } catch {
                        DebugLog.write("event file: \(error)")
                        outcome.failed += 1
                        outcome.missed.append(.init(title: unescape(value("SUMMARY", in: group) ?? ""), why: EventCopy.why(error)))
                    }
                }
                CalendarStore.shared.notice = nil
            } else {
                outcome.failed += events.count
            }
        }

        if !todos.isEmpty {
            let store = RemindersStore.shared
            if let key = listKey, let list = store.list(key) {
                // The same file read twice brings nothing twice.
                let known = Set(store.allItems.filter { $0.listKey == key }.map(\.uid)), microsoft = MailStore.shared.isMicrosoft(list.accountID)
                for t in todos {
                    if Task.isCancelled { break }
                    var r = Reminder(accountID: list.accountID, listID: list.listID)
                    if let uid = value("UID", in: t) {
                        if known.contains(uid) { outcome.already += 1; continue }
                        r.uid = uid
                    }
                    apply(t, to: &r)
                    if let why = await store.save(microsoft ? r.forToDo : r) { outcome.failed += 1; outcome.missed.append(.init(title: r.title, day: r.due, why: why)) } else { outcome.reminders += 1 }
                }
            } else {
                outcome.failed += todos.count
            }
        }
        if outcome.events + outcome.reminders == 0, outcome.failed > 0, outcome.missed.isEmpty {
            outcome.problem = String(localized: "Ничего не загрузилось: нет календаря или списка, куда можно записывать.")
        }
        return outcome
    }

    /// Time zones, events grouped by UID, and the reminders, each one's lines.
    private static func split(_ lines: [String]) -> ([String], [(String, [String])], [[String]]) {
        var zones: [String] = []
        var events: [(String, [String])] = []
        var todos: [[String]] = []
        var current: [String] = []
        var kind = ""
        var depth = 0
        for l in lines {
            let u = l.uppercased()
            if depth == 0 {
                if u == "BEGIN:VEVENT" || u == "BEGIN:VTODO" || u == "BEGIN:VTIMEZONE" {
                    kind = String(u.dropFirst(6)); depth = 1; current = [l]
                }
                continue
            }
            current.append(l)
            if u.hasPrefix("BEGIN:") { depth += 1 }
            if u.hasPrefix("END:") { depth -= 1 }
            if depth == 0 {
                switch kind {
                case "VTIMEZONE": zones += current
                case "VTODO": todos.append(current)
                default:
                    let uid = value("UID", in: current) ?? UUID().uuidString
                    var block = current
                    if value("UID", in: current) == nil { block.insert("UID:\(uid)", at: 1) }
                    if let i = events.firstIndex(where: { $0.0 == uid }) { events[i].1 += block } else { events.append((uid, block)) }
                }
            }
        }
        return (zones, events, todos)
    }

    private static func apply(_ t: [String], to r: inout Reminder) {
        // Only the reminder's own lines count, not those of its alarms.
        var own: [String] = []
        var depth = 0
        for l in t {
            let u = l.uppercased()
            if u.hasPrefix("BEGIN:") { depth += 1; continue }
            if u.hasPrefix("END:") { depth -= 1; continue }
            if depth == 1 { own.append(l) }
        }
        r.title = unescape(value("SUMMARY", in: own) ?? "")
        if r.title.isEmpty { r.title = String(localized: "Без названия") }
        r.notes = unescape(value("DESCRIPTION", in: own) ?? "")
        r.url = value("URL", in: own) ?? ""
        if let line = own.first(where: { name(of: $0) == "DUE" }) {
            let (date, allDay) = parseDate(line)
            r.due = date
            r.dueAllDay = allDay
        }
        if let p = value("PRIORITY", in: own).flatMap(Int.init), p > 0 {
            r.priority = p <= 4 ? .high : p == 5 ? .medium : .low
        }
        r.rrule = value("RRULE", in: own) ?? ""
        r.flagged = value("X-APPLE-FLAGGED", in: own)?.uppercased() == "TRUE"
        let status = value("STATUS", in: own)?.uppercased() ?? ""
        if status == "COMPLETED" || own.contains(where: { name(of: $0) == "COMPLETED" }) {
            r.completed = true
            r.completedAt = own.first(where: { name(of: $0) == "COMPLETED" }).flatMap { parseDate($0).0 } ?? .now
        }
        if let trigger = t.first(where: { name(of: $0) == "TRIGGER" }), let m = minutes(trigger), r.due != nil {
            r.alertMinutes = m
        }
    }

    // MARK: iCalendar text

    private static func unfold(_ text: String) -> [String] {
        var out: [String] = []
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            if (raw.hasPrefix(" ") || raw.hasPrefix("\t")), !out.isEmpty {
                out[out.count - 1] += raw.dropFirst()
            } else if !raw.isEmpty {
                out.append(String(raw))
            }
        }
        return out
    }

    /// Lines longer than 75 bytes go on in lines that start with a space.
    private static func fold(_ line: String) -> String {
        guard line.utf8.count > 75 else { return line }
        var parts: [String] = []
        var cur = ""
        var bytes = 0
        for ch in line {
            let n = String(ch).utf8.count
            if bytes + n > (parts.isEmpty ? 75 : 74) {
                parts.append(cur); cur = ""; bytes = 0
            }
            cur.append(ch); bytes += n
        }
        parts.append(cur)
        return parts.joined(separator: "\r\n ")
    }

    private static func name(of line: String) -> String {
        let head = line.prefix { $0 != ":" }
        return String(head.prefix { $0 != ";" }).uppercased()
    }

    private static func value(_ key: String, in lines: [String]) -> String? {
        guard let l = lines.first(where: { name(of: $0) == key }), let i = l.firstIndex(of: ":") else { return nil }
        return String(l[l.index(after: i)...])
    }

    private static func parseDate(_ line: String) -> (Date?, Bool) {
        guard let i = line.firstIndex(of: ":") else { return (nil, false) }
        let v = String(line[line.index(after: i)...]).trimmingCharacters(in: .whitespaces)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        if v.count == 8 {
            f.dateFormat = "yyyyMMdd"
            f.timeZone = .current
            return (f.date(from: v), true)
        }
        if v.hasSuffix("Z") {
            f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
            f.timeZone = TimeZone(identifier: "UTC")
        } else {
            f.dateFormat = "yyyyMMdd'T'HHmmss"
            if let r = line[..<i].range(of: "TZID=", options: .caseInsensitive) {
                let tz = String(line[r.upperBound..<i].prefix { $0 != ";" }).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                f.timeZone = TimeZone(identifier: tz) ?? .current
            } else {
                f.timeZone = .current
            }
        }
        return (f.date(from: v), false)
    }

    /// "-PT15M", "-PT1H", "-P1D" before the due time, in minutes.
    private static func minutes(_ line: String) -> Int? {
        guard let i = line.firstIndex(of: ":") else { return nil }
        var v = line[line.index(after: i)...].uppercased()
        guard v.hasPrefix("-P") || v.hasPrefix("P") else { return nil }
        v = v.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "P", with: "").replacingOccurrences(of: "T", with: "")
        var total = 0, num = ""
        for c in v {
            if c.isNumber { num.append(c); continue }
            let n = Int(num) ?? 0; num = ""
            switch c {
            case "W": total += n * 7 * 24 * 60
            case "D": total += n * 24 * 60
            case "H": total += n * 60
            case "M": total += n
            default: break
            }
        }
        return total
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ";", with: "\\;")
            .replacingOccurrences(of: ",", with: "\\,").replacingOccurrences(of: "\n", with: "\\n")
    }

    private static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\,", with: ",").replacingOccurrences(of: "\\;", with: ";")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    /// An event as an invitation other calendars understand: from `me`, to these people.
    static func invitation(_ d: EventDraft, from me: (name: String, email: String), to guests: [(name: String, email: String)]) -> String {
        // A name in quotes cannot hold quotes or line breaks.
        func plain(_ s: String) -> String { s.filter { !$0.isNewline && $0 != "\"" } }
        var out = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//gryonix//gryonixMail//EN", "METHOD:REQUEST", "BEGIN:VEVENT",
                   "UID:\(UUID().uuidString)@gryonix", "DTSTAMP:\(utc(.now))", "SEQUENCE:0", "STATUS:CONFIRMED", "SUMMARY:\(escape(d.title))"]
        if d.allDay {
            // The file names the day after the last one.
            let after = Calendar.current.date(byAdding: .day, value: 1, to: d.end) ?? d.end
            out += ["DTSTART;VALUE=DATE:\(day(d.start))", "DTEND;VALUE=DATE:\(day(after))"]
        } else {
            out += ["DTSTART:\(utc(EventDraft.instant(d.start, in: d.zone)))", "DTEND:\(utc(EventDraft.instant(d.end, in: d.zone)))"]
        }
        if !d.location.isEmpty { out.append("LOCATION:\(escape(d.location))") }
        if !d.notes.isEmpty { out.append("DESCRIPTION:\(escape(d.notes))") }
        out.append("ORGANIZER;CN=\"\(plain(me.name))\":mailto:\(plain(me.email))")
        out += guests.map { "ATTENDEE;CN=\"\(plain($0.name))\";ROLE=REQ-PARTICIPANT;PARTSTAT=NEEDS-ACTION;RSVP=TRUE:mailto:\(plain($0.email))" }
        out += ["END:VEVENT", "END:VCALENDAR"]
        return out.map(fold).joined(separator: "\r\n") + "\r\n"
    }

    private static func utc(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f.string(from: d)
    }

    private static func day(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyyMMdd"
        return f.string(from: d)
    }

    // MARK: The app's own data, for iCloud Drive

    /// The app's own calendars and lists, each event and reminder marked with the name of the
    /// calendar or list it is in, so another device can put it in the same place.
    static func ownExport() -> String {
        var body: [String] = []
        for source in CalendarStore.shared.sources {
            for cal in source.calendars {
                guard let p = CalendarStore.parts(of: cal.id), p.account == "local",
                      let ics = try? MailStore.shared.engine.calendarExport(accountId: p.account, calendarId: p.calendar) else { continue }
                for l in inner(ics) {
                    body.append(l)
                    if l.uppercased() == "BEGIN:VEVENT" { body.append("X-GRYONIX-CALENDAR:\(escape(cal.title))") }
                }
            }
        }
        let store = RemindersStore.shared
        for list in store.allLists where list.isLocal {
            for r in store.allItems where r.listKey == list.id {
                var t = todo(r)
                t.insert("X-GRYONIX-LIST:\(escape(list.title))", at: 1)
                body += t
            }
        }
        var out = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//gryonix//gryonixMail//EN"] + body + ["END:VCALENDAR"]
        out = out.map(fold)
        return out.joined(separator: "\r\n") + "\r\n"
    }

    /// What another device wrote: events and reminders this device does not have yet (or newer
    /// turns of them) go into the calendars and lists of the same names, made when missing.
    static func mergeOwn(_ text: String) async -> Outcome {
        var outcome = Outcome()
        let (zones, events, todos) = split(unfold(text))
        let calendars = CalendarStore.shared
        var byTitle: [String: String] = [:]
        for source in calendars.sources {
            for cal in source.calendars where CalendarStore.parts(of: cal.id)?.account == "local" { byTitle[cal.title] = cal.id }
        }
        for (_, group) in events {
            let title = unescape(value("X-GRYONIX-CALENDAR", in: group) ?? "")
            var target = byTitle[title] ?? CalendarStore.remoteID("local", "main")
            if !title.isEmpty, byTitle[title] == nil,
               let made = try? await MailStore.shared.engine.calendarCreate(accountId: "local", name: title, colorHex: "#3478F6") {
                target = CalendarStore.remoteID("local", made.id)
                byTitle[title] = target
                calendars.refreshCalendars()
            }
            let clean = group.filter { name(of: $0) != "X-GRYONIX-CALENDAR" }
            let ics = (["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//gryonix//gryonixMail//EN"] + zones + clean + ["END:VCALENDAR"]).joined(separator: "\r\n") + "\r\n"
            if await calendars.importInvitation(ics, into: target) != nil { outcome.events += 1 } else { outcome.failed += 1 }
        }
        calendars.notice = nil

        let store = RemindersStore.shared
        let known = Set(store.allItems.filter { $0.accountID == "local" }.map(\.uid))
        for t in todos {
            guard let uid = value("UID", in: t), !known.contains(uid) else { continue }
            let title = unescape(value("X-GRYONIX-LIST", in: t) ?? "")
            var list = store.allLists.first { $0.isLocal && $0.title == title } ?? store.allLists.first { $0.id == "local|reminders" }
            if list?.title != title, !title.isEmpty {
                _ = await store.createList(name: title, rgb: ReminderExtras.colors[5], accountID: "local")
                list = store.allLists.first { $0.isLocal && $0.title == title } ?? list
            }
            guard let list else { continue }
            var r = Reminder(accountID: list.accountID, listID: list.listID)
            r.uid = uid
            apply(t, to: &r)
            if await store.save(r) == nil { outcome.reminders += 1 } else { outcome.failed += 1 }
        }
        return outcome
    }

    // MARK: Where imports go

    /// A calendar the app keeps that events may be written to: the app's own, else one on a server.
    static var importCalendarID: String? {
        let model = CalendarStore.shared
        let own = model.invitationCalendarID
        let writable = model.writableSources.flatMap(\.calendars).filter { CalendarStore.isRemote($0.id) && $0.writable }
        if writable.contains(where: { $0.id == own }) { return own }
        return writable.first?.id
    }
}
