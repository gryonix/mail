import SwiftUI

/// What the list of notes shows.
enum NotePlace: Hashable, Codable {
    case all, folder(String), tags(Set<String>), deleted

    var folder: String? { if case .folder(let id) = self { id } else { nil } }

    @MainActor var title: String {
        switch self {
        case .deleted: String(localized: "Недавно удалённые")
        case .tags(let t): t.isEmpty ? String(localized: "Все теги") : t.sorted().map { "#" + $0 }.joined(separator: " ")
        // The same word as in its row; whose it is stands above that.
        case .folder(let id) where NoteFolder.account(id) != nil: String(localized: "Заметки")
        default: NotesStore.shared.name(of: folder)
        }
    }
}

/// The section "Notes", as Apple's app: the folders, the notes of one, and the note. On the iPhone one page at a
/// time, on the iPad and the Mac beside each other.
struct NotesScreen: View {
    /// Its own tab of the phone, the tab bar under it.
    var inTab = false
    private enum Step: Hashable { case place(NotePlace), note(String) }

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    // Before it is on the screen the iPhone says "regular" too, and the empty page of the iPad flashed by.
    /// Also on the inner display of an iPhone Duo.
    @AppStorage(SideBar.key) private var hasSideBar = false
    /// Folding an iPhone Duo, the system first puts the columns together itself. Pages changed in the middle of that were stuck.
    @State private var wide: Bool?
    private var split: Bool { (wide ?? (sizeClass == .regular)) && (hasSideBar || UIDevice.current.userInterfaceIdiom == .pad) }
    /// On an iPhone Duo the first column would lie over the second.
    @State private var columns: NavigationSplitViewVisibility = UIDevice.current.userInterfaceIdiom == .pad ? .all : .doubleColumn
    private var sidebar: Binding<NavigationSplitViewVisibility> { $columns }
    #else
    private var split: Bool { true }
    private var sidebar: Binding<NavigationSplitViewVisibility> { MacSidebar.shared.visibility(three: true) }
    #endif
    @State private var store = NotesStore.shared
    @State private var path: [Step] = []
    @State private var place: NotePlace? = .all
    @State private var chosen: Set<String> = []
    /// The note that was left open has been looked for.
    @State private var returned = false

    var body: some View {
        Group {
            if split {
                NavigationSplitView(columnVisibility: sidebar) {
                    NoteFolders(place: $place, beside: true, new: { new(in: nil) })
                        #if os(macOS)
                        .navigationSplitViewColumnWidth(min: MacSections.sidebar.min, ideal: MacSections.sidebar.ideal, max: MacSections.sidebar.max)
                        #endif
                } content: {
                    NoteList(place: place ?? .all, chosen: $chosen, beside: true, open: { chosen = [$0] }, new: { new(in: (place ?? .all).folder) })
                        .id(place)
                        #if os(macOS)
                        .macListColumn()
                        .navigationSplitViewColumnWidth(min: MacSections.list.min, ideal: MacSections.list.ideal, max: MacSections.list.max)
                        #else
                        .navigationSplitViewColumnWidth(min: 270, ideal: 320, max: 440)
                        #endif
                } detail: {
                    detail.frame(minWidth: 320)
                }
                .onChange(of: place) { chosen = [] }
                .onChange(of: store.ownOn) { place = .all; chosen = [] }
            } else {
                NavigationStack(path: $path) {
                    NoteFolders(place: Binding(get: { nil }, set: { if let to = $0 { path.append(.place(to)) } }), beside: false, new: { new(in: nil) })
                        .navigationDestination(for: Step.self) { step in
                            switch step {
                            case .place(let p):
                                NoteList(place: p, chosen: $chosen, beside: false, open: { path.append(.note($0)) }, new: { new(in: p.folder) })
                            case .note(let id):
                                NotePage(id: id, new: { new(in: store.notes[id].map(store.home)) }, close: { if !path.isEmpty { path.removeLast() } })
                                    .id(id)
                                    #if os(iOS)
                                    .modifier(TabBarAway())
                                    #endif
                                    .grown("note|" + id)
                            }
                        }
                }
            }
        }
        #if os(iOS)
        .modifier(SettledWidth(wide: $wide))
        #endif
        // The phone is folded or opened: the same note stays.
        .onChange(of: split) {
            if split {
                for step in path { switch step { case .place(let p): place = p; case .note(let id): Task { chosen = [id] } } }
            }
        }
        // Ready before it is folded: a path set while the pages change places left them stuck.
        .onChange(of: place) { keepPath() }
        .onChange(of: chosen) { keepPath() }
        .modifier(NotesLockQuestions())
        .task { await store.load(); await NotesMail.shared.syncAll() }
        .onChange(of: store.wantsNew) { _, on in
            guard on else { return }
            store.wantsNew = false
            new(in: split ? (place ?? .all).folder : nil)
        }
        .onChange(of: store.wish, initial: true) { _, wish in
            // The folders stand at the bottom of the stack: they are the page that asks.
            if !split && !path.isEmpty && wish != nil { path = [] }
            if case .show(let to) = wish {
                store.wish = nil
                if split { place = to } else { path = [.place(to)] }
            }
        }
        .refreshable { NotesCloud.shared.changed(); await NotesMail.shared.syncAll() }
        .onChange(of: store.pendingOpen, initial: true) { openPending() }
        .onChange(of: store.loaded) { comeBack(); openPending() }
        .modifier(WaitsForPlace(on: !store.loaded && store.pendingOpen != nil || !returned && KeptPlace.read("notes", Kept.self) != nil))
        .onAppear { comeBack() }
        .onChange(of: here) { _, now in if returned { KeptPlace.write("notes", now) } }
        .onChange(of: KeptPlace.shared.left["notes"]) { path = []; place = .all; chosen = [] }
    }

    @ViewBuilder private var detail: some View {
        if let id = chosen.first, chosen.count == 1, store.notes[id].map({ !$0.gone }) == true {
            NavigationStack {
                NotePage(id: id, new: { new(in: (place ?? .all).folder) }, close: { chosen = [] })
            }
            .id(id)
        } else if chosen.count > 1 {
            ContentUnavailableView("Выбрано: \(chosen.count)", systemImage: "square.stack")
        } else {
            ContentUnavailableView("Заметка не выбрана", systemImage: "note.text")
        }
    }

