#if os(iOS)
import SwiftUI

/// The round search button at the bottom of the phone: one search over
/// everything the app holds. Letters, calendar events, the people who wrote,
/// folders and mailboxes, each in its own section; the scope under the field
/// narrows it to one of them.
struct GlobalSearch: View {
    @Environment(MailStore.self) private var store
    @Environment(\.listOwnsDetail) private var ownsDetail
    @Environment(\.tabsOnTop) private var tabsOnTop
    var focused: FocusState<Bool>.Binding

    private typealias Kind = SearchEverything.Kind
    private typealias Person = SearchEverything.Person
    private typealias FolderHit = SearchEverything.Folder

    @State private var query = ""
    @State private var kind: Kind = .everything
    @State private var mail: [MessageHeader] = []
    @State private var events: [CalEvent] = []
    @State private var folders: [FolderHit] = []
    @State private var searching = false
    @State private var askingServers = false
    @State private var open: CalEvent?
    @State private var showAllMail = false
    @State private var showAllEvents = false
    @State private var showAllReminders = false
    @State private var showAllNotes = false
    @State private var showAllContacts = false
    @State private var editingReminder: Reminder?
    private let reminderStore = RemindersStore.shared

    private let calendar = CalendarStore.shared
    private let previewCount = 4

    private var needle: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var people: [Person] { SearchEverything.people(in: mail) }

    private var reminders: [Reminder] {
        guard kind == .everything || kind == .reminders, !needle.isEmpty else { return [] }
        return SearchEverything.reminders(needle)
    }

    private var notes: [Note] { (kind == .everything || kind == .notes) && !needle.isEmpty ? SearchEverything.notes(needle) : [] }

    private var contacts: [PersonItem] { (kind == .everything || kind == .contacts) && !needle.isEmpty ? SearchEverything.contacts(needle) : [] }

    private var isEmpty: Bool { contacts.isEmpty && notes.isEmpty && mail.isEmpty && events.isEmpty && folders.isEmpty && reminders.isEmpty }

    var body: some View {
        NavigationStack {
            List {
                if !needle.isEmpty {
                    if kind == .everything || kind == .events { eventsSection }
                    if kind == .everything || kind == .reminders { remindersSection }
                    if kind == .everything || kind == .notes { notesSection }
                    if kind == .everything || kind == .contacts { contactsSection }
                    if kind == .everything || kind == .mail { mailSection }
                    if kind == .everything { peopleSection }
                    if kind == .everything || kind == .folders { foldersSection }
                }
            }
            .listStyle(.insetGrouped)
            .overlay {
                if needle.isEmpty {
                    ContentUnavailableView("Поиск по всему приложению", systemImage: "magnifyingglass",
                                           description: Text("Письма, события календаря, напоминания, заметки, контакты, отправители, папки и ящики."))
                } else if isEmpty && !searching && !askingServers {
                    ContentUnavailableView.search(text: needle)
                }
            }
            .navigationTitle("Поиск")
            .navigationBarTitleDisplayMode(.inline)
            .modifier(TabBarAway(on: false))
            // In the iPad's top bar an active field took the place of the tabs, and nothing led out of it.
            .searchable(text: $query, placement: tabsOnTop ? .navigationBarDrawer(displayMode: .always) : .automatic, prompt: "Поиск")
            .searchPresentationToolbarBehavior(tabsOnTop ? .avoidHidingContent : .automatic)
            .safeAreaBar(edge: .top) { if !needle.isEmpty { KindBar(kind: $kind).transition(.opacity) } }
            .animation(Motion.smooth, value: needle.isEmpty)
            .searchFocused(focused)
            .onAppear { SpareLetterView.prepare() }
            .task { await NotesStore.shared.load(); await PeopleStore.shared.load() }
            .task(id: "\(needle)|\(kind.rawValue)") { await run() }
            .navigationDestination(item: Binding(
                get: { ownsDetail ? store.selectedMessage : nil },
                set: { store.selectedMessage = $0 })
            ) { message in
                MessageDetail(message: message)
            }
            .calendarEventSheet(model: calendar, event: $open)
            .sheet(item: $editingReminder) { r in ReminderEditorSheet(draft: r) { editingReminder = nil } }
        }
    }

