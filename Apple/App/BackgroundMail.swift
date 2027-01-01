import Foundation
import SwiftUI
import UserNotifications
#if os(iOS)
import BackgroundTasks
import UIKit
#else
import AppKit
#endif

/// Checking for mail when the window is not on screen, and telling the person
/// about it. There is no server of ours in this path: the device asks the
/// person's own mail server, on a schedule the system allows.
///
/// What is set in the iOS Settings app (Settings.bundle) and read here:
/// * `fetchInterval` — seconds between checks ("0" turns them off),
/// * `notifyNewMail` — a notification for new mail,
/// * `badgeUnread` — the unread count on the app icon.
enum BackgroundMail {
    static let taskID = "com.skaymer.gryonixmail.refresh"

    static var interval: TimeInterval {
        let raw = UserDefaults.standard.string(forKey: "fetchInterval") ?? "900"
        return TimeInterval(raw) ?? 900
    }
    static var notifies: Bool { UserDefaults.standard.object(forKey: "notifyNewMail") as? Bool ?? true }
    static var badges: Bool { UserDefaults.standard.object(forKey: "badgeUnread") as? Bool ?? true }

    static var appIsActive: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #else
        NSApplication.shared.isActive
        #endif
    }

    // MARK: - iOS scheduling

    #if os(iOS)
    /// Must run before the app finishes launching.
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            schedule()
            let work = Task { @MainActor in
                // An island whose event is over goes away whenever the app gets to run.
                LiveEvents.endFinished()
                let ok = await MailStore.shared.fetchInBackground()
                // Reminders made or ticked off on another device: their alerts are planned here.
                // What tells of new mail runs out when nobody opens the app for a week.
                if !Task.isCancelled { await PushRelay.sync(store: MailStore.shared) }
                if !Task.isCancelled { await RemindersStore.shared.reload() }
                if !Task.isCancelled { await DayBrief.plan() }
                if !Task.isCancelled { await AccountCopies.run() }
                task.setTaskCompleted(success: ok)
            }
            task.expirationHandler = { work.cancel() }
        }
    }

    /// Ask for the next check. The system decides when — "earliest" is a floor,
    /// and a phone that is rarely opened may be checked rarely.
    static func schedule() {
        // A letter this phone has to send itself ("Send Later") asks for a wake-up at its time.
        let letter = LaterWakes.next
        guard interval > 0 || letter != nil else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskID)
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: taskID)
        let check = interval > 0 ? Date(timeIntervalSinceNow: interval) : .distantFuture
        request.earliestBeginDate = min(check, max(letter ?? .distantFuture, .now))
        try? BGTaskScheduler.shared.submit(request)
    }
    #endif

    // MARK: - Notifications

    static func requestNotificationPermissionIfNeeded(hasAccounts: Bool) {
        guard hasAccounts else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in }
        }
    }

    /// One notification per message up to three; beyond that, one summary —
    /// a burst of forty must not become forty banners.
    static func notify(_ headers: [MessageHeader]) {
        // The Mac, or the mail provider, may have told of it already.
        let book = MacBook.load()
        let headers = headers.filter { !Blocklist.contains($0.fromAddr) && ($0.messageId.isEmpty || NoticeSeen.first(NoticeSeen.marks($0.messageId, $0.accountId, book))) }
        guard notifies, !headers.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        let shown = headers.count > 3 ? [] : headers
        for h in shown {
            let content = UNMutableNotificationContent()
            content.title = h.fromName.isEmpty ? h.fromAddr : h.fromName
            content.subtitle = h.subject
            content.body = h.preview
            content.sound = MailSounds.sound(for: h.accountId).notificationSound
            if VIP.contains(h.fromAddr) {
                content.sound = content.sound ?? .default
            } else if VIP.quietNewsletters, MailCategorizer.guess(h) == .promotions {
                content.sound = nil
                content.interruptionLevel = .passive
            }
            content.threadIdentifier = h.accountId
            content.filterCriteria = NoticeOwner.mailbox(h.accountId)
            content.userInfo = ["account": h.accountId, "mailbox": h.mailbox, "uid": Int(h.uid)]
            center.add(UNNotificationRequest(
                identifier: "mail-\(h.accountId)-\(h.mailbox)-\(h.uid)", content: content, trigger: nil))
        }
        if headers.count > 3 {
            let content = UNMutableNotificationContent()
            content.title = String(localized: "Новая почта")
            content.body = String(localized: "Новых писем: \(headers.count)")
            content.sound = .default
            center.add(UNNotificationRequest(
                identifier: "mail-summary-\(Date().timeIntervalSince1970)", content: content, trigger: nil))
        }
    }

    @MainActor
    static func updateBadge(store: MailStore, fresh: [MessageHeader] = [], looked: [String] = []) {
        ReadNotices.sweepSoon(store)
        guard badges else {
            UNUserNotificationCenter.current().setBadgeCount(0)
            IconBadge.off()
            return
        }
        let total = store.shownAccounts.reduce(0) { $0 + Int((try? store.engine.inboxUnread(accountId: $1.id)) ?? 0) }
        var badge = IconBadge.load() ?? IconBadge(count: total)
        badge.count = total
        UNUserNotificationCenter.current().setBadgeCount(badge.total())
        // Every newest letter the number has in it, not only those this look brought: an open folder's own
        // sync may have been first, and the push that follows would count the letter again.
        var known = fresh.map(\.messageId)
        for account in store.accounts {
            let inbox = store.knownMailbox("INBOX", of: account.id)
            known += ((try? store.engine.cachedMessages(accountId: account.id, mailbox: inbox, limit: 10, offset: 0, sort: .dateNewest)) ?? []).map(\.messageId)
        }
        badge.add(ids: known.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")) })
        for id in looked { badge.looked[id] = .now }
        badge.save()
        #if os(iOS)
        LateNotice.recount()
        #endif
    }
}

