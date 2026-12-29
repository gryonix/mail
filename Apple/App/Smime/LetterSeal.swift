import Foundation

/// What is known of a letter that came signed or encrypted.
struct LetterSeal: Equatable, Sendable {
    enum Signature: Equatable, Sendable {
        /// From who it says, and nothing was changed on the way.
        case good(MailCertificate)
        /// The signature holds, but nobody the system knows vouches for the certificate.
        case untrusted(MailCertificate)
        /// The signature holds, but it is somebody else's than the sender.
        case another(MailCertificate)
        /// Changed after it was signed.
        case broken
        /// Made in a way the app cannot check, or that is no longer safe.
        case unchecked
    }

    enum Lock: Equatable, Sendable { case open, noCertificate, damaged }

    var signature: Signature?
    var lock: Lock?

    var isEncrypted: Bool { lock != nil }
    var certificate: MailCertificate? {
        switch signature { case .good(let c), .untrusted(let c), .another(let c): c; default: nil }
    }
}

enum Smime {
    /// Whether the letter's files say that it is signed or encrypted: any other costs nothing.
    static func isSealed(_ body: MessageBody) -> Bool {
        body.attachments.contains { a in
            let type = a.mimeType.lowercased(), name = a.filename.lowercased()
            return type.contains("pkcs7") || (type == "application/octet-stream" && name.hasSuffix(".p7m"))
        }
    }

    private struct Read: Sendable { var seal = LetterSeal(); var inside: Data?; var time: Date?; var others: [MailCertificate] = [] }

    /// Opens what is encrypted and checks what is signed. Returns the letter as it is to be shown.
    @MainActor
    static func open(_ message: MessageHeader, _ body: MessageBody, engine: MailEngine) async -> MessageBody {
        let all = Certificates.shared
        guard isSealed(body) else { return body }
        // Read already, perhaps a moment ago by another who asked for it: what was inside is with the engine.
        func known() async -> MessageBody { (try? await engine.messageBody(accountId: message.accountId, mailbox: message.mailbox, uid: message.uid)) ?? body }
        if all.seals[message.key] != nil { return await known() }
        guard let part = (try? engine.letterSeal(accountId: message.accountId, mailbox: message.mailbox, uid: message.uid)) ?? nil else { return body }
        let own = all.own, trusted = all.trusted, from = message.fromAddr, sent = Date(timeIntervalSince1970: TimeInterval(message.dateUnix))
        let changes = all.changes
        let read = await Task.detached(priority: .userInitiated) { Self.read(part, own: own, trusted: trusted, from: from, sent: sent) }.value
        // Certificates came or went meanwhile: it is looked at again.
        guard changes == all.changes else { return await open(message, body, engine: engine) }
        if all.seals[message.key] != nil { return await known() }
        // First what was inside, then the word that it is known: nobody finds one without the other.
        let inside = read.inside.map { engine.openLetter(accountId: message.accountId, mailbox: message.mailbox, uid: message.uid, inside: $0, encrypted: read.seal.isEncrypted) }
        all.seals[message.key] = read.seal
        if case .good(let c) = read.seal.signature {
            all.learn(c.canReceive ? c : read.others.first { $0.canReceive && $0.belongs(to: from) } ?? c, of: from)
        }
        return inside ?? body
    }

