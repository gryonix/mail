import SwiftUI
import UniformTypeIdentifiers

/// Everything that comes into the app and goes out of it, in one place, with how it is done.
struct ExchangePage: View {
    private enum Lies: Identifiable {
        case flow(ImportFlow.Kind), notes, people, choice(AppleChoicePage.Kind)
        var id: String { switch self { case .flow(let k): k.id; case .notes: "notes"; case .people: "people"; case .choice(let k): "choice." + k.rawValue } }
    }

    @Environment(\.openURL) private var openURL
    @State private var people = PeopleStore.shared
    @State private var notes = NotesStore.shared
    @State private var lies: Lies?
    @State private var busy = false
    @State private var said: String?
    @State private var everything: URL?
    @State private var noteFiles: NoteFolderFile?
    @State private var saving = false
    @State private var asking = false
    @State private var refused = false

    var body: some View {
        Form {
            Section {
                into(String(localized: "Календари"), String(localized: "iCloud, Google, календарь Apple, файлы .ics"), "calendar", .flow(.calendars))
                into(String(localized: "Напоминания"), String(localized: "Напоминания Apple, файлы .ics"), "checklist", .flow(.reminders))
                into(String(localized: "Заметки"), String(localized: "«Заметки» Apple, файлы и папки"), "note.text", .notes)
                into(String(localized: "Контакты"), String(localized: "Контакты Apple, файлы .vcf"), "person.crop.circle", .flow(.contacts))
            } header: { Text("Импорт") } footer: { Text("Сюда попадает копия, в прежнем месте ничего не меняется.") }
            Section {
                if let everything {
                    ShareLink(item: everything) { ExchangeRow(title: String(localized: "Календари и напоминания"), note: String(localized: "Один файл .ics"), symbol: "calendar", leads: false) }.buttonStyle(.plain)
                } else {
                    ExchangeRow(title: String(localized: "Календари и напоминания"), note: String(localized: "Один файл .ics"), symbol: "calendar", leads: false).opacity(0.5)
                }
                Button { Task { await exportNotes() } } label: { ExchangeRow(title: String(localized: "Заметки"), note: String(localized: "Папка с файлами Markdown и вложениями, без защищённых заметок"), symbol: "note.text", leads: false) }
                    .buttonStyle(.plain)
                    .disabled(busy || notes.alive.isEmpty)
                Button { lies = .people } label: { ExchangeRow(title: String(localized: "Контакты"), note: String(localized: "Один файл .vcf"), symbol: "person.crop.circle", leads: false) }
                    .buttonStyle(.plain)
                    .disabled(people.count(.all) == 0)
            } header: { Text("Экспорт") }
            Section {
                NavigationLink { BackupPage() } label: { ExchangeRow(title: String(localized: "Резервная копия"), note: String(localized: "Один файл под паролем"), symbol: "externaldrive", leads: false) }
                    .accessibilityIdentifier("exchange.backup")
            } footer: { Text("Возвращает то, что было удалено по ошибке, даже если удаление уже дошло до других устройств.") }
            Section {
                lasting("Календарь Apple", "calendar", CalendarStore.shared.useSystem) { on in
                    CalendarStore.shared.useSystem = on
                }
                if CalendarStore.shared.systemOn { choose("Какие календари показывать", .calendars) }
                lasting("Напоминания Apple", "checklist", RemindersStore.shared.systemListsOn) { on in
                    if on { await SystemReminders.ask() }
                    let ok = !on || SystemReminders.authorized
                    RemindersStore.shared.setSystem(on && ok)
                    refused = !ok
                }
                if RemindersStore.shared.systemListsOn, SystemReminders.authorized { choose("Какие списки показывать", .lists) }
                lasting("Контакты Apple", "person.crop.circle", people.systemOn) { on in
                    let ok = await people.setSystem(on)
                    refused = !ok
                }
            } header: {
                InfoHeader(String(localized: "Постоянный доступ"), note: String(localized: "Для импорта он не нужен: импорт копирует данные один раз. Включите, если хотите всё время видеть здесь и то, что лежит в приложениях Apple. Изменения тогда видны в обоих приложениях. Так работают и общие списки и календари iCloud: другому человеку хватает приложений Apple."))
            }
        }
        .task {
            await people.load()
            await notes.load()
            await CalendarStore.shared.ready()
            everything = await IcsTransfer.exportEverything()
        }
        .sheet(item: $lies, onDismiss: { Task { everything = await IcsTransfer.exportEverything() } }) { what in
            switch what {
            case .flow(let kind): ImportFlow(kind: kind)
            case .notes: NotesImportPage()
            case .people: PeopleAskPage(ask: .export(.all))
            case .choice(let kind): AppleChoicePage(kind: kind)
            }
        }
        .fileExporter(isPresented: $saving, document: noteFiles, contentType: .folder, defaultFilename: String(localized: "Заметки")) { r in
            noteFiles = nil
            if case .failure(let error) = r { said = error.localizedDescription }
        }
        .onChange(of: CalendarStore.shared.needsSettings) { _, on in if on { CalendarStore.shared.needsSettings = false; refused = true } }
        .alert("Нет доступа", isPresented: $refused) {
            Button("Открыть Настройки") {
                #if os(iOS)
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                #else
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy") { openURL(url) }
                #endif
            }
            Button("Отмена", role: .cancel) {}
        } message: { Text("Разрешите доступ в Настройках и включите здесь ещё раз.") }
        .alert("Импорт и экспорт", isPresented: Binding(get: { said != nil }, set: { if !$0 { said = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(said ?? "") }
    }

    private func into(_ title: String, _ note: String, _ symbol: String, _ to: Lies) -> some View {
        Button { lies = to } label: { ExchangeRow(title: title, note: note, symbol: symbol) }
            .buttonStyle(.plain)
            .accessibilityIdentifier("exchange." + to.id)
    }

    private func lasting(_ title: LocalizedStringKey, _ symbol: String, _ on: Bool, _ set: @escaping (Bool) async -> Void) -> some View {
        Toggle(isOn: Binding(get: { on }, set: { to in
            Haptics.play(.selection)
            asking = true
            Task { await set(to); asking = false }
        })) { Label(title, systemImage: symbol) }
        .disabled(asking)
    }

    private func choose(_ title: LocalizedStringKey, _ kind: AppleChoicePage.Kind) -> some View {
        Button { lies = .choice(kind) } label: {
            HStack { Label(title, systemImage: "line.3.horizontal.decrease.circle"); Spacer(); Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary) }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func exportNotes() async {
        busy = true
        noteFiles = await NoteFolderFile.all()
        busy = false
        saving = noteFiles != nil
    }
}

/// All the notes as a folder: a Markdown file for each, and what lies in them beside it.
struct NoteFolderFile: FileDocument {
    static let readableContentTypes: [UTType] = [.folder]
    let wrapper: FileWrapper

    /// Without the locked ones.
    @MainActor static func all() async -> NoteFolderFile? {
        let store = NotesStore.shared
        let notes = store.alive.filter { !$0.isLocked }.map { (LetterPrinter.fileName(.note(title: $0.title, html: "")), NotePrint.markdown($0), $0.files) }
        guard !notes.isEmpty else { return nil }
        let disk = store.disk
        let wrapper = await Task.detached(priority: .userInitiated) { () -> FileWrapper in
            var out: [String: FileWrapper] = [:], used: Set<String> = []
            for (name, text, files) in notes {
                let bare = (name as NSString).deletingPathExtension
                var at = bare, n = 2
                while !used.insert(at.lowercased()).inserted { at = "\(bare) \(n)"; n += 1 }
                out[at + ".md"] = FileWrapper(regularFileWithContents: Data(text.utf8))
                for f in files where out[f] == nil { if let data = try? Data(contentsOf: disk.picture(f)) { out[f] = FileWrapper(regularFileWithContents: data) } }
            }
            return FileWrapper(directoryWithFileWrappers: out)
        }.value
        return NoteFolderFile(wrapper)
    }

    init(_ wrapper: FileWrapper) { self.wrapper = wrapper }
    init(configuration: ReadConfiguration) throws { wrapper = configuration.file }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { wrapper }
}