    private func new(in folder: String?) {
        Haptics.play(.tap)
        let note = store.new(in: folder)
        store.pendingWrite = true
        if split {
            if place == .deleted { place = .all }
            chosen = [note.id]
        } else if case .note = path.last {
            path[path.count - 1] = .note(note.id)
        } else {
            if path.isEmpty { path = [.place(.folder(note.folder)), .note(note.id)] } else { path.append(.note(note.id)) }
        }
    }

    private func keepPath() {
        #if os(iOS)
        guard sizeClass == .regular else { return }
        #endif
        if split { path = [.place(place ?? .all)] + (chosen.count == 1 ? chosen.map(Step.note) : []) }
    }

    /// No place: the folders themselves.
    private struct Kept: Codable, Equatable { var place: NotePlace?, note: String? }

    private var here: Kept {
        if split { return Kept(place: place ?? .all, note: chosen.count == 1 ? chosen.first : nil) }
        var out = Kept()
        for step in path { switch step { case .place(let p): out.place = p; case .note(let id): out.note = id } }
        return out
    }

    /// The folder and the note that were open when the section was last left, at the same line.
    private func comeBack() {
        guard store.loaded, !returned else { return }
        returned = true
        guard store.pendingOpen == nil, store.wish == nil, !store.wantsNew, path.isEmpty, chosen.isEmpty, var to = KeptPlace.read("notes", Kept.self), var at = to.place else { return }
        if case .folder(let id) = at {
            let there = NoteFolder.account(id).map { box in store.mailAccounts.contains { $0.id == box } } ?? (store.ownOn && (id == NoteFolder.first || store.folder(id) != nil))
            // The folder is gone: the folders on the iPhone, all the notes beside them.
            if !there { if !split { return }; at = .all; to.note = nil }
        }
        if let id = to.note, store.notes[id].map({ !$0.gone && ($0.deleted != nil) == (at == .deleted) }) != true { to.note = nil }
        if let id = to.note, let line = KeptPlace.read("noteLine", KeptPlace.Reading.self), line.note == id { KeptPlace.shared.reading = line }
        withTransaction(\.disablesAnimations, true) {
            if split {
                place = at
                if let id = to.note { Task { chosen = [id] } }
            } else { path = [.place(at)] + (to.note.map { [.note($0)] } ?? []) }
        }
    }

    private func openPending() {
        guard let id = store.pendingOpen, store.loaded, let note = store.notes[id], !note.gone else { return }
        store.pendingOpen = nil
        #if os(iOS)
        if MailStore.shared.isArriving { Arrival.still() }
        #endif
        let shown = note.account.map { box in store.mailAccounts.contains { $0.id == box } } ?? store.ownOn
        let home: NotePlace = note.deleted != nil ? .deleted : shown ? .folder(store.home(of: note)) : .all
        if split {
            place = home
            Task { chosen = [id] }
        } else if case .note(let from)? = path.last {
            // From a link in a note: back leads to that note.
            if from != id { path.append(.note(id)) }
        } else { path = [.place(home), .note(id)] }
    }
}

// MARK: - The folders

private struct NoteFolders: View {
    @Binding var place: NotePlace?
    /// The notes stand beside the folders: they have the button for a new note.
    let beside: Bool
    let new: () -> Void
    @State private var store = NotesStore.shared
    @State private var form: NoteFolderForm.Start?
    @State private var importing = false
    @State private var deleting: NoteFolder?
    @State private var moving: NoteFolder?
    @State private var tag: String?
    @State private var name = ""
    @State private var deletingTag: String?
    @AppStorage("notesOpenFolders") private var openRaw = ""
    #if os(iOS)
    @Environment(\.editMode) private var editMode
    private var editing: Bool { editMode?.wrappedValue.isEditing == true }
    #else
    private let editing = false
    #endif

    private var open: Set<String> { Set(openRaw.split(separator: ",").map(String.init)) }

    private struct Leaf: Identifiable { let folder: NoteFolder; let depth: Int; let parent: Bool; var id: String { folder.id } }

    /// The tree as rows: what lies in a closed folder is not among them.
    private func leaves(_ of: String? = nil, _ depth: Int = 0) -> [Leaf] {
        store.children(of).flatMap { f in
            let inside = store.children(f.id)
            return [Leaf(folder: f, depth: depth, parent: !inside.isEmpty)] + (open.contains(f.id) ? leaves(f.id, depth + 1) : [])
        }
    }

    @ViewBuilder private var own: some View {
        Section {
            if store.mailAccounts.isEmpty { row(.all, "Все заметки", "tray.full", store.count(nil)) }
            row(.folder(NoteFolder.first), "Заметки", "folder", store.count(NoteFolder.first)).modifier(NoteDrop(folder: NoteFolder.first))
            ForEach(leaves()) { folderRow($0) }
            .onMove(perform: move)
            if !store.deleted.isEmpty { row(.deleted, "Недавно удалённые", "trash", store.deleted.count) }
        } header: {
            Text(store.homeName)
        }
    }

    private func folderRow(_ leaf: Leaf) -> some View {
        let f = leaf.folder
        return row(.folder(f.id), LocalizedStringKey(stringLiteral: f.name), f.filter == nil ? "folder" : "gearshape", store.count(f.id), verbatim: f.name, depth: leaf.depth, parent: leaf.parent ? f.id : nil, own: f)
            .modifier(NoteDrop(folder: f.filter == nil ? f.id : nil))
            .contextMenu { menu(f) }
            .swipeActions {
                Button(role: .destructive) { ask(f) } label: { Label("Удалить", systemImage: "trash") }.tint(.red)
                if f.filter == nil { Button { moving = f } label: { Label("Переместить", systemImage: "folder") }.tint(.indigo) }
            }
    }

    @ViewBuilder private var boxes: some View {
        ForEach(store.mailAccounts, id: \.id) { account in
            Section(MailStore.shared.name(of: account)) {
                row(.folder(NoteFolder.mail(account.id)), "Заметки", "folder", store.count(NoteFolder.mail(account.id))).modifier(NoteDrop(folder: NoteFolder.mail(account.id)))
            }
        }
    }

