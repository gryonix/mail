import Foundation
import SwiftUI
import UserNotifications

/// Senders the person blocked. What happens to their mail is the "Blocked
/// Sender Options" setting: left where it landed, or moved to the Trash.
enum Blocklist {
    private static let key = "blockedSenders"
    static let actionKey = "blockedSenderAction"   // "leave" | "trash"

    static var all: [String] { (UserDefaults.standard.stringArray(forKey: key) ?? []).sorted() }
    static var movesToTrash: Bool { (UserDefaults.standard.string(forKey: actionKey) ?? "leave") == "trash" }

    static func contains(_ address: String) -> Bool { UserDefaults.standard.stringArray(forKey: key)?.contains(address.lowercased()) ?? false }

    static func add(_ address: String) {
        var list = Set(all)
        list.insert(address.lowercased())
        UserDefaults.standard.set(Array(list), forKey: key)
    }

    static func remove(_ address: String) {
        UserDefaults.standard.set(all.filter { $0 != address.lowercased() }, forKey: key)
    }
}

/// Conversations the person muted: new mail in them is not announced, and is
/// handled quietly — marked read, or archived ("Muted Thread Action").
enum MutedThreads {
    private static let key = "mutedThreads"
    static let actionKey = "mutedThreadAction"     // "markRead" | "archive"

    static var archives: Bool { (UserDefaults.standard.string(forKey: actionKey) ?? "markRead") == "archive" }
    private static var ids: Set<String> { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
    static func contains(_ id: String) -> Bool { ids.contains(id) }
    static func toggle(_ id: String) {
        var set = ids
        if set.remove(id) == nil { set.insert(id) }
        UserDefaults.standard.set(Array(set), forKey: key)
    }
}

/// Letters put off until later. One of an Inbox leaves it, and at its time it is back on top of it, unread,
/// with a notification; a letter of another folder stays where it is and only the notification comes.
/// Nothing is moved on the server. The list is kept by `Message-ID`, so it is the same on every device of
/// the person (`ICloudSync`), and the engine leaves the letters out of its lists (`snooze.rs`).
enum Snoozed {
    /// ["Message-ID without brackets": seconds since 1970]; below zero once it is back and was made unread.
    static let key = "snoozedLetters"
    /// A letter that is back keeps its place on top this long.
    private static let keptFor: TimeInterval = 30 * 86_400

    static var raw: [String: Double] { UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:] }
    static func bare(_ id: String) -> String { id.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")) }

    /// When it comes back; nil when it is not put off (any more).
    static func until(_ m: MessageHeader) -> Date? {
        guard !m.messageId.isEmpty, let t = raw[bare(m.messageId)], t > Date.now.timeIntervalSince1970 else { return nil }
        return Date(timeIntervalSince1970: t)
    }

    /// What the lists sort by and show: the day it came, or came back.
    static func listed(_ m: MessageHeader, _ all: [String: Double] = raw) -> Int64 {
        guard !all.isEmpty, let t = all[bare(m.messageId)], abs(t) <= Date.now.timeIntervalSince1970 else { return m.dateUnix }
        return max(m.dateUnix, Int64(abs(t)))
    }

    static func set(_ date: Date?, for letters: [MessageHeader]) {
        var all = raw
        for m in letters where !m.messageId.isEmpty { all[bare(m.messageId)] = date?.timeIntervalSince1970 }
        UserDefaults.standard.set(all, forKey: key)
    }

    /// Those whose time has come since the last look; they count as back from now on.
    static func takeDue(now: Date = .now) -> [String] {
        let all = raw
        let due = all.filter { $0.value > 0 && $0.value <= now.timeIntervalSince1970 }.map(\.key)
        var left = all.filter { abs($0.value) > now.timeIntervalSince1970 - keptFor }
        for id in due { if let t = left[id] { left[id] = -t } }
        if left != all { UserDefaults.standard.set(left, forKey: key) }
        return due
    }

    /// Before 2026-12-24 a reminder was kept by the letter's place, and the letter stayed in the Inbox.
    static func takeOver(from engine: MailEngine) {
        guard let old = UserDefaults.standard.dictionary(forKey: "reminders") as? [String: Double] else { return }
        var all = raw
        for (place, t) in old {
            let parts = place.split(separator: "|", maxSplits: 2).map(String.init)
            guard parts.count == 3, let uid = UInt32(parts[2]),
                  let m = (try? engine.cachedMessage(accountId: parts[0], mailbox: parts[1], uid: uid)) ?? nil, !m.messageId.isEmpty else { continue }
            all[bare(m.messageId)] = t
        }
        UserDefaults.standard.set(all, forKey: key)
        UserDefaults.standard.removeObject(forKey: "reminders")
    }

    /// The notifications that are waiting follow the list, also when it was changed on another device.
    static func plan(_ letters: [MessageHeader]) async {
        let center = UNUserNotificationCenter.current(), prefix = "remind-"
        let waiting = await center.pendingNotificationRequests().filter { $0.identifier.hasPrefix(prefix) }
        var wanted: [String: (MessageHeader, Date)] = [:]
        for m in letters { if let date = until(m) { wanted["\(prefix)\(bare(m.messageId))|\(Int(date.timeIntervalSince1970))"] = (m, date) } }
        let there = Set(waiting.map(\.identifier))
        center.removePendingNotificationRequests(withIdentifiers: there.filter { wanted[$0] == nil })
        for (id, (m, date)) in wanted where !there.contains(id) {
            let content = UNMutableNotificationContent()
            content.title = String(localized: "Напоминание")
            content.subtitle = m.fromName.isEmpty ? m.fromAddr : m.fromName
            content.body = m.subject
            content.sound = .default
            content.userInfo = ["account": m.accountId, "mailbox": m.mailbox, "uid": Int(m.uid), "mid": m.messageId]
            let trigger = UNCalendarNotificationTrigger(
                dateMatching: Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date), repeats: false)
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
        }
    }

