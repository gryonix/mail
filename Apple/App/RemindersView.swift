import SwiftUI

/// What the Reminders screen can show: a smart list, or one list.
enum ReminderTarget: Hashable, Codable {
    case smart(SmartList)
    case list(String)
    /// "Recently Deleted": the reminders deleted in the last 30 days.
    case deleted

    /// How another device is told of it.
    var handoffID: String {
        switch self {
        case .smart(let s): s.rawValue
        case .list(let id): id
        case .deleted: ""
        }
    }

    /// The key its sort and its "show completed" are kept under.
    var key: String {
        switch self {
        case .smart(let s): "smart." + s.rawValue
        case .list(let id): id
        case .deleted: "deleted"
        }
    }
}

/// Reminders, as Apple's Reminders app is: the smart lists as coloured tiles and the person's lists
/// under them; a list opens on its own page. On the iPhone one page at a time; on the iPad and the Mac
/// the tiles and lists stay in a sidebar beside the open list.
struct RemindersScreen: View {
    /// Shown inside the window as its own section (iPad, Mac): nothing to close.
    var embedded = false
    /// Shown inside a tab of the phone, over the tab bar: closing gives the tab back to its own screen.
    var close: (() -> Void)?
    /// Its own tab of the phone's tab bar: nothing to close, the plus above the bar.
    var inTab = false
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// Folding an iPhone Duo, the system first puts the columns together itself. Pages changed in the middle of that were stuck.
    @State private var wide: Bool?
    @AppStorage(SideBar.key) private var hasSideBar = false
    #endif
    @State private var model = RemindersStore.shared
    @State private var path: [ReminderTarget] = []
    @State private var selection: ReminderTarget? = .smart(.today)
    @State private var editingList: ReminderListEditing?
    /// The list that was left open has been looked for.
    @State private var returned = false
    /// Over the calendar it is a visit, not the section.
    private var keepsPlace: Bool { inTab || embedded }

    #if os(macOS)
    private var sidebar: Binding<NavigationSplitViewVisibility> { MacSidebar.shared.visibility() }
    #else
    /// The lists are always to be seen first, upright too, as in Mail beside them.
    @State private var columns = NavigationSplitViewVisibility.all
    private var sidebar: Binding<NavigationSplitViewVisibility> { $columns }
    #endif

    private var split: Bool {
        #if os(macOS)
        true
        #else
        // As in the notes: a page of the phone's bar may be told for a moment that it is wide (`WholeBar`).
        (wide ?? (sizeClass == .regular)) && (hasSideBar || UIDevice.current.userInterfaceIdiom == .pad)
        #endif
    }

