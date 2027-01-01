import Contacts
import CryptoKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// The contacts of one account, mostly iCloud, copied by themselves into the address books of mailboxes. It goes one way: new people are added there, a changed card changes its
/// copy, and nothing is ever deleted there. Whoever stood there before is left as he is. Which copy belongs to whom is
/// kept on this device only: one device is enough for it.
@MainActor @Observable
final class PeopleCopy: AccountCopying {
    let use = MailboxUse.contacts
    static let shared = PeopleCopy()
    private static let fromKey = "contactsCopyFrom", toKey = "contactsCopyTo"

    /// `copy` nil: he was there before, or his copy was deleted there.
    struct Mark: Codable { var print: String; var copy: String? }
    struct Refused: Codable, Identifiable { var id: String { name + why }; let name: String; let why: String; let print: String }
    struct Box: Codable {
        var marks: [String: Mark] = [:]
        var refused: [String: Refused] = [:]
        var there = 0, total = 0
        var date: Date?
    }

    private(set) var to = Set(UserDefaults.standard.stringArray(forKey: toKey) ?? [])
    private(set) var boxes: [String: Box] = [:]
    private(set) var problem: [String: String] = [:]
    private(set) var working: Set<String> = []
    private var chosen = UserDefaults.standard.string(forKey: fromKey)
    @ObservationIgnored private var running: Task<Void, Never>?
    /// Asked for meanwhile, and whether for all.
    @ObservationIgnored private var next: Bool?
    @ObservationIgnored private var waiting: Task<Void, Never>?
    @ObservationIgnored private var watch: (any NSObjectProtocol)?
    private static let file = URL.applicationSupportDirectory.appending(path: "contacts-copy.json")

    private init() {
        if let data = try? Data(contentsOf: Self.file), let all = try? JSONDecoder().decode([String: Box].self, from: data) { boxes = all }
    }

    // MARK: Choosing

    /// Where the people come from; without a choice, where the system puts new ones.
    var from: String {
        get {
            if let chosen { return chosen }
            #if DEBUG
            if PeopleBook.madeUp != nil { return "a1" }
            #endif
            return PeopleStore.shared.allowed ? PeopleStore.shared.book.defaultContainerIdentifier() : ContactsMail.own
        }
        set {
            let was = from
            guard newValue != was else { return }
            chosen = newValue
            UserDefaults.standard.set(newValue, forKey: Self.fromKey)
            // Nobody is copied into himself.
            if to.contains(newValue) { set(off: newValue) }
            ContactsMail.shared.release(was)
            guard !to.isEmpty else { return }
            Task {
                let all = to
                working.formUnion(all)
                let why = await reach(newValue)
                working.subtract(all)
                if let why { for a in to { problem[a] = why } } else { soon(after: .zero) }
            }
        }
    }

    /// Every account, whether its contacts are shown in the app or not.
    var sources: [CopyPlace] {
        [.own(.contacts)] + PeopleStore.shared.accounts.filter { !isOurs($0.id) }.map { CopyPlace(id: $0.id, name: $0.name, kind: .apple) } + mailboxes.filter { $0.never == nil }
    }

    /// The app's own space or a mailbox, not Apple's Contacts.
    private func isOurs(_ account: String) -> Bool { account == ContactsMail.own || MailStore.shared.allAccounts.contains { $0.id == account } }

    private var mailboxes: [CopyPlace] {
        let mail = MailStore.shared
        return mail.allAccounts.map { a in
            CopyPlace.mailbox(a, never: mail.isOAuth(a.id) && !mail.isMicrosoft(a.id) ? String(localized: "Контакты этого ящика приложению не доступны.") : nil)
        }
    }

    /// Whether a copy comes from this mailbox or goes there.
    func needs(_ account: String) -> Bool { to.contains(account) || !to.isEmpty && from == account }

    /// The app's own space, and the mailboxes whose server can hold contacts.
    var targets: [CopyPlace] { ([.own(.contacts)] + mailboxes).filter { $0.id != from } }

