import SwiftUI
import UserNotifications

/// "Send Later", as in Apple Mail: hold the send button and choose a time. Where the mail server can keep a
/// letter until its time (JMAP, Exchange) it gets it at once and sends it itself, with this device off.
/// For every other mailbox the letter waits here, and this device sends it: at the second while the app runs,
/// woken by the push relay or by the system when it does not, and at the latest when the app is next opened.
extension Outbox.Letter {
    /// Not for `recoverOutbox`: its time is still to come, or `sendDue` sends it. One cut off in the middle of
    /// being handed over is not among these: whether the server has it is not known.
    var waitsForItsTime: Bool { later != nil && !sending && !failed }
    var heldByServer: Bool { ticket != nil }
}

enum SendLaterTimes {
    /// The two times the menu offers, as Apple Mail does: this evening (when it is not evening yet) and tomorrow morning.
    static func suggestions(now: Date = .now) -> [(title: String, date: Date)] {
        let cal = Calendar.current
        var out: [(String, Date)] = []
        func time(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }
        if let evening = cal.date(bySettingHour: 21, minute: 0, second: 0, of: now), evening > now.addingTimeInterval(300) {
            out.append((String(localized: "Отправить сегодня в \(time(evening))"), evening))
        }
        if let next = cal.date(byAdding: .day, value: 1, to: now), let morning = cal.date(bySettingHour: 8, minute: 0, second: 0, of: next) {
            out.append((String(localized: "Отправить завтра в \(time(morning))"), morning))
        }
        return out
    }

    static func words(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f.string(from: date)
    }
}

/// When this device has to be awake to send a letter: for the system's wake-ups and the relay's.
enum LaterWakes {
    private static let key = "laterWakes"
    static var times: [Int] {
        get { (((UserDefaults.standard.array(forKey: key) as? [Int]) ?? []) + Awaited.wakes).filter { Double($0) > Date.now.timeIntervalSince1970 - 60 }.sorted() }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
    static var next: Date? { times.first.map { Date(timeIntervalSince1970: Double($0)) } }
}

extension MailStore {
    static let laterNotice = "gm-later-"

    /// What an earlier run left waiting.
    func loadScheduled() {
        let known = Set(scheduled.map(\.id)).union(sendingLater)
        scheduled += Outbox.left().filter { $0.waitsForItsTime && !known.contains($0.id) }
        scheduled.sort { ($0.later ?? .now) < ($1.later ?? .now) }
    }

    /// Plans a letter. False when the server refuses it: then it stays in the composer.
    func sendLater(_ message: OutgoingMessage, at date: Date, accountID: String? = nil, quiet: Bool = false, wait: AnswerWait? = nil) async -> Bool {
        guard let accountID = accountID ?? composeAccountID ?? selectedAccountID else { return false }
        var out = message
        if !quiet { out = withOwnBcc(out, accountID: accountID) }
        if Prefs.addLinkPreviews, !out.encrypt, out.linkCardsHtml.isEmpty { out.linkCardsHtml = await LinkPreviews.cards(for: out.bodyText) }
        var letter = Outbox.Letter(named(out, for: wait, accountID: accountID), accountID: accountID, wait: wait)
        letter.later = date
        guard await handOver(&letter, tell: true) else { return false }
        scheduled.append(letter)
        plan()
        if !quiet {
            Haptics.play(.success)
            justScheduled = letter
            Task { [id = letter.id] in
                try? await Task.sleep(for: .seconds(6))
                if justScheduled?.id == id { justScheduled = nil }
            }
        }
        return true
    }

