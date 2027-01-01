#if os(macOS)
import AppKit
import Carbon.HIToolbox
import SwiftUI

/// What is typed into the reminders' search field: the field belongs to the window, the results to the page.
@MainActor @Observable
final class MacReminderSearch {
    static let shared = MacReminderSearch()
    var text = ""
}

// MARK: - The keys

/// The keys that open the shared search. Kept as "k|40|1048576": the character (as the menu wants it),
/// the key's number (as the system-wide shortcut wants it) and the modifiers.
struct SearchKeys: Equatable {
    static let defaultsKey = "sharedSearchKeys"
    /// Whether they work while another app is in front.
    static let everywhereKey = "sharedSearchEverywhere"
    static let standard = "k|40|\(NSEvent.ModifierFlags.command.rawValue)"

    let character: String
    let code: UInt16
    let flags: NSEvent.ModifierFlags

    static var current: SearchKeys? { SearchKeys(UserDefaults.standard.string(forKey: defaultsKey) ?? standard) }

    init?(_ stored: String) {
        let p = stored.components(separatedBy: "|")
        guard p.count == 3, p[0].count == 1, let code = UInt16(p[1]), let raw = UInt(p[2]) else { return nil }
        character = p[0]
        self.code = code
        flags = NSEvent.ModifierFlags(rawValue: raw)
    }

    /// What was pressed; nil for a key that cannot be a shortcut (a letter alone).
    init?(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        func isFunction(_ s: String?) -> Bool {
            (s?.unicodeScalars.first).map { (NSF1FunctionKey...NSF20FunctionKey).contains(Int($0.value)) } ?? false
        }
        // With ⌘ every keyboard layout gives its Latin letter, the Russian one too. (F keys lose theirs.)
        let plain = event.charactersIgnoringModifiers
        let function = isFunction(plain)
        guard let c = function ? plain : event.characters(byApplyingModifiers: .command)?.lowercased(), c.count == 1, c != "|",
              let scalar = c.unicodeScalars.first else { return nil }
        guard function || !flags.isDisjoint(with: [.command, .option, .control]),
              function || scalar.value >= 32 && scalar.value < 0xF700 && scalar.value != 127 else { return nil }
        character = c
        code = event.keyCode
        self.flags = flags
    }

    var stored: String { "\(character)|\(code)|\(flags.rawValue)" }

    var shown: String {
        var s = ""
        if flags.contains(.control) { s += "⌃" }
        if flags.contains(.option) { s += "⌥" }
        if flags.contains(.shift) { s += "⇧" }
        if flags.contains(.command) { s += "⌘" }
        let v = Int(character.unicodeScalars.first?.value ?? 0)
        if v == 32 { return s + "␣" }
        if (NSF1FunctionKey...NSF20FunctionKey).contains(v) { return s + "F\(v - NSF1FunctionKey + 1)" }
        return s + character.uppercased()
    }

    var forMenu: KeyboardShortcut? {
        guard let c = character.first else { return nil }
        var m: SwiftUI.EventModifiers = []
        if flags.contains(.control) { m.insert(.control) }
        if flags.contains(.option) { m.insert(.option) }
        if flags.contains(.shift) { m.insert(.shift) }
        if flags.contains(.command) { m.insert(.command) }
        return KeyboardShortcut(KeyEquivalent(c), modifiers: m)
    }

    var carbonFlags: UInt32 {
        var m = 0
        if flags.contains(.control) { m |= controlKey }
        if flags.contains(.option) { m |= optionKey }
        if flags.contains(.shift) { m |= shiftKey }
        if flags.contains(.command) { m |= cmdKey }
        return UInt32(m)
    }

    /// The commands of the menus that stand in the menu bar only in one section (`MacCommands`).
    private static let ofSections: Set<String> = [
        "⌘N", "⌘R", "⌘T", "⌘1", "⌘2", "⌘3", "⌘4", "⌘[", "⌘]", "⇧⌘N", "⇧⌘R", "⇧⌘F", "⇧⌘U", "⇧⌘L", "⇧⌘J", "⌃⌘A",
        "⌥⌘Z", "⌥⌘1", "⌥⌘2", "⌥⌘3",
    ]

