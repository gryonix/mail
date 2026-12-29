import Foundation

/// The mail preferences that live in the iOS Settings app (Settings.bundle) —
/// the ones Apple Mail has, named and ordered the way Apple Mail has them.
/// Keys and defaults are here and in Root.plist; the Settings app does not
/// write a default until the person touches a row, so the code's defaults are
/// the ones that count.
enum Prefs {
    private static var d: UserDefaults { .standard }

    // Message list
    /// Lines of preview under a subject: 0…5.
    static var previewLines: Int { Int(d.string(forKey: "previewLines") ?? "") ?? 2 }
    /// After deleting or moving the open message: "next" shows the one below, "list" goes back.
    static var showsNextAfterRemoval: Bool { (d.string(forKey: "afterRemoval") ?? "next") == "next" }
    /// When opening a message marks it read: "opened", "after2" or "never".
    static var markReadMode: String { d.string(forKey: "markReadMode") ?? "opened" }

    // Messages
    static var askBeforeDeleting: Bool { d.bool(forKey: "askBeforeDeleting") }
    static var loadRemoteImages: Bool { d.bool(forKey: "loadRemoteImages") }
    /// Company logos on the badges of organisations (taken from the sender's own site).
    static var showBrandLogos: Bool { d.object(forKey: "showBrandLogos") as? Bool ?? true }

    /// Pictures up to this many MB are shown in the letter at once; bigger ones wait
    /// behind a card until tapped. 0: none at once; 9999: any size.
    static var attachmentAutoMB: Int { Int(d.string(forKey: "attachmentAutoMB") ?? "") ?? 10 }
    static func attachmentTooBigToShow(_ bytes: Int) -> Bool {
        let mb = attachmentAutoMB
        return mb < 9999 && bytes > mb * 1_048_576
    }

    // Composing
    static var alwaysBccMyself: Bool { d.bool(forKey: "alwaysBccMyself") }
    static var signature: String { (d.string(forKey: "signature") ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    // Sending
    /// Seconds a sent message waits so it can still be taken back: 0, 10, 20 or 30.
    static var undoSendSeconds: Int { Int(d.string(forKey: "undoSendDelay") ?? "") ?? 0 }

    /// The whoosh of a letter that has gone out, as in Apple Mail.
    static var sentSound: Bool { d.object(forKey: "sentSound") as? Bool ?? true }

    // Composing, continued
    /// Comma-separated domains the person writes inside; addresses outside them are marked.
    static var markedDomains: [String] {
        (d.string(forKey: "markedDomains") ?? "").lowercased()
            .split(whereSeparator: { ", ;".contains($0) })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "@ ")) }
            .filter { !$0.isEmpty }
    }
    static var quoteLevelButton: Bool { d.object(forKey: "quoteLevelButton") as? Bool ?? true }
    /// "never", "always" or "whenRecipients" (Apple's default).
    static var attachmentsInReplies: String { d.string(forKey: "attachmentsInReplies") ?? "whenRecipients" }
    /// S/MIME, for the addresses that have a certificate.
    static var signLetters: Bool { d.object(forKey: "signLetters") as? Bool ?? true }
    static var encryptLetters: Bool { d.object(forKey: "encryptLetters") as? Bool ?? false }
    static var addLinkPreviews: Bool { d.object(forKey: "addLinkPreviews") as? Bool ?? true }

    /// Whether an address is outside the marked domains (nothing is marked when none are set).
    static func isOutsideMarkedDomains(_ address: String) -> Bool {
        let domains = markedDomains
        guard !domains.isEmpty, let at = address.lastIndex(of: "@") else { return false }
        let domain = address[address.index(after: at)...].lowercased()
        return !domains.contains { domain == $0 || domain.hasSuffix("." + $0) }
    }

    // Threading
    static var completeThreads: Bool { d.object(forKey: "completeThreads") as? Bool ?? true }
    static var threadNewestFirst: Bool { d.object(forKey: "threadNewestFirst") as? Bool ?? true }
    static var collapseReadInThreads: Bool { d.object(forKey: "collapseReadInThreads") as? Bool ?? true }

    // Privacy and follow-up
    static var protectMailActivity: Bool { d.object(forKey: "protectMailActivity") as? Bool ?? true }
    /// Days after which an unanswered sent letter is suggested for a follow-up; 0 is off.
    static var followUpDays: Int { Int(d.string(forKey: "followUpDays") ?? "") ?? 3 }

    // Calendar
    /// How long a new event is, in minutes: 30, 60, 90 or 120.
    static var newEventMinutes: Int { Int(d.string(forKey: "newEventMinutes") ?? "") ?? 60 }

    // Writing help (the person's chosen model)
    static var smartReplies: Bool { d.bool(forKey: "smartReplies") }
    static var summarizePreviews: Bool { d.bool(forKey: "summarizePreviews") }
}

