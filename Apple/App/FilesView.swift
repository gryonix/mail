import QuickLook
import SwiftUI

/// "Files" among the Favourites: what came with the letters of every mailbox, newest first. A touch opens the
/// file, the envelope beside it the letter it came with. (On the Mac: a click shows the letter, two open the file.)
struct FilesView: View {
    /// Pushed on the phone, with the search field at the bottom as in a folder.
    var folderStyle = false
    @Environment(MailStore.self) private var store
    @Environment(\.listOwnsDetail) private var ownsDetail
    @AppStorage("filesKind") private var kindRaw = 0
    @State private var typed = ""
    @State private var files: [LetterFile] = []
    @State private var limit: UInt32 = 200
    @State private var loaded = false
    /// Letters nobody has looked into yet are being asked about.
    @State private var looking = false
    @State private var opening: String?
    @State private var previewURL: URL?
    #if os(macOS)
    @Environment(\.sectionShown) private var sectionShown
    @State private var chosen: String?
    #endif

    private static let kinds: [FileKind] = [.all, .pdf, .picture, .document, .other]
    private var kind: FileKind { Self.kinds.indices.contains(kindRaw) ? Self.kinds[kindRaw] : .all }

    /// The Mac has one search field for the window.
    private var query: String {
        #if os(macOS)
        store.searchText
        #else
        typed
        #endif
    }

    private struct Asked: Equatable { var accounts: [String], query: String, kind: Int, limit: UInt32, tick: Int }
    private var asked: Asked { Asked(accounts: store.shownAccounts.map(\.id), query: query, kind: kindRaw, limit: limit, tick: store.cacheTick) }

