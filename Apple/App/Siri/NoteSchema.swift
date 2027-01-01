import AppIntents
import Foundation
import UniformTypeIdentifiers

// The notes as Apple's schema of a notes app has them. Of a locked note Siri is told the title and nothing else, also
// while the notes are open: what it is told may be said aloud.

@available(iOS 27.0, macOS 27.0, *)
@AppEntity(schema: .notes.account)
struct SiriNoteAccount {
    static let defaultQuery = SiriNoteAccountQuery()

    /// Empty for the notes of the device's own.
    let id: String
    var name: String

    @MainActor init(id: String) {
        self.id = id
        name = id.isEmpty ? NotesStore.shared.homeName : NotesStore.shared.name(of: NoteFolder.mail(id))
    }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

    struct SiriNoteAccountQuery: EntityQuery {
        func entities(for ids: [String]) async throws -> [SiriNoteAccount] { await all().filter { ids.contains($0.id) } }
        func suggestedEntities() async throws -> [SiriNoteAccount] { await all() }
        @MainActor private func all() async -> [SiriNoteAccount] {
            let store = await NoteSiri.store()
            return ((store.ownOn ? [""] : []) + store.mailAccounts.map(\.id)).map(SiriNoteAccount.init(id:))
        }
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppEntity(schema: .notes.folder)
struct SiriNoteFolder {
    static let defaultQuery = SiriNoteFolderQuery()

    let id: String
    var name: String
    var parentFolder: SiriNoteFolder?
    var account: SiriNoteAccount?

    @MainActor init(id: String, depth: Int = 0) {
        self.id = id
        name = NotesStore.shared.name(of: id)
        parentFolder = depth > 8 ? nil : NotesStore.shared.folder(id)?.parent.flatMap(NotesStore.shared.folder).map { SiriNoteFolder(id: $0.id, depth: depth + 1) }
        account = SiriNoteAccount(id: NoteFolder.account(id) ?? "")
    }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)", image: .init(systemName: "folder")) }

    struct SiriNoteFolderQuery: EntityStringQuery {
        func entities(for ids: [String]) async throws -> [SiriNoteFolder] { await all().filter { ids.contains($0.id) } }
        func suggestedEntities() async throws -> [SiriNoteFolder] { await all() }
        func entities(matching string: String) async throws -> [SiriNoteFolder] { await all().filter { $0.name.localizedStandardContains(string) } }
        /// Without the smart ones: nothing can be put into those.
        @MainActor private func all() async -> [SiriNoteFolder] {
            let store = await NoteSiri.store()
            let own = store.ownOn ? [NoteFolder.first] + store.shownFolders.filter { $0.filter == nil && $0.id != NoteFolder.first }.map(\.id) : []
            return (own + store.mailAccounts.map { NoteFolder.mail($0.id) }).map { SiriNoteFolder(id: $0) }
        }
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppEntity(schema: .notes.note)
struct SiriNote: IndexedEntity {
    static let defaultQuery = SiriNoteQuery()

    let id: String
    var name: AttributedString
    var content: AttributedString?
    var attachments: [IntentFile]
    var isPinned: Bool
    var creationDate: Date?
    var modificationDate: Date?
    var folder: SiriNoteFolder?
    var isLocked: Bool

    @MainActor init(_ n: Note) {
        id = n.id
        isLocked = n.isLocked
        name = AttributedString(n.title)
        content = n.isLocked ? nil : AttributedString(String(n.plainText.prefix(NoteSiri.most)))
        attachments = []
        isPinned = n.pinned
        creationDate = n.created
        modificationDate = n.modified
        folder = SiriNoteFolder(id: NotesStore.shared.home(of: n))
    }

    var displayRepresentation: DisplayRepresentation {
        let title = SiriTalk.plain(name)
        return DisplayRepresentation(title: "\(title.isEmpty ? String(localized: "Новая заметка") : title)", subtitle: "\(folder?.name ?? "")", image: .init(systemName: isLocked ? "lock" : "note.text"))
    }

    struct SiriNoteQuery: EntityStringQuery {
        func entities(for ids: [String]) async throws -> [SiriNote] {
            let store = await NoteSiri.store()
            return await store.alive.filter { ids.contains($0.id) }.asyncEntities()
        }
        func suggestedEntities() async throws -> [SiriNote] { await Array(NoteSiri.store().list(nil, order: .edited).prefix(30)).asyncEntities() }
        func entities(matching string: String) async throws -> [SiriNote] { await Array(NoteSiri.store().search(string).prefix(30)).asyncEntities() }
    }
}

@available(iOS 27.0, macOS 27.0, *)
private extension [Note] {
    @MainActor func asyncEntities() async -> [SiriNote] { map(SiriNote.init) }
}

@MainActor
enum NoteSiri {
    /// Letters of one note that are handed over.
    nonisolated static let most = 20_000