    /// Layer by layer: usually a signed letter inside an encrypted one.
    nonisolated private static func read(_ first: SealedPart, own: [OwnCertificate], trusted: Set<String>, from: String, sent: Date) -> Read {
        var out = Read(), next: SealedPart? = first
        for _ in 0..<4 {
            guard let part = next else { break }
            next = nil
            if part.content == nil, let kind = CMS.kind(part.cms), kind == CMS.OID.enveloped || kind == CMS.OID.authEnveloped {
                do {
                    let inside = try CMS.decrypt(part.cms, with: own.map { ($0.face.certificate, $0.key) })
                    out.seal.lock = .open
                    out.inside = inside
                    next = sealedPart(raw: inside)
                } catch CMS.Problem.notForMe { out.seal.lock = .noCertificate } catch { out.seal.lock = .damaged }
                continue
            }
            // Only the innermost signature is by who wrote the letter; one around it is a gateway's.
            do {
                let s = try CMS.verify(part.cms, content: part.content)
                let face = MailCertificate(s.signer), date = min(s.time ?? sent, .now)
                if !face.belongs(to: from) { out.seal.signature = .another(face) }
                else if trusted.contains(face.id) || Certificates.isVouched(s.signer, chain: s.chain, at: date) { out.seal.signature = .good(face) }
                else { out.seal.signature = .untrusted(face) }
                out.others = s.chain.map(MailCertificate.init)
                if part.content == nil, let inside = s.content { out.inside = inside }
                if let inside = part.content ?? s.content { next = sealedPart(raw: inside) }
            } catch CMS.Problem.wrongKey { out.seal.signature = .broken } catch {
                out.seal.signature = .unchecked
                if part.content == nil, let inside = CMS.content(part.cms) { out.inside = inside }
            }
        }
        return out
    }

    // MARK: Sending

    enum SendProblem: LocalizedError {
        case noOwn(String), nobody([String]), hiddenCopy, failed

        var errorDescription: String? {
            switch self {
            case .noOwn(let a): String(localized: "Для адреса \(a) нет действующего сертификата.")
            case .nobody(let list):
                { let who = list.joined(separator: ", "); return String(localized: "Нет сертификата, чтобы зашифровать письмо для: \(who)") }()
            case .hiddenCopy: String(localized: "Зашифрованное письмо не может уйти со скрытой копией: остальные увидели бы, что оно зашифровано и для неё.")
            case .failed: String(localized: "Письмо не удалось подписать или зашифровать, оно не отправлено.")
            }
        }
    }

    /// Who among the readers cannot be written to encrypted.
    @MainActor
    static func missing(_ addresses: [String]) -> [String] { addresses.filter { Certificates.shared.certificate(of: $0) == nil } }

    /// The letter with its signature and encryption, ready for the server. One that asks for neither comes back as it was.
    @MainActor
    static func sealed(_ message: OutgoingMessage, account id: String, engine: MailEngine, draft: Bool = false) async throws -> OutgoingMessage {
        var out = message
        out.sealed = nil
        // A draft is only for oneself, and nobody has signed it yet.
        if draft { out.sign = false }
        guard out.sign || out.encrypt else { return out }
        let all = Certificates.shared
        guard let account = MailStore.shared.allAccounts.first(where: { $0.id == id }) else { throw SendProblem.failed }
        let me = message.from.isEmpty ? account.email : message.from
        guard let mine = all.mine(for: me) ?? (draft ? all.own.first { $0.face.isValid() && $0.face.canReceive } : nil) else { throw SendProblem.noOwn(me) }
        var readers: [MailCertificate] = []
        if out.encrypt {
            if !draft {
                let ownAddresses = Set(([account.email, me] + account.aliases.map(\.email)).map { $0.lowercased() })
                guard message.bcc.allSatisfy({ ownAddresses.contains($0.lowercased()) }) else { throw SendProblem.hiddenCopy }
                let to = message.to + message.cc, nobody = missing(to)
                guard nobody.isEmpty else { throw SendProblem.nobody(nobody) }
                readers = to.compactMap(all.certificate(of:))
            }
            // The sender reads it too: in Sent, and in the answers.
            readers.append(mine.face.canReceive ? mine.face : all.certificate(of: me) ?? mine.face)
            var seen: Set<String> = []
            readers = readers.filter { seen.insert($0.id).inserted }
        }
        let sign = out.sign, encrypt = out.encrypt, open = try engine.partToSeal(accountId: id, message: out)
        out.sealed = try await Task.detached(priority: .userInitiated) { [readers] in
            var part = open
            if sign { part = signedPart(part: part, signature: try CMS.sign(part, by: mine.face.certificate, key: mine.key, chain: mine.chain)) }
            if encrypt { part = encryptedPart(cms: try CMS.encrypt(part, for: readers.map(\.certificate))) }
            return part
        }.value
        return out
    }
}