    /// Gives the letter to the server when that one can hold it. False only when it was refused.
    private func handOver(_ letter: inout Outbox.Letter, tell: Bool) async -> Bool {
        guard let later = letter.later, later.timeIntervalSinceNow > 30 else { Outbox.keep(letter); return true }
        letter.sending = true
        Outbox.keep(letter)
        do {
            letter.ticket = try await engine.sendLater(accountId: letter.accountID, message: Smime.sealed(letter.message, account: letter.accountID, engine: engine), atUnix: Int64(later.timeIntervalSince1970))
            letter.sending = false
            Outbox.keep(letter)
            DebugLog.write("later: \(letter.ticket == nil ? "kept here" : "the server holds it"), in \(Int(later.timeIntervalSinceNow)) s")
            return true
        } catch MailError.Network(let why) {
            // No connection now: it waits here and is offered to the server again.
            DebugLog.write("later: kept here, \(why)")
            letter.sending = false
            Outbox.keep(letter)
            return true
        } catch {
            guard tell else { letter.sending = false; Outbox.keep(letter); return true }
            Outbox.drop(letter.id)
            report(message: (error as? Smime.SendProblem)?.localizedDescription ?? self.message(for: error))
            return false
        }
    }

    /// Everything that depends on the list: the order, the timer, the notices and the wake-ups.
    private func plan() {
        scheduled.sort { ($0.later ?? .now) < ($1.later ?? .now) }
        laterTimer?.cancel()
        let mine = scheduled.filter { !$0.heldByServer }
        // One held by the server is looked for a little after its time; one of a mailbox that is gone wakes nobody.
        let next = scheduled.filter { l in allAccounts.contains { $0.id == l.accountID } && !sendingLater.contains(l.id) }
            .compactMap { $0.later?.addingTimeInterval($0.heldByServer ? 4 : 0) }.min()
        if let next {
            laterTimer = Task { [weak self] in
                // By the clock on the wall: asleep, the device does not lose the minutes.
                try? await Task.sleep(until: .now + .seconds(max(next.timeIntervalSinceNow, 0.05)), tolerance: .milliseconds(50), clock: .continuous)
                guard !Task.isCancelled else { return }
                // In a task of its own: planning another letter ends this one, and must not cut a letter off.
                Task { await self?.sendDue() }
            }
        }
        LaterWakes.times = mine.compactMap(\.later).filter { $0 > .now }.map { Int($0.timeIntervalSince1970) }
        // The device was off or had no connection then: said, not kept quiet.
        let center = UNUserNotificationCenter.current()
        for letter in mine {
            guard let later = letter.later, later > .now else { continue }
            let content = UNMutableNotificationContent()
            content.title = String(localized: "Письмо ещё не ушло")
            content.body = String(localized: "«\(letter.subject)» ждёт отправки. Откройте приложение, и оно уйдёт сразу.")
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: later.timeIntervalSinceNow + 120, repeats: false)
            center.add(UNNotificationRequest(identifier: Self.laterNotice + letter.id.uuidString, content: content, trigger: trigger))
        }
        #if os(iOS)
        BackgroundMail.schedule()
        LiveEvents.scheduleSync(after: .milliseconds(300))
        #endif
    }

    private func forget(_ letter: Outbox.Letter) {
        scheduled.removeAll { $0.id == letter.id }
        if justScheduled?.id == letter.id { justScheduled = nil }
        let id = Self.laterNotice + letter.id.uuidString
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
    }

