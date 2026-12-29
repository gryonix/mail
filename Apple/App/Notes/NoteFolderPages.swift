import SwiftUI

/// The folders as they lie in each other, to choose one of them.
private struct NoteFolderTree: View {
    /// What must not be chosen: a folder does not go into itself.
    var without: Set<String> = []
    let choose: (String) -> Void
    @State private var store = NotesStore.shared

    private func rows(_ of: String? = nil, _ depth: Int = 0) -> [(folder: NoteFolder, depth: Int)] {
        store.children(of).filter { $0.filter == nil && !without.contains($0.id) }.flatMap { [($0, depth)] + rows($0.id, depth + 1) }
    }

    var body: some View { ForEach(rows(), id: \.folder.id) { r in NoteFolderRow(name: r.folder.name, depth: r.depth) { choose(r.folder.id) } } }
}

private struct NoteFolderRow: View {
    let name: String
    var depth = 0
    let choose: () -> Void
    var body: some View {
        Button(action: choose) {
            Label { Text(name).foregroundStyle(.primary) } icon: { Image(systemName: "folder").foregroundStyle(Color.notes) }
                .padding(.leading, CGFloat(depth) * 22)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Where a note is to go.
struct NoteMover: View {
    /// A locked note cannot go into a mailbox.
    var locked = false
    let move: (String) -> Void
    @State private var store = NotesStore.shared
    @State private var form: NoteFolderForm.Start?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if store.ownOn {
                    Section(store.homeName) {
                        Button { form = .new(in: nil) } label: { Label("Новая папка", systemImage: "folder.badge.plus") }
                        NoteFolderRow(name: String(localized: "Заметки")) { move(NoteFolder.first) }
                        NoteFolderTree(choose: move)
                    }
                }
                if !locked {
                    ForEach(store.mailAccounts, id: \.id) { account in
                        Section(MailStore.shared.name(of: account)) { NoteFolderRow(name: String(localized: "Заметки")) { move(NoteFolder.mail(account.id)) } }
                    }
                }
            }
            .navigationTitle("Выберите папку")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { dismiss() }.tint(.primary) } }
            .sheet(item: $form) { NoteFolderForm(start: $0, made: move) }
        }
        .tint(.notes)
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(minWidth: 320, minHeight: 360)
        #endif
    }
}

/// Where a folder is to go: into another one, or to the top.
struct NoteFolderMover: View {
    let folder: NoteFolder
    let move: (String?) -> Void
    @State private var store = NotesStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                NoteFolderRow(name: store.homeName) { move(nil) }
                NoteFolderTree(without: [folder.id], choose: move)
            }
            .navigationTitle("Переместить папку")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { dismiss() }.tint(.primary) } }
        }
        .tint(.notes)
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(minWidth: 320, minHeight: 360)
        #endif
    }
}

/// A new folder or a new name; a smart folder with what it looks for.
struct NoteFolderForm: View {
    enum Start: Identifiable {
        case new(in: String?), edit(NoteFolder)
        var id: String { switch self { case .new(let p): "new" + (p ?? ""); case .edit(let f): f.id } }
    }

    let start: Start
    /// For a note that goes into the new folder at once: only a plain folder will do.
    var made: ((String) -> Void)?
    @State private var store = NotesStore.shared
    @State private var name = ""
    @State private var smart = false
    @State private var filter = NoteFilter()
    @Environment(\.dismiss) private var dismiss
    @FocusState private var here: Bool

