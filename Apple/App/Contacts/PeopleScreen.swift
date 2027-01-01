import Contacts
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import ContactsUI
#endif

/// The section "Contacts", as Apple's app: the lists, the people of one, and the card. On the iPhone one page at a
/// time, on the iPad and the Mac beside each other. The people are those of the system's address book.
struct PeopleScreen: View {
    /// Its own tab of the phone, the tab bar under it.
    var inTab = false
    private enum Step: Hashable { case place(PeoplePlace), person(String) }

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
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
    @Environment(\.scenePhase) private var phase
    @State private var store = PeopleStore.shared
    // As Apple's app it opens with all the people; the lists are one step back.
    @State private var path: [Step] = [.place(.all)]
    @State private var place: PeoplePlace? = .all
    @State private var chosen: Set<String> = []
    @State private var form: PersonForm?
    /// The card that was left open has been looked for.
    @State private var returned = false
    @AppStorage(PeopleSettings.sortKey) private var sortRaw = ""
    @AppStorage(PeopleSettings.nameKey) private var nameRaw = ""

    var body: some View {
        Group {
            #if os(macOS)
            // The columns stay, and the notice stands in the last: the window tells its sections apart by their columns,
            // and without these every section stayed empty once Contacts had been refused.
            pages
            #else
            if denied { PeopleDenied() } else { pages }
            #endif
        }
        .task { await store.load(); openPending(); await ContactsMail.shared.syncAll() }
        .onChange(of: phase) { if phase == .active { store.returned() } }
        #if os(iOS)
        .modifier(SettledWidth(wide: $wide))
        #endif
        // The phone is folded or opened: the same person stays.
        .onChange(of: split) {
            if split {
                for step in path { switch step { case .place(let p): place = p; case .person(let id): Task { chosen = [id] } } }
            }
        }
        // Ready before it is folded: a path set while the pages change places left them stuck.
        .onChange(of: place) { keepPath() }
        .onChange(of: chosen) { keepPath() }
        .onChange(of: [sortRaw, nameRaw]) { store.resort() }
        .onChange(of: store.wantsNew, initial: true) { _, on in
            guard on else { return }
            store.wantsNew = false
            form = PersonForm(in: place ?? .all)
        }
        .onChange(of: store.pendingOpen) { openPending() }
        .onChange(of: store.loaded) { comeBack(); openPending() }
        .modifier(WaitsForPlace(on: !returned && KeptPlace.read("contacts", Kept.self) != nil))
        .onAppear { comeBack() }
        .onChange(of: here) { _, now in if returned { KeptPlace.write("contacts", now) } }
        .onChange(of: KeptPlace.shared.left["contacts"]) { path = [.place(.all)]; place = .all; chosen = [] }
        // Someone just saved from a letter is known only after the book has been read again.
        .onChange(of: store.people.count) { openPending() }
        .sheet(item: $form) { f in PersonEditor(form: f) { open($0) }.grown("person.new") }
        .sheet(item: $store.asking) { PeopleAskPage(ask: $0) }
        .alert("Изменить контакты не удалось", isPresented: Binding(get: { store.problem != nil && !store.writing }, set: { if !$0 { store.dropProblem() } })) {
            Button("ОК") {}
        } message: { Text(store.problem ?? "") }
    }

    private var denied: Bool { store.loaded && !store.open }

