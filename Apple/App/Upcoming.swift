import SwiftUI

/// What the app found in a letter by itself, kept beside the letter so that it is read once.
struct LetterFound: Codable {
    var events: [DetectedEvent] = []
    var hasTicket = false
    /// What ties the letter to others about the same thing (`LetterReader.keys`).
    var keys: [String] = []

    /// A parcel on its way, when the letter speaks of one.
    var parcel: Parcel?

    /// Goes up when letters have to be read anew.
    static let key = "found2"
    static let empty = ""
}

/// A ticket or a booking still to come, from a letter.
struct UpcomingItem: Identifiable, Equatable {
    var letter: MessageHeader
    var event: DetectedEvent
    var hasTicket = false
    /// As the calendar has it, if it does.
    var held: CalEvent?
    var id: String { Upcoming.mark(letter, event) }
    /// The hour the person gave it in the calendar counts; a whole day there says less than the letter's hour.
    var when: (start: Date, end: Date, allDay: Bool) {
        if let held, !held.allDay || event.allDay || !Calendar.current.isDate(held.start, inSameDayAs: event.start) { return (held.start, held.end, held.allDay) }
        return (event.start, event.end, event.allDay)
    }
    static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.letter.isSame(as: b.letter) && a.event == b.event && a.hasTicket == b.hasTicket && a.held == b.held }
}

/// "Upcoming": the tickets, tables, rooms and journeys the letters of every mailbox speak of. Letters are read when
/// they come, opened or not, on the device only.
enum Upcoming {
    /// [mark: the day it is over]: what the person took out of the list.
    static let hiddenKey = "upcomingHidden"
    /// A ticket is bought up to a year ahead.
    static let days = 365

    static func mark(_ m: MessageHeader, _ e: DetectedEvent) -> String {
        (m.messageId.isEmpty ? "\(m.accountId)|\(m.mailbox)|\(m.uid)" : Snoozed.bare(m.messageId)) + "|\(Int(e.start.timeIntervalSince1970))"
    }

    private static var hiddenAll: [String: Double] { UserDefaults.standard.dictionary(forKey: hiddenKey) as? [String: Double] ?? [:] }
    static func hide(_ item: UpcomingItem) {
        var all = hiddenAll.filter { $0.value > Date.now.timeIntervalSince1970 }
        all[item.id] = item.event.end.timeIntervalSince1970
        UserDefaults.standard.set(all, forKey: hiddenKey)
    }

    static func hidden() -> Set<String> { Set(hiddenAll.keys) }

    /// One line for each thing: a confirmation, the tickets and a reminder speak of the same evening, and a newer
    /// letter that moves it or calls it off counts. `letters`: the newest first.
    static func list(_ letters: [(letter: MessageHeader, found: LetterFound)], now: Date) -> [UpcomingItem] {
        var out: [UpcomingItem] = []
        var newer: [(event: DetectedEvent, keys: Set<String>, letter: MessageHeader, alone: Bool)] = []
        for (letter, found) in letters {
            let keys = Set(found.keys)
            for e in found.events {
                let same = newer.first { n in
                    // There and back stand in one letter.
                    !n.letter.isSame(as: letter) && (isOne(n.event, e) || n.alone && !n.keys.isDisjoint(with: keys) && alike(n.event.title, e.title))
                }
                if let same {
                    if let i = out.firstIndex(where: { $0.id == mark(same.letter, same.event) }) {
                        out[i].hasTicket = out[i].hasTicket || found.hasTicket
                        if out[i].event.location.isEmpty { out[i].event.location = e.location }
                    }
                    continue
                }
                newer.append((e, keys, letter, found.events.count == 1))
                if !e.cancelled, e.end > now { out.append(UpcomingItem(letter: letter, event: e, hasTicket: found.hasTicket)) }
            }
        }
        return out.sorted { ($0.event.start, $0.event.title) < ($1.event.start, $1.event.title) }
    }

    private static func isOne(_ a: DetectedEvent, _ b: DetectedEvent) -> Bool {
        let near = a.allDay || b.allDay ? Calendar.current.isDate(a.start, inSameDayAs: b.start) : abs(a.start.timeIntervalSince(b.start)) <= 7200
        return near && (alike(a.title, b.title) || !a.allDay && a.start == b.start && alike(a.location, b.location))
    }