    private var old: NoteFolder? { if case .edit(let f) = start { f } else { nil } }
    private var clean: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Название", text: $name).focused($here).onSubmit { if ready { save() } }.accessibilityIdentifier("notes.folderName") }
                if smart { filters } else if old == nil && made == nil {
                    Section { Button { withAnimation(Motion.smooth) { smart = true } } label: { Label("Преобразовать в смарт-папку", systemImage: "gearshape") } } footer: {
                        Text("Смарт-папка сама собирает заметки по тегам и другим признакам. Сами заметки остаются в своих папках.")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(old == nil ? (smart ? "Новая смарт-папка" : "Новая папка") : smart ? "Изменить смарт-папку" : "Переименовать папку")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { dismiss() }.tint(.primary) }
                ToolbarItem(placement: .confirmationAction) { Button(role: .confirm, action: save).disabled(!ready) }
            }
        }
        .tint(.notes)
        .onAppear {
            if let old { name = old.name; filter = old.filter ?? NoteFilter(); smart = old.filter != nil }
            here = !smart
        }
        #if os(macOS)
        .frame(width: 440, height: smart ? 560 : 240)
        #endif
    }

    private var ready: Bool { !clean.isEmpty && (!smart || !filter.isEmpty) }

    private func save() {
        withAnimation(Motion.smooth) {
            switch start {
            case .new(let parent):
                let id = store.addFolder(clean, in: parent, filter: smart ? filter : nil).id
                made?(id)
            case .edit(let f): store.change(f.id) { $0.name = clean; if smart { $0.filter = filter } }
            }
        }
        dismiss()
    }

    // MARK: What it looks for

    @ViewBuilder private var filters: some View {
        Section {
            Picker("Заметка подходит под", selection: Binding(get: { filter.any == true }, set: { filter.any = $0 ? true : nil })) {
                Text("Все фильтры").tag(false)
                Text("Любой фильтр").tag(true)
            }
        }
        Section {
            NavigationLink {
                NoteTagChoice(filter: $filter)
            } label: { LabeledContent { Text((filter.tags ?? []).map { "#" + $0 }.joined(separator: " ")).lineLimit(1) } label: { Label("Теги", systemImage: "number") } }
            choice("Дата создания", "calendar.badge.plus", $filter.created, NoteFilter.When.allCases) { $0.name }
            choice("Дата изменения", "calendar", $filter.edited, NoteFilter.When.allCases) { $0.name }
            choice("Перечни", "checklist", $filter.checks, NoteFilter.Checks.allCases) { $0.name }
            choice("Вложения", "paperclip", $filter.things, NoteFilter.Things.allCases) { $0.name }
            NavigationLink { NoteFolderChoice(filter: $filter) } label: {
                LabeledContent { Text((filter.folders ?? []).map { store.name(of: $0) }.joined(separator: ", ")).lineLimit(1) } label: { Label("Папки", systemImage: "folder") }
            }
            choice("Закреплённые заметки", "pin", $filter.pinned, [true, false]) { $0 ? String(localized: "Закреплённые") : String(localized: "Не закреплённые") }
            choice("Защищённые заметки", "lock", $filter.locked, [true, false]) { $0 ? String(localized: "Защищённые") : String(localized: "Не защищённые") }
        } header: { Text("Выберите фильтры") } footer: {
            if !filter.isEmpty {
                let n = store.alive.count { store.fits($0, filter) }
                Text("Заметок: \(n)").contentTransition(.numericText()).animation(Motion.smooth, value: n)
            }
        }
    }

    private func choice<T: Hashable>(_ title: LocalizedStringKey, _ symbol: String, _ value: Binding<T?>, _ all: [T], _ name: @escaping (T) -> String) -> some View {
        Picker(selection: value) {
            Text("Выкл.").tag(T?.none)
            Divider()
            ForEach(all, id: \.self) { Text(name($0)).tag(T?.some($0)) }
        } label: { Label(title, systemImage: symbol) }
    }
}

private struct NoteTagChoice: View {
    @Binding var filter: NoteFilter
    @State private var typed = ""

