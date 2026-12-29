import Foundation

/// Letters handed over for sending, kept on the disk until the server has taken them. A letter waiting
/// out "Undo Send" used to live in memory only: the app closed in those seconds, and it was gone without
/// a word.
enum Outbox {
    struct Letter: Codable {
        struct File: Codable { let name, type: String; let data: Data }

        var id = UUID()
        let accountID: String
        var date = Date.now
        /// The server was being spoken to: whether it took the letter is not known until it says so.
        var sending = false
        /// The server refused it or was not there.
        var failed = false
        let to, cc, bcc: [String]
        let subject, text, inReplyTo, references, quotePlain, quotedHtml, linkCardsHtml, from: String
        let files: [File]
        /// Nil in letters kept by an older version.
        var fromOnce: Bool?
        var fromName: String?
        var sign: Bool?
        var encrypt: Bool?
        /// "Send Later": when it is to go out. Nil for a letter sent now.
        var later: Date?
        /// The mail server holds it and sends it itself; this is what takes it back.
        var ticket: String?
        /// "Wait for an Answer", and the name the answers will go by.
        var wait: AnswerWait?
        var messageID: String?

        init(_ m: OutgoingMessage, accountID: String, wait: AnswerWait? = nil) {
            self.wait = wait
            messageID = !m.messageId.isEmpty ? m.messageId : wait == nil ? nil : newMessageId(email: m.from.isEmpty ? "wait@localhost" : m.from)
            self.accountID = accountID
            (to, cc, bcc, subject, text) = (m.to, m.cc, m.bcc, m.subject, m.bodyText)
            (inReplyTo, references, quotePlain) = (m.inReplyTo, m.references, m.quotePlain)
            (quotedHtml, linkCardsHtml, from) = (m.quotedHtml, m.linkCardsHtml, m.from)
            (fromOnce, fromName) = (m.fromOnce, m.fromName)
            (sign, encrypt) = (m.sign, m.encrypt)
            files = m.attachments.map { File(name: $0.filename, type: $0.mimeType, data: $0.data) }
        }

        var message: OutgoingMessage {
            OutgoingMessage(to: to, cc: cc, bcc: bcc, subject: subject, bodyText: text,
                            attachments: files.map { OutgoingAttachment(filename: $0.name, mimeType: $0.type, data: $0.data) },
                            inReplyTo: inReplyTo, references: references, quotePlain: quotePlain,
                            quotedHtml: quotedHtml, linkCardsHtml: linkCardsHtml, from: from,
                            fromOnce: fromOnce ?? false, fromName: fromName ?? "", messageId: messageID ?? "",
                            sign: sign ?? false, encrypt: encrypt ?? false)
        }
    }

    private static let folder = SharedEngine.folder.appending(path: "outbox")
    private static func file(_ id: UUID) -> URL { folder.appending(path: "\(id.uuidString).plist") }

    /// Written before anything else happens to the letter.
    static func keep(_ letter: Letter) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let coder = PropertyListEncoder()
            coder.outputFormat = .binary
            var how: Data.WritingOptions = .atomic
            #if os(iOS)
            how.insert(.completeFileProtectionUntilFirstUserAuthentication)
            #endif
            try coder.encode(letter).write(to: file(letter.id), options: how)
        } catch { DebugLog.write("outbox: not kept, \(error.localizedDescription)") }
    }

    static func drop(_ id: UUID?) {
        if let id { try? FileManager.default.removeItem(at: file(id)) }
    }

    /// What an earlier run of the app left behind, oldest first.
    static func left() -> [Letter] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { try? PropertyListDecoder().decode(Letter.self, from: Data(contentsOf: $0)) }.sorted { $0.date < $1.date }
    }
}
