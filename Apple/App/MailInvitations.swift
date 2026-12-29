import Foundation
import UserNotifications

/// Invitations that come by mail (an `.ics` with `METHOD:REQUEST`): as soon as
/// the letter is fetched they go into the calendar, not answered yet, so the
/// calendar's Invitations and its days show them, and the notification of the
/// letter becomes one for the invitation, with Accept / Maybe / Decline on it,
/// as the system calendar's has. A cancellation marks the kept event cancelled.
enum MailInvitations {
    /// The kind of notification that carries the three answers.
    static let category = "gm-invitation"
    /// "2": until 2026-12-22 a letter was marked before it was read, so one that failed was never looked at again.
    private static let doneKey = "mailInvitationsSeen2"

    /// Letters already looked at for an invitation, so a letter is read once;
    /// oldest first, the oldest forgotten past 800.
    private static var done: [String] {
        get { UserDefaults.standard.stringArray(forKey: doneKey) ?? [] }
        set { UserDefaults.standard.set(Array(newValue.suffix(800)), forKey: doneKey) }
    }

    static func key(_ h: MessageHeader) -> String { "\(h.accountId)|\(h.mailbox)|\(h.uid)" }

    /// The answers on the notification. Registered once at launch.
    static func registerCategory() {
        let accept = UNNotificationAction(identifier: "accept", title: String(localized: "Принять"))
        let maybe = UNNotificationAction(identifier: "maybe", title: String(localized: "Возможно"))
        let decline = UNNotificationAction(identifier: "decline", title: String(localized: "Отклонить"), options: [.destructive])
        let c = UNNotificationCategory(identifier: category, actions: [accept, maybe, decline], intentIdentifiers: [])
        let center = UNUserNotificationCenter.current()
        center.getNotificationCategories { have in
            center.setNotificationCategories(have.filter { $0.identifier != category }.union([c]).union(LetterNotices.categories).union(BirthdayNotice.categories))
        }
    }

    /// The calendar files a letter carries, and whether all of them could be read.
    @MainActor
    static func files(of message: MessageHeader, body: MessageBody, store: MailStore) async -> (files: [Data], whole: Bool) {
        var out: [Data] = []
        var whole = true
        for item in body.attachments where item.mimeType.lowercased().contains("calendar")
            || item.mimeType.lowercased().contains("ics") || item.filename.lowercased().hasSuffix(".ics") {
            guard item.size < 512_000 else { continue }
            guard let url = await store.attachmentFile(for: message, item), let data = try? Data(contentsOf: url) else {
                DebugLog.write("invitation file not read")
                whole = false
                continue
            }
            out.append(data)
        }
        return (out, whole)
    }

    /// Looks at new letters for invitations, keeps them in the calendar and says so.
    /// `notify`: the app is not in front, so a notification is worth it.
    @MainActor
    static func take(_ headers: [MessageHeader], store: MailStore, notify: Bool) async {
        var seen = done
        let me = CalendarStore.myAddresses
        for h in headers.prefix(25) where !seen.contains(key(h)) {
            // A letter that could not be read now is tried again next time.
            guard let body = try? await store.engine.messageBody(accountId: h.accountId, mailbox: h.mailbox, uid: h.uid) else { continue }
            let (found, whole) = await files(of: h, body: body, store: store)
            if whole { seen.append(key(h)) }
            for data in found {
                for e in MailEvents.parseICS(data).prefix(1) {
                    guard let kept = await keep(e, me: me, account: h.accountId) else { continue }
                    if notify { post(kept, invitation: e, letter: h) }
                }
            }
        }
        done = seen
        await CalendarStore.shared.countInvitations()
    }

    /// Letters that came while the app was open (IDLE, a pull) never pass the
    /// background fetch: the newest of every inbox are looked at here, read or not (one read on another
    /// device or before this ran is still an invitation), those with a file only. Over IMAP a letter just
    /// brought is a header alone, and nobody knows yet whether it has one: such a letter of the last days
    /// is read here.
    @MainActor
    static func scanRecent(store: MailStore, notify: Bool = false) async {
        let lately = Int64(Date().addingTimeInterval(-2 * 86_400).timeIntervalSince1970)
        let since = Int64(Date().addingTimeInterval(-14 * 86_400).timeIntervalSince1970)
        var fresh: [MessageHeader] = []
        let looked = Set(done)
        for account in store.allAccounts where account.useMail {
            guard let inbox = try? store.engine.mailboxForRole(accountId: account.id, role: .inbox),
                  let list = try? store.engine.cachedMessages(accountId: account.id, mailbox: inbox,
                                                              limit: 60, offset: 0, sort: .dateNewest) else { continue }
            fresh += list.filter { ($0.hasAttachments && $0.dateUnix >= since || $0.preview.isEmpty && $0.dateUnix >= lately) && !looked.contains(key($0)) }
        }
        guard !fresh.isEmpty else { return }
        await take(fresh, store: store, notify: notify)
    }

