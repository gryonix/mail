import AppIntents
import SwiftUI
import UniformTypeIdentifiers

/// One list, or a smart list, as Apple's Reminders draws it: the name large in the list's colour, plain
/// rows with round boxes, a row that turns into a card while it is typed in (with the date, time, repeat,
/// place and flag chips under it), and the floating plus in the list's colour.
struct ReminderListPage: View {
    let target: ReminderTarget
    let editList: (ReminderListEditing) -> Void

    @State private var importingInto: String?
    @State private var importing = false
    @State private var importResult: String?
    @State private var model = RemindersStore.shared
    /// The row being typed in: a copy of a reminder, or a new one.
    @State private var editing: Reminder?
    @State private var past = PastField()
    @State private var editingOriginal: Reminder?
    /// Where a new row goes: the section it was started in.
    @State private var newRowSection: String?
    @State private var detail: Reminder?
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var confirmDeleteList = false
    @State private var extras = ReminderExtras.shared
    /// The section being named: a new one ("" id) or one being renamed.
    @State private var namingSection: (id: String, title: String)?
    @State private var managingSections = false
    @State private var confirmClear = false
    @FocusState private var focus: ReminderField?

    private var list: ReminderList? {
        if case .list(let id) = target { return model.list(id) }
        return nil
    }

    private var title: String {
        switch target {
        case .smart(let s): s.title
        case .list: list?.title ?? ""
        case .deleted: String(localized: "Недавно удалённые")
        }
    }

    private var tint: Color {
        switch target {
        case .smart(let s): s.titleColor
        case .list: list?.color ?? .blue
        case .deleted: .secondary
        }
    }

    /// Where new reminders of this page go: the list itself, or for a smart list the default one.
    private var home: ReminderList? {
        if case .list = target { return list?.writable == true ? list : nil }
        if case .smart(.completed) = target { return nil }
        return model.defaultList
    }

    #if os(macOS)
    @Environment(\.sectionShown) private var sectionShown
    #else
    private let sectionShown = true
    #endif

    private var sort: ReminderSort { model.sort(for: target.key) }

    private var showsColumns: Bool { list.map { extras.viewsAsColumns($0.id) } ?? false }

    private var page: some View {
        Group {
            if showsColumns { columnsView } else { listView }
        }
        #if os(macOS)
        .macKeys("reminders", keysDependOn) {
            var a = MacKeys.Actions()
            if selecting { if !selected.isEmpty { a.delete = { deleteSelected() } } }
            else if let r = editing, !r.isNew { a.delete = { editing = nil; editingOriginal = nil; model.delete(r) } }
            a.selectAll = { commit(); selecting = true; selected = Set(sections.flatMap { $0.rows.map(\.reminder.id) }) }
            a.print = { ReminderPrinter.print(title: title, rows: sections.flatMap { $0.rows.map(\.reminder) }) }
            if home != nil { a.new = { selecting = false; selected = []; startNew(in: nil) } }
            return a
        }
        #endif
    }

    #if os(macOS)
    private var keysDependOn: [String] {
        var out = [target.key, selecting ? "1" : "", editing?.id ?? "", home?.id ?? ""]
        out += selected.sorted()
        return out
    }
    #endif

