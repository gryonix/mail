import AppIntents
import CoreSpotlight
import SwiftUI
import UniformTypeIdentifiers

/// Letters, events and reminders in the system's own search: the iPhone's search and the Mac's Spotlight. A
/// touch opens the thing here. The index lies on the device and is the system's; only what changed since the
/// last time is told. (The events of the system's calendar are not in it: its own app puts them there.)
@MainActor
enum SpotlightIndex {
    private static let index = CSSearchableIndex(name: "gryonixMail", protectionClass: .completeUntilFirstUserAuthentication)
    private static let keeper = Keeper()
    private static var task: Task<Void, Never>?
    private static var last = Date.distantPast

    /// The newest letters of all mailboxes; a mailbox of twenty years would keep the phone busy for nothing.
    private nonisolated static let mostLetters = 6000

    /// A test copy, or the app under test, puts nothing into the person's search.
    private static let isOn: Bool = {
        guard CSSearchableIndex.isIndexingAvailable(), Bundle.main.bundleIdentifier?.hasPrefix("com.example.") != true else { return false }
        #if DEBUG
        if UITest.server != nil { return ProcessInfo.processInfo.environment["GM_UITEST_SPOTLIGHT"] != nil }
        #endif
        return true
    }()

    /// Something may have changed: looked at once things are quiet, and not more often than every other minute.
    static func changed() {
        guard isOn, task == nil else { return }
        let quick = ProcessInfo.processInfo.environment["GM_UITEST_SPOTLIGHT"] != nil
        let wait = quick ? 2 : max(20, 120 - Date.now.timeIntervalSince(last))
        task = Task {
            try? await Task.sleep(for: .seconds(wait))
            await update()
            last = .now
            task = nil
        }
    }

    // MARK: What is told

    struct Item: Sendable {
        var id: String
        /// Tells whether it is another than the last time.
        var mark: String
        var title: String
        var about: String
        var kind: Kind
        var start: Date?
        var end: Date?
        var name = ""
        var address = ""
        /// The words of a note.
        var text = ""
        /// Where the whole text is, for a letter.
        var letter: MessageHeader?
        enum Kind: Sendable {
            case letter, event, reminder, note
            var domain: String { switch self { case .letter: "mail"; case .event: "events"; case .reminder: "reminders"; case .note: "notes" } }
        }
    }

    private static func update() async {
        let store = MailStore.shared
        let engine = store.engine, accounts = store.accounts.map(\.id)
        // Not read yet: what is missing now is not gone.
        guard !accounts.isEmpty || store.allAccounts.isEmpty else { return }
        index.indexDelegate = keeper
        var items = events()
        let old = Marks.read()
        // Not read since the start of the app: what is known of them stays.
        let calendarRead = CalendarStore.shared.loadedYears != nil, remindersRead = RemindersStore.shared.loaded
        let notesRead = NotesStore.shared.loaded
        if remindersRead { items += reminders() }
        if notesRead { items += notes() }
        let known = items
        await Task.detached(priority: .utility) {
            var new: [String: String] = [:], fresh: [Item] = []
            for i in known + letters(engine, accounts) where new[i.id] == nil {
                // The end of the mark is another one when more is told of everything: 2, Siri's entities.
                new[i.id] = i.mark + "·v2"
                if old[i.id] != new[i.id] { fresh.append(i) }
            }
            for (id, mark) in old where new[id] == nil {
                if id.hasPrefix("event|") && !calendarRead || id.hasPrefix("reminder|") && !remindersRead || id.hasPrefix("note|") && !notesRead { new[id] = mark }
            }
            let gone = old.keys.filter { new[$0] == nil }
            guard !fresh.isEmpty || !gone.isEmpty else { return }
            do {
                for part in stride(from: 0, to: gone.count, by: 500) {
                    try await index.deleteSearchableItems(withIdentifiers: Array(gone[part..<min(part + 500, gone.count)]))
                }
                // In small parts: the entities of events, reminders and notes are made on the main actor.
                for part in stride(from: 0, to: fresh.count, by: 50) {
                    let now = Array(fresh[part..<min(part + 50, fresh.count)]), entities = await entities(now)
                    let some = now.map { searchable($0, engine, entities[$0.id]) }
                    try await index.indexSearchableItems(some)
                }
                Marks.write(new)
                DebugLog.write("search: \(fresh.count) told, \(gone.count) taken back, \(new.count) in all")
            } catch { DebugLog.write("search: \(error)") }
        }.value
    }

