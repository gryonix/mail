import SwiftUI

/// A note in the other sections: sent as a letter, made a reminder or an event.
struct NoteUses: View {
    let note: Note

    var body: some View {
        Button { MailStore.shared.compose(note: note) } label: { Label("Отправить письмом", systemImage: "envelope") }
            .disabled(MailStore.shared.accounts.isEmpty)
        Button { MailStore.shared.remindingOf = LetterReminder(draft: Reminder(about: note)) } label: { Label("Создать напоминание", systemImage: "checklist") }
    }
}

/// "Add to Notes" in the menus of a letter.
struct LetterNoteButton: View {
    let letter: MessageHeader

    var body: some View {
        Button("Создать заметку", systemImage: "note.text") { Task { await NotesStore.shared.new(about: letter) } }
    }
}

extension MailStore {
    func compose(note: Note) {
        composeAccountID = defaultSendAccountID
        let text = note.lines.drop { $0.text.isEmpty && $0.file == nil }.dropFirst().map(\.marked).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        composing = ComposeRequest(message: withSignature(OutgoingMessage(
            to: [], cc: [], bcc: [], subject: note.title, bodyText: text,
            attachments: [], inReplyTo: "", references: "", quotePlain: "", quotedHtml: "", linkCardsHtml: "")))
    }
}

extension Reminder {
    /// The title is the note's; what is not done yet of its list, or its first words, stands in the notes.
    @MainActor init(about note: Note) {
        let list = RemindersStore.shared.defaultList
        self.init(accountID: list?.accountID ?? "local", listID: list?.listID ?? "reminders")
        title = note.title
        let open = note.lines.filter { $0.kind == .check && !$0.done }.map(\.marked)
        notes = open.isEmpty ? String(note.plainText.split(separator: "\n").dropFirst().joined(separator: "\n").prefix(1000)) : open.joined(separator: "\n")
    }
}

extension NotesStore {
    /// A note about a letter: its subject, who wrote it and when, its words, and the way back to it.
    func new(about m: MessageHeader) async {
        await load()
        var lines = [NoteLine(.title, LetterLink.subject(m))]
        let who = m.fromName.isEmpty ? m.fromAddr : m.fromName
        var from = NoteLine(.body, "\(who), \(Date(timeIntervalSince1970: TimeInterval(m.dateUnix)).formatted(date: .long, time: .shortened))")
        let link = LetterLink.to(m)
        if !link.isEmpty { from.runs[0].link = link }
        lines += [from, NoteLine()]
        let text = (try? await MailStore.shared.engine.messagePlainText(accountId: m.accountId, mailbox: m.mailbox, uid: m.uid)) ?? ""
        lines += text.prefix(20_000).split(separator: "\n", omittingEmptySubsequences: false).map { NoteLine(.body, $0.trimmingCharacters(in: .whitespaces)) }
        while let last = lines.last, last.text.isEmpty { lines.removeLast() }
        let note = new(lines: lines)
        pendingOpen = note.id
        MailStore.shared.requestedTab = "notes"
    }
}
