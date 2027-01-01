import AppIntents
import Foundation

// MARK: - Reading

struct UnreadCountIntent: AppIntent {
    static let title: LocalizedStringResource = "Сколько непрочитанных писем"
    static let description = IntentDescription("Число непрочитанных писем во входящих: во всех ящиках или в одном.", categoryName: "Чтение")

    @Parameter(title: "Ящик") var account: MailAccountEntity?

    static var parameterSummary: some ParameterSummary { Summary("Непрочитанные письма \(\.$account)") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Int> & ProvidesDialog {
        let store = await IntentSupport.mail()
        let accounts = store.accounts.filter { account == nil || $0.id == account?.id }
        let count = accounts.reduce(0) { $0 + Int((try? store.engine.inboxUnread(accountId: $1.id)) ?? 0) }
        let said = count == 0
            ? String(localized: "Непрочитанных писем нет.")
            : String(localized: "Непрочитанных писем: \(count).")
        return .result(value: count, dialog: "\(said)")
    }
}

struct LatestMailIntent: AppIntent {
    static let title: LocalizedStringResource = "Последнее письмо"
    static let description = IntentDescription("Находит самое новое письмо во входящих и зачитывает отправителя, тему и начало текста.", categoryName: "Чтение")

    @Parameter(title: "Только непрочитанные", default: false) var unreadOnly: Bool
    @Parameter(title: "Ящик") var account: MailAccountEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Последнее письмо \(\.$account)") { \.$unreadOnly }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<MailMessageEntity> & ProvidesDialog {
        let store = await IntentSupport.mail()
        guard let header = IntentSupport.recent(in: store, account: account?.id, unreadOnly: unreadOnly, limit: 1).first else {
            throw SiriError(unreadOnly ? String(localized: "Новых писем нет.") : String(localized: "Во входящих пусто."))
        }
        let text = await IntentSupport.text(of: header, in: store, maxChars: 600)
        let who = IntentSupport.sender(of: header)
        let said = String(localized: "Письмо от \(who). Тема: \(header.subject). \(text)")
        return .result(value: MailMessageEntity(header), dialog: "\(said)")
    }
}

struct ReadMessageIntent: AppIntent {
    static let title: LocalizedStringResource = "Прочитать письмо"
    static let description = IntentDescription("Зачитывает текст письма и возвращает его как текст.", categoryName: "Чтение")

    @Parameter(title: "Письмо") var message: MailMessageEntity

    static var parameterSummary: some ParameterSummary { Summary("Прочитать \(\.$message)") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let store = await IntentSupport.mail()
        let header = try IntentSupport.header(message.id, in: store)
        let text = await IntentSupport.text(of: header, in: store, maxChars: 4000)
        guard !text.isEmpty else { throw SiriError(String(localized: "В этом письме нет текста.")) }
        return .result(value: text, dialog: "\(String(text.prefix(1200)))")
    }
}

struct SummarizeMessageIntent: AppIntent {
    static let title: LocalizedStringResource = "Кратко пересказать письмо"
    static let description = IntentDescription("Пересказывает письмо в нескольких предложениях моделью, выбранной в настройках ИИ.", categoryName: "Чтение")

    @Parameter(title: "Письмо") var message: MailMessageEntity
    @Parameter(title: "Предложений", default: 2, inclusiveRange: (1, 6)) var sentences: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Пересказать \(\.$message)") { \.$sentences }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let store = await IntentSupport.mail()
        let header = try IntentSupport.header(message.id, in: store)
        let text = await IntentSupport.text(of: header, in: store, maxChars: 6000)
        guard !text.isEmpty else { throw SiriError(String(localized: "В этом письме нет текста.")) }
        guard AIChoice.isConfigured else {
            throw SiriError(LocalTranslator.unavailableReason ?? String(localized: "Модель на устройстве недоступна."))
        }
        guard let summary = await AIAssistant.summary(of: text, subject: header.subject, in: IntentSupport.languageName, store: store, sentences: sentences,
                                                              from: header.fromName, earlier: await AIAssistant.earlier(header, store: store)) else {
            throw SiriError(String(localized: "Не получилось пересказать письмо."))
        }
        return .result(value: summary, dialog: "\(summary)")
    }
}

struct SearchMailIntent: AppIntent {
    static let title: LocalizedStringResource = "Найти письма"
    static let description = IntentDescription("Ищет письма по тексту во всех ящиках или в одной папке.", categoryName: "Чтение")

