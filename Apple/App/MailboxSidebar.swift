import SwiftUI

/// Every mailbox, each one opening up (chevron) into its folders. The one in use
/// starts open; which are open is remembered.
struct MailboxSidebar: View {
    @Environment(MailStore.self) private var store
    var title: String = "Ящики"
    @AppStorage("expandedMailboxes") private var expandedList = ""
    @AppStorage("expandedMailboxesSeeded") private var expandedSeeded = false
    #if os(macOS)
    @Environment(\.sectionShown) private var sectionShown
    @AppStorage("macSidebarOrder") private var sidebarOrderRaw = ""
    /// Bumped when a mailbox's folders were put in another order, so the list is built again.
    @State private var folderTick = 0
    #endif
    @AppStorage(Favourites.key) private var favouriteRaw = ""
    @State private var editingFavourites = false

    var body: some View {
        listContent
        #if os(iOS)
        .toolbarTitle(title)
        #else
        .navigationTitle(title)
        #endif
        .toolbar {
            #if os(iOS)
            ToolbarItem {
                Menu {
                    Button {
                        store.isAddingAccount = true
                    } label: {
                        Label("Добавить ящик", systemImage: "plus")
                    }
                    Button {
                        store.openSettings()
                    } label: {
                        Label("Настройки ящиков", systemImage: "gearshape")
                    }
                    Divider()
                    Button {
                        editingFavourites = true
                    } label: {
                        Label("Изменить", systemImage: "pencil")
                    }
                } label: {
                    Label("Ещё", systemImage: "ellipsis.circle")
                }
            }
            #endif
        }
        .sheet(isPresented: $editingFavourites) { FavouritesEditor() }
        .overlay {
            if store.accounts.isEmpty {
                ContentUnavailableView {
                    Label("Ни одного ящика", systemImage: "envelope.badge")
                } description: {
                    Text("Добавьте почтовый ящик, чтобы начать.")
                } actions: {
                    Button("Добавить ящик") { store.isAddingAccount = true }
                    DeviceReceiveButton()
                }
            }
        }
        .onAppear {
            // The mailbox in use is open the first time.
            // Only once: later, "all closed" is a state to remember too.
            if !expandedSeeded {
                expandedSeeded = true
                if expandedList.isEmpty, let id = store.selectedAccountID { expandedList = id }
            }
        }
    }

    // MARK: The list itself

