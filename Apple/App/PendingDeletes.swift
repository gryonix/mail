import Foundation
#if os(iOS)
import UIKit
#endif

/// Events and reminders the person deleted. They leave every screen at once and the server is told
/// behind the scenes; it may take ten seconds to answer. What is on its way stays
/// hidden from everything read meanwhile, also from a read that began before, and is kept across
/// launches: with no connection, or the app swept away, the server is told the next time.
@MainActor
final class PendingDeletes {
    static let shared = PendingDeletes()

    struct Item: Codable {
        enum Kind: String, Codable { case event, reminder }
        enum Scope: String, Codable { case all, one, following }
        var id = UUID()
        var kind: Kind
        var account: String
        /// The server's own id of the calendar or the list.
        var collection: String
        var uid: String
        var href: String
        var etag: String
        var scope = Scope.all
        var recurrenceID: Int64?
        var start: Date
        /// When the server confirmed it. Hidden a little longer: a read under way may still bring it back.
        var confirmed: Date?
        var tries = 0

        func hides(_ e: CalEvent) -> Bool {
            guard kind == .event, let r = e.remote, r.accountID == account, r.calendarID == collection,
                  r.href == href || (!uid.isEmpty && r.uid == uid) else { return false }
            switch scope {
            case .all: return true
            case .one: return e.start == start || (recurrenceID != nil && r.recurrenceID == recurrenceID)
            case .following: return e.start >= start
            }
        }

        func hides(_ r: Reminder) -> Bool {
            kind == .reminder && r.accountID == account && r.listID == collection && r.href == href
        }
    }

    private static let key = "pendingDeletes"
    private static let linger: TimeInterval = 120

