import AppIntents
import Foundation

// These types follow Apple's mail schema, so that Siri and Apple Intelligence
// know them as a mailbox, a folder and a message of a mail app and can act on
// them (read, answer, move, delete) without being taught each phrase.

// MARK: - Reading the cache without the main actor

/// What the properties of an entity are made of. They are read when Siri asks,
/// from the same cache the screens use, and not copied when the entity is made.
enum MailData {
    static var engine: MailEngine { SharedEngine.instance }

    static func account(_ id: String) -> AccountConfig? {
        ((try? engine.accounts()) ?? []).first { $0.id == id }
    }

    static func accountName(_ id: String) -> String {
        let label = ((try? engine.accountLabels()) ?? []).first { $0.accountId == id }?.label
        return label.flatMap { $0.isEmpty ? nil : $0 } ?? account(id)?.email ?? ""
    }

    static func box(account: String, name: String) -> MailboxInfo? {
        ((try? engine.cachedMailboxes(accountId: account)) ?? []).first { $0.name == name }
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
    var emailAddress: String { MailData.account(id)?.email ?? "" }
    var name: String { MailData.accountName(id) }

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
    var account: MailAccountEntity { MailAccountEntity(id: MailData.folder(id)?.account ?? "") }
    var name: String { info?.displayName ?? "" }
    /// The server's own name of the folder, which is what the engine is asked by.
    var boxName: String { MailData.folder(id)?.box ?? "" }
    var accountID: String { MailData.folder(id)?.account ?? "" }
    var unread: Int { Int(info?.unread ?? 0) }
    var total: Int { Int(info?.total ?? 0) }

    private var info: MailboxInfo? {
        MailData.folder(id).flatMap { MailData.box(account: $0.account, name: $0.box) }
    }

    init(id: String) { self.id = id }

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
struct MailMessageEntity: AppEntity {
    static let defaultQuery = MailMessageQuery()

    var id: String

    init(id: String) { self.id = id }

    init(_ header: MessageHeader) {
        id = MessageRef(account: header.accountId, mailbox: header.mailbox, uid: header.uid).id
    }

    private var header: MessageHeader? { MailData.header(id) }

    var account: MailAccountEntity { MailAccountEntity(id: MessageRef(id: id)?.account ?? "") }
    var mailbox: MailFolderEntity {
        let ref = MessageRef(id: id)
        return MailFolderEntity(id: MailData.folderID(ref?.account ?? "", ref?.mailbox ?? ""))
    }
    var subject: String? { header?.subject }
    var sender: IntentPerson {
        let unknown = IntentPerson(identifier: .unknown, name: .unknown, handle: nil)
        guard let header else { return unknown }
        return IntentSupport.people(from: header.fromName.isEmpty ? header.fromAddr : "\(header.fromName) <\(header.fromAddr)>").first ?? unknown
    }
    var to: [IntentPerson] { IntentSupport.people(from: header?.toAddrs ?? "") }
    var cc: [IntentPerson] { IntentSupport.people(from: header?.ccAddrs ?? "") }
    var bcc: [IntentPerson] { [] }
    var body: String? { header.flatMap { $0.preview.isEmpty ? nil : $0.preview } }
    var attachments: [IntentFile] { [] }
    var category: MailKindEnum? { nil }
    var dateReceived: Date { header.map { Date(timeIntervalSince1970: TimeInterval($0.dateUnix)) } ?? .distantPast }
    var dateSent: Date { dateReceived }
    var isJunk: Bool {
        guard let ref = MessageRef(id: id) else { return false }
        return MailData.box(account: ref.account, name: ref.mailbox)?.role == .junk
    }
    var isRead: Bool { header?.seen ?? false }
    var isFlagged: Bool { header?.flagged ?? false }
    var hasAttachments: Bool { header?.hasAttachments ?? false }

    var displayRepresentation: DisplayRepresentation {
        let header = header
        let subject = header?.subject ?? ""
        return DisplayRepresentation(
            title: "\(subject.isEmpty ? String(localized: "Без темы") : subject)",
            subtitle: "\(header.map(IntentSupport.sender(of:)) ?? "")",
            image: .init(systemName: (header?.seen ?? true) ? "envelope.open" : "envelope.badge"))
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
