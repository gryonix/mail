import AppIntents
import SwiftUI
import UniformTypeIdentifiers

/// Notes from elsewhere. Apple's Notes lets no app read its notes, but it gives them to Shortcuts, as Markdown: there
/// the action "Import Notes" takes them, all at once. Files and folders of Markdown, HTML and text are read too.
@MainActor
enum NotesImport {
    struct Result: Equatable { var added = 0, there = 0, empty = 0, failed = 0 }

    /// One note before it is among the others.
    struct Item: Sendable {
        var data: Data
        var isHTML = false
        var name = ""
        var created: Date?
        var modified: Date?
        /// Where the pictures it names lie: the folder that was chosen.
        var root: URL?
        var place: URL?
    }

    static let types: [UTType] = [UTType("net.daringfireball.markdown"), .html, .plainText].compactMap(\.self)

    static func add(_ items: [Item], folder name: String? = nil) async -> Result {
        await add(items.count, folder: name) { items[$0] }
    }

    /// One after another: each is read when its turn comes and kept at once, so that what has come stays when the rest is
    /// broken off. Sixty and more read together held the app still until Shortcuts gave it up.
    static func add(_ count: Int, folder name: String? = nil, step: (Int) -> Void = { _ in }, item read: (Int) async -> Item?) async -> Result {
        let store = NotesStore.shared
        await store.load()
        // They come to the device's own notes, and are compared with those.
        store.setOwn(true)
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = name.isEmpty ? String(localized: "Импортированные заметки") : name
        // What lies in the bin does not count: such a note may be wanted again.
        var known = Set(store.alive.map(\.plainText)), out = Result(), home: String?
        for n in 0..<count {
            if Task.isCancelled { break }
            defer { step(n + 1) }
            await Task.yield()
            guard let item = await read(n), let text = text(item.data) else { out.failed += 1; continue }
            let (lines, files) = await lines(text, item)
            var note = Note(lines: lines)
            guard !note.isEmpty else { out.empty += 1; store.dropFiles(files); continue }
            guard known.insert(note.plainText).inserted else { out.there += 1; store.dropFiles(files); continue }
            // The folder is made with the first note that goes into it.
            if home == nil {
                home = (store.shownFolders.first { $0.filter == nil && $0.parent == nil && $0.name.caseInsensitiveCompare(title) == .orderedSame } ?? store.addFolder(title)).id
            }
            note.folder = home!
            note.modified = item.modified ?? item.created ?? .now
            note.created = item.created ?? note.modified
            store.add(note)
            out.added += 1
        }
        return out
    }

    private static func text(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16) }
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
        return text.map { $0.hasPrefix("\u{FEFF}") ? String($0.dropFirst()) : $0 }
    }

    /// The lines, and the files of the pictures that were kept for them.
    private static func lines(_ text: String, _ item: Item) async -> ([NoteLine], [String]) {
        var lines: [NoteLine] = [], files: [String] = []
        func keep(_ picture: Data) async {
            guard let line = await NotePictures.add(picture), let file = line.file else { return }
            files.append(file)
            lines.append(line)
        }
        if item.isHTML {
            var pictures: [Data] = []
            for line in NoteHTML.read(text, picture: { data, _ in pictures.append(data); return "\(pictures.count - 1)" }) {
                if line.kind == .picture, let i = line.file.flatMap(Int.init), pictures.indices.contains(i) { await keep(pictures[i]) } else { lines.append(line) }
            }
        } else {
            var part: [String] = []
            func flush() { if !part.isEmpty { lines += NoteMarkdown.read(part.joined(separator: "\n")); part = [] } }
            for raw in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
                if let picture = picture(raw, item) { flush(); await keep(picture) } else { part.append(raw) }
            }
            flush()
        }
        while let first = lines.first, first.text.isEmpty, !first.kind.isBlock { lines.removeFirst() }
        while let last = lines.last, last.text.isEmpty, !last.kind.isBlock { lines.removeLast() }
        // As in Apple's Notes the first words are the title. A note of pictures only is called as its file is.
        if lines.first?.kind == .body { lines[0].kind = .title } else if lines.first?.kind.isBlock == true, !item.name.isEmpty { lines.insert(NoteLine(.title, item.name), at: 0) }
        return (lines, files)
    }

    /// The bytes of a line that is nothing but a picture. Only from the folder the person chose, never from the network.
    private static func picture(_ line: String, _ item: Item) -> Data? {
        let line = line.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("!["), line.hasSuffix(")"), let at = line.range(of: "](") else { return nil }
        let link = line[at.upperBound...].dropLast().trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        guard let root = item.root, let place = item.place, !link.contains("://"), let path = link.removingPercentEncoding else { return nil }
        let file = place.deletingLastPathComponent().appending(path: path).standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(root.standardizedFileURL.resolvingSymlinksInPath().path + "/") else { return nil }
        return try? Data(contentsOf: file)
    }

    // MARK: Files

    /// The notes in these files and folders.
    nonisolated static func read(_ urls: [URL]) async -> [Item] {
        await Task.detached(priority: .userInitiated) {
            urls.flatMap { url -> [Item] in
                let open = url.startAccessingSecurityScopedResource()
                defer { if open { url.stopAccessingSecurityScopedResource() } }
                guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return item(url, root: nil).map { [$0] } ?? [] }
                let all = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])?.compactMap { $0 as? URL } ?? []
                return all.sorted { $0.path < $1.path }.compactMap { item($0, root: url) }
            }
        }.value
    }

    private nonisolated static func item(_ url: URL, root: URL?) -> Item? {
        let ext = url.pathExtension.lowercased()
        guard ["md", "markdown", "txt", "html", "htm"].contains(ext), let data = try? Data(contentsOf: url) else { return nil }
        let dates = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return Item(data: data, isHTML: ext.hasPrefix("htm"), name: url.deletingPathExtension().lastPathComponent, created: dates?.creationDate, modified: dates?.contentModificationDate, root: root, place: url)
    }
}