    func count(_ account: String) -> (there: Int, total: Int)? { boxes[account].map { ($0.there, $0.total) } }
    var missed: [CopyMissed] {
        to.sorted().flatMap { boxes[$0].map { Array($0.refused.values) } ?? [] }.map { CopyMissed(name: $0.name, why: $0.why) }.sorted { $0.name < $1.name }
    }

    func set(_ account: String, _ on: Bool) async {
        problem[account] = nil
        guard on else { set(off: account); return }
        working.insert(account)
        defer { working.remove(account) }
        // Both ends are only opened: what the app shows is the person's own choice.
        var why = await reach(from)
        if why == nil { why = await reach(account) }
        if why == nil, !ContactsMail.shared.takesNew(account) { why = String(localized: "Контакты на сервере не открылись.") }
        if let why {
            problem[account] = why
            for a in [from, account] { ContactsMail.shared.release(a) }
            return
        }
        to.insert(account)
        UserDefaults.standard.set(to.sorted(), forKey: Self.toKey)
        soon(after: .zero)
    }

    private func reach(_ account: String) async -> String? { isOurs(account) ? await ContactsMail.shared.reach(account) : nil }

    private func set(off account: String) {
        to.remove(account)
        UserDefaults.standard.set(to.sorted(), forKey: Self.toKey)
        for a in [account, from] { ContactsMail.shared.release(a) }
    }

    /// The mailbox is gone, or its contacts are read no more. Switched on again, whoever is there already is recognised.
    func forget(_ account: String) {
        if to.remove(account) != nil { UserDefaults.standard.set(to.sorted(), forKey: Self.toKey) }
        if boxes.removeValue(forKey: account) != nil { keep() }
        problem[account] = nil
    }

    // MARK: Copying

