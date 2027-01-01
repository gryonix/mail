import Foundation

/// What a newer letter says differently from the event already in the calendar.
struct EventChange {
    var event: CalEvent
    var time = false, place = false, link = false, notes = false
    var any: Bool { time || place || link || notes }

    /// Most letters name no end; the length then is only a guess, and the event keeps the one it has.
    static func endIsGuessed(_ e: DetectedEvent) -> Bool { e.source == .text && !e.allDay && [3600, 7200].contains(e.end.timeIntervalSince(e.start)) }
    func end(_ e: DetectedEvent) -> Date { Self.endIsGuessed(e) && !event.allDay ? e.start.addingTimeInterval(event.end.timeIntervalSince(event.start)) : e.end }
    var summary: String {
        var parts: [String] = []
        if time { parts.append(String(localized: "время")) }
        if place { parts.append(String(localized: "место")) }
        if link { parts.append(String(localized: "ссылка на звонок")) }
        if notes { parts.append(String(localized: "заметки")) }
        return parts.joined(separator: ", ")
    }
}

/// Reads what a letter is about: its tickets, its events, and how they stand to the calendar. The cards above an open
/// letter use it, and so does the app for letters nobody has opened (`Upcoming`).
@MainActor
struct LetterReader {
    let message: MessageHeader
    let letter: MessageBody
    let store: MailStore
    /// The letter's words without its markup.
    let words: String

    init(message: MessageHeader, letter: MessageBody, store: MailStore, words: String? = nil) {
        self.message = message
        self.letter = letter
        self.store = store
        self.words = words ?? MailEvents.words(of: letter)
    }

    var key: String { "\(message.accountId)|\(message.mailbox)|\(message.uid)" }

    // MARK: What it is about

    struct Found {
        var events: [DetectedEvent] = []
        var tickets: [WalletTicket] = []
        var links: [WalletLink] = []
        /// Found the way the person showed it once for this sender (`LearnedDates`).
        var learned = false
    }

    func read() async -> Found {
        var out = Found()
        out.tickets = await readTickets()
        // Invitations first: exact, and they say who asks and whether it is cancelled.
        // A letter with a calendar file never gets a guess from its words or the model.
        for data in await MailInvitations.files(of: message, body: letter, store: store).files {
            out.events += MailEvents.parseICS(data)
        }
        // A ticket says exactly what it is for and when.
        if out.events.isEmpty { out.events = WalletTicket.events(out.tickets) }
        // So does the part of the letter written for machines.
        if out.events.isEmpty { out.events = MailEvents.markup(html: letter.html ?? "") }
        // Words only when there is no invitation: it would be the same event twice.
        if out.events.isEmpty {
            let (subject, words, plain) = (message.subject, words, letter.text), sent = Date(timeIntervalSince1970: TimeInterval(message.dateUnix))
            out.events = await Task.detached(priority: .userInitiated) {
                let events = MailEvents.inWords(subject: subject, body: words, sent: sent)
                guard events.isEmpty, let plain, plain != words else { return events }
                return MailEvents.inWords(subject: subject, body: plain, sent: sent)
            }.value
            // "Your tickets are attached": then they say when it is.
            if out.events.isEmpty { out.events = await readPapers(sent: sent) }
            // Shown once by the person: better than a guess, not better than a booking.
            if LearnedDates.knows(message.fromAddr), out.events.isEmpty || !MailEvents.isBooked(subject + "\n" + words) {
                let shown = LearnedDates.events(from: message.fromAddr, subject: subject, body: words, sent: sent)
                if !shown.isEmpty { out.events = shown; out.learned = true }
            }
            // "Your booking is cancelled", without a word of when it was to be: an earlier letter said that.
            if out.events.isEmpty, let link = MailEventLinks.find(keys: keys([])), link.end > .now,
               MailEvents.isCalledOff(subject: subject, Gist.answerAlone(subject: subject, words)) {
                out.events = [DetectedEvent(source: .text, title: link.title, start: link.start, end: link.end, allDay: false, location: link.location ?? "", notes: "", organizer: "",
                                            cancelled: true, repeatFrequency: nil, repeatInterval: 1, evidence: link.title, names: [link.title])]
                out.learned = true
            }
        }
        out.events = Array(out.events.prefix(3))
        for i in out.events.indices where out.events[i].source == .text && !out.learned {
            guard let title = MailEvents.visitTitle(out.events[i].title, subject: message.subject, text: words, from: message.fromName) else { continue }
            out.events[i].title = title
            // Named from the letter: the model does not think up another one.
            out.events[i].names = [title]
        }
        if out.tickets.isEmpty { out.links = WalletLinks.find(html: letter.html, text: letter.text) }
        return out
    }

