import SwiftUI

/// What the app does with the person's data, on the site (App Store guideline 5.1.1: within reach in the app).
struct PrivacyPolicyLink: View {
    var body: some View {
        Link(destination: URL(string: "https://gryonix.com/legal/#privacy")!) {
            Label { Text("Политика конфиденциальности").foregroundStyle(Color.primary) } icon: { Image(systemName: "hand.raised") }
        }
    }
}

/// The pages of the settings, in the order they stand in. The iPhone and the iPad show them as a section of the app, the
/// Mac in the window behind ⌘,.
enum SettingsPlace: Hashable {
    /// The list of them all.
    case home
    case mailbox(String)
    /// The same on every device: the first of the settings.
    case sync
    /// The person's own card.
    case myData
    case delivery, list, swipes, reading, compose, senders, newsletters
    case sections, calendar, reminders, notes, contacts, island
    case intelligence, siri, exchange, general, privacy

    struct Group: Identifiable {
        let id: String, title: String, note: String, places: [SettingsPlace]
    }

    @MainActor static func all(_ store: MailStore) -> [SettingsPlace] { [.myData, .sync] + store.allAccounts.map { .mailbox($0.id) } + groups.flatMap(\.places) }
    /// What a page is remembered by.
    var key: String { if case .mailbox(let id) = self { "mailbox|" + id } else { "\(self)" } }

    @MainActor static var groups: [Group] {
        [Group(id: "mail", title: String(localized: "Почта"),
               note: String(localized: "Как приходят и выглядят письма во всех ящиках. То, что у ящика своё (имя, подпись, сервер), — на его странице."),
               places: [.delivery, .list, .swipes, .reading, .compose, .senders, .newsletters]),
         Group(id: "sections", title: String(localized: "Разделы"),
               note: String(localized: "Какие разделы есть в приложении, в каком порядке они стоят и как работает каждый из них."),
               places: [.sections, .calendar, .reminders, .notes, .contacts] + islandPage),
         Group(id: "app", title: String(localized: "Приложение"),
               note: String(localized: "ИИ работает прямо на устройстве. «Импорт и экспорт»: календари, списки, заметки и контакты из других приложений и обратно."),
               places: [.intelligence, .siri, .exchange] + ownPages + [.privacy])]
    }

    #if os(macOS)
    private static let islandPage: [SettingsPlace] = [], ownPages: [SettingsPlace] = [.general]
    #else
    private static let islandPage: [SettingsPlace] = [.island], ownPages: [SettingsPlace] = []
    #endif

    @MainActor var title: String {
        switch self {
        case .home: String(localized: "Настройки")
        case .mailbox(let id): MailStore.shared.allAccounts.first { $0.id == id }.map(MailStore.shared.name) ?? ""
        case .delivery: String(localized: "Доставка и push")
        case .list: SettingsPages.word("Список писем")
        case .swipes: SettingsPages.word("Жесты")
        case .reading: SettingsPages.word("Письма")
        case .compose: SettingsPages.word("Создание письма")
        case .senders: String(localized: "Отправители")
        case .newsletters: String(localized: "Все рассылки")
        case .sections: String(localized: "Порядок разделов")
        case .calendar: String(localized: "Календарь")
        case .reminders: String(localized: "Напоминания")
        case .notes: String(localized: "Заметки")
        case .contacts: String(localized: "Контакты")
        case .island: "Dynamic Island"
        case .intelligence: String(localized: "ИИ и перевод")
        case .siri: "Siri"
        case .sync: String(localized: "Синхронизация")
        case .myData: String(localized: "Мои данные")
        case .exchange: String(localized: "Импорт и экспорт")
        case .general: String(localized: "Основные")
        case .privacy: String(localized: "Приватность")
        }
    }

    var symbol: String {
        switch self {
        case .home, .general: "gearshape"
        case .mailbox: "at"
        case .delivery: "bell.badge"
        case .list: "list.bullet.rectangle"
        case .swipes: "hand.draw"
        case .reading: "envelope.open"
        case .compose: "square.and.pencil"
        case .senders: "person.2"
        case .newsletters: "newspaper"
        case .sections: "square.grid.2x2"
        case .calendar: "calendar"
        case .reminders: "checklist"
        case .notes: "note.text"
        case .contacts: "person.crop.circle"
        case .island: "platter.filled.top.iphone"
        case .intelligence: "sparkles"
        case .siri: "waveform"
        case .sync: "arrow.triangle.2.circlepath.icloud"
        case .myData: "person.text.rectangle"
        case .exchange: "arrow.up.arrow.down.square"
        case .privacy: "hand.raised"
        }
    }