    /// The choices the menu offers: when to be reminded.
    static func presets(now: Date = .now) -> [(title: String, date: Date)] {
        let cal = Calendar.current
        func at(_ hour: Int, daysAhead: Int) -> Date {
            cal.date(bySettingHour: hour, minute: 0, second: 0, of: cal.date(byAdding: .day, value: daysAhead, to: now)!)!
        }
        var hour: TimeInterval = 3600
        #if DEBUG
        // A UI test does not wait an hour.
        if UITest.server != nil { hour = 20 }
        #endif
        var out: [(String, Date)] = [(String(localized: "Через час"), now.addingTimeInterval(hour))]
        if cal.component(.hour, from: now) < 18 { out.append((String(localized: "Сегодня вечером"), at(19, daysAhead: 0))) }
        out.append((String(localized: "Завтра утром"), at(9, daysAhead: 1)))
        let weekday = cal.component(.weekday, from: now)        // 1 = Sunday … 7 = Saturday
        let toSaturday = (7 - weekday + 7) % 7
        out.append((String(localized: "В субботу"), at(10, daysAhead: toSaturday == 0 ? 7 : toSaturday)))
        out.append((String(localized: "Через неделю"), at(9, daysAhead: 7)))
        return out
    }
}

extension MailStore {
    // MARK: Blocking

    func blockSender(of message: MessageHeader) async {
        Blocklist.add(message.fromAddr)
        if Blocklist.movesToTrash { await delete(message) }
        objectWillChangeTick += 1
    }

    func unblock(_ address: String) {
        Blocklist.remove(address)
        objectWillChangeTick += 1
    }

    // MARK: Muting

    func toggleMute(_ thread: MessageThread) {
        MutedThreads.toggle(thread.id)
        objectWillChangeTick += 1
    }

    // MARK: Applying the rules to what the list now shows

    /// After the list is repainted: blocked senders' mail goes to the Trash (if
    /// that is what was chosen) and muted conversations are quietly dealt with.
    /// Only the Inbox is touched — a rule must not reach into Sent or the Trash.
    func applyMailRules() {
        // Over every mailbox only "All Inboxes": the remembered folder says nothing about what the other
        // views list, and what a rule deletes in the bin is gone for good.
        guard !applyingRules, scope == .allInboxes || scope == .folder else { return }
        if scope == .folder {
            guard let mailbox = selectedMailbox, mailboxes.first(where: { $0.name == mailbox })?.role == .inbox else { return }
        }
        let blocked = Blocklist.movesToTrash ? messages.filter { Blocklist.contains($0.fromAddr) } : []
        let blockedThreads = Blocklist.movesToTrash
            ? threads.flatMap { $0.messages }.filter { Blocklist.contains($0.fromAddr) } : []
        let muted = threads.filter { MutedThreads.contains($0.id) && $0.unread > 0 }
        guard !blocked.isEmpty || !blockedThreads.isEmpty || !muted.isEmpty else { return }
        applyingRules = true
        Task {
            defer { applyingRules = false }
            for m in blocked + blockedThreads { await delete(m) }
            for t in muted {
                if MutedThreads.archives, archiveMailbox != nil { await archiveThread(t) }
                else { await markThreadRead(t, seen: true) }
            }
        }
    }

    // MARK: Putting off