    private nonisolated static func letters(_ engine: MailEngine, _ accounts: [String]) -> [Item] {
        var all: [MessageHeader] = []
        for account in accounts {
            for box in (try? engine.cachedMailboxes(accountId: account)) ?? [] where ![.trash, .junk, .drafts].contains(box.role) {
                all += (try? engine.cachedMessages(accountId: account, mailbox: box.name, limit: 2000, offset: 0, sort: .dateNewest)) ?? []
            }
        }
        return all.sorted { $0.dateUnix > $1.dateUnix }.prefix(mostLetters).map { m in
            Item(id: m.messageId.isEmpty ? "uid|\(m.accountId)|\(m.uid)|\(m.mailbox)" : "letter|" + m.messageId,
                 // Read since: its whole text is there now.
                 mark: "\(m.subject.count)·\(m.preview.count)·\(m.seen ? 1 : 0)", title: m.subject.isEmpty ? String(localized: "Без темы") : m.subject,
                 about: m.preview, kind: .letter, start: Date(timeIntervalSince1970: TimeInterval(m.dateUnix)), name: m.fromName, address: m.fromAddr, letter: m)
        }
    }

    /// Of a series only the next one.
    private static func events() -> [Item] {
        var best: [String: CalEvent] = [:]
        let now = Date.now
        for e in CalendarStore.shared.alertEvents where !e.cancelled && e.reply != .declined {
            guard let b = best[e.eventID] else { best[e.eventID] = e; continue }
            let better = e.end >= now ? b.end < now || e.start < b.start : b.end < now && e.start > b.start
            if better { best[e.eventID] = e }
        }
        return best.values.map { e in
            let day = Date.FormatStyle.dateTime.weekday(.abbreviated).day().month(.abbreviated).year()
            let when = e.start.formatted(e.allDay ? day : day.hour().minute())
            let about = [when, e.location].filter { !$0.isEmpty }.joined(separator: " · ")
            return Item(id: "event|" + e.eventID, mark: "\(e.id)·\(e.title)·\(about)", title: e.title.isEmpty ? String(localized: "Без названия") : e.title,
                        about: about, kind: .event, start: e.start, end: e.end, name: e.id)
        }
    }

    private static func reminders() -> [Item] {
        let store = RemindersStore.shared
        return store.items.filter { !$0.completed && !$0.isNew }.map { r in
            let about = [r.dueText, store.list(r.listKey)?.title ?? "", r.notes].filter { !$0.isEmpty }.joined(separator: " · ")
            return Item(id: "reminder|" + r.id, mark: "\(r.title)·\(about)", title: r.title, about: about, kind: .reminder, start: r.due)
        }
    }

    /// Of a locked one the title alone, as in the list of the notes.
    private static func notes() -> [Item] {
        NotesStore.shared.alive.filter { !$0.isCopy && !$0.isEmpty }.map { n in
            Item(id: "note|" + n.id, mark: "\(n.changed.timeIntervalSince1970)·\(n.isLocked)", title: n.title.isEmpty ? String(localized: "Новая заметка") : n.title,
                 about: n.isLocked ? "" : n.preview, kind: .note, start: n.modified, text: n.isLocked ? "" : String(n.plainText.prefix(4000)))
        }
    }

    /// What is found by its words is also what Siri can act on.
    private static func entities(_ items: [Item]) -> [String: any IndexedEntity] {
        guard #available(iOS 27.0, macOS 27.0, *) else { return [:] }
        var out: [String: any IndexedEntity] = [:]
        for i in items {
            let id = String(i.id.drop { $0 != "|" }.dropFirst())
            switch i.kind {
            case .letter: out[i.id] = i.letter.map(MailMessageEntity.init)
            case .event: out[i.id] = CalendarStore.shared.alertEvents.first { $0.id == i.name }.map(SiriEvent.init)
            case .reminder: out[i.id] = RemindersStore.shared.reminder(id: id).flatMap { ReminderSiri.entities([$0]).first }
            case .note: out[i.id] = NotesStore.shared.notes[id].map(SiriNote.init)
            }
        }
        return out
    }

