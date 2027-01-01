import SwiftUI

/// The Mac has a switch in its toolbar; the iPhone and the iPad have the same tabs. On the iPad the
/// Mail tab holds the three columns every mail client has, the mailboxes being the first of them.
struct RootView: View {
    @Environment(MailStore.self) private var store

    var body: some View {
        @Bindable var store = store

        Group {
            #if os(iOS)
            TabsRoot().modifier(ArrivingLetter())
            #else
            DesktopRoot()
            #endif
        }
        .sheet(item: $store.composing) { request in
            ComposeSheet(draft: request.message, original: request.original, restored: request.restored, wait: request.wait)
                .grown(Grow.button, inWindow: true)
        }
        .modifier(GrowRoom(window: true))
        .sheet(item: $store.transferring) { request in
            TransferSheet(messages: request.messages)
        }
        .sheet(isPresented: $store.isAddingAccount) {
            AddAccountSheet()
        }
        #if os(macOS)
        .sheet(isPresented: $store.isEditingFavourites) { FavouritesEditor() }
        #endif
        .modifier(SealWaiting())
        .alert("Push через сервер не включился", isPresented: .constant(store.pushError != nil)) {
            Button("Понятно") { store.dismissPushError() }
        } message: {
            Text(store.pushError ?? "")
        }
        .confirmationDialog("Удалить?", isPresented: Binding(get: { store.pendingDelete != nil }, set: { if !$0 { store.pendingDelete = nil } }), titleVisibility: .visible) {
            Button("Удалить", role: .destructive) { store.confirmPendingDelete() }
            Button("Отмена", role: .cancel) { store.pendingDelete = nil }
        }
        .overlay(alignment: .bottom) { UndoSendBar() }
        .overlay(alignment: .bottom) { ScheduledBar() }
        .animation(Motion.smooth, value: store.justScheduled?.id)
        .sheet(isPresented: $store.showsScheduled) { ScheduledLettersView() }
        #if DEBUG
        .task {
            let args = ProcessInfo.processInfo.arguments
            await UITest.addMailboxes(store)
            // `-gmInviteTest <address>`: an event of tomorrow mailed to that address as an invitation.
            if let i = args.firstIndex(of: "-gmInviteTest"), i + 1 < args.count {
                try? await Task.sleep(for: .seconds(2))
                return await SpokenEvent.testInvitation(to: args[i + 1])
            }
            if let i = args.firstIndex(of: "-gmDictationTest"), i + 1 < args.count {
                try? await Task.sleep(for: .seconds(2))
                return await SpokenEvent.test(args[i + 1])
            }
            if let i = args.firstIndex(of: "-gmAccount"), i + 3 < args.count {
                try? await Task.sleep(for: .seconds(2))
                await store.accountTest(jmap: args[i + 1], user: args[i + 2], password: args[i + 3])
            }
            if let i = args.firstIndex(of: "-gmLater"), i + 2 < args.count, let seconds = Double(args[i + 1]) {
                try? await Task.sleep(for: .seconds(2))
                return await store.laterTest(in: seconds, to: args[i + 2])
            }
            if let i = args.firstIndex(of: "-gmReplyTo"), i + 1 < args.count {
                try? await Task.sleep(for: .seconds(3))
                return await store.replyToTest(args[i + 1])
            }
            if let i = args.firstIndex(of: "-gmSendOne"), i + 1 < args.count {
                try? await Task.sleep(for: .seconds(4))
                return await store.sendOneTest(args[i + 1].components(separatedBy: ","))
            }
            if let i = args.firstIndex(of: "-gmExchange") {
                try? await Task.sleep(for: .seconds(4))
                return await store.exchangeTest(args.dropFirst(i + 1).first.flatMap(Int.init) ?? 6)
            }
            guard let i = args.firstIndex(of: "-gmSentTest") else { return }
            try? await Task.sleep(for: .seconds(4))
            await store.sentTest(args.dropFirst(i + 1).first.flatMap(Double.init) ?? 10, draft: args.contains("draft"))
        }
        #endif
        #if os(iOS)
        .background { ShakeCatcher { store.shaken() } }
        #endif
        .alert("Отменить «\(store.undoTitle)»?", isPresented: $store.askingUndo) {
            Button("Отменить действие") { Task { await store.performUndo() } }
            Button("Не отменять", role: .cancel) {}
        }
        .animation(Motion.smooth, value: store.pendingSend != nil)
        .sheet(item: $store.choosingSnooze) { SnoozeDateSheet(letters: $0.letters) }
        .sheet(item: $store.quickEvent) { QuickEventSheet(request: $0) }
        .sheet(item: $store.choosingWait) { asked in AnswerWaitSheet { store.wait(for: asked.letter, $0) } }
        .sheet(item: $store.remindingOf) { LetterReminderSheet(request: $0) }
        .alert("Не получилось", isPresented: .constant(store.lastError != nil)) {
            Button("Понятно") { store.dismissError() }
        } message: {
            Text(store.lastError ?? "")
        }
    }
}

/// "Undo Send": the line that appears while a sent message still waits.
private struct UndoSendBar: View {
    @Environment(MailStore.self) private var store

