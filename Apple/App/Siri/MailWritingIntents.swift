import AppIntents
import Foundation

/// The people and the typed addresses a message goes to, as one list.
private func recipients(_ people: [IntentPerson], _ typed: [String] = []) -> [String] {
    IntentSupport.addresses(of: people) + IntentSupport.addresses(typed)
}

private func spoken(_ list: [String]) -> String { list.joined(separator: ", ") }

struct ComposeMailIntent: AppIntent {
    static let title: LocalizedStringResource = "Новое письмо"
    static let description = IntentDescription("Открывает окно нового письма, уже заполненное тем, что вы назвали. Получателя можно назвать по имени из контактов. Письмо не уходит, пока вы не нажмёте отправить.", categoryName: "Письма")
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground }
    static let openAppWhenRun = true

    @Parameter(title: "Кому") var to: [IntentPerson]
    @Parameter(title: "Адреса") var addresses: [String]
    @Parameter(title: "Тема") var subject: String?
    @Parameter(title: "Текст") var body: String?
    @Parameter(title: "С адреса") var from: String?
    @Parameter(title: "Ящик") var account: MailAccountEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Написать письмо \(\.$to)") { \.$addresses; \.$subject; \.$body; \.$account; \.$from }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let store = await IntentSupport.mail()
        let config = try IntentSupport.account(account?.id, in: store)
        store.composeAccountID = config.id
        var message = IntentSupport.newMessage(to: recipients(to, addresses), subject: subject ?? "", body: body ?? "", from: from ?? "")
        let signature = Prefs.signature
        if !signature.isEmpty, message.bodyText.isEmpty { message.bodyText = "\n\n" + signature }
        store.composing = ComposeRequest(message: message)
        return .result()
    }
}

struct SendMailIntent: AppIntent {
    static let title: LocalizedStringResource = "Отправить письмо"
    static let description = IntentDescription("Отправляет письмо сразу, без окна. Перед отправкой спрашивает подтверждение. Получателя можно назвать по имени из контактов; писать можно с адреса-алиаса ящика.", categoryName: "Письма")

    @Parameter(title: "Кому") var to: [IntentPerson]
    @Parameter(title: "Адреса") var addresses: [String]
    @Parameter(title: "Копия") var cc: [IntentPerson]
    @Parameter(title: "Скрытая копия") var bcc: [IntentPerson]
    @Parameter(title: "Тема") var subject: String
    @Parameter(title: "Текст") var body: String
    @Parameter(title: "С адреса") var from: String?
    @Parameter(title: "Ящик") var account: MailAccountEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Отправить письмо \(\.$to) с темой \(\.$subject)") { \.$body; \.$addresses; \.$cc; \.$bcc; \.$account; \.$from }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = await IntentSupport.mail()
        let config = try IntentSupport.account(account?.id, in: store)
        let message = IntentSupport.newMessage(to: recipients(to, addresses), cc: recipients(cc), bcc: recipients(bcc),
                                               subject: subject, body: body, from: from ?? "")
        guard !message.to.isEmpty else { throw SiriError(String(localized: "Нужен хотя бы один адрес получателя.")) }
        let sender = (from ?? "").isEmpty ? config.email : from ?? config.email
        try await requestConfirmation(dialog: "\(String(localized: "Отправить письмо «\(subject)» для \(spoken(message.to)) с адреса \(sender)?"))")
        try await store.engine.send(accountId: config.id, message: Smime.sealed(IntentSupport.prepared(message, account: config), account: config.id, engine: store.engine))
        return .result(dialog: "\(String(localized: "Письмо отправлено."))")
    }
}

struct SaveDraftIntent: AppIntent {
    static let title: LocalizedStringResource = "Сохранить черновик"
    static let description = IntentDescription("Сохраняет письмо в черновики ящика, ничего не отправляя.", categoryName: "Письма")

    @Parameter(title: "Кому") var to: [IntentPerson]
    @Parameter(title: "Адреса") var addresses: [String]
    @Parameter(title: "Тема") var subject: String
    @Parameter(title: "Текст") var body: String
    @Parameter(title: "Ящик") var account: MailAccountEntity?
    @Parameter(title: "С адреса") var from: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Сохранить черновик \(\.$subject)") { \.$to; \.$addresses; \.$body; \.$account; \.$from }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = await IntentSupport.mail()
        let config = try IntentSupport.account(account?.id, in: store)
        let message = IntentSupport.newMessage(to: recipients(to, addresses), subject: subject, body: body, from: from ?? "")
        _ = try await store.engine.saveDraft(accountId: config.id, message: Smime.sealed(message, account: config.id, engine: store.engine, draft: true))
        return .result(dialog: "\(String(localized: "Черновик сохранён."))")
    }
}

