import Foundation

/// Calendars and lists of reminders: each becomes one of the same name there, and its entries go over whole, as files
/// (`calendar_copy_step` in the core). A copy made here is not shown and does not ring: everything would be there twice.
struct FilesCopyWork: CopyWork {
    let todos: Bool
    let rest = 300.0

    private var engine: MailEngine { MailStore.shared.engine }
    private var part: OwnPart { todos ? .reminders : .calendars }

    private var accounts: [ImportPlace.Account] { ImportPlace.accounts(todos: todos).filter { $0.id != CopyPlace.own } }

    var sources: [CopyPlace] {
        [CopyPlace.own(part)] + accounts.filter { $0.state != .never && !takesNoFiles($0.id) }.compactMap { place($0) }
    }

    var targets: [CopyPlace] {
        [CopyPlace.own(part)] + accounts.compactMap { a in
            place(a, never: a.state == .never ? a.note : takesNoFiles(a.id) ? String(localized: "Exchange и Outlook не принимают копию календаря.") : nil)
        }
    }

    private func place(_ a: ImportPlace.Account, never: String? = nil) -> CopyPlace? {
        MailStore.shared.allAccounts.first { $0.id == a.id }.map { CopyPlace.mailbox($0, never: never) }
    }

    /// Exchange hands an event out turn by turn and takes no files. Microsoft's lists of tasks are copied one by one.
    private func takesNoFiles(_ account: String) -> Bool {
        guard !todos else { return false }
        guard let a = MailStore.shared.allAccounts.first(where: { $0.id == account }) else { return true }
        return a.protocol == .ews || a.protocol == .graph || MailStore.shared.isMicrosoft(account)
            || ((try? engine.calendarCachedCalendars(accountId: account)) ?? []).contains { CalendarStore.isExchange(account: account, calendar: $0.id) }
    }

    func open(_ account: String) async -> String? {
        let mail = MailStore.shared
        guard account != CopyPlace.own, let a = mail.allAccounts.first(where: { $0.id == account }), !(todos ? a.useReminders : a.useCalendar) else { return nil }
        if mail.isMicrosoft(account) { return await mail.allowMicrosoft(account, calendar: !todos, reminders: todos) }
        do { _ = try await engine.calendarDiscover(accountId: account, server: a.calendarServer) } catch {
            return String(localized: "Календарь на сервере не найден.") + "\n" + mail.message(for: error)
        }
        // What kind of server it is shows only now.
        if let now = ImportPlace.accounts(todos: todos).first(where: { $0.id == account }), now.state == .never { return now.note }
        return takesNoFiles(account) ? String(localized: "Exchange и Outlook не принимают копию календаря.") : nil
    }

    func close(_ account: String) { MailStore.shared.closeMicrosoft(account) }