/// In Shortcuts, after "Find Notes": every note it found comes in.
@available(iOS 27, macOS 27, *)
struct ImportNotesIntent: LongRunningIntent {
    static let title: LocalizedStringResource = "Импортировать заметки"
    static let description = IntentDescription("Добавляет в приложение заметки из «Заметок» или из файлов. Поставьте это действие после «Найти заметки». Те, что уже есть, второй раз не добавляются.", categoryName: "Заметки")

    /// Texts, not files: given a list of notes for a list of files, Shortcuts (iOS 27.0) waits for ever and never starts the
    /// app (tried 2026-12-28 with 67 made-up notes of another app). As texts they come at once, as Markdown, and a locked
    /// one does not hold up the others.
    @Parameter(title: "Заметки", inputConnectionBehavior: .connectToPreviousIntentResult) var notes: [String]
    @Parameter(title: "Папка") var folder: String?
    @Parameter(title: "Дата создания") var created: Date?

    static var parameterSummary: some ParameterSummary {
        Summary("Импортировать \(\.$notes)") { \.$folder; \.$created }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let notes = notes, folder = folder, created = created, progress = progress
        DebugLog.write("notes import: \(notes.count) from Shortcuts")
        progress.totalUnitCount = Int64(notes.count)
        // Without this the system gives an action half a minute.
        let done = try await performBackgroundTask { @MainActor in
            let done = await NotesImport.add(notes.count, folder: folder, step: { progress.completedUnitCount = Int64($0) }) { n in
                let start = notes[n].prefix(200).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return NotesImport.Item(data: Data(notes[n].utf8), isHTML: start.hasPrefix("<!doctype html") || start.hasPrefix("<html"), created: created)
            }
            await NotesStore.shared.written()
            return done
        }
        DebugLog.write("notes import: \(done.added) added, \(done.there) there, \(done.empty) without words, \(done.failed) failed")
        return .result(dialog: IntentDialog(stringLiteral: done.said.replacingOccurrences(of: "\n", with: " · ")))
    }
}

extension NotesImport.Result {
    var said: String {
        var out = [String(localized: "Импортировано заметок: \(added)")]
        if there > 0 { out.append(String(localized: "Уже были: \(there)")) }
        if empty > 0 { out.append(String(localized: "Без текста: \(empty). «Команды» не отдают закрытые заметки и заметки только из картинок или рисунков.")) }
        if failed > 0 { out.append(String(localized: "Не добавлено: \(failed).")) }
        return out.joined(separator: "\n")
    }
}

