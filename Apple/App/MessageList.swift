import SwiftUI

extension EnvironmentValues {
    /// Whether the message lists below belong to the tab on screen, and so may
    /// show the open letter. Defaults to yes (the desktop has one list).
    @Entry var listOwnsDetail: Bool = true
}

struct MessageList: View {
    @AppStorage("collapseReadInThreads") private var collapseRead = true
    @Environment(MailStore.self) var store
    @Environment(\.listOwnsDetail) private var ownsDetail
    @Environment(\.growWindow) private var growWindow
    /// A fixed title (the phone's tabs say "Почта" / "Поиск"); nil shows the
    /// open folder's name, which is what the desktop column wants.
    var titleOverride: String? = nil
    /// The Mail tab: category buttons under the title. (Which mailbox and folder it
    /// shows is chosen with the tray button and the tab's long-press menu.)
    var isMailTab = false
    /// The Mail tab tucks the search field away until the list is pulled down.
    var searchHidesUntilPulled = false
    /// A folder opened from the Mailboxes tab, drawn the way Apple Mail draws one:
    /// no tab bar, filters under the title, and at the bottom the filter button,
    /// the search field and the new-message button.
    var folderStyle = false

    #if os(macOS)
    @Environment(\.sectionShown) private var sectionShown
    #endif
    #if os(iOS)
    @Environment(\.tabsOnTop) private var tabsOnTop
    @State private var selecting = false
    /// The tab bar has made way for the actions. Apart from `selecting`, which moves the rows:
    /// animated together, the list lost its last rows for the length of the movement.
    @State private var actionsShown = false
    @State private var hiddenSearchFor = ""
    @State private var picked: [String: [MessageHeader]] = [:]
    @State private var confirmingBatchDelete = false
    @AppStorage("searchBarAlways") private var searchBarAlways = false
    #endif
    /// "Вид" in the menu of the list, as in Apple Mail.
    @AppStorage("showCategories") private var showCategories = true
    @AppStorage(CategoryChips.panelKey) private var categoriesOnPanel = false
    @AppStorage(CategoryChips.groundKey) private var headerBlurred = true
    @AppStorage("showContactPhotos") private var photosOn = true
    @State private var aboutCategories = false
    @AppStorage("swipeLeading1") private var swipeLeading1 = SwipeAction.defaultLeading[0]
    @AppStorage("swipeLeading2") private var swipeLeading2 = SwipeAction.defaultLeading[1]
    @AppStorage("swipeLeading3") private var swipeLeading3 = SwipeAction.defaultLeading[2]
    @AppStorage("swipeTrailing1") private var swipeTrailing1 = SwipeAction.defaultTrailing[0]
    @AppStorage("swipeTrailing2") private var swipeTrailing2 = SwipeAction.defaultTrailing[1]
    @AppStorage("swipeTrailing3") private var swipeTrailing3 = SwipeAction.defaultTrailing[2]

    /// Whether this list has the category buttons, and so is cut down by them.
    private var showsKinds: Bool {
        #if os(iOS)
        // A folder from "Ящики" and the "Почта" tab: both show the buttons.
        (folderStyle || isMailTab) && showCategories && !store.tellsMailboxesApart
        #else
        showCategories
        #endif
    }

    private var rows: [MessageRowItem] { store.rows(byKind: showsKinds) }