    var body: some View {
        let chosen = filter.tags ?? [], all = Array(Set(NotesStore.shared.allTags + chosen)).sorted()
        Form {
            Section {
                Picker("Теги", selection: Binding(get: { filter.anyTag == true }, set: { filter.anyTag = $0 ? true : nil })) {
                    Text("Все выбранные теги").tag(false)
                    Text("Любой выбранный тег").tag(true)
                }
            }
            Section("Выберите теги") {
                ForEach(all, id: \.self) { t in
                    Button { flip(t) } label: {
                        HStack { Text(verbatim: "#" + t).foregroundStyle(.primary); Spacer(); if chosen.contains(t) { Image(systemName: "checkmark").foregroundStyle(Color.notes).fontWeight(.semibold) } }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                TextField("Новый тег", text: $typed).autocorrectionDisabled().onSubmit {
                    let t = typed.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).replacingOccurrences(of: " ", with: "-").lowercased()
                    if !t.isEmpty && !chosen.contains(t) { flip(t) }
                    typed = ""
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Теги")
        .inlineNavigationTitle()
    }

    private func flip(_ t: String) {
        Haptics.play(.selection)
        var all = filter.tags ?? []
        if let i = all.firstIndex(of: t) { all.remove(at: i) } else { all.append(t) }
        filter.tags = all.isEmpty ? nil : all
    }
}

/// Tags for several notes at once: a touch gives a tag to all of them, or takes it from all.
struct NoteTagSheet: View {
    let ids: [String]
    let done: () -> Void
    @State private var store = NotesStore.shared
    @State private var typed = ""
    @State private var changed = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let notes = ids.compactMap { store.notes[$0] }.filter { !$0.isLocked }
        NavigationStack {
            Form {
                Section {
                    TextField("Новый тег", text: $typed).autocorrectionDisabled().submitLabel(.done).onSubmit(add)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                }
                if !store.allTags.isEmpty {
                    Section("Все теги") {
                        NoteFlow(spacing: 8) {
                            ForEach(store.allTags, id: \.self) { t in
                                let count = notes.count { store.tags(of: $0).contains(t) }, on = !notes.isEmpty && count == notes.count
                                Button {
                                    Haptics.play(.selection); changed = true
                                    withAnimation(Motion.smooth) { if on { store.take(tag: t, from: ids) } else { store.add(tag: t, to: ids) } }
                                } label: {
                                    Text(verbatim: "#" + t).font(.subheadline.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 7)
                                        .foregroundStyle(on ? Color.black : .primary)
                                        .background(on ? AnyShapeStyle(Color.notes) : AnyShapeStyle(Color.primary.opacity(0.08)), in: .capsule)
                                        // Some of the notes have it.
                                        .overlay { if count > 0 && !on { Capsule().strokeBorder(Color.notes, lineWidth: 1.5) } }
                                }
                                .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Теги").inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(role: .confirm) { add(); dismiss(); if changed { done() } }.tint(.notes)
                }
            }
        }
        .presentationDetents([.medium, .large])
        #if os(macOS)
        .frame(width: 420, height: 360)
        #endif
    }

    private func add() {
        guard !typed.trimmed.isEmpty else { return }
        changed = true
        withAnimation(Motion.smooth) { store.add(tag: typed, to: ids) }
        typed = ""
    }
}

private struct NoteFolderChoice: View {
    @Binding var filter: NoteFilter
    @State private var store = NotesStore.shared

    var body: some View {
        Form {
            row(NoteFolder.first, String(localized: "Заметки"))
            ForEach(store.shownFolders.filter { $0.filter == nil }) { row($0.id, $0.name) }
        }
        .formStyle(.grouped)
        .navigationTitle("Папки")
        .inlineNavigationTitle()
    }

    private func row(_ id: String, _ name: String) -> some View {
        Button {
            Haptics.play(.selection)
            var all = filter.folders ?? []
            if let i = all.firstIndex(of: id) { all.remove(at: i) } else { all.append(id) }
            filter.folders = all.isEmpty ? nil : all
        } label: {
            HStack { Label(name, systemImage: "folder").foregroundStyle(.primary); Spacer(); if filter.folders?.contains(id) == true { Image(systemName: "checkmark").foregroundStyle(Color.notes).fontWeight(.semibold) } }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

extension NoteFilter.When {
    var name: String {
        switch self {
        case .today: String(localized: "Сегодня")
        case .yesterday: String(localized: "Вчера")
        case .week: String(localized: "Предыдущие 7 дней")
        case .month: String(localized: "Предыдущие 30 дней")
        case .months3: String(localized: "Последние 3 месяца")
        case .year: String(localized: "Последний год")
        }
    }
}
extension NoteFilter.Checks {
    var name: String {
        switch self {
        case .any: String(localized: "С перечнями")
        case .open: String(localized: "С неотмеченными пунктами")
        case .done: String(localized: "С отмеченными пунктами")
        }
    }
}
extension NoteFilter.Things {
    var name: String {
        switch self {
        case .any: String(localized: "Любые вложения")
        case .pictures: String(localized: "Фото и видео")
        case .scans: String(localized: "Отсканированное")
        case .drawings: String(localized: "Рисунки")
        case .files: String(localized: "Документы")
        case .audio: String(localized: "Аудио")
        case .tables: String(localized: "Таблицы")
        case .links: String(localized: "Сайты")
        }
    }
}
