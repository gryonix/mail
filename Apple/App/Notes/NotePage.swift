import PhotosUI
import QuickLook
import ImagePlayground
import SwiftUI
import UniformTypeIdentifiers

/// One note: its text, and the buttons under it. A locked one shows its lock until it is opened.
struct NotePage: View {
    let id: String
    let new: () -> Void
    let close: () -> Void
    @State private var store = NotesStore.shared
    @State private var lock = NotesLock.shared
    #if os(iOS)
    @Environment(\.scenePhase) private var phase
    /// It stays open while the app is away for a moment, but the picture of the app among the others shows no words.
    private var away: Bool { phase == .background && store.notes[id]?.isLocked == true }
    #endif

    var body: some View {
        if let note = store.notes[id], note.isLocked, !lock.isOpen || lock.lines(of: note) == nil {
            NoteLockedPage(note: note)
                .navigationTitle("").inlineNavigationTitle()
                .transition(.opacity)
        } else {
            NoteSheet(id: id, new: new, close: close)
                .handoff(section: "notes", title: String(localized: "Заметки"), id: id)
                #if os(iOS)
                .overlay { if away { Image(systemName: "lock.fill").font(.system(size: 56, weight: .semibold)).foregroundStyle(Color.notes).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(uiColor: .systemBackground)).ignoresSafeArea() } }
                #endif
                .transition(.opacity)
        }
    }
}

private struct NoteSheet: View {
    let id: String
    let new: () -> Void
    let close: () -> Void

    private enum Extra: Identifiable {
        case moving, link, recording, scanner, camera, paper, bar
        var id: Self { self }
    }

    #if os(macOS)
    @Environment(\.sectionShown) private var sectionShown
    #else
    private let sectionShown = true
    #endif
    @State private var store = NotesStore.shared
    @State private var lock = NotesLock.shared
    @State private var writer: NoteWriter
    @State private var text: NoteTextView
    @State private var formats = false
    @State private var extra: Extra?
    @State private var photos: [PhotosPickerItem] = []
    @State private var choosingPhotos = false
    @State private var choosingFile = false
    /// Words given to Image Playground; its picture comes into the note.
    @State private var concept = ""
    @State private var playing = false
    @State private var shown: URL?
    @State private var renaming: NoteBlockModel?
    @State private var name = ""
    @State private var refusal: String?
    @State private var trouble: String?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var scheme
    @AppStorage("notesLight") private var allLight = false

    init(id: String, new: @escaping () -> Void, close: @escaping () -> Void) {
        self.id = id
        self.new = new
        self.close = close
        let w = NoteWriter()
        _writer = State(initialValue: w)
        _text = State(initialValue: NoteTextView(w))
    }

    private var note: Note? { store.notes[id] }
    private var binned: Bool { note?.deleted != nil }
    private var light: Bool { note?.light ?? allLight }
    /// A letter in a mailbox can hold words, lists and pictures, no more.
    private var plain: Bool { note?.account != nil }

    var body: some View { withPages(withFiles(sheet)) }