    /// The rows of the list: letters and conversations, and the line shown while older ones load.
    @ViewBuilder
    private func listRows(_ rows: [MessageRowItem]) -> some View {
            // Asked in each row that appeared, the whole list was sorted out anew for every one of them.
            let last = rows.last?.id
            ForEach(rows) { row in
                rowView(row)
                    // The last row appearing is the signal to show another
                    // page: no scroll offsets, no fixed row height assumed.
                    .onAppear {
                        if row.id == last { store.loadMore() }
                    }
            }
            // Only while the SERVER is being asked. Paging out of the local
            // cache is instant, and a spinner that flashes for one frame on
            // every scroll reads as a stutter rather than as progress.
            if store.searchingServer, !store.searchText.isEmpty { ServerSearchRow() }
            if store.isLoadingMore {
                HStack {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Text("Загружаются письма постарше…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .listRowSeparator(.hidden)
            }
    }

    var body: some View {
        @Bindable var store = store
        // Once for all of the screen: each time it is asked it goes through every letter.
        let rows = rows

        Group {
            #if os(macOS)
            List(selection: macSelectionBinding) { listRows(rows) }
            #else
            List(selection: selection) { listRows(rows) }
            #endif
        }
        .environment(\.rowFacts, RowFacts(store))
        .listStyle(.inset)
        .modifier(KeepsListPlace(identity: store.listIdentity, rows: rows, now: { self.rows }, more: store.loadMore))
        #if os(iOS)
        // The search field starts folded away, once per list, as soon as its
        // rows are there; never again, so scrolling is not pulled back.
        .hidesSearchUntilPulled(
            when: !searchBarAlways && searchHidesUntilPulled
                && hiddenSearchFor != store.listIdentity && !rows.isEmpty
        ) { [identity = store.listIdentity] in hiddenSearchFor = identity }
        #endif
        // Another folder or another mailbox fades in instead of jumping.
        .id(store.listIdentity)
        .transition(Motion.crossfade)
        .animation(Motion.smooth, value: store.listIdentity)
        #if os(iOS)
        .modifier(ListTitle(folderStyle: folderStyle, title: title, count: rows.count))
        #else
        // The Mac shows the name under the Mail / Calendar switch, above the categories
        // (`macHeader`), not in the toolbar.
        .navigationTitle("")
        #endif
        .refreshable { await store.refreshRequested() }
        #if os(macOS)
        // Another folder starts with nothing chosen; the Delete key deletes what is chosen.
        .onChange(of: store.listIdentity) { _, _ in store.clearMacSelection() }
        .onDeleteCommand {
            guard sectionShown else { return }
            if store.macSelection.count > 1 { store.requestBatchDelete() }
            else if let m = store.selectedMessage { store.requestDelete(m) }
        }
        #endif
        // On the Mac the bar of the sections takes the toolbar over the list; the list's own buttons are in its header.
        #if os(iOS)
        .toolbar {
            if folderStyle || isMailTab {
                folderToolbar
            } else {
                standardToolbar
            }
        }
        #endif
        .safeAreaInset(edge: .top, spacing: 0) {
            FocusNote(kind: .mailboxes, stands: true)
        }
        #if os(iOS)
        .safeAreaInset(edge: .top, spacing: 0) {
            if store.tellsMailboxesApart && !selecting { MailboxFilter() }
        }
        // A bar and not an inset: the title, the buttons beside it and the categories lie on one ground.
        .topBar(spacing: 0) {
            if showsKinds && !selecting && !store.tellsMailboxesApart { CategoryChips() }
        }
        .modifier(HeaderGround(own: showsKinds, blurred: headerBlurred))
        // Choosing letters on the Mail tab swaps the tab bar for the actions, as in a folder.
        // The Mail tab keeps its tab bar, so its filter and new-letter buttons sit just above it
        // (a toolbar's bottom bar does not show there); while choosing, the actions take over.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Faded, not taken away: with the inset gone the list was cut off above
            // the buttons until the tab bar had left.
            if isMailTab {
                ComposeCorner(withFilter: true)
                    .opacity(selecting ? 0 : 1)
                    .allowsHitTesting(!selecting)
                    .accessibilityHidden(selecting)
            }
        }
        .modifier(TabBarAway(on: folderStyle || (isMailTab && actionsShown)))
        .alert("О категориях", isPresented: $aboutCategories) {
            Button("Понятно", role: .cancel) {}
        } message: {
            Text("Письма делятся по типам: люди, покупки, сообщения, рассылки. Выберите категорию значком под заголовком; нажмите на неё ещё раз, чтобы вернуться ко всей почте.")
        }
        .confirmationDialog("Удалить письма: \(pickedMessages.count)?", isPresented: $confirmingBatchDelete, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) {
                let all = pickedMessages
                endSelecting()
                Task { await store.undoGroup(String(localized: "Удаление")) { await store.deleteAll(all) } }
            }
        }
        #endif
        #if os(macOS)
        .topBar(spacing: 0) {
            VStack(spacing: 0) {
                macHeader(rows.count)
                if showsKinds { CategoryChips() }
            }
        }
        .modifier(HeaderGround(own: showsKinds, blurred: headerBlurred))
        #endif
        .overlay {
            if rows.isEmpty { NothingListed() }
        }
        #if os(iOS)
        .onAppear { SpareLetterView.prepare() }
        // A wide iPad has the letter in the column beside the list: shown from here as well, closing it
        // took the buttons under the list away.
        .navigationDestination(item: Binding(
            get: { ownsDetail && !tabsOnTop ? store.selectedMessage : nil },
            set: { store.selectedMessage = $0 })
        ) { message in
            MessageDetail(message: message).grown(Grow.letter(message))
        }
        #endif
    }

    #if os(macOS)
    /// The folder's name big, and under it the mailbox and the count; another folder swaps them
    /// with a short slide and fade, and the count rolls.
    private func macHeader(_ count: Int) -> some View {
        let parts = title.components(separatedBy: " — ")
        return ListStatus(count: count) { status in
            MacListHeader(name: parts.first ?? title, account: parts.count > 1 ? parts[1] : "", subtitle: status) {
                // Here and not in the toolbar, where they came to stand on the lines between the columns.
                MacHeaderButtons {
                    MailboxChooser()
                    sortMenu
                    Button { Task { await store.refreshRequested() } } label: { Label("Обновить", systemImage: "arrow.clockwise") }
                        .disabled(store.isSyncing)
                        .help("Обновить")
                }
            }
        }
    }
    #endif

    // MARK: Toolbars

    private var sortMenu: some View {
        Menu {
            Picker("Сортировка", selection: Binding(
                get: { store.sort }, set: { store.sort = $0 })
            ) {
                ForEach(MessageSort.allCases, id: \.storageName) { option in
                    Label(option.title, systemImage: option.symbol).tag(option)
                }
            }
            Picker("Фильтр", selection: Binding(get: { store.rowFilter }, set: { store.rowFilter = $0 })) {
                ForEach(RowFilter.allCases) { f in Label(f.title, systemImage: f.symbol).tag(f) }
            }
            Divider()
            Toggle(isOn: Binding(get: { store.isThreaded }, set: { store.isThreaded = $0 })) {
                Label("Переписками", systemImage: "bubble.left.and.bubble.right")
            }
        } label: {
            Label("Сортировка", systemImage: "arrow.up.arrow.down")
        }
    }