    var body: some View {
        if let pending = store.pendingSend {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = max(0, Int(pending.deadline.timeIntervalSince(context.date).rounded(.up)))
                HStack {
                    Image(systemName: "paperplane")
                    Text("Отправка через \(left) с")
                    Spacer()
                    Button("Отменить") { store.undoSend() }
                        .buttonStyle(.borderless)
                }
                .font(.callout)
                .padding(12)
                .background(.regularMaterial, in: Capsule())
                .padding(.horizontal, 16)
                .padding(.bottom, 70)
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

#if os(macOS)
private struct DesktopRoot: View {
    /// Mail or the calendar, chosen in the window's toolbar and remembered.
    @AppStorage("desktopSection") private var section = "mail"
    @AppStorage(TabBarLayout.orderKey) private var orderRaw = ""
    @AppStorage(TabBarLayout.hiddenKey) private var hiddenRaw = ""
    @State private var slide = SectionSlide()
    @State private var built: Set<String> = []

    var body: some View {
        MacSections(section: $section, slide: slide, built: $built)
            .toolbar { sectionPicker }
            .onChange(of: MailStore.shared.requestedTab, initial: true) { _, _ in goToRequested() }
            // The window does not open with a section that is turned off, nor stay on one.
            .onChange(of: hiddenRaw, initial: true) { _, _ in
                let on = names(visitor: false)
                if !on.contains(chosen.wrappedValue), let first = on.first { chosen.wrappedValue = first }
            }
            .onChange(of: section) { was, _ in
                guard !KeptPlace.keeps(was) else { return }
                Task {
                    // Not while the pages are still moving.
                    try? await Task.sleep(for: .milliseconds(600))
                    guard section != was else { return }
                    if was == "mail" { MailStore.shared.startOver() } else { KeptPlace.shared.leave(was) }
                }
            }
            // The calendar is read once, at the start, so opening its tab shows it at once.
            .task { await CalendarStore.shared.start() }
    }

    /// A widget, a link, a notification or Siri asked for a section.
    private func goToRequested() {
        guard let name = MailStore.shared.requestedTab else { return }
        MailStore.shared.requestedTab = nil
        if MacSections.order.contains(name) { go(to: name) }
    }

    /// The Mac begins the movement first and only then tells SwiftUI.
    private func go(to now: String) {
        guard now != section else { return }
        slide.start(from: section, to: now, built: built)
        section = now
    }

    /// "My Day" is a view of Mail, with the letters beside it: a place of its own in the switch, not a section.
    private var chosen: Binding<String> {
        Binding(get: { section == "mail" && MailStore.shared.scope == .myDay ? "day" : section }, set: { now in
            if now == "day" { return DayBrief.open() }
            if now == "mail" { MailStore.shared.leaveDay() }
            go(to: now)
        })
    }

    /// What the switch offers. One that is turned off is there while a notification or a link has it open.
    private func names(visitor: Bool = true) -> [String] {
        let hidden = TabBarLayout.hidden(hiddenRaw), now = chosen.wrappedValue
        return TabBarLayout.order(orderRaw).filter { $0 != "search" && (!hidden.contains($0) || visitor && $0 == now) }
    }

    private var sectionPicker: some ToolbarContent {
        ToolbarItem(placement: .navigation) { MacSectionBar(names: names(), chosen: chosen) }
            // The strip has its own glass: the toolbar's would be a second one around it.
            .sharedBackgroundVisibility(.hidden)
    }

}
#endif

/// Mail itself: the mailboxes, the letters and the letter being read.
struct MailColumns: View {
    @Environment(MailStore.self) private var store
    #if os(macOS)
    @Environment(\.sectionShown) private var shown
    private var columns: Binding<NavigationSplitViewVisibility> { MacSidebar.shared.visibility(three: true) }
    #else
    @State private var visible = NavigationSplitViewVisibility.all
    private var columns: Binding<NavigationSplitViewVisibility> { $visible }
    #endif

    var body: some View {
        NavigationSplitView(columnVisibility: columns) {
            Group {
                #if os(macOS)
                if store.scope == .myDay { DayView(part: .ahead) } else { MailboxSidebar(title: String(localized: "Почта")) }
                #else
                MailboxSidebar(title: String(localized: "Почта"))
                #endif
            }
                #if os(macOS)
                .navigationSplitViewColumnWidth(min: MacSections.sidebar.min, ideal: MacSections.sidebar.ideal, max: MacSections.sidebar.max)
                #else
                .navigationSplitViewColumnWidth(min: 190, ideal: 215, max: 280)
                #endif
        } content: {
            Group {
                #if os(macOS)
                if store.scope.hasOwnScreen { OwnScreen(scope: store.scope) } else { MessageList() }
                #else
                // The same buttons as a folder on the iPhone. The files open their letter beside them.
                if store.scope.hasOwnScreen {
                    OwnScreen(scope: store.scope, folderStyle: true).environment(\.listOwnsDetail, false)
                } else {
                    MessageList(folderStyle: true)
                        .searchable(text: Binding(get: { store.searchText }, set: { store.searchText = $0 }), prompt: "Поиск в почте")
                        .mailSearchScopes(store)
                }
                #endif
            }
                #if os(macOS)
                .macListColumn()
                .navigationSplitViewColumnWidth(min: MacSections.list.min, ideal: MacSections.list.ideal, max: MacSections.list.max)
                #else
                .navigationSplitViewColumnWidth(min: 280, ideal: 350, max: 480)
                #endif
        } detail: {
            Group {
                #if os(macOS)
                if store.macSelection.count > 1 {
                    MacBatchPane()
                        .transition(Motion.crossfade)
                } else if let message = store.selectedMessage {
                    MessageDetail(message: message)
                        .transition(Motion.crossfade)
                } else if store.scope == .myDay {
                    DayView(part: .letters)
                        .transition(Motion.crossfade)
                } else {
                    ContentUnavailableView("Письмо не выбрано", systemImage: "envelope")
                        .transition(Motion.crossfade)
                }
                #else
                if let message = store.selectedMessage {
                    MessageDetail(message: message)
                        .transition(Motion.crossfade)
                } else {
                    ContentUnavailableView("Письмо не выбрано", systemImage: "envelope")
                        .transition(Motion.crossfade)
                }
                #endif
            }
            .animation(Motion.smooth, value: store.selectedMessage.map { "\($0.accountId)|\($0.mailbox)|\($0.uid)" })
            // The reading pane keeps room: at half a screen the list column is not what gives way.
            .frame(minWidth: 380)
            #if os(macOS)
            // Over the letter, as in Apple Mail: over the list is the bar of the sections, from line to line.
            .toolbar {
                if shown {
                    if store.scope == .myDay, store.selectedMessage != nil {
                        ToolbarItem {
                            Button { store.selectedMessage = nil } label: { Label("Мой день", systemImage: "chevron.backward") }.help("Мой день")
                        }
                    }
                    ToolbarItem {
                        Button { store.compose() } label: { Label("Новое письмо", systemImage: "square.and.pencil") }
                            .help("Новое письмо")
                    }
                    BarSpace(.fixed)
                }
            }
            #endif
        }
    }
}

#if os(iOS)
/// The tab bar. Which tabs show, their order and the round search button are
/// set by holding the bar (`TabBarLongPressMenu`), and kept in UserDefaults.
private struct TabsRoot: View {
    @Environment(MailStore.self) private var store
    @Environment(\.horizontalSizeClass) private var sizeClass
    private static let pad = UIDevice.current.userInterfaceIdiom == .pad
    /// The tab in use is remembered too (search always starts empty, so it is not brought back).
    @State private var screen: Screen = {
        TabBarLayout.moveOld()
        let last = UserDefaults.standard.string(forKey: "lastTab").flatMap(Screen.init(rawValue:)) ?? (pad ? .mail : .inbox)
        if let asked = arrival { return asked }
        let wanted = last == .search || pad && last == .inbox ? (pad ? .mail : .inbox) : last
        guard !TabBarLayout.shows(wanted.rawValue) else { return wanted }
        let first = TabBarLayout.order(UserDefaults.standard.string(forKey: TabBarLayout.orderKey) ?? "")
            .first { $0 != "search" && TabBarLayout.shows($0) }
        return first.flatMap(Screen.init(rawValue:)) ?? .mail
    }()
    /// A section that is turned off, asked for by a notification, a widget or a link: it is in the bar until
    /// another one is chosen.
    @State private var visiting: Screen? = arrival.flatMap { TabBarLayout.shows($0.rawValue) ? nil : $0 }

    /// The tab of what the app was opened for (`Arrival`), known before the first picture.
    private static var arrival: Screen? {
        let store = MailStore.shared
        guard let asked = store.requestedTab.flatMap(Screen.init(rawValue:)) else { return nil }
        // The Mail tab has this very list: the letter opens over it.
        if asked == .mail, !pad, TabBarLayout.shows(Screen.inbox.rawValue), MailboxSidebar.Route(store.mailTabSelection) == MailboxSidebar.Route(store.selection) { return .inbox }
        return asked
    }

    @AppStorage(TabBarLayout.orderKey) private var tabOrder = ""
    @AppStorage(TabBarLayout.hiddenKey) private var tabHidden = ""
    /// iOS 27's own round search button, set apart from the other tabs.
    @AppStorage(TabBarLayout.detachedKey) private var detachedSearch = true
    /// Set in the iOS Settings app: keep the search field on screen instead of
    /// letting it wait above the list until the list is pulled down.
    @AppStorage("searchBarAlways") private var searchBarAlways = false
    /// Whether the search field has the keyboard; set when the search tab opens.
    @FocusState private var searchFocused: Bool
    /// Turned round behind another tab, the iPad's columns came back with the bar at their bottom where the
    /// old height had it, out of sight (1316 of 1032). They are built again for the new size; what is open is
    /// the store's and stays.
    @State private var columnsBuilt = 0
    @State private var turnedAway = false

    /// Not called `Tab`: that is SwiftUI's own view type, and a nested enum of
    /// the same name shadows it inside this struct.
    private enum Screen: String, Hashable, CaseIterable { case day, inbox, mail, calendar, reminders, notes, contacts, settings, search }
    /// iPhone: the folder open in the Mailboxes tab.
    @State private var mailPath: [MailboxSidebar.Route] = {
        if !pad, arrival == .mail { return [MailboxSidebar.Route(MailStore.shared.selection)] }
        let kept = pad ? [] : KeptPlace.read(Screen.mail.rawValue, MailPlace.self)?.path ?? []
        // A folder that is gone since, or its mailbox.
        let store = MailStore.shared, stands = kept.allSatisfy { route in
            route.account.map { id in store.accounts.contains { $0.id == id } && store.folders(of: id).contains { $0.name == route.mailbox } } ?? true
        }
        return stands ? kept : []
    }()
    /// False while a list asked for from outside is being put into that tab: a letter pushed in the same moment
    /// left an empty page (2026-12-25). It opens as soon as the list stands.
    @State private var mailListStands = true
    /// The page open over "My Day": all that is coming up, the parcels, the letters that wait.
    @State private var dayPage: ListScope? = KeptPlace.read(Screen.day.rawValue, MailPlace.self)?.page

    /// What is open in a tab that shows letters.
    private struct MailPlace: Codable, Equatable {
        var path: [MailboxSidebar.Route] = []
        var page: ListScope?
        var letter: LetterRef?
    }
    private static let lettered: [Screen] = [.day, .inbox, .mail]
    /// A tab is getting its letter back: what is open meanwhile is not what the person left.
    @State private var returning: Screen?
    /// The tab was asked for from outside, with something of its own to show.
    @State private var sent = false
    /// Built for what the app was opened for: nothing is brought back.
    @State private var arrived = false
    /// The tab on screen and what is open in it.
    private struct Rest: Equatable { let screen: Screen, place: MailPlace }
    private var rest: Rest {
        Rest(screen: screen, place: MailPlace(path: screen == .mail ? mailPath : [], page: screen == .day ? dayPage : nil, letter: store.selectedMessage.map(LetterRef.init)))
    }

    /// The ordinary tabs, in order. Search is left out when it is the round
    /// button, and anything hidden is left out.
    private var order: [Screen] {
        let hidden = TabBarLayout.hidden(tabHidden)
        return TabBarLayout.order(tabOrder)
            .filter { (!hidden.contains($0) || $0 == visiting?.rawValue) && !(detachedSearch && $0 == "search") }
            .compactMap(Screen.init(rawValue:))
    }

    /// Apple's bar holds eight; a ninth goes behind a "More". So the settings are a page over the section beside them,
    /// with a button in the strip like all the others: wherever there is a strip, not only from nine on. Else they changed
    /// places while the person hid a section in them, and another section stood there.
    private var host: Screen? {
        guard !Self.pad, beyond.isEmpty, order.count + (searchIsRound ? 1 : 0) > 5, let at = order.firstIndex(of: .settings) else { return nil }
        return at > 0 ? order[at - 1] : order[1]
    }
    @State private var fromSettings = false

    /// When the sections last changed. The tab view then chooses one by itself, and that is no wish of the person's.
    private final class Rebuilt {
        private var tabs: [Screen] = [], at = Date.distantPast
        func note(_ now: [Screen]) { if now != tabs { if !tabs.isEmpty { at = .now }; tabs = now } }
        var justNow: Bool { at.timeIntervalSinceNow > -1 }
    }
    @State private var rebuilt = Rebuilt()
    @State private var again = 0

    private func guest(_ which: Screen) -> SettingsGuest {
        SettingsGuest(shown: which == host && screen == .settings, beside: screen == which, before: order.first == .settings)
    }

    /// iPhone Duo: with the bar at the side the system allows five buttons, the rest goes behind a "More". There the fifth
    /// holds all these sections by turns, and the strip over the bar has a button for each (`SectionBar`).
    @AppStorage(SideBar.key) private var hasSideBar = false
    private var beyond: [Screen] {
        // The round search button is one of the five, and stays Apple's own below the bar.
        (hasSideBar || !Newer.system) && !Self.pad && order.count > inFront + 1 ? Array(order.dropFirst(inFront)) : []
    }
    /// The last of them stays while one of the first sections is open.
    private var beyondShown: Screen { beyond.contains(screen) ? screen : beyondLast.flatMap { beyond.contains($0) ? $0 : nil } ?? beyond.first ?? .settings }
    @State private var beyondLast: Screen?
    private var inFront: Int { searchIsRound ? 3 : 4 }
    private var inBar: [Screen] {
        beyond.isEmpty ? order.filter { $0 != .settings || host == nil } : Array(order.prefix(inFront)) + [beyond[0]]
    }

    private func page(_ which: Screen) -> some View { section(which).modifier(GrowRoom()).environment(\.sectionOfPage, which.rawValue) }

    @ViewBuilder private func section(_ which: Screen) -> some View {
        switch which {
        case .day:
            NavigationStack { DayView(page: $dayPage) }
                .environment(\.listOwnsDetail, screen == .day)
                .modifier(guest(.day))
        case .inbox:
            // The same screen as a folder, a little higher: no search here (that is the Search tab),
            // "Select" and the menu on top, the filter and the new letter at the bottom.
            NavigationStack {
                MessageList(titleOverride: String(localized: "Почта"), isMailTab: true)
                    .onAppear { store.searchScope = .folder }
            }
            .environment(\.listOwnsDetail, screen == .inbox)
            .modifier(guest(.inbox))
        case .mail:
            if Self.pad {
                MailColumns()
                    .id(columnsBuilt)
                    // The columns' colours go on behind the clock; without it they were cut off under it.
                    .ignoresSafeArea(.container, edges: onTop ? .top : [])
                    .onAppear { store.searchScope = .folder }
            } else {
                NavigationStack(path: $mailPath) { MailboxSidebar(title: String(localized: "Ящики")) }
                    .environment(\.listOwnsDetail, screen == .mail && mailListStands)
                    .modifier(guest(.mail))
            }
        case .calendar:
            CalendarScreen()
                .modifier(guest(.calendar))
        case .reminders:
            RemindersScreen(inTab: true)
                .ignoresSafeArea(.container, edges: onTop ? .top : [])
                .modifier(guest(.reminders))
        case .notes:
            NotesScreen(inTab: true)
                .ignoresSafeArea(.container, edges: onTop ? .top : [])
                .modifier(guest(.notes))
        case .contacts:
            PeopleScreen(inTab: true)
                .ignoresSafeArea(.container, edges: onTop ? .top : [])
                .modifier(guest(.contacts))
        case .settings:
            SettingsHome()
        case .search:
            searchStack
        }
    }

    private var onTop: Bool { Self.pad && sizeClass == .regular }

    private var searchIsRound: Bool {
        detachedSearch && !TabBarLayout.hidden(tabHidden).contains("search")
    }

    var body: some View {
        @Bindable var store = store
        let _ = again
        let _ = rebuilt.note(order)

        return TabView(selection: Binding(get: { beyond.contains(screen) ? beyond[0] : screen == .settings ? host ?? screen : screen }, set: { chosen in
            if beyond.contains(screen), chosen == beyond[0] { return }
            // A finger comes by way of the strip (`ScrollingBar`).
            if screen == .settings, rebuilt.justNow, chosen != host { Task { again += 1 }; return }
            // The search that is left goes back to the settings, not to the section that carries them.
            let now = screen == .search && fromSettings && chosen == host ? Screen.settings : chosen
            // The search and "My Day" show letters of their own; the one open beside the list is not brought along.
            if Self.pad && [.search, .day].contains(now) && screen != now { store.selectedMessage = nil }
            screen = now
        })) {
            ForEach(inBar, id: \.self) { which in
                if beyond.first == which {
                    Tab(value: which) { Beyond(chosen: beyondShown) { page($0) }.ignoresSafeArea() } label: { Label(TabBarLayout.title[which.rawValue] ?? "", systemImage: TabBarLayout.symbol[which.rawValue] ?? "circle") }
                } else {
                    switch which {
                    case .day: Tab("Мой день", systemImage: Favourites.symbol(of: .myDay), value: Screen.day) { page(.day) }
                    case .inbox: Tab("Почта", systemImage: "tray.full", value: Screen.inbox) { page(.inbox) }
                    case .mail: Tab(Self.pad ? "Почта" : "Ящики", systemImage: Self.pad ? "tray.full" : "folder", value: Screen.mail) { page(.mail) }
                    case .calendar: Tab("Календарь", systemImage: "calendar", value: Screen.calendar) { page(.calendar) }
                    case .reminders: Tab("Напоминания", systemImage: "checklist", value: Screen.reminders) { page(.reminders) }
                    case .notes: Tab("Заметки", systemImage: "note.text", value: Screen.notes) { page(.notes) }
                    case .contacts: Tab("Контакты", systemImage: "person.crop.circle", value: Screen.contacts) { page(.contacts) }
                    case .settings: Tab("Настройки", systemImage: "gearshape", value: Screen.settings) { page(.settings) }
                    case .search: Tab("Поиск", systemImage: "magnifyingglass", value: Screen.search) { page(.search) }
                    }
                }
            }
            if searchIsRound { roundSearch }
        }
        // Tapping the search button opens search at once, keyboard up. When
        // search is dismissed the previous tab comes back.
        .searchOpens(!Self.pad)
        .modifier(OldTranslatorHost())
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { was, now in
            if Self.pad && was > 0 && was != now && screen != .mail { turnedAway = true }
        }
        // Wide, the iPad draws the tabs along the top: nothing at the bottom has to make way for them.
        .environment(\.tabsOnTop, onTop)
        // A reminder's banner was touched: its own tab, or the calendar's when that tab is hidden.
        .onChange(of: RemindersStore.shared.pendingOpen) { _, id in
            if id != nil { goTo(order.contains(.reminders) || !order.contains(.calendar) ? .reminders : .calendar) }
        }
        .tabBarLongPressMenu(store: store)
        .task(id: rest) {
            // Once it has settled: between two tabs the letter of one stands in the other for a moment.
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled, returning == nil, Self.lettered.contains(screen) { KeptPlace.write(screen.rawValue, rest.place) }
        }
        .onAppear {
            // Already followed: this tab was the first one built.
            guard store.requestedTab != nil else { return }
            store.requestedTab = nil
            arrived = true
            UserDefaults.standard.set(screen.rawValue, forKey: "lastTab")
        }
        .task {
            guard Self.lettered.contains(screen), !arrived, store.requestedTab == nil, store.pendingNotification == nil else { return }
            // In place since the first picture; a list that was still being built may have let go of it.
            if store.selectedMessage != nil { try? await Task.sleep(for: .milliseconds(200)) }
            if store.selectedMessage == nil, store.requestedTab == nil { bringBack(screen) }
        }
        .onChange(of: screen) { was, now in
            let asked = sent
            sent = false
            if !KeptPlace.keeps(was.rawValue) { startOver(was) }
            Haptics.play(.selection)
            if now == .search { fromSettings = was == .settings }
            if let guest = visiting, guest != now {
                Task {
                    // Not while the pages are still moving.
                    try? await Task.sleep(for: .milliseconds(600))
                    if screen != guest && visiting == guest { visiting = nil }
                }
            }
            // Built once they are on screen: behind another tab they did not know of the tabs above them.
            if now == .mail && turnedAway { turnedAway = false; columnsBuilt += 1 }
            // Its own list again; a letter asked for elsewhere is in it (`openList`).
            if now == .inbox { store.show(store.mailTabSelection) }
            // The Mail tab is the list, never a letter left there; the others open where they were left.
            if now == .inbox, !asked { store.selectedMessage = nil } else if Self.lettered.contains(now), !asked { bringBack(now) }
            // Hidden sections and the search are visits; the settings only where they are told to stay.
            if now != .search && (now != .settings || KeptPlace.keeps("settings")) && now != visiting { UserDefaults.standard.set(now.rawValue, forKey: "lastTab") }
            guard now == .search else { return }
            // Belt and braces: ask for the keyboard ourselves once the field exists.
            Task {
                try? await Task.sleep(for: .milliseconds(200))
                if screen == .search { searchFocused = true }
            }
        }
        .modifier(DraftsAccessory(on: !store.minimized.isEmpty && !store.tabBarIsAway))
        .modifier(TabBarKeeper())
        .modifier(SideBar.Watch())
        .modifier(WholeBar(on: !Self.pad && beyond.isEmpty && order.count + (searchIsRound ? 1 : 0) > 5, tabs: order.map(\.rawValue) + [screen.rawValue]))
        .modifier(ScrollingBar(on: !Self.pad, names: order.map(\.rawValue) + (searchIsRound ? ["search"] : []), chosen: screen.rawValue) { name in
            if let to = Screen(rawValue: name) { screen = to }
        })
        .modifier(OpensPage(hasTab: order.contains(.mail)) { page in
            mailPath = [MailboxSidebar.Route(scope: page)]
            goTo(.mail)
        })
        .onChange(of: store.requestedTab) { _, name in
            guard let name, let target = Screen(rawValue: name) else { return }
            store.requestedTab = nil
            if target == .mail && !Self.pad { return openList() }
            if target == .day { dayPage = nil; store.selectedMessage = nil }
            goTo(target)
        }
        .onChange(of: screen, initial: true) { if beyond.contains(screen) { beyondLast = screen } }
        // The settings stand over the section that carries them.
        .onChange(of: screen == .settings ? host ?? screen : screen, initial: true) { _, now in store.shownTab = now.rawValue }
        // A hidden or moved tab must not stay selected.
        .onChange(of: order) { _, tabs in
            if screen != .search || !searchIsRound, !tabs.contains(screen), let first = tabs.first {
                screen = first
            }
        }
    }

    /// The letter that was open in this tab, over the list it was opened from.
    private func bringBack(_ tab: Screen) {
        let ref = KeptPlace.read(tab.rawValue, MailPlace.self)?.letter
        if let ref, ref.isOf(store.selectedMessage) { return }
        store.selectedMessage = nil
        guard let ref, let letter = store.letter(ref) else { return }
        returning = tab
        Task {
            defer { if returning == tab { returning = nil } }
            // The list first: another list put in place lets go of the letter over it.
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(60))
                guard screen == tab, returning == tab else { return }
                switch tab {
                case .mail where !Self.pad:
                    guard let route = mailPath.last else { return }
                    if route.scope?.hasOwnScreen != true, MailboxSidebar.Route(store.selection) != route { continue }
                case .day: if let page = dayPage, !page.hasOwnScreen, store.scope != page { continue }
                default: break
                }
                break
            }
            guard store.selectedMessage == nil else { return }
            withTransaction(\.disablesAnimations, true) { store.selectedMessage = letter }
        }
    }

    /// A section that keeps no place was left: it goes back to its beginning, out of sight.
    private func startOver(_ tab: Screen) {
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard screen != tab else { return }
            switch tab {
            case .day: dayPage = nil
            case .mail: mailPath = []; if Self.pad { store.startOver() }
            case .inbox, .search: break
            default: KeptPlace.shared.leave(tab.rawValue)
            }
        }
    }