    private var sheet: some View {
        NoteTextArea(view: text, date: note.map { NoteDates.long($0.modified) } ?? "", paper: note?.paper, light: light)
            #if os(iOS)
            .ignoresSafeArea(.container, edges: .vertical)
            .safeAreaInset(edge: .bottom, spacing: 0) { if !binned && writer.tools.drawing == nil && !writer.tools.finding { bar.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { text.covered = $0 } } }
            .background(light ? Color.white.ignoresSafeArea() : nil)
            // On a light page in the dark look the buttons are light as well.
            .environment(\.colorScheme, light ? .light : scheme)
            .toolbarColorScheme(light ? .light : nil, for: .navigationBar)
            #else
            .overlay(alignment: .bottom) { if writer.tools.drawing != nil { MacDrawingBar(done: stopDrawing).transition(.move(edge: .bottom).combined(with: .opacity)) } }
            .animation(Motion.smooth, value: writer.tools.drawing != nil)
            #endif
            .navigationTitle("")
            .inlineNavigationTitle()
            .toolbar { toolbar }
            #if os(iOS)
            .onAppear { KeyboardDismissButton.unwanted = true }
            .onDisappear { KeyboardDismissButton.unwanted = false }
            #endif
            .onAppear(perform: begin)
            .onDisappear {
                writer.tools.drawing?.drawing = false
                NotePlayer.shared.stop()
                keepLine()
                store.leave(id)
            }
            .onChange(of: phase) { was, _ in if was == .active { keepLine() } }
            #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in keepLine() }
            #endif
            // Looked at for a while, not only passed by.
            .task {
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { NoteHabits.shared.used(id) }
            }
            // Written on another device while it is open here.
            .onChange(of: note.map(store.lines)) { _, now in
                if let now, now != writer.lines, !text.composing { writer.show(now) }
            }
            .onChange(of: note?.isLocked) { _, on in writer.locked = on == true }
            .onChange(of: writer.tools.wantsNoteLink) { _, on in if on { writer.tools.wantsNoteLink = false; extra = .link } }
    }