    func copy(from: String, to: String, box: AccountCopy.Box, all: Bool, step: (AccountCopy.Box) -> Bool) async throws {
        var box = box
        let whole = all || !box.whole
        if from != CopyPlace.own { _ = try await engine.calendarSyncCalendars(accountId: from) }
        let originals = try engine.calendarCachedCalendars(accountId: from).filter { (todos ? $0.todos : $0.events) && !$0.readOnly }
        try await read(from, originals.map(\.id), whole)
        if to != CopyPlace.own { _ = try await engine.calendarSyncCalendars(accountId: to) }

        // A calendar that is gone counts no longer; what is known of its copy stays, should it come back.
        let here = Set(originals.map { from + "|" + $0.id })
        for key in box.parts.keys where key.hasPrefix(from + "|") && !here.contains(key) {
            (box.parts[key]!.there, box.parts[key]!.total) = (0, 0)
            box.parts[key]!.missed = [:]
        }
        // Where each goes, first of all: then the other side is read once.
        for c in originals {
            let key = from + "|" + c.id
            var part = box.parts[key] ?? .init()
            let there = try engine.calendarCachedCalendars(accountId: to).filter { (todos ? $0.todos : $0.events) && !$0.readOnly }
            if !there.contains(where: { $0.id == part.place }) {
                // Deleted there: it stays away until the copy is asked for once more.
                if box.parts[key] != nil, !whole { (part.place, part.there) = ("", 0) } else {
                    part.marks = [:]
                    let taken = Set(box.parts.values.map(\.place))
                    if let same = there.first(where: { $0.name == name(c) && !taken.contains($0.id) }) { part.place = same.id } else { part.place = try await make(c, from, to) }
                }
            }
            box.parts[key] = part
            guard step(box) else { return }
        }
        try await read(to, originals.compactMap { box.parts[from + "|" + $0.id]?.place }.filter { !$0.isEmpty }, whole)

        for c in originals {
            let key = from + "|" + c.id
            guard var part = box.parts[key], !part.place.isEmpty else { continue }
            var again = all
            while true {
                let out = try await engine.calendarCopyStep(
                    fromAccount: from, fromCalendar: c.id, toAccount: to, toCalendar: part.place,
                    marks: part.marks.map { CopyMark(uid: $0.key, print: $0.value.print, href: $0.value.href) },
                    refused: part.missed.map { CopyRefused(uid: $0.key, title: $0.value.title, why: $0.value.why, print: $0.value.print) },
                    all: again, most: to == CopyPlace.own ? 500 : 10)
                part.marks = Dictionary(out.marks.map { ($0.uid, .init(print: $0.print, href: $0.href)) }) { a, _ in a }
                part.missed = Dictionary(out.refused.map { r in (r.uid, .init(title: r.title, why: String(localized: "Сервер ответил неожиданно: \(r.why)"), print: r.print)) }) { a, _ in a }
                (part.there, part.total) = (Int(out.there), Int(out.total))
                // What was refused is asked once more at the start only, or it would never end.
                again = false
                box.parts[key] = part
                guard step(box) else { return }
                if out.left == 0 { break }
            }
        }
        box.whole = true
        _ = step(box)
    }

    /// The first time all of it, later the years on the screen: those are read anyway.
    private func read(_ account: String, _ ids: [String], _ whole: Bool) async throws {
        guard account != CopyPlace.own, !ids.isEmpty else { return }
        if todos { _ = try await engine.reminderSync(accountId: account, listIds: ids); return }
        let cal = Calendar.current, year = cal.component(.year, from: .now), shown = CalendarStore.window(around: year)
        let years = whole ? 1970...(year + 20) : shown
        let from = cal.date(from: DateComponents(year: years.lowerBound, month: 1, day: 2)) ?? .now, to = cal.date(from: DateComponents(year: years.upperBound + 1, month: 1, day: 1)) ?? .now
        try await engine.calendarReadFiles(accountId: account, calendarIds: ids, fromUnix: Int64(from.timeIntervalSince1970), toUnix: Int64(to.timeIntervalSince1970))
    }

    private func name(_ c: CalendarSource) -> String {
        guard c.accountId == CopyPlace.own else { return c.name }
        if c.id == "main", c.name == "Календарь" { return String(localized: "Календарь") }
        if c.id == "reminders" { return String(localized: "Напоминания") }
        return c.name
    }

    private func make(_ c: CalendarSource, _ from: String, _ to: String) async throws -> String {
        let id: String
        if to == CopyPlace.own {
            // The same one on every device, and the same as when the calendar was brought in by hand.
            let address = MailStore.shared.allAccounts.first { $0.id == from }?.email.lowercased() ?? from
            id = OwnCloud.hash(["copy", address, c.id])
            if try !engine.ownLists().contains(where: { $0.id == id }) { try engine.ownPutList(list: OwnList(id: id, name: name(c), color: c.colorHex, todos: todos)) }
        } else {
            id = try await (todos ? engine.reminderCreateList(accountId: to, name: name(c), colorHex: c.colorHex)
                : engine.calendarCreate(accountId: to, name: name(c), colorHex: c.colorHex)).id
        }
        if todos { RemindersStore.shared.hideCopy(ReminderList.id(to, id)) } else { CalendarStore.shared.hidden.insert(CalendarStore.remoteID(to, id)) }
        return id
    }

    func done() async {
        if todos { RemindersStore.shared.reloadSoon() } else {
            CalendarStore.shared.quiet()
            CalendarStore.shared.ownCopied()
        }
    }
}
