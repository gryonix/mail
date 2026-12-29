import CloudKit
import CryptoKit
import UserNotifications

/// Turns the relay's sealed push into the notification the person asked for.
/// The alert that arrives says only "new mail"; if anything here fails, that is
/// what gets shown — a plain notice is better than none.
final class NotificationService: UNNotificationServiceExtension {
    private var handler: ((UNNotificationContent) -> Void)?
    private var content: UNMutableNotificationContent?
    /// What the relay said of the sender: a VIP, a newsletter, or neither.
    private enum Wish { case usual, rings, silent }
    private var wish = Wish.usual

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        handler = contentHandler
        let content = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        self.content = content

        let info = request.content.userInfo
        if let account = info["acct"] as? String,
           let sealed = info["gm"] as? String,
           let key = PushKeyStore.load(account: account),
           let notice = PushNotice.open(sealed: sealed, account: account, key: key) {
            fill(content, from: notice, account: account)
            wish = notice.vip == true ? .rings : notice.quiet == true ? .silent : .usual
            if let count = IconBadge.arrived(notice.n, account: account, mid: notice.mid) { content.badge = NSNumber(value: count) }
        }
        // The bell only says that something came: what, this device asks the mailbox itself.
        if let account = info["acct"] as? String, info["bell"] != nil {
            let ref = info["ref"] as? String
            Task { [self] in
                await look(account, ref: ref)
                finish()
            }
            return
        }
        // From the person's own Mac, through their iCloud.
        if info["ck"] != nil { hear(info) }
        finish()
    }

    private func look(_ account: String, ref: String?) async {
        guard let content, var box = BellBox.load(account) else { return }
        let notice: PushNotice?
        do { notice = try await BellLook.notice(&box, ref: ref) } catch { return }
        await BellLook.renew(&box)
        // The app may have changed the choice meanwhile; only what was learned here is written.
        if var now = BellBox.load(account), now.bell == box.bell {
            (now.access, now.accessUntil, now.refresh, now.told, now.until) = (box.access, box.accessUntil, box.refresh, box.told, box.until)
            now.save(account)
        }
        // Read or told of already: no sound for nothing.
        guard let notice else { wish = .silent; return }
        fill(content, from: notice, account: account)
        wish = notice.vip == true ? .rings : notice.quiet == true ? .silent : .usual
        if let mid = notice.mid, !mid.isEmpty, !NoticeSeen.first(NoticeSeen.marks(mid, account, nil)) { wish = .silent }
        if let count = IconBadge.arrived(notice.n, account: account, mid: notice.mid) { content.badge = NSNumber(value: count) }
    }

    private func hear(_ info: [AnyHashable: Any]) {
        guard let content, let fields = (CKNotification(fromRemoteNotificationDictionary: info) as? CKQueryNotification)?.recordFields,
              let book = MacBook.load(),
              let word = MacWord(fields.compactMapValues { $0 as? String }, SymmetricKey(data: book.key)) else { return }
        // Another device of this person asked for this mailbox, not this one.
        guard let box = book.box(word) else { wish = .silent; return }
        let notice = book.notice(word, box)
        content.threadIdentifier = box.id
        var said = content.userInfo
        said["acct"] = box.id
        content.userInfo = said
        fill(content, from: notice, account: box.id)
        wish = word.vip ? .rings : word.quiet ? .silent : .usual
        if !NoticeSeen.first([NoticeSeen.mark(word)]) { wish = .silent } else if let count = IconBadge.arrived(1, account: box.id, mid: nil) {
            content.badge = NSNumber(value: count)
        }
    }

    private func finish() {
        guard let content, let handler else { return }
        self.handler = nil
        let info = content.userInfo
        // The sound the person chose for this mailbox (the relay only says "default").
        if let account = info["acct"] as? String {
            content.sound = MailSounds.sound(for: account).notificationSound
            content.filterCriteria = NoticeOwner.mailbox(account)
        }
        switch wish {
        // Somebody who matters is heard even in a mailbox set to be silent.
        case .rings: content.sound = content.sound ?? .default
        case .silent: content.sound = nil; content.interruptionLevel = .passive
        case .usual: break
        }
        // Its island was here already: no second ring and no banner, only the line in Notification Center.
        if let account = info["acct"] as? String,
           IslandSeen.has(acct: account, mailbox: content.userInfo["mailbox"] as? String, uid: (content.userInfo["uid"] as? NSNumber)?.intValue) {
            content.sound = nil
            content.interruptionLevel = .passive
        }
        handler(content)
    }

    override func serviceExtensionTimeWillExpire() {
        guard let handler, let content else { return }
        self.handler = nil
        handler(content)
    }

    private func fill(_ content: UNMutableNotificationContent, from n: PushNotice, account: String) {
        var info = content.userInfo
        info["account"] = account
        switch n.k {
        case "sender", "full":
            content.title = n.from ?? ""
            if n.k == "full" {
                content.subtitle = n.subj ?? ""
                content.body = n.body ?? ""
            } else {
                content.body = n.subj ?? ""
            }
            if let mailbox = n.mailbox, let uid = n.uid {
                info["mailbox"] = mailbox
                info["uid"] = uid
            }
            // What finds the letter when the app's numbers are not the server's.
            if let mid = n.mid, !mid.isEmpty { info["mid"] = mid }
            if let subj = n.subj { info["subj"] = subj }
            if let from = n.from { info["from"] = from }
        default:
            // "fact" and "summary": which mailbox, and how many.
            content.title = n.acct
            content.subtitle = ""
            content.body = n.n > 1 ? String(localized: "Новых писем: \(n.n)") : String(localized: "Новая почта")
        }
        content.userInfo = info
        if let account = (info["account"] ?? info["acct"]) as? String, let uid = (info["uid"] as? NSNumber)?.intValue {
            let late = [PushLate.id(account: account, uid: uid)]
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: late)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: late)
        }
    }
}