    var body: some View {
        Group {
            if split {
                NavigationSplitView(columnVisibility: sidebar) {
                    ReminderHome(embedded: embedded || inTab, selection: selection, open: { selection = $0 }, editList: { editingList = $0 },
                                 newReminder: newReminder, close: { if let close { close() } else { dismiss() } })
                        #if os(macOS)
                        .navigationSplitViewColumnWidth(min: MacSections.sidebar.min, ideal: MacSections.sidebar.ideal, max: MacSections.sidebar.max)
                        #else
                        .navigationSplitViewColumnWidth(min: 290, ideal: 330, max: 400)
                        #endif
                } detail: {
                    NavigationStack {
                        #if os(macOS)
                        if !MacReminderSearch.shared.text.trimmingCharacters(in: .whitespaces).isEmpty {
                            ScrollView { ReminderSearchResults(text: MacReminderSearch.shared.text).padding(.horizontal, 24).padding(.bottom, 40) }
                        } else {
                            page
                        }
                        #else
                        page
                        #endif
                    }
                }
            } else {
                NavigationStack(path: $path) {
                    ReminderHome(embedded: embedded || inTab, selection: nil, open: { path.append($0) }, editList: { editingList = $0 },
                                 newReminder: newReminder, close: { if let close { close() } else { dismiss() } })
                        .navigationDestination(for: ReminderTarget.self) { target in
                            ReminderPage(target: target, editList: { editingList = $0 }).grown("list|\(target)")
                        }
                }
            }
        }
        #if os(iOS)
        .modifier(SettledWidth(wide: $wide))
        #endif
        .modifier(WaitsForPlace(on: !model.loaded && model.pendingOpen != nil || keepsPlace && !returned && KeptPlace.read("reminders", Kept.self)?.target != nil))
        .environment(\.remindersOverTabs, close != nil || inTab)
        .task { await model.reload() }
        .onAppear { comeBack() }
        .onChange(of: Kept(target: split ? selection : path.last)) { _, now in if returned && keepsPlace { KeptPlace.write("reminders", now) } }
        .onChange(of: KeptPlace.shared.left["reminders"]) { if keepsPlace { path = []; selection = .smart(.today) } }
        .sheet(item: $editingList) { which in
            switch which {
            case .new: ReminderListEditor(list: nil)
            case .edit(let list): ReminderListEditor(list: list)
            case .share(let list): ReminderShareSheet(list: list)
            }
        }
        .alert("Не получилось сохранить", isPresented: Binding(
            get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: { Text(model.notice ?? "") }
        .onChange(of: model.pendingOpen, initial: true) { _, id in openPending(id) }
        .onChange(of: model.wish, initial: true) { _, wish in openWish(wish) }
        .onChange(of: model.loaded) { _, _ in comeBack(); openPending(model.pendingOpen) }
    }

    private struct Kept: Codable, Equatable { var target: ReminderTarget? }

    /// The list that was open when the section was last left.
    private func comeBack() {
        guard keepsPlace, model.loaded, !returned else { return }
        returned = true
        guard model.pendingOpen == nil, model.wish == nil, path.isEmpty, let to = KeptPlace.read("reminders", Kept.self)?.target else { return }
        if case .list(let id) = to, model.list(id) == nil { return }
        withTransaction(\.disablesAnimations, true) { selection = to; if !split { path = [to] } }
    }

    /// The open list is there no more: deleted, or switched off.
    private var selectionGone: Bool {
        if case .list(let id) = selection { return model.loaded && model.list(id) == nil }
        return false
    }

    @ViewBuilder private var page: some View {
        if let selection, !selectionGone {
            ReminderPage(target: selection, editList: { editingList = $0 })
                .id(selection)
        } else {
            Text("Выберите список").foregroundStyle(.secondary)
        }
    }

    /// The floating plus on the first screen: a new row at the end of the default list, as in Apple's app.
    private func newReminder() {
        guard let list = model.defaultList else { return }
        model.newRowRequest = list.id
        open(.list(list.id))
    }

    private func open(_ target: ReminderTarget) {
        if split { selection = target } else { path = [target] }
    }

    /// Asked for in the menu of the tab.
    private func openWish(_ wish: RemindersStore.Wish?) {
        guard let wish else { return }
        model.wish = nil
        switch wish {
        case .newList: editingList = .new
        case .show(let smart): open(.smart(smart))
        case .list(let id): open(.list(id))
        }
    }

    /// A tapped banner opens its reminder's list with its details.
    private func openPending(_ id: String?) {
        guard let id, model.loaded, let r = model.reminder(id: id) else { return }
        #if os(macOS)
        MacReminderSearch.shared.text = ""
        #endif
        model.pendingOpen = nil
        model.detailRequest = r.id
        #if os(iOS)
        if MailStore.shared.isArriving { Arrival.still() }
        #endif
        open(.list(r.listKey))
    }
}

/// A new list, or the name and colour of one.
enum ReminderListEditing: Identifiable {
    case new
    case edit(ReminderList)
    case share(ReminderList)
    var id: String {
        switch self {
        case .new: "new"
        case .edit(let l): l.id
        case .share(let l): "share|" + l.id
        }
    }
}

// MARK: - The first screen

/// The tiles of the smart lists and the person's lists, grouped by account.
struct ReminderHome: View {
    let embedded: Bool
    /// The open list beside it (iPad, Mac); nil on the iPhone.
    let selection: ReminderTarget?
    let open: (ReminderTarget) -> Void
    let editList: (ReminderListEditing) -> Void
    let newReminder: () -> Void
    let close: () -> Void

    @State private var model = RemindersStore.shared
    @State private var editing = false
    @State private var searching = false
    @State private var search = ""
    @State private var deleting: ReminderList?
    @FocusState private var searchFocused: Bool

    var body: some View {
        Group {
            if editing { editor } else { scroller }
        }
        #if os(iOS)
        .toolbarTitle(String(localized: "Напоминания"), on: selection == nil && embedded, otherwise: String(localized: "Напоминания"))
        #else
        .navigationTitle(selection == nil ? "" : String(localized: "Напоминания"))
        #endif
        #if os(macOS)
        // As Apple's Reminders on the Mac: "Add List" under the lists. Over the sidebar there is no room for
        // it, and AppKit put it away behind "»". The search is the window's own field.
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
        #else
        .toolbar { toolbar }
        #endif
        .overlay(alignment: .bottomLeading) {
            if !editing && !searching && selection == nil && model.defaultList != nil {
                AddReminderButton(color: .blue, action: newReminder).floatingPlus()
            }
        }
        .confirmationDialog(deleting.map { String(localized: "Удалить «\($0.title)»?") } ?? "", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Удалить список", role: .destructive) {
                guard let list = deleting else { return }
                Task { if let m = await model.delete(list) { model.notice = m } }
            }
        } message: {
            if deleting?.isSystem == true { Text("Список удалится и в «Напоминаниях» Apple, а ваш общий список — и у всех, с кем вы им поделились.") }
            else { Text("Все напоминания этого списка будут удалены.") }
        }
    }

    #if os(macOS)
    private var bottomBar: some View {
        HStack {
            if editing {
                Spacer()
                Button("Готово") { withAnimation(.smooth(duration: 0.25)) { editing = false } }.fontWeight(.semibold)
            } else {
                Button { editList(.new) } label: { Label("Добавить список", systemImage: "plus.circle").labelStyle(.titleAndIcon) }
                Spacer()
                Button("Изменить") { withAnimation(.smooth(duration: 0.25)) { editing = true } }
            }
        }
        .buttonStyle(.plain)
        .lineLimit(1)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
    #endif

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if !embedded {
            ToolbarItem(placement: .cancellationAction) {
                CloseButton { close() }.accessibilityLabel("Закрыть")
            }
        }
        if searching {
            ToolbarItem(placement: .primaryAction) {
                Button("Отмена") { withAnimation(.smooth(duration: 0.25)) { searching = false; search = "" } }
            }
        } else if editing {
            ToolbarItem(placement: .primaryAction) {
                ConfirmButton { withAnimation(.smooth(duration: 0.25)) { editing = false } }
                    .accessibilityLabel("Готово")
            }
        } else {
            ToolbarItem(placement: .primaryAction) {
                Button { editList(.new) } label: { Label("Добавить список", systemImage: "text.badge.plus") }
            }
            BarSpace(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                Button("Изменить") { withAnimation(.smooth(duration: 0.25)) { editing = true } }
            }
            // The phone has the app's own search (its tab or round button), which finds reminders too.
        }
    }

    private var scroller: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if searching {
                    #if os(iOS)
                    searchField
                    #endif
                    ReminderSearchResults(text: search)
                } else {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                        ForEach(model.visibleSmart) { smart in
                            SmartTile(smart: smart, count: model.count(smart), selected: selection == .smart(smart)) { open(.smart(smart)) }.grows("list|\(ReminderTarget.smart(smart))", corner: 20)
                        }
                        // Lists pinned on top, as tiles beside the smart lists.
                        ForEach(pinnedLists) { list in
                            ListTile(list: list, count: model.count(list), selected: selection == .list(list.id)) { open(.list(list.id)) }.grows("list|\(ReminderTarget.list(list.id))", corner: 20)
                                .contextMenu { listMenu(list) }
                        }
                    }
                    ForEach(accountGroups, id: \.id) { group in
                        Text(group.title).font(.title2.weight(.bold)).padding(.top, 18).padding(.leading, 16)
                        VStack(spacing: 0) {
                            ForEach(Array(group.lists.enumerated()), id: \.element.id) { i, list in
                                Button { open(.list(list.id)) } label: { listRow(list).grows("list|\(ReminderTarget.list(list.id))") }
                                    .buttonStyle(.plain)
                                    .contextMenu { listMenu(list) }
                                if i < group.lists.count - 1 { Divider().padding(.leading, 64) }
                            }
                        }
                        .background(Color.reminderCard, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                    }
                    if SystemReminders.wanted && !SystemReminders.authorized { systemAccessCard }
                    if !ReminderExtras.shared.trash.isEmpty {
                        Button { open(.deleted) } label: {
                            HStack(spacing: 14) {
                                ZStack {
                                    Circle().fill(Color.secondary.opacity(0.3))
                                    Image(systemName: "trash.fill").font(.system(size: 15, weight: .semibold)).foregroundStyle(.secondary)
                                }
                                .frame(width: 34, height: 34)
                                Text("Недавно удалённые").foregroundStyle(.primary)
                                Spacer()
                                Text("\(ReminderExtras.shared.trash.count)").foregroundStyle(.secondary)
                                if selection == nil {
                                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.horizontal, 16).padding(.vertical, 12)
                            .background(selection == .deleted ? Color.accentColor.opacity(0.22) : .clear,
                                        in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(Color.reminderCard, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                        .padding(.top, 10)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 100)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color.reminderPage)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Поиск", text: $search).textFieldStyle(.plain).focused($searchFocused).submitLabel(.search)
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .frosted(.regular, in: .capsule)
    }

    /// Without access to the system's Reminders, iCloud lists can't show; say so and lead to Settings.
    private var systemAccessCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Нет доступа к Напоминаниям iPhone").font(.headline)
            Text("Списки iCloud и других учётных записей появятся здесь, когда приложению разрешат полный доступ к Напоминаниям.")
                .font(.subheadline).foregroundStyle(.secondary)
            Button("Открыть Настройки") {
                #if os(iOS)
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                #else
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders") { NSWorkspace.shared.open(url) }
                #endif
            }
            .font(.subheadline.weight(.semibold))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.reminderCard, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.top, 18)
    }

    private var pinnedLists: [ReminderList] {
        ReminderExtras.shared.pinned.compactMap { model.list($0) }
    }

    @ViewBuilder private func listMenu(_ list: ReminderList) -> some View {
        Button { editList(.edit(list)) } label: { Label("Показать информацию о списке", systemImage: "info.circle") }
        Button { editList(.share(list)) } label: { Label("Поделиться списком", systemImage: "person.crop.circle.badge.plus") }
        let pinned = ReminderExtras.shared.isPinned(list.id)
        Button { withAnimation(.smooth(duration: 0.3)) { ReminderExtras.shared.togglePin(list.id) } } label: {
            Label(pinned ? "Открепить" : "Закрепить", systemImage: pinned ? "pin.slash" : "pin")
        }
        Button { withAnimation(.smooth(duration: 0.3)) { model.setOn([list], false) } } label: { Label("Выключить список", systemImage: "eye.slash") }
        if list.deletable {
            Divider()
            Button(role: .destructive) { deleting = list } label: { Label("Удалить список", systemImage: "trash") }
        }
    }

    /// The lists in the person's order, one group per account; a single account is "My Lists".
    private var accountGroups: [(id: String, title: String, lists: [ReminderList])] {
        var out: [(id: String, title: String, lists: [ReminderList])] = []
        for list in model.orderedLists where !ReminderExtras.shared.isPinned(list.id) {
            if let i = out.firstIndex(where: { $0.id == list.groupID }) {
                out[i].lists.append(list)
            } else {
                out.append((list.groupID, list.accountTitle, [list]))
            }
        }
        if out.count == 1 { out[0].title = String(localized: "Мои списки") }
        return out
    }

    private func listRow(_ list: ReminderList) -> some View {
        let on = selection == .list(list.id)
        return HStack(spacing: 14) {
            ListBadge(color: list.color, size: 34, icon: list.icon)
            Text(list.title).foregroundStyle(.primary).lineLimit(1)
            Spacer()
            if model.isShared(list) {
                Image(systemName: "person.2.fill").font(.footnote).foregroundStyle(.secondary)
                    .accessibilityLabel("Общий список")
            }
            Text("\(model.count(list))").foregroundStyle(.secondary).contentTransition(.numericText())
            if selection == nil {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(on ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .contentShape(Rectangle())
    }

    /// A list in Edit: the round tick switches it on and off, as those of the smart lists above.
    private func listSwitch(_ list: ReminderList, dimmed: Bool) -> some View {
        let on = !dimmed && model.isOn(list)
        return HStack(spacing: 14) {
            Button {
                Haptics.play(.selection)
                model.setOn([list], !on)
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.title2).foregroundStyle(on ? Color.blue : Color.secondary)
                        .contentTransition(.symbolEffect(.replace))
                    ListBadge(color: list.color, size: 30, icon: list.icon)
                    Text(list.title).foregroundStyle(on ? .primary : .secondary)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(on ? .isSelected : [])
            Button { editList(.edit(list)) } label: { Image(systemName: "info.circle").foregroundStyle(.blue) }
                .buttonStyle(.plain)
                .accessibilityLabel("Показать информацию о списке")
        }
        .deleteDisabled(!list.deletable)
    }

    /// Edit on the first screen: which smart lists and lists show, and the order of the lists.
    private var editor: some View {
        List {
            Section {
                ForEach(SmartList.allCases.filter { $0 != .urgent || Newer.system }) { smart in
                    let shown = !model.hiddenSmart.contains(smart.rawValue)
                    Button {
                        Haptics.play(.selection)
                        if shown { model.hiddenSmart.insert(smart.rawValue) } else { model.hiddenSmart.remove(smart.rawValue) }
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: shown ? "checkmark.circle.fill" : "circle")
                                .font(.title2).foregroundStyle(shown ? Color.blue : Color.secondary)
                                .contentTransition(.symbolEffect(.replace))
                            ZStack {
                                Circle().fill(LinearGradient(colors: smart.gradient, startPoint: .topLeading, endPoint: .bottomTrailing))
                                SmartGlyph(smart: smart).foregroundStyle(.white).scaleEffect(0.6)
                            }
                            .frame(width: 30, height: 30)
                            Text(smart.title).foregroundStyle(.primary)
                        }
                    }
                    .buttonStyle(.plain)
                    .moveDisabled(true)
                    .deleteDisabled(true)
                }
            }
            ForEach(model.listSources) { source in
                Section {
                    ForEach(source.lists) { list in listSwitch(list, dimmed: !source.on) }
                        .onMove { from, to in model.moveLists(of: source, from: from, to: to) }
                        .onDelete { offsets in deleting = offsets.map { source.lists[$0] }.first }
                } header: {
                    HStack {
                        Text(source.title)
                        Spacer()
                        Toggle(source.title, isOn: Binding(get: { source.on }, set: { model.setOn(source, $0) }))
                            .labelsHidden()
                            .controlSize(.small)
                            .toggleStyle(.switch)
                    }
                } footer: {
                    if source.id == model.listSources.last?.id {
                        Text("Выключенный список не удаляется: его напоминания не показываются в этом приложении и не звонят.")
                    }
                }
            }
        }
        #if os(iOS)
        .environment(\.editMode, .constant(.active))
        #endif
    }
}

extension Color {
    /// The page under Reminders' cards: black in the dark, the grouped grey in the light.
    static var reminderPage: Color {
        #if os(iOS)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    /// A card on that page.
    static var reminderCard: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }
}

/// The round mark of a list: its colour with the list icon in white.
struct ListBadge: View {
    let color: Color
    var size: CGFloat = 32
    var icon = "list.bullet"
    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(colors: [color.mix(with: .white, by: 0.15), color], startPoint: .top, endPoint: .bottom))
            ListGlyph(icon: icon, size: size * 0.46).foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }
}

/// A list's mark: an SF Symbol, or the emoji the person chose.
struct ListGlyph: View {
    let icon: String
    let size: CGFloat
    var body: some View {
        if icon.count == 1 {
            Text(icon).font(.system(size: size * 1.1))
        } else {
            Image(systemName: icon).font(.system(size: size, weight: .bold))
        }
    }
}

/// A list pinned on top of Reminders' first screen: a tile in its colour, like the smart lists.
struct ListTile: View {
    let list: ReminderList
    let count: Int
    var selected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    ListGlyph(icon: list.icon, size: 24).foregroundStyle(.white).frame(width: 30, height: 30)
                    Spacer()
                    Text("\(count)").font(.system(size: 30, weight: .bold, design: .rounded)).foregroundStyle(.white)
                        .contentTransition(.numericText())
                }
                Spacer(minLength: 10)
                Text(list.title).font(.system(size: 17, weight: .bold)).foregroundStyle(.white).lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
            .background(LinearGradient(colors: [list.color.mix(with: .white, by: 0.25), list.color], startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                if selected { RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.85), lineWidth: 2.5) }
            }
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// One smart list on the first screen: a card in its colour, lighter at the top left, its mark and
/// count in white, as in Apple's Reminders since iOS 26.
struct SmartTile: View {
    let smart: SmartList
    let count: Int
    var selected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    SmartGlyph(smart: smart).foregroundStyle(.white).frame(width: 30, height: 30)
                    Spacer()
                    if smart != .completed {
                        Text("\(count)").font(.system(size: 30, weight: .bold, design: .rounded)).foregroundStyle(.white)
                            .contentTransition(.numericText())
                    }
                }
                Spacer(minLength: 10)
                Text(smart.title).font(.system(size: tileText, weight: .bold)).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
            .background(
                LinearGradient(colors: smart.gradient, startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.85), lineWidth: 2.5)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(TilePress())
        .animation(.smooth(duration: 0.25), value: count)
    }
}