    /// The pages of the bundle that are drawn on it: the search looks through them.
    private var files: [String] {
        switch self {
        case .delivery: ["Delivery"]
        case .list: ["MailList"]
        case .swipes: ["Swipes"]
        case .reading: ["Reading"]
        case .compose: ["Compose"]
        case .calendar: ["Calendar"]
        case .reminders: ["Reminders"]
        case .notes: ["Notes"]
        case .contacts: ["Contacts"]
        case .island: ["Island"]
        case .intelligence: ["Translate"]
        default: []
        }
    }

    /// What else is on it.
    @MainActor private var words: [String] {
        switch self {
        case .delivery: [String(localized: "Push-сервер"), String(localized: "Звук новой почты"), String(localized: "Новая почта на Dynamic Island")]
        case .mailbox: [String(localized: "Подпись"), String(localized: "Сервер и вход"), String(localized: "Использовать для"), String(localized: "Внешний контент"),
                        String(localized: "Отправлять также с адресов"), String(localized: "Подпись и шифрование (S/MIME)"), String(localized: "Папки на сервере")]
        case .sync: [String(localized: "Синхронизация через iCloud"), String(localized: "Устройства"), OwnPart.name, String(localized: "Календарь"), String(localized: "Напоминания"), String(localized: "Заметки"), String(localized: "Контакты"),
                     String(localized: "Перенос на другое устройство")]
        case .myData: [String(localized: "Моя карточка"), String(localized: "Дом"), String(localized: "Работа"), String(localized: "Мои места")]
        case .sections: [KeptPlaceSection.title]
        case .newsletters: [String(localized: "Отписаться")]
        case .senders: ["VIP", String(localized: "Заблокированные отправители"), String(localized: "Свои адреса")]
        case .calendar: [String(localized: "Календарь по умолчанию"), String(localized: "Календари")]
        case .exchange: [String(localized: "Календарь"), String(localized: "Напоминания"), String(localized: "Заметки"), String(localized: "Контакты"),
                         String(localized: "Импортировать из Apple"), String(localized: "Импортировать заметки"), String(localized: "Импортировать из файла"), String(localized: "Экспортировать всё"), String(localized: "Резервная копия"), String(localized: "Постоянный доступ")]
        case .island: [String(localized: "Порядок строк")]
        case .intelligence: [String(localized: "Пример ответа"), String(localized: "Словарь"), String(localized: "Избранные языки"), String(localized: "Переводчик"), String(localized: "Загруженные языки")]
        default: []
        }
    }

    /// What of it has these letters in its name; the page itself is an empty line.
    @MainActor func hits(_ query: String) -> [String] {
        let all = files.flatMap(SettingsPages.blocks).flatMap(\.items).map(\.title) + words
        var seen: Set<String> = []
        let found = all.filter { $0.localizedCaseInsensitiveContains(query) && seen.insert($0).inserted }
        return found.isEmpty && title.localizedCaseInsensitiveContains(query) ? [""] : found
    }
}

// MARK: - A page

struct SettingsPageView: View {
    @Environment(MailStore.self) private var store
    let place: SettingsPlace

    var body: some View {
        page
            .formStyle(.grouped)
            .navigationTitle(place.title)
            .inlineNavigationTitle()
    }