    /// Sends what is due and lets go of what the server has sent. Called at the letter's second, whenever the
    /// app comes to the front, and whenever it is woken.
    func sendDue() async {
        for var letter in scheduled {
            guard let later = letter.later, sendingLater.insert(letter.id).inserted else { continue }
            defer { sendingLater.remove(letter.id) }
            guard allAccounts.contains(where: { $0.id == letter.accountID }) else { continue }
            if letter.heldByServer {
                guard later.timeIntervalSinceNow < -2 else { continue }
                Outbox.drop(letter.id)
                forget(letter)
                await showSent(letter.accountID)
                beginWaiting(letter, sent: later)
            } else if later <= .now {
                forget(letter)
                // Days late it may be wrong by now ("see you tomorrow"): given back instead.
                guard later.timeIntervalSinceNow > -86_400 else {
                    letter.failed = true
                    Outbox.keep(letter)
                    setAside(letter)
                    report(message: String(localized: "Письмо «\(letter.subject)» не ушло вовремя: устройство было выключено. Оно сохранено, проверьте его и отправьте."))
                    continue
                }
                let sent = await deliver(letter)
                DebugLog.write("later: sent \(sent), \(Int(-later.timeIntervalSinceNow)) s after its time")
                if !sent {
                    letter.failed = true
                    setAside(letter)
                    if !BackgroundMail.appIsActive { tellNotSent(letter) }
                }
            } else if later.timeIntervalSinceNow > 60 {
                // Planned without a connection: offered to the server again.
                let had = letter.ticket
                _ = await handOver(&letter, tell: false)
                if letter.ticket != had, let i = scheduled.firstIndex(where: { $0.id == letter.id }) {
                    scheduled[i] = letter
                    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.laterNotice + letter.id.uuidString])
                }
            }
        }
        plan()
    }

    private func tellNotSent(_ letter: Outbox.Letter) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Письмо не ушло")
        content.body = String(localized: "«\(letter.subject)» сохранено. Откройте приложение, чтобы отправить его ещё раз.")
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "gm-notsent-" + letter.id.uuidString, content: content, trigger: nil))
    }

    /// Takes a planned letter back. False when it could not be: it has gone out, or the server cannot be asked.
    func unschedule(_ letter: Outbox.Letter) async -> Bool {
        // Being offered to the server at this very moment: what comes of that is waited for.
        for _ in 0..<40 where sendingLater.contains(letter.id) { try? await Task.sleep(for: .milliseconds(250)) }
        guard let letter = scheduled.first(where: { $0.id == letter.id }), sendingLater.insert(letter.id).inserted else {
            report(message: String(localized: "Это письмо уже отправлено."))
            return false
        }
        defer { sendingLater.remove(letter.id) }
        if let ticket = letter.ticket {
            do {
                guard try await engine.cancelLater(accountId: letter.accountID, ticket: ticket) else {
                    Outbox.drop(letter.id)
                    forget(letter)
                    plan()
                    report(message: String(localized: "Это письмо уже отправлено."))
                    await showSent(letter.accountID)
                    return false
                }
            } catch {
                report(message: message(for: error))
                return false
            }
        }
        Outbox.drop(letter.id)
        forget(letter)
        plan()
        return true
    }

    func editScheduled(_ letter: Outbox.Letter) async {
        guard await unschedule(letter) else { return }
        showsScheduled = false
        // The sheet of the list has to be gone before another one can open.
        try? await Task.sleep(for: .milliseconds(450))
        reopen(ComposeRequest(message: letter.message, restored: true, accountID: letter.accountID, wait: letter.wait))
    }

    func sendScheduledNow(_ letter: Outbox.Letter) async {
        guard await unschedule(letter) else { return }
        var now = letter
        now.later = nil
        now.ticket = nil
        if !(await deliver(now)) { setAside(now) }
    }

    func reschedule(_ letter: Outbox.Letter, to date: Date) async {
        guard await unschedule(letter) else { return }
        // Refused at the new time: it must not be lost.
        if !(await sendLater(letter.message, at: date, accountID: letter.accountID, quiet: true, wait: letter.wait)) {
            var back = letter
            back.later = nil
            back.ticket = nil
            back.failed = true
            Outbox.keep(back)
            setAside(back)
        }
    }

    /// The names of those it goes to.
    func recipientsLine(_ letter: Outbox.Letter) -> String { (letter.to + letter.cc + letter.bcc).joined(separator: ", ") }
}

/// The time of a letter: any minute from now on.
struct SendLaterSheet: View {
    var start: Date?
    let choose: (Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var date = Date.now

    var body: some View {
        NavigationStack {
            Form {
                DatePicker("Дата", selection: $date, in: Date.now.addingTimeInterval(60)..., displayedComponents: [.date, .hourAndMinute])
                    .datePickerStyle(.graphical)
                    .labelsHidden()
            }
            .formStyle(.grouped)
            .navigationTitle("Отправить позже")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { choose(max(date, .now.addingTimeInterval(5))); dismiss() }
                }
            }
        }
        .onAppear { date = start ?? Calendar.current.date(bySetting: .second, value: 0, of: .now.addingTimeInterval(3600)) ?? .now }
        #if os(iOS)
        .presentationDetents([.large])
        #else
        .frame(width: 380, height: 420)
        #endif
    }
}

