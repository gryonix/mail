import SwiftUI

/// `message:%3C…%3E`: the link an event made from a letter keeps to it, and the one Apple's apps make.
/// Only a mail app can follow it, and that is this one: handed to the system it asked to install Apple's
/// Mail.
enum LetterLink {
    /// The `Message-ID` in the link, without its brackets; nil for any other link.
    static func messageID(in url: URL) -> String? {
        guard url.scheme?.lowercased() == "message" else { return nil }
        let raw = String(url.absoluteString.dropFirst("message:".count).drop { $0 == "/" })
        let id = (raw.removingPercentEncoding ?? raw).trimmingCharacters(in: CharacterSet(charactersIn: "<> \t"))
        return id.isEmpty ? nil : id
    }

    /// The link to this letter; empty for one that has no `Message-ID`.
    static func to(_ m: MessageHeader) -> String {
        let id = Snoozed.bare(m.messageId)
        guard !id.isEmpty else { return "" }
        return "message:%3C" + (id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "<>"))) ?? id) + "%3E"
    }
}

extension Reminder {
    /// A reminder about a letter: its subject, the way back to it, and tomorrow morning as the day to start from.
    @MainActor init(about m: MessageHeader) {
        let list = RemindersStore.shared.defaultList
        self.init(accountID: list?.accountID ?? "local", listID: list?.listID ?? "reminders")
        title = LetterLink.subject(m)
        notes = m.fromName.isEmpty ? m.fromAddr : m.fromName
        url = LetterLink.to(m)
        let cal = Calendar.current
        due = cal.date(byAdding: .day, value: 1, to: .now).flatMap { cal.date(bySettingHour: 9, minute: 0, second: 0, of: $0) }
        dueAllDay = false
    }

    /// The letter it was made from.
    var letterID: String? { URL(string: url).flatMap(LetterLink.messageID) }
}

extension LetterLink {
    /// The subject without the "Re:" and "Fwd:" in front of it; who wrote it when there is none.
    static func subject(_ m: MessageHeader) -> String {
        var s = m.subject.trimmingCharacters(in: .whitespaces)
        while let r = s.range(of: #"^(re|aw|fwd?|wg|sv|vs|tr|rv|odp|отв|ответ|пересл)(\[\d+\])?\s*:\s*"#, options: [.regularExpression, .caseInsensitive]) { s.removeSubrange(r) }
        return s.isEmpty ? (m.fromName.isEmpty ? m.fromAddr : m.fromName) : s
    }
}

/// "Create Reminder" in the menus of a letter. The page asked for belongs to the window: a menu is gone before it
/// could show one.
struct LetterReminderButton: View {
    let letter: MessageHeader

    var body: some View {
        Button("Создать напоминание", systemImage: "checklist") { MailStore.shared.remindingOf = LetterReminder(draft: Reminder(about: letter)) }
    }
}

struct LetterReminder: Identifiable {
    let id = UUID()
    let draft: Reminder
}

struct LetterReminderSheet: View {
    let request: LetterReminder
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Reminder?

    var body: some View {
        Group {
            if let draft { NewReminderSheet(draft: draft) { dismiss() } } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 460, minHeight: 520, idealHeight: 620)
        #endif
        .task {
            // The lists may not have been read yet: the mail section does not need them.
            if !RemindersStore.shared.loaded { await RemindersStore.shared.reload(network: false) }
            var d = request.draft
            if let list = RemindersStore.shared.defaultList { (d.accountID, d.listID) = (list.accountID, list.listID) }
            draft = d
        }
    }
}

extension MailStore {
    /// The letter with this `Message-ID`, from whichever folder of whichever mailbox has it.
    func openLetter(messageID: String) async {
        openingLetter = true
        defer { openingLetter = false }
        do {
            await refreshOAuth()
            if let found = try await engine.findLetter(messageId: messageID) {
                // The Mail tab comes up first: a letter chosen in the same moment is let go again by its
                // list, and an empty page stays (2026-12-24).
                requestedTab = "mail"
                try? await Task.sleep(for: .milliseconds(350))
                await place(found, asked: .now)
            } else {
                report(message: String(localized: "Этого письма нет ни в одном из ваших ящиков. Возможно, оно удалено насовсем."))
            }
        } catch {
            report(message: String(localized: "Письма нет на этом устройстве, а почтовый сервер сейчас не отвечает."))
        }
    }
}

/// The way back to the letter an event or a reminder was made from.
struct LetterLinkButton: View {
    let messageID: String
    /// Red in the calendar, blue among the reminders, as each has its buttons.
    var color = Color.red
    /// Closes what the button stands on: the letter opens in the mail section.
    let leave: () -> Void

    var body: some View {
        Button {
            leave()
            Task {
                // The sheet goes down first: a page pushed under it would not be seen coming.
                try? await Task.sleep(for: .milliseconds(350))
                await MailStore.shared.openLetter(messageID: messageID)
            }
        } label: {
            Label("Открыть письмо", systemImage: "envelope")
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(color)
    }
}
