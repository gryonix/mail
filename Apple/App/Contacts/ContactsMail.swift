import Contacts
import SwiftUI

/// The cards of the mailboxes as the system's own type, for whoever asks from whatever thread. The system's address
/// book knows nothing of them; their ids say so.
final class MailPeople: @unchecked Sendable {
    static let shared = MailPeople()
    private static let mark = "mail|"

    struct Person: Sendable { let id: String; let account: String; let card: CNContact }

    private let lock = NSLock()
    private var people: [String: Person] = [:]

    static func id(_ account: String, _ href: String) -> String { mark + account + "|" + href }
    static func owns(_ id: String) -> Bool { id.hasPrefix(mark) }
    static func parts(_ id: String) -> (account: String, href: String)? {
        guard owns(id) else { return nil }
        let p = id.dropFirst(mark.count).split(separator: "|", maxSplits: 1).map(String.init)
        return p.count == 2 ? (p[0], p[1]) : nil
    }

    /// The device's own only while they are shown.
    /// Without the mailboxes read for a copy only (`ContactsMail.quiet`).
    var all: [Person] {
        let own = PeopleStore.deviceWanted
        return lock.withLock { people.values.filter { ($0.account != ContactsMail.own || own) && !quiet.contains($0.account) } }
    }
    private var quiet: Set<String> = []
    fileprivate func hide(_ accounts: Set<String>) { lock.withLock { quiet = accounts } }
    var everyone: [Person] { lock.withLock { Array(people.values) } }
    func card(_ id: String) -> CNContact? { lock.withLock { people[id]?.card } }
    func owner(of address: String) -> Person? {
        all.filter { $0.card.emailAddresses.contains { ($0.value as String).caseInsensitiveCompare(address) == .orderedSame } }.min { $0.id < $1.id }
    }

    fileprivate func change(_ account: String, gone: (String) -> Bool, new: [Person]) {
        lock.withLock {
            people = people.filter { $0.value.account != account || !gone($0.key) }
            for p in new { people[p.id] = p }
        }
    }

    /// A card from the system's book or from a mailbox.
    static func whole(_ id: String, from store: @autoclosure () -> CNContactStore = CNContactStore()) -> CNContact? {
        owns(id) ? shared.card(id) : try? store().unifiedContact(withIdentifier: id, keysToFetch: PeopleBook.whole)
    }

    fileprivate static func read(_ vcard: String) -> CNContact? {
        // A list of people is kept as a card too.
        let text = vcard.lowercased()
        guard !text.contains("kind:group"), let c = try? CNContactVCardSerialization.contacts(with: Data(vcard.utf8)).first else { return nil }
        return c
    }
}

/// The contacts of the mailboxes whose switch "Contacts" is on, from the address book of their own server (CardDAV,
/// Exchange or Microsoft 365).
/// They stand in the section beside those of the system and never go into its book: a card changed here is changed
/// on the server. What was last read is kept on the device, to be there without a connection.
@MainActor @Observable
final class ContactsMail {
    static let shared = ContactsMail()
    static let key = "contactsMailboxes"

    /// The book of the device itself: kept by the app alone, neither Apple's nor a server's.
    nonisolated static let own = "local"

    private struct Held: Codable { let etag: String; let vcard: String }
    struct Group: Codable, Equatable { var name: String; var members: Set<String> }
    private struct Book: Codable {
        var home = ""; var readOnly: [String] = []; var cards: [String: Held] = [:]
        /// The lists of the device's own book, by id.
        var groups: [String: Group]?
    }

    private(set) var on = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    /// Read and written for a copy between accounts, while the switch "Contacts" of the mailbox is off: shown nowhere.
    private(set) var quiet = Set(UserDefaults.standard.stringArray(forKey: quietKey) ?? []).subtracting(UserDefaults.standard.stringArray(forKey: key) ?? [])
    private static let quietKey = "contactsCopyMailboxes"
    /// Why a mailbox did not answer, for its settings.
    private(set) var problem: [String: String] = [:]
    @ObservationIgnored private var books: [String: Book] = [:]
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var last: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var asked: Date?

