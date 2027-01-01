import Foundation

/// Reminders ticked off whose server has not taken it yet. What was ticked is done for the person from that
/// moment: it is kept here before the server is asked, shown as done in everything read meanwhile, does not
/// ring again, and the server is told again until it knows.
///
/// 2026-12-24: "Done" was pressed on the island ten minutes before a reminder; the app had just been woken, the
/// server did not take it, and the reminder rang once more as if nothing had been pressed.
///
/// "Snooze" goes the same way: the new
/// time counts here from the press on.
@MainActor
final class PendingTicks {
    static let shared = PendingTicks()

    struct Item: Codable, Equatable {
        var account: String
        var list: String
        var href: String
        /// The turn that was ticked: a repeating reminder that has moved on is another one.
        var due: Date?
        /// Put off to this time; nil: ticked off.
        var until: Date?
        /// A time it was put off to before that: the server may have taken that one or not.
        var before: Date?
        var at = Date.now
        var tries = 0

        private func same(_ r: Reminder) -> Bool { r.href == href && r.listID == list && r.accountID == account }
        /// What the server has is still without this change.
        func covers(_ r: Reminder) -> Bool {
            same(r) && !r.completed && (r.due == due || before != nil && r.due == before)
        }
        /// The same reminder, also as it is shown with this change.
        func about(_ r: Reminder) -> Bool {
            same(r) && (r.due == due || r.due != nil && (r.due == until || r.due == before))
        }
        /// The reminder with this change made.
        func made(_ r: Reminder) -> Reminder {
            var r = r
            if let until {
                r.due = until
                r.dueAllDay = false
            } else {
                r.completed = true
                r.completedAt = at
            }
            return r
        }
    }

    private static let key = "pendingTicks"
    private(set) var items: [Item] { didSet { UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: Self.key) } }
    private var again: Task<Void, Never>?
    private var telling = false

    private init() {
        items = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Item].self, from: $0) } ?? []
    }

    /// As the person left it.
    func shown(_ r: Reminder) -> Reminder {
        items.first { $0.covers(r) }?.made(r) ?? r
    }

    /// Only what a server keeps: the device's own lists are written at once.
    @discardableResult
    func add(_ r: Reminder, until: Date? = nil) -> Item? {
        guard r.accountID != "local" || Self.lost != nil, r.accountID != SystemReminders.account, !r.href.isEmpty else { return nil }
        let old = item(r)
        forget(r)
        let new = Item(account: r.accountID, list: r.listID, href: r.href, due: old.map(\.due) ?? r.due, until: until, before: old?.until ?? old?.before)
        items.append(new)
        return new
    }

    func item(_ r: Reminder) -> Item? { items.first { $0.about(r) } }

    /// This one change is known to the server, or refused; a later one of the same reminder stays.
    func drop(_ item: Item) {
        items.removeAll { $0.at == item.at && $0.href == item.href && $0.list == item.list && $0.account == item.account }
    }

    /// UI tests: how many more ticks go nowhere, as if there were no network. Their reminders are the device's own.
    static var lost: Int? = {
        #if DEBUG
        ProcessInfo.processInfo.environment["GM_UITEST_TICKS_LOST"].flatMap(Int.init)
        #else
        nil
        #endif
    }()

    /// The server knows it, refused it, or it was unticked.
    func forget(_ r: Reminder) {
        if items.contains(where: { $0.about(r) }) { items.removeAll { $0.about(r) } }
    }

    /// No connection, not signed in yet, or changed by somebody in the meantime: worth asking again.
    static func passes(_ error: Error) -> Bool {
        switch error {
        case MailError.Network, MailError.Locked, MailError.Auth: true
        case MailError.Protocol(let message): calendarIsConflict(message: message)
        default: false
        }
    }

    func retrySoon() {
        again?.cancel()
        again = Task {
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { await retry() }
        }
    }

    /// Tells the servers what they have not heard yet, with what they say now: the tick may have arrived the
    /// first time, or the reminder may have been changed or deleted meanwhile.
    func retry() async {
        guard !items.isEmpty, !telling else { return }
        telling = true
        defer { telling = false }
        // One just pressed is still on its way with the touch itself.
        for item in items where item.tries > 0 || item.at.timeIntervalSinceNow < -30 {
            do {
                try await RemindersStore.shared.tickAgain(item)
                items.removeAll { $0 == item }
                DebugLog.write("reminder tick: taken at try \(item.tries + 1)")
            } catch {
                guard let i = items.firstIndex(of: item) else { continue }
                items[i].tries += 1
                DebugLog.write("reminder tick: not taken, try \(items[i].tries): \(error)")
                if !Self.passes(error) || items[i].tries > 60 { items.remove(at: i) }
            }
        }
        await RemindersStore.shared.reload(network: false)
        if !items.isEmpty { retrySoon() }
    }
}

/// Reminders put off: such a one rings once, at the time it was put off to. Its early alert does not come before
/// that again, and the old time does not ring even where the list would not take the new one.
enum ReminderSnoozes {
    private struct Moved: Codable {
        var from: Date?
        var to: Date
    }
    private static let key = "reminderSnoozes"
    private static var all: [String: Moved] {
        get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Moved].self, from: $0) } ?? [:] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }

    static func set(_ r: Reminder, to date: Date) {
        var now = all.filter { $0.value.to > .now.addingTimeInterval(-7 * 86_400) }
        let old = now[r.id]
        now[r.id] = Moved(from: old != nil && old?.to == r.due ? old?.from : r.due, to: date)
        all = now
    }

    /// The person gave it another time, or its name on the server changed.
    static func forget(_ id: String, movedTo new: String? = nil) {
        guard let old = all[id] else { return }
        all.removeValue(forKey: id)
        if let new { all[new] = old }
    }

    static func time(_ r: Reminder) -> Date? {
        guard let due = r.due, let m = all[r.id], due == m.to || due == m.from else { return nil }
        return m.to
    }
}

#if os(iOS)
/// Rings that were answered: done, put off, or their event skipped. The relay may not have heard of it (no
/// network at that moment) and start the island all the same: it is taken off without a sound.
enum AnsweredRings {
    private static let key = "islandRingsAnswered"
    private static var list: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }
    private static func keys(_ r: Reminder) -> [String] { ReminderNotifier.rings(r).map { ReminderIsland.key(r.id, at: $0.at) } }

    static func add(_ r: Reminder) {
        let new = keys(r)
        UserDefaults.standard.set(Array((list.filter { !new.contains($0) } + new).suffix(100)), forKey: key)
    }

    /// Pressed on the island while nothing here was known by that name.
    static func add(island key: String) {
        UserDefaults.standard.set(Array((list.filter { $0 != key } + [key]).suffix(100)), forKey: self.key)
    }

    /// Unticked, or given a time again: it may ring.
    static func forget(_ r: Reminder) {
        let mine = keys(r), kept = list.filter { !mine.contains($0) }
        if kept.count != list.count { UserDefaults.standard.set(kept, forKey: key) }
    }

    static func contains(_ island: String) -> Bool {
        if SkippedEvents.contains(island) || list.contains(island) { return true }
        guard let alert = AlertIsland.parse(island) else { return false }
        let start = "|\(Int(alert.start.timeIntervalSince1970))"
        return SkippedEvents.keys.contains { $0.hasSuffix(start) && ShortIsland.digest(String($0.dropLast(start.count))) == alert.digest }
    }
}
#endif