#if os(iOS)
/// A little time to finish something after the app is left. Always given back, also when iOS says that
/// it is up: an app that keeps it is killed, and the next island then has to start it from nothing.
@MainActor
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
#endif

extension MailStore {
    /// Check every account's Inbox, notify about what is new, refresh the badge.
    /// Returns whether it got to ask everyone.
    @discardableResult
    ///
    /// Without `only`, that is every mailbox set to be fetched — a mailbox set to
    /// push is not also fetched. A silent push names the one mailbox it is for.
    /// `told`: the relay has sent the notices itself and only says that something was read elsewhere.
    /// `quiet`: the letter is on the island already, so it is only fetched and counted, not announced.
    func fetchInBackground(only: Set<String>? = nil, quiet: Bool = false, told: Bool = false) async -> Bool {
        WakeTimes.look(active: BackgroundMail.appIsActive)
        loadAccounts()
        unlockAll()
        await refreshOAuth()
        // Letters whose time has come go first: what woke the app may be exactly that.
        loadScheduled()
        await sendDue()
        var fresh: [MessageHeader] = []
        var complete = true
        var looked: [String] = []
        let asked = accounts.filter { only?.contains($0.id) ?? !isPushed($0) }
        for account in asked {
            if Task.isCancelled { complete = false; break }
            do {
                let start = Date.now
                fresh += try await engine.checkNewMail(accountId: account.id)
                ReadNotices.asked(account.id, knownMailbox("INBOX", of: account.id), at: start)
                looked.append(account.id)
            } catch {
                complete = false
            }
        }
        // The window in front already shows the new mail; a banner on top of it
        // is noise. Only when the app is not what the person is looking at.
        if !quiet, !told, !BackgroundMail.appIsActive { BackgroundMail.notify(fresh) }
        await checkAwaited()
        // An invitation among them goes into the calendar, and its notice gets the three answers.
        await MailInvitations.take(fresh, store: self, notify: !quiet && !BackgroundMail.appIsActive)
        // The open folder's own sync may have brought it first; then it is not among the fresh ones.
        await MailInvitations.scanRecent(store: self)
        BackgroundMail.updateBadge(store: self, fresh: fresh, looked: looked)
        // Not "soon" either: woken because a letter was read elsewhere, the app has only this moment.
        await ReadNotices.sweep(self)
        // Not "soon": woken for the mail, the app may be stopped again before that.
        if !fresh.isEmpty {
            await MailWidgetShare.tell(self)
            // One that moves an event is told of now and not when the app is opened next.
            if !Task.isCancelled { await readNewLetters() }
        }
        if BackgroundMail.appIsActive { reloadMessagesFromCache() }
        return complete
    }