    @ViewBuilder private func tagSection(_ tags: [String]) -> some View {
        if !tags.isEmpty {
            Section("Теги") {
                NoteFlow(spacing: 8) {
                    chip(String(localized: "Все теги"), .tags([]))
                    ForEach(tags, id: \.self) { t in
                        // Not `contextMenu`: a row of the list has only one of those, and it would be the first tag's.
                        Menu {
                            Button { name = t; tag = t } label: { Label("Переименовать тег", systemImage: "pencil") }
                            Button(role: .destructive) { deletingTag = t } label: { Label("Удалить тег", systemImage: "trash") }
                        } label: { chipLabel("#" + t, .tags([t])) } primaryAction: { if !editing { place = .tags([t]) } }
                            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                    }
                }
                .padding(.vertical, 4)
                .listRowBackground(Color.clear).listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4)).listRowSeparator(.hidden)
            }
        }
    }

    private var tree: some View {
        List(selection: $place) {
            if store.mailAccounts.count > 0 {
                Section { row(.all, "Все заметки", "tray.full", store.count(nil)) }
            }
            if store.ownOn { own }
            boxes
            if !store.ownOn {
                if store.mailAccounts.isEmpty { OwnPartOff(part: .notes) { store.setOwn(true) } }
                if !store.deleted.isEmpty { Section { row(.deleted, "Недавно удалённые", "trash", store.deleted.count) } }
            }
            tagSection(store.allTags)
        }
        .animation(Motion.smooth, value: openRaw)
        #if os(iOS)
        .listStyle(.insetGrouped)
        .safeAreaInset(edge: .bottom) {
            if !beside { HStack { Spacer(); NewNoteButton(action: new) }.padding(.horizontal, 20).padding(.bottom, 10).opacity(editing ? 0 : 1).allowsHitTesting(!editing).animation(Motion.smooth, value: editing) }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { form = .new(in: nil) } label: { Label("Новая папка", systemImage: "folder.badge.plus") }.accessibilityIdentifier("notes.newFolder")
            }
            if !store.shownFolders.isEmpty {
                BarSpace(.fixed, placement: .primaryAction)
                ToolbarItem(placement: .primaryAction) { EditButton().tint(editing ? .notes : nil) }
            }
        }
        #else
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Button { form = .new(in: nil) } label: { Label("Новая папка", systemImage: "plus.circle").labelStyle(.titleAndIcon) }
                Spacer()
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        #endif
        #if os(iOS)
        .toolbarTitle(String(localized: "Заметки"), on: !beside, otherwise: String(localized: "Папки"))
        #else
        .navigationTitle("Папки")
        #endif
        .onChange(of: store.wish, initial: true) { _, wish in
            guard let wish else { return }
            switch wish {
            case .newFolder: store.wish = nil; form = .new(in: nil)
            case .importFiles: store.wish = nil; importing = true
            // The page itself goes there.
            case .show: break
            }
        }
        .sheet(isPresented: $importing) { NotesImportPage() }
    }

    private var withPages: some View {
        tree
        .sheet(item: $form) { NoteFolderForm(start: $0) }
        .sheet(item: $moving) { f in
            NoteFolderMover(folder: f) { to in
                withAnimation(Motion.smooth) { store.move(folder: f.id, into: to); if let to { show(to) } }
                moving = nil
            }
        }
    }

    private var withTags: some View {
        withPages
        .alert("Переименовать тег", isPresented: $tag.shown()) {
            TextField("Название", text: $name)
            Button("Отмена", role: .cancel) {}
            Button("Сохранить") { if let t = tag { withAnimation(Motion.smooth) { store.rename(tag: t, to: name) } } }
        }
        .alert("Удалить тег?", isPresented: $deletingTag.shown()) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить тег", role: .destructive) { if let t = deletingTag { withAnimation(Motion.smooth) { store.delete(tag: t) } } }
        } message: { Text("Слово останется в заметках, но перестанет быть тегом.") }
    }

    var body: some View {
        withTags
        .alert(deleting.map { String(localized: "Удалить «\($0.name)»?") } ?? "", isPresented: $deleting.shown()) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить папку", role: .destructive) { if let f = deleting { remove(f) } }
        } message: { Text("Её заметки будут в «Недавно удалённых» ещё 30 дней.") }
    }

    private func show(_ id: String) { openRaw = open.union([id]).sorted().joined(separator: ",") }
    private func flip(_ id: String) { Haptics.play(.selection); openRaw = open.symmetricDifference([id]).sorted().joined(separator: ",") }

    private func chip(_ title: String, _ to: NotePlace) -> some View {
        Button { if !editing { place = to } } label: { chipLabel(title, to) }.buttonStyle(.plain)
    }

    private func chipLabel(_ title: String, _ to: NotePlace) -> some View {
        Text(title).font(.subheadline.weight(.medium)).lineLimit(1).padding(.horizontal, 12).padding(.vertical, 7)
            .foregroundStyle(place == to ? Color.black : .primary)
            .background(place == to ? AnyShapeStyle(Color.notes) : AnyShapeStyle(Color.primary.opacity(0.08)), in: .capsule).contentShape(.capsule)
    }

    private func row(_ to: NotePlace, _ title: LocalizedStringKey, _ symbol: String, _ count: Int, verbatim: String? = nil, depth: Int = 0, parent: String? = nil, own: NoteFolder? = nil) -> some View {
        #if os(iOS)
        let split = UIDevice.current.userInterfaceIdiom == .pad
        #else
        let split = true
        #endif
        return HStack(spacing: 6) {
            Button { if !editing { place = to } } label: {
                HStack(spacing: 12) {
                    Image(systemName: symbol).foregroundStyle(Color.notes).frame(width: 26)
                    Group { if let verbatim { Text(verbatim) } else { Text(title) } }.lineLimit(1).foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    if !editing { Text(count, format: .number).foregroundStyle(.secondary).monospacedDigit().transition(.opacity) }
                    if !split && parent == nil && !editing { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).allowsHitTesting(!editing)
            if editing, let own {
                Menu { menu(own) } label: { Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(Color.notes).frame(width: 34, height: 34).contentShape(Rectangle()) }
                    .buttonStyle(.plain).padding(.vertical, -6).accessibilityLabel("Ещё").transition(.opacity)
            }
            if let parent {
                Button { flip(parent) } label: {
                    Image(systemName: "chevron.right").font(.footnote.weight(.bold)).foregroundStyle(Color.notes).rotationEffect(.degrees(open.contains(parent) ? 90 : 0))
                        .frame(width: 26, height: 30).contentShape(Rectangle()).padding(.vertical, -6)
                }
                .buttonStyle(.plain).accessibilityLabel(open.contains(parent) ? "Свернуть" : "Развернуть")
            }
        }
        .padding(.leading, CGFloat(depth) * 22)
        // Only the person's own folders can be changed.
        .opacity(editing && own == nil ? 0.35 : 1)
        .tag(to)
        #if os(iOS)
        .listRowBackground(place == to ? Color.notes.opacity(0.22) : nil)
        #endif
    }

    @ViewBuilder private func menu(_ f: NoteFolder) -> some View {
        if f.filter == nil {
            Button { form = .new(in: f.id) } label: { Label("Новая папка", systemImage: "folder.badge.plus") }
            Button { moving = f } label: { Label("Переместить папку", systemImage: "folder") }
            Button { form = .edit(f) } label: { Label("Переименовать", systemImage: "pencil") }
            if store.children(f.id).isEmpty { Button { withAnimation(Motion.smooth) { store.makeSmart(f.id) } } label: { Label("Преобразовать в смарт-папку", systemImage: "gearshape") } }
        } else {
            Button { form = .edit(f) } label: { Label("Изменить смарт-папку", systemImage: "gearshape") }
        }
        Divider()
        Button(role: .destructive) { ask(f) } label: { Label("Удалить", systemImage: "trash") }
    }

    /// Put down between two rows: a brother of the one above it, or its first child when that one is open.
    private func move(_ from: IndexSet, _ to: Int) {
        let all = leaves()
        guard let i = from.first else { return }
        let me = all[i].folder
        guard let above = all[..<to].last(where: { $0.id != me.id }) else { return store.place(folder: me.id, in: nil, after: nil) }
        if above.parent && open.contains(above.id) { store.place(folder: me.id, in: above.id, after: nil) } else { store.place(folder: me.id, in: above.folder.parent, after: above.id) }
    }

    private func ask(_ f: NoteFolder) { if f.filter != nil || store.branch(f.id).allSatisfy({ store.count($0.id) == 0 }) { remove(f) } else { deleting = f } }
    private func remove(_ f: NoteFolder) {
        Haptics.play(.weighty)
        withAnimation(Motion.smooth) {
            if place == .folder(f.id) { place = .all }
            store.deleteFolder(f.id)
        }
    }
}

/// A note dropped on a folder goes into it.
private struct NoteDrop: ViewModifier {
    let folder: String?
    @State private var over = false

    func body(content: Content) -> some View {
        if let folder {
            content.dropDestination(for: String.self) { ids, _ in
                let known = ids.filter { NotesStore.shared.notes[$0] != nil }
                withAnimation(Motion.smooth) { NotesStore.shared.move(known, to: folder) }
                return !known.isEmpty
            } isTargeted: { over = $0 }
                .background(over ? Color.notes.opacity(0.25) : .clear, in: .rect(cornerRadius: 8, style: .continuous))
        } else { content }
    }
}

/// Things side by side, in as many rows as they need.
struct NoteFlow: Layout {
    var spacing: CGFloat = 8

    private func lay(_ width: CGFloat, _ views: Subviews) -> (CGSize, [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, high: CGFloat = 0, wide: CGFloat = 0, places: [CGPoint] = []
        for v in views {
            let size = v.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width { x = 0; y += high + spacing; high = 0 }
            places.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            high = max(high, size.height)
            wide = max(wide, x - spacing)
        }
        return (CGSize(width: wide, height: y + high), places)
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (size, _) = lay(proposal.width ?? 320, subviews)
        return CGSize(width: proposal.width ?? size.width, height: size.height)
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (v, p) in zip(subviews, lay(b.width, subviews).1) { v.place(at: CGPoint(x: b.minX + p.x, y: b.minY + p.y), proposal: ProposedViewSize(width: b.width, height: nil)) }
    }
}

/// The square with the pencil, on glass, low on the right as in Apple's Notes.
struct NewNoteButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            // The pencil pulls the symbol to the lower left: set as in Mail (`MessageList`).
            Image(systemName: "square.and.pencil").resizable().scaledToFit().fontWeight(.medium).frame(width: 22, height: 22).offset(x: 1.5, y: -1.5)
                .frame(width: 50, height: 50).contentShape(.circle)
        }
        .buttonStyle(.plain)
        .frosted(.regular.interactive(), in: .circle)
        .accessibilityLabel("Новая заметка")
        .accessibilityIdentifier("note.new")
    }
}

