import os
import AppIntents
import Foundation

// These types follow Apple's mail schema, so that Siri and Apple Intelligence
// know them as a mailbox, a folder and a message of a mail app and can act on
// them (read, answer, move, delete) without being taught each phrase.

// MARK: - Reading the cache without the main actor

/// What the properties of an entity are made of, from the same cache the screens use. They are filled when the entity
/// is made (iOS 18 knows no others), so accounts and folders are kept for a moment: a hundred letters ask for them once.
enum MailData {
    static var engine: MailEngine { SharedEngine.instance }

    private struct Known { var at = 0.0, accounts: [AccountConfig]?, labels: [String: String]?, boxes: [String: [MailboxInfo]] = [:] }
    private static let known = OSAllocatedUnfairLock(initialState: Known())

    /// Read once in two seconds.
    private static func kept<T: Sendable>(_ place: WritableKeyPath<Known, T?> & Sendable, _ read: () -> T) -> T {
        let now = ProcessInfo.processInfo.systemUptime
        if let there = known.withLock({ k in if now - k.at > 2 { k = Known(at: now) }; return k[keyPath: place] }) { return there }
        let new = read()
        known.withLock { $0[keyPath: place] = new }
        return new
    }

    static func account(_ id: String) -> AccountConfig? {
        kept(\.accounts) { (try? engine.accounts()) ?? [] }.first { $0.id == id }
    }

    static func accountName(_ id: String) -> String {
        let label = kept(\.labels) { Dictionary(((try? engine.accountLabels()) ?? []).map { ($0.accountId, $0.label) }) { a, _ in a } }[id]
        return label.flatMap { $0.isEmpty ? nil : $0 } ?? account(id)?.email ?? ""
    }

    static func box(account: String, name: String) -> MailboxInfo? {
        kept(\.boxes[account]) { (try? engine.cachedMailboxes(accountId: account)) ?? [] }.first { $0.name == name }
    }

    static func header(_ id: String) -> MessageHeader? {
        guard let ref = MessageRef(id: id) else { return nil }
        return (try? engine.cachedMessage(accountId: ref.account, mailbox: ref.mailbox, uid: ref.uid)) ?? nil
    }

    static let separator = "\u{1F}"

    static func folderID(_ account: String, _ box: String) -> String { [account, box].joined(separator: separator) }

    static func folder(_ id: String) -> (account: String, box: String)? {
        let parts = id.components(separatedBy: separator)
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }
}

// MARK: - Mailbox (an account)

@AppEntity(schema: .mail.account)
struct MailAccountEntity: AppEntity {
    static let defaultQuery = MailAccountQuery()

    var id: String
    var emailAddress: String
    var name: String

    init(id: String) {
        self.id = id
        emailAddress = MailData.account(id)?.email ?? ""
        name = MailData.accountName(id)
    }

    var displayRepresentation: DisplayRepresentation {
        return DisplayRepresentation(title: "\(name)", subtitle: emailAddress == name ? nil : "\(emailAddress)")
    }
}

struct MailAccountQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [MailAccountEntity] {
        all().filter { identifiers.contains($0.id) }
    }
    func suggestedEntities() async throws -> [MailAccountEntity] { all() }
    func entities(matching string: String) async throws -> [MailAccountEntity] {
        all().filter { $0.name.localizedCaseInsensitiveContains(string) || $0.emailAddress.localizedCaseInsensitiveContains(string) }
    }

    private func all() -> [MailAccountEntity] {
        ((try? MailData.engine.accounts()) ?? []).map { MailAccountEntity(id: $0.id) }
    }
}

// MARK: - Folder

@AppEntity(schema: .mail.mailbox)
struct MailFolderEntity: AppEntity {
    static let defaultQuery = MailFolderQuery()

    var id: String
    var account: MailAccountEntity
    var name: String
    /// The server's own name of the folder, which is what the engine is asked by.
    var boxName: String { MailData.folder(id)?.box ?? "" }
    var accountID: String { MailData.folder(id)?.account ?? "" }
    var unread: Int { Int(info?.unread ?? 0) }
    var total: Int { Int(info?.total ?? 0) }

    private var info: MailboxInfo? {
        MailData.folder(id).flatMap { MailData.box(account: $0.account, name: $0.box) }
    }

    init(id: String) {
        self.id = id
        let place = MailData.folder(id)
        account = MailAccountEntity(id: place?.account ?? "")
        name = place.flatMap { MailData.box(account: $0.account, name: $0.box) }?.displayName ?? ""
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(account.name)")
    }
}