    /// While the app is open: look again on the person's own schedule (never
    /// more often than every five minutes), in addition to IDLE on the open
    /// folder.
    func startPolling() {
        poller?.cancel()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                let wait = max(BackgroundMail.interval, 300)
                try? await Task.sleep(for: .seconds(wait))
                guard let self, !Task.isCancelled, BackgroundMail.interval > 0 else { continue }
                await self.fetchInBackground()
            }
        }
    }
}

/// Opens the message a tapped notification was about.
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = NotificationRouter()

    /// A reminder or an event alert is shown even while the app is open: the person asked to be told.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let id = notification.request.identifier
        #if DEBUG
        if notification.request.content.title == ReadNoticesCheck.title { return [.list] }
        #endif
        return id.hasPrefix("gm-reminder-") || id.hasPrefix(ReminderNotifier.snoozePrefix) || id.hasPrefix("gm-event-") || id.hasPrefix("remind-") || id.hasPrefix("gm-change-") || id.hasPrefix(MailStore.laterNotice) || id.hasPrefix(Awaited.notice) || id.hasPrefix(DayBrief.notice) || id.hasPrefix(BirthdayNotice.prefix) || [LetterNotices.ticket, LetterNotices.moved, LetterNotices.off].contains(where: id.hasPrefix) ? [.banner, .list, .sound] : []
    }

    /// Completion-handler form on purpose: the async form runs off the main
    /// actor, and a tap that opens the app cold must not touch the store from there.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let content = response.notification.request.content
        #if os(iOS)
        if Thread.isMainThread, MainActor.assumeIsolated({ Arrival.wasTaken(response) }) { return completionHandler() }
        #endif
        // A reminder's buttons: tick it off, or move it an hour or a day on, without opening the app.
        if let reminderID = content.userInfo["reminderID"] as? String {
            let action = response.actionIdentifier
            DispatchQueue.main.async {
                Task { @MainActor in
                    if action == ReminderNotifier.wheelAction {
                        SnoozeDesk.shared.open = await SnoozeDesk.shared.target(reminder: reminderID)
                    } else if action == UNNotificationDefaultActionIdentifier {
                        RemindersStore.shared.pendingOpen = reminderID
                    } else {
                        await ReminderNotifier.handle(action: action, reminderID: reminderID)
                    }
                    completionHandler()
                }
            }
            return
        }
        // An event's alert: a tap opens the event, "Snooze" the wheel.
        if let key = content.userInfo["skipKey"] as? String {
            let action = response.actionIdentifier
            DispatchQueue.main.async {
                Task { @MainActor in
                    if action == ReminderNotifier.wheelAction {
                        SnoozeDesk.shared.open = await SnoozeDesk.shared.target(event: key)
                    } else {
                        CalendarStore.shared.pendingEventID = key
                        MailStore.shared.requestedTab = "calendar"
                    }
                    completionHandler()
                }
            }
            return
        }
        // Accept / Maybe / Decline pressed on an invitation: answered without opening anything.
        if ["accept", "maybe", "decline"].contains(response.actionIdentifier),
           let uid = content.userInfo["inviteUID"] as? String {
            let action = response.actionIdentifier
            DispatchQueue.main.async {
                Task { @MainActor in
                    await MailInvitations.answer(action, inviteUID: uid)
                    completionHandler()
                }
            }
            return
        }
        // Somebody's birthday: call, write, or it is done already.
        if let id = content.userInfo["birthday"] as? String {
            let action = response.actionIdentifier, name = content.userInfo["name"] as? String ?? "", phone = content.userInfo["phone"] as? String ?? ""
            DispatchQueue.main.async {
                MainActor.assumeIsolated { BirthdayNotice.handle(action, id: id, name: name, phone: phone) }
                completionHandler()
            }
            return
        }
        // The ticket for the door, and an event that was moved or called off. A touch on the ticket's notice shows the ticket.
        let pressed = response.actionIdentifier == UNNotificationDefaultActionIdentifier && content.categoryIdentifier == LetterNotices.ticket ? LetterNotices.show : response.actionIdentifier
        if LetterNotices.actions.contains(pressed) {
            nonisolated(unsafe) let info = content.userInfo
            DispatchQueue.main.async {
                Task { @MainActor in
                    // Under the ticket, and instead of what could not be done: the letter.
                    if pressed == LetterNotices.show { Self.open(info) }
                    if await !LetterNotices.handle(pressed, info), pressed != LetterNotices.show { Self.open(info) }
                    completionHandler()
                }
            }
            return
        }
        nonisolated(unsafe) let info = Self.said(content)
        DebugLog.write("tap")
        // At once: a turn of the loop later the app has drawn itself as it was left.
        if Thread.isMainThread {
            MainActor.assumeIsolated { Self.open(info) }
            return completionHandler()
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { Self.open(info) }
            completionHandler()
        }
    }

    static func said(_ content: UNNotificationContent) -> [AnyHashable: Any] {
        var data = content.userInfo
        // What the banner showed: sender and subject, for notices sent before the
        // extension copied them into the data.
        data["shownTitle"] = content.title
        data["shownSubtitle"] = content.subtitle
        data["shownBody"] = content.body
        return data
    }

    /// What a tap does with the notification's data; on the main thread.
    @MainActor static func open(_ info: [AnyHashable: Any]) {
        if info["screen"] as? String == "day" { return DayBrief.open() }
        // A push the extension could not open still names the mailbox as "acct".
        let account = (info["account"] as? String) ?? (info["acct"] as? String)
        let mailbox = info["mailbox"] as? String
        let uid = (info["uid"] as? NSNumber).map { UInt32(truncatingIfNeeded: $0.int64Value) }
        DebugLog.write("tap: keys=\(info.keys.map { "\($0)" }.sorted()) uid=\(uid != nil)")
        guard let account else { return }
        var target = NotificationTarget(account: account, mailbox: nil, uid: nil)
        if let mailbox, let uid {
            target.mailbox = mailbox
            target.uid = uid
            target.messageID = (info["mid"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let subtitle = (info["shownSubtitle"] as? String) ?? ""
            target.subject = (info["subj"] as? String)
                ?? (subtitle.isEmpty ? info["shownBody"] as? String : subtitle)
            target.sender = (info["from"] as? String) ?? (info["shownTitle"] as? String)
        }
        MailStore.shared.route(target)
    }
}

/// Where a tapped notification should land. A message when it names one,
/// otherwise just the mailbox's Inbox.
struct NotificationTarget {
    var account: String
    var mailbox: String?
    var uid: UInt32?
    /// The Message-ID header: the same whatever server or protocol holds the letter.
    var messageID: String?
    /// Subject and sender as the banner showed them (clipped by the relay).
    var subject: String?
    var sender: String?
}

extension MailStore {
    /// A tap can arrive before the store has loaded its mailboxes (the app was
    /// not running): keep it until `start()` is done, then follow it.
    func route(_ target: NotificationTarget) {
        DebugLog.write("route: started=\(hasStarted)")
        // A letter the phone has needs nothing else: in place before the app is drawn, started or not.
        if let mailbox = target.mailbox, let uid = target.uid, accounts.contains(where: { $0.id == target.account }),
           let header = tappedLetter(account: target.account, mailbox: knownMailbox(mailbox, of: target.account), uid: uid, match: target) {
            return place(header)
        }
        expect(target)
        guard hasStarted else { pendingNotification = target; return }
        follow(target)
    }

    /// Not on the phone yet: its page is shown with what the notice said. Not for long, whatever the network does.
    private func expect(_ target: NotificationTarget) {
        #if os(iOS)
        guard target.uid != nil, target.sender != nil || target.subject != nil else { return }
        stoppedWaiting = false
        expected = target
        Task {
            try? await Task.sleep(for: .seconds(8))
            if expected?.uid == target.uid, expected?.account == target.account { expected = nil }
        }
        #endif
    }

    func followPendingNotification() {
        guard let target = pendingNotification else { return }
        pendingNotification = nil
        follow(target)
    }

    private func follow(_ target: NotificationTarget) {
        guard accounts.contains(where: { $0.id == target.account }) else {
            DebugLog.write("follow: no such account")
            return
        }
        guard let mailbox = target.mailbox, let uid = target.uid else {
            // A notice that names no letter ("new mail on this mailbox"): the newest unread
            // letter of its Inbox is the one it is about.
            Task { [weak self] in await self?.openNewestUnread(account: target.account) }
            return
        }
        Task { [weak self] in await self?.openTapped(account: target.account, mailbox: mailbox, uid: uid, match: target) }
    }

    private func openNewestUnread(account: String) async {
        func newest() -> MessageHeader? {
            guard let inbox = ((try? engine.cachedMailboxes(accountId: account)) ?? []).first(where: { $0.role == .inbox })?.name else { return nil }
            let rows = (try? engine.cachedMessages(accountId: account, mailbox: inbox, limit: 50, offset: 0, sort: .dateNewest)) ?? []
            return rows.first { !$0.seen }
        }
        var found = newest()
        if found == nil {
            _ = try? await engine.checkNewMail(accountId: account)
            found = newest()
        }
        DebugLog.write("openNewestUnread: found=\(found != nil)")
        if let found {
            await openTapped(account: account, mailbox: found.mailbox, uid: found.uid, match: nil)
        } else {
            // Nothing to open: the tap still lands on "All Inboxes".
            inPlace(selecting: nil)
        }
    }

    /// The tapped letter, by its account, mailbox and UID. It always opens over "All Inboxes"
    /// on the Mail tab, so Back leads to all the inboxes.
    ///
    /// A letter the phone has is put in place at once, before the app is even drawn; it used to wait
    /// half a second for the list and slide in after it.
    private func openTapped(account: String, mailbox: String, uid: UInt32, match: NotificationTarget?) async {
        let asked = Date.now
        let box = knownMailbox(mailbox, of: account)
        defer { expected = nil }
        if let header = tappedLetter(account: account, mailbox: box, uid: uid, match: match) {
            await place(header, asked: asked)
            return
        }
        // Not fetched yet. The list is shown meanwhile, and the letter is asked for: a mailbox that signs
        // in through the browser may need a new pass first, and a letter seconds old may not be there at once.
        inPlace(selecting: nil)
        for wait in [0.0, 1.0, 2.5] {
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) } else { await refreshOAuth() }
            do { _ = try await engine.syncMessages(accountId: account, mailbox: box, window: 200) }
            catch { DebugLog.write("openTapped: not fetched: \(error)") }
            // The person has opened something else meanwhile.
            guard selectedMessage == nil, !stoppedWaiting else { return }
            if let header = tappedLetter(account: account, mailbox: box, uid: uid, match: match) {
                await place(header, asked: asked)
                break
            }
        }
        if selectedMessage == nil { DebugLog.write("openTapped: no such letter, mid=\(match?.messageID != nil) subj=\(match?.subject != nil)") }
        await reloadMessagesFromCacheInBackground()
    }

    /// All Inboxes on the Mail tab, with this letter open over it; without movement while the app comes up.
    private func inPlace(selecting header: MessageHeader?) {
        var how = Transaction(animation: nil)
        // Under the page that waits for the letter nothing has to move either.
        how.disablesAnimations = isArriving || expected != nil
        #if os(iOS)
        if how.disablesAnimations { Arrival.still() }
        #endif
        withTransaction(how) {
            show(MailSelection(scope: .allInboxes, account: selectedAccountID, mailbox: selectedMailbox))
            requestedTab = "mail"
            selectedMessage = header
        }
    }

    /// Opens the letter and makes sure it is really there: on a cold start the list may still be
    /// building, and a page opened into it is lost.
    func place(_ header: MessageHeader, asked: Date) async {
        inPlace(selecting: header)
        await watch(header, asked: asked)
    }

    private func place(_ header: MessageHeader) {
        expected = nil
        inPlace(selecting: header)
        Task { await watch(header, asked: .now) }
    }

    private func watch(_ header: MessageHeader, asked: Date) async {
        func same(_ m: MessageHeader?) -> Bool { m?.accountId == header.accountId && m?.mailbox == header.mailbox && m?.uid == header.uid }
        for step in 1...24 {
            try? await Task.sleep(for: .milliseconds(100))
            // A list still being built lets go of a letter that is not in it. No page was up yet that the
            // person could have closed: choose it again (iPad, a letter opened from the calendar, 2026-12-24).
            if selectedMessage == nil, selection.scope == .allInboxes {
                DebugLog.write("openTapped: let go by the list at step \(step)")
                inPlace(selecting: header)
                continue
            }
            guard same(selectedMessage) else {   // the person went elsewhere
                DebugLog.write("openTapped: left after \(step) steps, open: \(selectedMessage?.uid ?? 0)")
                return
            }
            if same(detailOnScreen) {
                expected = nil
                DebugLog.write("openTapped: on screen after \(Int(Date.now.timeIntervalSince(asked) * 1000)) ms")
                return
            }
            if step % 6 == 0 {
                selectedMessage = nil
                try? await Task.sleep(for: .milliseconds(30))
                inPlace(selecting: header)
            }
        }
        DebugLog.write("openTapped: the page did not come up")
    }

    /// The relay may know the Inbox by another name than the app (another protocol, another language).
    func knownMailbox(_ name: String, of account: String) -> String {
        let boxes = (try? engine.cachedMailboxes(accountId: account)) ?? []
        if boxes.isEmpty || boxes.contains(where: { $0.name == name }) { return name }
        return boxes.first { $0.role == .inbox }?.name ?? name
    }

    #if os(iOS)
    /// The letter an island shows, once it is on the phone.
    func letter(of a: MailIslandAttributes) -> MessageHeader? {
        let target = NotificationTarget(account: a.acct, mailbox: a.mailbox, uid: UInt32(a.uid), messageID: nil, subject: a.subject, sender: a.sender)
        return tappedLetter(account: a.acct, mailbox: knownMailbox(a.mailbox, of: a.acct), uid: UInt32(a.uid), match: target)
    }
    #endif

    /// The letter a push was about. The relay reads the mailbox over IMAP, so its UID
    /// is the app's own number only for IMAP mailboxes; JMAP and Exchange mailboxes
    /// number their letters differently. So: the Message-ID first, then the UID if
    /// its subject agrees, then the newest letter with that subject and sender.
    private func tappedLetter(account: String, mailbox: String, uid: UInt32, match: NotificationTarget?) -> MessageHeader? {
        let byUID = try? engine.cachedMessage(accountId: account, mailbox: mailbox, uid: uid)
        guard let match, match.messageID != nil || match.subject != nil else { return byUID }
        let recent = (try? engine.cachedMessages(accountId: account, mailbox: mailbox, limit: 500, offset: 0, sort: .dateNewest)) ?? []
        if let mid = match.messageID, let hit = recent.first(where: { Self.sameMessageID($0.messageId, mid) }) {
            return hit
        }
        guard let subject = match.subject else { return byUID }
        // The relay clips subject and sender, for an island shorter than for a notification.
        func clipped(_ whole: String, _ shown: String) -> Bool {
            whole == shown || shown.unicodeScalars.count >= 100 && whole.unicodeScalars.starts(with: shown.unicodeScalars)
        }
        func sameSubject(_ h: MessageHeader) -> Bool { clipped(h.subject, subject) }
        if let byUID, sameSubject(byUID) { return byUID }
        // A letter without a subject says nothing about which one it is.
        if subject.isEmpty, match.sender == nil { return byUID }
        let sender = match.sender ?? ""
        func sameSender(_ h: MessageHeader) -> Bool {
            sender.isEmpty || clipped(h.fromName, sender) || clipped(h.fromAddr, sender)
        }
        return recent.first { sameSubject($0) && sameSender($0) } ?? recent.first(where: sameSubject)
    }

    /// The letter with the target's Message-ID, among the newest of its mailbox here.
    func letterHere(_ target: NotificationTarget) -> MessageHeader? {
        guard let mailbox = target.mailbox, let mid = target.messageID else { return nil }
        return ((try? engine.cachedMessages(accountId: target.account, mailbox: mailbox, limit: 500, offset: 0, sort: .dateNewest)) ?? [])
            .first { Self.sameMessageID($0.messageId, mid) }
    }

    /// Message-IDs compared without the angle brackets and surrounding spaces.
    private static func sameMessageID(_ a: String, _ b: String) -> Bool {
        func bare(_ s: String) -> String { s.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")) }
        let x = bare(a)
        return !x.isEmpty && x == bare(b)
    }

    /// A letter that was found; it may be one that only the server has.
    func open(_ letter: MessageHeader) {
        open(accountID: letter.accountId, mailbox: letter.mailbox, uid: letter.uid)
        if selectedMessage == nil { selectedMessage = letter }
    }

    func open(accountID: String, mailbox: String, uid: UInt32) {
        if selectedAccountID != accountID { selectAccount(accountID) }
        selectMailbox(mailbox)
        selectedMessage = try? engine.cachedMessage(accountId: accountID, mailbox: mailbox, uid: uid)
        requestedTab = "mail"
    }
}