// MARK: - The notes of one place

struct NoteList: View {
    let place: NotePlace
    @Binding var chosen: Set<String>
    /// The note opens beside the list.
    let beside: Bool
    let open: (String) -> Void
    let new: () -> Void

    #if os(macOS)
    @Environment(\.sectionShown) private var sectionShown
    #endif
    @State private var store = NotesStore.shared
    @AppStorage("notesOrder") private var orderRaw = NotesStore.Order.edited.rawValue
    @AppStorage("notesTurned") private var allTurned = false
    @AppStorage("notesByDate") private var allByDate = true
    @AppStorage("notesAnyTag") private var anyTag = false
    @AppStorage("notesGallery") private var gallery = false
    private var query: String { store.query }
    @State private var picking = false
    @State private var picked: Set<String> = []
    @State private var moving: [String]?
    @State private var emptying = false
    /// Asked about before they go for good.
    @State private var lost: [String]?
    /// Deleted last: Command-Z brings them back.
    @State private var undone: [String] = []
    /// How many of the chosen ones could not be locked.
    @State private var unlockable: Int?

    @State private var attachments = false
    @State private var importing = false
    @State private var tagging: [String]?
    @State private var form: NoteFolderForm.Start?
    @State private var movingFolder: NoteFolder?
    @State private var tags: Set<String> = []
    /// Chosen among the suggestions of the search field.
    @State private var kinds: [NoteKind] = []

    /// The folder this list shows, when it is one of the person's own.
    private var folder: NoteFolder? { place.folder.flatMap(store.folder) }
    private var order: NotesStore.Order { _ = orderRaw; return store.order(in: place.folder) }
    private var byDate: Bool { folder?.byDate ?? allByDate }
    private var turned: Bool { folder?.turned ?? allTurned }
    private var isTags: Bool { if case .tags = place { true } else { false } }

    private var notes: [Note] {
        kinds.isEmpty ? found : found.filter { n in kinds.allSatisfy { $0.has(n) } }
    }
    /// Of the chosen ones those that are seen: a search may hide some.
    private var seen: [String] { notes.map(\.id).filter(chosen.contains) }
    private var searching: Bool { !query.isEmpty || !kinds.isEmpty }