    @ViewBuilder private var pages: some View {
        if split {
            NavigationSplitView(columnVisibility: sidebar) {
                PeopleLists(place: $place)
                    #if os(macOS)
                    .navigationSplitViewColumnWidth(min: MacSections.sidebar.min, ideal: MacSections.sidebar.ideal, max: MacSections.sidebar.max)
                    #endif
            } content: {
                PeopleRows(place: place ?? .all, chosen: $chosen, beside: true, open: { chosen = [$0] }, new: { form = PersonForm(in: place ?? .all) })
                    .id(place)
                    #if os(macOS)
                    .macListColumn()
                    .navigationSplitViewColumnWidth(min: MacSections.list.min, ideal: MacSections.list.ideal, max: MacSections.list.max)
                    #else
                    .navigationSplitViewColumnWidth(min: 260, ideal: 310, max: 420)
                    #endif
            } detail: {
                detail.frame(minWidth: 340)
            }
        } else {
            NavigationStack(path: $path) {
                PeopleLists(place: Binding(get: { nil }, set: { if let to = $0 { path.append(.place(to)) } }))
                    .navigationDestination(for: Step.self) { step in
                        switch step {
                        case .place(let p):
                            PeopleRows(place: p, chosen: $chosen, beside: false, open: { path.append(.person($0)) }, new: { form = PersonForm(in: p) })
                        case .person(let id):
                            PersonCard(id: id, close: { if path.last == .person(id) { path.removeLast() } }, other: open)
                                .id(id)
                                #if os(iOS)
                                .modifier(TabBarAway())
                                #endif
                                .grown("person|" + id)
                        }
                    }
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if denied {
            PeopleDenied()
        } else if let id = chosen.first, chosen.count == 1, store.person(id) != nil {
            NavigationStack { PersonCard(id: id, close: { chosen = [] }) }.id(id)
        } else if chosen.count > 1 {
            ContentUnavailableView("Выбрано: \(chosen.count)", systemImage: "person.2")
        } else {
            ContentUnavailableView("Контакт не выбран", systemImage: "person.crop.circle")
        }
    }

    private func open(_ id: String) {
        if split { chosen = [id] } else if path.last != .person(id) { path.append(.person(id)) }
    }

    private func keepPath() {
        #if os(iOS)
        guard sizeClass == .regular else { return }
        #endif
        if split { path = [.place(place ?? .all)] + (chosen.count == 1 ? chosen.map(Step.person) : []) }
    }

    /// No place: the lists themselves.
    private struct Kept: Codable, Equatable { var place: PeoplePlace?, person: String? }

    private var here: Kept {
        if split { return Kept(place: place ?? .all, person: chosen.count == 1 ? chosen.first : nil) }
        var out = Kept()
        for step in path { switch step { case .place(let p): out.place = p; case .person(let id): out.person = id } }
        return out
    }

    /// The list and the card that were open when the section was last left.
    private func comeBack() {
        guard store.loaded, !returned else { return }
        returned = true
        guard store.pendingOpen == nil, !store.wantsNew, path == [.place(.all)], chosen.isEmpty, var to = KeptPlace.read("contacts", Kept.self) else { return }
        switch to.place {
        case .account(let id): if !store.accounts.contains(where: { $0.id == id }) { to.place = .all }
        case .group(let id): if !store.accounts.contains(where: { $0.groups.contains { $0.id == id } }) { to.place = .all }
        case .all, nil: break
        }
        if let id = to.person, store.person(id) == nil { to.person = nil }
        withTransaction(\.disablesAnimations, true) {
            if split {
                place = to.place ?? .all
                if let id = to.person { Task { chosen = [id] } }
            } else { path = (to.place.map { [.place($0)] } ?? []) + (to.person.map { [.person($0)] } ?? []) }
        }
    }

    private func openPending() {
        guard let id = store.pendingOpen, store.loaded, store.person(id) != nil else { return }
        store.pendingOpen = nil
        if split {
            place = .all
            Task { chosen = [id] }
        } else { path = [.place(.all), .person(id)] }
    }
}

extension PeoplePlace {
    var group: String? { if case .group(let id) = self { id } else { nil } }
}

/// Nothing to show: the device's own people are switched off, and no mailbox has any.
private struct PeopleDenied: View {
    var body: some View { OwnPartOff(part: .contacts) { PeopleStore.shared.setDevice(true) } }
}

// MARK: - The lists

private struct PeopleLists: View {
    @Binding var place: PeoplePlace?
    @State private var store = PeopleStore.shared
    @AppStorage("contactsFolded") private var foldedRaw = ""
    @State private var editing = false
    /// The new list being named, by the account it is to be in.
    @State private var adding: String?
    @State private var name = ""
    @State private var renaming: PeopleGroup?
    @State private var newName = ""
    @State private var deleting: PeopleGroup?
    @State private var sharing: PeoplePlace?
    @FocusState private var naming: Bool
    #if os(macOS)
    @Environment(\.sectionShown) private var sectionShown
    #else
    private let sectionShown = true
    #endif

    var body: some View {
        list
            .navigationTitle("Списки")
            .inlineNavigationTitle()
            .toolbar { if sectionShown { toolbar } }
            .alert("Переименовать список", isPresented: $renaming.shown()) {
                TextField("Название списка", text: $newName)
                Button("Отмена", role: .cancel) {}
                Button("Сохранить") { if let g = renaming, let to = newName.trimmed.nonEmpty { store.rename(group: g.id, to) } }
            }
            .alert("Удалить список «\(deleting?.name ?? "")»?", isPresented: $deleting.shown()) {
                Button("Отмена", role: .cancel) {}
                Button("Удалить список", role: .destructive) { if let g = deleting { store.delete(group: g.id); if place == .group(g.id) { place = .all } } }
            } message: { Text("Сами контакты останутся.") }
            .sheet(item: $sharing) { p in PeopleExport(people: store.list(p).map(\.id), name: store.title(p)) }
    }

    @ViewBuilder private var list: some View {
        let rows = List(selection: $place) {
            Section {
                row(.all) { Label { Text("Все контакты") } icon: { Image(systemName: "person.2.fill").foregroundStyle(.primary) } }
                    .contextMenu { uses(.all) }
            }
            ForEach(store.accounts) { a in
                let shown = open(a.id)
                Section(isExpanded: shown) {
                    row(.account(a.id)) { Text("Все: \(a.name)") }.contextMenu { uses(.account(a.id)) }
                    ForEach(a.groups) { g in
                        row(.group(g.id)) { if editing { edited(g) } else { Text(g.name) } }
                            .modifier(PeopleDrop(group: g.id))
                            .contextMenu {
                                uses(.group(g.id))
                                Button { newName = g.name; renaming = g } label: { Label("Переименовать", systemImage: "pencil") }
                                Button(role: .destructive) { deleting = g } label: { Label("Удалить список", systemImage: "trash") }
                            }
                            .swipeActions { Button(role: .destructive) { deleting = g } label: { Label("Удалить", systemImage: "trash") }.tint(.red) }
                    }
                    if adding == a.id {
                        TextField("Название списка", text: $name).focused($naming).submitLabel(.done)
                            .onSubmit(add).onChange(of: naming) { if !naming { add() } }
                    }
                } header: {
                    #if os(iOS)
                    Button { Haptics.play(.selection); withAnimation(Motion.smooth) { shown.wrappedValue.toggle() } } label: {
                        HStack {
                            Text(a.name)
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tint).rotationEffect(.degrees(shown.wrappedValue ? 90 : 0))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    #else
                    Text(a.name)
                    #endif
                }
            }
        }
        #if os(iOS)
        rows.listStyle(.insetGrouped)
        #else
        rows.listStyle(.sidebar)
        #endif
    }

    private func row(_ to: PeoplePlace, @ViewBuilder _ label: () -> some View) -> some View {
        Button { if !editing { Haptics.play(.selection); place = to } } label: {
            HStack {
                label()
                Spacer(minLength: 8)
                if !editing || to.group == nil { Text("\(store.count(to))").foregroundStyle(.secondary).monospacedDigit().contentTransition(.numericText()) }
                #if os(iOS)
                if place == nil && !editing { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary) }
                #endif
            }
            .contentShape(Rectangle())
        }
        #if os(iOS)
        .buttonStyle(.plain)
        .listRowBackground(place == to ? Color.accentColor.opacity(0.16) : nil)
        #else
        .buttonStyle(.plain)
        #endif
        .tag(to)
    }

    /// While editing: the minus, and the name to write over.
    private func edited(_ g: PeopleGroup) -> some View {
        HStack(spacing: 14) {
            Button { deleting = g } label: { Image(systemName: "minus.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .red).font(.title3) }
                .buttonStyle(.plain).accessibilityLabel("Удалить список")
            NameField(name: g.name) { store.rename(group: g.id, $0) }
        }
        .transition(.move(edge: .leading).combined(with: .opacity))
    }

    @ViewBuilder private func uses(_ p: PeoplePlace) -> some View {
        let all = store.list(p), mails = all.compactMap { $0.emails.first?.text }, phones = all.compactMap { $0.phones.first?.text }
        Button { MailStore.shared.compose(to: mails) } label: { Label("Написать всем письмо", systemImage: "envelope") }.disabled(mails.isEmpty || MailStore.shared.accounts.isEmpty)
        Button { PersonDo.message(phones) } label: { Label("Написать всем сообщение", systemImage: "message") }.disabled(phones.isEmpty)
        Button { sharing = p } label: { Label("Экспортировать", systemImage: "square.and.arrow.up") }.disabled(all.isEmpty)
    }

    private func open(_ id: String) -> Binding<Bool> {
        Binding(get: { !foldedRaw.split(separator: "|").contains { $0 == id } }, set: { on in
            var all = Set(foldedRaw.split(separator: "|").map(String.init))
            if on { all.remove(id) } else { all.insert(id) }
            foldedRaw = all.sorted().joined(separator: "|")
        })
    }

    private func start(_ account: String) {
        name = ""
        open(account).wrappedValue = true
        withAnimation(Motion.smooth) { adding = account }
        Task { try? await Task.sleep(for: .milliseconds(150)); naming = true }
    }

    private func add() {
        guard let to = adding else { return }
        withAnimation(Motion.smooth) { adding = nil }
        if let n = name.trimmed.nonEmpty { store.addGroup(n, account: to) }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .topBarLeading) {
            Button(editing ? "Готово" : "Править") { withAnimation(Motion.smooth) { editing.toggle() } }.disabled(store.groups.isEmpty && !editing)
        }
        #endif
        ToolbarItem(placement: .primaryAction) {
            let homes = store.accounts.filter(\.hasGroups)
            if homes.count > 1 {
                Menu { ForEach(homes) { a in Button(a.name) { start(a.id) } } } label: { addLabel }
            } else { Button { if let a = homes.first { start(a.id) } } label: { addLabel }.disabled(homes.isEmpty) }
        }
    }

    @ViewBuilder private var addLabel: some View {
        #if os(iOS)
        Text("Новый список")
        #else
        Label("Новый список", systemImage: "plus")
        #endif
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// A name written over in its row; it is kept when the field is left.
private struct NameField: View {
    let name: String
    let save: (String) -> Void
    @State private var text = ""
    @FocusState private var here: Bool

    var body: some View {
        TextField("Название списка", text: $text).focused($here).submitLabel(.done)
            .onAppear { text = name }
            .onSubmit(keep).onChange(of: here) { if !here { keep() } }.onDisappear(perform: keep)
    }

    private func keep() { if let t = text.trimmed.nonEmpty, t != name { save(t) } }
}

/// People dropped on a list become its members.
private struct PeopleDrop: ViewModifier {
    let group: String
    @State private var over = false

    func body(content: Content) -> some View {
        content.dropDestination(for: PersonDrag.self) { all, _ in
            let ids = all.map(\.id).filter { PeopleStore.shared.person($0) != nil && !MailPeople.owns($0) }
            PeopleStore.shared.add(ids, to: group)
            return !ids.isEmpty
        } isTargeted: { over = $0 }
            .background(over ? Color.accentColor.opacity(0.18) : .clear, in: .rect(cornerRadius: 8))
    }
}

/// A person on the way to a list here, or as a card to another app.
struct PersonDrag: Codable, Transferable {
    let id: String
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "com.skaymer.gryonixmail.person")).visibility(.ownProcess)
        DataRepresentation(exportedContentType: .vCard) { PersonVCard.data([$0.id]) }.suggestedFileName { $0.name + ".vcf" }
    }
}

// MARK: - The people

struct PeopleRows: View {
    @Environment(\.growRoom) private var growRoom
    let place: PeoplePlace
    @Binding var chosen: Set<String>
    /// The card opens beside the list.
    let beside: Bool
    let open: (String) -> Void
    let new: () -> Void
    @State private var store = PeopleStore.shared
    @State private var deleting: Set<String> = []
    @State private var sharing: PersonShare?
    @State private var choosing = false
    @State private var more = false
    @State private var listing: Set<String>?
    #if os(macOS)
    @Environment(\.sectionShown) private var sectionShown
    #else
    private let sectionShown = true
    #endif
    @AppStorage(PeopleSettings.sortKey) private var sortRaw = ""
    @AppStorage(PeopleSettings.nameKey) private var nameRaw = ""

    private var query: String { store.query.trimmed }

    var body: some View {
        let all = store.list(place, words: query)
        content(all)
            .overlay {
                if store.loaded && all.isEmpty {
                    if query.isEmpty { ContentUnavailableView("Нет контактов", systemImage: "person.crop.circle") } else { ContentUnavailableView.search(text: query) }
                }
            }
            .navigationTitle(store.title(place))
            #if os(macOS)
            .macKeys("contacts", [chosen, Set(all.map(\.id))]) {
                var a = MacKeys.Actions()
                if !chosen.isEmpty { a.delete = { deleting = chosen.filter(ContactsMail.shared.canChange) } }
                a.selectAll = { chosen = Set(all.map(\.id)) }
                return a
            }
            #endif
            .toolbar {
                if sectionShown {
                    #if os(macOS)
                    ToolbarItemGroup(placement: .primaryAction) { PeopleMenu(place: place) }
                    BarSpace(.fixed, placement: .primaryAction)
                    #else
                    ToolbarItem(placement: .primaryAction) { PeopleMenu(place: place) }
                    #endif
                    ToolbarItem(placement: .primaryAction) {
                        Button { Haptics.play(.tap); if place.group == nil { Grow.touch("person.new"); new() } else { choosing = true } } label: { Label("Добавить контакт", systemImage: "plus") }
                            .accessibilityIdentifier("contact.new")
                    }
                    #if os(iOS)
                    .growsButton("person.new", growRoom)
                    #endif
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: Bindable(store).query, prompt: "Поиск")
            .contactAccessPicker(isPresented: $more) { _ in store.again() }
            #endif
            .sheet(isPresented: $choosing) { if let g = place.group { PeopleChoice(group: g, new: new) } }
            .sheet(item: $sharing) { PeopleExport(people: $0.ids, name: $0.name) }
            .sheet(isPresented: $listing.shown()) { PeopleListChoice(people: listing ?? []) }
            .alert(deleting.count > 1 ? "Удалить контакты: \(deleting.count)?" : "Удалить контакт «\(deleting.first.flatMap(store.person)?.title ?? "")»?",
                                isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } })) {
                Button("Отмена", role: .cancel) {}
                Button("Удалить контакт", role: .destructive) { store.delete(deleting); chosen.subtract(deleting) }
            }
    }

