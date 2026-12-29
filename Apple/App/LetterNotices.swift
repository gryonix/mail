import SwiftUI
import UserNotifications

/// What letters say of themselves, without being opened: the ticket when it is needed, and an event of the calendar that
/// was moved or called off.
@MainActor
enum LetterNotices {
    nonisolated static let ticket = "gm-ticket", moved = "gm-moved", off = "gm-called-off"
    nonisolated static let show = "ticket-show", update = "event-update", remove = "event-remove"
    nonisolated static let actions: Set<String> = [show, update, remove]
    /// Set in the Settings app, or in the Mac's settings.
    static let ticketKey = "ticketNotice", changeKey = "changeNotice"

    nonisolated static var categories: Set<UNNotificationCategory> {
        let show = UNNotificationAction(identifier: Self.show, title: String(localized: "Открыть в Wallet"), options: [.foreground], icon: .init(systemImageName: "wallet.pass"))
        let update = UNNotificationAction(identifier: Self.update, title: String(localized: "Обновить в календаре"), icon: .init(systemImageName: "calendar.badge.clock"))
        let remove = UNNotificationAction(identifier: Self.remove, title: String(localized: "Удалить из календаря"), options: [.destructive], icon: .init(systemImageName: "trash"))
        return [.init(identifier: ticket, actions: [show], intentIdentifiers: []), .init(identifier: moved, actions: [update], intentIdentifiers: []),
                .init(identifier: off, actions: [remove], intentIdentifiers: [])]
    }

    private static func on(_ key: String) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    private static func content(_ m: MessageHeader, _ title: String, _ subtitle: String, _ body: String, _ category: String) -> UNMutableNotificationContent {
        let c = UNMutableNotificationContent()
        c.title = title
        c.subtitle = subtitle
        c.body = body
        c.sound = .default
        c.categoryIdentifier = category
        c.filterCriteria = NoticeOwner.mailbox(m.accountId)
        c.userInfo = ["account": m.accountId, "mailbox": m.mailbox, "uid": Int(m.uid), "mid": m.messageId, "subj": m.subject, "from": m.fromName]
        return c
    }

    // MARK: The ticket at hand