    private var found: [Note] {
        if place == .deleted { return store.deleted }
        let words = query.trimmingCharacters(in: .whitespaces)
        if isTags {
            let all = store.notes(tags, any: anyTag, order: order, turned: turned), parts = words.split(separator: " ").map(String.init)
            return parts.isEmpty ? all : all.filter { $0.has(parts) }
        }
        return words.isEmpty ? store.list(place.folder, order: order, turned: turned) : store.search(words, in: place.folder)
    }

    var body: some View {
        let all = notes
        paged(framed(all), all)
        .sheet(item: $form) { NoteFolderForm(start: $0) }
        .sheet(item: $movingFolder) { f in NoteFolderMover(folder: f) { store.move(folder: f.id, into: $0); movingFolder = nil } }
        .sheet(isPresented: $tagging.shown()) { NoteTagSheet(ids: tagging ?? []) { stopPicking() } }
    }

    @ViewBuilder private func framed(_ all: [Note]) -> some View {
        let groups = groups(all)
        Group {
            if gallery && place != .deleted { gallery(groups) } else { list(groups) }
        }
        #if os(macOS)
        .onDeleteCommand { askToRemove(seen) }
        .macKeys("notes", [chosen, Set(all.map(\.id)), Set(undone)]) {
            var a = MacKeys.Actions()
            if !seen.isEmpty { a.delete = { askToRemove(seen) } }
            a.selectAll = { gallery = false; chosen = Set(notes.map(\.id)) }
            if seen.count == 1, let note = store.notes[seen[0]], !note.isLocked { a.print = { Task { await LetterPrinter.print(NotePrint.source(note)) } } }
            if !undone.isEmpty { a.undo = { withAnimation(Motion.smooth) { store.restore(undone); undone = [] } } }
            return a
        }
        #endif
        .overlay {
            if all.isEmpty && store.loaded {
                if kinds.isEmpty && query.isEmpty { ContentUnavailableView("Нет заметок", systemImage: "note.text") } else { ContentUnavailableView.search(text: query) }
            }
        }
        .onAppear { if case .tags(let t) = place, tags.isEmpty { tags = t } }
        .navigationTitle(picking ? String(localized: "Выбрано: \(picked.count)") : isTags ? NotePlace.tags(tags).title : place.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(beside ? .inline : .large)
        // Only beside the small title: a line under the large one opens the page with its title folded.
        .toolbar { SubtitleItem { Text("Заметок: \(all.count)").font(.caption2).foregroundStyle(.secondary) } }
        .navigationBarBackButtonHidden(picking)
        .searchable(text: Bindable(store).query, tokens: $kinds, placement: beside ? .automatic : .navigationBarDrawer(displayMode: .always), prompt: "Поиск в заметках") { Label($0.short, systemImage: $0.symbol) }
        .searchSuggestions {
            if !searching && place != .deleted {
                Section("Предложенные") {
                    ForEach(NoteKind.allCases) { k in Label { Text(k.title).foregroundStyle(Color.primary) } icon: { Image(systemName: k.symbol).foregroundStyle(Color.notes).frame(width: 28) }.searchCompletion(k) }
                }
            }
        }
        .safeAreaInset(edge: .bottom) { bottom }
        #endif
        .toolbar { toolbar(all) }
    }

    private func paged(_ content: some View, _ all: [Note]) -> some View {
        content
        .sheet(isPresented: $importing) { NotesImportPage() }
        .sheet(isPresented: $attachments) { NoteAttachments(notes: all, open: open) }
        .sheet(isPresented: $moving.shown()) {
            NoteMover(locked: moving?.contains { store.notes[$0]?.isLocked == true } == true) { folder in
                withAnimation(Motion.smooth) { store.move(moving ?? [], to: folder) }
                moving = nil
                stopPicking()
            }
        }
        .alert("Удалить выделенные заметки навсегда?", isPresented: $lost.shown()) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить навсегда", role: .destructive) { remove(lost ?? []) }
        }
        .alert("Не защищено заметок: \(unlockable ?? 0)", isPresented: $unlockable.shown()) {
            Button("Понятно", role: .cancel) {}
        } message: { Text("Заметки с тегами и заметки почтовых ящиков защитить нельзя.") }
        .alert("Удалить все заметки навсегда?", isPresented: $emptying) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить навсегда", role: .destructive) { withAnimation(Motion.smooth) { store.deleteForGood(store.deleted.map(\.id)) } }
        }
    }

    // MARK: Tags

    /// The tags beside the chosen ones: each touch asks for one more.
    private var tagBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if tags.count > 1 {
                    Menu {
                        Picker("Теги", selection: $anyTag) {
                            Text("Все выбранные теги").tag(false)
                            Text("Любой выбранный тег").tag(true)
                        }
                    } label: { Image(systemName: "line.3.horizontal.decrease").font(.subheadline.weight(.semibold)).foregroundStyle(Color.notes).frame(width: 40, height: 34).background(Color.primary.opacity(0.08), in: .capsule) }
                }
                ForEach(store.allTags.sorted { tags.contains($0) && !tags.contains($1) }, id: \.self) { t in
                    Button { Haptics.play(.selection); withAnimation(Motion.smooth) { tags.formSymmetricDifference([t]) } } label: {
                        Text(verbatim: "#" + t).font(.subheadline.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 7)
                            .foregroundStyle(tags.contains(t) ? Color.black : .primary)
                            .background(tags.contains(t) ? AnyShapeStyle(Color.notes) : AnyShapeStyle(Color.primary.opacity(0.08)), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(tags.contains(t) ? .isSelected : [])
                }
            }
            .padding(.horizontal, 2).padding(.vertical, 8)
        }
        .scrollClipDisabled()
    }

    // MARK: Groups by date

    private struct Group_: Identifiable { let id: String; let title: String; let notes: [Note] }

    private func groups(_ all: [Note]) -> [Group_] {
        if place == .deleted { return [Group_(id: "deleted", title: "", notes: all)] }
        var out: [Group_] = []
        let pinned = all.filter(\.pinned), rest = all.filter { !$0.pinned }
        if !pinned.isEmpty { out.append(Group_(id: "pinned", title: String(localized: "Закреплённые"), notes: pinned)) }
        guard byDate, order != .title, !searching else {
            if !rest.isEmpty { out.append(Group_(id: "rest", title: pinned.isEmpty ? "" : String(localized: "Заметки"), notes: rest)) }
            return out
        }
        let cal = Calendar.current, today = cal.startOfDay(for: .now)
        for note in rest {
            let date = order == .created ? note.created : note.modified
            let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: today).day ?? 0
            let title: String = switch days {
            case ...0: String(localized: "Сегодня")
            case 1: String(localized: "Вчера")
            case ...7: String(localized: "Предыдущие 7 дней")
            case ...30: String(localized: "Предыдущие 30 дней")
            default:
                cal.isDate(date, equalTo: .now, toGranularity: .year)
                    ? date.formatted(.dateTime.month(.wide)).localizedCapitalized : date.formatted(.dateTime.year())
            }
            if out.last?.title == title, let last = out.popLast() {
                out.append(Group_(id: last.id, title: title, notes: last.notes + [note]))
            } else { out.append(Group_(id: title, title: title, notes: [note])) }
        }
        return out
    }

    #if os(iOS)
    private func countLine(_ groups: [Group_]) -> some View {
        Text("Заметок: \(groups.reduce(0) { $0 + $1.notes.count })").font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity)
    }
    #endif

    // MARK: As a list

    private var selection: Binding<Set<String>> { picking ? $picked : beside ? $chosen : .constant([]) }

    private func list(_ groups: [Group_]) -> some View {
        List(selection: selection) {
            if isTags { tagBar.listRowBackground(Color.clear).listRowInsets(EdgeInsets()).listRowSeparator(.hidden).selectionDisabled() }
            if place == .deleted {
                Text("Заметки хранятся здесь 30 дней. После этого они удаляются навсегда.")
                    .font(.footnote).foregroundStyle(.secondary).listRowBackground(Color.clear).listRowSeparator(.hidden)
            }
            ForEach(groups) { g in
                Section {
                    ForEach(g.notes) { note in row(note) }
                } header: {
                    if !g.title.isEmpty { Text(g.title).font(.title3.weight(.bold)).foregroundStyle(Color.primary).textCase(nil) }
                }
            }
            #if os(iOS)
            if !groups.isEmpty { countLine(groups).listRowBackground(Color.clear).listRowSeparator(.hidden).selectionDisabled() }
            #endif
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        .environment(\.editMode, .constant(picking ? .active : .inactive))
        #else
        .listStyle(.inset)
        #endif
        .animation(Motion.smooth, value: groups.map { $0.notes.map(\.id) })
    }

    @ViewBuilder private func row(_ note: Note) -> some View {
        let label = NoteRow(note: note, date: order == .created ? note.created : note.modified,
                            folder: place == .all || isTags || folder?.filter != nil || searching ? store.name(of: store.home(of: note)) : nil)
        Group {
            if picking || beside { label } else {
                Button { open(note.id) } label: { label.grows("note|" + note.id) }.buttonStyle(.plain)
            }
        }
        .tag(note.id)
        .modifier(NoteDrag(id: beside && !picking ? note.id : nil))
        .contextMenu { menu(note) }
        .swipeActions(edge: .leading) {
            if place != .deleted {
                Button { flipPin(note) } label: { Label(note.pinned ? "Открепить" : "Закрепить", systemImage: note.pinned ? "pin.slash" : "pin") }.tint(.orange)
            } else {
                Button { withAnimation(Motion.smooth) { store.restore([note.id]) } } label: { Label("Восстановить", systemImage: "arrow.uturn.backward") }.tint(.blue)
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { remove([note.id]) } label: { Label("Удалить", systemImage: "trash") }.tint(.red)
            if place != .deleted {
                Button { moving = [note.id] } label: { Label("Переместить", systemImage: "folder") }.tint(.indigo)
                if !note.isLocked { ShareLink(item: note.plainText, subject: Text(note.title), preview: SharePreview(note.title)) { Label("Поделиться", systemImage: "square.and.arrow.up") }.tint(.blue) }
            }
        }
    }

    // MARK: As a gallery

    private func gallery(_ groups: [Group_]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if isTags { tagBar }
                ForEach(groups) { g in
                    if !g.title.isEmpty { Text(g.title).font(.title3.weight(.bold)).padding(.top, 8) }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: beside ? 120 : 104, maximum: 200), spacing: 16, alignment: .top)], alignment: .leading, spacing: 20) {
                        ForEach(g.notes) { note in
                            Button { if picking { picked.formSymmetricDifference([note.id]) } else { open(note.id) } } label: {
                                NoteCard(note: note, date: order == .created ? note.created : note.modified,
                                         ringed: picking ? picked.contains(note.id) : beside && chosen.contains(note.id))
                                    .grows("note|" + note.id)
                            }
                            .buttonStyle(.plain)
                            .contextMenu { menu(note) }
                        }
                    }
                }
                #if os(iOS)
                if !groups.isEmpty { countLine(groups).padding(.top, 16) }
                #endif
            }
            .padding(.horizontal, 18).padding(.bottom, 30)
        }
        .animation(Motion.smooth, value: groups.map { $0.notes.map(\.id) })
    }

    // MARK: What can be done

    @ViewBuilder private func menu(_ note: Note) -> some View {
        // On one of several chosen ones it is the menu of all of them.
        if beside, chosen.count > 1, chosen.contains(note.id) { menu(all: seen) } else { menu(one: note) }
    }

    @ViewBuilder private func menu(all ids: [String]) -> some View {
        if place == .deleted {
            Button { withAnimation(Motion.smooth) { store.restore(ids) } } label: { Label("Восстановить", systemImage: "arrow.uturn.backward") }
        } else {
            Button { moving = ids } label: { Label("Переместить", systemImage: "folder") }
            Button { tagging = ids } label: { Label("Теги", systemImage: "number") }
            lockChoices(ids)
        }
        Button(role: .destructive) { askToRemove(ids) } label: { Label(place == .deleted ? "Удалить навсегда" : "Удалить", systemImage: "trash") }
    }

    /// Both, when some are locked and some are not.
    @ViewBuilder private func lockChoices(_ ids: [String]) -> some View {
        let all = ids.compactMap { store.notes[$0] }
        if all.contains(where: { !$0.isLocked }) { Button { flipLock(ids, true) } label: { Label("Защитить", systemImage: "lock") } }
        if all.contains(where: \.isLocked) { Button { flipLock(ids, false) } label: { Label("Снять защиту", systemImage: "lock.slash") } }
    }

    private func flipLock(_ ids: [String], _ locked: Bool) {
        Task {
            let (done, left) = await NotesLock.shared.set(ids, locked: locked)
            if done > 0 { Haptics.play(.success); stopPicking() }
            if left > 0 { unlockable = left }
        }
    }

    /// Into the bin at once, out of the bin after a question.
    private func askToRemove(_ ids: [String]) { if place == .deleted, !ids.isEmpty { lost = ids } else { remove(ids) } }

    @ViewBuilder private func menu(one note: Note) -> some View {
        if place == .deleted {
            Button { withAnimation(Motion.smooth) { store.restore([note.id]) } } label: { Label("Восстановить", systemImage: "arrow.uturn.backward") }
        } else {
            Button { flipPin(note) } label: { Label(note.pinned ? "Открепить" : "Закрепить", systemImage: note.pinned ? "pin.slash" : "pin") }
            Button { flipLock(note) } label: { Label(note.isLocked ? "Снять защиту" : "Защитить", systemImage: note.isLocked ? "lock.slash" : "lock") }.disabled(!note.isLocked && NotesLock.refuses(note) != nil)
            if !note.isLocked {
                ShareLink(item: note.plainText, subject: Text(note.title), preview: SharePreview(note.title)) { Label("Поделиться", systemImage: "square.and.arrow.up") }
                NoteUses(note: note)
            }
            Button { moving = [note.id] } label: { Label("Переместить", systemImage: "folder") }
            Button { withAnimation(Motion.smooth) { _ = store.duplicate(note.id) } } label: { Label("Дублировать", systemImage: "plus.square.on.square") }
        }
        Button(role: .destructive) { remove([note.id]) } label: { Label(place == .deleted ? "Удалить навсегда" : "Удалить", systemImage: "trash") }
    }

    private func flipLock(_ note: Note) { Task { if await NotesLock.shared.set(note.id, locked: !note.isLocked) { Haptics.play(.success) } } }

    private func flipPin(_ note: Note) {
        Haptics.play(.selection)
        withAnimation(Motion.smooth) { store.pin(note) }
    }

    private func remove(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        Haptics.play(.weighty)
        withAnimation(Motion.smooth) {
            chosen.subtract(ids)
            if place == .deleted { store.deleteForGood(ids) } else { store.delete(ids); undone = ids }
        }
        stopPicking()
    }

    private func stopPicking() { withAnimation(Motion.smooth) { picking = false; picked = [] } }

    private var canClose: Bool { NotesLock.shared.isOpen && store.notes.values.contains { $0.isLocked && !$0.gone } }

    @ToolbarContentBuilder private func toolbar(_ all: [Note]) -> some ToolbarContent {
        #if os(iOS)
        if canClose && !picking {
            ToolbarItem(placement: .primaryAction) { NotesLockButton() }
            BarSpace(.fixed, placement: .primaryAction)
        }
        ToolbarItem(placement: .primaryAction) {
            if picking {
                ConfirmButton { stopPicking() }.tint(.notes)
            } else if place == .deleted {
                Menu {
                    Button { withAnimation(Motion.smooth) { picking = true } } label: { Label("Выбрать заметки", systemImage: "checkmark.circle") }
                    Button(role: .destructive) { emptying = true } label: { Label("Удалить все", systemImage: "trash") }
                } label: { Label("Ещё", systemImage: "ellipsis") }.disabled(all.isEmpty)
            } else {
                Menu { options(all) } label: { Label("Ещё", systemImage: "ellipsis") }
            }
        }
        #else
        if sectionShown {
            ToolbarItemGroup {
                if canClose { NotesLockButton() }
                if place != .deleted, seen.count > 1 { Menu { lockChoices(seen) } label: { Label("Защитить", systemImage: "lock") }.menuIndicator(.hidden) }
                Menu { options(all) } label: { Label("Вид", systemImage: gallery ? "square.grid.2x2" : "list.bullet") }.menuIndicator(.hidden)
            }
            BarSpace(.fixed)
            ToolbarItem { Button(action: new) { Label("Новая заметка", systemImage: "square.and.pencil") } }
            BarSpace(.fixed)
        }
        #endif
    }

    @ViewBuilder private func options(_ all: [Note]) -> some View {
        Button { withAnimation(Motion.smooth) { gallery.toggle() } } label: {
            Label(gallery ? "Показать как список" : "Показать как галерею", systemImage: gallery ? "list.bullet" : "square.grid.2x2")
        }
        #if os(iOS)
        Button { withAnimation(Motion.smooth) { picking = true } } label: { Label("Выбрать заметки", systemImage: "checkmark.circle") }.disabled(all.isEmpty)
        #endif
        Button { attachments = true } label: { Label("Просмотреть вложения", systemImage: "paperclip") }
        Button { importing = true } label: { Label("Импортировать заметки", systemImage: "square.and.arrow.down") }.accessibilityIdentifier("notes.import")
        Divider()
        Menu {
            Picker("Сортировка", selection: Binding(get: { folder == nil ? orderRaw : folder?.sort ?? "" }, set: { new in
                withAnimation(Motion.smooth) {
                    if let f = folder { store.change(f.id) { $0.sort = new.isEmpty ? nil : new; if new.isEmpty { $0.turned = nil } } } else { orderRaw = new }
                }
            })) {
                if folder != nil { Text("По умолчанию").tag("") }
                ForEach(NotesStore.Order.allCases, id: \.rawValue) { Text($0.name).tag($0.rawValue) }
            }
            .pickerStyle(.inline).labelsHidden()
            Picker("Порядок", selection: Binding(get: { turned }, set: { new in
                withAnimation(Motion.smooth) { if let f = folder { store.change(f.id) { $0.turned = new } } else { allTurned = new } }
            })) {
                Text(order == .title ? "По возрастанию" : "Сначала новые").tag(false)
                Text(order == .title ? "По убыванию" : "Сначала старые").tag(true)
            }
            .pickerStyle(.inline).labelsHidden()
        } label: { Label("Сортировка", systemImage: "arrow.up.arrow.down") }
        Toggle(isOn: Binding(get: { byDate }, set: { on in if let f = folder { store.change(f.id) { $0.byDate = on } } else { allByDate = on } })) { Label("Группировать по дате", systemImage: "calendar") }
        if let f = folder {
            Divider()
            if f.filter == nil {
                Button { form = .new(in: f.id) } label: { Label("Новая папка", systemImage: "folder.badge.plus") }
                Button { movingFolder = f } label: { Label("Переместить папку", systemImage: "folder") }
                Button { form = .edit(f) } label: { Label("Переименовать", systemImage: "pencil") }
            } else { Button { form = .edit(f) } label: { Label("Изменить смарт-папку", systemImage: "gearshape") } }
        }
    }

    #if os(iOS)
    @ViewBuilder private var bottom: some View {
        if picking {
            HStack {
                if place == .deleted {
                    Button("Восстановить") { store.restore(picked); stopPicking() }
                } else {
                    Button("Переместить") { moving = Array(picked) }
                    Spacer()
                    Menu {
                        Button { tagging = Array(picked) } label: { Label("Теги", systemImage: "number") }
                        lockChoices(Array(picked))
                    } label: { Label("Ещё", systemImage: "ellipsis").labelStyle(.iconOnly) }
                    .accessibilityIdentifier("notes.chosen")
                }
                Spacer()
                Button("Удалить", role: .destructive) { remove(Array(picked)) }.tint(.red)
            }
            .glassButton().controlSize(.large)
            .disabled(picked.isEmpty)
            .padding(.horizontal, 20).padding(.bottom, 10)
        } else if place != .deleted {
            // An open note beside the list has the button itself.
            if !beside || chosen.count != 1 { HStack { Spacer(); NewNoteButton(action: new) }.padding(.horizontal, 20).padding(.bottom, 10).transition(.opacity) }
        }
    }
    #endif
}