    @ViewBuilder private var page: some View {
        switch place {
        case .home: Color.clear
        case .mailbox(let id): MailboxPage(accountID: id)
        case .delivery: DeliveryPage()
        case .list: Form { SettingsBlocks(file: "MailList") }
        case .swipes: Form { SettingsBlocks(file: "Swipes") }
        case .reading: Form { SettingsBlocks(file: "Reading") }
        case .compose:
            Form {
                if store.accounts.count > 1 {
                    Section { DefaultSendPicker() } footer: { Text("Ответ всегда уходит с того ящика, на который пришло письмо.") }
                }
                SettingsBlocks(file: "Compose")
            }
        case .senders:
            let _ = store.objectWillChangeTick
            Form {
                Section {
                    NavigationLink { VIPSendersView() } label: { counted("VIP", "star", VIP.all.count) }
                    NavigationLink { BlockedSendersView() } label: { counted("Заблокированные отправители", "nosign", Blocklist.all.count) }
                }
                OwnAddressesSection()
            }
        case .newsletters: NewslettersPage()
        case .sections:
            #if os(iOS)
            List { SectionsList(); KeptPlaceSection() }.environment(\.editMode, .constant(.active))
            #else
            Form { SectionsList(); KeptPlaceSection() }
            #endif
        case .calendar: CalendarSettingsPage()
        case .reminders: Form { SettingsBlocks(file: "Reminders") }
        case .notes: NotesSettingsPage()
        case .contacts: Form { SettingsBlocks(file: "Contacts") }
        case .island:
            #if os(iOS)
            IslandSettingsView(model: .shared)
            #else
            EmptyView()
            #endif
        case .intelligence: AISettingsView()
        case .siri: SiriPage()
        case .sync: SyncPage()
        case .myData: MyDataPage()
        case .exchange: ExchangePage()
        case .general:
            #if os(macOS)
            MacGeneralSettings()
            #else
            EmptyView()
            #endif
        case .privacy: PrivacyPage()
        }
    }

    private func counted(_ title: LocalizedStringKey, _ symbol: String, _ count: Int) -> some View {
        LabeledContent { Text(count, format: .number) } label: { Label(title, systemImage: symbol) }
    }
}

private struct CalendarSettingsPage: View {
    @Bindable private var model = CalendarStore.shared

    var body: some View {
        Form {
            Section {
                if !model.newEventCalendars.isEmpty { DefaultCalendarPicker() }
                NavigationLink { ShownCalendarsPage() } label: { Label("Календари", systemImage: "checkmark.circle") }
            } footer: {
                Text("Сюда попадают новые события, если в самом событии не выбран другой календарь.")
            }
            SettingsBlocks(file: "Calendar")
            #if os(macOS)
            CalendarShareSection()
            #endif
        }
        .task { await model.start() }
    }
}

/// Which calendars are shown at all: the app's own, a mailbox's, the system's, subscriptions, each with its colour.
private struct ShownCalendarsPage: View {
    @Bindable private var model = CalendarStore.shared