@AppIntent(schema: .mail.replyMail)
struct ReplyMailIntent: AppIntent {
    static let title: LocalizedStringResource = "Ответить на письмо"
    static let description = IntentDescription("Отвечает на письмо. Без отправки сразу открывает окно ответа с вашим текстом; с отправкой спрашивает подтверждение и отправляет сам.", categoryName: "Письма")

    var target: MailMessageEntity
    var account: MailAccountEntity?
    var attachments: [IntentFile]
    var to: [IntentPerson]
    var cc: [IntentPerson]
    var bcc: [IntentPerson]
    var subject: String?
    var body: String?
    var isReplyAll: Bool

    @Parameter(title: "Отправить сразу") var sendNow: Bool?

    // Opens the app only when a window is wanted.
    @available(iOS 26.0, *) static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = await IntentSupport.mail()
        let header = try IntentSupport.header(target.id, in: store)
        var draft = try await store.engine.replyDraft(accountId: header.accountId, mailbox: header.mailbox, uid: header.uid, mode: isReplyAll ? .replyAll : .reply)
        if !to.isEmpty { draft.to = IntentSupport.addresses(of: to) }
        if !cc.isEmpty { draft.cc = IntentSupport.addresses(of: cc) }
        if !bcc.isEmpty { draft.bcc = IntentSupport.addresses(of: bcc) }
        if let subject, !subject.isEmpty { draft.subject = subject }
        if let body, !body.isEmpty { draft.bodyText = body + (draft.bodyText.isEmpty ? "" : "\n\n" + draft.bodyText) }
        draft.attachments += attachments.map(SiriTalk.attachment)
        if sendNow == true {
            let config = try IntentSupport.account(header.accountId, in: store)
            try await requestConfirmation(dialog: "\(String(localized: "Ответить \(spoken(draft.to)): «\(body ?? "")»?"))")
            try await store.engine.send(accountId: header.accountId, message: Smime.sealed(IntentSupport.prepared(draft, account: config), account: header.accountId, engine: store.engine))
            return .result(dialog: "\(String(localized: "Ответ отправлен."))")
        }
        if #available(iOS 26.0, *) { try await continueInForeground() } else { throw needsToContinueInForegroundError() }
        store.composeAccountID = header.accountId
        store.composing = ComposeRequest(message: draft, original: header)
        return .result(dialog: "\(String(localized: "Ответ готов."))")
    }
}

@AppIntent(schema: .mail.forwardMail)
struct ForwardMailIntent: AppIntent {
    static let title: LocalizedStringResource = "Переслать письмо"
    static let description = IntentDescription("Пересылает письмо. Без отправки сразу открывает окно; с отправкой спрашивает подтверждение.", categoryName: "Письма")

    var target: MailMessageEntity
    var account: MailAccountEntity?
    var attachments: [IntentFile]
    var to: [IntentPerson]
    var cc: [IntentPerson]
    var bcc: [IntentPerson]
    var subject: String?
    var body: String?

    @Parameter(title: "Отправить сразу") var sendNow: Bool?

    @available(iOS 26.0, *) static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = await IntentSupport.mail()
        let header = try IntentSupport.header(target.id, in: store)
        var draft = try await store.engine.replyDraft(accountId: header.accountId, mailbox: header.mailbox, uid: header.uid, mode: .forward)
        draft.to = IntentSupport.addresses(of: to)
        draft.cc = IntentSupport.addresses(of: cc)
        draft.bcc = IntentSupport.addresses(of: bcc)
        if let subject, !subject.isEmpty { draft.subject = subject }
        if let body, !body.isEmpty { draft.bodyText = body + (draft.bodyText.isEmpty ? "" : "\n\n" + draft.bodyText) }
        draft.attachments += attachments.map(SiriTalk.attachment)
        if sendNow == true {
            guard !draft.to.isEmpty else { throw SiriError(String(localized: "Нужен адрес, куда переслать.")) }
            let config = try IntentSupport.account(header.accountId, in: store)
            try await requestConfirmation(dialog: "\(String(localized: "Переслать письмо «\(header.subject)» для \(spoken(draft.to))?"))")
            try await store.engine.send(accountId: header.accountId, message: Smime.sealed(IntentSupport.prepared(draft, account: config), account: header.accountId, engine: store.engine))
            return .result(dialog: "\(String(localized: "Письмо переслано."))")
        }
        if #available(iOS 26.0, *) { try await continueInForeground() } else { throw needsToContinueInForegroundError() }
        store.composeAccountID = header.accountId
        store.composing = ComposeRequest(message: draft, original: header)
        return .result(dialog: "\(String(localized: "Пересылка готова."))")
    }
}

#if os(iOS)
// Before iOS 26 this is how an intent brings the app to the front halfway.
extension ReplyMailIntent: ForegroundContinuableIntent {}
extension ForwardMailIntent: ForegroundContinuableIntent {}
#endif