    /// iPhone: the list a notification, a link or a menu has chosen, opened over the mailboxes: the tab first,
    /// then the list, then the letter. In one moment they left an empty page, or the tab bar lay over the
    /// list's own buttons for good (2026-12-25).
    private func openList() {
        // The Mail tab has this very list: the letter opens over it.
        if order.contains(.inbox), MailboxSidebar.Route(store.mailTabSelection) == MailboxSidebar.Route(store.selection) { return goTo(.inbox) }
        let now = MailboxSidebar.Route(store.selection), elsewhere = screen != .mail
        guard elsewhere || mailPath != [now] else { return }
        mailListStands = false
        goTo(.mail)
        Task {
            if elsewhere { try? await Task.sleep(for: .milliseconds(40)) }
            var how = Transaction()
            // Coming from elsewhere, or with a letter on top of it, the list is simply there.
            how.disablesAnimations = store.isArriving || elsewhere || store.selectedMessage != nil
            if mailPath != [now] { withTransaction(how) { mailPath = [now] } }
            try? await Task.sleep(for: .milliseconds(120))
            how.disablesAnimations = store.isArriving
            withTransaction(how) { mailListStands = true }
        }
    }

    /// A tab asked for from outside. While the app is coming up it is simply there.
    private func goTo(_ target: Screen) {
        guard target != screen else { return }
        if target != .search && !order.contains(target) { visiting = target }
        sent = true
        if store.isArriving {
            store.tabSetArriving = true
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                store.tabSetArriving = false
            }
        }
        screen = target
    }

    /// iOS 27 draws a `.prominent` tab as a separate round button; earlier
    /// systems get the ordinary search-role tab.
    @TabContentBuilder<Screen>
    private var roundSearch: some TabContent<Screen> {
        if #available(iOS 27, *) {
            Tab("Поиск", systemImage: "magnifyingglass", value: Screen.search, role: .prominent) {
                searchStack.environment(\.sectionOfPage, Screen.search.rawValue)
            }
        } else {
            Tab(value: Screen.search, role: .search) {
                searchStack.environment(\.sectionOfPage, Screen.search.rawValue)
            }
        }
    }

    private var searchStack: some View {
        GlobalSearch(focused: $searchFocused)
            .modifier(GrowRoom())
            .environment(\.listOwnsDetail, screen == .search)
    }
}