    private static func alike(_ a: String, _ b: String) -> Bool {
        let w = MailEvents.words(of: a, in: b)
        return w.known > 0 && w.known * 2 >= w.all
    }
}

extension MailStore {
    /// Soon, and once for however many folders changed meanwhile.
    func readLettersSoon() {
        guard !letterReadingPlanned else { return }
        letterReadingPlanned = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            self?.letterReadingPlanned = false
            await self?.readNewLetters()
        }
    }

    /// Looks into every letter of the last year whose text is on the device and that was not looked into yet.
    func readNewLetters() async {
        guard !readingLetters else { return readLettersSoon() }
        readingLetters = true
        defer { readingLetters = false }
        let engine = engine, ids = accounts.map(\.id), since = Int64(Date.now.timeIntervalSince1970) - Int64(Upcoming.days) * 86_400
        var any = false
        await fetchBookings(since: Int64(Date.now.timeIntervalSince1970) - 3 * 86_400, limit: 20)
        while !Task.isCancelled {
            let next = await Task.detached(priority: .utility) {
                (try? engine.lettersToRead(accountIds: ids, key: LetterFound.key, since: since, here: true, limit: 40)) ?? []
            }.value
            guard !next.isEmpty else { break }
            for m in next {
                if Task.isCancelled { return }
                let found = await look(into: m)
                any = any || found != LetterFound.empty
                // One that cannot be written down would be asked for again and again.
                guard (try? engine.saveTranslation(accountId: m.accountId, mailbox: m.mailbox, uid: m.uid, lang: LetterFound.key, model: "found", text: found)) != nil else { return }
            }
        }
        if any || !upcomingRead { await refreshUpcoming() }
    }

    /// What the letter holds, to be written down; empty for nothing.
    private func look(into m: MessageHeader) async -> String {
        let engine = engine
        // What came encrypted is not written down.
        guard !Blocklist.contains(m.fromAddr), Certificates.shared.seals[m.key]?.isEncrypted != true,
              let letter = try? await engine.messageBody(accountId: m.accountId, mailbox: m.mailbox, uid: m.uid) else { return LetterFound.empty }
        // Most letters hold nothing: seen away from the main thread, before anything else is done with them.
        let files = letter.attachments.contains { WalletTicket.isTicket(name: $0.filename, mime: $0.mimeType) || $0.mimeType.lowercased().contains("calendar") || $0.filename.lowercased().hasSuffix(".ics") }
        var (words, booked, parcel) = await Task.detached(priority: .utility) {
            let words = MailEvents.words(of: letter), sent = Date(timeIntervalSince1970: TimeInterval(m.dateUnix))
            let parcel = sent.timeIntervalSinceNow < -40 * 86_400 ? nil : ParcelReader.read(subject: m.subject, words: words, html: letter.html, from: m.fromName, address: m.fromAddr, sent: sent,
                                                                                              orders: MailEventLinks.orderNumbers(in: m.subject + "\n" + words))
            return (words, MailEvents.isBooked(m.subject + "\n" + words), parcel)
        }.value
        // Letters about parcels are what the forgers like best.
        if parcel != nil, await ForgeryBanner.warning(for: m, store: self) != nil { parcel = nil }
        func said(_ found: LetterFound) -> String { found.events.isEmpty && found.parcel == nil ? LetterFound.empty : (try? JSONEncoder().encode(found)).flatMap { String(data: $0, encoding: .utf8) } ?? LetterFound.empty }
        // A letter about something the calendar has from an earlier one, or of a sender whose way of writing is known.
        let first = LetterReader(message: m, letter: letter, store: self, words: words)
        let tied = first.isTied, known = LearnedDates.knows(m.fromAddr)
        guard files || booked || tied || known || letter.html?.range(of: "ld+json", options: .caseInsensitive) != nil else { return said(LetterFound(parcel: parcel)) }
        let reader = first
        let got = await reader.read()
        await LetterNotices.look(at: m, reader, got.events)
        // The mailbox's own sorting may take a confirmation for an advertisement; an order number is in no advertisement.
        let advert = MailCategorizer.shared.category(for: m, store: self) == .promotions && !LetterDays.has(m.subject + "\n" + words, MailEvents.boughtWords)
        let events = got.events.filter { e in
            guard !e.delivery else { return false }
            switch e.source {
            // What asks the person stands in the calendar by itself.
            case .invitation: return !["REQUEST", "REPLY", "CANCEL"].contains(e.method)
            case .ticket: return true
            case .text: return booked && !advert || got.learned
            }
        }
        guard !events.isEmpty else { return said(LetterFound(parcel: parcel)) }
        var found = LetterFound(events: events, hasTicket: !got.tickets.isEmpty || !got.links.isEmpty, keys: reader.keys(events), parcel: parcel)
        for i in found.events.indices {
            found.events[i].ics = ""
            if found.events[i].source == .text, let title = await reader.title(of: found.events[i], body: words) { found.events[i].title = title }
        }
        return said(found)
    }

    /// The list, and which of it the calendar has.
    func refreshUpcoming() async {
        let engine = engine, ids = accounts.map(\.id), hidden = Upcoming.hidden()
        let gone = Parcels.hidden()
        var (items, coming) = await Task.detached(priority: .utility) {
            let all = ((try? engine.letterReadings(accountIds: ids, key: LetterFound.key)) ?? []).compactMap { r in
                (try? JSONDecoder().decode(LetterFound.self, from: Data(r.said.utf8))).map { (letter: r.letter, found: $0) }
            }
            return (Upcoming.list(all, now: .now).filter { !hidden.contains($0.id) }, Parcels.list(all.compactMap { l in l.found.parcel.map { (l.letter, $0) } }, hidden: gone, now: .now))
        }.value
        var held: [HeldLetters.Held] = []
        for i in items.indices {
            guard let letter = try? await engine.messageBody(accountId: items[i].letter.accountId, mailbox: items[i].letter.mailbox, uid: items[i].letter.uid) else { continue }
            let reader = LetterReader(message: items[i].letter, letter: letter, store: self)
            items[i].held = await reader.compare([items[i].event]).held[items[i].event.id]
            if let e = items[i].held, !items[i].event.cancelled { held.append(.init(letter: reader.key, letterStart: items[i].event.start, title: e.title, start: e.start, end: e.end, keys: reader.keys([]), sent: items[i].letter.dateUnix)) }
        }
        items = items.filter { $0.when.end > .now }.sorted { ($0.when.start, $0.event.title) < ($1.when.start, $1.event.title) }
        if coming != parcels { Motion.run(Motion.smooth) { parcels = coming } }
        upcomingRead = true
        HeldLetters.remember(held)
        await LetterNotices.plan(items)
        guard items != upcoming else { return }
        Motion.run(Motion.smooth) { upcoming = items }
    }

    /// Older letters of which only the head is here: those whose subject speaks of a booking are fetched and read.
    func readOldBookings() async {
        await fetchBookings(since: Int64(Date.now.timeIntervalSince1970) - Int64(Upcoming.days) * 86_400, limit: 80)
        await readNewLetters()
    }

    /// The same for the letters of the last weeks, whatever their subject: parcels are not older.
    func readParcels() async {
        await fetchBookings(since: Int64(Date.now.timeIntervalSince1970) - 30 * 86_400, limit: 60)
        await readNewLetters()
    }

    /// Only the head of most letters is on the device until they are opened. Those that by it speak of an order, a booking,
    /// or of something the calendar already has are fetched whole.
    private func fetchBookings(since: Int64, limit: Int) async {
        let engine = engine, ids = accounts.map(\.id)
        let heads = await Task.detached(priority: .utility) {
            ((try? engine.lettersToRead(accountIds: ids, key: LetterFound.key, since: since, here: false, limit: 5000)) ?? []).filter { $0.size < 5_000_000 }
                .map { ($0, MailEvents.isBooked($0.subject) || MailEvents.isBooked($0.subject + "\n" + $0.preview) || LetterDays.has($0.subject, MailEvents.orderWords) || Gist.isAboutParcel($0.subject)) }
        }.value
        let wanted = heads.filter { h in
            h.1 || LearnedDates.knows(h.0.fromAddr) || LetterReader(message: h.0, letter: MessageBody(uid: h.0.uid, html: nil, text: h.0.preview, attachments: []), store: self).isTied
        }
        for (m, _) in wanted.prefix(limit) {
            if Task.isCancelled { return }
            _ = try? await engine.messageBody(accountId: m.accountId, mailbox: m.mailbox, uid: m.uid)
        }
    }

    /// From the list into the calendar, with its tickets.
    func addToCalendar(_ item: UpcomingItem, _ calendarID: String) async -> Bool {
        guard let letter = await body(for: item.letter) else { return false }
        let reader = LetterReader(message: item.letter, letter: letter, store: self), got = await reader.read()
        guard await reader.add(item.event, to: calendarID, among: got.events, tickets: got.tickets) else { return false }
        await refreshUpcoming()
        return true
    }
}