    var body: some View {
        list
            .listStyle(.inset)
            .overlay {
                if files.isEmpty, loaded, !looking || !query.isEmpty {
                    if query.isEmpty { ContentUnavailableView("Файлов нет", systemImage: "paperclip") } else { ContentUnavailableView.search(text: query) }
                } else if files.isEmpty {
                    ProgressView()
                }
            }
            .quickLookPreview($previewURL)
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    #if os(macOS)
                    MacListHeader(name: Favourites.title(of: .files), subtitle: subtitle)
                    #endif
                    FocusNote(kind: .mailboxes, stands: true)
                }
            }
            .toolbar { tools }
            #if os(iOS)
            .modifier(ListTitle(folderStyle: folderStyle, title: Favourites.title(of: .files), subtitle: subtitle))
            .searchable(text: $typed, prompt: "Имя файла или отправитель")
            .modifier(TabBarAway(on: folderStyle))
            .modifier(OpensLetter(on: folderStyle && ownsDetail))
            #else
            .navigationTitle("")
            #endif
            .task(id: asked) { await read() }
            .task(id: store.shownAccounts.map(\.id)) { await look() }
    }

    // MARK: Rows

    private var months: [(title: String, files: [LetterFile])] {
        var out: [(title: String, files: [LetterFile])] = []
        for f in files {
            let date = Date(timeIntervalSince1970: TimeInterval(f.letter.dateUnix))
            let name = date.formatted(.dateTime.month(.wide).year()), title = name.prefix(1).uppercased() + name.dropFirst()
            if out.last?.title == title { out[out.count - 1].files.append(f) } else { out.append((title, [f])) }
        }
        return out
    }

    @ViewBuilder
    private var rows: some View {
        ForEach(months, id: \.title) { month in
            Section(month.title) {
                ForEach(month.files, id: \.key) { f in
                    row(f).onAppear { if f.key == files.last?.key, files.count >= Int(limit) { limit += 200 } }
                }
            }
        }
        if looking {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Ищем файлы в старых письмах…").font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .listRowSeparator(.hidden)
        }
    }

    #if os(macOS)
    private var list: some View {
        List(selection: $chosen) { rows }
            .contextMenu(forSelectionType: String.self) { keys in
                if let f = file(keys) { menu(f) }
            } primaryAction: { keys in
                if let f = file(keys) { open(f) }
            }
            .onChange(of: chosen) { _, key in if let f = file(key.map { [$0] } ?? []) { store.selectedMessage = f.letter } }
            .onKeyPress(.space) { if let f = file(chosen.map { [$0] } ?? []) { open(f); return .handled }; return .ignored }
    }

    private func file(_ keys: Set<String>) -> LetterFile? { keys.first.flatMap { k in files.first { $0.key == k } } }
    #else
    private var list: some View { List { rows } }
    #endif

    private func row(_ f: LetterFile) -> some View {
        HStack(spacing: 12) {
            #if os(iOS)
            Button { open(f) } label: { face(f) }.buttonStyle(.plain)
            Button { show(f) } label: { Image(systemName: "envelope").frame(width: 44, height: 44).contentShape(Rectangle()) }
                .buttonStyle(.borderless)
                .accessibilityLabel("Показать письмо")
            #else
            face(f)
            #endif
        }
        #if os(iOS)
        .grows(Grow.letter(f.letter))
        .contextMenu { menu(f) }
        #endif
    }

    private func face(_ f: LetterFile) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Image(systemName: f.file.symbol).font(.title2).foregroundStyle(.tint).opacity(opening == f.key ? 0 : 1)
                if opening == f.key { ProgressView().controlSize(.small) }
            }
            .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(f.file.filename).lineLimit(1).truncationMode(.middle)
                Text(f.letter.fromName.isEmpty ? f.letter.fromAddr : f.letter.fromName)
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                Text("\(MailFormat.listDate(f.letter.dateUnix)) · \(MailFormat.size(f.file.size))")
                    .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func menu(_ f: LetterFile) -> some View {
        Button("Открыть", systemImage: "eye") { open(f) }
        Button("Показать письмо", systemImage: "envelope") { show(f) }
        Divider()
        #if os(iOS)
        Button("Поделиться", systemImage: "square.and.arrow.up") { take(f) { AttachmentPresenter.share($0) } }
        Button("Сохранить в Файлы", systemImage: "folder") { take(f) { AttachmentPresenter.saveToFiles($0) } }
        #else
        Button("Сохранить…", systemImage: "square.and.arrow.down") { take(f) { AttachmentSaver.save($0, suggesting: f.file.filename) } }
        #endif
    }

    // MARK: Toolbar

    private var subtitle: String {
        kind == .all ? String(localized: "Файлов: \(files.count)") : "\(Self.title(kind)) · \(files.count)"
    }

    private static func title(_ kind: FileKind) -> String {
        switch kind {
        case .all: String(localized: "Все файлы")
        case .pdf: "PDF"
        case .picture: String(localized: "Фото")
        case .document: String(localized: "Документы")
        case .other: String(localized: "Другие файлы")
        }
    }

    private static func symbol(_ kind: FileKind) -> String {
        switch kind {
        case .all: "tray.full"
        case .pdf: "doc.richtext"
        case .picture: "photo"
        case .document: "doc.text"
        case .other: "doc"
        }
    }

    private var filter: some View {
        Menu {
            Picker("Фильтр", selection: $kindRaw) {
                ForEach(Self.kinds.indices, id: \.self) { i in
                    Label(Self.title(Self.kinds[i]), systemImage: Self.symbol(Self.kinds[i])).tag(i)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label("Фильтр", systemImage: kind == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
        }
    }

    @ToolbarContentBuilder
    private var tools: some ToolbarContent {
        #if os(iOS)
        if folderStyle {
            ToolbarItem(placement: .bottomBar) { filter }
            BarSpace(.fixed, placement: .bottomBar)
            BottomSearch()
        } else {
            ToolbarItem { MailboxChooser() }
            ToolbarItem { filter }
        }
        #else
        if sectionShown {
            ToolbarItem { MailboxChooser() }
            ToolbarItem { filter }
            ToolbarItem {
                Button { store.compose() } label: { Label("Новое письмо", systemImage: "square.and.pencil") }.help("Новое письмо")
            }
        }
        #endif
    }

    // MARK: Reading

    private func read() async {
        // Typing, and letters coming in one after another, are waited for.
        if loaded { try? await Task.sleep(for: .milliseconds(250)) }
        guard !Task.isCancelled else { return }
        let (engine, a, kind) = (store.engine, asked, kind)
        let found = await Task.detached(priority: .userInitiated) {
            (try? engine.letterFiles(accountIds: a.accounts, query: a.query, kind: kind, limit: a.limit)) ?? []
        }.value
        guard !Task.isCancelled else { return }
        if files != found { withAnimation(loaded ? Motion.smooth : nil) { files = found } }
        loaded = true
    }

    /// Asks the servers which letters carry something, until every one is known.
    private func look() async {
        looking = true
        defer { looking = false }
        for account in store.shownAccounts {
            while !Task.isCancelled, let n = try? await store.engine.lookForFiles(accountId: account.id, count: 200), n > 0 { await read() }
        }
    }

    // MARK: Opening

    private func take(_ f: LetterFile, _ then: @escaping @MainActor (URL) -> Void) {
        guard opening == nil else { return }
        opening = f.key
        Task {
            let url = await store.file(f)
            opening = nil
            if let url { then(url) }
        }
    }

    private func open(_ f: LetterFile) {
        take(f) { url in if !WalletPresenter.open(url, mime: f.file.mimeType) { previewURL = url } }
    }

    private func show(_ f: LetterFile) {
        Haptics.play(.selection)
        store.selectedMessage = f.letter
    }
}

#if os(iOS)
/// The letter is a page of this stack on the phone; in the columns it stands beside the list.
struct OpensLetter: ViewModifier {
    @Environment(MailStore.self) private var store
    let on: Bool

    func body(content: Content) -> some View {
        content.navigationDestination(item: Binding(get: { on ? store.selectedMessage : nil }, set: { store.selectedMessage = $0 })) {
            MessageDetail(message: $0).grown(Grow.letter($0))
        }
    }
}
#endif

extension LetterFile {
    var key: String { "\(letter.accountId)|\(letter.mailbox)|\(letter.uid)|\(file.index)" }
}

extension AttachmentInfo {
    var symbol: String {
        switch mimeType.split(separator: "/").first.map(String.init) {
        case "image": return "photo"
        case "video": return "film"
        case "audio": return "waveform"
        case "text": return "doc.text"
        default:
            if WalletTicket.isTicket(name: filename, mime: mimeType) { return "wallet.pass" }
            switch (filename as NSString).pathExtension.lowercased() {
            case "pdf": return "doc.richtext"
            case "zip", "rar", "7z", "gz": return "doc.zipper"
            case "xls", "xlsx", "numbers", "csv": return "tablecells"
            case "ppt", "pptx", "key": return "rectangle.on.rectangle"
            case "doc", "docx", "pages", "rtf", "odt": return "doc.text"
            default: return mimeType == "application/pdf" ? "doc.richtext" : "doc"
            }
        }
    }
}

extension MailStore {
    /// The file itself. A letter only its outline is known of is fetched first, and its files may be numbered
    /// otherwise than in the outline: the name decides.
    func file(_ f: LetterFile) async -> URL? {
        guard let body = await body(for: f.letter) else { return nil }
        let same = body.attachments.filter { $0.filename == f.file.filename }
        guard let item = same.first(where: { $0.index == f.file.index }) ?? same.first
                ?? body.attachments.first(where: { $0.index == f.file.index && $0.mimeType == f.file.mimeType }) else {
            report(message: String(localized: "Этого файла в письме больше нет."))
            return nil
        }
        return await attachmentFile(for: f.letter, item)
    }
}

#if os(macOS)
@MainActor
enum AttachmentSaver {
    static func save(_ source: URL, suggesting name: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        guard panel.runModal() == .OK, let target = panel.url else { return }
        try? FileManager.default.removeItem(at: target)
        try? FileManager.default.copyItem(at: source, to: target)
    }
}
#endif