/// How the notes come here, and the button for files.
struct NotesImportPage: View {
    @State private var picking = false
    @State private var busy = false
    @State private var done: NotesImport.Result?
    #if os(macOS)
    @State private var taken: NotesFromMac.Result?
    @State private var refusal: String?
    @State private var progress: Double?
    #endif
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            Form {
                #if os(macOS)
                Section {
                    Button { Task { await takeAll() } } label: {
                        HStack {
                            Label("Взять всё из «Заметок»", systemImage: "note.text.badge.plus")
                            if let progress { Spacer(); ProgressView(value: progress).frame(width: 90) }
                        }
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("notes.import.mac")
                    if let taken { Label(said(taken), systemImage: "checkmark.circle.fill") }
                    if let refusal { Label(refusal, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                } header: { Text("Из «Заметок» Apple") } footer: {
                    Text("Все заметки сразу: с картинками, датами и папками. macOS один раз спросит разрешение. В «Заметках» ничего не меняется, а на iPhone и iPad они придут через синхронизацию. Защищённые заметки сначала разблокируйте.")
                }
                #endif
                // Before 27 there is no type of file by which Notes could hand over Markdown.
                if #available(iOS 27, macOS 27, *) {
                    Section {
                        step(1, "Откройте «Команды» и создайте новую команду.")
                        step(2, "Добавьте действие «Найти заметки» приложения «Заметки».")
                        step(3, "Добавьте после него действие «Импортировать заметки» этого приложения и запустите команду.")
                        Button { openURL(URL(string: "shortcuts://create-shortcut")!) } label: { Label("Открыть «Команды»", systemImage: "square.stack.3d.up") }
                            .accessibilityIdentifier("notes.import.shortcuts")
                    } header: { Text("Через «Команды»") } footer: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Apple не даёт приложениям читать «Заметки» напрямую, только через «Команды». Папки, даты, а также некоторые вложения при этом не переносятся. Сами заметки в «Заметках» не меняются.")
                            Text("Если «Команды» пишут, что передавать столько заметок нельзя, разрешите это в «Настройки» → «Приложения» → «Команды» → «Дополнения». Защищённые заметки сначала разблокируйте в «Заметках» Apple.")
                        }
                    }
                }
                Section {
                    Button { picking = true } label: {
                        HStack {
                            Label("Выбрать файлы или папку", systemImage: "folder")
                            if busy { Spacer(); ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("notes.import.files")
                } header: { Text("Из файлов") } footer: { Text("Подходят файлы Markdown, HTML и обычный текст.") }
                if let done {
                    Section { Label(done.said, systemImage: done.added > 0 ? "checkmark.circle.fill" : "info.circle").accessibilityIdentifier("notes.import.done") }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Импортировать заметки")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(role: .close) { dismiss() } } }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: NotesImport.types + [.folder], allowsMultipleSelection: true) { r in
            if case .success(let urls) = r { Task { await take(urls) } }
        }
        #if os(macOS)
        .frame(width: 460, height: 520)
        #endif
        #if DEBUG
        .task { if let path = UITest.notes { await take([URL(filePath: path)]) } }
        #endif
    }

    #if os(macOS)
    private func takeAll() async {
        (busy, taken, refusal, progress) = (true, nil, nil, 0)
        do {
            let r = try await NotesFromMac.run { n, all in withAnimation(Motion.smooth) { progress = Double(n) / Double(max(all, 1)) } }
            Haptics.play(.success)
            withAnimation(Motion.smooth) { taken = r }
        } catch NotesFromMac.Problem.refused {
            refusal = String(localized: "Нет разрешения. Включите его в «Системных настройках» → «Конфиденциальность и безопасность» → «Автоматизация».")
        } catch { refusal = String(localized: "«Заметки» не ответили. Откройте их и попробуйте ещё раз.") }
        (busy, progress) = (false, nil)
    }

    private func said(_ r: NotesFromMac.Result) -> String {
        var out = [String(localized: "Импортировано заметок: \(r.added)")]
        if r.filled > 0 { out.append(String(localized: "Дополнено картинками: \(r.filled)")) }
        if r.there > 0 { out.append(String(localized: "Уже были: \(r.there)")) }
        if r.locked > 0 { out.append(String(localized: "Защищённых пропущено: \(r.locked)")) }
        if r.left > 0 { out.append(String(localized: "Вложений не перенесено (PDF, звук, видео): \(r.left)")) }
        if r.failed > 0 { out.append(String(localized: "Не добавлено: \(r.failed).")) }
        return out.joined(separator: "\n")
    }
    #endif

    private func step(_ n: Int, _ text: LocalizedStringKey) -> some View {
        Label { Text(text) } icon: { Image(systemName: "\(n).circle.fill").foregroundStyle(Color.notes) }
    }

    private func take(_ urls: [URL]) async {
        busy = true
        let result = await NotesImport.add(await NotesImport.read(urls))
        busy = false
        Haptics.play(result.added > 0 ? .success : .failure)
        withAnimation(Motion.smooth) { done = result }
    }
}