    private func content(_ all: [PersonItem]) -> some View {
        let me = place == .all && query.isEmpty ? store.myID.flatMap(store.person) : nil
        return List(selection: beside ? $chosen : .constant([])) {
            if store.limited {
                Section {
                    Button { more = true } label: { Label("Показаны только выбранные контакты. Добавить другие…", systemImage: "person.crop.circle.badge.plus").font(.subheadline) }
                }
                .listRowSeparator(.hidden)
            }
            if let me { Section { myCard(me) } }
            ForEach(query.isEmpty ? store.letters(all) : store.found(all, query)) { l in
                Section {
                    ForEach(l.people) { p in
                        row(p)
                            .modifier(PersonSpacing(first: p.id == l.people.first?.id, last: p.id == l.people.last?.id))
                    }
                } header: { PersonLetter(l.id) }
                    .sideLetter(l.id)
            }
        }
        .listStyle(.plain)
        .refreshable { await ContactsMail.shared.syncAll() }
        #if os(iOS)
        .sideLetters(query.isEmpty && !all.isEmpty)
        .listSectionSpacing(0)
        .scrollDismissesKeyboard(.immediately)
        #endif
        .contextMenu(forSelectionType: String.self) { ids in if beside { menu(ids) } }
        #if os(macOS)
        .onDeleteCommand { deleting = chosen.filter(ContactsMail.shared.canChange) }
        #endif
    }