    var body: some View {
        Form {
            if model.sources.isEmpty { Section { Text("Календарей пока нет.").foregroundStyle(.secondary) } }
            ForEach(model.sources) { source in
                Section {
                    ForEach(source.calendars) { cal in
                        Toggle(isOn: Binding(get: { !model.hidden.contains(cal.id) }, set: { on in if on { model.hidden.remove(cal.id) } else { model.hidden.insert(cal.id) } })) {
                            HStack(spacing: 10) { Circle().fill(cal.color).frame(width: 12, height: 12); Text(cal.title) }
                        }
                    }
                } header: { Text(source.title) } footer: {
                    if source.id == model.sources.last?.id {
                        Text("Выключенный календарь не показывается ни в календаре, ни в виджетах, ни в Dynamic Island. События остаются на месте: календарь можно включить обратно.")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Календари")
        .inlineNavigationTitle()
    }
}

private struct NotesSettingsPage: View {
    @Environment(MailStore.self) private var store
    @AppStorage("notesDefaultAccount") private var home = ""
    @AppStorage(NotesLock.wayKey) private var way = "device"
    @AppStorage(NotesLock.restKey) private var rest = 5
    @State private var lock = NotesLock.shared

    var body: some View {
        Form {
            Section {
                let boxes = NotesStore.shared.mailAccounts
                if !boxes.isEmpty {
                    let own = NotesStore.shared.ownOn
                    Picker(selection: Binding(get: { boxes.contains { $0.id == home } ? home : own ? "" : boxes[0].id }, set: { home = $0 })) {
                        if own { Text(NotesStore.shared.homeName).tag("") }
                        ForEach(boxes, id: \.id) { Text(store.name(of: $0)).tag($0.id) }
                    } label: { Label("Новые заметки", systemImage: "square.and.pencil") }
                }
            }
            SettingsBlocks(file: "Notes", only: [NotesLock.wayKey, NotesLock.faceKey])
            Section {
                Picker(selection: $rest) {
                    ForEach(NotesLock.rests, id: \.self) { Text(NotesLock.restName($0)).tag($0) }
                } label: { Label("Закрывать снова", systemImage: "timer") }
                    .accessibilityIdentifier("notes.lock.rest")
                    .onChange(of: rest) { SettingsPages.changed(NotesLock.restKey) }
                if way == "password" {
                    Button { Task { await lock.startChange(from: .settings) } } label: { Label(lock.wraps.isEmpty ? "Задать пароль" : "Сменить пароль", systemImage: "key") }
                        .accessibilityIdentifier("notes.password.change")
                    if !lock.wraps.isEmpty {
                        Button { Task { await lock.startReset() } } label: { Label("Сбросить пароль", systemImage: "arrow.counterclockwise") }
                            .accessibilityIdentifier("notes.password.reset")
                    }
                }
            } footer: {
                Text(lock.problem ?? String(localized: "Открыв одну защищённую заметку, вы открываете все. Они закрываются замком вверху списка, вместе с экраном устройства или по времени без действий, которое вы выберете."))
            }
            #if os(iOS)
            Section { NavigationLink { NoteBarPage() } label: { Label("Панель заметок", systemImage: "slider.horizontal.3") } }
            #endif
            NoteScrollPaceRow()
            SettingsBlocks(file: "Notes", without: [NotesLock.wayKey, NotesLock.faceKey])
        }
        .task { await NotesStore.shared.load() }
        .modifier(NotesLockQuestions(place: .settings))
    }
}

private struct PrivacyPage: View {
    var body: some View {
        Form {
            Section {
                Label("Удалённые картинки блокируются, пока вы не нажмёте «Показать»", systemImage: "eye.slash")
                Label("Пароли лежат в связке ключей, база писем — без паролей", systemImage: "key")
                Label("Почта уходит только через ваш SMTP — сервера gryonix в цепочке нет", systemImage: "paperplane")
            }
        }
    }
}

// MARK: - The list of pages

/// The mailboxes, each a page of its own: dragged into another order, deleted with a swipe or on the page.
struct MailboxRows<Row: View>: View {
    @Environment(MailStore.self) private var store
    @ViewBuilder let row: (AccountConfig) -> Row
    @State private var desk = DeliveryDesk.shared

    var body: some View {
        let _ = desk.tick
        ForEach(store.allAccounts, id: \.id) { row($0) }
            .onMove { from, to in
                var ids = store.allAccounts.map(\.id)
                ids.move(fromOffsets: from, toOffset: to)
                store.setAccountOrder(ids)
            }
    }
}

struct MailboxLine: View {
    @Environment(MailStore.self) private var store
    let account: AccountConfig

    var body: some View {
        HStack(spacing: 8) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.name(of: account)).lineLimit(1)
                    Text(under).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            } icon: { MailboxIcon(account: account) }
            Spacer(minLength: 0)
            HealthDot(account: account)
        }
    }

    private var under: String {
        if !account.useMail { return String(localized: "Выключен") }
        return store.hasName(account.id) ? account.email : Delivery.get(account.id).push ? PushRoute.of(account, store).words : PushRoute.none.words
    }
}

/// What the search of the settings found, each with the page it is on.
struct SettingsHits: View {
    @Environment(MailStore.self) private var store
    let query: String

    private struct Hit: Identifiable { let place: SettingsPlace, line: String; var id: String { "\(place)|\(line)" } }

    var body: some View {
        let places = [SettingsPlace.sync, .myData] + store.allAccounts.map { .mailbox($0.id) } + SettingsPlace.groups.flatMap(\.places)
        let hits = places.flatMap { p in p.hits(query).map { Hit(place: p, line: $0) } }
        if hits.isEmpty { ContentUnavailableView.search(text: query) }
        ForEach(hits) { hit in
            NavigationLink(value: hit.place) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hit.line.isEmpty ? hit.place.title : hit.line)
                        if !hit.line.isEmpty { Text(hit.place.title).font(.caption).foregroundStyle(.secondary) }
                    }
                } icon: { Image(systemName: hit.place.symbol) }
            }
        }
    }
}

/// Pulled past its beginning or its end and let go, a page opens its search.
struct PullToSearch: ViewModifier {
    @Binding var open: Bool
    @State private var pull = Pull()

