import SwiftUI
import UserNotifications

/// How long to wait for an answer: some days from the sending on, or until a day of the person's own choosing.
struct AnswerWait: Codable, Hashable {
    var days: Int?
    var date: Date?

    static let choices = [1, 2, 3, 5, 7, 14].map { AnswerWait(days: $0) }

    /// In the morning of that day, as everything that is put off by days comes back.
    func due(from sent: Date) -> Date {
        if let date { return max(date, sent.addingTimeInterval(60)) }
        #if DEBUG
        // A UI test does not wait a day.
        if UITest.server != nil { return sent.addingTimeInterval(8) }
        #endif
        let cal = Calendar.current
        let day = cal.date(byAdding: .day, value: days ?? 3, to: sent) ?? sent
        return cal.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
    }

    var title: String {
        guard let days else { return (date ?? .now).formatted(date: .abbreviated, time: .omitted) }
        return Duration.seconds(days * 86_400).formatted(.units(allowed: [.days], width: .wide))
    }
}

/// Letters sent with "wait for an answer". One that got none in time stands in the inbox again, on top, with a
/// notice; an answer, or a second letter written after that, ends it. Kept by `Message-ID`, so the list is the
/// same on every device of the person (`ICloudSync`); the engine shows the letters (`awaited.rs`).
enum Awaited {
    struct Letter: Codable, Equatable {
        var id: String
        /// The mailbox's address: its id is another one on every device.
        var account: String
        var to: [String]
        var subject: String
        var sent: Date
        var due: Date
        /// Since when it stands in the inbox again.
        var back: Date?
    }

    static let key = "awaitedAnswers"
    static let notice = "gm-await-"
    private static let keptFor: TimeInterval = 30 * 86_400

    static var all: [Letter] {
        get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([Letter].self, from: $0) } ?? [] }
        set {
            let kept = newValue.filter { $0.back.map { $0.timeIntervalSinceNow > -keptFor } ?? true }
            if kept.isEmpty { UserDefaults.standard.removeObject(forKey: key) } else { UserDefaults.standard.set(try? JSONEncoder().encode(kept), forKey: key) }
        }
    }

    /// When the device should be awake to look whether an answer came.
    static var wakes: [Int] { all.filter { $0.back == nil }.map { Int($0.due.timeIntervalSince1970) } }

    static func put(_ letter: Letter) { all = all.filter { $0.id != letter.id } + [letter] }
    static func remove(_ ids: Set<String>) { all = all.filter { !ids.contains($0.id) } }
}

extension MailStore {
    /// Sent: from now on it is waited for.
    func beginWaiting(_ letter: Outbox.Letter, sent: Date) {
        guard let wait = letter.wait, let id = letter.messageID, let account = allAccounts.first(where: { $0.id == letter.accountID }) else { return }
        Awaited.put(.init(id: Snoozed.bare(id), account: account.email.lowercased(), to: letter.to + letter.cc, subject: letter.subject,
                          sent: sent, due: wait.due(from: sent)))
        awaitedChanged()
    }

    /// A letter that went out before.
    func wait(for m: MessageHeader, _ wait: AnswerWait) {
        guard !m.messageId.isEmpty, let account = allAccounts.first(where: { $0.id == m.accountId }) else { return }
        let people = (m.toAddrs + "," + m.ccAddrs).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        Awaited.put(.init(id: Snoozed.bare(m.messageId), account: account.email.lowercased(), to: people, subject: m.subject,
                          sent: Date(timeIntervalSince1970: TimeInterval(m.dateUnix)), due: wait.due(from: .now)))
        Haptics.play(.success)
        awaitedChanged()
    }

    func stopWaiting(_ letters: [MessageHeader]) {
        let ids = Set(letters.filter { !$0.messageId.isEmpty }.map { Snoozed.bare($0.messageId) })
        guard awaited.keys.contains(where: ids.contains) else { return }
        Awaited.remove(ids)
        Motion.run(Motion.snappy) { awaitedChanged() }
    }

    func awaitedLetter(_ m: MessageHeader) -> Awaited.Letter? { m.messageId.isEmpty || awaited.isEmpty ? nil : awaited[Snoozed.bare(m.messageId)] }