#if DEBUG
extension Upcoming {
    /// Several letters about one thing are one line; what is over or called off is none.
    static func check() -> [String] {
        let day = LetterSamples.day
        func at(_ plus: Int, _ h: Int) -> Date { Calendar.current.date(byAdding: .hour, value: plus * 24 + h, to: day)! }
        var n: UInt32 = 0
        func letter(_ age: Int, _ keys: [String], _ events: [DetectedEvent], ticket: Bool = false) -> (letter: MessageHeader, found: LetterFound) {
            n += 1
            let m = MessageHeader(accountId: "a", mailbox: "INBOX", uid: n, subject: "", fromName: "", fromAddr: "", toAddrs: "", ccAddrs: "", replyTo: "", messageId: "<\(n)@x>", inReplyTo: "",
                                  references: "", dateUnix: Int64(1_000_000 - age), seen: true, flagged: false, hasAttachments: false, preview: "", size: 0)
            return (m, LetterFound(events: events, hasTicket: ticket, keys: keys))
        }
        func event(_ title: String, _ start: Date, place: String = "", cancelled: Bool = false, allDay: Bool = false) -> DetectedEvent {
            DetectedEvent(source: .text, title: title, start: start, end: start.addingTimeInterval(allDay ? 86_400 : 7200), allDay: allDay, location: place, notes: "", organizer: "", cancelled: cancelled,
                          repeatFrequency: nil, repeatInterval: 1, evidence: "")
        }
        func lines(_ l: [(letter: MessageHeader, found: LetterFound)]) -> [String] { list(l, now: .now).map { "\($0.event.title) \(Calendar.current.dateComponents([.day], from: day, to: $0.event.start).day!) \($0.hasTicket)" } }
        let tests: [(String, [String], [String])] = [
            ("the confirmation, then the tickets", lines([letter(1, ["order:B"], [event("Winter Gala", at(0, 19))]), letter(5, ["order:A"], [event("Winter Gala", at(0, 20), place: "Hall")], ticket: true)]), ["Winter Gala 0 true"]),
            ("moved by a newer letter", lines([letter(1, ["order:A"], [event("Winter Gala", at(7, 20))]), letter(5, ["order:A"], [event("Winter Gala", at(0, 20))])]), ["Winter Gala 7 false"]),
            ("called off", lines([letter(1, ["order:A"], [event("Winter Gala", at(0, 20), cancelled: true)]), letter(5, ["order:A"], [event("Winter Gala", at(0, 20))])]), []),
            ("there and back in one letter", lines([letter(1, ["order:A"], [event("Berlin – Vienna", at(0, 8)), event("Vienna – Berlin", at(3, 8))])]), ["Berlin – Vienna 0 false", "Vienna – Berlin 3 false"]),
            ("two evenings of one series", lines([letter(1, ["order:B"], [event("Jazz Night", at(7, 20))]), letter(5, ["order:A"], [event("Jazz Night", at(0, 20))])]), ["Jazz Night 0 false", "Jazz Night 7 false"]),
            ("two things at one hour", lines([letter(1, [], [event("Winter Gala", at(0, 20), place: "Hall")]), letter(5, [], [event("Table at Linde", at(0, 20), place: "Market Street")])]), ["Table at Linde 0 false", "Winter Gala 0 false"]),
            ("what is over", lines([letter(1, [], [event("Winter Gala", .now.addingTimeInterval(-90_000))])]), []),
        ]
        return tests.filter { $0.1 != $0.2 }.map { "upcoming, \($0.0): \($0.1), not \($0.2)" }
    }
}
#endif