    /// Two hours before it begins, or at nine on the day of something without an hour.
    static func date(of item: UpcomingItem) -> Date {
        let start = item.held?.start ?? item.event.start, allDay = item.held?.allDay ?? item.event.allDay
        return allDay ? Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: start) ?? start : start.addingTimeInterval(-2 * 3600)
    }

    /// Follows the list: what was moved rings anew, what is gone does not ring. Only the iPhone has the ticket at the door.
    static func plan(_ items: [UpcomingItem]) async {
        #if os(iOS)
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        let center = UNUserNotificationCenter.current(), cal = Calendar.current, prefix = ticket + "|"
        let there = await center.pendingNotificationRequests().filter { $0.identifier.hasPrefix(prefix) }
        var wanted: [String: UNNotificationRequest] = [:]
        if on(ticketKey) {
            for i in items where i.hasTicket {
                let at = date(of: i)
                guard at > .now, wanted.count < 10 else { continue }
                let start = i.held?.start ?? i.event.start, allDay = i.held?.allDay ?? i.event.allDay
                let when = allDay ? String(localized: "Сегодня") : String(localized: "Сегодня") + ", " + start.formatted(.dateTime.hour().minute())
                let id = prefix + i.id + "|\(Int(at.timeIntervalSince1970))"
                wanted[id] = UNNotificationRequest(identifier: id, content: content(i.letter, i.held?.title ?? i.event.title, when, i.event.location, ticket),
                                                   trigger: UNCalendarNotificationTrigger(dateMatching: cal.dateComponents([.year, .month, .day, .hour, .minute], from: at), repeats: false))
            }
        }
        #if DEBUG
        for r in wanted.values { note("planned: \(r.content.title) | \(r.content.subtitle) | \(r.content.body) | \((r.trigger as? UNCalendarNotificationTrigger).map { "\($0.dateComponents.hour ?? -1):\($0.dateComponents.minute ?? -1)" } ?? "")") }
        #endif
        center.removePendingNotificationRequests(withIdentifiers: there.map(\.identifier).filter { wanted[$0] == nil })
        for (id, r) in wanted where !there.contains(where: { $0.identifier == id && $0.content.title == r.content.title && $0.content.body == r.content.body }) { try? await center.add(r) }
        #endif
    }

    // MARK: Moved or called off

    nonisolated static let movedWords = #"verlegt|verlegung|verschoben|verschieb|geändert|änderung|neue[rs]? (termin|uhrzeit|datum|ort)|\bmoved\b|reschedul|postponed|\bnew (date|time|venue|place)|\bchange[ds]?\b|instead of|перенес|перенос|измен[её]н|изменени|нов(ое|ая|ый) (время|дата|место)|змінен|зміна|новий час|нова дата|report[ée]|décal|modifi|nouvel(le)? (date|heure|horaire)|"#
        + #"spostat|rinviat|cambi|nuov[ao] (data|orario|ora|luogo)|aplazad|reprogram|nuev[ao] (fecha|hora|lugar)|przełożon|przeniesion|zmian|zmienion|now[ay] (termin|data|godzina)|verplaatst|verzet|gewijzigd|nieuwe (datum|tijd)|adiad|alterad|nov[ao] (data|hora)|flyttad|ändrad|flyttet|ændret|siirretty|muuttunut|muutettu|edasi lükatud|muudetud|"#
        + #"přesunut|přeložen|změn|presunut|preložen|zmen|premješten|promijen|prestavljen|spremen|áthely|megváltoz|halaszt|mutat|amânat|modificat|преместен|промен|perkel|pakeist|pārcelt|mainīt|μεταφέρ|αλλαγή|athraith|mibdul|変更|延期|改期|更改|推迟"#

    /// A letter that has just come and was not opened: says so when it changes what the calendar holds. A date in an
    /// answer is not enough, the letter has to speak of a change.
    static func look(at m: MessageHeader, _ reader: LetterReader, _ events: [DetectedEvent]) async {
        guard on(changeKey), !m.seen, Date.now.timeIntervalSince1970 - Double(m.dateUnix) < 3 * 86_400, !CalendarStore.myAddresses.contains(m.fromAddr.lowercased()),
              events.contains(where: { $0.source != .invitation }) else { return }
        await CalendarStore.shared.ready()
        let now = await reader.compare(events)
        for e in events where e.source != .invitation && !e.isPast {
            if e.cancelled {
                guard let held = now.held[e.id] ?? now.changed[e.id]?.event else { continue }
                await post(content(m, held.title, String(localized: "Отменено"), EventWhen.text(held.start, held.end, allDay: held.allDay), off))
            } else if let c = now.changed[e.id], c.time || c.place, e.source != .text || LetterDays.has(m.subject + "\n" + reader.words, movedWords) {
                let old = EventWhen.text(c.event.start, c.event.end, allDay: c.event.allDay)
                let new = c.time ? EventWhen.text(e.start, c.end(e), allDay: e.allDay) : e.location
                await post(content(m, c.event.title, String(localized: "Изменилось: \(c.summary)"), new + (c.time ? "\n" + String(localized: "В календаре: \(old)") : ""), moved))
            }
        }
    }

    private static func post(_ c: UNMutableNotificationContent) async {
        #if DEBUG
        note("\(c.categoryIdentifier): \(c.title) | \(c.subtitle) | \(c.body)")
        if UITest.server != nil {
            if ProcessInfo.processInfo.environment["GM_UITEST_NOTICES"] != nil { note(await handle(c.categoryIdentifier == off ? remove : update, c.userInfo) ? "done" : "failed") }
            return
        }
        #endif
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "\(c.categoryIdentifier)|\(c.userInfo["mid"] ?? "")", content: c, trigger: nil))
    }

    #if DEBUG
    static func note(_ s: String) {
        guard let path = ProcessInfo.processInfo.environment["GM_UITEST_NOTICES"] else { return }
        let before = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        try? (before + s + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }
    #endif

    // MARK: Pressed

    /// A button of the notices. False when the calendar would not take it: then the letter is opened, with its card.
    @discardableResult
    static func handle(_ action: String, _ info: [AnyHashable: Any]) async -> Bool {
        let store = MailStore.shared, engine = store.engine
        guard let account = info["account"] as? String, let mailbox = info["mailbox"] as? String, let uid = (info["uid"] as? NSNumber)?.uint32Value,
              let m = (try? engine.cachedMessage(accountId: account, mailbox: mailbox, uid: uid)) ?? nil,
              let letter = try? await engine.messageBody(accountId: account, mailbox: mailbox, uid: uid) else { return false }
        let reader = LetterReader(message: m, letter: letter, store: store), found = await reader.read()
        if action == show {
            if !found.tickets.isEmpty { return WalletPresenter.show(found.tickets[0], of: found.tickets) }
            for link in found.links where link.kind == .apple {
                if let data = await WalletLinks.fetch(link.url) {
                    let tickets = WalletTicket.read(data)
                    if let first = tickets.first { return WalletPresenter.show(first, of: tickets) }
                }
            }
            return false
        }
        await CalendarStore.shared.ready()
        let now = await reader.compare(found.events)
        var done = false
        for e in found.events {
            if action == update, let c = now.changed[e.id], await reader.update(c, to: e, among: found.events) { done = true }
            if action == remove, e.cancelled, let held = now.held[e.id] ?? now.changed[e.id]?.event, CalendarStore.shared.delete(held, futures: false) { done = true }
        }
        if done { await store.refreshUpcoming() }
        return done
    }
}