    /// The events in the PDF tickets of a letter that itself names no day.
    private func readPapers(sent: Date) async -> [DetectedEvent] {
        if let kept = Self.papers[key] { return kept }
        let pdfs = letter.attachments.filter { ($0.mimeType.lowercased().contains("pdf") || $0.filename.lowercased().hasSuffix(".pdf")) && $0.size < 10_000_000 }
        guard !pdfs.isEmpty else { return [] }
        // A long search through the whole letter: not while its page slides in.
        let about = message.subject + "\n" + words + "\n", names = pdfs.map { $0.filename.replacingOccurrences(of: "_", with: " ") }
        let booked = await Task.detached(priority: .userInitiated) { names.map { MailEvents.isBooking(about + $0) } }.value
        let papers = zip(pdfs, booked).filter(\.1).map(\.0).prefix(3)
        guard !papers.isEmpty else { return [] }
        var out: [DetectedEvent] = []
        for item in papers {
            guard let data = try? await store.engine.attachmentData(accountId: message.accountId, mailbox: message.mailbox, uid: message.uid, index: item.index),
                  let said = try? await ImportReader.read(name: "ticket.pdf", data: data).text, !Task.isCancelled else { continue }
            // Every person has a ticket of their own for the same evening.
            for e in MailEvents.inWords(subject: message.subject, body: said, sent: sent) where !out.contains(where: { $0.start == e.start }) { out.append(e) }
        }
        guard !Task.isCancelled else { return [] }
        Self.papers[key] = out
        return out
    }

    /// What the PDFs said, so a letter opened again does not read them again.
    private static var papers: [String: [DetectedEvent]] = [:]

    /// The Wallet tickets among the letter's files.
    private func readTickets() async -> [WalletTicket] {
        var files: [Data] = []
        for item in letter.attachments.filter({ WalletTicket.isTicket(name: $0.filename, mime: $0.mimeType) }).prefix(10) {
            if let data = try? await store.engine.attachmentData(accountId: message.accountId, mailbox: message.mailbox,
                                                                 uid: message.uid, index: item.index) { files.append(data) }
        }
        // Those behind links that were pressed before.
        if files.isEmpty { files = WalletLinks.find(html: letter.html, text: letter.text).filter { $0.kind == .apple }.compactMap { WalletLinks.kept($0.url) } }
        #if DEBUG && os(iOS)
        if let path = TicketTestView.path, let data = try? Data(contentsOf: URL(fileURLWithPath: path)) { files.append(data) }
        #endif
        var seen: Set<String> = []
        return files.flatMap(WalletTicket.read).filter { seen.insert($0.id).inserted }
    }

    /// The title thought up by the person's model for an event found by guessing; nil when there is none.
    func title(of e: DetectedEvent, body: String) async -> String? {
        if let known = knownTitle(of: e) { return known }
        let title = await MailEvents.smartTitle(subject: message.subject, event: e, body: body, from: message.fromName, store: store)
        if let title {
            let id = titleKey(e)
            var kept = Self.titles.filter { $0[0] != id }
            kept.append([id, title])
            Self.titles = kept.suffix(300)
        }
        return title
    }

    /// The title thought up for it before, today or last week.
    func knownTitle(of e: DetectedEvent) -> String? {
        let id = titleKey(e)
        return e.source == .text && !e.delivery ? Self.titles.last { $0[0] == id }?[1] : nil
    }

    private func titleKey(_ e: DetectedEvent) -> String { "\(message.messageId.isEmpty ? key : message.messageId)|\(Int(e.start.timeIntervalSince1970))" }

    /// Titles already thought up, so a letter opened again does not ask again. On the device only.
    private static var titles: [[String]] = (UserDefaults.standard.array(forKey: "eventTitles") as? [[String]] ?? []).filter { $0.count == 2 } {
        didSet { UserDefaults.standard.set(titles, forKey: "eventTitles") }
    }

    // MARK: The calendar