/// The sections of the bar's fifth place (iPhone Duo). Only the open one is in the window: the system gathers the buttons
/// of all pages it finds there. The others wait outside as they were left, as the pages of Apple's own tabs do.
private struct Beyond<Section: Hashable, Page: View>: UIViewControllerRepresentable {
    let chosen: Section
    @ViewBuilder let page: (Section) -> Page

    final class Holder: UIViewController {
        private var pages: [Section: UIHostingController<AnyView>] = [:]

        func show(_ which: Section, _ content: AnyView) {
            let old = children.first
            let new = pages[which] ?? UIHostingController(rootView: content)
            pages[which] = new
            new.rootView = content
            guard old !== new else { return }
            old?.willMove(toParent: nil)
            old?.view.removeFromSuperview()
            old?.removeFromParent()
            addChild(new)
            new.view.frame = view.bounds
            new.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(new.view)
            new.didMove(toParent: self)
        }
    }

    func makeUIViewController(context: Context) -> Holder { Holder() }

    func updateUIViewController(_ holder: Holder, context: Context) {
        holder.show(chosen, AnyView(page(chosen).environment(\.self, context.environment)))
    }
}

/// Whether there is room for columns: on a phone only after the system has come to rest.
struct SettledWidth: ViewModifier {
    @Binding var wide: Bool?
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        content.task(id: sizeClass) {
            if wide != nil, UIDevice.current.userInterfaceIdiom == .phone { try? await Task.sleep(for: .milliseconds(500)) }
            if !Task.isCancelled { wide = sizeClass == .regular }
        }
    }
}