    func isSent(_ m: MessageHeader) -> Bool { ((try? engine.mailboxForRole(accountId: m.accountId, role: .sent)) ?? nil) == m.mailbox }

    /// The list is another one: the engine, the lists on screen, the notices and the clock follow it.
    func awaitedChanged() {
        let all = Awaited.all
        awaited = Dictionary(all.map { ($0.id, $0) }) { a, _ in a }
        try? engine.setReturned(at: Dictionary(all.compactMap { l in l.back.map { (l.id, Int64($0.timeIntervalSince1970)) } }) { a, _ in a })
        objectWillChangeTick += 1
        reloadMessagesFromCache()
        let waiting = all.filter { $0.back == nil }
        awaitedTimer?.cancel()
        if let next = waiting.map(\.due).min() {
            awaitedTimer = Task { [weak self] in
                try? await Task.sleep(until: .now + .seconds(max(next.timeIntervalSinceNow, 0) + 1), clock: .continuous)
                guard !Task.isCancelled else { return }
                Task { await self?.checkAwaited() }
            }
        }
        // Should the device not be woken in time, the person is told even so, a little later: the app was not
        // there to look, and says so by what it says ("nothing came" is only known once it has).
        let center = UNUserNotificationCenter.current()
        Task {
            let there = Set(await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(Awaited.notice) })
            let wanted = Dictionary(waiting.map { (Awaited.notice + $0.id, $0) }) { a, _ in a }
            center.removePendingNotificationRequests(withIdentifiers: there.filter { wanted[$0] == nil })
            for (id, l) in wanted where l.due.timeIntervalSinceNow > -600 {
                let at = max(l.due.timeIntervalSinceNow + 900, 60)
                try? await center.add(UNNotificationRequest(identifier: id, content: awaitedNotice(l, sure: false),
                                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: at, repeats: false)))
            }
        }
        #if os(iOS)
        if !waiting.isEmpty { BackgroundMail.schedule() }
        LiveEvents.scheduleSync(after: .milliseconds(300))
        #endif
    }

    private func awaitedNotice(_ l: Awaited.Letter, sure: Bool) -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = sure ? String(localized: "Вам не ответили") : String(localized: "Пришёл ли ответ?")
        content.subtitle = l.to.first ?? ""
        content.body = l.subject.isEmpty ? String(localized: "Без темы") : l.subject
        content.sound = .default
        if let account = allAccounts.first(where: { $0.email.lowercased() == l.account }),
           let m = (try? engine.sentLetter(accountId: account.id, messageId: l.id, subject: l.subject, sentUnix: Int64(l.sent.timeIntervalSince1970))) ?? nil {
            content.filterCriteria = NoticeOwner.mailbox(m.accountId)
            content.userInfo = ["account": m.accountId, "mailbox": m.mailbox, "uid": Int(m.uid), "mid": m.messageId]
        }
        return content
    }

    /// Soon, and once for however many folders changed meanwhile: an answer may be among what came.
    func checkAwaitedSoon() {
        guard !awaited.isEmpty, !awaitedCheckPlanned else { return }
        awaitedCheckPlanned = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.awaitedCheckPlanned = false
            await self?.checkAwaited()
        }
    }

    /// Looks for the answers. What nobody answered by its time is back in the inbox; the server is asked first, as
    /// its rules may have put an answer into a folder that was never opened here.
    func checkAwaited() async {
        guard !Awaited.all.isEmpty else { return }
        guard !checkingAwaited else { return checkAwaitedSoon() }
        checkingAwaited = true
        defer { checkingAwaited = false }
        var changed = false
        for var l in Awaited.all {
            guard let account = allAccounts.first(where: { $0.email.lowercased() == l.account }) else { continue }
            let sent = Int64(l.sent.timeIntervalSince1970), known = l.id
            // Some servers give a letter a name of their own; the answers go by that one.
            if let m = (try? engine.sentLetter(accountId: account.id, messageId: l.id, subject: l.subject, sentUnix: sent)) ?? nil,
               Snoozed.bare(m.messageId) != l.id {
                l.id = Snoozed.bare(m.messageId)
            }
            let due = l.back == nil && l.due <= .now
            var answer: MessageHeader?
            do {
                answer = try await engine.answerTo(accountId: account.id, messageId: l.id, to: l.to, subject: l.subject, sentUnix: sent,
                                                   ownToo: l.back != nil, askServer: due)
            } catch {
                DebugLog.write("awaited: not known, \(error)")
                // Asked again at the next look; after an hour what is here has to do.
                if due, l.due.timeIntervalSinceNow > -3600 { continue }
            }
            // Meanwhile taken off by the person.
            guard Awaited.all.contains(where: { $0.id == known }) else { continue }
            let center = UNUserNotificationCenter.current(), notice = Awaited.notice + known
            if answer != nil {
                Awaited.remove([known])
                center.removePendingNotificationRequests(withIdentifiers: [notice])
                center.removeDeliveredNotifications(withIdentifiers: [notice])
                DebugLog.write("awaited: answered")
                changed = true
            } else if due || l.id != known {
                if due { l.back = .now }
                Awaited.remove([known])
                Awaited.put(l)
                changed = true
                guard due else { continue }
                DebugLog.write("awaited: no answer, back in the inbox")
                center.removePendingNotificationRequests(withIdentifiers: [notice])
                try? await center.add(UNNotificationRequest(identifier: Awaited.notice + l.id, content: awaitedNotice(l, sure: true), trigger: nil))
            }
        }
        if changed { Motion.run(Motion.snappy) { awaitedChanged() } }
    }
}