struct NoteRow: View {
    let note: Note
    let date: Date
    let folder: String?

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if note.isLocked { Image(systemName: NotesLock.shared.isOpen ? "lock.open.fill" : "lock.fill").font(.footnote).foregroundStyle(.secondary).contentTransition(.symbolEffect(.replace)) }
                    Text(note.title.isEmpty ? String(localized: "Новая заметка") : note.title).font(.headline).lineLimit(1)
                }
                HStack(spacing: 6) {
                    Text(NoteDates.short(date)).foregroundStyle(.primary.opacity(0.8))
                    Text(note.isLocked ? String(localized: "Защищено паролем") : note.preview.isEmpty ? String(localized: "Нет текста") : note.preview).foregroundStyle(.secondary)
                }
                .font(.subheadline).lineLimit(1)
                if let folder {
                    Label(folder, systemImage: "folder").font(.footnote).foregroundStyle(.secondary).iconGap(4).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if let file = note.lines.first(where: { $0.kind == .picture })?.file, let image = NotePictures.image(file) {
                Image(note: image).resizable().scaledToFill().frame(width: 46, height: 46).clipShape(.rect(cornerRadius: 9, style: .continuous))
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        .accessibilityElement(children: .combine)
    }
}

/// A note as a small page, for the gallery.
private struct NoteCard: View {
    let note: Note
    let date: Date
    let ringed: Bool