    var accounts: [AccountConfig] { MailStore.shared.allAccounts.filter { on.contains($0.id) } }

    /// Whether a new card can go there.
    func takesNew(_ account: String) -> Bool { account == Self.own || books[account]?.home.isEmpty == false }

    func canChange(_ id: String) -> Bool {
        guard let (account, href) = MailPeople.parts(id), account != Self.own else { return true }
        return books[account].map { b in !b.readOnly.contains { href.hasPrefix($0) } } ?? false
    }

    /// Whether its cards are read, shown or not.
    func holds(_ account: String) -> Bool { account == Self.own || on.contains(account) || quiet.contains(account) }

    private func remember() {
        UserDefaults.standard.set(on.sorted(), forKey: Self.key)
        UserDefaults.standard.set(quiet.sorted(), forKey: Self.quietKey)
        MailPeople.shared.hide(quiet)
        PeopleStore.shared.again()
    }

    // MARK: On and off

    /// Asks the server first: one without an address book does not stay switched on. What went wrong, or nil.
    func set(_ account: String, _ shown: Bool) async -> String? {
        problem[account] = nil
        guard shown else {
            // A copy goes on without being shown.
            if PeopleCopy.shared.needs(account) { on.remove(account); quiet.insert(account); remember() } else { forget(account) }
            return nil
        }
        guard !on.contains(account) else { return nil }
        if quiet.remove(account) != nil { on.insert(account); remember(); return nil }
        return await open(account, shown: true)
    }

    /// For a copy: read and written from now on, and shown only if it is already.
    func reach(_ account: String) async -> String? { holds(account) ? nil : await open(account, shown: false) }

    /// No copy needs it any more.
    func release(_ account: String) { if quiet.contains(account), !PeopleCopy.shared.needs(account) { forget(account) } }

    private func open(_ account: String, shown: Bool) async -> String? {
        let microsoft = MailStore.shared.isMicrosoft(account)
        if microsoft, OAuthTokens.load(for: Self.tokens(account)) == nil {
            do {
                let hint = MailStore.shared.allAccounts.first { $0.id == account }?.email ?? ""
                try Keychain.save(password: try await OAuthClient.signIn(with: .microsoftContacts, hint: hint).tokens.keychainValue, for: Self.tokens(account))
            } catch { return MailStore.shared.message(for: error) }
        }
        if shown { on.insert(account) } else { quiet.insert(account); MailPeople.shared.hide(quiet) }
        do {
            try await sync(account)
            remember()
            return nil
        } catch {
            forget(account)
            DebugLog.write("contacts of a mailbox: \(error)")
            if case MailError.NotFound = error { return String(localized: "На сервере этого ящика нет контактов.") }
            if microsoft, case MailError.Auth = error { return String(localized: "Microsoft не даёт доступ к контактам этого ящика.") }
            return String(localized: "Контакты на сервере не открылись.") + "\n" + MailStore.shared.message(for: error)
        }
    }

    /// The mailbox is gone from the app, or its contacts are not wanted here. The server keeps them.
    func forget(_ account: String) {
        on.remove(account)
        quiet.remove(account)
        books[account] = nil
        problem[account] = nil
        PeopleCopy.shared.forget(account)
        Keychain.delete(accountID: Self.tokens(account))
        MailStore.shared.engine.contactsUnlock(accountId: account, password: "")
        try? FileManager.default.removeItem(at: Self.file(account))
        MailPeople.shared.change(account, gone: { _ in true }, new: [])
        remember()
    }

    /// Where the Keychain has what Microsoft gave for the contacts of a mailbox.
    nonisolated static func tokens(_ account: String) -> String { "con:\(account)" }