/// The days to choose from, and a day of the person's own.
struct AnswerWaitChoices: View {
    var chosen: AnswerWait?
    let choose: (AnswerWait?) -> Void
    let other: () -> Void

    var body: some View {
        Section("Если не ответят, письмо вернётся во входящие") {
            ForEach(AnswerWait.choices, id: \.self) { w in
                Button { choose(w) } label: { if chosen == w { Label(w.title, systemImage: "checkmark") } else { Text(w.title) } }
            }
            Button("Выбрать дату…", action: other)
        }
        if chosen != nil { Button("Не ждать", systemImage: "xmark", role: .destructive) { choose(nil) } }
    }
}

/// "Wait for an Answer" in the menus of a letter the person sent.
struct AnswerWaitMenu: View {
    @Environment(MailStore.self) private var store
    let letter: MessageHeader

    var body: some View {
        let _ = store.objectWillChangeTick
        if store.awaitedLetter(letter) != nil {
            Button("Больше не ждать ответа", systemImage: "clock.badge.xmark") { store.stopWaiting([letter]) }
        } else if store.isSent(letter), !letter.messageId.isEmpty {
            Menu {
                AnswerWaitChoices { w in if let w { store.wait(for: letter, w) } } other: { store.choosingWait = ChosenLetter(letter: letter) }
            } label: { Label("Ждать ответа", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90") }
        }
    }
}

/// What a row says about it: until when it waits, or that nobody answered.
struct AwaitedMark: View {
    @Environment(MailStore.self) private var store
    let letters: [MessageHeader]

    var body: some View {
        if let l = letters.lazy.compactMap(store.awaitedLetter).first {
            if l.back != nil {
                Label("Без ответа", systemImage: "arrowshape.turn.up.left.circle")
                    .labelStyle(.titleAndIcon).font(.caption2.weight(.semibold)).foregroundStyle(.orange).lineLimit(1).fixedSize()
            } else {
                Label(l.due.formatted(.dateTime.day().month(.abbreviated)), systemImage: "clock")
                    .labelStyle(.titleAndIcon).font(.caption2).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    .accessibilityLabel(Text("Ждёт ответа до \(l.due.formatted(date: .abbreviated, time: .omitted))"))
            }
        }
    }
}

struct ChosenLetter: Identifiable {
    let id = UUID()
    let letter: MessageHeader
}

struct AnswerWaitSheet: View {
    let choose: (AnswerWait) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var date = Calendar.current.date(byAdding: .day, value: 10, to: .now) ?? .now

    var body: some View {
        NavigationStack {
            Form {
                DatePicker("Дата", selection: $date, in: (Calendar.current.date(byAdding: .day, value: 1, to: .now) ?? .now)..., displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .labelsHidden()
            }
            .formStyle(.grouped)
            .navigationTitle("Ждать ответа")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") {
                        choose(AnswerWait(date: Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: date) ?? date))
                        dismiss()
                    }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(width: 380, height: 400)
        #endif
    }
}