    @ViewBuilder
    private var listContent: some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            phoneList
        } else {
            splitList
        }
        #else
        splitList
        #endif
    }

    /// iPad: a sidebar that picks what the columns beside it show.
    private var splitList: some View {
        #if os(macOS)
        macList
        #else
        List(selection: selection) {
            if store.accounts.count > 0 { favourites }
            ForEach(store.shownAccounts, id: \.id) { account in
                DisclosureGroup(isExpanded: expansion(for: account.id)) {
                    folderRows(of: account)
                } label: {
                    Label {
                        Text(store.name(of: account)).fontWeight(.semibold)
                    } icon: {
                        Image(systemName: "tray.2").foregroundStyle(.tint)
                    }
                }
                .contextMenu {
                    Button("Выше") { store.moveAccount(account.id, by: -1) }
                        .disabled(store.accounts.first?.id == account.id)
                    Button("Ниже") { store.moveAccount(account.id, by: 1) }
                        .disabled(store.accounts.last?.id == account.id)
                }
            }
            .onMove { from, to in store.moveAccounts(from: from, to: to) }
        }
        .listSectionSpacing(8)
        // Pull down to ask every mailbox again.
        .refreshable { await store.refreshMailboxesScreen() }
        #endif
    }

    #if os(iOS)
    /// Where a tap in the phone's Mail tab goes: into the folder, right here.
    struct Route: Hashable, Codable {
        var scope: ListScope?
        var account: String?
        var mailbox: String?

        init(scope: ListScope? = nil, account: String? = nil, mailbox: String? = nil) {
            (self.scope, self.account, self.mailbox) = (scope, account, mailbox)
        }

        /// The list the store shows.
        init(_ shown: MailSelection) {
            if shown.scope == .folder { self.init(account: shown.account, mailbox: shown.mailbox) } else { self.init(scope: shown.scope) }
        }
    }

    /// iPhone: nothing is "selected" here — a tap opens the folder inside this tab.
    /// Each mailbox opens up and closes with a motion of its own.
    private var phoneList: some View {
        List {
            FocusNote(kind: .mailboxes)
            if store.accounts.count > 0 {
                let ids = Favourites.shown(favouriteRaw)
                if !ids.isEmpty {
                    Section("Избранное") {
                        ForEach(ids, id: \.self) { id in
                            if let item = favouriteItem(id) {
                                link(item.route, item.title, item.symbol, count: item.count)
                            }
                        }
                        laterRow
                    }
                }
            }
            ForEach(store.shownAccounts, id: \.id) { account in
                Section {
                    let open = openIDs.contains(account.id)
                    Button {
                        let now = !open
                        Haptics.play(.selection)
                        Motion.run(Motion.smooth) { setOpen(account.id, now) }
                        if now { Task { await store.refreshFolders(of: account.id) } }
                    } label: {
                        HStack {
                            Label {
                                Text(store.name(of: account)).fontWeight(.semibold)
                            } icon: {
                                Image(systemName: "tray.2").foregroundStyle(.tint)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(open ? 90 : 0))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if open {
                        ForEach(store.folders(of: account.id), id: \.name) { box in
                            link(.init(account: account.id, mailbox: box.name), box.displayName, icon(for: box.role), count: Int(box.unread))
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                }
            }
        }
        .listSectionSpacing(8)
        // A new letter from here: the round plus of the Calendar.
        .safeAreaInset(edge: .bottom, spacing: 0) { ComposeCorner() }
        // Pull down to ask every mailbox again: folders and unread counts.
        .refreshable { await store.refreshMailboxesScreen() }
        .animation(Motion.smooth, value: expandedList)
        .modifier(TabBarAway(on: false))
        .navigationDestination(for: Route.self) { route in
            // The files leave the lists of letters as they are.
            if let scope = route.scope, scope.hasOwnScreen { OwnScreen(scope: scope, folderStyle: true) } else {
                MessageList(folderStyle: true)
                    .searchable(text: searchBinding, prompt: "Поиск в почте")
                    .mailSearchScopes(store)
                    .task(id: route) { apply(route) }
                    .onAppear { store.searchScope = .folder }
            }
        }
    }

    private var searchBinding: Binding<String> {
        Binding(get: { store.searchText }, set: { store.searchText = $0 })
    }

    private func link(_ route: Route, _ title: String, _ symbol: String, count: Int = 0) -> some View {
        NavigationLink(value: route) { row(title, symbol: symbol, count: count) }
    }

    private func apply(_ route: Route) {
        // The destination can appear again (back from a letter, tab switch):
        // do nothing then, or the list would reset under the reader.
        if let scope = route.scope {
            if store.scope != scope { store.selectScope(scope) }
        } else if let account = route.account, let mailbox = route.mailbox {
            if store.scope != .folder || store.selectedAccountID != account || store.selectedMailbox != mailbox {
                store.open(accountID: account, mailbox: mailbox)
            }
        }
    }

    private func setOpen(_ id: String, _ open: Bool) {
        var ids = openIDs
        if open { ids.insert(id) } else { ids.remove(id) }
        expandedList = ids.sorted().joined(separator: ",")
    }
    #endif

    private func folderRows(of account: AccountConfig) -> some View {
        ForEach(store.folders(of: account.id), id: \.name) { box in
            row(box.displayName, symbol: icon(for: box.role), count: Int(box.unread))
                .tag(Self.tag(account.id, box.name))
        }
    }

    private func row(_ title: String, symbol: String, count: Int = 0) -> some View {
        Label {
            HStack {
                Text(title)
                Spacer()
                if count > 0 {
                    Text("\(count)")
                        .font(.body.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: symbol).foregroundStyle(.tint)
        }
    }

    /// "Send Later", there only while something waits in it, as in Apple Mail.
    @ViewBuilder
    private var laterRow: some View {
        if !store.scheduled.isEmpty {
            Button { store.showsScheduled = true } label: {
                row(String(localized: "Отправить позже"), symbol: "clock", count: store.scheduled.count).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: Favourites — the same folder of every mailbox at once

    private func folder(_ role: MailboxRole, of account: AccountConfig) -> MailboxInfo? {
        store.folders(of: account.id).first { $0.role == role }
    }

    private func total(unreadIn role: MailboxRole) -> Int {
        store.shownAccounts.reduce(0) { $0 + Int(folder(role, of: $1)?.unread ?? 0) }
    }

    /// Unread letters in every folder where mail is read (not the bin, junk, drafts, sent).
    private var totalUnread: Int {
        store.shownAccounts.reduce(0) { sum, account in
            sum + store.folders(of: account.id)
                .filter { ![.trash, .junk, .drafts, .sent].contains($0.role) }
                .reduce(0) { $0 + Int($1.unread) }
        }
    }

    #if os(iOS)
    /// What one Favourites entry is: its title, icon, count and where it leads.
    private func favouriteItem(_ id: String) -> (route: Route, title: String, symbol: String, count: Int)? {
        if let scope = Favourites.scope(id) {
            let count: Int = switch scope {
            case .allInboxes: total(unreadIn: .inbox)
            case .flagged: store.flaggedTotal
            case .unread: totalUnread
            case .remind: store.snoozedCount
                case .needsAnswer: store.askedOfMe.count
                case .upcoming: store.upcoming.filter { $0.held == nil }.count
                case .parcels: store.parcels.count
            default: 0
            }
            return (Route(scope: scope), Favourites.title(of: scope), Favourites.symbol(of: scope), count)
        }
        guard let f = Favourites.folder(id),
              let account = store.accounts.first(where: { $0.id == f.account }),
              let box = store.folders(of: account.id).first(where: { $0.name == f.mailbox }) else { return nil }
        let title = store.accounts.count > 1 ? "\(box.displayName) · \(store.name(of: account))" : box.displayName
        return (Route(account: account.id, mailbox: box.name), title, icon(for: box.role), Int(box.unread))
    }

    @ViewBuilder
    private var favourites: some View {
        let ids = Favourites.shown(favouriteRaw)
        if !ids.isEmpty {
            Section("Избранное") {
                ForEach(ids, id: \.self) { id in
                    if let item = favouriteItem(id) {
                        row(item.title, symbol: item.symbol, count: item.count)
                            .tag(item.route.scope.map { Self.scopeTag($0) } ?? Self.tag(item.route.account ?? "", item.route.mailbox ?? ""))
                    }
                }
                laterRow
            }
        }
    }
    #endif

    private static func scopeTag(_ scope: ListScope) -> String { "scope:" + scope.rawValue }

    #if os(macOS)
    // MARK: The Mac's sidebar — rows drawn here, so a chosen row is the light grey of Apple Mail

    /// What stands in the sidebar, top to bottom: the Favourites block and every mailbox, in the
    /// order the person made. Each is one list row, so the list's own drag moves it, to any place.
    private var sidebarItems: [String] {
        let saved = sidebarOrderRaw.split(separator: ",").map(String.init)
        let all = ["fav"] + store.shownAccounts.map(\.id)
        func rank(_ id: String) -> Int { saved.firstIndex(of: id) ?? Int.max }
        return all.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    private func saveSidebar(_ list: [String]) {
        sidebarOrderRaw = list.joined(separator: ",")
        store.setAccountOrder(list.filter { $0 != "fav" })
    }

    private func shiftSidebar(_ id: String, by step: Int) {
        var list = sidebarItems
        guard let i = list.firstIndex(of: id), list.indices.contains(i + step) else { return }
        list.swapAt(i, i + step)
        saveSidebar(list)
    }

    /// What the Favourites block holds, as the editor keeps it (the same list as on the phone):
    /// the ready-made views over every mailbox and single folders of single mailboxes.
    private var favouriteItems: [String] {
        Favourites.shown(favouriteRaw).filter { id in
            if Favourites.scope(id) != nil { return true }
            guard let f = Favourites.folder(id) else { return false }
            return store.folders(of: f.account).contains { $0.name == f.mailbox }
        }
    }

    private func saveFavourites(_ list: [String]) {
        favouriteRaw = Favourites.raw(list)
        // The editor's own order follows what was dragged here.
        UserDefaults.standard.removeObject(forKey: Favourites.orderKey)
    }

    private func moveFavourite(_ id: String, by step: Int) {
        var list = favouriteItems
        guard let i = list.firstIndex(of: id), list.indices.contains(i + step) else { return }
        list.swapAt(i, i + step)
        saveFavourites(list)
    }

    /// One line of the sidebar. The favourites are rows of the list itself (not rows inside one row),
    /// so the list's own drag moves them: a favourite among the favourites, a mailbox inside "Все
    /// входящие" among the mailboxes, and a whole mailbox (kept as one row) to any place.
    enum SideItem: Hashable {
        case favHeader
        case fav(String)
        case favChild(String, String)   // favourite, mailbox
        case accountHeader(String)
        case folder(String, String)     // mailbox, folder name
    }

    private var flatItems: [SideItem] {
        _ = folderTick
        var out: [SideItem] = []
        for unit in sidebarItems {
            if unit == "fav" {
                guard store.accounts.count > 0 else { continue }
                out.append(.favHeader)
                for id in favouriteItems {
                    out.append(.fav(id))
                    if let role = Self.favouriteRole(id), openIDs.contains("fav:" + id) {
                        for account in store.shownAccounts where folder(role, of: account) != nil { out.append(.favChild(id, account.id)) }
                    }
                }
            } else {
                out.append(.accountHeader(unit))
                if openIDs.contains(unit) {
                    for box in orderedFolders(of: unit) { out.append(.folder(unit, box.name)) }
                }
            }
        }
        return out
    }

    /// The folders of a mailbox in the order the person put them (the ones never moved keep their own).
    private func orderedFolders(of account: String) -> [MailboxInfo] {
        let all = store.folders(of: account)
        let saved = (UserDefaults.standard.string(forKey: "folderOrder." + account) ?? "")
            .components(separatedBy: "\u{1F}").filter { !$0.isEmpty }
        func rank(_ n: String) -> Int { saved.firstIndex(of: n) ?? Int.max }
        return all.enumerated().sorted { (rank($0.element.name), $0.offset) < (rank($1.element.name), $1.offset) }.map(\.element)
    }

    private static func favouriteRole(_ id: String) -> MailboxRole? {
        switch id {
        case "scope:allInboxes": .inbox
        case "scope:allDrafts": .drafts
        case "scope:allSent": .sent
        case "scope:allTrash": .trash
        default: nil
        }
    }

    /// What the list now says after `items` was dragged: the new order of each kind of thing.
    /// A place that makes no sense (a favourite among the mailboxes) is simply not taken: the list
    /// is built again from the saved orders.
    private func applyMove(_ before: [SideItem], from: IndexSet, to: Int) {
        var items = before
        let moved = from.map { before[$0] }
        items.move(fromOffsets: from, toOffset: to)
        guard let first = moved.first else { return }
        switch first {
        case .favHeader:
            return
        case .fav:
            saveFavourites(items.compactMap { if case .fav(let id) = $0 { id } else { nil } })
        case .favChild(let group, _):
            let order = items.compactMap { item -> String? in
                if case .favChild(let g, let a) = item, g == group { return a }
                return nil
            }
            // These mailboxes took the places the others of them had; the rest stay where they were.
            var list = sidebarItems
            var queue = order[...]
            for i in list.indices where order.contains(list[i]) {
                if let next = queue.popFirst() { list[i] = next }
            }
            saveSidebar(list)
        case .folder(let account, _):
            // Folders change places inside their own mailbox only.
            let names = items.compactMap { item -> String? in
                if case .folder(let a, let n) = item, a == account { return n }
                return nil
            }
            UserDefaults.standard.set(names.joined(separator: "\u{1F}"), forKey: "folderOrder." + account)
            folderTick += 1
        case .accountHeader(let id):
            // The mailbox moves with its folders: it goes before the mailbox whose heading it was
            // dropped on, after the mailbox whose folder it was dropped on.
            func owner(_ item: SideItem) -> String {
                switch item {
                case .favHeader, .fav, .favChild: "fav"
                case .accountHeader(let a), .folder(let a, _): a
                }
            }
            var rest = before.filter { $0 != .accountHeader(id) }
            rest.removeAll { if case .folder(let a, _) = $0, a == id { true } else { false } }
            let target = min(to, before.count)
            // The item that was at the drop place, if it is still there.
            let at: SideItem? = target < before.count ? before[target] : nil
            var units: [String] = []
            for item in rest { let u = owner(item); if !units.contains(u) { units.append(u) } }
            var list = units
            if let at, at != .accountHeader(id), owner(at) != id {
                let u = owner(at)
                let index = list.firstIndex(of: u) ?? list.count
                if case .folder = at { list.insert(id, at: min(index + 1, list.count)) } else { list.insert(id, at: index) }
            } else if target >= before.count {
                list.append(id)
            } else if let at, owner(at) == id {
                list = sidebarItems.filter { $0 != id }
                list.insert(id, at: sidebarItems.firstIndex(of: id) ?? list.count)
            } else {
                list.insert(id, at: 0)
            }
            saveSidebar(list)
        }
    }

    /// For the self-test: the same move on plain ids, returning the three saved orders.
    func sidebarSelfTest() -> String {
        func run(_ name: String, _ f: () -> Void) -> String {
            sidebarOrderRaw = ""; favouriteRaw = ""
            expandedList = "fav:scope:allInboxes"
            f()
            return "\(name): top=\(sidebarItems) fav=\(favouriteItems)"
        }
        var lines: [String] = []
        var lines2 = ""
        lines.append(run("start") {})
        lines.append(run("favourite allSent to top of favourites") {
            let items = flatItems
            if let i = items.firstIndex(of: .fav("scope:allSent")) { applyMove(items, from: IndexSet(integer: i), to: 1) }
        })
        lines.append(run("mailbox a3 inside All Inboxes to first") {
            let items = flatItems
            if let i = items.firstIndex(where: { if case .favChild(_, "a3") = $0 { true } else { false } }),
               let j = items.firstIndex(where: { if case .favChild = $0 { true } else { false } }) {
                applyMove(items, from: IndexSet(integer: i), to: j)
            }
        })
        lines.append(run("account a2 to the very top") {
            let items = flatItems
            if let i = items.firstIndex(of: .accountHeader("a2")) { applyMove(items, from: IndexSet(integer: i), to: 0) }
        })
        lines.append(run("folder Netze above Inbox in a1") {
            expandedList = "a1"
            let items = flatItems
            if let i = items.firstIndex(of: .folder("a1", "Netze")), let j = items.firstIndex(of: .folder("a1", "INBOX")) {
                applyMove(items, from: IndexSet(integer: i), to: j)
            }
            lines2 = orderedFolders(of: "a1").map(\.name).joined(separator: ",")
        })
        lines.append("a1 folders: " + lines2)
        UserDefaults.standard.removeObject(forKey: "folderOrder.a1")
        sidebarOrderRaw = ""; favouriteRaw = ""
        return lines.joined(separator: "\n")
    }

    private var macList: some View {
        List {
            ForEach(flatItems, id: \.self) { item in
                sideRow(item)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: rowTop(item), leading: Row.side, bottom: 0, trailing: Row.side))
            }
            .onMove { from, to in applyMove(flatItems, from: from, to: to) }
            if !store.scheduled.isEmpty {
                macRow(String(localized: "Отправить позже"), "clock", count: store.scheduled.count, tag: "later", action: { store.showsScheduled = true })
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 6, leading: Row.side, bottom: 0, trailing: Row.side))
            }
        }
        .listStyle(.sidebar)
        .animation(Motion.smooth, value: expandedList)
        .animation(Motion.smooth, value: flatItems)
        .refreshable { await store.refreshMailboxesScreen() }
        #if DEBUG
        .onAppear {
            if ProcessInfo.processInfo.arguments.contains("-gmSidebarTest") {
                try? sidebarSelfTest().write(to: FileManager.default.temporaryDirectory.appendingPathComponent("gm-sidebar-test.txt"), atomically: true, encoding: .utf8)
            }
        }
        #endif
    }

    private func rowTop(_ item: SideItem) -> CGFloat {
        switch item {
        case .favHeader, .accountHeader: 6
        default: 1
        }
    }

    @ViewBuilder
    private func sideRow(_ item: SideItem) -> some View {
        switch item {
        case .favHeader:
            Text("Избранное")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, Row.heading)
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contextMenu { Button("Изменить избранное…") { editingFavourites = true } }
        case .fav(let id):
            favourite(id)
                .contextMenu {
                    Button("Выше") { moveFavourite(id, by: -1) }.disabled(favouriteItems.first == id)
                    Button("Ниже") { moveFavourite(id, by: 1) }.disabled(favouriteItems.last == id)
                    Divider()
                    Button("Убрать из избранного") { saveFavourites(favouriteItems.filter { $0 != id }) }
                    Button("Изменить избранное…") { editingFavourites = true }
                }
        case .favChild(let group, let accountID):
            if let account = store.accounts.first(where: { $0.id == accountID }),
               let role = Self.favouriteRole(group), let box = folder(role, of: account) {
                macRow(store.name(of: account), favouriteSymbol(group), count: Int(box.unread),
                       tag: Self.tag(account.id, box.name), indent: true)
            }
        case .accountHeader(let id):
            if let account = store.accounts.first(where: { $0.id == id }) {
                MacAccountHeader(account: account, title: store.name(of: account), open: openIDs.contains(account.id),
                                 toggle: { expansion(for: account.id).wrappedValue.toggle() })
                    .contextMenu {
                        Button("Выше") { shiftSidebar(id, by: -1) }.disabled(sidebarItems.first == id)
                        Button("Ниже") { shiftSidebar(id, by: 1) }.disabled(sidebarItems.last == id)
                    }
            }
        case .folder(let accountID, let name):
            if let box = store.folders(of: accountID).first(where: { $0.name == name }) {
                macRow(box.displayName, icon(for: box.role), count: Int(box.unread), tag: Self.tag(accountID, box.name))
            }
        }
    }

    private func favouriteSymbol(_ id: String) -> String {
        Favourites.scope(id).map { Favourites.symbol(of: $0) } ?? "folder"
    }

    /// One favourite row: the chevron (where it has children), icon, name, count.
    @ViewBuilder
    private func favourite(_ id: String) -> some View {
        let key = "fav:" + id
        let open = openIDs.contains(key)
        let turn: (() -> Void)? = Self.favouriteRole(id) == nil ? nil : { expansion(for: key).wrappedValue = !open }
        Group {
            if let scope = Favourites.scope(id) {
                let count: Int = switch scope {
                case .allInboxes: total(unreadIn: .inbox)
                case .flagged: store.flaggedTotal
                case .unread: totalUnread
                case .remind: store.snoozedCount
                case .needsAnswer: store.askedOfMe.count
                case .upcoming: store.upcoming.filter { $0.held == nil }.count
                case .parcels: store.parcels.count
                default: 0
                }
                macRow(Favourites.title(of: scope), Favourites.symbol(of: scope), count: count, tag: Self.scopeTag(scope),
                       open: open, turn: turn)
            } else if let f = Favourites.folder(id),
                      let account = store.accounts.first(where: { $0.id == f.account }),
                      let box = store.folders(of: account.id).first(where: { $0.name == f.mailbox }) {
                macRow(store.accounts.count > 1 ? "\(box.displayName) · \(store.name(of: account))" : box.displayName,
                       icon(for: box.role), count: Int(box.unread), tag: Self.tag(account.id, box.name))
            }
        }
    }

    /// Where things stand in a row, measured against Apple Mail (macOS 27, 2026-12-22), in points from
    /// the row's left edge, which is 9.5 from the window's: the chevron's middle 7.5, the icon's 28.5,
    /// the name 46; a mailbox under "All Inboxes" stands 13.5 further in. The light grey of the row
    /// shown lies behind all of it, the chevron too.
    fileprivate enum Row {
        /// The sidebar list keeps 16.5 points free at both sides by itself.
        static let side: CGFloat = -7
        static let chevron: CGFloat = 16.5
        static let icon: CGFloat = 24
        static let gap: CGFloat = 5.5
        static let child: CGFloat = 13.5
        static let heading: CGFloat = 9
    }

    /// A folder row: chevron (where it has children), icon, name, count; light grey behind it while it
    /// is the one shown.
    private func macRow(_ title: String, _ symbol: String, count: Int = 0, tag: String, indent: Bool = false,
                        open: Bool = false, turn: (() -> Void)? = nil, action: (() -> Void)? = nil) -> some View {
        let chosen = selection.wrappedValue == tag
        // Not a Button: a button takes the press for itself and the list could never drag the row.
        return HStack(spacing: 0) {
                if let turn {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .frame(width: 15, height: 24)
                        .frame(width: Row.chevron, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: turn)
                } else {
                    Color.clear.frame(width: Row.chevron, height: 24)
                }
                // Measured against Apple Mail on a 13-inch MacBook Air: 13-point text, a 17-point wide icon.
                Image(systemName: symbol).font(.system(size: 15)).foregroundStyle(.tint).frame(width: Row.icon)
                    .padding(.trailing, Row.gap)
                Text(title).font(.system(size: 13, weight: chosen ? .semibold : .regular)).lineLimit(1)
                Spacer(minLength: 4)
                if count > 0 {
                    Text("\(count)").font(.system(size: 13).monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 3)
            .padding(.trailing, 8)
            .padding(.leading, indent ? Row.child : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(chosen ? Color.primary.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture { if let action { action() } else { selection.wrappedValue = tag } }
        .animation(Motion.smooth, value: chosen)
    }

    #endif

    // MARK: Selection — one string names an account and a folder

    private static func tag(_ account: String, _ box: String) -> String { account + "\u{1F}" + box }

    private var selection: Binding<String?> {
        Binding(
            get: {
                if store.scope != .folder { return Self.scopeTag(store.scope) }
                guard let account = store.selectedAccountID, let box = store.selectedMailbox else { return nil }
                return Self.tag(account, box)
            },
            set: { value in
                guard let value else { return }
                if value.hasPrefix("scope:"), let scope = ListScope(rawValue: String(value.dropFirst(6))) {
                    store.selectScope(scope)
                    return
                }
                let parts = value.components(separatedBy: "\u{1F}")
                guard parts.count == 2 else { return }
                store.open(accountID: parts[0], mailbox: parts[1])
            }
        )
    }

    // MARK: Which mailboxes are open

    private var openIDs: Set<String> { Set(expandedList.split(separator: ",").map(String.init)) }

    private func expansion(for id: String) -> Binding<Bool> {
        Binding(
            get: { openIDs.contains(id) },
            set: { open in
                var ids = openIDs
                if open { ids.insert(id) } else { ids.remove(id) }
                Haptics.play(.selection)
                Motion.run(Motion.smooth) { expandedList = ids.sorted().joined(separator: ",") }
                if open, !id.hasPrefix("fav:") { Task { await store.refreshFolders(of: id) } }
            }
        )
    }

    private func icon(for role: MailboxRole) -> String {
        switch role {
        case .inbox: "tray"
        case .sent: "paperplane"
        case .drafts: "doc"
        case .trash: "trash"
        case .junk: "xmark.bin"
        case .archive: "archivebox"
        case .other: "folder"
        }
    }
}

/// "Mailboxes" in the Mail screen: choose which mailbox and folder the list shows,
/// without leaving it.
struct MailboxChooser: View {
    @Environment(MailStore.self) private var store
    #if os(iOS)
    @AppStorage(Favourites.key) private var favouriteRaw = ""
    #endif

    #if os(iOS)
    /// Any entry of Favourites can be what the list shows.
    @ViewBuilder
    private var favouriteButtons: some View {
        Section("Избранное") {
            let current = store.currentFavourite(favouriteRaw)
            ForEach(Favourites.shown(favouriteRaw), id: \.self) { id in
                if let scope = Favourites.scope(id) {
                    // The phone's Mail tab lists letters only; the files are in "Mailboxes" there.
                    if scope != .files || UIDevice.current.userInterfaceIdiom != .phone { pick(Favourites.title(of: scope), checked: id == current) { store.selectScope(scope) } }
                } else if let f = Favourites.folder(id),
                          let account = store.accounts.first(where: { $0.id == f.account }),
                          let box = store.folders(of: account.id).first(where: { $0.name == f.mailbox }) {
                    let title = store.accounts.count > 1 ? "\(box.displayName) · \(store.name(of: account))" : box.displayName
                    pick(title, checked: id == current) {
                        store.open(accountID: f.account, mailbox: f.mailbox)
                    }
                }
            }
        }
    }

    #endif

    private func pick(_ title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if checked { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }

    /// Whether one of the favourites is the list now (so the folders below stay untick).
    private var hasFavouriteTick: Bool {
        #if os(iOS)
        store.currentFavourite(favouriteRaw) != nil
        #else
        false
        #endif
    }

    var body: some View {
        Menu {
            #if os(iOS)
            favouriteButtons
            #endif
            // One choice among the favourites; an account opens a second menu with
            // its own folders. A folder that is already ticked above is not ticked twice.
            Section("Ящики") {
                ForEach(store.shownAccounts, id: \.id) { account in
                    Menu {
                        ForEach(store.folders(of: account.id), id: \.name) { box in
                            pick(box.unread > 0 ? "\(box.displayName) · \(box.unread)" : box.displayName,
                                 checked: !hasFavouriteTick && store.scope == .folder
                                    && account.id == store.selectedAccountID && box.name == store.selectedMailbox) {
                                store.open(accountID: account.id, mailbox: box.name)
                            }
                        }
                    } label: {
                        Label(store.name(of: account), systemImage: "person.crop.circle")
                    }
                }
            }
        } label: {
            Label("Ящики", systemImage: "tray.2")
        }
        .onAppear {
            // Folders of mailboxes that are not open come from the cache; make sure it has them.
            for account in store.accounts where account.id != store.selectedAccountID {
                Task { await store.refreshFolders(of: account.id) }
            }
        }
    }
}

#if os(macOS)
/// A mailbox's grey heading in the Mac's sidebar; its chevron shows on the right while the pointer
/// is over it (always while the mailbox is closed).
private struct MacAccountHeader: View {
    let account: AccountConfig
    let title: String
    let open: Bool
    let toggle: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(open ? 90 : 0))
                .opacity(hovering || !open ? 1 : 0)
        }
        .padding(.horizontal, MailboxSidebar.Row.heading)
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture { toggle() }
        .onHover { hovering = $0 }
    }
}
#endif