    /// What Microsoft gave lasts an hour: before each question to it, a new one when it is needed.
    private func unlock(_ account: String) async throws {
        guard var tokens = OAuthTokens.load(for: Self.tokens(account)) else { return }
        if !tokens.isValid(for: 300) {
            tokens = try await OAuthClient.refresh(tokens)
            try? Keychain.save(password: tokens.keychainValue, for: Self.tokens(account))
        }
        MailStore.shared.engine.contactsUnlock(accountId: account, password: oauthSecret(accessToken: tokens.access))
    }

    // MARK: Reading

    private static let folder = URL.applicationSupportDirectory.appending(path: "contacts", directoryHint: .isDirectory)
    private static func file(_ account: String) -> URL { folder.appending(path: account.filter { $0.isLetter || $0.isNumber || $0 == "-" } + ".json") }

    /// What was read last time.
    func load() async {
        if loading == nil {
            MailPeople.shared.hide(quiet)
            loading = Task {
                for a in on.union(quiet).sorted() + [Self.own] {
                    let url = Self.file(a)
                    let (book, people) = await Task.detached(priority: .userInitiated) { () -> (Book?, [MailPeople.Person]) in
                        guard let data = try? Data(contentsOf: url), let book = try? JSONDecoder().decode(Book.self, from: data) else { return (nil, []) }
                        return (book, Self.people(a, book.cards))
                    }.value
                    guard let book, holds(a) else { continue }
                    books[a] = book
                    MailPeople.shared.change(a, gone: { _ in true }, new: people)
                }
                if !books.isEmpty { PeopleStore.shared.again() }
            }
        }
        await loading?.value
    }

    /// `quietly`: only when the last time is a while ago.
    func syncAll(quietly: Bool = false) async {
        await load()
        if quietly, let asked, asked.timeIntervalSinceNow > -300 { return }
        asked = .now
        await withTaskGroup(of: Void.self) { group in
            for a in MailStore.shared.allAccounts where on.contains(a.id) || quiet.contains(a.id) {
                group.addTask { @MainActor in
                    do { try await self.sync(a.id); self.problem[a.id] = nil } catch {
                        DebugLog.write("contacts of a mailbox: \(error)")
                        self.problem[a.id] = MailStore.shared.message(for: error)
                    }
                }
            }
        }
        PeopleCopy.shared.soon()
    }

    /// What the server has now, or why it does not say.
    func look(_ account: String) async throws { try await sync(account) }

    /// One thing at a time with each server: a reading must not put back what was changed meanwhile.
    private func inTurn<T: Sendable>(_ account: String, _ work: @MainActor @escaping () async throws -> T) async throws -> T {
        let before = last[account]
        let mine = Task { @MainActor in
            await before?.value
            try await unlock(account)
            return try await work()
        }
        last[account] = Task { _ = try? await mine.value }
        return try await mine.value
    }

    private func sync(_ account: String) async throws {
        await load()
        try await inTurn(account) { [self] in
            let was = books[account] ?? Book()
            let there = try await MailStore.shared.engine.mailContacts(accountId: account, known: was.cards.mapValues(\.etag))
            let hrefs = Set(there.hrefs), fresh = Dictionary(there.fresh.map { ($0.href, Held(etag: $0.etag, vcard: $0.vcard)) }) { a, _ in a }
            // Switched off while its server was being asked.
            guard holds(account) else { return }
            var book = Book(home: there.home, readOnly: there.readOnly, cards: was.cards.filter { hrefs.contains($0.key) })
            let gone = Set(was.cards.keys).subtracting(hrefs)
            book.cards.merge(fresh) { $1 }
            guard books[account] == nil || !gone.isEmpty || !fresh.isEmpty || book.home != was.home || book.readOnly != was.readOnly else { return }
            await keep(account, book, gone: gone, fresh: fresh)
        }
    }