    @Parameter(title: "Что искать") var text: String
    @Parameter(title: "Папка") var folder: MailFolderEntity?
    @Parameter(title: "Только непрочитанные", default: false) var unreadOnly: Bool
    @Parameter(title: "Только с флажком", default: false) var flaggedOnly: Bool
    @Parameter(title: "Сколько показать", default: 10, inclusiveRange: (1, 50)) var limit: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Найти письма «\(\.$text)»") { \.$folder; \.$unreadOnly; \.$flaggedOnly; \.$limit }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[MailMessageEntity]> & ProvidesDialog {
        let store = await IntentSupport.mail()
        let found = (try? store.engine.searchScoped(accountId: folder?.accountID, mailbox: folder?.boxName, query: text, limit: 200)) ?? []
        let filtered = found.filter { (!unreadOnly || !$0.seen) && (!flaggedOnly || $0.flagged) }.prefix(limit)
        let list = filtered.map(MailMessageEntity.init)
        guard let first = list.first else { return .result(value: [], dialog: "\(String(localized: "Ничего не найдено."))") }
        let said = String(localized: "Найдено писем: \(list.count). Первое: \(IntentSupport.name(of: first.sender)), \(first.subject ?? "").")
        return .result(value: list, dialog: "\(said)")
    }
}

struct CheckMailIntent: AppIntent {
    static let title: LocalizedStringResource = "Проверить почту"
    static let description = IntentDescription("Спрашивает серверы, не пришло ли что-то новое.", categoryName: "Чтение")

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Int> & ProvidesDialog {
        let store = await IntentSupport.mail()
        var fresh = 0
        for account in store.accounts {
            fresh += ((try? await store.engine.checkNewMail(accountId: account.id)) ?? []).count
        }
        store.reloadMessagesFromCache()
        let said = fresh == 0 ? String(localized: "Новых писем нет.") : String(localized: "Новых писем: \(fresh).")
        return .result(value: fresh, dialog: "\(said)")
    }
}

struct ListFoldersIntent: AppIntent {
    static let title: LocalizedStringResource = "Папки почты"
    static let description = IntentDescription("Список папок ящика с числом непрочитанных писем.", categoryName: "Чтение")

    @Parameter(title: "Ящик") var account: MailAccountEntity?

    static var parameterSummary: some ParameterSummary { Summary("Папки \(\.$account)") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[MailFolderEntity]> {
        _ = await IntentSupport.mail()
        let list = MailFolderEntity.all().filter { account == nil || $0.accountID == account?.id }
        return .result(value: list)
    }
}

// MARK: - Opening

struct OpenMessageIntent: AppIntent, OpenIntent {
    static let title: LocalizedStringResource = "Открыть письмо"
    static let description = IntentDescription("Открывает письмо в приложении.", categoryName: "Открыть")
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground }
    static let openAppWhenRun = true

    @Parameter(title: "Письмо") var target: MailMessageEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        let store = await IntentSupport.mail()
        let header = try IntentSupport.header(target.id, in: store)
        store.requestedTab = "mail"
        store.show(MailSelection(scope: .folder, account: header.accountId, mailbox: header.mailbox))
        store.selectedMessage = header
        return .result()
    }
}

struct OpenFolderIntent: AppIntent, OpenIntent {
    static let title: LocalizedStringResource = "Открыть папку"
    static let description = IntentDescription("Открывает папку почты.", categoryName: "Открыть")
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground }
    static let openAppWhenRun = true

    @Parameter(title: "Папка") var target: MailFolderEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        let store = await IntentSupport.mail()
        store.requestedTab = "mail"
        store.show(MailSelection(scope: .folder, account: target.accountID, mailbox: target.boxName))
        return .result()
    }
}

struct OpenAllInboxesIntent: AppIntent {
    static let title: LocalizedStringResource = "Открыть все входящие"
    static let description = IntentDescription("Открывает входящие всех ящиков.", categoryName: "Открыть")
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground }
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        let store = await IntentSupport.mail()
        store.requestedTab = "mail"
        store.selectScope(.allInboxes)
        return .result()
    }
}

struct OpenFlaggedIntent: AppIntent {
    static let title: LocalizedStringResource = "Открыть письма с флажком"
    static let description = IntentDescription("Открывает все письма с флажком.", categoryName: "Открыть")
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground }
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        let store = await IntentSupport.mail()
        store.requestedTab = "mail"
        store.selectScope(.flagged)
        return .result()
    }
}

// MARK: - Organising

@AppIntent(schema: .mail.updateMail)
struct UpdateMailIntent: AppIntent {
    static let title: LocalizedStringResource = "Изменить письма"
    static let description = IntentDescription("Отмечает письма прочитанными или непрочитанными, ставит и снимает флажок, переносит в спам или в другую папку того же ящика.", categoryName: "Порядок")