    private final class Pull { var far = false, held = false }

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) { g in
                let above = -(g.contentOffset.y + g.contentInsets.top)
                let below = g.bounds.maxY - max(g.contentSize.height + g.contentInsets.bottom, g.bounds.height - g.contentInsets.top)
                return max(above, below) > 60
            } action: { _, far in
                pull.far = far
                // Felt under the finger: let go now and the search opens.
                if far, pull.held, !open { Haptics.play(.selection) }
            }
            .onScrollPhaseChange { old, now in
                pull.held = now == .interacting
                if old == .interacting, !pull.held, pull.far, !open { open = true }
            }
    }
}

#if os(iOS)
/// The section "Settings" of the iPhone and the iPad.
struct SettingsHome: View {
    @Environment(MailStore.self) private var store
    @Environment(\.openURL) private var openURL
    @State private var query = ""
    @State private var searching = false
    /// The page left open is there again; kept outside, as the section may be a page over another (`SettingsGuest`).
    @State private var trail = Trail.shared

    @MainActor @Observable
    final class Trail {
        static let shared = Trail()
        var path: [SettingsPlace] { didSet { if path != oldValue { KeptPlace.write("settings", path.map(\.key)) } } }

        init() {
            let all = SettingsPlace.all(MailStore.shared)
            path = (KeptPlace.read("settings", [String].self) ?? []).compactMap { key in all.first { $0.key == key } }
        }
    }

    var body: some View {
        NavigationStack(path: $trail.path) {
            Form {
                let words = query.trimmingCharacters(in: .whitespaces)
                if words.isEmpty { pages } else { SettingsHits(query: words) }
            }
            .toolbarTitle(String(localized: "Настройки"))
            .modifier(TabBarAway(on: false))
            .searchable(text: $query, isPresented: $searching, prompt: "Поиск в настройках")
            .modifier(PullToSearch(open: $searching))
            .navigationDestination(for: SettingsPlace.self) { SettingsPageView(place: $0) }
        }
        .onChange(of: KeptPlace.shared.left["settings"]) { trail.path = []; query = ""; searching = false }
        .onChange(of: store.requestedSettings, initial: true) { _, to in
            guard let to else { return }
            store.requestedSettings = nil
            query = ""
            searching = false
            trail.path = to == .home ? [] : [to]
        }
    }

    @ViewBuilder private var pages: some View {
        Section {
            NavigationLink(value: SettingsPlace.myData) { MyDataLine() }
            NavigationLink(value: SettingsPlace.sync) { SyncLine() }
        }
        Section {
            MailboxRows { account in NavigationLink(value: SettingsPlace.mailbox(account.id)) { MailboxLine(account: account) } }
            Button { store.isAddingAccount = true } label: { Label("Добавить ящик", systemImage: "plus") }
        } header: {
            InfoHeader(String(localized: "Ящики"), note: String(localized: "Страница ящика: его имя, для чего он используется, уведомления, подпись, сервер и вход. Удерживайте строку и тяните, чтобы поменять порядок."))
        }
        ForEach(SettingsPlace.groups) { group in
            Section {
                ForEach(group.places, id: \.self) { place in NavigationLink(value: place) { Label(place.title, systemImage: place.symbol) } }
            } header: { InfoHeader(group.title, note: group.note) }
        }
        Section {
            ForEach(SettingsPages.blocks("Root").flatMap(\.items).filter { $0.id == "hapticsLevel" }) { SettingRow(item: $0) }
            HStack {
                Button { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } } label: { Label { Text("Системные настройки приложения").foregroundStyle(Color.primary).multilineTextAlignment(.leading) } icon: { Image(systemName: "gear") } }
                Spacer(minLength: 8)
                InfoNote(title: String(localized: "Системные настройки приложения"),
                         text: String(localized: "Язык приложения, уведомления, Face ID, доступ к календарям, контактам и локальной сети: это хранит сам iPhone, а не приложение."))
            }
            .buttonStyle(.borderless)
            PrivacyPolicyLink()
            LabeledContent { Text(UserDefaults.standard.string(forKey: "installedVersion") ?? "") } label: { Label(SettingsPages.word("Версия"), systemImage: "info.circle") }
        }
    }
}
#else
/// The window of the settings on the Mac: the pages at the left, the chosen one beside them, as in the System Settings.
struct SettingsView: View {
    @Environment(MailStore.self) private var store
    /// The page the person was on: the window opens where it was left.
    @AppStorage("settingsTab") private var kept = ""
    @State private var place: SettingsPlace?
    @State private var query = ""
    @State private var searching = false
    @State private var adding = false