    /// Puts an invitation or its cancellation into the calendar; nil when it is
    /// not for the person, is over, or could not be kept. `account`: the mailbox the letter came to.
    /// `asked`: the person pressed an answer, so it is wanted even if it was deleted before.
    @MainActor
    static func keep(_ e: DetectedEvent, me: Set<String>, account: String, asked: Bool = false) async -> CalEvent? {
        guard e.source == .invitation, !e.isPast, !e.ics.isEmpty, !e.uid.isEmpty else {
            DebugLog.write("invitation not kept: source=\(e.source) past=\(e.isPast) ics=\(e.ics.count) uid=\(e.uid.isEmpty ? "none" : "ok")")
            return nil
        }
        let model = CalendarStore.shared
        let held = await model.invitations().first { $0.remote?.uid == e.uid }
        if e.method == "CANCEL" || e.cancelled {
            // Only an event already kept is marked: a cancellation of nothing adds nothing.
            guard let held else { return nil }
            return await model.importInvitation(e.ics, into: held.calendarID)
        }
        guard e.asks(me) else {
            DebugLog.write("invitation not kept: it does not ask me (method \(e.method), \(e.attendees.count) asked)")
            return nil
        }
        if let held {
            // Microsoft keeps its own up to date by itself.
            if CalendarStore.isExchange(held) { return held }
            return await model.importInvitation(e.ics, into: held.calendarID) ?? held
        }
        // Deleted or declined by the person before: the letter does not bring it back by itself.
        if !asked, PendingDeletes.shared.dropped(uid: e.uid) { return nil }
        for id in model.invitationCalendars(account: account) {
            guard let to = CalendarStore.parts(of: id) else { continue }
            if CalendarStore.isExchange(account: to.account, calendar: to.calendar) {
                guard to.account == account else { continue }   // another Microsoft mailbox was not asked
                if let e = await model.exchangeInvitation(account: account, uid: e.uid, title: e.title, start: e.start) {
                    DebugLog.write("invitation found")
                    return e
                }
            } else if let e = await model.importInvitation(e.ics, into: id) {
                return e
            }
        }
        return nil
    }

    /// The letter's notification is replaced by the invitation's.
    private static func post(_ event: CalEvent, invitation e: DetectedEvent, letter h: MessageHeader) {
        let content = UNMutableNotificationContent()
        let from = e.organizer.isEmpty ? (h.fromName.isEmpty ? h.fromAddr : h.fromName) : e.organizer
        if e.method == "CANCEL" || e.cancelled {
            content.title = String(localized: "Событие отменено")
            content.subtitle = e.title
            content.body = from
        } else {
            content.title = String(localized: "Приглашение: \(e.title)")
            content.subtitle = when(e)
            content.body = e.location.isEmpty ? from : "\(from) · \(e.location)"
            content.categoryIdentifier = category
        }
        content.sound = .default
        content.threadIdentifier = "invitations"
        content.userInfo = ["account": h.accountId, "mailbox": h.mailbox, "uid": Int(h.uid), "inviteUID": e.uid]
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "mail-\(h.accountId)-\(h.mailbox)-\(h.uid)", content: content, trigger: nil))
    }

    static func when(_ e: DetectedEvent) -> String {
        if e.allDay { return e.start.formatted(.dateTime.weekday(.wide).day().month(.wide)) }
        return e.start.formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute())
            + "–" + e.end.formatted(.dateTime.hour().minute())
    }

    /// An answer pressed on the notification.
    @MainActor
    static func answer(_ action: String, inviteUID: String) async {
        let reply: CalEvent.Reply = switch action {
        case "accept": .accepted
        case "maybe": .tentative
        case "decline": .declined
        default: .none
        }
        guard reply != .none else { return }
        // Woken by the button alone: without the accounts read there are no invitations, and the answer was lost.
        await ReminderNotifier.wake()
        guard let event = await CalendarStore.shared.invitations().first(where: { $0.remote?.uid == inviteUID }) else {
            DebugLog.write("invitation answer: nothing found for it")
            return
        }
        let outcome = await CalendarStore.shared.respond(event, reply)
        guard let problem = outcome.problem else { return }
        // Nobody sees the app now: it is said where the answer was pressed, with the buttons once more if it was not kept.
        let content = UNMutableNotificationContent()
        content.title = event.title
        content.body = problem
        content.sound = .default
        content.threadIdentifier = "invitations"
        if !outcome.saved { content.categoryIdentifier = category }
        content.userInfo = ["inviteUID": inviteUID]
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "gm-answer-" + inviteUID, content: content, trigger: nil))
    }
}