    private func keep(_ account: String, _ book: Book, gone: Set<String>, fresh: [String: Held]) async {
        let url = Self.file(account)
        let people = await Task.detached(priority: .userInitiated) { () -> [MailPeople.Person] in
            try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            do { try JSONEncoder().encode(book).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) } catch { DebugLog.write("contacts of a mailbox not kept: \(error)") }
            return Self.people(account, fresh)
        }.value
        guard holds(account) else { try? FileManager.default.removeItem(at: url); return }
        books[account] = book
        let out = Set(gone.union(fresh.keys).map { MailPeople.id(account, $0) })
        MailPeople.shared.change(account, gone: out.contains, new: people)
        PersonPhotos.shared.forget()
        PeopleStore.shared.again()
        if account == Self.own { OwnCloud.shared.changed(); PeopleCopy.shared.soon() }
    }

    private nonisolated static func people(_ account: String, _ cards: [String: Held]) -> [MailPeople.Person] {
        cards.compactMap { href, held in MailPeople.read(held.vcard).map { MailPeople.Person(id: MailPeople.id(account, href), account: account, card: $0) } }
    }

    // MARK: Changing

    private func put(_ account: String, home: String, was: MailContact?, vcard: String, photo: ContactPhoto) async throws -> MailContact {
        account == Self.own ? keepOwnContact(was: was, vcard: vcard, photo: photo)
            : try await MailStore.shared.engine.putMailContact(accountId: account, home: home, was: was, vcard: vcard, photo: photo)
    }

    /// The lists of the device's own book, their members as the ids of people.
    var ownGroups: [PeopleGroup] {
        (books[Self.own]?.groups ?? [:]).map { id, g in
            PeopleGroup(id: MailPeople.id(Self.own, id), name: g.name, account: Self.own, members: Set(g.members.map { MailPeople.id(Self.own, $0) }))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Changes a list by its id; `nil` from `change` takes it away.
    func setGroup(_ id: String, _ change: @escaping (Group?) -> Group?) {
        guard let (account, key) = MailPeople.parts(id), account == Self.own else { return }
        Task {
            await load()
            try? await inTurn(account) { [self] in
                var book = books[account] ?? Book()
                var all = book.groups ?? [:]
                all[key] = change(all[key])
                book.groups = all
                await keep(account, book, gone: [], fresh: [:])
            }
        }
    }

    // What iCloud carries, card by card.
    var ownCards: [String: String] { (books[Self.own]?.cards ?? [:]).mapValues(\.vcard) }
    var ownLists: [String: Group] { books[Self.own]?.groups ?? [:] }

    /// From another device: nil is one that was deleted there.
    func adopt(cards: [String: String?], lists: [String: Group?]) async {
        guard !cards.isEmpty || !lists.isEmpty else { return }
        await load()
        try? await inTurn(Self.own) { [self] in
            var book = books[Self.own] ?? Book(), all = book.groups ?? [:]
            for (id, g) in lists { all[id] = g }
            book.groups = all
            for (href, v) in cards { book.cards[href] = v.map { Held(etag: "", vcard: $0) } }
            await keep(Self.own, book, gone: Set(cards.filter { $0.value == nil }.keys), fresh: cards.compactMapValues { $0.map { Held(etag: "", vcard: $0) } })
        }
    }

    /// Writes a card on the server, a new one when `id` is nil. Its id.
    func save(_ card: CNContact, id: String?, account: String, photo: PersonDraft.Photo) async throws -> String {
        let vcard = String(decoding: try CNContactVCardSerialization.data(with: [card]), as: UTF8.self)
        let href = id.flatMap(MailPeople.parts)?.href
        let picture: ContactPhoto = switch photo {
        case .same: .keep
        case .none: .remove
        case .new(let data): .set(jpeg: data)
        }
        do {
            return try await inTurn(account) { [self] in
                var book = books[account] ?? Book()
                let was = href.flatMap { h in book.cards[h].map { MailContact(href: h, etag: $0.etag, vcard: $0.vcard) } }
                let new = try await put(account, home: book.home, was: was, vcard: vcard, photo: picture)
                let held = Held(etag: new.etag, vcard: new.vcard)
                book.cards[new.href] = held
                await keep(account, book, gone: [], fresh: [new.href: held])
                return MailPeople.id(account, new.href)
            }
        } catch { throw await clashed(account, error) }
    }

    struct Write: Sendable { let card: CNContact; var id: String?; var photo: Data? }
    enum Written: Sendable { case done(String), refused(String) }

    /// Several cards one after another, kept once at the end. A card the server does not take is told of and the rest go
    /// on; without a connection it ends with the error, and what is there already is in `each`.
    func write(_ all: [Write], account: String, each: @MainActor (Int, Written) -> Void) async throws {
        let ready = await Task.detached(priority: .utility) { all.map { w in (try? CNContactVCardSerialization.data(with: [w.card])).map { String(decoding: $0, as: UTF8.self) } } }.value
        let out = try await inTurn(account) { [self] () -> ([(Int, Written)], (any Error)?) in
            guard var book = books[account] ?? (account == Self.own ? Book() : nil) else { return ([], nil) }
            var fresh: [String: Held] = [:], out: [(Int, Written)] = [], failure: (any Error)?
            for (n, w) in all.enumerated() {
                guard let vcard = ready[n] else { out.append((n, .refused(""))); continue }
                do {
                    let was = w.id.flatMap(MailPeople.parts).flatMap { p in book.cards[p.href].map { MailContact(href: p.href, etag: $0.etag, vcard: $0.vcard) } }
                    let new = try await put(account, home: book.home, was: was, vcard: vcard, photo: w.photo.map { .set(jpeg: $0) } ?? .keep)
                    let held = Held(etag: new.etag, vcard: new.vcard)
                    book.cards[new.href] = held
                    fresh[new.href] = held
                    out.append((n, .done(MailPeople.id(account, new.href))))
                } catch {
                    // Anything else is no answer to this card.
                    guard case MailError.Protocol(let message) = error else { failure = error; break }
                    DebugLog.write("contact not taken")
                    let why = contactHasNoPlace(message: message).map { String(localized: "У этого ящика нет места для: \($0). Уберите это или выберите другую метку.") }
                    out.append((n, .refused(why ?? MailStore.shared.message(for: error))))
                }
            }
            if !fresh.isEmpty { await keep(account, book, gone: [], fresh: fresh) }
            return (out, failure)
        }
        for (n, w) in out.0 { each(n, w) }
        if let failure = out.1 { throw failure }
    }

    func delete(_ id: String) async throws {
        guard let (account, href) = MailPeople.parts(id) else { return }
        do {
            try await inTurn(account) { [self] in
                guard var book = books[account], let held = book.cards[href] else { return }
                if account == Self.own {
                    for id in (book.groups ?? [:]).keys { book.groups?[id]?.members.remove(href) }
                } else { try await MailStore.shared.engine.dropMailContact(accountId: account, href: href, etag: held.etag) }
                book.cards[href] = nil
                await keep(account, book, gone: [href], fresh: [:])
            }
        } catch { throw await clashed(account, error) }
    }

    /// Changed on the server since it was read here: the newer card is fetched, and the person is told.
    private func clashed(_ account: String, _ error: Error) async -> Error {
        guard case MailError.Protocol(let message) = error else { return Told(text: MailStore.shared.message(for: error)) }
        if let what = contactHasNoPlace(message: message) { return Told(text: String(localized: "У этого ящика нет места для: \(what). Уберите это или выберите другую метку.")) }
        if contactPhotoStays(message: message) { return Told(text: String(localized: "Microsoft не даёт убрать фото контакта. Его можно только заменить.")) }
        guard calendarIsConflict(message: message) else { return Told(text: MailStore.shared.message(for: error)) }
        try? await sync(account)
        return Told(text: String(localized: "Контакт тем временем изменился на сервере. Откройте его ещё раз."))
    }

    private struct Told: LocalizedError { let text: String; var errorDescription: String? { text } }
}