/// Whether this phone puts its bars at the side (iPhone Duo): known from the first time it does, and remembered, so that
/// the sections do not change their places while the phone is opened and folded.
enum SideBar {
    static let key = "barAtTheSide"

    struct Watch: ViewModifier {
        @AppStorage(SideBar.key) private var known = false

        func body(content: Content) -> some View {
            if #available(iOS 27.1, *) { content.background(Probe { if !known { known = true } }) } else { content }
        }
    }

    @available(iOS 27.1, *)
    private struct Probe: UIViewRepresentable {
        let found: () -> Void

        final class Look: UIView {
            var found: (() -> Void)?
            override func layoutSubviews() {
                super.layoutSubviews()
                if traitCollection.verticalBarEdge != .unspecified { DispatchQueue.main.async { [found] in found?() } }
            }
        }

        func makeUIView(context: Context) -> Look {
            let v = Look()
            v.isUserInteractionEnabled = false
            v.found = found
            v.registerForTraitChanges(UITraitCollection.systemTraitsAffectingVerticalBarEdge) { (v: Look, _: UITraitCollection) in v.setNeedsLayout() }
            return v
        }

        func updateUIView(_ v: Look, context: Context) { v.found = found }
    }
}

/// The settings over the section that carries them. Between the two the pages move as the tabs do (`TabSlide`).
private struct SettingsGuest: ViewModifier {
    let shown: Bool
    /// The carrying section itself is the chosen one.
    let beside: Bool
    /// They stand to the left of it.
    let before: Bool