/// The "Send Later" mailbox: what waits, for whom and until when.
struct ScheduledLettersView: View {
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var moving: Outbox.Letter?

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.scheduled, id: \.id) { letter in row(letter) }
            }
            .overlay {
                if store.scheduled.isEmpty { ContentUnavailableView("Писем нет", systemImage: "clock") }
            }
            .navigationTitle("Отправить позже")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
            .sheet(item: $moving) { letter in
                SendLaterSheet(start: letter.later) { date in Task { await store.reschedule(letter, to: date) } }
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 420)
        #endif
    }

    private func row(_ letter: Outbox.Letter) -> some View {
        Menu {
            Button("Изменить письмо", systemImage: "square.and.pencil") { Task { await store.editScheduled(letter) } }
            Button("Изменить время", systemImage: "clock") { moving = letter }
            Button("Отправить сейчас", systemImage: "paperplane") { Task { await store.sendScheduledNow(letter) } }
            Button("Удалить", systemImage: "trash", role: .destructive) { Task { _ = await store.unschedule(letter) } }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(store.recipientsLine(letter)).font(.headline).lineLimit(1)
                Text(letter.subject.isEmpty ? String(localized: "Без темы") : letter.subject).lineLimit(1)
                Label(SendLaterTimes.words(letter.later ?? .now), systemImage: "clock").font(.subheadline).foregroundStyle(.tint)
                Text(letter.heldByServer ? "Отправит почтовый сервер, даже если устройство выключено."
                                         : "Отправит это устройство: в это время оно должно быть включено и в сети.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions {
            Button("Удалить", systemImage: "trash", role: .destructive) { Task { _ = await store.unschedule(letter) } }
        }
    }
}

extension Outbox.Letter: Identifiable {}

/// "Will be sent tomorrow at 8:00", right after it was planned, with the way back.
struct ScheduledBar: View {
    @Environment(MailStore.self) private var store

    var body: some View {
        if let letter = store.justScheduled, let later = letter.later {
            HStack {
                Image(systemName: "clock")
                Text("Уйдёт: \(SendLaterTimes.words(later))").lineLimit(2)
                Spacer()
                Button("Отменить") {
                    Task {
                        guard await store.unschedule(letter) else { return }
                        store.reopen(ComposeRequest(message: letter.message, restored: true, accountID: letter.accountID, wait: letter.wait))
                    }
                }
                .buttonStyle(.borderless)
            }
            .font(.callout)
            .padding(12)
            .background(.regularMaterial, in: Capsule())
            .padding(.horizontal, 16)
            .padding(.bottom, 70)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

#if DEBUG
extension MailStore {
    /// `-gmAccount <JMAP address> <user> <password>`: a mailbox of a test server on this computer.
    func accountTest(jmap: String, user: String, password: String, id: String = UUID().uuidString) async {
        guard jmap.hasPrefix("http://127.0.0.1"), !allAccounts.contains(where: { $0.email == user }) else { return }
        let config = AccountConfig(id: id, email: user, displayName: user.split(separator: "@").first.map { $0.capitalized } ?? "", imapHost: "", imapPort: 0,
                                   smtpHost: "", smtpPort: 0, login: user, protocol: .jmap, jmapUrl: jmap, imapSecurity: .auto, smtpSecurity: .auto)
        let ok = await addAccount(config: config, password: password)
        DebugLog.write("account test: \(user) added \(ok), \(lastError ?? "")")
    }

    /// `-gmLater <seconds> <address>`: a made-up letter planned so far ahead. Only from a test mailbox.
    func laterTest(in seconds: Double, to: String) async {
        guard let me = allAccounts.first(where: { $0.email.hasSuffix(".test") }), to.hasSuffix(".test") else { return }
        let m = OutgoingMessage(to: [to], cc: [], bcc: [], subject: "Later \(Int(seconds)) s", bodyText: "Planned.", attachments: [],
                                inReplyTo: "", references: "", quotePlain: "", quotedHtml: "", linkCardsHtml: "")
        let ok = await sendLater(m, at: .now.addingTimeInterval(seconds), accountID: me.id)
        DebugLog.write("later test: planned \(ok)")
    }
}
#endif