    private func myCard(_ me: PersonItem) -> some View {
        Button { open(me.id) } label: {
            HStack(spacing: 12) {
                PersonAvatar(person: me, size: 60)
                VStack(alignment: .leading, spacing: 2) {
                    Text(me.title).font(.title3.weight(.semibold))
                    Text("Моя карточка").font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).listRowSeparator(.hidden)
        .contextMenu { if !beside { menu([me.id]) } }
    }

    @ViewBuilder private func row(_ p: PersonItem) -> some View {
        let label = PersonRow(person: p).draggable(PersonDrag(id: p.id, name: p.title))
        if beside { label.tag(p.id) } else {
            Button { open(p.id) } label: { label.grows("person|" + p.id) }.buttonStyle(.plain)
                .contextMenu { menu([p.id]) }
                .swipeActions(edge: .trailing) {
                    if ContactsMail.shared.canChange(p.id) {
                        // The picture alone: with a word under it the system makes the button lower than the row.
                        Button(role: .destructive) { deleting = [p.id] } label: { Image(systemName: "trash") }.tint(.red).accessibilityLabel("Удалить")
                    }
                }
                .swipeActions(edge: .leading) {
                    if let a = p.emails.first?.text { Button { MailStore.shared.compose(to: [a]) } label: { Label("Написать", systemImage: "envelope") }.tint(.blue) }
                }
        }
    }

    @ViewBuilder private func menu(_ ids: Set<String>) -> some View {
        let all = ids.compactMap(store.person)
        if let p = all.first, all.count == 1 {
            values("Сообщение", "message", p.phones) { PersonDo.message([$0]) }
            values("Позвонить", "phone", p.phones) { PersonDo.call($0) }
            values("\(PersonWords.mail)", "envelope", p.emails) { MailStore.shared.compose(to: [$0]) }
            Divider()
            Button { PersonDo.copy(p) } label: { Label("Скопировать", systemImage: "doc.on.doc") }
        } else if all.count > 1 {
            let mails = all.compactMap { $0.emails.first?.text }
            Button { MailStore.shared.compose(to: mails) } label: { Label(PersonWords.mail, systemImage: "envelope") }.disabled(mails.isEmpty)
        }
        if !all.isEmpty {
            Button { sharing = PersonShare(ids: all.map(\.id), name: all.count == 1 ? all[0].title : String(localized: "Контакты")) } label: { Label("Поделиться", systemImage: "square.and.arrow.up") }
            if let p = all.first, all.count == 1, p.id != store.myID {
                Button { Haptics.play(.success); withAnimation(Motion.smooth) { store.myID = p.id } } label: { Label("Сделать моей карточкой", systemImage: "person.crop.circle") }
            }
            Divider()
            if !store.groups.isEmpty, !ids.contains(where: MailPeople.owns) { Button { listing = ids } label: { Label("Добавить в список…", systemImage: "text.badge.plus") } }
            if let g = place.group { Button { withAnimation(Motion.smooth) { store.remove(ids, from: g) } } label: { Label("Удалить из списка", systemImage: "text.badge.minus") } }
            if ids.allSatisfy(ContactsMail.shared.canChange) { Button(role: .destructive) { deleting = ids } label: { Label("Удалить контакт", systemImage: "trash") } }
        }
    }

    @ViewBuilder private func values(_ title: LocalizedStringKey, _ symbol: String, _ all: [PersonItem.Value], _ run: @escaping (String) -> Void) -> some View {
        Menu {
            ForEach(PersonLabels.byUse(all), id: \.self) { v in
                Button { run(v.text) } label: { if v.label.isEmpty { Text(v.text) } else { Text(v.label); Text(v.text) } }
            }
        } label: { Label(title, systemImage: symbol) }
            .disabled(all.isEmpty)
    }
}

/// A letter of the list with the thin line under it.
private struct PersonLetter: View {
    let letter: String
    init(_ letter: String) { self.letter = letter }

    var body: some View {
        #if os(iOS)
        VStack(alignment: .leading, spacing: 9) {
            Text(letter).font(.subheadline).foregroundStyle(Color(.secondaryLabel)).padding(.leading, 18)
            Rectangle().fill(Color(.separator)).frame(height: 0.5).padding(.leading, 18).padding(.trailing, 16)
        }
        .padding(.top, 10)
        .listRowInsets(EdgeInsets())
        #else
        Text(letter)
        #endif
    }
}

/// The distances of Apple's list; the line under a letter stands for the outer ones of its people.
private struct PersonSpacing: ViewModifier {
    let first: Bool, last: Bool

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .listRowInsets(EdgeInsets(top: 10, leading: 18, bottom: 10, trailing: 16))
            .listRowSeparator(.hidden, edges: first ? .top : [])
            .listRowSeparator(.hidden, edges: last ? .bottom : [])
        #else
        content
        #endif
    }
}

struct PersonRow: View {
    let person: PersonItem
    @AppStorage(PeopleSettings.photosKey) private var photos = true
    #if os(macOS)
    private let size: CGFloat = 32
    #else
    private let size: CGFloat = 45
    #endif