    private nonisolated static func searchable(_ i: Item, _ engine: MailEngine, _ entity: (any IndexedEntity)?) -> CSSearchableItem {
        let type: UTType = switch i.kind { case .letter: .emailMessage; case .event: .calendarEvent; case .reminder: .toDoItem; case .note: .text }
        let a = CSSearchableItemAttributeSet(contentType: type)
        a.title = i.title
        a.displayName = i.title
        a.contentDescription = i.about
        switch i.kind {
        case .letter:
            a.subject = i.title
            a.contentDescription = [i.name.isEmpty ? i.address : i.name, i.about].filter { !$0.isEmpty }.joined(separator: "\n")
            a.authors = [CSPerson(displayName: i.name.isEmpty ? i.address : i.name, handles: [i.address], handleIdentifier: "")]
            a.authorNames = [i.name]
            a.authorEmailAddresses = [i.address]
            a.contentCreationDate = i.start
            if let m = i.letter { a.textContent = (try? engine.cachedPlainText(accountId: m.accountId, mailbox: m.mailbox, uid: m.uid, maxChars: 4000)) ?? nil }
        case .event:
            a.startDate = i.start
            a.endDate = i.end
            // The day in the calendar it opens on.
            a.identifier = i.name
        case .reminder:
            a.dueDate = i.start
        case .note:
            a.contentModificationDate = i.start
            a.textContent = i.text
        }
        let item = CSSearchableItem(uniqueIdentifier: i.id, domainIdentifier: i.kind.domain, attributeSet: a)
        if let entity { item.associateAppEntity(entity) }
        // The system forgets what it was told after a month unless it is told otherwise.
        item.expirationDate = .distantFuture
        return item
    }

    // MARK: What was told

    private enum Marks {
        private static let file = URL.applicationSupportDirectory.appending(path: "spotlight.json")
        static func read() -> [String: String] { (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))) ?? [:] }
        static func write(_ marks: [String: String]) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(marks).write(to: file, options: .atomic)
        }
        static func forget(_ ids: [String]?) {
            guard let ids else { try? FileManager.default.removeItem(at: file); return }
            var all = read()
            for id in ids { all[id] = nil }
            write(all)
        }
    }

    /// The system lost its index, or a part of it, and asks for it anew.
    private final class Keeper: NSObject, CSSearchableIndexDelegate {
        func searchableIndex(_ searchableIndex: CSSearchableIndex, reindexAllSearchableItemsWithAcknowledgementHandler acknowledgementHandler: @escaping () -> Void) {
            Marks.forget(nil)
            Task { @MainActor in SpotlightIndex.changed() }
            acknowledgementHandler()
        }
        func searchableIndex(_ searchableIndex: CSSearchableIndex, reindexSearchableItemsWithIdentifiers identifiers: [String], acknowledgementHandler: @escaping () -> Void) {
            Marks.forget(identifiers)
            Task { @MainActor in SpotlightIndex.changed() }
            acknowledgementHandler()
        }
    }

    // MARK: Opening

    static func open(_ id: String) {
        guard let bar = id.firstIndex(of: "|") else { return }
        let what = String(id[id.index(after: bar)...]), store = MailStore.shared
        func section(_ name: String) {
            #if os(macOS)
            UserDefaults.standard.set(name, forKey: "desktopSection")
            #endif
        }
        switch id[..<bar] {
        case "letter":
            section("mail")
            Task { await store.openLetter(messageID: what) }
        case "uid":
            let p = what.split(separator: "|", maxSplits: 2).map(String.init)
            guard p.count == 3, let uid = UInt32(p[1]) else { return }
            section("mail")
            NotificationRouter.open(["account": p[0], "mailbox": p[2], "uid": NSNumber(value: uid)])
        case "event":
            section("calendar")
            store.requestedTab = "calendar"
            Task {
                // The calendar may still be on its way: the app was not running.
                Task { await CalendarStore.shared.start() }
                for _ in 0..<20 {
                    if let e = events().first(where: { $0.id == id }) { CalendarStore.shared.pendingEventID = e.name; return }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
        case "reminder":
            section("reminders")
            RemindersStore.shared.pendingOpen = what
        case "note":
            section("notes")
            NotesStore.shared.pendingOpen = what
            store.requestedTab = "notes"
        default: break
        }
    }
}

extension View {
    /// A thing found by the system's search was touched.
    func opensFound() -> some View {
        onContinueUserActivity(CSSearchableItemActionType) { activity in
            if let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String { SpotlightIndex.open(id) }
        }
    }
}
