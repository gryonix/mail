import Foundation

/// Many events into one calendar of the app or of a server: singles as they are, series with what was moved and deleted
/// in them. Copies of Apple's calendars and files for a calendar that takes no files (Exchange, Microsoft) come through here.
@MainActor
enum EventCopy {
    typealias Item = AppleImport.Item
    typealias Series = (first: Item, turns: [Item])

    /// One that was not copied, told by its name, its day and the reason.
    struct Missed: Identifiable, Sendable {
        let id = UUID()
        let title: String
        var day: Date?
        let why: String
    }

    /// In words. What the app itself refused is not blamed on a server.
    nonisolated static func why(_ error: Error) -> String {
        if case MailError.Protocol(let message) = error { return message.prefix(1).uppercased() + message.dropFirst() }
        return MailStore.text(for: error)
    }

    private static func missed(_ i: Item, _ error: Error) -> Missed {
        // The reason alone: names of events do not belong in the log.
        DebugLog.write("event copy: \(error)")
        return Missed(title: i.title, day: i.start, why: why(error))
    }

    /// The events of a file, for a calendar that takes them one at a time.
    static func write(ics: String, to target: String) async -> IcsTransfer.Outcome {
        let engine = MailStore.shared.engine
        let from = Calendar.current.date(from: DateComponents(year: 1970, month: 1, day: 2))!, until = Calendar.current.date(byAdding: .year, value: 10, to: .now)!
        let (singles, series) = await Task.detached(priority: .userInitiated) { () -> ([Item], [Series]) in
            let read = engine.calendarFileContents(ics: ics, fromUnix: Int64(from.timeIntervalSince1970), toUnix: Int64(until.timeIntervalSince1970))
            var turns = Dictionary(grouping: read.turns, by: \.uid)
            let series = read.series.map { s -> Series in
                let first = item(s)
                return (first, (turns.removeValue(forKey: s.uid) ?? []).map { r in
                    var t = item(r)
                    t.detached = t.slot != t.start || t.title != first.title || t.location != first.location || t.notes != first.notes
                        || t.end.timeIntervalSince(t.start) != first.end.timeIntervalSince(first.start) && !t.allDay
                    return t
                })
            }
            return (turns.values.joined().map(item).sorted { $0.start < $1.start }, series)
        }.value
        return await write(singles, series, to: target, from: from, until: until)
    }

    nonisolated private static func item(_ r: CalendarEventRecord) -> Item {
        var i = Item()
        i.uid = r.uid
        i.title = r.title; i.location = r.location; i.notes = r.notes; i.url = r.url
        i.start = Date(timeIntervalSince1970: Double(r.startUnix)); i.end = Date(timeIntervalSince1970: Double(r.endUnix))
        i.allDay = r.allDay
        i.zone = r.timeZone.isEmpty ? "UTC" : r.timeZone
        i.rrule = r.rrule
        i.alarms = [r.alarmMinutes, r.alarm2Minutes].filter { $0 >= 0 }.map(Int.init)
        i.free = r.showsFree
        i.slot = r.recurrenceIdUnix.map { Date(timeIntervalSince1970: Double($0)) }
        return i
    }