    static func store() async -> NotesStore {
        if MailStore.shared.allAccounts.isEmpty { MailStore.shared.loadAccounts() }
        await NotesStore.shared.load()
        return NotesStore.shared
    }

    static func note(_ id: String) async throws -> Note {
        guard let n = await store().alive.first(where: { $0.id == id }) else { throw SiriError(String(localized: "Ничего не найдено.")) }
        return n
    }

    /// Its words are neither shown nor changed from outside.
    static func open(_ n: Note) throws { if n.isLocked { throw SiriError(String(localized: "Эта заметка защищена паролем.")) } }

    static func lines(_ text: AttributedString?) -> [NoteLine] {
        let words = SiriTalk.plain(text)
        return words.isEmpty ? [] : NoteMarkdown.read(words)
    }

    static func pictures(_ files: [IntentFile]) async throws -> [NoteLine] {
        var out: [NoteLine] = []
        for f in files {
            guard f.type?.conforms(to: .image) == true, let line = await NotePictures.add(f.data) else { throw SiriError(String(localized: "Такие вложения здесь не хранятся.")) }
            out.append(line)
        }
        return out
    }
}

// MARK: - Actions

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .notes.createNote)
struct SiriCreateNote {
    static let title: LocalizedStringResource = "Создать заметку"

    var name: AttributedString
    var content: AttributedString?
    var attachments: [IntentFile]
    var isPinned: Bool
    var folder: SiriNoteFolder?

    @MainActor
    func perform() async throws -> some ReturnsValue<SiriNote> {
        let store = await NoteSiri.store()
        let pictures = try await NoteSiri.pictures(attachments)
        let note = store.new(in: folder?.id, lines: [NoteLine(.title, SiriTalk.plain(name))] + NoteSiri.lines(content) + pictures)
        if isPinned { store.pin(note) }
        await store.written()
        return .result(value: SiriNote(store.notes[note.id] ?? note))
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .notes.appendText)
struct SiriAppendToNote {
    static let title: LocalizedStringResource = "Дописать в заметку"

    var content: AttributedString
    var target: SiriNote

    @MainActor
    func perform() async throws -> some ReturnsValue<SiriNote> {
        let store = await NoteSiri.store(), note = try await NoteSiri.note(target.id)
        try NoteSiri.open(note)
        var new = NoteSiri.lines(content)
        // After a list the words go on as its next point.
        if let last = note.lines.last, last.kind.isList { for i in new.indices where new[i].kind == .body { new[i].kind = last.kind; new[i].indent = last.indent } }
        store.write(note.id, note.lines + new)
        store.saveNow(note.id)
        await store.written()
        return .result(value: SiriNote(store.notes[note.id] ?? note))
    }
}

@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .notes.updateNote)
struct SiriUpdateNote {
    static let title: LocalizedStringResource = "Изменить заметку"

    var target: SiriNote
    var name: AttributedString?
    var attachments: [IntentFile]?
    var isPinned: Bool?
    var folder: SiriNoteFolder?

    @MainActor
    func perform() async throws -> some ReturnsValue<SiriNote> {
        let store = await NoteSiri.store()
        var note = try await NoteSiri.note(target.id)
        if name != nil || attachments?.isEmpty == false {
            try NoteSiri.open(note)
            var lines = note.lines
            if let name {
                let title = NoteLine(.title, SiriTalk.plain(name))
                if let i = lines.firstIndex(where: { !$0.text.isEmpty && !$0.kind.isBlock }) { lines[i] = title } else { lines.insert(title, at: 0) }
            }
            lines += try await NoteSiri.pictures(attachments ?? [])
            store.write(note.id, lines)
            store.saveNow(note.id)
        }
        if let isPinned, isPinned != note.pinned { store.pin(note) }
        if let to = folder?.id, to != store.home(of: note) {
            let before = Set(store.notes.keys)
            store.move([note.id], to: to)
            // Between iCloud and a mailbox it is written anew, under another id.
            if let new = store.notes.values.first(where: { !before.contains($0.id) }) { note = new }
        }
        await store.written()
        return .result(value: SiriNote(store.notes[note.id] ?? note))
    }
}

@available(iOS 27.0, macOS 27.0, *)
struct ReadNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Прочитать заметку"

    @Parameter(title: "Заметка") var note: SiriNote

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let found = try await NoteSiri.note(note.id)
        try NoteSiri.open(found)
        return .result(value: found.plainText, dialog: "\(String(found.lines.map(\.words).filter { !$0.isEmpty }.joined(separator: "\n").prefix(1500)))")
    }
}

@available(iOS 27.0, macOS 27.0, *)
struct OpenNoteIntent: OpenIntent {
    static let title: LocalizedStringResource = "Показать заметку"
    static let supportedModes: IntentModes = .foreground

    @Parameter(title: "Заметка") var target: SiriNote

    @MainActor
    func perform() async throws -> some IntentResult {
        NotesStore.shared.pendingOpen = target.id
        MailStore.shared.requestedTab = "notes"
        return .result()
    }
}