    #if os(iOS)
    @ToolbarContentBuilder
    private var standardToolbar: some ToolbarContent {
        ToolbarItem { MailboxChooser() }
        ToolbarItem { sortMenu }
        // The Mail tab has the round plus at the bottom instead.
        if !isMailTab {
            ToolbarItem {
                Button { store.compose() } label: {
                    Label("Новое письмо", systemImage: "square.and.pencil")
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var folderToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button(selecting ? "Готово" : "Выбрать") {
                Haptics.play(.selection)
                if selecting { endSelecting() } else { startSelecting() }
            }
        }
        // Two buttons, as in Apple Mail: "Выбрать" and the round menu apart.
        BarSpace(.fixed, placement: .topBarTrailing)
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                // Only what Apple Mail's own menu has: the two view options and the note on categories.
                Section("Параметры вида") {
                    Toggle(isOn: $showCategories) { Label("Показывать категории", systemImage: "rectangle.split.3x1") }
                    if showCategories {
                        Toggle(isOn: $categoriesOnPanel) { Label("Категории в стиле Liquid Glass", systemImage: "capsule") }
                        Toggle(isOn: $headerBlurred) { Label("Размытый фон шапки", systemImage: "square.tophalf.filled") }
                    }
                    Toggle(isOn: $photosOn) { Label("Показывать фото контактов", systemImage: "person.crop.circle") }
                }
                Section {
                    Button { aboutCategories = true } label: { Label("О категориях", systemImage: "info.circle") }
                }
            } label: {
                Label("Ещё", systemImage: "ellipsis")
            }
        }
        if actionsShown {
            ToolbarItemGroup(placement: .bottomBar) {
                Button { batchRead() } label: { Label("Прочитано", systemImage: "envelope.open") }
                    .disabled(picked.isEmpty)
                if !Newer.system { Spacer() }
                Button { batchFlag() } label: { Label("Флажок", systemImage: "flag") }
                    .disabled(picked.isEmpty)
                if !Newer.system { Spacer() }
                Menu {
                    ForEach(store.moveTargets(for: pickedMessages)) { target in
                        Button(target.title) { batchMove(to: target) }
                    }
                    if store.accounts.count > 1 {
                        Divider()
                        Button("В другой ящик…", systemImage: "arrow.left.arrow.right") {
                            let all = pickedMessages
                            endSelecting()
                            store.transferring = TransferRequest(messages: all)
                        }
                    }
                } label: { Label("Переместить", systemImage: "folder") }
                    .disabled(picked.isEmpty)
                if !Newer.system { Spacer() }
                Button(role: .destructive) { confirmingBatchDelete = true } label: { Label("Удалить", systemImage: "trash") }
                    .disabled(picked.isEmpty)
            }
        } else if !isMailTab {
            ToolbarItem(placement: .bottomBar) {
                Menu {
                    Picker("Сортировка", selection: Binding(get: { store.sort }, set: { store.sort = $0 })) {
                        ForEach(MessageSort.allCases, id: \.storageName) { option in
                            Label(option.title, systemImage: option.symbol).tag(option)
                        }
                    }
                    Picker("Фильтр", selection: Binding(get: { store.rowFilter }, set: { store.rowFilter = $0 })) {
                        ForEach(RowFilter.allCases) { f in Label(f.title, systemImage: f.symbol).tag(f) }
                    }
                    Divider()
                    Toggle(isOn: Binding(get: { store.isThreaded }, set: { store.isThreaded = $0 })) {
                        Label("Переписками", systemImage: "bubble.left.and.bubble.right")
                    }
                } label: {
                    Label("Сортировка", systemImage: store.rowFilter == .all
                          ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                }
            }
            // A gap on each side: the sort button, the search field and the
            // new-message button are three separate pieces, as in Apple Mail.
            // On the iPad the field stands over the list, and the two buttons at the ends.
            if tabsOnTop {
                BarSpace(.flexible, placement: .bottomBar)
            } else {
                BarSpace(.fixed, placement: .bottomBar)
                BottomSearch()
                BarSpace(.fixed, placement: .bottomBar)
            }
            ToolbarItem(placement: .bottomBar) {
                Button { Grow.touch("compose.\(isMailTab)"); store.compose() } label: { Label("Новое письмо", systemImage: "square.and.pencil") }
            }
            .growsButton("compose.\(isMailTab)", growWindow)
        }
    }


    // MARK: Select

    private var pickedMessages: [MessageHeader] { picked.values.flatMap { $0 } }

    private func key(_ m: MessageHeader) -> String { "\(m.accountId)|\(m.mailbox)|\(m.uid)" }

    private func toggle(_ id: String, _ messages: [MessageHeader]) {
        Haptics.play(.selection)
        if picked[id] == nil { picked[id] = messages } else { picked[id] = nil }
    }

    private func isPicked(_ id: String) -> Bool { picked[id] != nil }

    private func startSelecting() {
        actionsShown = true
        Motion.run(Motion.snappy) { selecting = true }
    }

    private func endSelecting() {
        actionsShown = false
        Motion.run(Motion.snappy) {
            selecting = false
            picked = [:]
        }
    }

    private func batchRead() {
        let all = pickedMessages
        let makeRead = all.contains { !$0.seen }
        endSelecting()
        Task {
            await store.undoGroup(makeRead ? String(localized: "Отметка «Прочитано»") : String(localized: "Отметка «Непрочитано»")) {
                for m in all {
                    if makeRead { if !m.seen { await store.toggleUnread(m) } } else if m.seen { await store.toggleUnread(m) }
                }
            }
        }
    }

    private func batchFlag() {
        let all = pickedMessages
        let set = all.contains { !$0.flagged }
        endSelecting()
        Task { await store.undoGroup(set ? String(localized: "Флажок") : String(localized: "Снятие флажка")) { for m in all where m.flagged != set { await store.toggleFlag(m) } } }
    }

    private func batchMove(to target: MailStore.MoveTarget) {
        let all = pickedMessages
        endSelecting()
        Task { await store.move(all, to: target) }
    }

    /// The round tick in front of a row while choosing.
    @ViewBuilder
    private func pickMark(_ id: String) -> some View {
        if selecting {
            Image(systemName: isPicked(id) ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(isPicked(id) ? Color.accentColor : Color.secondary)
                .padding(.trailing, 6)
                .transition(.opacity.combined(with: .scale))
        }
    }
    #endif

    /// A row, with a round tick in front of it while messages are being chosen.
    @ViewBuilder
    private func rowWithMark<Row: View>(key: String, opens letter: MessageHeader?, @ViewBuilder _ row: () -> Row) -> some View {
        #if os(iOS)
        HStack(spacing: 0) {
            pickMark(key)
            row()
        }
        .grows(letter.map(Grow.letter) ?? "open|" + key)
        .environment(\.choosingRows, selecting)
        .animation(Motion.snappy, value: selecting)
        #else
        row()
        #endif
    }

    @ViewBuilder
    private func rowView(_ row: MessageRowItem) -> some View {
        Group {
        switch row {
        case .message(let message): messageRow(message)
        case .child(let message, _, let place): childRow(message, place)
        case .thread(let thread): threadRow(thread)
        }
        }
        #if os(iOS)
        // The system's own space above and below a row, on top of the row's, left a
        // wide white band on both sides of every separator.
        .rowInsets(vertical: row.isChild ? 0 : MailRowMetrics.vertical)
        #endif
    }

    private func messageRow(_ message: MessageHeader) -> some View {
        letterRow(message) { MessageRow(message: message) }
    }

    /// A letter of an opened conversation: smaller, and hung on the line that comes down from the conversation's picture.
    private func childRow(_ message: MessageHeader, _ place: MessageRowItem.ChildPlace) -> some View {
        letterRow(message) { ThreadLetterRow(message: message, compact: collapseRead && message.seen, place: place,
                                             unfolds: !Motion.reduces && Date.now.timeIntervalSince(store.unfoldedAt) < 0.35) }
            .listRowSeparator(.hidden, edges: place.last ? .top : .all)
    }

    private func letterRow<Row: View>(_ message: MessageHeader, @ViewBuilder _ row: () -> Row) -> some View {
        rowWithMark(key: "\(message.accountId)|\(message.mailbox)|\(message.uid)", opens: message, row)
            .tag(message)
            .swipeActions(edge: .leading) {
                swipeButton(SwipeAction(swipeLeading1), for: message)
                swipeButton(SwipeAction(swipeLeading2), for: message)
                swipeButton(SwipeAction(swipeLeading3), for: message)
            }
            .swipeActions(edge: .trailing) {
                settleSwipe([message])
                swipeButton(SwipeAction(swipeTrailing1), for: message)
                swipeButton(SwipeAction(swipeTrailing2), for: message)
                swipeButton(SwipeAction(swipeTrailing3), for: message)
            }
            .contextMenu { WhenOpened { rowMenu(message) } }
    }

    /// Among the letters that wait for an answer, the first swipe says that one does not.
    @ViewBuilder
    private func settleSwipe(_ letters: [MessageHeader]) -> some View {
        if store.scope == .needsAnswer {
            Button {
                Haptics.play(.success)
                store.settle(letters)
            } label: { Label("Ответ не нужен", systemImage: "checkmark") }
            .tint(.green)
        }
    }

    /// A conversation of two or more. Tapping the count opens it up; tapping
    /// the row itself opens its newest message, which is what people mean.
    @ViewBuilder
    private func threadRow(_ thread: MessageThread) -> some View {
        rowWithMark(key: thread.rowKey, opens: store.isExpanded(thread) ? nil : thread.messages.first) {
            ThreadRow(thread: thread, isExpanded: store.isExpanded(thread)) {
                store.toggleExpanded(thread)
            }
        }
        .tag(thread.messages.first ?? MessageHeader.placeholder)
        .listRowSeparator(store.isExpanded(thread) ? .hidden : .automatic, edges: .bottom)
        .swipeActions(edge: .leading) {
            swipeButton(SwipeAction(swipeLeading1), for: thread)
            swipeButton(SwipeAction(swipeLeading2), for: thread)
            swipeButton(SwipeAction(swipeLeading3), for: thread)
        }
        .swipeActions(edge: .trailing) {
            settleSwipe(thread.messages)
            swipeButton(SwipeAction(swipeTrailing1), for: thread)
            swipeButton(SwipeAction(swipeTrailing2), for: thread)
            swipeButton(SwipeAction(swipeTrailing3), for: thread)
        }
        .contextMenu { WhenOpened { threadMenu(thread) } }
    }

    @ViewBuilder
    private func threadMenu(_ thread: MessageThread) -> some View {
        if let newest = thread.messages.first { Section { GistMenuButton(message: newest) } }
        Button(store.isExpanded(thread) ? "Свернуть" : "Развернуть переписку") {
            store.toggleExpanded(thread)
        }
        Button(thread.unread > 0 ? "Отметить прочитанным" : "Отметить непрочитанным") {
            Task { await store.markThreadRead(thread, seen: thread.unread > 0) }
        }
        Button(MutedThreads.contains(thread.id) ? "Включить звук переписки" : "Заглушить переписку") {
            store.toggleMute(thread)
        }
        SnoozeMenu(thread.messages)
        if let newest = thread.messages.first { LetterReminderButton(letter: newest); LetterNoteButton(letter: newest) }
        if let mine = thread.messages.first(where: { store.awaitedLetter($0) != nil }) ?? thread.messages.first { AnswerWaitMenu(letter: mine) }
        NoAnswerButton(letters: thread.messages)
        Divider()
        if store.has(.archive, for: thread.messages.first) {
            Button("В архив") { Task { await store.archiveThread(thread) } }
        }
        Button("Удалить переписку", role: .destructive) {
            store.requestDelete(thread)
        }
    }

    @ViewBuilder
    private func rowMenu(_ message: MessageHeader) -> some View {
        // First and apart: in the middle of the menu nobody found it.
        Section { GistMenuButton(message: message) }
        Button(message.seen ? "Отметить непрочитанным" : "Отметить прочитанным") {
            Task { await store.toggleUnread(message) }
        }
        Button(message.flagged ? "Снять флажок" : "Поставить флажок") {
            Task { await store.toggleFlag(message) }
        }
        Divider()
        Button("Ответить") { Task { await store.compose(.reply, to: message) } }
        Button("Ответить всем") { Task { await store.compose(.replyAll, to: message) } }
        Button("Переслать") { Task { await store.compose(.forward, to: message) } }
        Divider()
        Menu("Переместить в…") {
            ForEach(store.moveTargets(for: [message])) { target in
                Button(target.title) { Task { await store.move([message], to: target) } }
            }
            if store.accounts.count > 1 {
                Divider()
                Button("В другой ящик…", systemImage: "arrow.left.arrow.right") {
                    store.transferring = TransferRequest(messages: [message])
                }
            }
        }
        if store.has(.archive, for: message) {
            Button("В архив") { Task { await store.archive(message) } }
        }
        SnoozeMenu([message])
        LetterReminderButton(letter: message)
        LetterNoteButton(letter: message)
        AnswerWaitMenu(letter: message)
        NoAnswerButton(letters: [message])
        VIPButton(address: message.fromAddr)
        if Blocklist.contains(message.fromAddr) {
            Button("Разблокировать отправителя") { store.unblock(message.fromAddr) }
        } else {
            Button("Заблокировать отправителя", role: .destructive) { Task { await store.blockSender(of: message) } }
        }
        Button("Удалить", role: .destructive) { store.requestDelete(message) }
    }

    private var title: String {
        if let titleOverride { return titleOverride }
        return store.listTitle
    }

    #if os(macOS)
    /// One letter opens in the reading pane; Command- or Shift-click chooses several, and the pane
    /// then offers what can be done with all of them.
    private var macSelectionBinding: Binding<Set<MessageHeader>> {
        Binding(
            get: {
                if store.macSelection.count > 1 { return Set(store.macSelection) }
                return store.selectedMessage.map { [$0] } ?? []
            },
            set: { new in
                if new.count > 1 {
                    // In the order of the list, not of the set.
                    let order = rows.flatMap { row -> [MessageHeader] in
                        switch row {
                        case .message(let m), .child(let m, _, _): return [m]
                        case .thread(let t): return [t.messages.first].compactMap { $0 }
                        }
                    }
                    store.macSelection = order.filter { new.contains($0) }
                    store.selectedMessage = nil
                } else {
                    store.macSelection = []
                    store.selectedMessage = new.first
                }
            }
        )
    }
    #endif

    private var selection: Binding<MessageHeader?> {
        Binding(
            get: {
                #if os(iOS)
                if selecting { return nil }   // every tap must arrive, even on a row tapped before
                #endif
                return store.selectedMessage
            },
            set: { new in
                #if os(iOS)
                if selecting {
                    if let new {
                        if let t = store.listedThread(headedBy: new) {
                            toggle(t.rowKey, store.movable(t))
                        } else {
                            toggle(key(new), [new])
                        }
                    }
                    return
                }
                #endif
                store.selectedMessage = new
            }
        )
    }

}

/// The row Apple Mail taught everyone to read: unread dot, sender, date on the
/// right, subject, two lines of preview.
/// How far a list row is pulled into the list's leading inset.
enum MailRowMetrics {
    #if os(iOS)
    static let pullIn: CGFloat = 10
    /// Above and below a row, besides the row's own 4.
    static let vertical: CGFloat = 6
    #else
    static let pullIn: CGFloat = 0
    #endif
}

struct MessageRow: View {
    @Environment(\.rowFacts) private var facts
    @Environment(MailStore.self) private var store
    let message: MessageHeader
    @AppStorage("showContactPhotos") private var showContactPhotos = true
    @AppStorage("showToCcLabels") private var showToCcLabels = false

    var body: some View {
        let _ = facts
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(message.seen ? .clear : Color.accentColor)
                .frame(width: 8, height: 8)
                .padding(.top, 6)

            if showContactPhotos {
                AvatarCluster(people: written ?? AvatarCluster.people(for: message, myAddress: myAddress), size: 44)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    if VIP.contains(message.fromAddr) {
                        Image(systemName: "star.fill").foregroundStyle(.yellow).font(.caption).accessibilityLabel("VIP")
                    }
                    Text(sender)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if let until = Snoozed.until(message) {
                        Label(until.formatted(.dateTime.day().month(.abbreviated).hour().minute()), systemImage: "clock")
                            .labelStyle(.titleAndIcon)
                            .foregroundStyle(.blue).font(.caption).lineLimit(1)
                    }
                    if Blocklist.contains(message.fromAddr) {
                        Image(systemName: "hand.raised.fill").foregroundStyle(.red).font(.caption)
                    }
                    if message.flagged {
                        Image(systemName: "flag.fill")
                            .foregroundStyle(.orange)
                            .font(.caption)
                    }
                    Text(MailFormat.listDate(Snoozed.listed(message)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    if showToCcLabels, let label = recipientLabel {
                        Text(label)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                    Text(message.subject.isEmpty ? "(без темы)" : message.subject)
                        .lineLimit(1)
                    if store.awaitedLetter(message) != nil {
                        AwaitedMark(letters: [message])
                    } else if store.needsFollowUp(message) {
                        Label("Без ответа", systemImage: "arrowshape.turn.up.left.circle")
                            .labelStyle(.titleAndIcon)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                }
                if store.tellsMailboxesApart, store.onlyAccount == nil,
                   let account = store.accounts.first(where: { $0.id == message.accountId }) {
                    HStack(spacing: 4) {
                        Image(systemName: "tray")
                        Text(store.name(of: account))
                    }
                        .font(.caption)
                        .foregroundStyle(.tint)
                        .lineLimit(1)
                }
                RowPreview(message: message, text: message.preview, attachment: message.hasAttachments)
            }
        }
        .padding(.vertical, 4)
        // The list's own leading inset left the unread dot and the contact's
        // picture far from the edge; pull the row into it.
        .padding(.leading, -MailRowMetrics.pullIn)
    }

    /// The people it was written to, in Sent and Drafts.
    private var written: [AvatarCluster.Person]? {
        store.recipients([message]).flatMap { $0.isEmpty ? nil : $0 }
    }

    private var sender: String {
        store.recipientsTitle([message]) ?? (message.fromName.isEmpty ? message.fromAddr : message.fromName)
    }

    private var myAddress: String {
        store.accounts.first { $0.id == message.accountId }?.email ?? ""
    }

    /// "To" or "Cc" — whether the message was written to the person or only copied to them.
    private var recipientLabel: String? {
        let me = myAddress.lowercased()
        guard !me.isEmpty else { return nil }
        func has(_ csv: String) -> Bool { csv.lowercased().split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == me } }
        if has(message.toAddrs) { return String(localized: "Вам") }
        if has(message.ccAddrs) { return String(localized: "Копия") }
        return nil
    }
}


/// A conversation collapsed into one line: who is in it, how many messages,
/// and the newest one's subject and preview.
struct ThreadRow: View {
    @Environment(\.rowFacts) private var facts
    @Environment(MailStore.self) private var store
    @AppStorage("showContactPhotos") private var showContactPhotos = true
    let thread: MessageThread
    let isExpanded: Bool
    let toggle: () -> Void

    var body: some View {
        let _ = facts
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(thread.unread > 0 ? Color.accentColor : .clear)
                .frame(width: 8, height: 8)
                .padding(.top, 6)

            if showContactPhotos, let newest = thread.messages.first {
                AvatarCluster(people: written ?? AvatarCluster.people(for: thread, myAddress: store.accounts.first { $0.id == newest.accountId }?.email ?? ""), size: 44)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(participants)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if MutedThreads.contains(thread.id) {
                        Image(systemName: "bell.slash.fill").foregroundStyle(.secondary).font(.caption)
                    }
                    if thread.flagged {
                        Image(systemName: "flag.fill")
                            .foregroundStyle(.orange)
                            .font(.caption)
                    }
                    Text(MailFormat.listDate(thread.dateUnix))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(thread.subject.isEmpty ? "(без темы)" : thread.subject)
                    .lineLimit(1)
                if store.tellsMailboxesApart, store.onlyAccount == nil,
                   let account = store.accounts.first(where: { $0.id == thread.messages.first?.accountId }) {
                    HStack(spacing: 4) {
                        Image(systemName: "tray")
                        Text(store.name(of: account))
                    }
                    .font(.caption)
                    .foregroundStyle(.tint)
                    .lineLimit(1)
                }
                // Opened up as well: without it the row got lower, and the Mac's list kept its old height as an
                // empty band over the letters.
                RowPreview(message: thread.messages.first, text: thread.preview, attachment: thread.hasAttachments)
            }

            // The count is the disclosure control: a chevron next to it would
            // be two things saying the same thing.
            Button(action: toggle) {
                HStack(spacing: 2) {
                    Text("\(thread.count)")
                        .font(.caption.monospacedDigit())
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .foregroundStyle(isExpanded ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                .background(isExpanded ? AnyShapeStyle(Color.accentColor.opacity(0.16)) : AnyShapeStyle(.quaternary), in: Capsule())
                .contentShape(Capsule())
                .animation(Motion.spring, value: isExpanded)
            }
            .accessibilityIdentifier("thread.unfold")
            .buttonStyle(.plain)
            .padding(.top, 2)
        }
        .padding(.vertical, 4)
        // The list's own leading inset left the unread dot and the contact's
        // picture far from the edge; pull the row into it.
        .padding(.leading, -MailRowMetrics.pullIn)
    }

    /// "Иван, Катя" — and just the first names when there are more than two,
    /// because the row is one line wide.
    private var written: [AvatarCluster.Person]? {
        store.recipients(thread.messages).flatMap { $0.isEmpty ? nil : $0 }
    }

    private var participants: String {
        if let to = store.recipientsTitle(thread.messages) { return to }
        let names = thread.participants
        guard names.count > 2 else { return names.joined(separator: ", ") }
        return "\(names.first ?? "")… \(names.last ?? "") (\(names.count))"
    }
}

/// One letter of an opened conversation. Its words stand under the conversation's own, its small picture on a line that
/// joins the letters, so that they are seen to belong together; the subject, which is the conversation's, is not said again.
struct ThreadLetterRow: View {
    @Environment(\.rowFacts) private var facts
    let message: MessageHeader
    /// "Collapse Read Messages": one that is read is a single line.
    let compact: Bool
    let place: MessageRowItem.ChildPlace
    @AppStorage("showContactPhotos") private var showContactPhotos = true
    /// Whether it has come out from under the conversation. Decided before it is first drawn: a row shown and
    /// then hidden to be moved would flash.
    @State private var out: Bool

    private static let face: CGFloat = 28
    #if os(macOS)
    /// What the Mac's list leaves between two rows: the line goes on through it.
    private static let between: CGFloat = 5
    #else
    private static let between: CGFloat = 0
    #endif

    init(message: MessageHeader, compact: Bool, place: MessageRowItem.ChildPlace, unfolds: Bool) {
        self.message = message
        self.compact = compact
        self.place = place
        _out = State(initialValue: !unfolds)
    }

    var body: some View {
        let _ = facts
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(message.seen ? .clear : Color.accentColor)
                .frame(width: 8, height: 8)
                .padding(.top, 10)
            if showContactPhotos {
                AvatarCluster(people: [AvatarCluster.Person(address: message.fromAddr, name: message.fromName)], size: Self.face)
                    .scaleEffect(out ? 1 : 0.6)
                    .frame(width: 44)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(message.fromName.isEmpty ? message.fromAddr : message.fromName)
                        .font(.subheadline.weight(message.seen ? .medium : .semibold))
                        .lineLimit(1)
                        .layoutPriority(1)
                    if compact { words }
                    Spacer(minLength: 4)
                    if message.hasAttachments { Image(systemName: "paperclip").font(.caption2).foregroundStyle(.secondary) }
                    if message.flagged { Image(systemName: "flag.fill").foregroundStyle(.orange).font(.caption2) }
                    Text(MailFormat.listDate(Snoozed.listed(message))).font(.caption).foregroundStyle(.secondary).fixedSize()
                }
                .frame(minHeight: Self.face)
                if !compact { words.padding(.top, -5) }
            }
        }
        .opacity(out ? 1 : 0)
        .offset(y: out ? 0 : -14)
        .padding(.top, 4)
        .padding(.bottom, place.last ? 12 : 4)
        .background(alignment: .topLeading) { if showContactPhotos { line } }
        .padding(.leading, -MailRowMetrics.pullIn)
        .onAppear {
            guard !out else { return }
            withAnimation(.spring(duration: 0.42, bounce: 0.18).delay(0.035 * Double(min(place.index, 8)))) { out = true }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var words: some View {
        let text = PreviewText.clean(message.preview)
        if !text.isEmpty { Text(text).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
    }

    /// From one picture to the next; it ends at the last one.
    private var line: some View {
        GeometryReader { g in
            let from = place.index == 0 ? 4 + Self.face / 2 : -Self.between, to = place.last ? 4 : g.size.height + Self.between
            Rectangle().fill(Color.secondary.opacity(0.28))
                .frame(width: 2, height: max(0, to - from))
                .offset(x: 8 + 8 + 22 - 1, y: from)
                .scaleEffect(y: out ? 1 : 0, anchor: .top)
        }
        .accessibilityHidden(true)
    }
}

extension MessageThread {
    /// Two mailboxes can hold the same conversation: its row is one in each.
    var rowKey: String { "\(messages.first?.accountId ?? "")|\(id)" }

    /// The conversation with only those of its letters that pass; nil when none does.
    func only(_ passes: (MessageHeader) -> Bool) -> MessageThread? {
        let kept = messages.filter(passes)
        guard let newest = kept.first else { return nil }
        if kept.count == messages.count { return self }
        var t = self
        t.messages = kept
        t.count = UInt32(kept.count)
        t.unread = UInt32(kept.count { !$0.seen })
        t.flagged = kept.contains(where: \.flagged)
        t.hasAttachments = kept.contains(where: \.hasAttachments)
        t.dateUnix = newest.dateUnix
        t.preview = newest.preview
        return t
    }
}

extension MessageHeader {
    /// Which letter it is, among those of every mailbox.
    var key: String { "\(accountId)|\(mailbox)|\(uid)" }

    /// The same letter, whatever has become of its marks meanwhile.
    func isSame(as other: MessageHeader) -> Bool {
        uid == other.uid && mailbox == other.mailbox && accountId == other.accountId
    }

    /// A thread always has a message; this exists only so `tag` has something
    /// non-optional to bind to in the impossible case that it does not.
    static let placeholder = MessageHeader(
        accountId: "", mailbox: "", uid: 0, subject: "", fromName: "", fromAddr: "",
        toAddrs: "", ccAddrs: "", replyTo: "", messageId: "", inReplyTo: "", references: "",
        dateUnix: 0, seen: true, flagged: false, hasAttachments: false, preview: "", size: 0)
}


/// What stands under the subject in the list: the model's line about the letter when there is one,
/// else the letter's first words. A conversation shows its newest letter's.
struct RowPreview: View {
    @Environment(\.rowFacts) private var facts
    @Environment(MailStore.self) private var store
    @AppStorage("previewLines") private var previewLines = "2"
    @AppStorage("summarizePreviews") private var summarizePreviews = false
    @Environment(\.choosingRows) private var choosing
    let message: MessageHeader?
    let text: String
    let attachment: Bool

    var body: some View {
        let _ = facts
        let lines = Int(previewLines) ?? 2
        let making = message.map { PreviewSummaries.shared.isMaking($0) } ?? false
        let gist = message.flatMap { PreviewSummaries.shared.line(for: $0, store: store, all: summarizePreviews && lines > 0) }
        // A line the person asked for is shown even in a list without previews.
        if lines > 0 || making || gist != nil {
            HStack(spacing: 4) {
                if attachment { Image(systemName: "paperclip").font(.caption2) }
                if making {
                    Label("Модель работает…", systemImage: Intelligence.symbol).labelStyle(SummaryLabelStyle())
                        .symbolEffect(.breathe, isActive: !Motion.reduces)
                } else if let gist {
                    Label(gist, systemImage: Intelligence.symbol).labelStyle(SummaryLabelStyle())
                } else {
                    Text(PreviewText.clean(text))
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(max(lines, 1))
            // The row gets narrower while choosing: the lines, broken anew, fade in whole.
            // As one text the words flew from line to line.
            .id(choosing)
            .transition(.opacity)
        }
    }
}

extension EnvironmentValues {
    /// Rows have a tick in front of them.
    @Entry var choosingRows = false
}

/// "Summarise" for this one letter, in the menu of its row.
struct GistMenuButton: View {
    @Environment(MailStore.self) private var store
    @AppStorage("summarizePreviews") private var summarizePreviews = false
    let message: MessageHeader

    var body: some View {
        if AIAssistant.isReady {
            let has = PreviewSummaries.shared.line(for: message, store: store, all: summarizePreviews) != nil
            Button(has ? "Переделать краткое содержание" : "Краткое содержание", systemImage: Intelligence.symbol) {
                PreviewSummaries.shared.make(for: message, store: store)
            }
        }
    }
}

/// The sparkle in front of a summary, so it is not mistaken for the letter's own words.
struct SummaryLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            configuration.icon.font(.caption2).foregroundStyle(Intelligence.gradient(angle: .degrees(30)))
            configuration.title
        }
    }
}


#if os(iOS)
/// The list's title: in a folder opened from Mailboxes, the system's own
/// (beside the back button, with a line of status under it); elsewhere the big
/// one on the toolbar line.
struct ListTitle: ViewModifier {
    @Environment(MailStore.self) private var store
    let folderStyle: Bool
    let title: String
    /// The line under it; the list of letters says how many there are instead.
    var subtitle: String?
    var count = 0

    func body(content: Content) -> some View {
        if folderStyle {
            // Beside the back button, left-aligned, with a line of status under it —
            // drawn on the toolbar like the other screens' titles, so it cannot
            // leave a blank band above the list.
            content
                .navigationTitle("")
                .navigationBarTitleDisplayMode(.inline)
                // No panel behind the top bar: the buttons and filters sit on the
                // same background as the letters, which fade out under them.
                .toolbarBackground(.hidden, for: .navigationBar)
                .softTopEdge()
                .toolbar {
                    BareLeading {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(title)
                                .font(.headline)
                                .lineLimit(1)
                            Text(subtitle ?? store.listStatus(count))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .fixedSize()
                    }
                }
        } else {
            content.toolbarTitle(title)
        }
    }
}
#endif

extension View {
    /// "All mail / This mailbox / This folder" under the search field.
    func mailSearchScopes(_ store: MailStore) -> some View {
        searchScopes(Binding(get: { store.searchScope }, set: { store.searchScope = $0 })) {
            Text("Вся почта").tag(SearchScope.everything)
            Text("Этот ящик").tag(SearchScope.account)
            Text("Эта папка").tag(SearchScope.folder)
        }
    }
}

/// The preview without the zero-width padding newsletters hide in it (letters
/// stored before the core cleaned it still carry it).
enum PreviewText {
    static func clean(_ text: String) -> String {
        let kept = text.unicodeScalars.filter { s in
            switch s.value {
            case 0x00AD, 0x034F, 0x061C, 0x180E, 0x200B...0x200F, 0x2028...0x202E, 0x2060...0x2064, 0xFEFF, 0xFE00...0xFE0F: false
            default: true
            }
        }
        return String(String.UnicodeScalarView(kept)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

#if os(iOS)
/// The sort and filter button at the bottom left of a list. Round while nothing is
/// filtered; with a filter on it grows into "Отфильтровано: Непрочитанные", the icon blue,
/// as in Apple Mail.
struct FilterMenu: View {
    @Environment(MailStore.self) private var store
    let glass: Bool

    /// "Filtered by", without the colon the translations carry.
    private static var caption: String {
        String(localized: "Отфильтровано:").trimmingCharacters(in: CharacterSet(charactersIn: ": \u{FF1A}"))
    }

    var body: some View {
        let on = store.rowFilter != .all
        let label = Menu {
            Picker("Сортировка", selection: Binding(get: { store.sort }, set: { store.sort = $0 })) {
                ForEach(MessageSort.allCases, id: \.storageName) { option in
                    Label(option.title, systemImage: option.symbol).tag(option)
                }
            }
            Picker("Фильтр", selection: Binding(get: { store.rowFilter }, set: { store.rowFilter = $0 })) {
                ForEach(RowFilter.allCases) { f in Label(f.title, systemImage: f.symbol).tag(f) }
            }
            Divider()
            Toggle(isOn: Binding(get: { store.isThreaded }, set: { store.isThreaded = $0 })) {
                Label("Переписками", systemImage: "bubble.left.and.bubble.right")
            }
        } label: {
            // Apple Mail: with a filter on, the button is a capsule with a smaller blue circle
            // set inside it and, beside that, "Filtered by" over the filter's name in blue.
            HStack(spacing: 10) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.title3)
                    .foregroundStyle(on ? Color.white : Color.primary)
                    .frame(width: on ? 42 : 50, height: on ? 42 : 50)
                    .background(on ? Color.accentColor : Color.clear, in: Circle())
                if on {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(Self.caption).font(.footnote).foregroundStyle(.primary)
                        HStack(spacing: 3) {
                            Text(store.rowFilter.title)
                            Image(systemName: "chevron.down").font(.caption2.bold())
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    }
                    .padding(.trailing, 14)
                }
            }
            .padding(on ? 4 : 0)
            .frame(height: 50)
        }
        .accessibilityLabel("Фильтр")
        .animation(Motion.smooth, value: store.rowFilter)
        if glass {
            label.frosted(.regular.interactive(), in: .capsule)
        } else {
            label
        }
    }
}

/// The round button of the Calendar's bottom bar, for the Mail and Mailboxes tabs,
/// with the compose icon (a pencil in a square) instead of the plus: same glass circle, same size, same distance from the edge and the tab bar.
/// It opens a new letter.
struct ComposeCorner: View {
    @Environment(MailStore.self) private var store
    @State private var width: CGFloat = 390
    /// The Mail tab: the filter button at the left, like the bottom bar of a folder.
    var withFilter = false

    var body: some View {
        HStack {
            if withFilter { FilterMenu(glass: true) }
            Spacer()
            Button {
                Haptics.play(.selection)
                Grow.touch("compose.corner.\(withFilter)")
                store.compose()
            } label: {
                // Scaled into a fixed square and centred in the circle: the
                // symbol's own line metrics (ascender, descender) take no part.
                ZStack {
                    Image(systemName: "square.and.pencil")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 22, height: 22)
                        // The pencil pulls the mass to the lower left; measured on a
                        // screenshot, the symbol sat 1 pt left of and 1 pt below the centre.
                        .offset(x: 1.5, y: -1.5)
                }
                .frame(width: 50, height: 50)
            }
            .frosted(.regular.interactive(), in: .circle)
            .accessibilityLabel("Новое письмо")
            .grows("compose.corner.\(withFilter)", corner: 25, inWindow: true)
        }
        .font(.title3)
        .foregroundStyle(.primary)
        .buttonStyle(.plain)
        // The right edge lines up with the tab bar's, as in the Calendar.
        .padding(.horizontal, width * 0.048)
        .padding(.top, 6)
        .padding(.bottom, 14)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}
#endif

#if os(macOS)
/// The name of what a column lists, big, and under it the mailbox and the count.
struct MacListHeader<Buttons: View>: View {
    let name: String
    var account = ""
    let subtitle: String
    @ViewBuilder let buttons: () -> Buttons

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            words
            buttons()
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(name)
                .font(.system(size: 22, weight: .bold))
                .lineLimit(1)
                .id(name)
                .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 8)),
                                        removal: .opacity.combined(with: .offset(y: -8))))
            HStack(spacing: 4) {
                if !account.isEmpty {
                    Text(account).lineLimit(1).truncationMode(.middle)
                    Text("·")
                }
                Text(subtitle).contentTransition(.numericText())
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .animation(Motion.smooth, value: name + account)
        .animation(Motion.smooth, value: subtitle)
    }
}

/// The buttons at the right of a column's name, pictures without a frame, as the ones in the toolbar were.
struct MacHeaderButtons<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 2) { content() }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .controlSize(.large)
            .fixedSize()
    }
}

extension MacListHeader where Buttons == EmptyView {
    init(name: String, account: String = "", subtitle: String) { self.init(name: name, account: account, subtitle: subtitle) { EmptyView() } }
}
#endif

/// The header over a list with categories is one piece: blurred as a whole, or the letters are seen through all of it.
private struct HeaderGround: ViewModifier {
    /// Without the categories it is Apple's own.
    let own: Bool
    let blurred: Bool

    func body(content: Content) -> some View {
        content
            .topEdge(hard: own, hidden: own && !blurred)
    }
}