    /// What an earlier copy brought is left alone. `step` hears how many of how many are done.
    static func write(_ singles: [Item], _ series: [Series], to target: String, from: Date, until: Date, step: @escaping (Int, Int) -> Void = { _, _ in }) async -> IcsTransfer.Outcome {
        var result = IcsTransfer.Outcome()
        guard let to = CalendarStore.parts(of: target) else { return result }
        let engine = MailStore.shared.engine, exchange = CalendarStore.isExchange(account: to.account, calendar: to.calendar)
        // An Exchange server is asked for each year on its own: none before the first event.
        let earliest = (singles + series.flatMap { [$0.first] + $0.turns }).map(\.start).min() ?? from
        let a = Int64((exchange ? max(from, earliest.addingTimeInterval(-86_400)) : from).timeIntervalSince1970), b = Int64(until.timeIntervalSince1970)
        if to.account != "local" {
            do { _ = try await engine.calendarSyncEvents(accountId: to.account, calendarIds: [to.calendar], fromUnix: a, toUnix: b) } catch {
                // Not knowing what is there, a copy would double it.
                DebugLog.write("event copy: \(error)")
                result.failed = singles.count + series.count
                result.missed = [Missed(title: String(localized: "Календарь не ответил"), why: why(error))]
                return result
            }
        }
        let kept = (try? engine.calendarCachedEvents(accountId: to.account, calendarIds: [to.calendar], fromUnix: a, toUnix: b)) ?? []
        let uids = Set(kept.map(\.uid)), keys = Set(kept.map { AppleImport.key($0.title, $0.startUnix) })
        let total = singles.count + series.count
        var done = 0, fresh: [Series] = []

        func save(_ i: Item, uid: String, rule: String?) async throws -> CalendarEventRecord {
            CalendarStore.shared.quiet()
            return try await engine.calendarSaveEvent(accountId: to.account, input: input(i, uid: uid, calendar: to.calendar, rule: rule, exchange: exchange), scope: .allEvents)
        }

        for i in singles {
            if Task.isCancelled { break }
            let uid = turnID(i)
            if uids.contains(uid) || uids.contains(i.uid) || keys.contains(i.key) { result.already += 1 } else {
                do { _ = try await save(i, uid: uid, rule: nil); result.events += 1 } catch { result.failed += 1; result.missed.append(missed(i, error)) }
            }
            done += 1
            step(done, total)
        }
        for s in series {
            if Task.isCancelled { break }
            let uid = copyID(s.first.uid)
            if uids.contains(uid) || uids.contains(s.first.uid) || s.turns.contains(where: { keys.contains($0.key) }) { result.already += 1 } else {
                do {
                    let saved = try await save(s.first, uid: uid, rule: s.first.rrule)
                    if exchange { fresh.append(s) } else {
                        do {
                            for t in try await fit(saved, to: s.turns, from: max(a, saved.startUnix), until: b) { _ = try await save(t, uid: turnID(t), rule: nil) }
                            result.events += 1
                        } catch {
                            // Half a series shows meetings that do not happen: taken back, and told as not done.
                            let now = try? engine.calendarCachedEvents(accountId: to.account, calendarIds: [to.calendar], fromUnix: a, toUnix: b).first { $0.uid == uid }
                            if let now { try? await engine.calendarDeleteEvent(accountId: to.account, calendarId: to.calendar, href: now.href, etag: now.etag, recurrenceIdUnix: nil, scope: .allEvents) }
                            throw error
                        }
                    }
                } catch { result.failed += 1; result.missed.append(missed(s.first, error)) }
            }
            done += 1
            step(done, total)
        }
        if !fresh.isEmpty {
            // Also when it was stopped: what was written so far is put right.
            let written = fresh
            let (fine, wrong) = await Task { await settle(written, account: to.account, calendar: to.calendar, before: keys, from: a, until: b) }.value
            result.events += fine
            result.failed += wrong.count
            result.missed += wrong
        }
        return result
    }

    /// A whole day is a day, whatever hour it is named by.
    private static func mark(_ t: Int64, allDay: Bool) -> Int64 {
        allDay ? Int64(Calendar.current.startOfDay(for: Date(timeIntervalSince1970: Double(t) + 43_200)).timeIntervalSince1970) : t
    }
    private static func mark(_ d: Date, allDay: Bool) -> Int64 { mark(Int64(d.timeIntervalSince1970), allDay: allDay) }

    /// A saved series is made like the one it is copied from: turns that were changed there are changed, turns that were
    /// deleted there (nobody names them, they are simply absent) are deleted. Returned: changed turns with no place in it.
    private static func fit(_ saved: CalendarEventRecord, to turns: [Item], from: Int64, until: Int64) async throws -> [Item] {
        let engine = MailStore.shared.engine, whole = saved.allDay
        func now() async throws -> [CalendarEventRecord] {
            try await Task.detached {
                try engine.calendarCachedEvents(accountId: saved.accountId, calendarIds: [saved.calendarId], fromUnix: from, toUnix: until)
                    .filter { $0.uid == saved.uid && $0.recurrenceIdUnix != nil }
            }.value
        }
        var loose: [Item] = []
        for t in turns where t.detached {
            guard let slot = t.slot, let r = try await now().first(where: { mark($0.recurrenceIdUnix!, allDay: whole) == mark(slot, allDay: whole) }) else { loose.append(t); continue }
            var i = input(t, uid: r.uid, calendar: r.calendarId, rule: nil, exchange: false)
            i.href = r.href; i.etag = r.etag; i.recurrenceIdUnix = r.recurrenceIdUnix
            _ = try await engine.calendarSaveEvent(accountId: r.accountId, input: i, scope: .thisOne)
        }
        let there = Set(turns.compactMap { $0.slot.map { mark($0, allDay: whole) } })
        while let r = try await now().first(where: { !there.contains(mark($0.recurrenceIdUnix!, allDay: whole)) }) {
            try await engine.calendarDeleteEvent(accountId: r.accountId, calendarId: r.calendarId, href: r.href, etag: r.etag,
                                                 recurrenceIdUnix: r.recurrenceIdUnix, scope: .thisOne)
        }
        return loose
    }