    var body: some View {
        VStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                if note.isLocked {
                    Image(systemName: "lock.fill").font(.title2).foregroundStyle(Color.notes).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ForEach(Array(note.lines.prefix(14).enumerated()), id: \.offset) { _, line in small(line) }
                    Spacer(minLength: 0)
                }
            }
            .padding(9)
            .frame(maxWidth: .infinity, minHeight: 132, maxHeight: 132, alignment: .topLeading)
            .background(Color.reminderCard, in: .rect(cornerRadius: 14, style: .continuous))
            .clipShape(.rect(cornerRadius: 14, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(ringed ? Color.notes : Color.primary.opacity(0.08), lineWidth: ringed ? 3 : 1) }
            VStack(spacing: 1) {
                HStack(spacing: 3) {
                    if note.pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(Color.notes) }
                    Text(note.title.isEmpty ? String(localized: "Новая заметка") : note.title).font(.footnote.weight(.semibold)).lineLimit(1)
                }
                Text(NoteDates.short(date)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder private func small(_ line: NoteLine) -> some View {
        if line.kind == .table {
            Image(systemName: "tablecells").font(.system(size: 26)).foregroundStyle(.tertiary)
        } else if line.kind == .drawing {
            NoteDrawingImage(line: line, width: 110).frame(maxHeight: 70)
        } else if line.kind == .file || line.kind == .audio {
            Label(line.name ?? "", systemImage: line.kind == .audio ? "waveform" : "doc").font(.system(size: 8)).foregroundStyle(.secondary).lineLimit(1)
        } else if let file = line.file {
            if let image = NotePictures.image(file) { Image(note: image).resizable().scaledToFit().frame(maxHeight: 70).clipShape(.rect(cornerRadius: 5)) }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                switch line.kind {
                case .check: Image(systemName: line.done ? "checkmark.circle.fill" : "circle").font(.system(size: 7)).foregroundStyle(line.done ? Color.notes : .secondary)
                case .bullet: Text(verbatim: "•").font(.system(size: 8))
                case .dash, .number: Text(verbatim: "–").font(.system(size: 8))
                default: EmptyView()
                }
                Text(line.text).font(.system(size: line.kind == .title ? 11 : line.kind == .heading ? 10 : 8.5, weight: [.title, .heading, .subheading].contains(line.kind) ? .bold : .regular))
                    .foregroundStyle(line.done ? .secondary : .primary).lineLimit(2)
            }
        }
    }
}

extension Image {
    init(note image: NoteImage) {
        #if os(iOS)
        self.init(uiImage: image)
        #else
        self.init(nsImage: image)
        #endif
    }
}

enum NoteDates {
    /// The time today, the day of the week this week, the date before that.
    static func short(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(d) { return String(localized: "Вчера") }
        if d > .now.addingTimeInterval(-6 * 86_400) { return d.formatted(.dateTime.weekday(.wide)) }
        return d.formatted(.dateTime.day(.twoDigits).month(.twoDigits).year(.twoDigits))
    }

    static func long(_ d: Date) -> String { d.formatted(.dateTime.day().month(.wide).year().hour().minute()) }
}

/// On the iPad and the Mac a note can be carried to a folder.
private struct NoteDrag: ViewModifier {
    let id: String?
    func body(content: Content) -> some View { if let id { content.draggable(id) } else { content } }
}

extension Binding {
    /// For what is shown as long as there is something to show.
    @MainActor func shown<T: Sendable>() -> Binding<Bool> where Value == T? {
        Binding<Bool>(get: { wrappedValue != nil }, set: { if !$0 { wrappedValue = nil } })
    }
}