/// The Mac's sidebar is narrower than the phone.
#if os(macOS)
private let tileText: CGFloat = 13
#else
private let tileText: CGFloat = 17
#endif

/// Tiles sink a little under the finger.
private struct TilePress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .brightness(configuration.isPressed ? -0.04 : 0)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// The white mark of a smart list: today's date on a small calendar, a calendar, a tray, a flag, a tick.
struct SmartGlyph: View {
    let smart: SmartList
    var body: some View {
        switch smart {
        case .today:
            CalendarDayGlyph(day: Calendar.current.component(.day, from: .now), lineWidth: 2.4).frame(width: 28, height: 28)
        case .scheduled:
            Image(systemName: "calendar").font(.system(size: 26, weight: .semibold))
        case .all:
            Image(systemName: "tray.fill").font(.system(size: 25, weight: .semibold))
        case .flagged:
            Image(systemName: "flag.fill").font(.system(size: 24, weight: .semibold))
        case .completed:
            Image(systemName: "checkmark").font(.system(size: 26, weight: .bold))
        case .urgent:
            Image(systemName: "alarm.fill").font(.system(size: 25, weight: .semibold))
        case .assigned:
            Image(systemName: "person.fill").font(.system(size: 24, weight: .semibold))
        }
    }
}

extension SmartList {
    /// The tile's colours, light at the top left to deeper at the bottom right.
    var gradient: [Color] {
        switch self {
        case .today: [Color(red: 0.47, green: 0.74, blue: 0.96), Color(red: 0.24, green: 0.55, blue: 0.89)]
        case .scheduled: [Color(red: 0.95, green: 0.58, blue: 0.59), Color(red: 0.89, green: 0.38, blue: 0.40)]
        case .all: [Color(red: 0.40, green: 0.40, blue: 0.42), Color(red: 0.20, green: 0.20, blue: 0.21)]
        case .flagged: [Color(red: 0.99, green: 0.70, blue: 0.33), Color(red: 0.95, green: 0.53, blue: 0.10)]
        case .completed: [Color(red: 0.70, green: 0.74, blue: 0.78), Color(red: 0.47, green: 0.52, blue: 0.57)]
        case .assigned: [Color(red: 0.45, green: 0.85, blue: 0.55), Color(red: 0.20, green: 0.69, blue: 0.35)]
        case .urgent: [Color(red: 0.95, green: 0.58, blue: 0.72), Color(red: 0.87, green: 0.35, blue: 0.55)]
        }
    }
}