    var body: some View {
        NavigationSplitView {
            List(selection: $place) {
                let words = query.trimmingCharacters(in: .whitespaces)
                if words.isEmpty { pages } else { SettingsHits(query: words) }
            }
            .listStyle(.sidebar)
            .searchable(text: $query, isPresented: $searching, placement: .sidebar, prompt: "Поиск в настройках")
            .modifier(PullToSearch(open: $searching))
            .background { Button("Поиск") { searching = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true) }
            .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 300)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            NavigationStack {
                if let place { SettingsPageView(place: place) } else {
                    ContentUnavailableView { Label("Ящиков нет", systemImage: "tray") } actions: { Button("Добавить ящик") { adding = true } }
                }
            }
            .id(place)
            .frame(minWidth: 480)
        }
        .frame(minWidth: 780, idealWidth: 860, minHeight: 520, idealHeight: 660)
        .background(OneLineToolbar())
        .sheet(isPresented: $adding) { AddAccountSheet() }
        .onAppear { if place == nil { place = SettingsPlace.all(store).first { $0.key == kept } ?? SettingsPlace.all(store).first } }
        .onChange(of: store.requestedSettings, initial: true) { _, to in
            guard let to else { return }
            store.requestedSettings = nil
            if to != .home { place = to }
        }
        .onChange(of: place) { _, now in if let now { kept = now.key } }
        // The mailbox on the page is gone.
        .onChange(of: store.allAccounts.map(\.id)) { _, ids in
            if case .mailbox(let id) = place, !ids.contains(id) { place = SettingsPlace.all(store).first }
        }
    }

    @ViewBuilder private var pages: some View {
        Section {
            MyDataLine().tag(SettingsPlace.myData)
            SyncLine().tag(SettingsPlace.sync)
        }
        Section("Ящики") {
            MailboxRows { MailboxLine(account: $0).tag(SettingsPlace.mailbox($0.id)) }
            Button { adding = true } label: { Label("Добавить ящик", systemImage: "plus") }.buttonStyle(.plain).foregroundStyle(.secondary)
        }
        ForEach(SettingsPlace.groups) { group in
            Section(group.title) { ForEach(group.places, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) } }
        }
    }
}

/// AppKit gives the settings window the toolbar of the old preferences, where the way back from a page lies as a lone
/// round button under the title. In one line with it, as in the System Settings.
private struct OneLineToolbar: NSViewRepresentable {
    final class Probe: NSView {
        private var watching: NSKeyValueObservation?
        override func viewDidMoveToWindow() {
            watching = window?.observe(\.toolbarStyle, options: [.initial]) { window, _ in
                MainActor.assumeIsolated { if window.toolbarStyle != .unified { window.toolbarStyle = .unified } }
            }
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ v: Probe, context: Context) {}
}

/// What only the Mac has: the language of the app, the mail app of the system, the keys of the search.
struct MacGeneralSettings: View {
    /// The language of the app's own words: the system's, or one chosen here (applies on the next start).
    @State private var language = UserDefaults.standard.string(forKey: "gmAppLanguage") ?? "system"
    @State private var askingRestart = false

    var body: some View {
        Form {
            Section {
                Picker("Язык приложения", selection: $language) {
                    Text("Как в системе").tag("system")
                    Text("English").tag("en")
                    Divider()
                    ForEach(AISettingsView.languages.filter { $0.code != "en" }, id: \.code) { Text($0.name).tag($0.code) }
                }
                .onChange(of: language) { _, now in keep(now); askingRestart = true }
            } footer: {
                Text("Язык окон и настроек. Применяется после перезапуска приложения.")
            }
            DefaultMailSection()
            SharedSearchSettings()
            Section { PrivacyPolicyLink() }
        }
        .alert("Перезапустить приложение?", isPresented: $askingRestart) {
            Button("Перезапустить") { relaunch() }
            Button("Позже", role: .cancel) {}
        } message: {
            Text("Новый язык появится после перезапуска.")
        }
    }

    /// Kept as the app's own `AppleLanguages`.
    private func keep(_ code: String) {
        let d = UserDefaults.standard
        d.set(code == "system" ? nil : code, forKey: "gmAppLanguage")
        d.set(code == "system" ? nil : [code], forKey: "AppleLanguages")
        d.synchronize()
    }

    /// Starts a second copy and quits this one.
    private func relaunch() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}
#endif