    var body: some View {
        page
        .background(.background)
        .overlay { if !showsColumns { emptyNote } }
        .pastCard(past, title: "Из прошлых напоминаний", query: editing?.title ?? "", choices: pastChoices)
        .overlay(alignment: .bottomLeading) {
            if home != nil && editing == nil && !selecting {
                AddReminderButton(color: tint) { startNew(in: nil) }.floatingPlus()
            }
        }
        .safeAreaInset(edge: .bottom) { if selecting { selectionBar } }
        .navigationTitle(platformTitle)
        .inlineNavigationTitle()
        .handoff(section: "reminders", title: String(localized: "Напоминания"), id: target.handoffID, name: list?.title ?? "")
        .toolbar { if sectionShown { toolbar } }
        .sheet(item: $detail) { r in ReminderEditorSheet(draft: r) { detail = nil }.onScreen(SiriScreen.reminder(r.isNew ? "" : r.id)).grown(Grow.reminder(r)) }
        .confirmationDialog(String(localized: "Удалить «\(title)»?"), isPresented: $confirmDeleteList, titleVisibility: .visible) {
            Button("Удалить список", role: .destructive) {
                guard let list else { return }
                Task { if let m = await model.delete(list) { model.notice = m } }
            }
        } message: { Text("Все напоминания этого списка будут удалены.") }
        .sheet(isPresented: $managingSections) { if let list { ReminderSectionsSheet(listKey: list.id, columns: showsColumns) } }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.calendarEvent, .data], allowsMultipleSelection: false) { result in
            let key = importingInto
            guard case .success(let urls) = result, let url = urls.first else { return }
            Task {
                let r = await IcsTransfer.importFile(url, calendarID: IcsTransfer.importCalendarID, listKey: key)
                importResult = r.summary
            }
        }
        .alert("Импорт", isPresented: Binding(get: { importResult != nil }, set: { if !$0 { importResult = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importResult ?? "")
        }
        .confirmationDialog("Очистить выполненные", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Старше месяца", role: .destructive) { clearCompleted(olderThan: 30) }
            Button("Старше полугода", role: .destructive) { clearCompleted(olderThan: 182) }
            Button("Старше года", role: .destructive) { clearCompleted(olderThan: 365) }
            Button("Все выполненные", role: .destructive) { clearCompleted(olderThan: 0) }
        }
        .alert(namingSection?.id == "" ? "Новый раздел" : "Переименовать раздел", isPresented: Binding(
            get: { namingSection != nil }, set: { if !$0 { namingSection = nil } })) {
            TextField("Название", text: Binding(get: { namingSection?.title ?? "" }, set: { namingSection?.title = $0 }))
            Button("Готово") { finishNamingSection() }
            Button("Отмена", role: .cancel) { namingSection = nil }
        }
        .task(id: model.loaded) { takeRequests() }
        .onChange(of: model.newRowRequest) { _, _ in takeRequests() }
        .onChange(of: model.detailRequest) { _, _ in takeRequests() }
        .onDisappear { commit() }
        .animation(.smooth(duration: 0.3), value: model.items.map(\.id))
        .animation(.smooth(duration: 0.3), value: model.lingering)
        .animation(.smooth(duration: 0.25), value: editing?.id)
    }

    private var listView: some View {
        ScrollViewReader { reader in
            List {
                Text(title)
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(tint)
                    .lineLimit(2)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 6, trailing: 20))
                    .listRowBackground(Color.clear)
                if target == .smart(.completed) {
                    let n = model.count(.completed)
                    HStack(spacing: 6) {
                        Text("Выполнено: \(n)").foregroundStyle(.secondary)
                        if n > 0 {
                            Text("•").foregroundStyle(.secondary)
                            Button("Очистить") { confirmClear = true }.buttonStyle(.plain).foregroundStyle(.blue)
                        }
                    }
                    .font(.title3)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 8, trailing: 20))
                    .listRowBackground(Color.clear)
                }
                ForEach(sections) { section in
                    if let header = section.header {
                        headerRow(header, section: section)
                    }
                    ForEach(section.rows, id: \.reminder.id) { row in
                        rowView(row.reminder, level: row.level)
                    }
                    .onMove(perform: canMove ? { from, to in model.reorder(section.rows.map(\.reminder), from: from, to: to) } : nil)
                    if section.id == (newRowSection ?? sections.last?.id), let draft = editing, draft.isNew {
                        editCard(draft).id(Self.newCard)
                    } else if section.placeholder, home != nil {
                        // Apple's empty round box at the end of a section: a tap starts a reminder there.
                        Image(systemName: "circle.dotted").font(.system(size: 24)).foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture { startNew(in: section) }
                            .listRowInsets(EdgeInsets(top: 9, leading: 20, bottom: 9, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }
                }
                if sections.isEmpty, let draft = editing, draft.isNew {
                    editCard(draft).id(Self.newCard)
                }
                // The empty room under the rows: a tap there starts a new reminder, as in Apple's app.
                Color.clear
                    .frame(height: 260)
                    .contentShape(Rectangle())
                    .onTapGesture { tapBelow() }
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 10)
            #if os(iOS)
            // The keyboard stays while row follows row, so nothing else brings the next one out from under it.
            .onChange(of: editing?.id) { showNewCard(reader) }
            .onChange(of: model.items.count) { showNewCard(reader) }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in showNewCard(reader) }
            #endif
        }
    }

    private static let newCard = "newReminderCard"

    private func showNewCard(_ reader: ScrollViewProxy) {
        guard editing?.isNew == true else { return }
        withAnimation(.smooth(duration: 0.3)) { reader.scrollTo(Self.newCard) }
    }

    /// The Mac's window bar shows the name; on the iPhone it is drawn large in the page.
    private var platformTitle: String {
        #if os(macOS)
        title
        #else
        ""
        #endif
    }

    private var canMove: Bool {
        if case .list = target { return sort == .manual && editing == nil && !selecting }
        return false
    }

    // MARK: Sections

    /// A part of the page: a day of Scheduled, a list of All, or the whole list.
    private struct RowSection: Identifiable {
        enum Header { case day(String, String?, big: Bool), month(String), list(ReminderList), plain(String), user(String) }
        let id: String
        var header: Header?
        var rows: [(reminder: Reminder, level: Int)]
        /// The day a new row started here gets.
        var day: Date?
        /// A section of the person's own: ends with an empty round box to start a reminder in.
        var placeholder = false
        var collapsed = false
    }

    private var sections: [RowSection] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: .now)
        switch target {
        case .list:
            guard let list else { return [] }
            let rows = model.rows(in: list)
            return listSections(list, rows)
        case .smart(let smart):
            let shown = model.items.filter { smart.contains($0) || model.lingering.contains($0.id) }
            let sorted = sort.sorted(shown)
            switch smart {
            case .today:
                let past = sorted.filter { ($0.due ?? .now) < today }
                let now = sorted.filter { !past.contains($0) }
                if past.isEmpty { return [RowSection(id: "today", rows: now.map { ($0, 0) }, day: today)] }
                return [RowSection(id: "past", header: .plain(String(localized: "Просрочено")), rows: past.map { ($0, 0) }),
                        RowSection(id: "today", header: .plain(String(localized: "Сегодня")), rows: now.map { ($0, 0) }, day: today)]
            case .scheduled:
                return scheduled(sorted, today: today)
            case .completed:
                return completedSections(shown)
            case .all, .assigned:
                return model.orderedLists.compactMap { l in
                    let mine = sorted.filter { $0.listKey == l.id }
                    if mine.isEmpty { return nil }
                    return RowSection(id: l.id, header: .list(l), rows: smart == .all ? model.ordered(mine) : mine.map { ($0, 0) })
                }
            case .flagged, .urgent:
                return [RowSection(id: smart.rawValue, rows: sorted.map { ($0, 0) })]
            }
        case .deleted:
            return []
        }
    }

    /// Scheduled as Apple lays it out: past due, today, tomorrow, the next five days, the rest of the
    /// month, then a section per month for a year, and later.
    private func scheduled(_ items: [Reminder], today: Date) -> [RowSection] {
        let cal = Calendar.current
        let byDue = items.sorted { ($0.due ?? .distantFuture) < ($1.due ?? .distantFuture) }
        var out: [RowSection] = []
        let past = byDue.filter { ($0.due ?? .now) < today }
        if !past.isEmpty { out.append(RowSection(id: "past", header: .plain(String(localized: "Просрочено")), rows: past.map { ($0, 0) })) }
        for offset in 0..<7 {
            let day = cal.date(byAdding: .day, value: offset, to: today) ?? today
            let next = cal.date(byAdding: .day, value: 1, to: day) ?? day
            let rows = byDue.filter { ($0.due ?? .distantPast) >= day && ($0.due ?? .distantPast) < next }
            let name: String, rest: String?
            switch offset {
            case 0: (name, rest) = (String(localized: "Сегодня"), nil)
            case 1: (name, rest) = (String(localized: "Завтра"), nil)
            default: (name, rest) = (day.formatted(.dateTime.weekday(.abbreviated)), day.formatted(.dateTime.day().month(.abbreviated)))
            }
            out.append(RowSection(id: "d\(offset)", header: .day(name, rest, big: offset == 0), rows: rows.map { ($0, 0) }, day: day))
        }
        let week = cal.date(byAdding: .day, value: 7, to: today) ?? today
        let monthStart = cal.dateInterval(of: .month, for: today)?.start ?? today
        let nextMonth = cal.date(byAdding: .month, value: 1, to: monthStart) ?? today
        if week < nextMonth {
            let rows = byDue.filter { ($0.due ?? .distantPast) >= week && ($0.due ?? .distantPast) < nextMonth }
            out.append(RowSection(id: "rest", header: .month(String(localized: "Остаток месяца")), rows: rows.map { ($0, 0) }, day: week))
        }
        var start = max(week, nextMonth)
        for _ in 0..<12 {
            let m = cal.dateInterval(of: .month, for: start)?.start ?? start
            let end = cal.date(byAdding: .month, value: 1, to: m) ?? m
            let rows = byDue.filter { ($0.due ?? .distantPast) >= start && ($0.due ?? .distantPast) < end }
            out.append(RowSection(id: "m\(Int(m.timeIntervalSince1970))", header: .month(m.formatted(.dateTime.month(.wide).year())),
                                  rows: rows.map { ($0, 0) }, day: m < week ? week : m))
            start = end
        }
        let later = byDue.filter { ($0.due ?? .distantPast) >= start }
        if !later.isEmpty { out.append(RowSection(id: "later", header: .month(String(localized: "Позже")), rows: later.map { ($0, 0) })) }
        return out
    }

    @ViewBuilder private func headerRow(_ header: RowSection.Header, section: RowSection) -> some View {
        let filled = !section.rows.isEmpty
        Group {
            switch header {
            case .day(let name, let rest, let big):
                HStack(spacing: 4) {
                    Text(name).font(big ? .title3.weight(.bold) : .subheadline.weight(.bold))
                    if let rest { Text(rest).font(.subheadline) }
                }
                .foregroundStyle(big || filled ? Color.primary : Color.secondary)
            case .month(let name):
                Text(name).font(.title2.weight(.semibold)).foregroundStyle(filled ? Color.primary : Color.secondary)
            case .list(let l):
                Text(l.title).font(.title3.weight(.bold)).foregroundStyle(l.color)
            case .plain(let name):
                Text(name).font(.title3.weight(.bold)).foregroundStyle(.primary)
            case .user(let name):
                HStack {
                    Text(name).font(.title2.weight(.bold))
                        .foregroundStyle(section.id == "others" ? Color.secondary : Color.primary)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.body.weight(.semibold))
                        .rotationEffect(.degrees(section.collapsed ? -90 : 0))
                        .padding(8).contentShape(Rectangle())
                        .onTapGesture { withAnimation(.smooth(duration: 0.25)) { extras.toggleCollapsed(section.id) } }
                }
                .contextMenu {
                    if section.id != "others", let list {
                        Button { namingSection = (section.id, name) } label: { Label("Переименовать", systemImage: "pencil") }
                        if extras.canMove(list.id, section.id, by: -1) {
                            Button { withAnimation { extras.moveSection(list.id, section.id, by: -1) } } label: { Label("Выше", systemImage: "arrow.up") }
                        }
                        if extras.canMove(list.id, section.id, by: 1) {
                            Button { withAnimation { extras.moveSection(list.id, section.id, by: 1) } } label: { Label("Ниже", systemImage: "arrow.down") }
                        }
                        Button(role: .destructive) { extras.deleteSection(list.id, section.id) } label: { Label("Удалить раздел", systemImage: "trash") }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { if home != nil, section.day != nil || section.placeholder { startNew(in: section) } }
        .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 4, trailing: 20))
        .listRowBackground(Color.clear)
    }

    // MARK: Rows

    @ViewBuilder private func rowView(_ r: Reminder, level: Int) -> some View {
        let color = model.list(r.listKey)?.color ?? tint
        if editing?.id == r.id, let draft = editing {
            editCard(draft)
        } else {
            ReminderRowView(reminder: r, tint: color, showList: list == nil, selecting: selecting, selected: selected.contains(r.id),
                            onInfo: { commit(); detail = r }, onTap: { tap(r) })
                .padding(.leading, CGFloat(level) * 34)
                .listRowInsets(EdgeInsets(top: 9, leading: 20, bottom: 9, trailing: 16))
                .listRowBackground(Color.clear)
                .alignmentGuide(.listRowSeparatorLeading) { _ in 56 + CGFloat(level) * 34 }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) { Haptics.play(.weighty); model.delete(r) } label: { Label("Удалить", systemImage: "trash") }
                    Button { model.toggleFlag(r) } label: { Label(r.flagged ? "Снять флажок" : "Флажок", systemImage: r.flagged ? "flag.slash" : "flag") }
                        .tint(.orange)
                    Button { commit(); detail = r } label: { Label("Подробнее", systemImage: "info") }.tint(.gray)
                }
                .contextMenu {
                    Button { commit(); detail = r } label: { Label("Подробнее", systemImage: "info.circle") }
                    if !r.completed {
                        Button { SnoozeDesk.shared.open = SnoozeTarget(r) } label: { Label("Отложить", systemImage: "timer") }
                    }
                    Button { model.toggleFlag(r) } label: { Label(r.flagged ? "Снять флажок" : "Флажок", systemImage: "flag") }
                    Button { model.toggle(r) } label: {
                        Label(r.completed ? "Отметить как невыполненное" : "Отметить как выполненное", systemImage: "checkmark.circle")
                    }
                    if let list, !extras.sections(list.id).isEmpty {
                        Menu {
                            ForEach(extras.sections(list.id)) { s in
                                Button(s.title) { withAnimation { extras.place(r.id, in: s.id) } }
                            }
                            Button("Без раздела") { withAnimation { extras.place(r.id, in: nil) } }
                        } label: { Label("Раздел", systemImage: "list.bullet.indent") }
                    }
                    Button { model.setUrgent(r, !extras.isUrgent(r.id)) } label: {
                        Label(extras.isUrgent(r.id) ? "Не срочно" : "Срочно", systemImage: "alarm")
                    }
                    Divider()
                    Button(role: .destructive) { model.delete(r) } label: { Label("Удалить", systemImage: "trash") }
                }
        }
    }

    /// The new one stays in the list it is written in.
    private var pastChoices: [PastChoice] {
        guard let editing else { return [] }
        return model.pastChoices(for: editing, field: past, list: false) { new in
            if self.editing?.id == new.id { self.editing = new }
        }
    }

    private func editCard(_ draft: Reminder) -> some View {
        let color = model.list(draft.listKey)?.color ?? tint
        return ReminderEditCard(
            draft: Binding(get: { editing ?? draft }, set: { new in if editing?.id == new.id { editing = new } }),
            tint: color, focus: $focus,
            onInfo: {
                let d = editing ?? draft
                editing = nil
                detail = d
            },
            onSubmit: {
                let wasNew = editing?.isNew == true && !(editing?.title.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
                let section = newRowSection
                commit()
                if wasNew { startNew(in: sections.first { $0.id == section }) }
            })
            .pastField(past)
            .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
    }

    @ViewBuilder private var emptyNote: some View {
        if sections.allSatisfy({ $0.rows.isEmpty }) && editing == nil {
            let shownHeaders = sections.contains { $0.header != nil }
            if !shownHeaders {
                Text(list.map { model.allDone(in: $0) } == true ? "Все напоминания выполнены" : "Нет напоминаний")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
    }

    private func deleteSelected() {
        for id in selected { if let r = model.reminder(id: id) { model.delete(r) } }
        selected = []; selecting = false
    }

    private var selectionBar: some View {
        HStack {
            Button {
                for id in selected { if let r = model.reminder(id: id), !r.completed { model.toggle(r) } }
                selected = []; selecting = false
            } label: { Label("Выполнено", systemImage: "checkmark.circle") }
            .disabled(selected.isEmpty)
            Spacer()
            Button(role: .destructive) { deleteSelected() } label: { Label("Удалить", systemImage: "trash") }
            .disabled(selected.isEmpty)
        }
        .labelStyle(.titleAndIcon)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frosted(.regular, in: .capsule)
        .padding(.horizontal, 16)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if selecting {
            ToolbarItem(placement: .primaryAction) {
                ConfirmButton { selecting = false; selected = [] }.accessibilityLabel("Готово")
            }
        } else if editing != nil {
            ToolbarItem(placement: .primaryAction) { menu }
            BarSpace(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                ConfirmButton { commit(); focus = nil }.tint(tint).accessibilityLabel("Готово")
            }
        } else {
            #if os(macOS)
            // What is used often has a button of its own; the rest is in the menu.
            ToolbarItemGroup(placement: .primaryAction) {
                if let list { columnsButton(list) }
                if target != .smart(.completed) { sortMenu.menuIndicator(.hidden) }
                if let list { completedButton(list) }
            }
            BarSpace(.fixed, placement: .primaryAction)
            ToolbarItemGroup(placement: .primaryAction) {
                if let list { infoButton(list) }
                Button { commit(); selecting = true } label: { Label("Выбрать напоминания", systemImage: "checkmark.circle") }
            }
            BarSpace(.fixed, placement: .primaryAction)
            #endif
            ToolbarItemGroup(placement: .primaryAction) {
                menu
            }
        }
    }

    private func columnsButton(_ list: ReminderList) -> some View {
        Button { withAnimation { extras.setColumns(list.id, !showsColumns) } } label: {
            Label(showsColumns ? "Показать списком" : "Показать колонками", systemImage: showsColumns ? "list.bullet" : "rectangle.split.3x1")
        }
    }

    private func infoButton(_ list: ReminderList) -> some View {
        Button { editList(.edit(list)) } label: { Label("Показать информацию о списке", systemImage: "info.circle") }
    }

    private func completedButton(_ list: ReminderList) -> some View {
        let shown = model.completedShown.contains(list.id)
        return Button {
            if shown { model.completedShown.remove(list.id) } else { model.completedShown.insert(list.id) }
        } label: { Label(shown ? "Скрыть выполненные" : "Показать выполненные", systemImage: shown ? "eye.slash" : "eye") }
    }

    private var sortMenu: some View {
        Menu {
            Picker("Сортировка", selection: Binding(get: { sort }, set: { model.sorts[target.key] = $0 })) {
                ForEach(list == nil ? ReminderSort.allCases.filter { $0 != .manual } : ReminderSort.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            Label("Сортировка", systemImage: "arrow.up.arrow.down")
            Text(sort.title)
        }
    }

    private var menu: some View {
        Menu {
            #if os(iOS)
            if let list {
                columnsButton(list)
                Divider()
                infoButton(list)
                Button { editList(.share(list)) } label: { Label("Поделиться списком", systemImage: "person.crop.circle.badge.plus") }
            }
            Button { commit(); selecting = true } label: { Label("Выбрать напоминания", systemImage: "checkmark.circle") }
            #endif
            if let list {
                Button { managingSections = true } label: {
                    Label(showsColumns ? "Управление колонками" : "Управление разделами", systemImage: "list.bullet.indent")
                }
                Button { autoCategorize(list) } label: { Label("Распределить автоматически", systemImage: "wand.and.sparkles") }
            }
            #if os(iOS)
            if target != .smart(.completed) { sortMenu }
            #endif
            if let list {
                #if os(iOS)
                completedButton(list)
                #endif
                Button { saveTemplate(list) } label: { Label("Сохранить как шаблон", systemImage: "plus.square.on.square") }
                if let file = IcsTransfer.export(list: list) {
                    ShareLink(item: file) { Label("Экспортировать", systemImage: "square.and.arrow.up") }
                }
                if list.writable {
                    Button { importingInto = list.id; importing = true } label: { Label("Импортировать", systemImage: "square.and.arrow.down") }
                }
            }
            Button { ReminderPrinter.print(title: title, rows: sections.flatMap { $0.rows.map(\.reminder) }) } label: {
                Label("Напечатать", systemImage: "printer")
            }
            if let list {
                if list.deletable {
                    Divider()
                    Button(role: .destructive) { confirmDeleteList = true } label: { Label("Удалить список", systemImage: "trash") }
                }
            }
        } label: { Image(systemName: "ellipsis") }
        .menuIndicator(.hidden)
        .accessibilityLabel("Ещё")
    }

    // MARK: The person's sections

    /// A list's rows by its sections, as Apple's Reminders shows them: each section, then "Others" for the
    /// rest. A groceries list is sorted into aisles. A sub-task stays in its parent's section.
    private func listSections(_ list: ReminderList, _ rows: [(reminder: Reminder, level: Int)]) -> [RowSection] {
        if extras.kind(list) == .groceries, extras.sections(list.id).isEmpty {
            var groups: [String: [(reminder: Reminder, level: Int)]] = [:]
            var aisle = Groceries.other
            for row in rows {
                if row.level == 0 { aisle = Groceries.aisle(of: row.reminder.title) }
                groups[aisle, default: []].append(row)
            }
            let order = Groceries.order.filter { groups[$0] != nil }
            if order.count <= 1 { return [RowSection(id: "all", rows: rows)] }
            return order.map { RowSection(id: "aisle." + $0, header: .plain($0), rows: groups[$0] ?? []) }
        }
        let own = extras.sections(list.id)
        if own.isEmpty { return [RowSection(id: "all", rows: rows)] }
        var bySection: [String: [(reminder: Reminder, level: Int)]] = [:]
        var current = "others"
        for row in rows {
            if row.level == 0 {
                let s = extras.section(of: row.reminder.id)
                current = own.contains { $0.id == s } ? s! : "others"
            }
            bySection[current, default: []].append(row)
        }
        var out = own.map { s in
            RowSection(id: s.id, header: .user(s.title), rows: extras.isCollapsed(s.id) ? [] : bySection[s.id] ?? [],
                       placeholder: !extras.isCollapsed(s.id), collapsed: extras.isCollapsed(s.id))
        }
        out.append(RowSection(id: "others", header: .user(String(localized: "Прочее")),
                              rows: extras.isCollapsed("others") ? [] : bySection["others"] ?? [],
                              placeholder: !extras.isCollapsed("others"), collapsed: extras.isCollapsed("others")))
        return out
    }

    /// Completed as Apple groups it: today, yesterday, the previous 7 days by day, the previous 30 days,
    /// then by month, the latest first.
    private func completedSections(_ items: [Reminder]) -> [RowSection] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: .now)
        let byDone = items.sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
        var out: [RowSection] = []
        func add(_ id: String, _ header: RowSection.Header, _ rows: [Reminder]) {
            if !rows.isEmpty { out.append(RowSection(id: id, header: header, rows: rows.map { ($0, 0) })) }
        }
        let yesterday = cal.date(byAdding: .day, value: -1, to: today) ?? today
        let week = cal.date(byAdding: .day, value: -7, to: today) ?? today
        let month = cal.date(byAdding: .day, value: -30, to: today) ?? today
        let at = { (r: Reminder) in r.completedAt ?? .distantPast }
        add("c.today", .plain(String(localized: "Сегодня")), byDone.filter { at($0) >= today })
        add("c.yesterday", .plain(String(localized: "Вчера")), byDone.filter { at($0) >= yesterday && at($0) < today })
        let weekRows = byDone.filter { at($0) >= week && at($0) < yesterday }
        if !weekRows.isEmpty {
            out.append(RowSection(id: "c.week", header: .plain(String(localized: "Предыдущие 7 дней")), rows: []))
            var day = yesterday
            while day > week {
                let start = cal.date(byAdding: .day, value: -1, to: day) ?? day
                let rows = weekRows.filter { at($0) >= start && at($0) < day }
                if !rows.isEmpty {
                    out.append(RowSection(id: "c.d\(Int(start.timeIntervalSince1970))",
                                          header: .day(start.formatted(.dateTime.weekday(.abbreviated)), start.formatted(.dateTime.day().month(.abbreviated)), big: false),
                                          rows: rows.map { ($0, 0) }))
                }
                day = start
            }
        }
        add("c.month", .plain(String(localized: "Предыдущие 30 дней")), byDone.filter { at($0) >= month && at($0) < week })
        var older = byDone.filter { at($0) < month }
        while let first = older.first {
            let m = cal.dateInterval(of: .month, for: at(first))
            let rows = older.filter { m?.contains(at($0)) ?? true }
            add("c.m\(Int(m?.start.timeIntervalSince1970 ?? 0))", .month(at(first) == .distantPast ? String(localized: "Раньше") : at(first).formatted(.dateTime.month(.wide).year())), rows)
            older.removeFirst(rows.count)
            if rows.isEmpty { break }
        }
        return out
    }

    /// Deletes done reminders finished more than `days` ago (0: all of them).
    private func clearCompleted(olderThan days: Int) {
        let limit = Date.now.addingTimeInterval(-Double(days) * 86_400)
        for r in model.items where r.completed && (days == 0 || (r.completedAt ?? .distantPast) < limit) {
            if model.list(r.listKey)?.writable == true { model.delete(r) }
        }
    }

    private func finishNamingSection() {
        guard let naming = namingSection, let list else { return }
        namingSection = nil
        let name = naming.title.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        if naming.id.isEmpty { _ = extras.addSection(list.id, title: name) } else { extras.renameSection(list.id, naming.id, title: name) }
    }

    /// Sorts the reminders without a section into sections by what they are, as Apple's "Auto-Categorize".
    private func autoCategorize(_ list: ReminderList) {
        var known = Dictionary(uniqueKeysWithValues: extras.sections(list.id).map { ($0.title, $0.id) })
        for row in model.rows(in: list) where row.level == 0 && extras.section(of: row.reminder.id) == nil {
            let aisle = Groceries.aisle(of: row.reminder.title)
            guard aisle != Groceries.other else { continue }
            let id = known[aisle] ?? extras.addSection(list.id, title: aisle).id
            known[aisle] = id
            extras.place(row.reminder.id, in: id)
        }
    }

    private func saveTemplate(_ list: ReminderList) {
        let names = Dictionary(uniqueKeysWithValues: extras.sections(list.id).map { ($0.id, $0.title) })
        let items = model.items(in: list, showCompleted: false).map {
            ReminderExtras.TemplateItem(title: $0.title, notes: $0.notes, section: extras.section(of: $0.id).flatMap { names[$0] } ?? "")
        }
        extras.addTemplate(ReminderExtras.Template(title: list.title, rgb: list.rgb, icon: list.icon,
                                                    sections: extras.sections(list.id).map(\.title), items: items))
        Haptics.play(.success)
    }

    // MARK: Columns

    /// "View as Columns": each section a column of cards side by side, scrolled across.
    private var columnsView: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.system(size: 34, weight: .bold)).foregroundStyle(tint).padding(.horizontal, 20)
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(sections) { section in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(columnTitle(section)).font(.title3.weight(.bold))
                                    Spacer()
                                    if section.id != "others", section.id != "all", let list {
                                        Menu {
                                            Button { namingSection = (section.id, columnTitle(section)) } label: { Label("Переименовать", systemImage: "pencil") }
                                            Button(role: .destructive) { extras.deleteSection(list.id, section.id) } label: { Label("Удалить колонку", systemImage: "trash") }
                                        } label: { Image(systemName: "ellipsis").foregroundStyle(.secondary).padding(6) }
                                    }
                                }
                                ForEach(section.rows, id: \.reminder.id) { row in
                                    ReminderRowView(reminder: row.reminder, tint: tint, onInfo: { detail = row.reminder },
                                                    onTap: { detail = row.reminder })
                                        .padding(12)
                                        .background(Color.reminderCard, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                }
                                if home != nil {
                                    Button { newInColumn(section) } label: {
                                        Image(systemName: "circle.dotted").font(.system(size: 20)).foregroundStyle(.tertiary)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(12)
                                            .background(Color.reminderCard, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .frame(width: 300)
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .scrollIndicators(.hidden)
            }
            .padding(.bottom, 100)
        }
    }

    private func columnTitle(_ s: RowSection) -> String {
        switch s.header {
        case .user(let t), .plain(let t), .month(let t): t
        default: s.id == "all" ? String(localized: "Прочее") : ""
        }
    }

    private func newInColumn(_ section: RowSection) {
        guard let home else { return }
        let d = Reminder(accountID: home.accountID, listID: home.listID)
        if section.placeholder, section.id != "others" { extras.place(d.id, in: section.id) }
        detail = d
    }

    // MARK: Typing in rows

    private func tap(_ r: Reminder) {
        if selecting {
            if selected.contains(r.id) { selected.remove(r.id) } else { selected.insert(r.id) }
            return
        }
        guard model.list(r.listKey)?.writable == true else { detail = r; return }
        #if os(iOS)
        ReminderKeyboard.hold()
        #endif
        commit()
        editing = r
        editingOriginal = r
        #if os(macOS)
        focus = .title(r.id)
        #endif
    }

    private func tapBelow() {
        if editing != nil { commit(); focus = nil; return }
        startNew(in: nil)
    }

    /// A new row at the end of a section (or the page), with the day of that section and what the
    /// smart list it is in stands for.
    private func startNew(in section: RowSection?) {
        commit()
        guard let home else { return }
        var d = Reminder(accountID: home.accountID, listID: home.listID)
        if let day = section?.day {
            d.due = Calendar.current.startOfDay(for: day)
            d.dueAllDay = true
        } else if case .smart(let s) = target {
            switch s {
            case .today, .scheduled:
                d.due = Calendar.current.startOfDay(for: .now)
                d.dueAllDay = true
            case .flagged:
                d.flagged = true
            default: break
            }
        }
        if let section, section.placeholder, section.id != "others" { extras.place(d.id, in: section.id) }
        newRowSection = section?.id
        editing = d
        editingOriginal = nil
        #if os(macOS)
        focus = .title(d.id)
        #endif
    }

    /// Writes the row being typed in: a new one with a title, or a changed one. An emptied title
    /// removes the reminder, as in Apple's app.
    private func commit() {
        guard var d = editing else { return }
        editing = nil
        newRowSection = nil
        d.title = d.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if d.isNew {
            guard !d.title.isEmpty else { return }
            if d.due != nil { ReminderNotifier.askIfNeeded() }
            Task { if let m = await model.save(d) { model.notice = m } }
        } else if d.title.isEmpty {
            model.delete(d)
        } else if d != editingOriginal {
            if d.due != nil { ReminderNotifier.askIfNeeded() }
            Task { if let m = await model.save(d) { model.notice = m } }
        }
        editingOriginal = nil
    }

    private func takeRequests() {
        guard model.loaded else { return }
        if model.newRowRequest == target.key {
            model.newRowRequest = nil
            startNew(in: nil)
        }
        if let id = model.detailRequest, let r = model.reminder(id: id) {
            model.detailRequest = nil
            detail = r
        }
    }
}

enum ReminderField: Hashable {
    case title(String), notes(String)
}

// MARK: - A row

/// One reminder as a line: the round box, the marks of its priority in the list's colour, the title,
/// the notes, and a line of what it has (due, repeat, place, list, tags), the flag on the right.
struct ReminderRowView: View {
    let reminder: Reminder
    let tint: Color
    var showList = false
    var selecting = false
    var selected = false
    var onInfo: (() -> Void)?
    var onTap: (() -> Void)?
    @State private var model = RemindersStore.shared

    var body: some View {
        row.grows(Grow.reminder(reminder))
    }

    private var row: some View {
        HStack(alignment: .top, spacing: 12) {
            if selecting {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22))
                    .foregroundStyle(selected ? Color.blue : Color.secondary)
                    .contentTransition(.symbolEffect(.replace))
            } else {
                ReminderCheck(done: reminder.completed, tint: tint) { model.toggle(reminder) }
            }
            VStack(alignment: .leading, spacing: 2) {
                titleText
                    .foregroundStyle(reminder.completed ? .secondary : .primary)
                if !reminder.notes.isEmpty {
                    Text(reminder.notes).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                }
                if let letter = reminder.letterID {
                    Button { Task { await MailStore.shared.openLetter(messageID: letter) } } label: {
                        Label("Открыть письмо", systemImage: "envelope").font(.subheadline).foregroundStyle(.blue).lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .disabled(selecting)
                } else if !reminder.url.isEmpty {
                    Text(URL(string: reminder.url)?.host() ?? reminder.url).font(.subheadline).foregroundStyle(.blue).lineLimit(1)
                }
                meta
                if reminder.completed, showList, let at = reminder.completedAt {
                    Text("Выполнено: \(Reminder.dayAndTime(at))").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if ReminderExtras.shared.isUrgent(reminder.id) && !reminder.completed {
                Image(systemName: "alarm.fill").font(.subheadline).foregroundStyle(.pink).padding(.top, 2)
            }
            if reminder.flagged {
                Image(systemName: "flag.fill").font(.subheadline).foregroundStyle(.orange).padding(.top, 2)
            }
            if !reminder.assignee.isEmpty {
                AssigneeMark(name: reminder.assigneeName, address: reminder.assignee, size: 24)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onTap?() }
    }

    private var titleText: Text {
        let name = reminder.title.isEmpty ? String(localized: "Новое напоминание") : reminder.title
        if reminder.priority == .none { return Text(name) }
        return Text("\(Text(reminder.priority.marks).foregroundStyle(tint).fontWeight(.semibold)) \(name)")
    }

    @ViewBuilder private var meta: some View {
        let hasMeta = reminder.due != nil || !reminder.tags.isEmpty || showList
        if hasMeta {
            HStack(spacing: 6) {
                // As Apple's smart lists: the list's name first, then the day.
                if showList, let list = model.list(reminder.listKey) {
                    Text(list.title).foregroundStyle(.secondary).lineLimit(1)
                }
                if reminder.due != nil {
                    Text(reminder.dueText).foregroundStyle(reminder.isOverdue ? Color.red : Color.secondary)
                    if !reminder.rrule.isEmpty {
                        HStack(spacing: 3) {
                            Image(systemName: "repeat").font(.caption)
                            Text(reminder.repeatText)
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                ForEach(reminder.tags, id: \.self) { Text("#\($0)").foregroundStyle(.secondary) }
            }
            .font(.subheadline)
            .lineLimit(1)
        }
        if let p = reminder.place {
            // As in Apple's Reminders: on a line of its own, and it says when it rings.
            HStack(spacing: 6) {
                Image(systemName: "mappin").font(.caption2.weight(.bold)).foregroundStyle(.white)
                    .frame(width: 22, height: 22).background(Circle().fill(.red))
                (Text(p.leaving ? "При выходе" : "При прибытии").fontWeight(.semibold) + Text(verbatim: ": ")
                    + Text(p.title.isEmpty ? String(localized: "Место") : p.title)).lineLimit(1)
            }
            .font(.subheadline)
            .padding(.leading, 5).padding(.trailing, 10).padding(.vertical, 5)
            .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 10, style: .continuous))
        }
    }
}

/// The round box of a reminder. Ticked: the ring takes the list's colour and a dot grows inside it into
/// a full disc, with a little overshoot, as in Apple's Reminders.
struct ReminderCheck: View {
    let done: Bool
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.play(done ? .selection : .success)
            action()
        } label: {
            ZStack {
                Circle().strokeBorder(done ? tint : Color.secondary.opacity(0.55), lineWidth: 1.6)
                Circle().fill(tint).padding(done ? 4 : 11).opacity(done ? 1 : 0)
            }
            .frame(width: 24, height: 24)
            .contentShape(Circle().inset(by: -10))
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.32, dampingFraction: 0.58), value: done)
        .accessibilityLabel(done ? "Выполнено" : "Не выполнено")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Typing in a row

/// A row while it is typed in: a card with the title, a line for a note, the (i) for all details, and
/// the chips that set the day, the time, the repeat, the place and the flag.
struct ReminderEditCard: View {
    @Binding var draft: Reminder
    let tint: Color
    var focus: FocusState<ReminderField?>.Binding
    let onInfo: () -> Void
    let onSubmit: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ReminderCheck(done: draft.completed, tint: tint) { if !draft.isNew { draft.completed.toggle() } }
                .disabled(draft.isNew)
                .opacity(draft.isNew ? 0.6 : 1)
            VStack(alignment: .leading, spacing: 4) {
                #if os(iOS)
                ReminderTitleField(text: $draft.title, tint: tint, onReturn: onSubmit)
                #else
                TextField("", text: $draft.title)
                    .focused(focus, equals: .title(draft.id))
                    .submitLabel(.next)
                    .onSubmit(onSubmit)
                #endif
                TextField("Добавить заметку", text: $draft.notes, axis: .vertical)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1...6)
                    .focused(focus, equals: .notes(draft.id))
                ReminderChips(draft: $draft, tint: tint, openDetails: onInfo)
                    .padding(.top, 6)
            }
            Button(action: onInfo) { Image(systemName: "info.circle").font(.system(size: 20)) }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .accessibilityLabel("Подробнее")
        }
        .padding(.leading, 12)
        .padding(.trailing, 12)
        .padding(.vertical, 12)
        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

#if os(iOS)
/// The name of a reminder while it is typed. SwiftUI's own field lets the keyboard go on Return, and it
/// dived and came back before the next row; Apple's stands still. This one takes the keyboard when it
/// appears and keeps it: the next new row goes on in the same field.
private struct ReminderTitleField: UIViewRepresentable {
    @Binding var text: String
    let tint: Color
    let onReturn: () -> Void

    final class Field: UITextField {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            becomeFirstResponder()
            ReminderKeyboard.release()
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: ReminderTitleField
        init(_ parent: ReminderTitleField) { self.parent = parent }

        @objc func changed(_ field: UITextField) { parent.text = field.text ?? "" }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            parent.onReturn()
            return false
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> Field {
        let field = Field()
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.returnKeyType = .next
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed), for: .editingChanged)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.accessibilityLabel = String(localized: "Название")
        return field
    }

    func updateUIView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        field.tintColor = UIColor(tint)
        if field.text != text { field.text = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView field: Field, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? field.intrinsicContentSize.width, height: field.intrinsicContentSize.height)
    }
}
#endif

#if os(iOS)
/// Holds the keyboard for the moment between two rows: the field of the one goes before the field of the
/// other is there, and the keyboard dived in between.
@MainActor
private enum ReminderKeyboard {
    private static var holder: UITextField?

    static func hold() {
        let windows = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }
        guard holder == nil, let window = windows.first, let typing = typing(in: window) else { return }
        let field = UITextField(frame: CGRect(x: 0, y: -40, width: 1, height: 1))
        field.returnKeyType = typing.returnKeyType
        field.autocapitalizationType = .none  // the row to come has words already: no flash of capitals
        field.alpha = 0
        field.isAccessibilityElement = false
        window.addSubview(field)
        holder = field
        field.becomeFirstResponder()
        // The other row may never come (its list went away): the keyboard must not stay for nobody.
        Task { try? await Task.sleep(for: .seconds(0.5)); if holder === field { release() } }
    }

    static func release() {
        holder?.removeFromSuperview()
        holder = nil
    }

    private static func typing(in view: UIView) -> UITextField? {
        if let field = view as? UITextField, field.isFirstResponder { return field }
        for v in view.subviews { if let found = typing(in: v) { return found } }
        return nil
    }
}
#endif

