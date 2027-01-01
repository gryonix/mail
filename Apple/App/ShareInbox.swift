import SwiftUI
import UniformTypeIdentifiers

/// Takes what the share extension left: a letter opens in the composer, a note lies among the notes.
@MainActor
enum ShareInbox {
    private static var taking = false

    static func take() async {
        guard !taking else { return }
        taking = true
        defer { taking = false }
        var note: String?
        for (dir, parcel) in await Task.detached(operation: { ShareBox.waiting() }).value {
            switch parcel.goal {
            case .letter:
                let store = MailStore.shared
                // Without a mailbox there is nobody to write from: it waits.
                guard !store.accounts.isEmpty else { continue }
                #if os(macOS)
                // One composer at a time there: the next one when this is closed and the app comes forward again.
                guard store.composing == nil else { continue }
                #endif
                await letter(parcel, dir, store)
            case .note:
                note = await Self.note(parcel, dir)
            }
            try? FileManager.default.removeItem(at: dir)
        }
        if let note, MailStore.shared.composing == nil {
            NotesStore.shared.pendingOpen = note
            MailStore.shared.requestedTab = "notes"
        }
    }

    private static func letter(_ p: SharedParcel, _ dir: URL, _ store: MailStore) async {
        let files = await Task.detached { p.files.compactMap { f in ShareBox.file(f, in: dir).map { OutgoingAttachment(filename: f.name, mimeType: f.type, data: $0) } } }.value
        let words = ([p.text] + p.links.filter { !p.text.contains($0) }).filter { !$0.isEmpty }.joined(separator: "\n")
        let request = store.letter(sharing: words, subject: p.subject, attachments: files)
        // The letter being written is not pushed aside.
        if store.composing == nil {
            store.composeAccountID = request.accountID
            store.composing = request
        } else { store.minimized.append(request) }
    }

    private static func note(_ p: SharedParcel, _ dir: URL) async -> String {
        let store = NotesStore.shared
        await store.load()
        var lines: [NoteLine] = []
        let text = p.text.components(separatedBy: .newlines)
        let first = text.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        let title = !p.subject.isEmpty ? p.subject : !first.isEmpty ? "" : p.links.first.flatMap { URL(string: $0)?.host } ?? p.files.first.map { ($0.name as NSString).deletingPathExtension } ?? ""
        if !title.isEmpty { lines.append(NoteLine(.title, title)) }
        if !p.text.isEmpty { lines += text.map { NoteLine(.body, $0) } }
        for link in p.links where !p.text.contains(link) { lines.append(NoteLine(.body, link)) }
        for f in p.files {
            guard let data = await Task.detached(operation: { ShareBox.file(f, in: dir) }).value else { continue }
            if UTType(mimeType: f.type)?.conforms(to: .image) == true, let picture = await NotePictures.add(data) { lines.append(picture) }
            else if let file = await NotePictures.add(file: data, name: f.name, ext: (f.name as NSString).pathExtension, locked: false) { lines.append(file) }
        }
        let id = store.new(lines: lines).id
        // Only then may what was shared be thrown away.
        await store.written()
        return id
    }

    #if DEBUG
    /// GM_SHARE_TEST=letter or note: something made up, as the extension would leave it.
    static func test() async {
        guard let goal = ProcessInfo.processInfo.environment["GM_SHARE_TEST"].flatMap(SharedParcel.Goal.init) else { return }
        do {
            let dir = try ShareBox.open()
            try Data("made up".utf8).write(to: dir.appending(path: "0"))
            try ShareBox.close(dir, SharedParcel(goal: goal, subject: "Shared page", text: "", links: ["https://example.com/page"], files: [.init(name: "list.txt", stored: "0", type: "text/plain")]))
            try? await Task.sleep(for: .seconds(2))
            await take()
            DebugLog.write("share test: \(goal) \(ShareBox.waiting().isEmpty ? "taken" : "STILL THERE")")
        } catch { DebugLog.write("share test: FAILED \(error)") }
    }
    #endif
}