/// One of the signatures of a mailbox: "Formal", "Friendly"…
struct NamedSignature: Codable, Hashable, Identifiable {
    var id = UUID().uuidString
    var name = ""
    var text = ""

    var shownName: String {
        if !name.isEmpty { return name }
        return text.split(separator: "\n").first.map(String.init) ?? String(localized: "Без названия")
    }
}

/// The signatures of a mailbox and which of them stands in a new
/// letter and which in an answer. The first one does where none was chosen; `none` is a choice too.
struct SignatureSet: Codable, Equatable {
    static let none = "none"
    var list: [NamedSignature] = []
    var fresh: String?
    var answer: String?

    func usual(answering: Bool) -> NamedSignature? {
        let chosen = answering ? answer ?? fresh : fresh
        if chosen == Self.none { return nil }
        return list.first { $0.id == chosen } ?? list.first
    }
}

/// The signatures by mailbox (what Apple Mail's Settings → Composing → Signature does per account).
/// A mailbox without one of its own uses the general one from Settings → Composing.
enum AccountSignatures {
    /// One text for each mailbox, as it was until 2026-12-28.
    private static let oldKey = "accountSignatures"
    private static let key = "accountSignatureSets"

    static func set(of accountID: String) -> SignatureSet {
        if let raw = (UserDefaults.standard.dictionary(forKey: key) as? [String: String])?[accountID],
           let kept = try? JSONDecoder().decode(SignatureSet.self, from: Data(raw.utf8)) { return kept }
        let old = (UserDefaults.standard.dictionary(forKey: oldKey) as? [String: String])?[accountID] ?? ""
        // The same number each time it is read, until it is kept in the new way.
        return old.isEmpty ? SignatureSet() : SignatureSet(list: [NamedSignature(id: "first", text: old)])
    }

    static func save(_ now: SignatureSet, for accountID: String) {
        var map = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        guard now != set(of: accountID), let data = try? JSONEncoder().encode(now) else { return }
        map[accountID] = String(decoding: data, as: UTF8.self)
        UserDefaults.standard.set(map, forKey: key)
    }

    /// The text of the one in new letters, or "" when the mailbox has none: what a server keeps, which knows only one.
    static func own(_ accountID: String) -> String {
        (set(of: accountID).usual(answering: false)?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The one in new letters came from elsewhere with other words.
    static func set(_ text: String, for accountID: String) {
        var now = set(of: accountID)
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines), id = now.usual(answering: false)?.id
        if let i = now.list.firstIndex(where: { $0.id == id }) {
            if t.isEmpty { now.list.remove(at: i) } else { now.list[i].text = t }
        } else if let known = now.list.first(where: { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == t }), !t.isEmpty {
            now.fresh = known.id
        } else if !t.isEmpty {
            let new = NamedSignature(text: t)
            now.list.append(new)
            now.fresh = new.id
        }
        save(now, for: accountID)
    }

    /// Which signature a letter ends with, whichever was chosen for it.
    static func found(in text: String, of accountID: String?) -> String? {
        let all = (accountID.map { set(of: $0).list.map(\.text) } ?? []) + [Prefs.signature]
        let end = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return all.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && end.hasSuffix($0) }.max { $0.count < $1.count }
    }

    /// A JMAP mailbox keeps its signature on the server too (the sender identity's text signature), so it
    /// reaches every device. The server's is taken when it has one; a server with none is given ours.
    @MainActor static func pull(_ accountID: String, store: MailStore) async {
        guard store.allAccounts.first(where: { $0.id == accountID })?.protocol == .jmap,
              let remote = try? await store.engine.serverSignature(accountId: accountID) else { return }
        let server = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        let local = own(accountID)
        if !server.isEmpty {
            if server != local { set(server, for: accountID) }
        } else if !local.isEmpty {
            _ = try? await store.engine.setServerSignature(accountId: accountID, text: local)
        }
    }

    @MainActor static func pullAll(store: MailStore) async {
        for a in store.allAccounts where a.protocol == .jmap { await pull(a.id, store: store) }
    }

    /// What goes under a letter written from this mailbox.
    static func effective(_ accountID: String?, answering: Bool = false) -> String {
        guard let id = accountID else { return Prefs.signature }
        let own = set(of: id)
        guard !own.list.isEmpty else { return Prefs.signature }
        return (own.usual(answering: answering)?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
