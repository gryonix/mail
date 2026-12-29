#if DEBUG
import Foundation

/// Developer check (`-gmExchange <n>`): two test mailboxes, anna@ and bernd@example.test, write to each
/// other through the app's own way: a letter, then n answers in turn. After each, the letter must be in
/// the other's inbox, its copy in the writer's Sent, and both in one conversation. Only for these two.
extension MailStore {
    /// `-gmReplyTo <subject>`: opens bernd's answer to that letter.
    func replyToTest(_ subject: String) async {
        guard let bernd = accounts.first(where: { $0.email == "bernd@example.test" }) else { return }
        _ = try? await engine.syncMessages(accountId: bernd.id, mailbox: "INBOX", window: 200)
        let all = (try? engine.cachedMessages(accountId: bernd.id, mailbox: "INBOX", limit: 200, offset: 0, sort: .dateNewest)) ?? []
        guard let letter = all.first(where: { $0.subject == subject }) else { return DebugLog.write("exchange: no \(subject)") }
        await compose(.reply, to: letter)
    }

    /// `-gmSendOne <subjects, comma between>`: anna writes one letter for each to bernd, half a second apart.
    func sendOneTest(_ subjects: [String]) async {
        guard let anna = accounts.first(where: { $0.email == "anna@example.test" }) else { return }
        for subject in subjects {
            composeAccountID = anna.id
            let ok = await send(OutgoingMessage(to: ["bernd@example.test"], cc: [], bcc: [], subject: subject, bodyText: "Text", attachments: [],
                                                inReplyTo: "", references: "", quotePlain: "", quotedHtml: "", linkCardsHtml: ""))
            DebugLog.write("exchange: handed over \(subject) accepted=\(ok) outbox=\(Outbox.left().count)")
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    func exchangeTest(_ count: Int) async {
        func log(_ s: String) { DebugLog.write("exchange: " + s) }
        guard let anna = accounts.first(where: { $0.email == "anna@example.test" }),
              let bernd = accounts.first(where: { $0.email == "bernd@example.test" }) else { return log("no test mailboxes") }
        let subject = "Exchange \(Int(Date.now.timeIntervalSince1970))"
        func inbox(_ a: AccountConfig) async -> [MessageHeader] {
            _ = try? await engine.syncMessages(accountId: a.id, mailbox: "INBOX", window: 200)
            return ((try? engine.cachedMessages(accountId: a.id, mailbox: "INBOX", limit: 200, offset: 0, sort: .dateNewest)) ?? []).filter { $0.subject.contains(subject) }
        }
        func sent(_ a: AccountConfig) async -> (String, Int) {
            guard let box = ((try? await engine.syncMailboxes(accountId: a.id)) ?? []).first(where: { $0.role == .sent }) else { return ("none", 0) }
            _ = try? await engine.syncMessages(accountId: a.id, mailbox: box.name, window: 200)
            return (box.name, ((try? engine.cachedMessages(accountId: a.id, mailbox: box.name, limit: 200, offset: 0, sort: .dateNewest)) ?? []).filter { $0.subject.contains(subject) }.count)
        }
        var failures = 0
        for i in 0...count {
            let (me, other) = i % 2 == 0 ? (anna, bernd) : (bernd, anna)
            var message: OutgoingMessage
            if i == 0 {
                composeAccountID = me.id
                message = OutgoingMessage(to: [other.email], cc: [], bcc: [], subject: subject, bodyText: "Letter 0, \u{00FC}\u{00DF} Привет", attachments: [],
                                          inReplyTo: "", references: "", quotePlain: "", quotedHtml: "", linkCardsHtml: "")
            } else {
                guard let last = await inbox(me).first else { failures += 1; log("\(i): nothing to answer"); break }
                await compose(.reply, to: last)
                guard let draft = composing?.message else { failures += 1; log("\(i): no draft"); break }
                composing = nil
                message = draft
                message.bodyText = "Answer \(i)" + draft.bodyText
            }
            let before = await inbox(other).count
            let ok = await send(message)
            var arrived = false
            for _ in 0..<60 where !arrived {
                arrived = await inbox(other).count > before
                if !arrived { try? await Task.sleep(for: .milliseconds(500)) }
            }
            try? await Task.sleep(for: .milliseconds(500))
            let (box, copies) = await sent(me)
            let threads = (try? engine.cachedThreadsComplete(accountId: me.id, mailbox: "INBOX", limit: 50, offset: 0, sort: .dateNewest)) ?? []
            let together = threads.first { $0.subject.contains(subject) }?.count ?? 0
            let good = ok && arrived && copies == i / 2 + 1 && (i == 0 || Int(together) == i + 1)
            if !good { failures += 1 }
            log("\(i) \(me.email.prefix(5)): \(good ? "ok" : "BAD") accepted=\(ok) arrived=\(arrived) sent[\(box)]=\(copies) conversation=\(together)")
        }
        log("done, failures \(failures), left in outbox \(Outbox.left().count)")
    }
}
#endif
