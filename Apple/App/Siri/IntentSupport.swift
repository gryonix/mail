import AppIntents
import Foundation

/// An error Siri says aloud. The text is already in the person's language.
struct SiriError: Error, CustomLocalizedStringResourceConvertible {
    let text: String
    init(_ text: String) { self.text = text }
    var localizedStringResource: LocalizedStringResource { "\(text)" }
}

/// Where a message lives, as one string a Siri action can hold on to.
struct MessageRef {
    let account: String
    let mailbox: String
    let uid: UInt32

    private static let separator = "\u{1F}"

    init(account: String, mailbox: String, uid: UInt32) {
        self.account = account
        self.mailbox = mailbox
        self.uid = uid
    }

    init?(id: String) {
        let parts = id.components(separatedBy: Self.separator)
        guard parts.count == 3, let uid = UInt32(parts[2]) else { return nil }
        self.init(account: parts[0], mailbox: parts[1], uid: uid)
    }

    var id: String { [account, mailbox, String(uid)].joined(separator: Self.separator) }
}

/// What every action needs before it can touch mail: the saved passwords handed
/// to the engine, without the sync and the polling of a full launch. An action
/// may run while the app is not on screen.
@MainActor
enum IntentSupport {
    static func mail() async -> MailStore {
        let store = MailStore.shared
        store.engine.setAttributionTemplate(template: String(localized: "{date}, {who} писал(а):"))
        store.loadAccounts()
        store.unlockAll()
        await store.refreshOAuth()
        return store
    }

    static func account(_ id: String?, in store: MailStore) throws -> AccountConfig {
        guard !store.accounts.isEmpty else {
            throw SiriError(String(localized: "В приложении нет ящиков. Добавьте ящик в приложении."))
        }
        if let id, let found = store.accounts.first(where: { $0.id == id }) { return found }
        if let selected = store.selectedAccountID, let found = store.accounts.first(where: { $0.id == selected }) { return found }
        return store.accounts[0]
    }

    static func header(_ id: String, in store: MailStore) throws -> MessageHeader {
        guard let ref = MessageRef(id: id),
              let header = try? store.engine.cachedMessage(accountId: ref.account, mailbox: ref.mailbox, uid: ref.uid) else {
            throw SiriError(String(localized: "Это письмо уже не найти: возможно, его удалили или переместили."))
        }
        return header
    }

    /// Several messages by id; the ones that have gone are left out.
    static func headers(_ ids: [String], in store: MailStore) -> [MessageHeader] {
        ids.compactMap { try? header($0, in: store) }
    }

    nonisolated static func sender(of header: MessageHeader) -> String {
        header.fromName.isEmpty ? header.fromAddr : header.fromName
    }

    /// The newest messages of the inbox of every mailbox (or of one), unread or not.
    static func recent(in store: MailStore, account: String? = nil, mailbox: String? = nil,
                       unreadOnly: Bool = false, flaggedOnly: Bool = false, limit: Int = 20) -> [MessageHeader] {
        var found: [MessageHeader] = []
        for config in store.accounts where account == nil || config.id == account {
            let boxes = (try? store.engine.cachedMailboxes(accountId: config.id)) ?? []
            let names: [String]
            if let mailbox {
                names = [mailbox]
            } else {
                names = boxes.filter { $0.role == .inbox }.map(\.name)
            }
            for name in names {
                found += (try? store.engine.cachedMessages(accountId: config.id, mailbox: name, limit: 200, offset: 0, sort: .dateNewest)) ?? []
            }
        }
        return found
            .filter { (!unreadOnly || !$0.seen) && (!flaggedOnly || $0.flagged) }
            .sorted { $0.dateUnix > $1.dateUnix }
            .prefix(limit)
            .map { $0 }
    }

    /// The text of a message, from the cache or from the server.
    static func text(of header: MessageHeader, in store: MailStore, maxChars: Int = 1500) async -> String {
        let cached = try? store.engine.cachedPlainText(accountId: header.accountId, mailbox: header.mailbox, uid: header.uid, maxChars: UInt32(maxChars))
        if let cached, !cached.isEmpty { return cached }
        let fetched = (try? await store.engine.messagePlainText(accountId: header.accountId, mailbox: header.mailbox, uid: header.uid)) ?? ""
        return String(fetched.prefix(maxChars))
    }

    /// What goes out with a message sent from an action: the signature, and a
    /// copy to oneself when that is switched on.
    static func prepared(_ message: OutgoingMessage, account: AccountConfig) -> OutgoingMessage {
        var out = message
        let signature = Prefs.signature
        if !signature.isEmpty { out.bodyText += "\n\n" + signature }
        let mine = out.from.isEmpty ? account.email : out.from
        if Prefs.alwaysBccMyself,
           ![out.to, out.cc, out.bcc].contains(where: { $0.contains { $0.caseInsensitiveCompare(mine) == .orderedSame } }) {
            out.bcc.append(mine)
        }
        return out
    }

    /// People out of an address header ("Anna <anna@x.org>, bob@y.org"): what Siri
    /// resolves against the contacts.
    nonisolated static func people(from header: String) -> [IntentPerson] {
        var out: [IntentPerson] = []
        var current = ""
        var quoted = false
        func flush() {
            let piece = current.trimmingCharacters(in: .whitespacesAndNewlines)
            current = ""
            guard piece.contains("@") else { return }
            var name = "", address = piece
            if let open = piece.lastIndex(of: "<"), let close = piece.lastIndex(of: ">"), open < close {
                address = String(piece[piece.index(after: open)..<close])
                name = String(piece[..<open]).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            }
            address = address.trimmingCharacters(in: .whitespaces)
            out.append(IntentPerson(identifier: .applicationDefined(address),
                                    name: name.isEmpty ? .displayName(address) : .displayName(name),
                                    handle: .init(emailAddress: address)))
        }
        for character in header {
            if character == "\"" { quoted.toggle() }
            if (character == "," || character == ";") && !quoted { flush() } else { current.append(character) }
        }
        flush()
        return out
    }

    nonisolated static func name(of person: IntentPerson?) -> String {
        guard let person else { return "" }
        if case .displayName(let name) = person.name { return name }
        return address(of: person) ?? ""
    }

    /// The e-mail address a person Siri picked stands for.
    nonisolated static func address(of person: IntentPerson) -> String? {
        for handle in [person.handle].compactMap({ $0 }) + person.aliases {
            if case .emailAddress(let address) = handle.value { return address }
        }
        if case .applicationDefined(let id) = person.identifier, id.contains("@") { return id }
        return nil
    }

    nonisolated static func addresses(of people: [IntentPerson]) -> [String] { people.compactMap(address(of:)) }

    nonisolated static func addresses(_ list: [String]) -> [String] {
        list.flatMap { $0.split(whereSeparator: { ",; \n".contains($0) }) }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.contains("@") }
    }

    nonisolated static func newMessage(to: [String] = [], cc: [String] = [], bcc: [String] = [], subject: String = "", body: String = "", from: String = "") -> OutgoingMessage {
        OutgoingMessage(to: addresses(to), cc: addresses(cc), bcc: addresses(bcc), subject: subject, bodyText: body,
                        attachments: [], inReplyTo: "", references: "", quotePlain: "", quotedHtml: "", linkCardsHtml: "", from: from)
    }

    /// The name of a language in English, as the assistant prompts expect it.
    nonisolated static var languageName: String { SummaryTarget.englishName }
}

/// A mail error said to the person the way the screens say it, whoever asks.
extension MailError: CustomLocalizedStringResourceConvertible {
    public var localizedStringResource: LocalizedStringResource { "\(MailStore.text(for: self))" }
}
