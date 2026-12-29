import Foundation
import WidgetKit

/// Tells the mail widget what is new in the inboxes, whenever the app's own lists change.
@MainActor
enum MailWidgetShare {
    private static var waiting = false

    /// Soon, and once for however many changes come together.
    static func changed(_ store: MailStore) {
        guard !waiting else { return }
        waiting = true
        Task {
            try? await Task.sleep(for: .seconds(1))
            waiting = false
            await tell(store)
        }
    }

    static func tell(_ store: MailStore) async {
        #if DEBUG
        if UITest.server != nil { return }
        #endif
        // Read away from the main thread, as the lists are.
        let (engine, accounts) = (store.engine, store.shownAccounts.map(\.id)), asked = store.askedRead ? store.askedOfMe : nil
        let drawn = await Task.detached(priority: .utility) {
            var all: [MessageHeader] = [], unread = 0
            for id in accounts {
                unread += Int((try? engine.inboxUnread(accountId: id)) ?? 0)
                guard let box = (try? engine.mailboxForRole(accountId: id, role: .inbox)) ?? nil else { continue }
                all += (try? engine.cachedMessages(accountId: id, mailbox: box, limit: 8, offset: 0, sort: .dateNewest)) ?? []
            }
            func brief(_ m: MessageHeader) -> SharedInbox.Letter {
                SharedInbox.Letter(acct: m.accountId, mailbox: m.mailbox, uid: Int(m.uid),
                                   sender: String((m.fromName.isEmpty ? m.fromAddr : m.fromName).prefix(80)), subject: String(m.subject.prefix(120)),
                                   preview: String(m.preview.prefix(120)), date: Date(timeIntervalSince1970: TimeInterval(m.dateUnix)),
                                   seen: m.seen, vip: VIP.contains(m.fromAddr))
            }
            let letters = all.filter { !Blocklist.contains($0.fromAddr) }.sorted { $0.dateUnix > $1.dateUnix }.prefix(8).map(brief)
            // Not looked for yet since the app started: what is known stays.
            let waiting = asked.map { $0.prefix(6).map(brief) } ?? SharedInbox.load().waiting
            return SharedInbox(unread: unread, letters: letters, waiting: waiting).save()
        }.value
        if drawn { for kind in [SharedInbox.widgetKind, SharedInbox.dayKind] { WidgetCenter.shared.reloadTimelines(ofKind: kind) } }
    }
}