/// A small calendar sheet with a day number on it, the mark Apple's Reminders gives "Today".
struct CalendarDayGlyph: View {
    let day: Int
    var lineWidth: CGFloat = 1.6
    var body: some View {
        GeometryReader { g in
            let s = g.size.width
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: s * 0.2, style: .continuous).strokeBorder(lineWidth: lineWidth)
                UnevenRoundedRectangle(topLeadingRadius: s * 0.2, topTrailingRadius: s * 0.2, style: .continuous).frame(height: s * 0.22)
                Text("\(day)").font(.system(size: s * 0.44, weight: .bold, design: .rounded))
                    .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.top, s * 0.2)
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// A clock face showing an hour, the marks of Apple's time suggestions.
struct ClockGlyph: View {
    let hour: Int
    var body: some View {
        GeometryReader { g in
            let s = g.size.width, c = CGPoint(x: s / 2, y: s / 2)
            ZStack {
                Circle().strokeBorder(lineWidth: s * 0.08)
                Path { p in
                    let h = Angle.degrees(Double(hour % 12) * 30 - 90)
                    p.move(to: c)
                    p.addLine(to: CGPoint(x: c.x + cos(h.radians) * s * 0.24, y: c.y + sin(h.radians) * s * 0.24))
                    p.move(to: c)
                    p.addLine(to: CGPoint(x: c.x, y: c.y - s * 0.32))
                }
                .stroke(style: StrokeStyle(lineWidth: s * 0.08, lineCap: .round))
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// Marks drawn once into images, for menus (they take images, not views).
@MainActor
enum ReminderGlyphs {
    private static var cache: [String: Image] = [:]

    static func calendar(_ day: Int) -> Image { render("cal\(day)") { CalendarDayGlyph(day: day) } }
    static func clock(_ hour: Int) -> Image { render("clock\(hour)") { ClockGlyph(hour: hour) } }

    private static func render<V: View>(_ key: String, _ view: () -> V) -> Image {
        if let image = cache[key] { return image }
        let renderer = ImageRenderer(content: view().foregroundStyle(.black).frame(width: 20, height: 20).padding(1))
        renderer.scale = 3
        var image = Image(systemName: "circle")
        #if os(iOS)
        if let ui = renderer.uiImage { image = Image(uiImage: ui.withRenderingMode(.alwaysTemplate)) }
        #else
        if let ns = renderer.nsImage { ns.isTemplate = true; image = Image(nsImage: ns) }
        #endif
        cache[key] = image
        return image
    }
}

/// The round floating plus of Reminders, in the list's colour.
struct AddReminderButton: View {
    let color: Color
    let action: () -> Void
    var body: some View {
        // As in Apple's Reminders: "+ New Reminder" low on the left in the list's colour, here on glass.
        Button(action: { Haptics.play(.tap); action() }) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle.fill").font(.system(size: 22, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                Text("Новое напоминание").font(.body.weight(.semibold))
            }
            .foregroundStyle(color)
            .padding(.leading, 14).padding(.trailing, 18)
            .frame(height: 50)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .frosted(.regular.interactive(), in: .capsule)
    }
}

/// Reminders whose title, notes or tags have the searched words, grouped by list.
private struct ReminderSearchResults: View {
    let text: String
    @State private var model = RemindersStore.shared
    @State private var editing: Reminder?

    var body: some View {
        let words = text.trimmingCharacters(in: .whitespaces)
        let found = words.isEmpty ? [] : model.items.filter {
            $0.title.localizedCaseInsensitiveContains(words) || $0.notes.localizedCaseInsensitiveContains(words)
                || $0.tags.contains { $0.localizedCaseInsensitiveContains(words) }
        }
        VStack(alignment: .leading, spacing: 4) {
            if !words.isEmpty && found.isEmpty {
                Text("Нет результатов").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 60)
            }
            ForEach(model.orderedLists) { list in
                let mine = found.filter { $0.listKey == list.id }
                if !mine.isEmpty {
                    Text(list.title).font(.title3.weight(.bold)).foregroundStyle(list.color).padding(.top, 14)
                    ForEach(mine) { r in
                        ReminderRowView(reminder: r, tint: list.color, showList: false, onInfo: { editing = r })
                            .padding(.vertical, 6)
                        Divider().padding(.leading, 36)
                    }
                }
            }
        }
        .sheet(item: $editing) { r in ReminderEditorSheet(draft: r) { editing = nil }.grown(Grow.reminder(r)) }
    }
}

// MARK: - New list

/// A new list, or the name and colour of one, as Apple's sheet draws it: the round mark large on top,
/// the name under it, then the colours.
struct ReminderListEditor: View {
    let list: ReminderList?
    @Environment(\.dismiss) private var dismiss
    @State private var model = RemindersStore.shared
    @State private var name = ""
    @State private var rgb = ReminderExtras.colors[5]
    @State private var icon = "list.bullet"
    @State private var kind = ReminderExtras.ListKind.standard
    @State private var account = "local"
    @State private var problem: String?
    @State private var confirmDelete = false
    @State private var fromTemplates = false
    @State private var choosingEmoji = false
    @State private var emoji = ""
    @FocusState private var nameFocused: Bool

    private var accounts: [(id: String, title: String)] {
        var out: [(id: String, title: String)] = []
        if RemindersStore.ownOn { out.append(("local", OwnPart.reminders.name)) }
        out += SystemReminders.places
        out += MailStore.shared.allAccounts.filter(\.useReminders).map { ($0.id, MailStore.shared.name(of: $0)) }
        // Everything is switched off: a new list is the device's own, and brings those back.
        return out.isEmpty ? [("local", OwnPart.reminders.name)] : out
    }

    private var color: Color { Color(red: rgb[0], green: rgb[1], blue: rgb[2]) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if list == nil {
                        Picker("", selection: $fromTemplates) {
                            Text("Новый список").tag(false)
                            Text("Шаблоны").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    if fromTemplates {
                        templates
                    } else {
                        form
                    }
                }
                .padding(16)
            }
            .background(Color.reminderPage)
            .navigationTitle(list == nil ? "Новый список" : "Информация о списке")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { CloseButton { dismiss() }.accessibilityLabel("Отмена") }
                if !fromTemplates {
                    ToolbarItem(placement: .confirmationAction) {
                        ConfirmButton { Task { await save() } }
                            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                            .accessibilityLabel("Готово")
                    }
                }
            }
            .confirmationDialog("Удалить список и все его напоминания?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Удалить список", role: .destructive) {
                    guard let list else { return }
                    Task { if let m = await model.delete(list) { problem = m } else { dismiss() } }
                }
            } message: {
                if list?.isSystem == true { Text("Список удалится и в «Напоминаниях» Apple, а ваш общий список — и у всех, с кем вы им поделились.") }
            }
            .alert("Эмодзи", isPresented: $choosingEmoji) {
                TextField("😀", text: $emoji)
                Button("Готово") { if let c = emoji.first { icon = String(c) }; emoji = "" }
                Button("Отмена", role: .cancel) { emoji = "" }
            }
        }
        .onAppear {
            if let list {
                name = list.title; rgb = list.rgb; icon = list.icon; kind = ReminderExtras.shared.kind(list)
            } else {
                account = accounts.first?.id ?? "local"
                nameFocused = true
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #endif
    }

    private var form: some View {
        VStack(spacing: 14) {
            VStack(spacing: 18) {
                ListBadge(color: color, size: 96, icon: icon)
                    .shadow(color: color.opacity(0.45), radius: 12, y: 4)
                    .animation(.smooth(duration: 0.25), value: rgb)
                TextField("Название списка", text: $name)
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(color)
                    .focused($nameFocused)
                    .submitLabel(.done)
                    .onSubmit { Task { await save() } }
                    .padding(.vertical, 12)
                    .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .padding(16)
            .background(Color.reminderCard, in: RoundedRectangle(cornerRadius: 26, style: .continuous))

            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.blue)
                    Image(systemName: kind == .groceries ? "carrot.fill" : "list.bullet").font(.footnote.weight(.bold)).foregroundStyle(.white)
                }
                .frame(width: 30, height: 30)
                Text("Тип списка")
                Spacer()
                Picker("Тип списка", selection: $kind) {
                    ForEach(ReminderExtras.ListKind.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(Color.reminderCard, in: RoundedRectangle(cornerRadius: 26, style: .continuous))

            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 12) {
                ForEach(Array(ReminderExtras.colors.enumerated()), id: \.offset) { _, c in
                    let on = zip(c, rgb).allSatisfy { abs($0 - $1) < 0.02 }
                    Circle().fill(Color(red: c[0], green: c[1], blue: c[2]))
                        .frame(width: 40, height: 40)
                        .padding(5)
                        .overlay { if on { Circle().strokeBorder(.secondary, lineWidth: 3) } }
                        .contentShape(Circle())
                        .onTapGesture { Haptics.play(.selection); withAnimation(.smooth(duration: 0.2)) { rgb = c } }
                        .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .padding(12)
            .background(Color.reminderCard, in: RoundedRectangle(cornerRadius: 26, style: .continuous))

            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 12) {
                Button { choosingEmoji = true } label: {
                    Circle().fill(Color.blue.opacity(0.25)).frame(width: 46, height: 46)
                        .overlay { Image(systemName: "face.smiling.inverse").font(.title2).foregroundStyle(.blue) }
                        .overlay { if icon.count == 1 { Circle().strokeBorder(.secondary, lineWidth: 3).padding(-5) } }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Эмодзи")
                ForEach(ReminderExtras.symbols, id: \.self) { symbol in
                    Circle().fill(.fill.secondary).frame(width: 46, height: 46)
                        .overlay { Image(systemName: symbol).font(.system(size: 19, weight: .semibold)) }
                        .overlay { if icon == symbol { Circle().strokeBorder(.secondary, lineWidth: 3).padding(-5) } }
                        .contentShape(Circle())
                        .onTapGesture { Haptics.play(.selection); icon = symbol }
                        .accessibilityAddTraits(icon == symbol ? .isSelected : [])
                }
            }
            .padding(14)
            .background(Color.reminderCard, in: RoundedRectangle(cornerRadius: 26, style: .continuous))

            if list == nil, accounts.count > 1 {
                Picker("Учётная запись", selection: $account) {
                    ForEach(accounts, id: \.id) { Text($0.title).tag($0.id) }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Color.reminderCard, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            }
            if let list { ReminderListSharing(list: list) }
            if let problem { Text(problem).foregroundStyle(.red).font(.footnote) }
            if let list, list.deletable {
                Button("Удалить список", role: .destructive) { confirmDelete = true }
                    .frame(maxWidth: .infinity)
                    .padding(14)
                    .background(Color.reminderCard, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            }
        }
    }

    @ViewBuilder private var templates: some View {
        let all = ReminderExtras.shared.templates
        if all.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "square.on.square").font(.system(size: 44)).foregroundStyle(.secondary)
                Text("Нет шаблонов").font(.title3.weight(.bold))
                Text("Шаблон можно сделать из списка: «Ещё» в списке → «Сохранить как шаблон».")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding(.top, 160)
        } else {
            VStack(spacing: 0) {
                ForEach(all) { t in
                    Button { Task { await use(t) } } label: {
                        HStack(spacing: 14) {
                            ListBadge(color: Color(red: t.rgb[0], green: t.rgb[1], blue: t.rgb[2]), size: 34, icon: t.icon)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(t.title).foregroundStyle(.primary)
                                Text("Напоминаний: \(t.items.count)").font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) { ReminderExtras.shared.deleteTemplate(t.id) } label: { Label("Удалить шаблон", systemImage: "trash") }
                    }
                }
            }
            .background(Color.reminderCard, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            if let problem { Text(problem).foregroundStyle(.red).font(.footnote) }
        }
    }

    /// Makes the list and keeps its icon and type; nil with the new list's key when it worked.
    private func create(title: String, rgb: [Double], icon: String, kind: ReminderExtras.ListKind) async -> (String?, String?) {
        let before = Set(model.lists.map(\.id))
        if let m = await model.createList(name: title, rgb: rgb, accountID: account) { return (m, nil) }
        guard let made = model.lists.first(where: { !before.contains($0.id) && $0.title == title }) ?? model.lists.first(where: { !before.contains($0.id) })
        else { return (nil, nil) }
        ReminderExtras.shared.setIcon(made.id, icon)
        if kind != ReminderExtras.shared.kind(made) { ReminderExtras.shared.setKind(made.id, kind) }
        return (nil, made.id)
    }

    private func save() async {
        let title = name.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return }
        if let list {
            ReminderExtras.shared.setIcon(list.id, icon)
            if kind != ReminderExtras.shared.kind(list) { ReminderExtras.shared.setKind(list.id, kind) }
            model.edit(list, title: title, rgb: rgb)
            dismiss()
        } else {
            let (m, _) = await create(title: title, rgb: rgb, icon: icon, kind: kind)
            if let m { problem = m } else { dismiss() }
        }
    }

    /// A new list from a template: its colour, icon, sections and reminders.
    private func use(_ t: ReminderExtras.Template) async {
        let (m, key) = await create(title: t.title, rgb: t.rgb, icon: t.icon, kind: .standard)
        if let m { problem = m; return }
        guard let key, let made = model.list(key) else { dismiss(); return }
        var sectionIDs: [String: String] = [:]
        for name in t.sections { sectionIDs[name] = ReminderExtras.shared.addSection(key, title: name).id }
        for item in t.items {
            var r = Reminder(accountID: made.accountID, listID: made.listID)
            r.title = item.title
            r.notes = item.notes
            if let s = sectionIDs[item.section] { ReminderExtras.shared.place(r.id, in: s) }
            _ = await model.save(r)
        }
        dismiss()
    }
}

extension EnvironmentValues {
    /// Reminders is drawn in a tab, the tab bar under it: the round plus stays above the bar.
    @Entry var remindersOverTabs = false
}

/// Where the round plus of Reminders sits: low in the corner, as in Apple's app, or above the tab bar.
private struct FloatingPlus: ViewModifier {
    @Environment(\.remindersOverTabs) private var overTabs
    func body(content: Content) -> some View {
        if overTabs {
            content.padding(.leading, 20).padding(.bottom, 10)
        } else {
            content.padding(.leading, 20).padding(.bottom, 26).ignoresSafeArea(.container, edges: .bottom)
        }
    }
}

extension View {
    func floatingPlus() -> some View { modifier(FloatingPlus()) }
}

/// "Share List", as Apple's Reminders has it: the people of a list on a calendar server, what they may
/// do, whether they have answered, and adding one more by address. A list kept only on this device
/// cannot be shared: it has to live on a server the others reach.
struct ReminderListSharing: View {
    let list: ReminderList
    @State private var model = RemindersStore.shared
    @State private var adding = false
    @State private var address = ""
    @State private var readOnly = false
    @State private var busy = false
    @State private var problem: String?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Общий доступ").font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 8)
            if list.isLocal {
                Text("Этот список хранится только в этом приложении. Чтобы делиться с тем, у кого «Напоминания» Apple, включите «Импорт и экспорт» → «Напоминания Apple» и создайте новый список в iCloud. С остальными — создайте список в почтовом аккаунте с сервером календарей (Nextcloud, Fastmail и другие).")
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 16).padding(.bottom, 14)
            } else if list.isSystem {
                VStack(alignment: .leading, spacing: 12) {
                    if let info = model.sharing[list.id] { AppleSharingPeople(info: info) }
                    AppleSharingSteps(what: .list(list.listID))
                }
                .padding(.horizontal, 16).padding(.bottom, 14)
            } else if let info = model.sharing[list.id] {
                if info.sharedWithMe {
                    row(icon: "person.crop.circle.fill", title: info.owner.isEmpty ? String(localized: "Владелец") : info.owner,
                        detail: String(localized: "Владелец"))
                }
                ForEach(info.people, id: \.address) { p in
                    row(icon: "person.crop.circle", title: p.name.isEmpty ? p.address : p.name, detail: status(p))
                        .contextMenu {
                            if !info.sharedWithMe {
                                Button(p.readOnly ? "Разрешить изменять" : "Только просмотр") {
                                    Task { await run { await model.share(list, with: p.address, readOnly: !p.readOnly) } }
                                }
                                Button("Прекратить доступ", role: .destructive) {
                                    Task { await run { await model.unshare(list, with: p.address) } }
                                }
                            }
                        }
                }
                if !info.supported && !info.sharedWithMe {
                    Text("Этот сервер не предлагает общий доступ по CalDAV. Делитесь списком там, где вы им управляете (например, в iCloud или на сервере).")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.horizontal, 16).padding(.bottom, 14)
                } else if !info.sharedWithMe {
                    if adding {
                        VStack(spacing: 10) {
                            TextField("Адрес e-mail", text: $address)
                                .textContentType(.emailAddress)
                                #if os(iOS)
                                .keyboardType(.emailAddress)
                                .textInputAutocapitalization(.never)
                                #endif
                                .autocorrectionDisabled()
                                .padding(10)
                                .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            Toggle("Только просмотр", isOn: $readOnly)
                            Button("Пригласить") {
                                let who = address.trimmingCharacters(in: .whitespaces)
                                Task {
                                    await run { await model.share(list, with: who, readOnly: readOnly) }
                                    if problem == nil { address = ""; adding = false }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!address.contains("@") || busy)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .padding(.horizontal, 16).padding(.bottom, 14)
                    } else {
                        Button { withAnimation(.smooth(duration: 0.2)) { adding = true } } label: {
                            Label("Добавить человека", systemImage: "person.badge.plus")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 12)
                    }
                }
                if let problem { Text(problem).font(.footnote).foregroundStyle(.red).padding(.horizontal, 16).padding(.bottom, 12) }
            } else {
                HStack { Spacer(); ProgressView(); Spacer() }.padding(.bottom, 14)
            }
        }
        .background(Color.reminderCard, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .task {
            guard !list.isLocal, !loaded else { return }
            loaded = true
            await model.refreshSharing(list)
        }
    }

    private func row(icon: String, title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.title2).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private func status(_ p: CalendarSharee) -> String {
        let right = p.readOnly ? String(localized: "Только просмотр") : String(localized: "Просмотр и изменение")
        switch p.status {
        case "accepted": return right
        case "declined": return String(localized: "Отклонено")
        case "invalid": return String(localized: "Адрес не найден")
        default: return String(localized: "Приглашение отправлено")
        }
    }

    private func run(_ work: () async -> String?) async {
        busy = true
        problem = await work()
        busy = false
        if problem == nil { Haptics.play(.success) }
    }
}

/// The round mark of the person a reminder is given to: their initials, as Apple's Reminders shows them.
struct AssigneeMark: View {
    let name: String
    let address: String
    var size: CGFloat = 24

    private var initials: String {
        let source = name.isEmpty ? String(address.split(separator: "@").first ?? "") : name
        let words = source.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "_" || $0 == "-" })
        let letters = words.prefix(2).compactMap(\.first).map(String.init).joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }

    var body: some View {
        Text(initials)
            .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(LinearGradient(colors: [Color(white: 0.62), Color(white: 0.46)], startPoint: .top, endPoint: .bottom)))
            .accessibilityLabel(name.isEmpty ? address : name)
    }
}