    func body(content: Content) -> some View {
        content
            .modifier(Aside(on: shown, edge: before ? 1 : -1))
            .overlay {
                if shown { SettingsHome().transition(Motion.reduces ? .identity : .move(edge: before ? .leading : .trailing)) }
            }
            // From another tab the system moves the whole page.
            .animation(shown || beside ? .spring(duration: 0.36, bounce: 0) : nil, value: shown)
    }

    private struct Aside: ViewModifier {
        let on: Bool, edge: CGFloat

        func body(content: Content) -> some View {
            content
                .visualEffect { [on, edge] view, room in view.offset(x: on ? edge * room.size.width : 0) }
                .allowsHitTesting(!on)
                .accessibilityHidden(on)
        }
    }
}

extension EnvironmentValues {
    /// The tabs stand along the top (a wide iPad window).
    @Entry var tabsOnTop = false
    /// The section a page stands in (`TabBarAway`).
    @Entry var sectionOfPage = ""
}

/// A page with buttons of its own where the tab bar was. The bar for set-aside letters stays away
/// from it too: left alone at the bottom, it lay over Delete, Move and Reply.
///
/// The page that appeared last decides, so with a finger going back the bar comes along with the page under
/// it; the first pages of the tabs say `on: false`. The bar itself is moved by `TabBarKeeper`: SwiftUI's own
/// hiding brought it out over a folder's buttons on the way back from a letter (iOS 27, 2026-12-25).
struct TabBarAway: ViewModifier {
    var on = true
    @Environment(\.tabsOnTop) private var tabsOnTop
    @Environment(\.sectionOfPage) private var section
    @Environment(MailStore.self) private var store
    @State private var id = UUID()
    @State private var here = false