    // MARK: Sections

    @ViewBuilder private var eventsSection: some View {
        if !events.isEmpty {
            Section {
                ForEach(showAllEvents ? events : Array(events.prefix(previewCount))) { e in
                    Button { open = e } label: { CalendarEventRow(event: e, showsDate: true) }
                        .buttonStyle(.plain)
                }
            } header: {
                header("События", symbol: "calendar", count: events.count, expanded: $showAllEvents)
            }
        }
    }

    @ViewBuilder private var remindersSection: some View {
        let found = reminders
        if !found.isEmpty {
            Section {
                ForEach(showAllReminders || kind == .reminders ? found : Array(found.prefix(previewCount))) { r in
                    ReminderRowView(reminder: r, tint: reminderStore.list(r.listKey)?.color ?? .blue, showList: true,
                                    onInfo: { editingReminder = r }, onTap: { editingReminder = r })
                }
            } header: {
                header("Напоминания", symbol: "checklist", count: found.count, expanded: kind == .reminders ? nil : $showAllReminders)
            }
        }
    }

    @ViewBuilder private var notesSection: some View {
        let found = notes
        if !found.isEmpty {
            Section {
                ForEach(showAllNotes || kind == .notes ? found : Array(found.prefix(previewCount))) { n in
                    Button { NotesStore.shared.pendingOpen = n.id; store.requestedTab = "notes" } label: {
                        NoteRow(note: n, date: n.modified, folder: NotesStore.shared.name(of: NotesStore.shared.home(of: n)))
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                header("Заметки", symbol: "note.text", count: found.count, expanded: kind == .notes ? nil : $showAllNotes)
            }
        }
    }

    @ViewBuilder private var contactsSection: some View {
        let found = contacts
        if !found.isEmpty {
            Section {
                ForEach(showAllContacts || kind == .contacts ? found : Array(found.prefix(previewCount))) { p in
                    Button { PeopleStore.shared.pendingOpen = p.id; store.requestedTab = "contacts" } label: { PersonRow(person: p) }.buttonStyle(.plain)
                }
            } header: {
                header("Контакты", symbol: "person.crop.circle", count: found.count, expanded: kind == .contacts ? nil : $showAllContacts)
            }
        }
    }

    @ViewBuilder private var mailSection: some View {
        if !mail.isEmpty || askingServers {
            Section {
                ForEach(showAllMail || kind == .mail ? mail : Array(mail.prefix(previewCount)), id: \.self) { m in
                    Button { store.selectedMessage = m } label: { MessageRow(message: m).environment(\.rowFacts, RowFacts(store)) }
                        .buttonStyle(.plain)
                }
                if askingServers { ServerSearchRow() }
            } header: {
                header("Письма", symbol: "envelope", count: mail.count, expanded: kind == .mail ? nil : $showAllMail)
            }
        }
    }

    @ViewBuilder private var peopleSection: some View {
        let list = people
        if list.count > 0 {
            Section {
                ForEach(list) { p in
                    Button { query = p.id } label: {
                        HStack(spacing: 12) {
                            AvatarCluster(people: [.init(address: p.id, name: p.name == p.id ? "" : p.name)], size: 36)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.name).lineLimit(1)
                                if p.name != p.id { Text(p.id).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Label("Люди", systemImage: "person.2").font(.footnote.weight(.semibold))
            }
        }
    }

    @ViewBuilder private var foldersSection: some View {
        if !folders.isEmpty {
            Section {
                ForEach(folders) { f in
                    Button {
                        store.requestedTab = "mail"
                        store.show(MailSelection(scope: .folder, account: f.account, mailbox: f.mailbox))
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: f.symbol).frame(width: 28).foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(f.title).lineLimit(1)
                                Text(f.subtitle).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if f.unread > 0 { Text("\(f.unread)").font(.footnote).foregroundStyle(.secondary) }
                        }
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Label("Папки и ящики", systemImage: "folder").font(.footnote.weight(.semibold))
            }
        }
    }

    private func header(_ title: LocalizedStringKey, symbol: String, count: Int, expanded: Binding<Bool>?) -> some View {
        HStack {
            Label(title, systemImage: symbol).font(.footnote.weight(.semibold))
            Spacer()
            if let expanded, count > previewCount {
                Button(expanded.wrappedValue ? String(localized: "Меньше") : String(localized: "Все: \(count)")) {
                    withAnimation(Motion.smooth) { expanded.wrappedValue.toggle() }
                }
                .font(.footnote).textCase(nil)
            }
        }
    }

    // MARK: Searching

    private func run() async {
        guard !needle.isEmpty else {
            mail = []; events = []; folders = []; searching = false; askingServers = false
            showAllMail = false; showAllEvents = false
            return
        }
        searching = true
        let onServers = (kind == .everything || kind == .mail) && SearchEverything.asksServer(needle)
        askingServers = onServers
        // The letters wait for a pause in typing, as the calendar does.
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        let text = needle
        let wantsMail = kind == .everything || kind == .mail
        let wantsEvents = kind == .everything || kind == .events
        let wantsFolders = kind == .everything || kind == .folders

        async let foundMail = wantsMail ? SearchEverything.letters(text, engine: store.engine) : []
        async let foundEvents = wantsEvents ? SearchEverything.events(text) : []
        let foundFolders = wantsFolders ? SearchEverything.folders(text, store: store) : []

        let m = await foundMail, e = await foundEvents
        guard !Task.isCancelled else { return }
        withAnimation(Motion.smooth) {
            mail = m; events = e; folders = foundFolders
            searching = false
        }
        guard onServers else { return }
        // The mail servers are asked when typing has really stopped.
        try? await Task.sleep(for: .milliseconds(450))
        guard !Task.isCancelled else { return }
        for await found in SearchEverything.onServers(text, accounts: store.accounts.map(\.id), engine: store.engine) {
            guard !Task.isCancelled else { return }
            withAnimation(Motion.smooth) { mail = SearchEverything.merged(mail, found) }
        }
        if !Task.isCancelled { withAnimation(Motion.smooth) { askingServers = false } }
    }
}
/// What to look through. Seven words do not fit a phone side by side, so the bar is as wide as they need
/// and moves under the finger; the chosen word comes to the middle.
private struct KindBar: View {
    @Binding var kind: SearchEverything.Kind
    @State private var position = ScrollPosition(edge: .leading)
    @State private var whole: CGFloat = 0
    @State private var seen: CGFloat = 0

    private static let kinds: [(SearchEverything.Kind, LocalizedStringKey)] = [
        (.everything, "Всё"), (.mail, "Письма"), (.events, "События"), (.reminders, "Напоминания"), (.notes, "Заметки"), (.contacts, "Контакты"), (.folders, "Папки"),
    ]

    var body: some View {
        ScrollView(.horizontal) {
            Picker("Поиск", selection: $kind) { ForEach(Self.kinds, id: \.0) { Text($0.1).tag($0.0) } }
                .pickerStyle(.segmented).labelsHidden().controlSize(.large).fixedSize()
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { whole = $0 }
                .padding(.horizontal, 16)
                .containerRelativeFrame(.horizontal, alignment: .center) { width, _ in max(width, whole + 32) }
        }
        .scrollIndicators(.hidden)
        .scrollPosition($position)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { seen = $0 }
        .padding(.vertical, 6)
        .onChange(of: kind) {
            guard whole + 32 > seen, let i = Self.kinds.firstIndex(where: { $0.0 == kind }) else { return }
            let middle = 16 + whole * (CGFloat(i) + 0.5) / CGFloat(Self.kinds.count) - seen / 2
            withAnimation(Motion.smooth) { position.scrollTo(x: min(max(middle, 0), whole + 32 - seen)) }
        }
    }
}
#endif