    var target: [MailMessageEntity]
    var isRead: Bool?
    var isFlagged: Bool?
    var isJunk: Bool?
    var mailbox: MailFolderEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = await IntentSupport.mail()
        let list = IntentSupport.headers(target.map(\.id), in: store)
        guard !list.isEmpty else { throw SiriError(String(localized: "Эти письма уже не найти.")) }
        for header in list {
            let engine = store.engine
            if let isRead { try await engine.setSeen(accountId: header.accountId, mailbox: header.mailbox, uid: header.uid, seen: isRead) }
            if let isFlagged { try await engine.setFlagged(accountId: header.accountId, mailbox: header.mailbox, uid: header.uid, flagged: isFlagged) }
            var destination: String?
            if let mailbox, mailbox.accountID == header.accountId { destination = mailbox.boxName }
            if let isJunk {
                destination = try engine.mailboxForRole(accountId: header.accountId, role: isJunk ? .junk : .inbox) ?? destination
            }
            if let destination, destination != header.mailbox {
                try await engine.moveMessage(accountId: header.accountId, mailbox: header.mailbox, uid: header.uid, destination: destination)
            }
        }
        store.reloadMessagesFromCache()
        await ReadNotices.sweep(store)
        return .result(dialog: "\(String(localized: "Готово: \(list.count)."))")
    }
}

@AppIntent(schema: .mail.archiveMail)
struct ArchiveMessageIntent: AppIntent {
    static let title: LocalizedStringResource = "Архивировать письма"
    static let description = IntentDescription("Переносит письма в архив.", categoryName: "Порядок")

    var entities: [MailMessageEntity]

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = await IntentSupport.mail()
        let list = IntentSupport.headers(entities.map(\.id), in: store)
        var done = 0
        for header in list {
            guard let archive = try store.engine.mailboxForRole(accountId: header.accountId, role: .archive) else { continue }
            try await store.engine.moveMessage(accountId: header.accountId, mailbox: header.mailbox, uid: header.uid, destination: archive)
            done += 1
        }
        store.reloadMessagesFromCache()
        guard done > 0 else { throw SiriError(String(localized: "У этого ящика нет папки архива.")) }
        return .result(dialog: "\(String(localized: "В архиве: \(done)."))")
    }
}

@AppIntent(schema: .mail.deleteMail)
struct DeleteMessageIntent: AppIntent, DeleteIntent {
    static let title: LocalizedStringResource = "Удалить письма"
    static let description = IntentDescription("Переносит письма в корзину. Спрашивает подтверждение.", categoryName: "Порядок")

    @Parameter(title: "Письма") var entities: [MailMessageEntity]

    static var parameterSummary: some ParameterSummary { Summary("Удалить \(\.$entities)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = await IntentSupport.mail()
        let list = IntentSupport.headers(entities.map(\.id), in: store)
        guard !list.isEmpty else { throw SiriError(String(localized: "Эти письма уже не найти.")) }
        try await requestConfirmation(conditions: [], actionName: .custom(acceptLabel: "Удалить", acceptAlternatives: [], denyLabel: "Отмена", denyAlternatives: [], destructive: true),
                                      dialog: "\(String(localized: "Удалить писем: \(list.count)?"))")
        for header in list {
            if let trash = try store.engine.mailboxForRole(accountId: header.accountId, role: .trash), trash != header.mailbox {
                try await store.engine.moveMessage(accountId: header.accountId, mailbox: header.mailbox, uid: header.uid, destination: trash)
            } else {
                try await store.engine.deleteMessage(accountId: header.accountId, mailbox: header.mailbox, uid: header.uid)
            }
        }
        store.reloadMessagesFromCache()
        return .result(dialog: "\(String(localized: "Удалено: \(list.count)."))")
    }
}

struct MarkAllReadIntent: AppIntent {
    static let title: LocalizedStringResource = "Прочитать всё в папке"
    static let description = IntentDescription("Отмечает прочитанными все письма папки. Спрашивает подтверждение.", categoryName: "Порядок")

    @Parameter(title: "Папка") var folder: MailFolderEntity

    static var parameterSummary: some ParameterSummary { Summary("Отметить всё прочитанным в \(\.$folder)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = await IntentSupport.mail()
        let unread = ((try? store.engine.cachedMessages(accountId: folder.accountID, mailbox: folder.boxName, limit: 500, offset: 0, sort: .unreadFirst)) ?? []).filter { !$0.seen }
        guard !unread.isEmpty else { return .result(dialog: "\(String(localized: "Непрочитанных писем нет."))") }
        try await requestConfirmation(dialog: "\(String(localized: "Отметить прочитанными письма: \(unread.count)?"))")
        for header in unread {
            try await store.engine.setSeen(accountId: header.accountId, mailbox: header.mailbox, uid: header.uid, seen: true)
        }
        store.reloadMessagesFromCache()
        await ReadNotices.sweep(store)
        return .result(dialog: "\(String(localized: "Отмечено прочитанным: \(unread.count)."))")
    }
}