    func body(content: Content) -> some View {
        content
            .onAppear { here = true; note() }
            .onChange(of: away) { if here { note() } }
            .onDisappear { here = false; store.tabPages.removeAll { $0.id == id } }
    }

    private var away: Bool { on && !tabsOnTop }

    private func note() {
        if let at = store.tabPages.firstIndex(where: { $0.id == id }), store.tabPages[at].away == away, at == store.tabPages.count - 1 { return }
        store.tabPages.removeAll { $0.id == id }
        store.tabPages.append((id, section, away))
    }
}

private struct TabBarKeeper: ViewModifier {
    @Environment(MailStore.self) private var store

    func body(content: Content) -> some View {
        // The first page may be there before the bar is.
        content.task(id: store.tabBarIsAway) {
            for _ in 0..<40 {
                if let tabs = MenuInstaller.tabBar()?.delegate as? UITabBarController {
                    // Under a page that grows over it the bar needs no movement of its own: that cost a third more
                    // of the time in which nothing moved (simulator, 2026-12-31: 131 ms, 97 without). It comes back
                    // with one: the page still lies there then, and the bar sprang up on top of it.
                    let covered = store.tabBarIsAway && Grow.covers
                    if tabs.isTabBarHidden != store.tabBarIsAway { tabs.setTabBarHidden(store.tabBarIsAway, animated: !covered && !store.isArriving) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
                if Task.isCancelled { return }
            }
        }
    }
}

/// iPhone: more than five buttons in Apple's own bar. UIKit puts the sixth and the search behind a
/// "More" only where the width is compact; the controller is told that it is regular, the bar itself and every page that
/// they are compact, as they were.
private struct WholeBar: ViewModifier {
    let on: Bool
    let tabs: [String]

    func body(content: Content) -> some View {
        // Again for a page that was built only when its tab was opened.
        content.background(Early { now() }).task(id: "\(on) \(tabs)") {
            for i in 0..<40 {
                if let all = MenuInstaller.tabBar()?.delegate as? UITabBarController { apply(all); if i > 10 { return } }
                try? await Task.sleep(for: .milliseconds(i < 5 ? 10 : 50))
                if Task.isCancelled { return }
            }
        }
    }

    /// Told as soon as the page stands in its window, before the first picture: else the bar is seen with "More" for a moment.
    private struct Early: UIViewRepresentable {
        let run: () -> Void

        final class Probe: UIView {
            var run: (() -> Void)?
            override func didMoveToWindow() { super.didMoveToWindow(); if window != nil { run?() } }
            override func layoutSubviews() { super.layoutSubviews(); run?() }
        }

        func makeUIView(context: Context) -> Probe {
            let v = Probe()
            v.isUserInteractionEnabled = false
            v.run = run
            return v
        }

        func updateUIView(_ v: Probe, context: Context) { v.run = run }
    }

    private func now() {
        if let all = MenuInstaller.tabBar()?.delegate as? UITabBarController { apply(all) }
    }

    private func apply(_ all: UITabBarController) {
        guard on else {
            guard all.traitOverrides.contains(UITraitHorizontalSizeClass.self) else { return }
            all.traitOverrides.remove(UITraitHorizontalSizeClass.self)
            all.tabBar.traitOverrides.remove(UITraitHorizontalSizeClass.self)
            for page in all.children { page.traitOverrides.remove(UITraitHorizontalSizeClass.self) }
            return
        }
        for page in all.children where !page.traitOverrides.contains(UITraitHorizontalSizeClass.self) { page.traitOverrides.horizontalSizeClass = .compact }
        guard !all.traitOverrides.contains(UITraitHorizontalSizeClass.self) else { return }
        all.tabBar.traitOverrides.horizontalSizeClass = .compact
        all.traitOverrides.horizontalSizeClass = .regular
    }
}

/// The bar for set-aside letters rides on the tab bar's accessory slot (iOS 26.1 and later).
private struct DraftsAccessory: ViewModifier {
    let on: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: on) { MinimizedDraftsBar() }
        } else {
            content
        }
    }
}

/// The letters set aside while being written: one line, "Draft", with the
/// subject; a tap opens it where it was left, the cross throws it away.
private struct MinimizedDraftsBar: View {
    @Environment(MailStore.self) private var store

    var body: some View {
        if let draft = store.minimized.last {
            HStack(spacing: 10) {
                Button {
                    store.reopen(draft)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "square.and.pencil")
                        VStack(alignment: .leading, spacing: 0) {
                            Text(draft.message.subject.isEmpty ? String(localized: "Новое письмо") : draft.message.subject)
                                .font(.subheadline.weight(.semibold)).lineLimit(1)
                            Text("Черновик").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button {
                    store.throwAway(draft)
                } label: {
                    Image(systemName: "xmark").font(.footnote.weight(.bold)).padding(6)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Закрыть")
            }
            .padding(.horizontal, 16)
        }
    }
}
#endif