    /// The same for Exchange and Microsoft. The server lays a series out into turns with ids of its own, so all that was
    /// written is read back once, and each turn is known by the name of its series and its hour. `before` is what was there.
    private static func settle(_ written: [Series], account: String, calendar: String, before: Set<String>, from: Int64, until: Int64) async -> (fine: Int, wrong: [Missed]) {
        let engine = MailStore.shared.engine
        func name(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces).lowercased() }
        let records: [CalendarEventRecord]
        do {
            records = try await engine.calendarSyncEvents(accountId: account, calendarIds: [calendar], fromUnix: from, toUnix: until)
                .filter { $0.hasRepeat && !before.contains(AppleImport.key($0.title, $0.startUnix)) }
        } catch { return (0, written.map { missed($0.first, error) }) }
        let byName = Dictionary(grouping: records) { name($0.title) }
        var fine = 0, wrong: [Missed] = []
        for (title, group) in Dictionary(grouping: written, by: { name($0.first.title) }) {
            let whole = group.contains { $0.first.allDay }, turns = group.flatMap(\.turns)
            let there = Set(turns.compactMap { $0.slot.map { mark($0, allDay: whole) } })
            var moved = Dictionary(turns.filter { $0.detached && $0.slot != nil }.map { (mark($0.slot!, allDay: whole), $0) }, uniquingKeysWith: { a, _ in a })
            func single(_ t: Item) async throws {
                _ = try await engine.calendarSaveEvent(accountId: account, input: input(t, uid: "", calendar: calendar, rule: nil, exchange: true), scope: .allEvents)
            }
            var at: CalendarEventRecord?
            do {
                for r in byName[title] ?? [] {
                    at = r
                    CalendarStore.shared.quiet()
                    let hour = mark(r.startUnix, allDay: whole)
                    if there.contains(hour), moved[hour] == nil { continue }
                    if let t = moved.removeValue(forKey: hour) {
                        var i = input(t, uid: r.uid, calendar: calendar, rule: nil, exchange: true)
                        i.href = r.href; i.etag = r.etag; i.recurrenceIdUnix = r.recurrenceIdUnix
                        if (try? await engine.calendarSaveEvent(accountId: account, input: i, scope: .thisOne)) != nil { continue }
                        // Microsoft lets no turn pass its neighbour: it becomes an event of its own.
                        try await single(t)
                    }
                    try await engine.calendarDeleteEvent(accountId: account, calendarId: calendar, href: r.href, etag: r.etag, recurrenceIdUnix: r.recurrenceIdUnix, scope: .thisOne)
                }
                for t in moved.values { try await single(t) }
                fine += group.count
            } catch {
                // Half a series shows meetings that do not happen.
                if let at { try? await engine.calendarDeleteEvent(accountId: account, calendarId: calendar, href: at.href, etag: at.etag, recurrenceIdUnix: at.recurrenceIdUnix, scope: .allEvents) }
                wrong.append(missed(group[0].first, error))
                fine += group.count - 1
            }
        }
        return (fine, wrong)
    }

    /// The copy has an id of its own: a server refuses one id twice, and a letter from an organiser
    /// must not change a copy.
    static func copyID(_ uid: String) -> String { "apple-\(uid)" }
    private static func turnID(_ i: Item) -> String { copyID(i.uid) + (i.slot.map { "-\(Int($0.timeIntervalSince1970))" } ?? "") }

    /// Exchange and Microsoft take one alert, and no link: that goes under the notes.
    private static func input(_ i: Item, uid: String, calendar: String, rule: String?, exchange: Bool) -> CalendarEventInput {
        let link = exchange && !i.url.isEmpty && !i.notes.contains(i.url)
        return CalendarEventInput(
            calendarId: calendar, href: "", etag: "", uid: uid, title: i.title, location: i.location,
            notes: link ? (i.notes + "\n" + i.url).trimmingCharacters(in: .newlines) : i.notes, url: exchange ? "" : i.url,
            startUnix: Int64(i.start.timeIntervalSince1970), endUnix: Int64(max(i.end, i.start).timeIntervalSince1970), allDay: i.allDay,
            timeZone: i.zone, rrule: rule, recurrenceIdUnix: nil,
            alarmMinutes: Int32(clamping: (exchange ? i.alarms.last : i.alarms.first) ?? -1), travelMinutes: nil, attachmentsAdd: [], attachmentsRemove: [],
            showsFree: i.free, alarm2Minutes: exchange ? -1 : Int32(clamping: i.alarms.dropFirst().first ?? -1), isPrivate: nil)
    }
}