/// The chips under a row being typed in, as in Apple's Reminders: a day (None, Today, Tomorrow, This
/// Weekend, Next Week, Custom), then once there is a day the time and the repeat, the place and the flag.
struct ReminderChips: View {
    @Binding var draft: Reminder
    let tint: Color
    let openDetails: () -> Void
    @State private var customDate = false
    @State private var customTime = false
    @State private var choosingPlace = false
    @State private var settingPlace: SavedPlace?
    @State private var managingPlaces = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                dateChip
                if draft.due != nil {
                    timeChip.transition(.scale(scale: 0.6).combined(with: .opacity))
                    repeatChip.transition(.scale(scale: 0.6).combined(with: .opacity))
                }
                placeChip
                flagChip
                assignChip
            }
            .padding(.vertical, 2)
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: draft.due == nil)
        }
        .scrollClipDisabled()
        .sheet(isPresented: $customDate) {
            ReminderPickerSheet(title: String(localized: "Дата")) {
                DatePicker("", selection: dayBinding, displayedComponents: .date).datePickerStyle(.graphical).labelsHidden()
            }
        }
        .sheet(isPresented: $customTime) {
            ReminderPickerSheet(title: String(localized: "Время")) {
                DatePicker("", selection: timeBinding, displayedComponents: .hourAndMinute)
                    #if os(iOS)
                    .datePickerStyle(.wheel)
                    #endif
                    .labelsHidden()
            }
        }
        .sheet(isPresented: $choosingPlace) {
            ReminderPlacePicker(place: $draft.place)
        }
        .sheet(item: $settingPlace) { kind in
            ReminderPlacePicker(place: $draft.place, saving: kind)
        }
        .sheet(isPresented: $managingPlaces) { MyPlacesView() }
    }

    // MARK: Day

    private var dateChip: some View {
        Menu {
            Section {
                choice(String(localized: "Нет"), on: draft.due == nil) { setDay(nil) }
            }
            Section {
                ForEach(dayChoices, id: \.title) { c in
                    Button { setDay(c.day) } label: {
                        Label { Text(c.title) } icon: { ReminderGlyphs.calendar(Calendar.current.component(.day, from: c.day)) }
                    }
                }
            }
            Section {
                Button { customDate = true } label: { Label("Другая…", systemImage: "ellipsis") }
            }
        } label: {
            ChipLabel(icon: "calendar", text: draft.due == nil ? nil : draft.dueDayText, active: draft.due != nil,
                      tint: draft.isOverdue ? .red : tint)
        }
        .menuIndicatorHidden()
    }

    private var dayChoices: [(title: String, day: Date)] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: .now)
        let tomorrow = cal.date(byAdding: .day, value: 1, to: today) ?? today
        let weekday = cal.component(.weekday, from: today)   // 1 Sunday … 7 Saturday
        let toSaturday = (7 - weekday + 7) % 7
        let weekend = cal.date(byAdding: .day, value: toSaturday, to: today) ?? today
        let toMonday = (9 - weekday) % 7 == 0 ? 7 : (9 - weekday) % 7
        let nextWeek = cal.date(byAdding: .day, value: toMonday, to: today) ?? today
        return [(String(localized: "Сегодня"), today), (String(localized: "Завтра"), tomorrow),
                (String(localized: "Эти выходные"), weekend), (String(localized: "Следующая неделя"), nextWeek)]
    }

    private func setDay(_ day: Date?) {
        Haptics.play(.selection)
        let cal = Calendar.current
        guard let day else {
            draft.due = nil
            draft.dueAllDay = false
            draft.rrule = ""
            draft.alertMinutes = nil
            return
        }
        if draft.hasTime, let old = draft.due {
            let t = cal.dateComponents([.hour, .minute], from: old)
            draft.due = cal.date(bySettingHour: t.hour ?? 9, minute: t.minute ?? 0, second: 0, of: day)
        } else {
            draft.due = cal.startOfDay(for: day)
            draft.dueAllDay = true
        }
    }

    private var dayBinding: Binding<Date> {
        Binding(get: { draft.due ?? .now }, set: { setDay($0) })
    }

    // MARK: Time

    private static let times: [(hour: Int, name: LocalizedStringKey)] = [
        (9, "Утро"), (12, "Полдень"), (15, "Днём"), (18, "Вечер"), (21, "Ночь"),
    ]

    private var timeChip: some View {
        Menu {
            Section { choice(String(localized: "Нет"), on: !draft.hasTime) { setTime(nil) } }
            Section {
                ForEach(Self.times, id: \.hour) { t in
                    Button { setTime(t.hour) } label: {
                        Label { Text(hourText(t.hour)) } icon: { ReminderGlyphs.clock(t.hour) }
                        Text(t.name)
                    }
                }
            }
            Section { Button { customTime = true } label: { Label("Другое…", systemImage: "ellipsis") } }
        } label: {
            ChipLabel(icon: "clock", text: draft.hasTime ? draft.due?.formatted(.dateTime.hour().minute()) : nil,
                      active: draft.hasTime, tint: tint)
        }
        .menuIndicatorHidden()
    }

    private func hourText(_ hour: Int) -> String {
        (Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: .now) ?? .now).formatted(.dateTime.hour().minute())
    }

    private func setTime(_ hour: Int?) {
        Haptics.play(.selection)
        guard let due = draft.due else { return }
        let cal = Calendar.current
        if let hour {
            draft.due = cal.date(bySettingHour: hour, minute: 0, second: 0, of: due)
            draft.dueAllDay = false
        } else {
            draft.due = cal.startOfDay(for: due)
            draft.dueAllDay = true
        }
    }

    private var timeBinding: Binding<Date> {
        Binding(get: {
            draft.hasTime ? (draft.due ?? .now)
                : Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: draft.due ?? .now) ?? .now
        }, set: { t in
            let cal = Calendar.current
            let c = cal.dateComponents([.hour, .minute], from: t)
            draft.due = cal.date(bySettingHour: c.hour ?? 9, minute: c.minute ?? 0, second: 0, of: draft.due ?? .now)
            draft.dueAllDay = false
        })
    }

    // MARK: Repeat, place, flag

    private var repeatChip: some View {
        Menu {
            Section { choice(String(localized: "Никогда"), on: draft.rrule.isEmpty) { draft.repeatKind = .never } }
            Section {
                ForEach(ReminderRepeat.menu) { kind in
                    choice(kind.title, on: draft.repeatKind == kind) { draft.repeatKind = kind }
                }
            }
            Section { Button { openDetails() } label: { Label("Другое…", systemImage: "ellipsis") } }
        } label: {
            ChipLabel(icon: "repeat", text: draft.rrule.isEmpty ? nil : draft.repeatText, active: !draft.rrule.isEmpty, tint: tint)
        }
        .menuIndicatorHidden()
    }

    private var placeChip: some View {
        Menu {
            Section { choice(String(localized: "Нет"), on: draft.place == nil) { draft.place = nil } }
            Section {
                ForEach(SavedPlace.allCases) { kind in
                    Button {
                        if kind.isSet {
                            Task {
                                if let found = await kind.resolve(leaving: false) { draft.place = found; PlaceAlerts.allow() }
                                else { choosingPlace = true }
                            }
                        } else {
                            settingPlace = kind
                        }
                    } label: { Label(kind.title, systemImage: kind.symbol) }
                }
            }
            if !MyPlaces.shared.places.isEmpty {
                Section {
                    ForEach(MyPlaces.shared.places) { own in
                        Button { draft.place = own.reminderPlace(leaving: false); PlaceAlerts.allow() } label: { Label(own.name, systemImage: "mappin") }
                    }
                }
            }
            Section {
                Button { choosingPlace = true } label: { Label("Другое…", systemImage: "ellipsis") }
                Button { managingPlaces = true } label: { Label("Мои места…", systemImage: "mappin.and.ellipse") }
            }
        } label: {
            ChipLabel(icon: draft.place == nil ? "location" : "location.fill", text: draft.place.map { $0.title.isEmpty ? String(localized: "Место") : $0.title },
                      active: draft.place != nil, tint: tint)
        }
        .menuIndicatorHidden()
    }

    /// A shared list's reminders can be given to one of its people, as in Apple's Reminders.
    @ViewBuilder private var assignChip: some View {
        let model = RemindersStore.shared
        if let list = model.list(draft.listKey), model.isShared(list), !list.isSystem {
            Menu {
                Section { choice(String(localized: "Никому"), on: draft.assignee.isEmpty) { draft.assignee = ""; draft.assigneeName = "" } }
                Section {
                    ForEach(model.people(of: list), id: \.address) { p in
                        choice(p.name.isEmpty ? p.address : p.name, on: draft.assignee.caseInsensitiveCompare(p.address) == .orderedSame) {
                            draft.assignee = p.address; draft.assigneeName = p.name
                        }
                    }
                }
            } label: {
                ChipLabel(icon: draft.assignee.isEmpty ? "person.crop.circle.badge.plus" : "person.crop.circle.fill",
                          text: draft.assignee.isEmpty ? nil : (draft.assigneeName.isEmpty ? draft.assignee : draft.assigneeName),
                          active: !draft.assignee.isEmpty, tint: tint)
            }
            .menuIndicatorHidden()
        }
    }

    private var flagChip: some View {
        Button {
            Haptics.play(.selection)
            draft.flagged.toggle()
        } label: {
            ChipLabel(icon: draft.flagged ? "flag.fill" : "flag", text: nil, active: draft.flagged, tint: .orange)
                .symbolEffect(.bounce, value: draft.flagged)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Флажок")
    }

    /// A menu line with a tick in front when it is the current choice.
    @ViewBuilder private func choice(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        if on {
            Button(action: action) { Label(title, systemImage: "checkmark") }
        } else {
            Button(title, action: action)
        }
    }
}