    var body: some View {
        HStack(spacing: 10) {
            if photos { PersonAvatar(person: person, size: size) }
            VStack(alignment: .leading, spacing: 3) {
                Text(person.title).fontWeight(.semibold).lineLimit(1)
                if !person.detail.isEmpty { Text(person.detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: size)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        #if os(iOS)
        .alignmentGuide(.listRowSeparatorLeading) { _ in photos ? size + 10 : 0 }
        #endif
    }
}

// MARK: - Choosing

/// People for a list, as "Add contacts to …": those in it already stand there grey.
private struct PeopleChoice: View {
    let group: String
    let new: () -> Void
    @State private var store = PeopleStore.shared
    @State private var words = ""
    @State private var picked: Set<String> = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let inside = store.group(group)?.members ?? []
        NavigationStack {
            List {
                if words.isEmpty {
                    Button { dismiss(); Task { try? await Task.sleep(for: .milliseconds(400)); new() } } label: { Label("Новый контакт", systemImage: "person.crop.circle.badge.plus") }
                }
                ForEach(store.letters(store.list(.all, words: words).filter { !MailPeople.owns($0.id) })) { l in
                    Section {
                        ForEach(l.people) { p in
                            let there = inside.contains(p.id)
                            Button {
                                Haptics.play(.selection)
                                picked.formSymmetricDifference([p.id])
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: there || picked.contains(p.id) ? "checkmark.circle.fill" : "circle").font(.title2)
                                        .foregroundStyle(there ? AnyShapeStyle(.tertiary) : picked.contains(p.id) ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                                        .contentTransition(.symbolEffect(.replace))
                                    PersonRow(person: p)
                                }
                            }
                            .buttonStyle(.plain).disabled(there).opacity(there ? 0.5 : 1)
                            .listRowBackground(Color.clear).modifier(PersonSpacing(first: p.id == l.people.first?.id, last: p.id == l.people.last?.id))
                        }
                    } header: { PersonLetter(l.id) }
                }
            }
            .listStyle(.plain)
            #if os(iOS)
            .listSectionSpacing(0)
            #endif
            .searchable(text: $words, prompt: "Поиск")
            .navigationTitle("Добавить в «\(store.group(group)?.name ?? "")»")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { CancelButton { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { ConfirmButton { store.add(picked, to: group); dismiss() }.disabled(picked.isEmpty) }
            }
        }
        #if os(macOS)
        .frame(width: 420, height: 560)
        #endif
    }
}

/// One person out of all.
struct PersonPick: View {
    let without: String?
    var fits: (PersonItem) -> Bool = { _ in true }
    let pick: (PersonItem) -> Void
    @State private var store = PeopleStore.shared
    @State private var words = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.letters(store.list(.all, words: words).filter { $0.id != without && fits($0) })) { l in
                    Section {
                        ForEach(l.people) { p in
                            Button { Haptics.play(.selection); pick(p); dismiss() } label: { PersonRow(person: p) }
                                .buttonStyle(.plain)
                                .listRowBackground(Color.clear).modifier(PersonSpacing(first: p.id == l.people.first?.id, last: p.id == l.people.last?.id))
                        }
                    } header: { PersonLetter(l.id) }
                }
            }
            .listStyle(.plain)
            #if os(iOS)
            .listSectionSpacing(0)
            #endif
            .searchable(text: $words, prompt: "Поиск")
            .task { await store.load() }
            .navigationTitle("Контакты")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { CancelButton { dismiss() } } }
        }
        #if os(macOS)
        .frame(width: 420, height: 560)
        #endif
    }
}

/// The lists a person is to go into.
struct PeopleListChoice: View {
    let people: Set<String>
    @State private var store = PeopleStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.accounts.filter { !$0.groups.isEmpty }) { a in
                    Section(a.name) {
                        ForEach(a.groups) { g in
                            let there = people.isSubset(of: g.members)
                            Button { store.add(people, to: g.id); Haptics.play(.success); dismiss() } label: {
                                HStack { Text(g.name); Spacer(); if there { Image(systemName: "checkmark").foregroundStyle(.secondary) } }.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).disabled(there)
                        }
                    }
                }
            }
            .navigationTitle("Добавить в список")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { CancelButton { dismiss() } } }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(width: 320, height: 360)
        #endif
    }
}