struct MailFolderQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [MailFolderEntity] {
        all().filter { identifiers.contains($0.id) }
    }
    func suggestedEntities() async throws -> [MailFolderEntity] { all() }
    func entities(matching string: String) async throws -> [MailFolderEntity] {
        all().filter { $0.name.localizedCaseInsensitiveContains(string) }
    }

    private func all() -> [MailFolderEntity] { MailFolderEntity.all() }
}

extension MailFolderEntity {
    /// Every folder of every mailbox, by mailbox and then by name.
    static func all() -> [MailFolderEntity] {
        ((try? MailData.engine.accounts()) ?? []).flatMap { account in
            ((try? MailData.engine.cachedMailboxes(accountId: account.id)) ?? [])
                .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
                .map { MailFolderEntity(id: MailData.folderID(account.id, $0.name)) }
        }
    }
}

// MARK: - Kind of mail

@AppEnum(schema: .mail.category)
enum MailKindEnum: String, AppEnum {
    case primary, transactions, updates, promotions

    static let caseDisplayRepresentations: [MailKindEnum: DisplayRepresentation] = [
        .primary: "Основные", .transactions: "Покупки", .updates: "Обновления", .promotions: "Реклама",
    ]
}

// MARK: - Message

@AppEntity(schema: .mail.message)
struct MailMessageEntity: AppEntity, IndexedEntity {
    static let defaultQuery = MailMessageQuery()

    var id: String

    var account: MailAccountEntity
    var mailbox: MailFolderEntity
    var subject: String?
    var sender: IntentPerson
    var to: [IntentPerson]
    var cc: [IntentPerson]
    var bcc: [IntentPerson]
    var body: String?
    var attachments: [IntentFile]
    var category: MailKindEnum?
    var dateReceived: Date
    var dateSent: Date
    var isJunk: Bool
    var isRead: Bool
    var isFlagged: Bool
    var hasAttachments: Bool

    init(id: String) { self.init(id: id, MailData.header(id)) }

    init(_ header: MessageHeader) {
        self.init(id: MessageRef(account: header.accountId, mailbox: header.mailbox, uid: header.uid).id, header)
    }

    private init(id: String, _ header: MessageHeader?) {
        // The plain ones first: the macro makes the others go through `self`.
        self.id = id
        who = header.map(IntentSupport.sender(of:)) ?? ""
        isKnown = header != nil
        hasAttachments = header?.hasAttachments ?? false
        let ref = MessageRef(id: id), arrived = header.map { Date(timeIntervalSince1970: TimeInterval($0.dateUnix)) } ?? .distantPast
        let folder = MailFolderEntity(id: MailData.folderID(ref?.account ?? "", ref?.mailbox ?? ""))
        account = folder.account
        mailbox = folder
        subject = header?.subject
        sender = header.flatMap { h in IntentSupport.people(from: h.fromName.isEmpty ? h.fromAddr : "\(h.fromName) <\(h.fromAddr)>").first }
            ?? IntentPerson(identifier: .unknown, name: .unknown, handle: nil)
        to = IntentSupport.people(from: header?.toAddrs ?? "")
        cc = IntentSupport.people(from: header?.ccAddrs ?? "")
        bcc = []
        body = header.flatMap { $0.preview.isEmpty ? nil : $0.preview }
        attachments = []
        category = nil
        dateReceived = arrived
        dateSent = arrived
        isJunk = ref.flatMap { MailData.box(account: $0.account, name: $0.mailbox) }?.role == .junk
        isRead = header?.seen ?? false
        isFlagged = header?.flagged ?? false
    }

    private var who: String
    private var isKnown: Bool

    var displayRepresentation: DisplayRepresentation {
        let subject = subject ?? ""
        return DisplayRepresentation(
            title: "\(subject.isEmpty ? String(localized: "Без темы") : subject)",
            subtitle: "\(who)",
            image: .init(systemName: (isRead || !isKnown) ? "envelope.open" : "envelope.badge"))
    }
}

struct MailMessageQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [MailMessageEntity] {
        identifiers.filter { MailData.header($0) != nil }.map { MailMessageEntity(id: $0) }
    }

    /// What Siri offers when it has nothing to go by: the newest messages.
    func suggestedEntities() async throws -> [MailMessageEntity] {
        try await Self.newest(unreadOnly: false)
    }

    func entities(matching string: String) async throws -> [MailMessageEntity] {
        ((try? MailData.engine.searchScoped(accountId: nil, mailbox: nil, query: string, limit: 25)) ?? []).map(MailMessageEntity.init)
    }

    @MainActor
    static func newest(unreadOnly: Bool) async throws -> [MailMessageEntity] {
        let store = await IntentSupport.mail()
        return IntentSupport.recent(in: store, unreadOnly: unreadOnly, limit: 15).map(MailMessageEntity.init)
    }
}