    /// Another command of the app's menus has these keys already.
    @MainActor var taken: Bool {
        if Self.ofSections.contains(shown) { return true }
        let own = SearchKeys.current
        if own == self { return false }
        func has(_ menu: NSMenu?) -> Bool {
            (menu?.items ?? []).contains { item in
                if has(item.submenu) { return true }
                guard !item.keyEquivalent.isEmpty, item.keyEquivalent.lowercased() == character else { return false }
                var mask = item.keyEquivalentModifierMask.intersection([.command, .option, .control, .shift])
                if item.keyEquivalent != item.keyEquivalent.lowercased() { mask.insert(.shift) }
                return mask == flags
            }
        }
        return has(NSApp.mainMenu)
    }
}

/// The same keys while another app is in front: the system's own way (`RegisterEventHotKey`), which needs
/// no permission and hears no other key.
@MainActor
final class SystemWideKeys {
    static let shared = SystemWideKeys()
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?

    /// Follows the settings. False when the system did not give the keys: another app has them.
    @discardableResult
    func update() -> Bool {
        if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
        guard UserDefaults.standard.bool(forKey: SearchKeys.everywhereKey), let keys = SearchKeys.current else { return true }
        if handler == nil {
            var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { SharedSearch.shared.toggle(fromOutside: true) } }
                return noErr
            }, 1, &kind, nil, &handler)
        }
        let id = EventHotKeyID(signature: OSType(0x676D_7372), id: 1)
        return RegisterEventHotKey(UInt32(keys.code), keys.carbonFlags, id, GetApplicationEventTarget(), 0, &hotKey) == noErr
    }
}

// MARK: - The button and the panel

/// The search over everything: a magnifier beside the window's three buttons, in every section, and the
/// panel it opens.
@MainActor
final class SharedSearch: NSObject {
    static let shared = SharedSearch()
    private weak var window: NSWindow?
    private var panel: SearchPanel?
    /// When the panel went away by itself: a click on the magnifier closes it first and must not open it again.
    private var closed = Date.distantPast

    /// Puts the magnifier into the window's title bar. Not into the toolbar: that begins right of it and
    /// changes with the section.
    func attach(to window: NSWindow) {
        self.window = window
        guard !window.titlebarAccessoryViewControllers.contains(where: { $0 is SearchAccessory }) else { return }
        window.addTitlebarAccessoryViewController(SearchAccessory())
    }

    @objc func press() { toggle() }

    func toggle(fromOutside: Bool = false) {
        if let panel, panel.isVisible, !fromOutside || NSApp.isActive { close(); return }
        guard closed.timeIntervalSinceNow < -0.25 else { return }
        if fromOutside, !NSApp.isActive || window?.isVisible != true {
            NSApp.activate()
            // A window that was closed comes back as after a click on the Dock.
            if window == nil || (window?.isVisible == false && window?.isMiniaturized == false) {
                NSWorkspace.shared.open(Bundle.main.bundleURL)
            }
        }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        open()
    }

    /// Words said to Siri.
    func search(_ words: String) {
        if panel?.isVisible == true { close() }
        closed = .distantPast
        MailStore.shared.spokenSearch = words
        toggle(fromOutside: true)
    }

    private func open() {
        let panel = SearchPanel(rootView: SharedSearchView(close: { [weak self] in self?.close() }).environment(MailStore.shared))
        panel.left = { [weak self] in self?.close() }
        self.panel = panel
        let area = window.flatMap { $0.isVisible ? $0.frame : nil } ?? NSScreen.main?.visibleFrame ?? .zero
        let size = SharedSearchView.size
        panel.setFrame(NSRect(x: area.midX - size.width / 2, y: area.maxY - size.height - min(90, area.height / 8),
                              width: size.width, height: size.height), display: true)
        if let window, window.isVisible { window.addChildWindow(panel, ordered: .above) }
        panel.makeKeyAndOrderFront(nil)
    }

    #if DEBUG
    /// Tests: the panel with something typed, neither shown nor given the keys.
    func debugPanel(_ query: String) -> NSPanel {
        SharedSearchView.debugQuery = query
        return SearchPanel(rootView: SharedSearchView(close: { print("SEARCH closed") }).environment(MailStore.shared))
    }
    static func debugOpen(_ i: Int) { SharedSearchView.debugOpen?(i) }
    #endif

    func close() {
        guard let panel else { return }
        self.panel = nil
        closed = .now
        panel.left = nil
        let inFront = panel.isKeyWindow
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        if inFront { window?.makeKey() }
    }
}