    private func withFiles(_ content: some View) -> some View {
        content
            .photosPicker(isPresented: $choosingPhotos, selection: $photos, matching: plain ? .images : .any(of: [.images, .videos]))
            .onChange(of: photos) { _, items in
                guard !items.isEmpty else { return }
                photos = []
                Task { await add(items) }
            }
            .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.item], allowsMultipleSelection: true) { r in
                guard case .success(let urls) = r else { return }
                Task { await add(urls) }
            }
            .quickLookPreview($shown)
            .playgroundSheet(isPresented: $playing, concept: concept) { url in Task { await add([url]) } }
    }

    private func withPages(_ content: some View) -> some View {
        content
            .alert("Переименовать вложение", isPresented: $renaming.shown()) {
                TextField("Название", text: $name)
                Button("Отмена", role: .cancel) {}
                Button("Сохранить") { let n = name.trimmingCharacters(in: .whitespaces); if !n.isEmpty { renaming?.change { $0.name = n } } }
            }
            .alert("Не удаётся защитить заметку паролем", isPresented: $refusal.shown()) { Button("ОК") {} } message: { Text(refusal ?? "") }
            .alert(trouble ?? "", isPresented: $trouble.shown()) { Button("ОК") {} }
            .sheet(item: $extra) { what in
                switch what {
                case .moving: NoteMover(locked: note?.isLocked == true) { store.move([id], to: $0); extra = nil; if store.notes[id]?.gone != false { close() } }
                case .link: NoteLinkPage(writer: writer, from: id)
                case .recording: NoteRecordPage { url, s, name in Task { await add(sound: url, s, name) } }
                case .paper: NotePaperPage(id: id)
                #if os(iOS)
                case .scanner: NoteScanner { data in extra = nil; if let data { Task { await add(scan: data) } } }.ignoresSafeArea()
                case .bar:
                    NavigationStack {
                        NoteBarPage().toolbar { ToolbarItem(placement: .confirmationAction) { ConfirmButton { extra = nil }.tint(.notes) } }
                    }
                case .camera: NoteCamera { taken in extra = nil; Task { await add(taken) } }.ignoresSafeArea()
                #else
                case .scanner, .camera, .bar: EmptyView()
                #endif
                }
            }
    }

    /// The line at the top of the page: the note opens there when the section comes back to it.
    private func keepLine() {
        if writer.storage.length > 0, KeptPlace.keeps("notes") { KeptPlace.write("noteLine", KeptPlace.Reading(note: id, at: text.topLine)) }
    }

    private func begin() {
        guard let note, writer.storage.length == 0 else { return }
        writer.locked = note.isLocked
        writer.plain = plain
        writer.show(store.lines(of: note))
        // What is added before the first touch goes to the end, not before the title.
        text.selected = NSRange(location: writer.end, length: 0)
        text.undoManager?.removeAllActions()
        if let line = KeptPlace.shared.reading, line.note == id {
            KeptPlace.shared.reading = nil
            text.returnTo = line.at
        }
        writer.onChange = { [id] in NotesStore.shared.write(id, $0) }
        writer.onLink = { extra = .link }
        writer.onFile = { choosingFile = true }
        writer.onPlayground = { concept = $0; playing = true }
        writer.onAsk = { model, act in
            switch act {
            case .open: Haptics.play(.tap); shown = NoteFileAccess.url(model.line)
            case .rename: name = model.line.name ?? ""; renaming = model
            case .share: share(model)
            case .say(let what): trouble = what
            }
        }
        text.onLink = { to in
            guard let url = URL(string: to) else { return }
            if let other = NoteLink.id(in: url) { NotesStore.shared.pendingOpen = other } else if SafeLink.allowedInNote(url) { openURL(url) } else { Haptics.play(.failure) }
        }
        text.isEditable = !binned
        #if os(macOS)
        text.onTaken = { data, isScan in
            Task { if isScan { await add(scan: data) } else if let l = await NotePictures.add(data, locked: writer.locked) { writer.insert([l]) } }
        }
        #endif
        guard store.pendingWrite else { return }
        store.pendingWrite = false
        Task {
            // The page comes to a stop first: the keyboard on its way up made it stutter.
            try? await Task.sleep(for: .milliseconds(350))
            #if os(iOS)
            text.becomeFirstResponder()
            #else
            text.window?.makeFirstResponder(text)
            #endif
        }
    }

    private func share(_ model: NoteBlockModel) {
        var url = NoteFileAccess.url(model.line)
        if model.line.kind == .drawing, let image = NoteDrawings.image(model.line, width: 1000, dark: false, scale: 1) {
            let to = URL.temporaryDirectory.appending(path: String(localized: "Рисунок") + ".png")
            #if os(iOS)
            try? image.pngData()?.write(to: to)
            #else
            try? image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:])?.write(to: to)
            #endif
            url = to
        }
        guard let url else { return }
        #if os(iOS)
        AttachmentPresenter.share(url)
        #else
        NSSharingServicePicker(items: [url]).show(relativeTo: .zero, of: text, preferredEdge: .minY)
        #endif
    }

    // MARK: Adding

    private func add(_ items: [PhotosPickerItem]) async {
        var lines: [NoteLine] = []
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            if let type = item.supportedContentTypes.first(where: { $0.conforms(to: .movie) }) {
                if let l = await NotePictures.add(file: data, name: String(localized: "Видео"), ext: type.preferredFilenameExtension ?? "mov", locked: writer.locked) { lines.append(l) }
            } else if let l = await NotePictures.add(data, locked: writer.locked) { lines.append(l) }
        }
        writer.insert(lines)
    }

    private func add(_ urls: [URL]) async {
        var lines: [NoteLine] = []
        for url in urls {
            let open = url.startAccessingSecurityScopedResource()
            defer { if open { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { continue }
            if UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true, let l = await NotePictures.add(data, locked: writer.locked) { lines.append(l); continue }
            if let l = await NotePictures.add(file: data, name: url.lastPathComponent, ext: url.pathExtension, locked: writer.locked) { lines.append(l) }
        }
        writer.insert(lines)
    }

    private func add(sound url: URL, _ seconds: Double, _ name: String) async {
        guard let data = try? Data(contentsOf: url), var l = await NotePictures.add(file: data, name: name, ext: "m4a", kind: .audio, locked: writer.locked) else { return }
        l.seconds = seconds
        writer.insert([l])
        try? FileManager.default.removeItem(at: url)
    }

    private func add(scan data: Data) async {
        guard var l = await NotePictures.add(file: data, name: String(localized: "Отсканированный документ"), ext: "pdf", locked: writer.locked) else { return }
        l.scan = true
        writer.insert([l])
    }

    #if os(iOS)
    private func add(_ taken: NoteCamera.Taken?) async {
        switch taken {
        case .photo(let image):
            if UserDefaults.standard.bool(forKey: "notesSavePhotos") { UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil) }
            if let data = image.jpegData(compressionQuality: 0.9), let l = await NotePictures.add(data, locked: writer.locked) { writer.insert([l]) }
        case .video(let url):
            if UserDefaults.standard.bool(forKey: "notesSavePhotos") { UISaveVideoAtPathToSavedPhotosAlbum(url.path, nil, nil, nil) }
            if let data = try? Data(contentsOf: url), let l = await NotePictures.add(file: data, name: String(localized: "Видео"), ext: url.pathExtension, locked: writer.locked) { writer.insert([l]) }
        case nil: break
        }
    }

    #endif

    private func draw() {
        #if os(iOS)
        text.resignFirstResponder()
        #endif
        // The drawing at the cursor goes on; otherwise a new one is begun there.
        var l = NoteLine(.drawing)
        #if os(iOS)
        l.width = max(text.bounds.width - text.textContainerInset.left * 2, 200)
        #else
        l.width = max(text.bounds.width - text.textContainerInset.width * 2, 200)
        #endif
        l.height = 300
        writer.insert([l])
        let model = writer.allBlocks.last { $0.model.line == l }?.model
        Task { try? await Task.sleep(for: .milliseconds(250)); model?.drawing = true }
    }

    // MARK: On top

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if let note, sectionShown {
            #if os(macOS)
            if !binned {
                // One capsule beside the note, then what is done with the whole of it at the edge, as in Apple's Notes.
                ToolbarItemGroup {
                    Button { formats.toggle() } label: { Label("Формат", systemImage: "textformat") }
                        .popover(isPresented: $formats, arrowEdge: .bottom) { NoteFormats(writer: writer, plain: plain, close: nil).padding(14).frame(width: 330) }
                    Button { writer.set(.check) } label: { Label("Список дел", systemImage: "checklist") }.keyboardShortcut("l", modifiers: [.command, .shift])
                    if !plain { Button { writer.insert(table: 2, 2) } label: { Label("Таблица", systemImage: "tablecells") }.keyboardShortcut("t", modifiers: [.command, .option]) }
                    if !plain { Button { extra = .link } label: { Label("Добавить ссылку", systemImage: "link") }.keyboardShortcut("k") }
                    if !plain { Button { if writer.tools.drawing == nil { draw() } else { stopDrawing() } } label: { Label("Рисунок", systemImage: "pencil.tip.crop.circle") } }
                    Menu { attachments } label: { Label("Вложения", systemImage: "paperclip") }.menuIndicator(.hidden)
                }
                BarSpace(.flexible)
            }
            #endif
            if note.isLocked {
                ToolbarItem(placement: .primaryAction) { NotesLockButton() }
            }
            #if os(iOS)
            if writer.tools.drawing != nil {
                ToolbarItem(placement: .primaryAction) { ConfirmButton { stopDrawing() }.tint(.notes).accessibilityIdentifier("note.done") }
            } else { ordinary(note) }
            #else
            ordinary(note)
            #endif
        }
    }

    private func stopDrawing() {
        guard let model = writer.tools.drawing else { return }
        model.drawing = false
        writer.tools.drawing = nil
        // Nothing was drawn: nothing stays.
        Task { try? await Task.sleep(for: .milliseconds(200)); if model.line.file == nil { model.remove() } }
    }

    @ToolbarContentBuilder private func ordinary(_ note: Note) -> some ToolbarContent {
        #if os(iOS)
        if writer.tools.writing || writer.tools.inTable {
            ToolbarItem(placement: .primaryAction) {
                // A touch takes back, holding offers both.
                Menu {
                    Button { text.undoManager?.undo() } label: { Label(String(localized: "action.undo", defaultValue: "Отменить"), systemImage: "arrow.uturn.backward") }
                    Button { text.undoManager?.redo() } label: { Label(String(localized: "action.redo", defaultValue: "Повторить"), systemImage: "arrow.uturn.forward") }
                } label: { Label(String(localized: "action.undo", defaultValue: "Отменить"), systemImage: "arrow.uturn.backward") } primaryAction: { text.undoManager?.undo() }
            }
            BarSpace(.fixed, placement: .primaryAction)
        }
        #endif
        ToolbarItem(placement: .primaryAction) {
            if binned {
                Button("Восстановить") { store.restore([id]); close() }
            } else if !note.isLocked {
                ShareLink(item: note.plainText, subject: Text(note.title), preview: SharePreview(note.title)) { Label("Поделиться", systemImage: "square.and.arrow.up") }
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Menu { menu(note) } label: { Label("Ещё", systemImage: "ellipsis") }.menuIndicator(.hidden).accessibilityIdentifier("note.more")
        }
        #if os(iOS)
        if writer.tools.writing || writer.tools.inTable {
            BarSpace(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                ConfirmButton { formats = false; writer.tools.leaveTable += 1; text.resignFirstResponder() }.tint(.notes).accessibilityIdentifier("note.done")
            }
        }
        #endif
    }

    @ViewBuilder private func menu(_ note: Note) -> some View {
        if binned {
            Button { store.restore([id]); close() } label: { Label("Восстановить заметку", systemImage: "arrow.uturn.backward") }
            Button(role: .destructive) { store.deleteForGood([id]); close() } label: { Label("Удалить навсегда", systemImage: "trash") }
        } else {
            ControlGroup {
                #if os(iOS)
                if !plain { Button { extra = .scanner } label: { Label("Сканировать", systemImage: "doc.viewfinder") }.disabled(!NoteCamera.isThere) }
                #endif
                Button { Haptics.play(.selection); store.pin(note) } label: { Label(note.pinned ? "Открепить" : "Закрепить", systemImage: note.pinned ? "pin.slash" : "pin") }
                Button { flipLock(note) } label: { Label(note.isLocked ? "Снять защиту" : "Защитить", systemImage: note.isLocked ? "lock.slash" : "lock") }
            }
            #if os(iOS)
            .controlGroupStyle(.menu)
            #endif
            Button { text.find() } label: { Label("Найти в заметке", systemImage: "magnifyingglass") }
            Button { extra = .moving } label: { Label("Переместить заметку", systemImage: "folder") }
            Button { Haptics.play(.tap); store.duplicate(id) } label: { Label("Дублировать", systemImage: "plus.square.on.square") }
            Button { copyLink(note) } label: { Label("Скопировать ссылку", systemImage: "link") }
            Divider()
            if writer.tools.hasChecks {
                Menu {
                    Button { writer.checkAll(true) } label: { Label("Отметить все", systemImage: "checkmark.circle") }
                    Button { writer.checkAll(false) } label: { Label("Снять все флажки", systemImage: "circle") }
                    Button { writer.sinkChecked() } label: { Label("Перемещать отмеченные вниз", systemImage: "arrow.down.to.line") }
                    Divider()
                    Button(role: .destructive) { writer.removeChecked() } label: { Label("Удалить отмеченные", systemImage: "eraser") }
                } label: { Label("Перечни", systemImage: "checklist") }
            }
            if !plain {
                Button { extra = .paper } label: { Label("Линии и клетки", systemImage: "squareshape.split.3x3") }
                if writer.tools.hasBlocks {
                    Menu {
                        Button { writer.setSize("s") } label: { Text("Установить размер «Малый»") }
                        Button { writer.setSize("m") } label: { Text("Установить размер «Средний»") }
                        Button { writer.setSize(nil) } label: { Text("Установить размер «Крупный»") }
                    } label: { Label("Вид вложения", systemImage: "rectangle.grid.1x2") }
                }
                if scheme == .dark || light {
                    Button { store.change([id]) { $0.light = !light } } label: { Label(light ? "Использовать тёмный фон" : "Использовать светлый фон", systemImage: light ? "moon" : "sun.max") }
                }
            }
            #if os(iOS)
            Button { extra = .bar } label: { Label("Панель заметок", systemImage: "slider.horizontal.3") }
            #endif
            Divider()
            NoteUses(note: note)
            NoteExports(note: note)
            if note.isLocked { Button { Task { await lock.startChange() } } label: { Label("Пароль заметок", systemImage: "key") } }
            Divider()
            Button(role: .destructive) { Haptics.play(.weighty); store.delete([id]); close() } label: { Label("Удалить", systemImage: "trash") }
        }
    }

    private func flipLock(_ note: Note) {
        if !note.isLocked, let why = NotesLock.refuses(note) {
            refusal = switch why {
            case .tags: String(localized: "Заметки с тегами нельзя защитить паролем.")
            case .mailbox: String(localized: "Эта учётная запись не поддерживает защищённые заметки.")
            case .problem(let s): s
            }
            return
        }
        store.write(id, writer.lines)
        Task {
            if await lock.set(id, locked: !note.isLocked) { Haptics.play(.success) } else if let p = lock.problem { refusal = p }
        }
    }

    private func copyLink(_ note: Note) {
        #if os(iOS)
        UIPasteboard.general.url = URL(string: NoteLink.to(note))
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(NoteLink.to(note), forType: .string)
        #endif
        Haptics.play(.success)
    }

    @ViewBuilder private var attachments: some View {
        if !plain { Button { choosingFile = true } label: { Label("Вложить файл", systemImage: "doc") } }
        #if os(iOS)
        if !plain { Button { extra = .camera } label: { Label("Снять фото или видео", systemImage: "camera") }.disabled(!NoteCamera.isThere) }
        #endif
        Button { choosingPhotos = true } label: { Label(plain ? "Выбрать фото" : "Выбрать фото или видео", systemImage: "photo.on.rectangle") }
        #if os(iOS)
        if !plain { Button { extra = .scanner } label: { Label("Отсканировать документы", systemImage: "doc.viewfinder") }.disabled(!NoteCamera.isThere) }
        Button { text.scanText() } label: { Label("Сканировать текст", systemImage: "text.viewfinder") }.disabled(!text.canPerformAction(#selector(UIResponder.captureTextFromCamera(_:)), withSender: nil))
        #else
        Button { text.askDevices() } label: { Label("Снять или отсканировать на iPhone", systemImage: "iphone") }
        #endif
        if !plain {
            Button { extra = .recording } label: { Label("Записать аудио", systemImage: "waveform") }
            Divider()
            Button { extra = .link } label: { Label("Добавить ссылку", systemImage: "link") }
            Button { writer.insert([NoteLine(.divider)]) } label: { Label("Вставить разделитель", systemImage: "minus") }
        }
    }

    // MARK: Below

    #if os(iOS)
    private var bar: some View {
        VStack(spacing: 10) {
            if formats {
                NoteFormats(writer: writer, plain: plain) { show(false) }
                    .padding(16)
                    .frosted(.regular, in: .rect(cornerRadius: 30, style: .continuous))
                    .padding(.horizontal, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if writer.tools.writing || writer.tools.inTable {
                NoteTypingBar(writer: writer, plain: plain, formats: { show(true) }, check: check, draw: draw) { attachments }
                    .padding(.horizontal, 8)
                    .transition(.opacity)
            } else {
                HStack(spacing: 12) {
                    HStack(spacing: 2) {
                        button("Список дел", "checklist", check)
                        Menu { attachments } label: { Image(systemName: "paperclip").font(.system(size: NoteBar.icon, weight: .medium)).frame(width: 54, height: NoteBar.side).contentShape(Rectangle()) }
                            .buttonStyle(.plain).accessibilityLabel("Вложения").accessibilityIdentifier("note.paperclip")
                        if !plain { button("Рисунок", "pencil.tip.crop.circle") { draw() } }
                    }
                    .padding(.horizontal, 6)
                    .frosted(.regular.interactive(), in: .capsule)
                    Spacer()
                    NewNoteButton(action: new)
                }
                .padding(.horizontal, 24)
                .transition(.opacity)
            }
        }
        .padding(.bottom, formats || writer.tools.writing || writer.tools.inTable ? 10 : NoteBar.below)
        .animation(Motion.smooth, value: formats)
        .animation(Motion.smooth, value: writer.tools.writing)
        .animation(Motion.smooth, value: writer.tools.inTable)
        .onChange(of: writer.tools.writing) { _, on in if !on { formats = false } }
    }

    private func check() {
        writer.goUnderTable()
        if !text.isFirstResponder { text.becomeFirstResponder() }
        writer.set(.check)
    }

    private func show(_ on: Bool) {
        formats = on
        text.formatsShown = on
    }

    private func button(_ title: LocalizedStringKey, _ symbol: String, _ run: @escaping () -> Void) -> some View {
        Button { Haptics.play(.tap); run() } label: {
            Image(systemName: symbol).font(.system(size: NoteBar.icon, weight: .medium)).frame(width: 54, height: NoteBar.side).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier("note." + symbol)
    }
    #endif
}

/// "Lines & Grids": seven small pages to choose from.
struct NotePaperPage: View {
    let id: String
    @State private var store = NotesStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 16)], spacing: 16) {
                    page(nil)
                    ForEach(NotePaper.allCases, id: \.self) { page($0) }
                }
                .padding(20)
            }
            .navigationTitle("Линии и клетки")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .confirmationAction) { ConfirmButton { dismiss() } } }
        }
        .tint(.notes)
        #if os(iOS)
        .presentationDetents([.medium])
        #else
        .frame(width: 420, height: 380)
        #endif
    }

    private func page(_ p: NotePaper?) -> some View {
        let on = store.notes[id]?.paper == p
        return Button { Haptics.play(.selection); store.change([id]) { $0.paper = p } } label: {
            Canvas { c, size in
                guard let p else { return }
                let step = p.step * 0.6
                for y in stride(from: step, to: size.height, by: step) { c.stroke(Path { $0.move(to: CGPoint(x: 0, y: y)); $0.addLine(to: CGPoint(x: size.width, y: y)) }, with: .color(.primary.opacity(0.22)), lineWidth: 0.7) }
                if p.isGrid { for x in stride(from: step, to: size.width, by: step) { c.stroke(Path { $0.move(to: CGPoint(x: x, y: 0)); $0.addLine(to: CGPoint(x: x, y: size.height)) }, with: .color(.primary.opacity(0.22)), lineWidth: 0.7) } }
            }
            .frame(height: 102)
            .background(Color.reminderCard)
            .clipShape(.rect(cornerRadius: 12, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(on ? Color.notes : Color.primary.opacity(0.12), lineWidth: on ? 3 : 1) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(p?.name ?? String(localized: "Пустой лист"))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

extension NotePaper {
    var name: String {
        switch self {
        case .narrow: String(localized: "Малые линии")
        case .medium: String(localized: "Средние линии")
        case .wide: String(localized: "Крупные линии")
        case .small: String(localized: "Малая клетка")
        case .middle: String(localized: "Средняя клетка")
        case .large: String(localized: "Крупная клетка")
        }
    }
}

/// The formats, as in Apple's Notes: the kinds of a line, the look of the words, the lists.
struct NoteFormats: View {
    let writer: NoteWriter
    var plain = false
    let close: (() -> Void)?
    private var tools: NoteTools { writer.tools }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let close {
                HStack {
                    Text("Формат").font(.headline)
                    Spacer()
                    Button(action: close) { Image(systemName: "xmark").font(.system(size: 14, weight: .bold)).foregroundStyle(.secondary).frame(width: 30, height: 30).background(.quaternary, in: .circle) }
                        .buttonStyle(.plain).accessibilityLabel("Закрыть")
                }
            }
            ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    kind(.title, Text(verbatim: String(localized: "note.style.title", defaultValue: "Название", comment: "The biggest text style of a note")).font(.title2.bold()))
                    kind(.heading, Text("Заголовок").font(.title3.bold()))
                    kind(.subheading, Text("Подзаголовок").font(.headline))
                    kind(.body, Text(verbatim: String(localized: "note.style.body", defaultValue: "Текст", comment: "The plain text style of a note")).font(.body))
                    kind(.mono, Text("Моноширинный").font(.system(.subheadline, design: .monospaced)))
                }
            }
            .onAppear { reader.scrollTo(tools.kind, anchor: .center) }
            .onChange(of: tools.kind) { _, k in withAnimation(Motion.smooth) { reader.scrollTo(k, anchor: .center) } }
            }
            HStack(spacing: 8) {
                strip {
                    look("bold", "Жирный", tools.bold) { writer.toggle(.bold) }
                    look("italic", "Курсив", tools.italic) { writer.toggle(.italic) }
                    look("underline", "Подчёркнутый", tools.under) { writer.toggle(.under) }
                    look("strikethrough", "Зачёркнутый", tools.strike) { writer.toggle(.strike) }
                }
                if !plain {
                    Menu {
                        ForEach(NoteRun.Mark.allCases, id: \.self) { m in
                            Button { writer.mark(m) } label: { Label { Text(m.name) } icon: { m.dot(tools.color == m) } }
                        }
                    } label: {
                        Image(systemName: "highlighter").font(.system(size: 17, weight: .medium)).foregroundStyle(tools.color.map { Color($0) } ?? .primary)
                            .frame(width: 58, height: 42).background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 12, style: .continuous)).contentShape(Rectangle())
                    }
                    .menuOrder(.fixed).buttonStyle(.plain).accessibilityLabel("Цвет выделения")
                }
            }
            HStack(spacing: 8) {
                strip {
                    look("list.bullet", "Маркеры", tools.kind == .bullet) { writer.set(.bullet) }
                    look("list.dash", "Тире", tools.kind == .dash) { writer.set(.dash) }
                    look("list.number", "Номера", tools.kind == .number) { writer.set(.number) }
                }
                strip { look("text.quote", "Блок цитаты", tools.kind == .quote) { writer.set(.quote) } }.frame(maxWidth: 80)
            }
            HStack(spacing: 8) {
                strip {
                    look("decrease.indent", "Уменьшить отступ", false) { writer.indent(by: -1) }
                    look("increase.indent", "Увеличить отступ", false) { writer.indent(by: 1) }
                }
                strip {
                    look("text.alignleft", "По левому краю", !tools.right) { writer.align(right: false) }
                    look("text.alignright", "По правому краю", tools.right) { writer.align(right: true) }
                }
                .disabled(tools.kind.isList).opacity(tools.kind.isList ? 0.35 : 1)
            }
        }
    }

    private func kind(_ k: NoteLine.Kind, _ name: Text) -> some View {
        Button { Haptics.play(.selection); writer.set(k) } label: {
            name.foregroundStyle(tools.kind == k ? Color.black : .primary).lineLimit(1).fixedSize()
                .padding(.horizontal, 12).frame(height: 40)
                .background(tools.kind == k ? AnyShapeStyle(Color.notes) : AnyShapeStyle(.clear), in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .id(k)
    }

    private func strip(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 2) { content() }.background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 12, style: .continuous))
    }

    private func look(_ symbol: String, _ name: LocalizedStringKey, _ on: Bool, _ run: @escaping () -> Void) -> some View {
        Button { Haptics.play(.selection); run() } label: {
            Image(systemName: symbol).font(.system(size: 17, weight: .medium)).foregroundStyle(on ? Color.black : .primary)
                .frame(maxWidth: .infinity, minHeight: 42)
                .background(on ? AnyShapeStyle(Color.notes) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
    }
}

extension Color {
    init(_ mark: NoteRun.Mark) {
        switch mark {
        case .purple: self = .purple
        case .pink: self = .pink
        case .orange: self = .orange
        case .mint: self = .mint
        case .blue: self = .blue
        }
    }
}
