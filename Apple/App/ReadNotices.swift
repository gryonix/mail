import Foundation
import UserNotifications

/// Takes the notice of a letter off Notification Center once the letter is read, wherever that was, or is no
/// longer in its folder. A push has a name of its own that the app does not know, so each
/// notice is asked which letter it is about.
@MainActor
enum ReadNotices {
    /// What a notice says about its letter. Without a UID it only says that something came.
    struct Shown: Sendable {
        var id: String
        var date: Date
        var account: String
        var mailbox = ""
        var uid: UInt32?
        var mid = ""
        var subject: String?
        var sender = ""
    }

    /// When a folder was last asked about ("account|folder"): only then does a letter that is not there mean
    /// that it is gone, and not that it is still to be fetched.
    private static var asked: [String: Date] = [:]
    private static var waiting: Task<Void, Never>?

    static func asked(_ account: String, _ mailbox: String, at start: Date) { asked["\(account)|\(mailbox)"] = start }

    /// A moment later, once for all that is read together.
    static func sweepSoon(_ store: MailStore) {
        waiting?.cancel()
        waiting = Task {
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled { await sweep(store) }
        }
    }

    static func sweep(_ store: MailStore) async {
        let center = UNUserNotificationCenter.current()
        let shown: [Shown] = await withCheckedContinuation { done in
            center.getDeliveredNotifications { list in
                done.resume(returning: list.compactMap { read($0.request, date: $0.date) })
            }
        }
        // The quiet one that is to follow a letter's island.
        let planned: [Shown] = await withCheckedContinuation { done in
            center.getPendingNotificationRequests { list in done.resume(returning: list.compactMap { read($0, date: .now) }) }
        }
        let over = shown.filter { isOver($0, store) }.map(\.id), off = planned.filter { isOver($0, store) }.map(\.id)
        if !over.isEmpty { center.removeDeliveredNotifications(withIdentifiers: over) }
        if !off.isEmpty { center.removePendingNotificationRequests(withIdentifiers: off) }
    }

    /// Only the notices of new mail. "Remind me", a ticket or an invitation is about a letter too, and stays.
    nonisolated static func read(_ r: UNNotificationRequest, date: Date) -> Shown? {
        guard r.trigger is UNPushNotificationTrigger || r.identifier.hasPrefix("mail-") || r.identifier.hasPrefix("gm-late-mail-") else { return nil }
        let info = r.content.userInfo
        guard let account = (info["account"] ?? info["acct"]) as? String else { return nil }
        return Shown(id: r.identifier, date: date, account: account, mailbox: info["mailbox"] as? String ?? "",
                     uid: (info["uid"] as? NSNumber)?.uint32Value, mid: bare(info["mid"] as? String ?? ""),
                     subject: info["subj"] as? String, sender: info["from"] as? String ?? "")
    }

    private static func isOver(_ n: Shown, _ store: MailStore) -> Bool {
        let box = store.knownMailbox(n.mailbox.isEmpty ? "INBOX" : n.mailbox, of: n.account)
        let since = asked["\(n.account)|\(box)"]
        guard let uid = n.uid else {
            // "Three new letters": over when nothing is unread any more.
            guard let since, since > n.date, let left = try? store.engine.inboxUnread(accountId: n.account) else { return false }
            return left == 0
        }
        guard let letters = try? store.engine.cachedMessages(accountId: n.account, mailbox: box, limit: 500, offset: 0, sort: .dateNewest) else { return false }
        let numbered = (try? store.engine.cachedMessage(accountId: n.account, mailbox: box, uid: uid)) ?? nil
        return isOver(n, letters: letters, numbered: numbered, asked: since)
    }

    /// Careful on purpose: a notice left standing is better than one taken away from a letter nobody read.
    static func isOver(_ n: Shown, letters: [MessageHeader], numbered: MessageHeader?, asked: Date?) -> Bool {
        let gone = asked.map { $0 > n.date } ?? false
        if !n.mid.isEmpty {
            if let hit = letters.first(where: { bare($0.messageId) == n.mid }) { return hit.seen }
            return gone
        }
        guard let subject = n.subject else { return numbered?.seen ?? gone }   // the app's own: its number is right
        // The relay clips long subjects and names.
        func same(_ whole: String, _ said: String) -> Bool {
            whole == said || said.unicodeScalars.count >= 100 && whole.unicodeScalars.starts(with: said.unicodeScalars)
        }
        if let numbered, same(numbered.subject, subject) { return numbered.seen }
        // Another numbering (JMAP, Exchange). Of several alike, all must be read.
        let alike = letters.filter { same($0.subject, subject) && (n.sender.isEmpty || same($0.fromName, n.sender) || same($0.fromAddr, n.sender)) }
        return alike.isEmpty ? gone : gone && alike.allSatisfy(\.seen)
    }