    struct Compared {
        /// The calendar's own event for each one found, whatever it is called there.
        var held: [String: CalEvent] = [:]
        var there: Set<String> = []
        /// Events an earlier letter of the same conversation (or order) put in the calendar differently.
        var changed: [String: EventChange] = [:]
    }

    /// A booking sends two letters about one meeting: a confirmation, and an invitation with the guest's
    /// name put after the title. The same hours and one title beginning with the other make it one.
    private static func sameMeeting(_ held: CalEvent, _ e: DetectedEvent) -> Bool {
        guard !e.allDay, !held.allDay, abs(held.start.timeIntervalSince(e.start)) < 60, abs(held.end.timeIntervalSince(e.end)) < 60 else { return false }
        let a = held.title.lowercased(), b = e.title.lowercased()
        return min(a.count, b.count) >= 8 && (a.hasPrefix(b) || b.hasPrefix(a))
    }

    /// Which of them the calendar already has: the same title near the same time.
    /// And whether an earlier letter of this conversation put one there at another
    /// time ("arriving today 13:45–17:45", then "now 15:00–19:00"): that one is
    /// offered to be moved.
    func compare(_ found: [DetectedEvent]) async -> Compared {
        guard let first = found.map(\.start).min(), let last = found.map(\.end).max() else { return Compared() }
        let model = CalendarStore.shared, cal = Calendar.current
        // The whole days: tickets may stand there with the hour the doors open, or without one.
        let from = cal.startOfDay(for: first), to = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: last)) ?? last
        var seen: Set<String> = []
        let there = (await Self.stored(from, to))
            .filter { !$0.cancelled && !$0.isSpecial && !$0.isReminder && seen.insert($0.id).inserted }
        let text = message.subject + "\n" + words, links = keys(found)
        let letters = Set(links.filter { $0.hasPrefix("id:") }.map { String($0.dropFirst(3)) })
        var match: [String: CalEvent] = [:]
        for e in found {
            match[e.id] = there.first {
                Self.sameMeeting($0, e) || $0.title.caseInsensitiveCompare(e.title) == .orderedSame && abs($0.start.timeIntervalSince(e.start)) < 3600
                    && abs($0.end.timeIntervalSince(e.end)) < 60 * 5 + (e.source == .text ? 3600 : 0)
            } ?? there.first {
                let link = $0.remote?.url ?? model.ekEvent(for: $0)?.url?.absoluteString ?? ""
                return MailEvents.isSame(.init(title: $0.title, start: $0.start, end: $0.end, allDay: $0.allDay, link: link, place: $0.location), e, letter: text, ids: letters, alone: found.count == 1)
            }
        }
        var out = Compared(held: match, there: Set(match.keys))
        if let link = MailEventLinks.find(keys: links) {
            if let event = await Self.event(of: link) {
                // What the person changed in the calendar by hand is right as it is: the letter is compared with what
                // letters said before, not with that.
                let timeByHand = abs(event.start.timeIntervalSince(link.start)) >= 60 || abs(event.end.timeIntervalSince(link.end)) >= 60
                let placeByHand = link.location.map { $0 != event.location } ?? false, notesByHand = link.notes.map { $0 != event.notes } ?? false
                let newer = link.letter.map { message.dateUnix > $0 } ?? true
                // Read again, the letter it was made from changes nothing: the person may have put the event right by hand.
                let made = event.remote?.url ?? model.ekEvent(for: event)?.url?.absoluteString ?? ""
                let own = !made.isEmpty && made == LetterLink.to(message)
                // There and back are two events: the one in the calendar speaks for its own half only.
                let about = found.count == 1 ? found : found.filter { $0.title.caseInsensitiveCompare(event.title) == .orderedSame || abs($0.start.timeIntervalSince(event.start)) < 3600 }
                for e in about where !own && e.cancelled { out.there.insert(e.id); out.held[e.id] = out.held[e.id] ?? event }
                for e in about where own { out.there.insert(e.id); out.held[e.id] = out.held[e.id] ?? event }
                for e in about where !own && !e.cancelled && !e.isPast {
                    // Only what the new letter does say counts: one without an address does not take it away.
                    var c = EventChange(event: event)
                    let saidAnew = abs(link.start.timeIntervalSince(e.start)) >= 60 || !EventChange.endIsGuessed(e) && abs(link.end.timeIntervalSince(e.end)) >= 60
                    c.time = newer && saidAnew && (abs(event.start.timeIntervalSince(e.start)) >= 60 || abs(event.end.timeIntervalSince(c.end(e))) >= 60)
                        && (!timeByHand || LetterDays.has(text, LetterNotices.movedWords))
                    c.place = newer && !placeByHand && !e.location.isEmpty && e.location != (link.location ?? event.location)
                    c.link = newer && !e.url.isEmpty && e.url != (link.url ?? "")
                    c.notes = newer && !notesByHand && !e.notes.isEmpty && e.notes != (link.notes ?? event.notes)
                    if c.any {
                        out.changed[e.id] = c
                        out.there.remove(e.id)
                    } else {
                        out.there.insert(e.id)
                        out.held[e.id] = event
                    }
                }
            }
        } else if found.count == 1, let e = found.first, match[e.id] == nil, let said = HeldLetters.find(keys: links, not: key), said.end > .now, message.dateUnix > said.sent ?? 0,
                  let event = await model.events(from: said.start.addingTimeInterval(-3600), to: said.end.addingTimeInterval(3600)).first(where: { $0.title == said.title && abs($0.start.timeIntervalSince(said.start)) < 60 }) {
            // Put there by hand, so only the letters can be compared with each other: the calendar may have the hour of the doors.
            if e.cancelled {
                out.held[e.id] = event
                out.there.insert(e.id)
            } else if !e.isPast, abs(said.letterStart.timeIntervalSince(e.start)) >= 60, LetterDays.has(text, LetterNotices.movedWords) {
                out.changed[e.id] = EventChange(event: event, time: true, place: event.location.isEmpty && !e.location.isEmpty)
            }
        }
        // Moved or renamed by hand, or put there on another device: the event still leads back to this letter.
        let way = LetterLink.to(message), lost = found.filter { out.held[$0.id] == nil && out.changed[$0.id] == nil && !out.there.contains($0.id) }
        if !way.isEmpty, !lost.isEmpty {
            let made = await Self.wide(from, to).filter { Self.link(of: $0) == way }
            for e in lost {
                guard let event = found.count == 1 && made.count == 1 ? made.first : made.first(where: { $0.title.caseInsensitiveCompare(e.title) == .orderedSame }) else { continue }
                out.held[e.id] = event
                out.there.insert(e.id)
            }
        }
        return out
    }

    private static func link(of e: CalEvent) -> String { e.remote?.url ?? CalendarStore.shared.ekEvent(for: e)?.url?.absoluteString ?? "" }

    /// The events as the calendars have them now, those of subscriptions too. What the calendar's page holds may be a moment
    /// older than the person's last change, and the letter would offer to take that back.
    private static func stored(_ from: Date, _ to: Date) async -> [CalEvent] {
        let model = CalendarStore.shared
        return await model.eventsEverywhere(from: from, to: to) + model.events(from: from, to: to).filter { $0.remote?.accountID == "subs" }
    }

    /// Two months to each side: that far an event is looked for that is not where it was put.
    private static func wide(_ from: Date, _ to: Date) async -> [CalEvent] {
        var seen: Set<String> = []
        return await CalendarStore.shared.eventsEverywhere(from: from.addingTimeInterval(-60 * 86_400), to: to.addingTimeInterval(60 * 86_400))
            .filter { !$0.cancelled && !$0.isSpecial && !$0.isReminder && seen.insert($0.id).inserted }
    }

    /// The event that was made from a letter, also after the person moved or renamed it.
    private static func event(of link: MailEventLinks.Link) async -> CalEvent? {
        func named(_ e: CalEvent) -> Bool { e.title.caseInsensitiveCompare(link.title) == .orderedSame }
        let around = await stored(link.start.addingTimeInterval(-3600), link.end.addingTimeInterval(3600))
        if let event = around.first(where: { named($0) && abs($0.start.timeIntervalSince(link.start)) < 60 }) { return event }
        let all = await wide(link.start, link.end)
        if let url = link.url, !url.isEmpty {
            let made = all.filter { Self.link(of: $0) == url }
            if let event = made.first(where: named) ?? (made.count == 1 ? made.first : nil) { return event }
        }
        // By its name alone only when there is one such, not a lesson of every week.
        let same = all.filter { named($0) && abs($0.start.timeIntervalSince(link.start)) < 14 * 86_400 }
        return same.count == 1 ? same.first : nil
    }

    /// What ties letters about one thing together: the conversation (Message-ID,
    /// In-Reply-To, References), an order number, and for a parcel the item's name.
    func keys(_ found: [DetectedEvent]) -> [String] {
        var keys: [String] = []
        let ids = ([message.messageId, message.inReplyTo] + message.references.split(whereSeparator: \.isWhitespace).map(String.init))
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")) }.filter { !$0.isEmpty }
        keys += ids.map { "id:" + $0 }
        keys += MailEventLinks.orderNumbers(in: message.subject + "\n" + words).map { "order:" + $0 }
        keys += found.map(\.uid).filter { !$0.isEmpty }.map { "uid:" + $0 }
        if let e = found.first(where: \.delivery) {
            keys.append("parcel:" + (message.fromAddr.split(separator: "@").last.map(String.init).map { $0.lowercased() } ?? "") + "|" + e.title.lowercased())
        }
        return keys
    }

    /// It speaks of something an earlier letter put in the calendar, or the person did.
    var isTied: Bool {
        let k = keys([])
        return MailEventLinks.find(keys: k) != nil || HeldLetters.find(keys: k, not: key) != nil
    }

    /// The calendar's event rewritten with what the newer letter says.
    func update(_ change: EventChange, to e: DetectedEvent, among found: [DetectedEvent]) async -> Bool {
        let model = CalendarStore.shared
        let event = change.event
        var draft: EventDraft
        if event.remote != nil {
            draft = EventDraft(remote: event)
        } else if let real = model.ekEvent(for: event) {
            draft = EventDraft(real, occurrence: event.start)
        } else {
            return false
        }
        if change.time { draft.start = e.start; draft.end = change.end(e); draft.allDay = e.allDay }
        if change.place { draft.location = e.location }
        if change.link { draft.url = e.url }
        if change.notes { draft.notes = e.notes }
        let saved = event.remote != nil ? await model.saveRemote(draft, futures: false) == nil : model.save(draft, futures: false)
        if saved {
            MailEventLinks.remember(keys: keys(found), title: event.title, start: draft.start, end: draft.end,
                                    location: draft.location, url: draft.url, notes: e.notes.isEmpty ? draft.notes : e.notes, letter: message.dateUnix)
        }
        return saved
    }

    func add(_ e: DetectedEvent, to calendarID: String, among found: [DetectedEvent], tickets: [WalletTicket]) async -> Bool {
        let model = CalendarStore.shared
        var draft = EventDraft(e, calendarID: calendarID)
        if e.url.isEmpty, !message.messageId.isEmpty {
            // As Apple Mail does: the event leads back to the letter it came from.
            draft.url = LetterLink.to(message)
        }
        // The app's own and server calendars are written by the core, the system's by EventKit.
        var saved: Bool
        if CalendarStore.isRemote(calendarID) {
            // The tickets are kept in the event; a calendar that takes no files still gets the event.
            draft.files = WalletTicket.files(tickets, for: e)
            saved = await model.saveRemote(draft, futures: false) == nil
            if !saved, !draft.files.isEmpty {
                draft.files = []
                saved = await model.saveRemote(draft, futures: false) == nil
            }
        } else {
            saved = model.save(draft, futures: false)
        }
        DebugLog.write("add to calendar: \(saved ? "saved" : "FAILED")")
        // The letter's own words, not the organiser line put in front of them, so the next letter compares like with like.
        if saved {
            MailEventLinks.remember(keys: keys(found), title: e.title, start: e.start, end: e.end, location: e.location, url: draft.url, notes: e.notes, letter: message.dateUnix)
        }
        return saved
    }
}

/// Events that stand in the calendar by the person's own hand, and the letters that speak of them: a later letter about the
/// same order or in the same conversation finds the event through them.
enum HeldLetters {
    struct Held: Codable, Equatable {
        var letter: String, letterStart: Date
        var title: String, start: Date, end: Date
        var keys: [String]
        var sent: Int64?
    }

    private static let key = "heldLetters"

    private static var all: [Held] {
        get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([Held].self, from: $0) } ?? [] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }

    static func find(keys: [String], not letter: String) -> Held? {
        let wanted = Set(keys)
        return all.last { $0.letter != letter && !wanted.isDisjoint(with: $0.keys) }
    }

    static func remember(_ new: [Held]) {
        let have = all, letters = Set(new.map(\.letter))
        let next = Array((have.filter { $0.end > .now && !letters.contains($0.letter) } + new).suffix(100))
        if next != have { all = next }
    }
}