    /// Something may have changed. A burst of notices is one copying.
    func soon(after pause: Duration = .seconds(3)) {
        guard !to.isEmpty else { return }
        if watch == nil {
            watch = NotificationCenter.default.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { PeopleCopy.shared.soon() }
            }
        }
        waiting?.cancel()
        waiting = Task {
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled else { return }
            await run()
        }
    }

    /// `all`: also those the server refused before, and those whose copy was deleted there.
    func run(all: Bool = false) async {
        guard !to.isEmpty else { return }
        if let running { next = all || next == true; await running.value; return }
        let task = Task {
            await work(all)
            while let more = next { next = nil; await work(more) }
        }
        running = task
        await task.value
        running = nil
    }

    private struct Person: Sendable { let id: String; let name: String; let print: String; let card: CNContact? }

    private func work(_ all: Bool) async {
        await ContactsMail.shared.load()
        let from = from
        let boxed = isOurs(from)
        // Its server was never opened: chosen again, it is.
        guard !boxed || ContactsMail.shared.holds(from) else { return }
        if !boxed && !PeopleStore.shared.allowed {
            for a in to { problem[a] = String(localized: "Нет доступа к контактам") }
            return
        }
        let known = to.map { a in (boxes[a]?.marks ?? [:]).mapValues(\.print) }
        let people = await Task.detached(priority: .utility) { () -> [Person]? in
            var out: [Person] = []
            func take(_ c: CNContact, _ id: String) {
                let print = Self.print(c)
                let needed = all || known.contains { $0[id] != print }
                out.append(Person(id: id, name: CNContactFormatter.string(from: c, style: .fullName) ?? c.organizationName, print: print, card: needed ? c : nil))
            }
            if boxed { for p in MailPeople.shared.everyone where p.account == from { take(p.card, p.id) }; return out }
            return PeopleBook.cards(in: from) { take($0, $0.identifier) } ? out : nil
        }.value
        // Not read is not empty.
        guard let people else { return }
        for a in to.sorted() where ContactsMail.shared.holds(a) {
            working.insert(a)
            do { try await copy(people, to: a, all: all); problem[a] = nil } catch {
                DebugLog.write("contacts not copied: \(error)")
                problem[a] = MailStore.shared.message(for: error)
            }
            working.remove(a)
        }
        keep()
    }

    private func copy(_ people: [Person], to account: String, all: Bool) async throws {
        var box = boxes[account] ?? Box()
        let new = people.filter { p in p.card != nil && (all || box.marks[p.id]?.print != p.print && box.refused[p.id]?.print != p.print) }
        let alive = Set(people.map(\.id))
        func count() {
            box.refused = box.refused.filter { alive.contains($0.key) }
            box.there = people.count { box.marks[$0.id] != nil }
            box.total = people.count
            boxes[account] = box
        }
        count()
        if !new.isEmpty {
            if account != ContactsMail.own { try await ContactsMail.shared.look(account) }
            var there: [String: [(id: String, signs: Set<String>, look: String)]] = [:]
            for p in MailPeople.shared.everyone where p.account == account {
                let item = PersonItem(p.card, id: p.id)
                there[item.sameName, default: []].append((p.id, item.signs, Self.look(p.card)))
            }
            var todo: [(Person, ContactsMail.Write)] = []
            for p in new {
                guard let card = p.card else { continue }
                if let mark = box.marks[p.id], !(all && mark.copy == nil) {
                    if let id = mark.copy, MailPeople.shared.card(id) != nil {
                        if mark.print != p.print { todo.append((p, .init(card: card, id: id, photo: nil))) }
                        continue
                    }
                    if !all { box.marks[p.id] = Mark(print: p.print, copy: nil); continue }
                }
                let item = PersonItem(card)
                if let twin = there[item.sameName]?.first(where: { PersonItem.same($0.signs, item.signs) }) {
                    // Exactly the same card: a copy of ours from before, which goes on being one.
                    box.marks[p.id] = Mark(print: p.print, copy: twin.look == Self.look(card) ? twin.id : nil)
                    continue
                }
                there[item.sameName, default: []].append(("", item.signs, ""))
                todo.append((p, .init(card: card, id: nil, photo: nil)))
            }
            count()
            // Little by little: what is there is known even when the app is put to sleep in between.
            for start in stride(from: 0, to: todo.count, by: 10) {
                guard to.contains(account) else { return }
                let some = Array(todo[start..<min(start + 10, todo.count)])
                let ready = await Task.detached(priority: .utility) { some.map { p, w in ContactsMail.Write(card: w.card, id: w.id, photo: p.card.flatMap(Self.photo)) } }.value
                defer { count(); keep() }
                try await ContactsMail.shared.write(ready, account: account) { n, what in
                    let p = some[n].0
                    switch what {
                    case .done(let id): box.marks[p.id] = Mark(print: p.print, copy: id); box.refused[p.id] = nil
                    case .refused(let why): box.refused[p.id] = Refused(name: p.name, why: why, print: p.print)
                    }
                }
            }
        }
        box.date = .now
        count()
    }

    private func keep() {
        do { try JSONEncoder().encode(boxes).write(to: Self.file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) } catch { DebugLog.write("contacts: the copies not kept: \(error)") }
    }

    /// Changes with anything on the card.
    private nonisolated static func print(_ c: CNContact) -> String {
        var h = SHA256()
        if let d = try? CNContactVCardSerialization.data(with: [c]) { h.update(data: d) }
        if c.isKeyAvailable(CNContactImageDataKey), let d = c.imageData { h.update(data: d) }
        return h.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// What two cards are compared by when one of them has been through a server, which writes it down in its own way.
    private nonisolated static func look(_ c: CNContact) -> String {
        let p = PersonItem(c)
        return ([p.sameName, c.middleName, c.organizationName, c.jobTitle, c.birthday.map { "\($0.month ?? 0)-\($0.day ?? 0)" } ?? ""] + p.signs.sorted()
            + [c.phoneNumbers.count, c.emailAddresses.count, c.postalAddresses.count, c.urlAddresses.count, c.dates.count, c.contactRelations.count].map(String.init)).joined(separator: "|")
    }

    /// Small enough for every server.
    nonisolated static func photo(_ c: CNContact) -> Data? {
        guard c.isKeyAvailable(CNContactImageDataKey), let data = c.imageData, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                                          kCGImageSourceThumbnailMaxPixelSize: 600] as CFDictionary) else { return nil }
        return PersonFaceView.jpeg(small)
    }
}