    private var items: [Item] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: Self.key) }
    }
    private var sending: Set<UUID> = []
    private var again: Task<Void, Never>?

    private init() {
        items = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Item].self, from: $0) } ?? []
    }

    func hides(_ e: CalEvent) -> Bool { !items.isEmpty && items.contains { $0.hides(e) } }
    func hides(_ r: Reminder) -> Bool { !items.isEmpty && items.contains { $0.hides(r) } }

    /// Invitations the person deleted, or declined where that takes them out of the calendar: their
    /// letter, opened again, must not bring them back by itself.
    private static let droppedKey = "droppedInvitations"
    func drop(uid: String) {
        guard !uid.isEmpty else { return }
        let have = UserDefaults.standard.stringArray(forKey: Self.droppedKey) ?? []
        if !have.contains(uid) { UserDefaults.standard.set((have + [uid]).suffix(300), forKey: Self.droppedKey) }
    }
    func dropped(uid: String) -> Bool {
        let wrapped = CalendarStore.exchangeWrapped(uid)
        return (UserDefaults.standard.stringArray(forKey: Self.droppedKey) ?? []).contains { $0.hasPrefix(uid) || $0.uppercased().contains(wrapped) }
    }

    /// Written again (an undo, the same invitation taken once more): it is to be seen.
    func forget(_ e: CalEvent) { if hides(e) { items.removeAll { $0.hides(e) } } }
    func forget(_ r: Reminder) { if hides(r) { items.removeAll { $0.hides(r) } } }

    /// Deleted on a device near, which tells the server: only hidden here meanwhile.
    func came(_ item: Item) {
        guard !items.contains(where: { $0.id == item.id }) else { return }
        var item = item
        item.confirmed = .now
        items.append(item)
        switch item.kind {
        case .event: CalendarStore.shared.hideDeleted()
        case .reminder: Task { await RemindersStore.shared.reload(network: false) }
        }
    }

    /// Tells the devices near at once, before the server knows.
    private func tellNear(_ item: Item) {
        guard let address = MailStore.shared.allAccounts.first(where: { $0.id == item.account })?.email else { return }
        InstantLink.shared.say(.eventGone(.init(account: address, item: item)))
    }

    func add(_ e: CalEvent, futures: Bool) {
        guard let r = e.remote else { return }
        let item = Item(kind: .event, account: r.accountID, collection: r.calendarID, uid: r.uid, href: r.href, etag: r.etag,
                        scope: r.hasRepeat ? (futures ? .following : .one) : .all, recurrenceID: r.recurrenceID, start: e.start)
        items.append(item)
        tellNear(item)
        if item.scope == .all, e.reply != .none { drop(uid: r.uid) }
        send(item)
    }

    func add(_ r: Reminder) {
        let item = Item(kind: .reminder, account: r.accountID, collection: r.listID, uid: r.uid, href: r.href, etag: r.etag, start: r.due ?? .now)
        items.append(item)
        tellNear(item)
        send(item)
    }

    /// Tells the servers what they have not heard yet; forgets what is long done.
    func retry() async {
        let old = items.filter { ($0.confirmed ?? .distantFuture) < .now.addingTimeInterval(-Self.linger) }
        if !old.isEmpty { items.removeAll { i in old.contains { $0.id == i.id } } }
        await withTaskGroup(of: Void.self) { group in
            for item in items where item.confirmed == nil { let work = send(item); group.addTask { await work?.value } }
        }
    }

    @discardableResult
    private func send(_ item: Item) -> Task<Void, Never>? {
        guard sending.insert(item.id).inserted else { return nil }
        #if os(iOS)
        // The app may be left right after the touch.
        let keep = BackgroundTime("delete")
        #endif
        return Task {
            await tell(item)
            sending.remove(item.id)
            #if os(iOS)
            keep.end()
            #endif
        }
    }

    private func tell(_ item: Item) async {
        let engine = MailStore.shared.engine
        let began = Date.now
        do {
            switch item.kind {
            case .event:
                let scope: CalendarScope = switch item.scope { case .all: .allEvents; case .one: .thisOne; case .following: .thisAndFuture }
                try await engine.calendarDeleteEvent(accountId: item.account, calendarId: item.collection, href: item.href,
                                                     etag: await CalendarStore.shared.settledVersion(account: item.account, calendar: item.collection, href: item.href, etag: item.etag),
                                                     recurrenceIdUnix: item.recurrenceID, scope: scope)
            case .reminder:
                try await engine.reminderDelete(accountId: item.account, listId: item.collection, href: item.href,
                                                etag: await RemindersStore.shared.settledVersion(account: item.account, list: item.collection, href: item.href, etag: item.etag))
            }
            done(item, began)
        } catch MailError.NotFound {
            done(item, began)   // gone there already
        } catch {
            guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
            items[i].tries += 1
            // No connection, or not signed in yet: later. It stays deleted for the person meanwhile.
            let later = switch error { case MailError.Network, MailError.Locked, MailError.Auth: true; default: false }
            DebugLog.write("delete \(item.kind.rawValue): \(later ? "later" : "refused"), try \(items[i].tries): \(error)")
            if later, items[i].tries < 40 { retrySoon(); return }
            // The server said no: it is there still, and that has to be seen.
            items.remove(at: i)
            let what = CalendarStore.explain(error)
            switch item.kind {
            case .event: CalendarStore.shared.notice = what; CalendarStore.shared.noteChanged()
            case .reminder: RemindersStore.shared.deleteRefused(error)
            }
        }
    }

    private func done(_ item: Item, _ began: Date) {
        DebugLog.write("delete \(item.kind.rawValue): confirmed in \(Int(Date.now.timeIntervalSince(began) * 1000)) ms")
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[i].confirmed = .now
        if let address = MailStore.shared.allAccounts.first(where: { $0.id == item.account })?.email {
            InstantLink.shared.say(item.kind == .event ? .calendars(address) : .reminders(address))
        }
        switch item.kind {
        case .event: CalendarStore.shared.noteChanged()
        case .reminder: OwnCloud.shared.changed()
        }
    }

    private func retrySoon() {
        again?.cancel()
        again = Task {
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled, BackgroundMail.appIsActive { await retry() }
        }
    }
}