    func snooze(_ letters: [MessageHeader], until date: Date?) {
        // The row goes and the open page with it, as when a letter is archived.
        let away = date == nil ? [] : letters.filter(isInInbox)
        if !away.isEmpty { leave(away) }
        Snoozed.set(date, for: letters)
        Motion.run(Motion.snappy) { snoozedChanged() }
    }

    func isInInbox(_ m: MessageHeader) -> Bool {
        ((try? engine.mailboxForRole(accountId: m.accountId, role: .inbox)) ?? nil) == m.mailbox
    }

    /// The list of letters put off is another one: the lists, the notifications and the clock follow it.
    func snoozedChanged() {
        try? engine.setSnoozed(until: Snoozed.raw.mapValues { Int64(abs($0)) })
        let letters = (try? engine.snoozedLetters()) ?? []
        snoozedCount = letters.count
        objectWillChangeTick += 1
        reloadMessagesFromCache()
        Task { await Snoozed.plan(letters) }
        snoozeTimer?.cancel()
        guard let next = letters.compactMap(Snoozed.until).min() else { return }
        snoozeTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(1, next.timeIntervalSinceNow + 1)))
            if !Task.isCancelled { self?.wakeSnoozed() }
        }
    }

    /// Those whose time has come, here or while the app was away, are unread again and on top.
    func wakeSnoozed() {
        Snoozed.takeOver(from: engine)
        let due = Snoozed.takeDue()
        snoozedChanged()
        guard !due.isEmpty else { return }
        Task {
            for id in due {
                guard let m = (try? engine.cachedLetter(messageId: id)) ?? nil, m.seen, isInInbox(m) else { continue }
                try? await engine.setSeen(accountId: m.accountId, mailbox: m.mailbox, uid: m.uid, seen: false)
            }
            reloadMessagesFromCache()
        }
    }
}

/// "Snooze" for letters of an Inbox, "Remind Me" for others, with a date of the person's own choosing.
struct SnoozeMenu: View {
    @Environment(MailStore.self) private var store
    let letters: [MessageHeader]
    /// Asked for by the person: the sheet belongs to the page, a menu is gone before it could show one.
    var choose: ([MessageHeader]) -> Void = { MailStore.shared.choosingSnooze = SnoozeRequest(letters: $0) }

    init(_ letters: [MessageHeader]) { self.letters = letters }

    var body: some View {
        let _ = store.objectWillChangeTick
        let inbox = letters.filter(store.isInInbox)
        let these = inbox.isEmpty ? Array(letters.prefix(1)) : inbox
        if these.contains(where: { !$0.messageId.isEmpty }) {
            Menu {
                if let until = these.compactMap(Snoozed.until).min() {
                    Section(until.formatted(date: .abbreviated, time: .shortened)) {
                        Button(inbox.isEmpty ? "Убрать напоминание" : "Вернуть во входящие", systemImage: inbox.isEmpty ? "bell.slash" : "tray.and.arrow.down") {
                            store.snooze(these, until: nil)
                        }
                    }
                }
                ForEach(Snoozed.presets(), id: \.title) { preset in
                    Button(preset.title) { store.snooze(these, until: preset.date) }
                }
                Button("Выбрать дату…") { choose(these) }
            } label: {
                if inbox.isEmpty { Label("Напомнить", systemImage: "bell") } else { Label("Отложить", systemImage: "clock") }
            }
        }
    }
}

struct SnoozeRequest: Identifiable {
    let id = UUID()
    let letters: [MessageHeader]
}

struct SnoozeDateSheet: View {
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let letters: [MessageHeader]
    @State private var date = Date().addingTimeInterval(3600 * 3)

    var body: some View {
        NavigationStack {
            DatePicker("Когда напомнить", selection: $date, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.graphical)
                .padding()
                .navigationTitle("Отложить")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Готово") { dismiss(); store.snooze(letters, until: date) }
                    }
                }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Who is blocked, with a way to let them back.
struct BlockedSendersView: View {
    @Environment(MailStore.self) private var store

    var body: some View {
        let _ = store.objectWillChangeTick
        Form {
            Section {
                if Blocklist.all.isEmpty {
                    Text("Никто не заблокирован").foregroundStyle(.secondary)
                }
                ForEach(Blocklist.all, id: \.self) { address in
                    HStack {
                        Text(address)
                        Spacer()
                        Button("Разблокировать") { store.unblock(address) }
                            .buttonStyle(.borderless)
                    }
                }
            } footer: {
                Text("Что делать с их письмами — в «Настройки» → «Письма».")
            }
        }
        .navigationTitle("Заблокированные")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