/// A chip: a glass circle with a mark, or a capsule with the mark and what was chosen, in the list's colour.
struct ChipLabel: View {
    let icon: String
    let text: String?
    let active: Bool
    let tint: Color

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 15, weight: .medium))
            if let text { Text(text).font(.subheadline.weight(.medium)).lineLimit(1) }
        }
        .foregroundStyle(active ? tint : Color.primary)
        .padding(.horizontal, text == nil ? 0 : 12)
        .frame(minWidth: 36, minHeight: 36)
        .frosted(.regular.interactive(), in: .capsule)
        .contentShape(Capsule())
    }
}

/// A small sheet holding one picker and Done.
struct ReminderPickerSheet<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            content
                .padding(.horizontal)
                .navigationTitle(title)
                .inlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        ConfirmButton { dismiss() }.accessibilityLabel("Готово")
                    }
                }
        }
        .presentationDetents([.medium, .large])
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 380)
        #endif
    }
}

extension View {
    /// Menus without the small arrow beside them (the Mac draws one on its own).
    @ViewBuilder func menuIndicatorHidden() -> some View {
        #if os(macOS)
        menuIndicator(.hidden).menuStyle(.button).buttonStyle(.plain)
        #else
        self
        #endif
    }
}

extension SmartList {
    /// The colour of the smart list's name on its page.
    var titleColor: Color {
        switch self {
        case .today: .blue
        case .scheduled: .red
        case .all: .primary
        case .flagged: .orange
        case .completed: .gray
        case .assigned: .green
        case .urgent: Color(red: 0.89, green: 0.36, blue: 0.55)
        }
    }
}