    nonisolated private static func bare(_ id: String) -> String { id.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")) }
}

extension MailStore {
    /// Asks the server about a folder, and then takes off the notices of what was read or removed elsewhere.
    func syncFolder(_ account: String, _ mailbox: String) async throws {
        let start = Date.now
        _ = try await engine.syncMessages(accountId: account, mailbox: mailbox, window: 200)
        ReadNotices.asked(account, mailbox, at: start)
        ReadNotices.sweepSoon(self)
    }
}

#if DEBUG
/// Real notices in Notification Center and what is left of them (`testNoticesOfReadLettersGo`). The rules by
/// themselves first; a push cannot be made here, so the notices are the app's own.
@MainActor
enum ReadNoticesCheck {
    /// Shown in Notification Center although the app is open.
    nonisolated static let title = "Read check"

    static func run(_ store: MailStore) async -> String {
        var wrong: [String] = []
        func check(_ what: String, _ ok: Bool) { if !ok { wrong.append(what) } }
        guard let account = store.accounts.first?.id else { return "no mailbox" }
        let box = store.knownMailbox("INBOX", of: account), now = Date.now
        try? await store.syncFolder(account, box)
        func letters() -> [MessageHeader] { (try? store.engine.cachedMessages(accountId: account, mailbox: box, limit: 50, offset: 0, sort: .dateNewest)) ?? [] }
        guard let first = letters().first(where: { !$0.seen }) else { return "no unread letter" }
        var seen = first; seen.seen = true

        // What a push says: another number, the Message-ID and the subject.
        var n = ReadNotices.Shown(id: "x", date: now, account: account, mailbox: box, uid: 999_999, mid: first.messageId.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")), subject: first.subject, sender: first.fromName)
        let before = now.addingTimeInterval(-60), after = now.addingTimeInterval(60)
        check("unread by Message-ID", !ReadNotices.isOver(n, letters: [first], numbered: nil, asked: after))
        check("read by Message-ID", ReadNotices.isOver(n, letters: [seen], numbered: nil, asked: nil))
        check("another letter has its number", !ReadNotices.isOver(n, letters: [first], numbered: seen, asked: after))
        check("not fetched yet", !ReadNotices.isOver(n, letters: [], numbered: nil, asked: before))
        check("gone", ReadNotices.isOver(n, letters: [], numbered: nil, asked: after))
        n.mid = ""
        check("alike, one unread", !ReadNotices.isOver(n, letters: [seen, first], numbered: nil, asked: after))
        check("alike, an older one read, the new one not fetched", !ReadNotices.isOver(n, letters: [seen], numbered: nil, asked: before))
        check("alike, all read", ReadNotices.isOver(n, letters: [seen, seen], numbered: nil, asked: after))

        // And the real thing.
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .authorized else { return (wrong + ["notices are not allowed here"]).joined(separator: "\n") }
        let name = "mail-\(account)-\(box)-\(first.uid)", other = "remind-readcheck"
        for id in [name, other] {
            let c = UNMutableNotificationContent()
            c.title = title
            c.userInfo = ["account": account, "mailbox": box, "uid": Int(first.uid)]
            try? await center.add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
        }
        func left() async -> Set<String> {
            await withCheckedContinuation { done in center.getDeliveredNotifications { l in done.resume(returning: Set(l.map(\.request.identifier))) } }
        }
        for _ in 0..<30 where await !left().isSuperset(of: [name, other]) { try? await Task.sleep(for: .milliseconds(100)) }
        check("both are shown", await left().isSuperset(of: [name, other]))
        // A real push about the same letter, when whoever runs this sends one (`simctl push`).
        func pushed() async -> Bool {
            await withCheckedContinuation { done in
                center.getDeliveredNotifications { l in done.resume(returning: l.contains { $0.request.trigger is UNPushNotificationTrigger && $0.request.content.title == title }) }
            }
        }
        let payload: [String: Any] = ["aps": ["alert": ["title": title, "body": "A push"]], "account": account, "mailbox": box, "uid": 999_999, "mid": first.messageId, "subj": first.subject]
        if let path = ProcessInfo.processInfo.environment["GM_UITEST_READ"], let data = try? JSONSerialization.data(withJSONObject: payload) {
            try? data.write(to: URL(fileURLWithPath: path + ".apns"), options: .atomic)
        }
        for _ in 0..<50 where await !pushed() { try? await Task.sleep(for: .milliseconds(100)) }
        let push = await pushed()
        await ReadNotices.sweep(store)
        try? await Task.sleep(for: .seconds(1))
        if push { check("unread: the push stays", await pushed()) }
        check("unread: stays", await left().contains(name))
        await store.markRead(first)
        for _ in 0..<30 where await left().contains(name) { try? await Task.sleep(for: .milliseconds(100)) }
        check("read: goes", await !left().contains(name))
        if push { check("read: the push goes", await !pushed()) }
        check("a reminder of the letter stays", await left().contains(other))
        center.removeDeliveredNotifications(withIdentifiers: [name, other])
        return wrong.isEmpty ? push ? "OK, with a push" : "OK" : wrong.joined(separator: "\n")
    }
}
#endif
