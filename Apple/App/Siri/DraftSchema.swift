import AppIntents
import Foundation

// A letter Siri writes, from the first word to sending it, as Apple's schema has it. Until it is saved or sent it lies
// here on the device; nothing goes out without a yes.

@available(iOS 27.0, macOS 27.0, *)
@AppEntity(schema: .mail.draft)
struct SiriDraft {
    static let defaultQuery = SiriDraftQuery()

    let id: String
    var to: [IntentPerson]
    var cc: [IntentPerson]
    var bcc: [IntentPerson]
    var subject: String?
    var body: AttributedString?
    var attachments: [IntentFile]
    var account: MailAccountEntity

    init(_ l: Outbox.Letter) {
        func people(_ list: [String]) -> [IntentPerson] { IntentSupport.people(from: list.joined(separator: ", ")) }
        id = l.id.uuidString
        to = people(l.to)
        cc = people(l.cc)
        bcc = people(l.bcc)
        subject = l.subject
        body = AttributedString(l.text)
        attachments = l.files.map { IntentFile(data: $0.data, filename: $0.name) }
        account = MailAccountEntity(id: l.accountID)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\((subject ?? "").isEmpty ? String(localized: "Без темы") : subject ?? "")",
                              subtitle: "\(to.map(IntentSupport.name(of:)).joined(separator: ", "))", image: .init(systemName: "square.and.pencil"))
    }

    struct SiriDraftQuery: EntityStringQuery {
        func entities(for ids: [String]) async throws -> [SiriDraft] { SiriDrafts.all().filter { ids.contains($0.id.uuidString) }.map(SiriDraft.init) }
        func suggestedEntities() async throws -> [SiriDraft] { SiriDrafts.all().map(SiriDraft.init) }
        func entities(matching string: String) async throws -> [SiriDraft] {
            SiriDrafts.all().filter { l in ([l.subject, l.text] + l.to).contains { $0.localizedStandardContains(string) } }.map(SiriDraft.init)
        }
    }
}

enum SiriDrafts {
    private static let folder = SharedEngine.folder.appending(path: "siri-drafts")
    private static func file(_ id: UUID) -> URL { folder.appending(path: "\(id.uuidString).plist") }

    /// The newest first. One nobody came back to for a day is let go.
    static func all() -> [Outbox.Letter] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { f in
            guard let l = try? PropertyListDecoder().decode(Outbox.Letter.self, from: Data(contentsOf: f)) else { return nil }
            guard l.date > .now.addingTimeInterval(-86400) else { try? FileManager.default.removeItem(at: f); return nil }
            return l
        }.sorted { $0.date > $1.date }
    }

    static func letter(_ id: String) throws -> Outbox.Letter {
        guard let l = all().first(where: { $0.id.uuidString == id }) else { throw SiriError(String(localized: "Ничего не найдено.")) }
        return l
    }

    static func keep(_ l: Outbox.Letter) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try PropertyListEncoder().encode(l)
        #if os(iOS)
        try data.write(to: file(l.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: file(l.id), options: .atomic)
        #endif
    }

    static func drop(_ id: UUID) { try? FileManager.default.removeItem(at: file(id)) }
}

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .mail.createDraft)
struct SiriCreateDraft {
    static let title: LocalizedStringResource = "Новое письмо"
    static let isAssistantOnly = true

    var body: AttributedString?
    var to: [IntentPerson]
    var subject: String?
    var cc: [IntentPerson]
    var bcc: [IntentPerson]
    var account: MailAccountEntity?
    var attachments: [IntentFile]

    @MainActor
    func perform() async throws -> some ReturnsValue<SiriDraft> {
        let config = try IntentSupport.account(account?.id, in: await IntentSupport.mail())
        var m = IntentSupport.newMessage(to: IntentSupport.addresses(of: to), cc: IntentSupport.addresses(of: cc), bcc: IntentSupport.addresses(of: bcc), subject: subject ?? "", body: SiriTalk.plain(body))
        m.attachments = attachments.map(SiriTalk.attachment)
        let letter = Outbox.Letter(m, accountID: config.id)
        try SiriDrafts.keep(letter)
        return .result(value: SiriDraft(letter))
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .mail.updateDraft)
struct SiriUpdateDraft {
    static let title: LocalizedStringResource = "Черновик"
    static let isAssistantOnly = true