private final class SearchAccessory: NSTitlebarAccessoryViewController {
    init() {
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .leading
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let title = String(localized: "Общий поиск")
        let button = NSButton(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: title) ?? NSImage(),
                              target: SharedSearch.shared, action: #selector(SharedSearch.press))
        button.bezelStyle = .toolbar
        button.showsBorderOnlyWhileMouseInside = true
        button.symbolConfiguration = .init(pointSize: 14, weight: .medium)
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.identifier = .init("sharedSearch")
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 38, height: 28))
        button.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(button)
        NSLayoutConstraint.activate([
            button.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
            button.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: 30), button.heightAnchor.constraint(equalToConstant: 26),
        ])
        view = holder
    }
}

/// Without a title bar, but able to take the keys; gone as soon as something else is clicked.
private final class SearchPanel: NSPanel {
    var left: (() -> Void)?

    init(rootView: some View) {
        super.init(contentRect: NSRect(origin: .zero, size: SharedSearchView.size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = true
        collectionBehavior = [.fullScreenAuxiliary, .transient]
        animationBehavior = .utilityWindow
        contentView = NSHostingView(rootView: rootView)
    }

    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { left?() }
    override func resignKey() {
        super.resignKey()
        left?()
    }
}

private struct SharedSearchView: View {
    /// The room the panel may take; what it does not fill is see-through and lets clicks by.
    static let size = CGSize(width: 680, height: 600)

    #if DEBUG
    static var debugQuery = ""
    static var debugOpen: ((Int) -> Void)?
    #endif

    let close: () -> Void
    @Environment(MailStore.self) private var store
    @State private var query = ""
    @State private var kind = SearchEverything.Kind.everything
    @State private var letters: [MessageHeader] = []
    @State private var events: [CalEvent] = []
    @State private var folders: [SearchEverything.Folder] = []
    @State private var searching = false
    /// The row the arrows stand on.
    @State private var at = 0
    @FocusState private var typing: Bool

    private enum Hit: Hashable {
        case letter(MessageHeader), event(CalEvent), reminder(Reminder), note(Note), contact(PersonItem), person(SearchEverything.Person), folder(SearchEverything.Folder)
    }

    private struct Group: Identifiable {
        let id: SearchEverything.Kind
        let title: LocalizedStringKey
        let total: Int
        let hits: [Hit]
        /// The number of its first row, counted through all groups.
        var first = 0
    }

    private var needle: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var groups: [Group] {
        guard !needle.isEmpty else { return [] }
        let all = kind == .everything
        func some<T>(_ list: [T], _ hit: (T) -> Hit) -> [Hit] { (all ? Array(list.prefix(4)) : list).map(hit) }
        let reminders = all || kind == .reminders ? SearchEverything.reminders(needle) : []
        let notes = all || kind == .notes ? SearchEverything.notes(needle) : []
        let contacts = all || kind == .contacts ? SearchEverything.contacts(needle) : []
        let people = all ? SearchEverything.people(in: letters) : []
        var out: [Group] = [
            Group(id: .mail, title: "Письма", total: letters.count, hits: some(letters, Hit.letter)),
            Group(id: .events, title: "События", total: events.count, hits: some(events, Hit.event)),
            Group(id: .reminders, title: "Напоминания", total: reminders.count, hits: some(reminders, Hit.reminder)),
            Group(id: .notes, title: "Заметки", total: notes.count, hits: some(notes, Hit.note)),
            Group(id: .contacts, title: "Контакты", total: contacts.count, hits: some(contacts, Hit.contact)),
            Group(id: .everything, title: "Люди", total: people.count, hits: people.map(Hit.person)),
            Group(id: .folders, title: "Папки и ящики", total: folders.count, hits: some(folders, Hit.folder)),
        ].filter { !$0.hits.isEmpty }
        var n = 0
        for i in out.indices { out[i].first = n; n += out[i].hits.count }
        return out
    }

    var body: some View {
        let groups = groups
        VStack(spacing: 0) {
            field(groups)
            if !needle.isEmpty {
                Picker("", selection: $kind) {
                    ForEach(SearchEverything.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .padding(.horizontal, 16).padding(.bottom, 10)
                Divider()
                if groups.isEmpty {
                    nothing
                } else {
                    results(groups)
                }
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.separator, lineWidth: 0.5) }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: .black.opacity(0.28), radius: 22, y: 8)
        .padding(30)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .top)
        .onAppear {
            if let said = store.spokenSearch { (query, store.spokenSearch) = (said, nil) }
            typing = true
            #if DEBUG
            if !Self.debugQuery.isEmpty { query = Self.debugQuery }
            #endif
        }
        #if DEBUG
        .onChange(of: at) { _, now in print("SEARCH row", now) }
        .onChange(of: groups.flatMap(\.hits), initial: true) { _, hits in
            guard !Self.debugQuery.isEmpty else { return }
            Self.debugOpen = { (i: Int) in
                guard hits.indices.contains(i) else { return }
                if case .person = hits[i] { return }
                print("SEARCH opens", hits[i])
                open(hits[i])
            }
            print("SEARCH", groups.map { "\($0.id.rawValue) \($0.hits.count)/\($0.total) from \($0.first)" })
        }
        #endif
        .task(id: "\(needle)|\(kind.rawValue)") { await run() }
        .onChange(of: needle) { at = 0 }
        .onChange(of: kind) { at = 0 }
    }

    /// Nothing so far, or nothing at all.
    private var nothing: some View {
        VStack {
            if searching { ServerSearchRow() } else { Text("Нет результатов").foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }

    private func field(_ groups: [Group]) -> some View {
        let hits = groups.flatMap(\.hits)
        return HStack(spacing: 12) {
            Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(.secondary)
            TextField("Поиск по всему приложению", text: $query)
                .textFieldStyle(.plain).font(.title2)
                .focused($typing)
                .onKeyPress(.downArrow) { at = min(at + 1, max(hits.count - 1, 0)); return .handled }
                .onKeyPress(.upArrow) { at = max(at - 1, 0); return .handled }
                .onKeyPress(.escape) { close(); return .handled }
                .onSubmit { if hits.indices.contains(at) { open(hits[at]) } }
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                    .buttonStyle(.plain).accessibilityLabel("Очистить")
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 16)
    }

    private func results(_ groups: [Group]) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(groups) { group in
                        HStack {
                            Text(group.title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                            Spacer()
                            if group.total > group.hits.count {
                                Button("Все: \(group.total)") { kind = group.id }.buttonStyle(.plain).font(.subheadline).foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 2)
                        ForEach(Array(group.hits.enumerated()), id: \.element) { i, hit in
                            Button { open(hit) } label: { row(hit, chosen: at == group.first + i) }
                                .buttonStyle(.plain)
                                .id(group.first + i)
                        }
                    }
                }
                .padding(.horizontal, 10).padding(.bottom, 12)
            }
            .frame(maxHeight: 420)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: at) { _, now in reader.scrollTo(now) }
        }
    }

    // MARK: A row

    private func row(_ hit: Hit, chosen: Bool) -> some View {
        HStack(spacing: 10) {
            mark(hit).font(.body).frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(title(hit)).lineLimit(1)
                let more = subtitle(hit)
                if !more.isEmpty { Text(more).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 8)
            if let d = date(hit) { Text(d).font(.callout).foregroundStyle(.secondary).monospacedDigit().lineLimit(1) }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(chosen ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
    }

    @ViewBuilder private func mark(_ hit: Hit) -> some View {
        switch hit {
        case .letter(let m): Image(systemName: m.seen ? "envelope.open" : "envelope").foregroundStyle(Color.accentColor)
        case .event(let e): Circle().fill(e.color).frame(width: 11, height: 11)
        case .reminder(let r):
            Image(systemName: r.completed ? "circle.inset.filled" : "circle").foregroundStyle(RemindersStore.shared.list(r.listKey)?.color ?? .blue)
        case .note: Image(systemName: "note.text").foregroundStyle(Color.notes)
        case .person: Image(systemName: "person.crop.circle").foregroundStyle(.secondary)
        case .contact(let p): PersonAvatar(person: p, size: 22)
        case .folder(let f): Image(systemName: f.symbol).foregroundStyle(Color.accentColor)
        }
    }

    private func title(_ hit: Hit) -> String {
        let text = switch hit {
        case .letter(let m): m.subject
        case .event(let e): e.title
        case .reminder(let r): r.title
        case .note(let n): n.title
        case .person(let p): p.name
        case .contact(let p): p.title
        case .folder(let f): f.title
        }
        if text.isEmpty { return if case .letter = hit { String(localized: "(без темы)") } else { String(localized: "Без названия") } }
        return text
    }

    private func subtitle(_ hit: Hit) -> String {
        switch hit {
        case .letter(let m): m.fromName.isEmpty ? m.fromAddr : m.fromName
        case .event(let e): e.location
        case .reminder(let r): RemindersStore.shared.list(r.listKey)?.title ?? ""
        case .note(let n): n.preview
        case .person(let p): p.name == p.id ? "" : p.id
        case .contact(let p): p.detail.isEmpty ? p.emails.first?.text ?? p.phones.first?.text ?? "" : p.detail
        case .folder(let f): f.subtitle
        }
    }

    private func date(_ hit: Hit) -> String? {
        let day = Date.FormatStyle.dateTime.day().month(.abbreviated).year()
        switch hit {
        case .letter(let m): return Date(timeIntervalSince1970: TimeInterval(m.dateUnix)).formatted(day)
        case .event(let e): return e.start.formatted(e.allDay ? day : day.hour().minute())
        case .reminder(let r): return r.due?.formatted(day)
        case .note(let n): return n.modified.formatted(day)
        case .person, .contact: return nil
        case .folder(let f): return f.unread > 0 ? "\(f.unread)" : nil
        }
    }

    // MARK: Opening

    private func open(_ hit: Hit) {
        func show(_ section: String) { UserDefaults.standard.set(section, forKey: "desktopSection") }
        switch hit {
        case .letter(let m):
            show("mail")
            store.open(m)
            store.requestedTab = nil
        case .event(let e):
            UserDefaults.standard.set("day", forKey: "macCalendarLevel")
            MacCalState.shared.go(to: e.start)
            MacCalState.shared.picked = e.id
            show("calendar")
        case .reminder(let r):
            RemindersStore.shared.pendingOpen = r.id
            show("reminders")
        case .note(let n):
            NotesStore.shared.pendingOpen = n.id
            show("notes")
        case .contact(let p):
            PeopleStore.shared.pendingOpen = p.id
            show("contacts")
        case .person(let p):
            // The letters of that person: the search goes on.
            query = p.id
            return
        case .folder(let f):
            show("mail")
            store.show(MailSelection(scope: .folder, account: f.account, mailbox: f.mailbox))
        }
        close()
    }

    private func run() async {
        let text = needle, what = kind
        await NotesStore.shared.load()
        await PeopleStore.shared.load()
        guard !text.isEmpty else { letters = []; events = []; folders = []; searching = false; return }
        searching = true
        // Waits for a pause in typing.
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
        let all = what == .everything
        async let mail = all || what == .mail ? SearchEverything.letters(text, engine: store.engine) : []
        async let found = all || what == .events ? SearchEverything.events(text) : []
        let boxes = all || what == .folders ? SearchEverything.folders(text, store: store) : []
        let (m, e) = await (mail, found)
        guard !Task.isCancelled else { return }
        letters = m; events = e; folders = boxes
        guard all || what == .mail, SearchEverything.asksServer(text) else { searching = false; return }
        // The mail servers are asked when typing has really stopped; the wheel turns until all have answered.
        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled else { return }
        for await more in SearchEverything.onServers(text, accounts: store.accounts.map(\.id), engine: store.engine) {
            guard !Task.isCancelled else { return }
            letters = SearchEverything.merged(letters, more)
        }
        if !Task.isCancelled { searching = false }
    }
}

// MARK: - Settings

/// The keys of the shared search in the settings window: click, then press the new ones.
struct SharedSearchSettings: View {
    @AppStorage(SearchKeys.defaultsKey) private var stored = SearchKeys.standard
    @AppStorage(SearchKeys.everywhereKey) private var everywhere = false
    @State private var recording = false
    @State private var monitor: Any?
    @State private var problem: String?

    var body: some View {
        Section {
            LabeledContent("Сочетание клавиш") {
                HStack(spacing: 8) {
                    Button { recording ? stop() : record() } label: {
                        Text(recording ? String(localized: "Нажмите клавиши…") : SearchKeys(stored)?.shown ?? "—").frame(minWidth: 70)
                    }
                    if stored != SearchKeys.standard {
                        Button("Сбросить") { stop(); stored = SearchKeys.standard; apply() }
                    }
                }
            }
            Toggle("Работает и из других приложений", isOn: $everywhere)
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange) }
        } header: {
            Text("Общий поиск")
        } footer: {
            Text("Ищет сразу письма, события, напоминания, людей и папки. Кнопка с лупой стоит рядом с кнопками окна.")
        }
        .onChange(of: everywhere) { apply() }
        .onDisappear { stop() }
    }

    private func record() {
        recording = true
        problem = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated {
                if event.keyCode == UInt16(kVK_Escape) { stop(); return }
                guard let keys = SearchKeys(event) else { return }
                if keys.taken {
                    problem = String(localized: "Эти клавиши уже заняты в меню приложения.")
                } else {
                    stored = keys.stored
                    stop()
                    apply()
                }
            }
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
    }

    private func apply() {
        problem = SystemWideKeys.shared.update() ? nil : String(localized: "Эти клавиши уже заняты другой программой.")
    }
}
#endif