    var target: SiriDraft
    var to: [IntentPerson]?
    var cc: [IntentPerson]?
    var bcc: [IntentPerson]?
    var subject: String?
    var body: AttributedString?
    var account: MailAccountEntity?
    var attachments: [IntentFile]?

    @MainActor
    func perform() async throws -> some IntentResult {
        let was = try SiriDrafts.letter(target.id)
        var m = was.message
        if let to { m.to = IntentSupport.addresses(of: to) }
        if let cc { m.cc = IntentSupport.addresses(of: cc) }
        if let bcc { m.bcc = IntentSupport.addresses(of: bcc) }
        if let subject { m.subject = subject }
        if let body { m.bodyText = SiriTalk.plain(body) }
        if let attachments { m.attachments = attachments.map(SiriTalk.attachment) }
        var now = Outbox.Letter(m, accountID: account?.id ?? was.accountID)
        now.id = was.id
        try SiriDrafts.keep(now)
        return .result()
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .mail.saveDraft)
struct SiriSaveDraft {
    static let title: LocalizedStringResource = "Сохранить черновик"
    static let isAssistantOnly = true

    var target: SiriDraft

    @MainActor
    func perform() async throws -> some IntentResult {
        let store = await IntentSupport.mail(), l = try SiriDrafts.letter(target.id)
        _ = try await store.engine.saveDraft(accountId: l.accountID, message: Smime.sealed(l.message, account: l.accountID, engine: store.engine, draft: true))
        SiriDrafts.drop(l.id)
        return .result()
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .mail.sendDraft)
struct SiriSendDraft {
    static let title: LocalizedStringResource = "Отправить письмо"
    static let isAssistantOnly = true

    var target: SiriDraft
    var sendLaterDate: Date?

    @MainActor
    func perform() async throws -> some IntentResult {
        let store = await IntentSupport.mail(), l = try SiriDrafts.letter(target.id)
        let config = try IntentSupport.account(l.accountID, in: store)
        guard !(l.to + l.cc + l.bcc).isEmpty else { throw SiriError(String(localized: "Нужен хотя бы один адрес получателя.")) }
        let whom = (l.to + l.cc + l.bcc).joined(separator: ", ")
        try await requestConfirmation(dialog: "\(String(localized: "Отправить письмо «\(l.subject)» для \(whom) с адреса \(config.email)?"))")
        let message = IntentSupport.prepared(l.message, account: config)
        if let sendLaterDate, sendLaterDate > .now {
            // Those that wait already are planned together with it.
            store.loadScheduled()
            guard await store.sendLater(message, at: sendLaterDate, accountID: config.id, quiet: true) else { throw SiriError(String(localized: "Письмо ещё не ушло")) }
        } else {
            try await store.engine.send(accountId: config.id, message: Smime.sealed(message, account: config.id, engine: store.engine))
        }
        SiriDrafts.drop(l.id)
        return .result()
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .mail.deleteDraft)
struct SiriDeleteDraft: DeleteIntent {
    static let title: LocalizedStringResource = "Удалить черновик"
    static let isAssistantOnly = true

    var entities: [SiriDraft]

    func perform() async throws -> some IntentResult {
        for d in entities { UUID(uuidString: d.id).map(SiriDrafts.drop) }
        return .result()
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .mail.openDraft)
struct SiriOpenDraft: OpenIntent {
    static let title: LocalizedStringResource = "Черновик"
    static let isAssistantOnly = true
    static let supportedModes: IntentModes = .foreground

    var target: SiriDraft

    @MainActor
    func perform() async throws -> some IntentResult {
        let store = await IntentSupport.mail(), l = try SiriDrafts.letter(target.id)
        store.composeAccountID = l.accountID
        store.composing = ComposeRequest(message: l.message)
        // It is the window's now.
        SiriDrafts.drop(l.id)
        return .result()
    }
}
