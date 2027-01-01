#if os(macOS)
import EventKit
import SwiftUI

/// The calendar on the Mac, drawn as the system calendar of macOS draws it: a
/// sidebar of calendars with a small month under it; in the toolbar "+", the
/// invitations, day / week / month / year and the search field; above the days a
/// big title with "‹ Today ›". A click picks an event, a double click opens it
/// in a popover; the day view keeps a pane on the right with the month and the
/// picked event.
struct MacCalendarRoot: View {
    @Binding var query: String

    var body: some View {
        NavigationSplitView(columnVisibility: MacSidebar.shared.visibility()) {
            MacCalendarSidebar()
                .navigationSplitViewColumnWidth(min: MacSections.sidebar.min, ideal: MacSections.sidebar.ideal, max: MacSections.sidebar.max)
        } detail: {
            MacCalendarView(query: $query)
        }
        // The system calendar has no window title: the big title above the days says it.
        .toolbar(removing: .title)
    }
}

/// Which calendars show, grouped by account as in the system calendar.
private struct MacCalendarSidebar: View {
    @Bindable private var model = CalendarStore.shared
    /// The calendar being changed, or `.new`.
    @State private var editing: Editing?
    /// The calendar asked about in "Delete", and what went wrong deleting it.
    @State private var deleting: CalInfo?
    @State private var deleteProblem: String?
    /// The calendar whose sharing window is open, the one asked about in "Stop Sharing", and the
    /// server calendars the server last said are shared.
    @State private var sharingCalendar: CalInfo?
    @State private var stopping: CalInfo?
    @State private var shared: Set<String> = []
    @AppStorage(FoldedAccounts.key) private var folded = ""

    private enum Editing: Identifiable {
        case new
        case edit(CalInfo)
        var id: String {
            switch self {
            case .new: "new"
            case .edit(let c): c.id
            }
        }
    }

    var body: some View {
        List {
            FocusNote(kind: .calendars)
            ForEach(model.sources) { source in
                // The arrow beside the name folds the account, as in the system calendar.
                Section(isExpanded: Binding(get: { !FoldedAccounts.holds(folded, source.id) },
                                            set: { on in withAnimation(Motion.smooth) { folded = FoldedAccounts.set(folded, source.id, folded: !on) } })) {
                    ForEach(source.calendars) { cal in
                        // The box in the calendar's own colour, as the system calendar has it.
                        Button {
                            if model.hidden.contains(cal.id) { model.hidden.remove(cal.id) } else { model.hidden.insert(cal.id) }
                        } label: {
                            HStack(spacing: 7) {
                                CalCheckbox(on: !model.hidden.contains(cal.id), color: cal.color)
                                if cal.birthday { Image(systemName: "gift").imageScale(.small) }
                                Text(cal.title).lineLimit(1)
                                Spacer(minLength: 0)
                                // A subscription carries the waves at the right and a shared calendar a
                                // person, as in the system calendar.
                                if cal.special || cal.id.hasPrefix("dav|subs|") {
                                    Image(systemName: "dot.radiowaves.right").foregroundStyle(.secondary).imageScale(.small)
                                } else if cal.shared || shared.contains(cal.id) {
                                    Image(systemName: "person.crop.circle").foregroundStyle(.secondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(model.hidden.contains(cal.id) ? [] : .isSelected)
                        .contextMenu { menu(for: cal) }
                        .popover(isPresented: Binding(get: { sharingCalendar?.id == cal.id },
                                                      set: { if !$0 { sharingCalendar = nil } }),
                                 arrowEdge: .trailing) {
                            MacSharingWindow(model: model, calendar: cal) { isShared in
                                if isShared { shared.insert(cal.id) } else { shared.remove(cal.id) }
                            }
                        }
                    }
                } header: { Text(source.title) }
            }
            Section {
                Button { model.showDeclined.toggle() } label: {
                    HStack(spacing: 7) {
                        CalCheckbox(on: model.showDeclined, color: .accentColor)
                        Text("Показывать отклонённые").lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.showDeclined ? .isSelected : [])
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                HStack {
                    Button { editing = .new } label: { Label("Новый календарь", systemImage: "plus") }
                        .buttonStyle(.borderless)
                        .labelStyle(.titleAndIcon)
                        .font(.callout)
                    Spacer()
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                Divider()
                MacSidebarMonth()
            }
            .background(.bar)
        }
        .sheet(item: $editing) { target in
            switch target {
            case .new: MacCalendarInfoSheet(model: model, calendar: nil)
            case .edit(let cal): MacCalendarInfoSheet(model: model, calendar: cal)
            }
        }
        .alert(deleting.map { String(localized: "Удалить календарь «\($0.title)»?") } ?? "",
               isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Удалить", role: .destructive) {
                guard let cal = deleting else { return }
                Task {
                    if let problem = await model.remove(calendar: cal.id) { deleteProblem = problem }
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Все события этого календаря тоже будут удалены.")
        }
        .alert(deleteProblem ?? "", isPresented: Binding(get: { deleteProblem != nil }, set: { if !$0 { deleteProblem = nil } })) {
            Button("OK") {}
        }
        .alert(stopping.map { String(localized: "Закрыть общий доступ к «\($0.title)»?") } ?? "",
               isPresented: Binding(get: { stopping != nil }, set: { if !$0 { stopping = nil } })) {
            Button("Закрыть доступ", role: .destructive) {
                guard let cal = stopping else { return }
                Task {
                    let people = await model.sharing(of: cal.id)?.people ?? []
                    for person in people {
                        if let problem = await model.unshare(calendar: cal.id, with: person.address) { deleteProblem = problem; return }
                    }
                    shared.remove(cal.id)
                    CalendarChanges.note(cal.id, shared: false)
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Люди, с которыми вы поделились календарём, больше не будут его видеть.")
        }
        .task { await model.start() }
        .task(id: model.sources.flatMap(\.calendars).map(\.id)) { await loadShared() }
    }

    /// Asks each server calendar's server whether it is shared, for the person at the right of it.
    private func loadShared() async {
        let calendars = model.sources.flatMap(\.calendars).filter(MacSharingWindow.isServerCalendar)
        shared = Set(calendars.map(\.id).filter(CalendarChanges.isShared))
        for cal in calendars {
            guard let info = await model.sharing(of: cal.id) else { continue }
            if info.sharedWithMe || !info.people.isEmpty { shared.insert(cal.id) } else { shared.remove(cal.id) }
        }
    }

    /// The menu of a calendar in the sidebar, as the system calendar of the Mac has it: Get Info,
    /// Delete, then the colours in one row and "Custom Colour…".
    @ViewBuilder
    private func menu(for cal: CalInfo) -> some View {
        Button("Информация") { editing = .edit(cal) }
        if !cal.special {
            Divider()
            Button("Общий доступ…") { sharingCalendar = cal }
            if shared.contains(cal.id) {
                Button("Закрыть общий доступ…") { stopping = cal }
            }
        }
        Divider()
        Button("Удалить") { deleting = cal }
            .disabled(!cal.deletable)
        Divider()
        Picker("Цвет", selection: Binding<Int?>(
            get: { CalendarPalette.index(of: cal.rgb) },
            set: { i in if let i { MacCalendarColors.apply(CalendarPalette.named[i].rgb, to: cal) } })) {
            ForEach(CalendarPalette.named.indices, id: \.self) { i in
                Label { Text(CalendarPalette.named[i].name) } icon: { Image(nsImage: MacCalendarColors.dot(CalendarPalette.named[i].rgb)) }
                    .tag(Int?.some(i))
            }
        }
        .pickerStyle(.palette)
        .labelsHidden()
        Button("Другой цвет…") {
            MacColorPanel.shared.open(cal.rgb) { MacCalendarColors.apply($0, to: cal) }
        }
    }
}

struct MacCalendarView: View {
    @AppStorage(WeekNumbers.key) private var weekNumbers = false
    fileprivate enum Level: String, CaseIterable, Identifiable {
        case day, week, month, year
        var id: String { rawValue }
        var title: String {
            switch self {
            case .day: String(localized: "День")
            case .week: String(localized: "Неделя")
            case .month: String(localized: "Месяц")
            case .year: String(localized: "Год")
            }
        }
    }

    private let model = CalendarStore.shared
    private let index = MonthIndex.shared
    @AppStorage("macCalendarLevel") private var levelRaw = Level.month.rawValue
    private var level: Level { Level(rawValue: levelRaw) ?? .month }

    @Bindable private var state = MacCalState.shared
    private var selected: Date {
        get { state.selected }
        nonmutating set { state.selected = newValue }
    }
    private var shownMonth: Int {
        get { state.shownMonth }
        nonmutating set { state.shownMonth = newValue }
    }
    @State private var draft: EventDraft?
    @State private var importing: ImportInput?
    @State private var showInvitations = false
    @Binding var query: String
    @State private var found: [CalEvent] = []
    @Environment(\.sectionShown) private var sectionShown

    private func remove(_ e: CalEvent, futures: Bool) {
        (state.picked, state.pickedEvent) = (nil, nil)
        Haptics.play(model.delete(e, futures: futures) ? .weighty : .failure)
    }

    var body: some View {
        VStack(spacing: 0) {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                header
                content
            } else {
                MacSearchResults(events: found, query: query) { e in
                    query = ""
                    state.go(to: e.start)
                    state.picked = e.id
                    levelRaw = Level.day.rawValue
                }
            }
        }
        .frame(minWidth: 620, minHeight: 460)
        .toolbar { if sectionShown { toolbar } }
        .task(id: query) {
            try? await Task.sleep(for: .milliseconds(250))
            found = await model.search(query)
        }
        .task { await model.start(); await model.countInvitations() }
        .keeps(CalendarPlace(level: level.rawValue, day: selected, month: shownMonth)) { last in
            if last.day != selected { selected = last.day }
            if last.month != shownMonth { shownMonth = last.month }
        }
        // A link, a widget or another device asked for a day or an event.
        .onChange(of: model.requestedDay, initial: true) { _, day in
            guard let day else { return }
            model.requestedDay = nil
            state.go(to: day)
            if level == .month || level == .year { levelRaw = Level.day.rawValue }
        }
        .task(id: model.pendingEventID) { await openPending() }
        .onChange(of: KeptPlace.shared.left["calendar"]) { (state.popover, state.picked) = (nil, nil); state.go(to: .now) }
        .macKeys("calendar", [state.picked ?? "", state.pickedEvent?.id ?? ""]) {
            var a = MacKeys.Actions()
            if let e = state.pickedEvent, e.id == state.picked {
                if let r = RemindersStore.shared.reminder(forEventID: e.eventID) {
                    if RemindersStore.shared.list(r.listKey)?.writable == true { a.delete = { state.picked = nil; RemindersStore.shared.delete(r) } }
                } else if e.remote.map({ !$0.readOnly }) ?? !e.isSpecial { a.delete = { state.popover = nil; state.deleting = e } }
            }
            return a
        }
        .confirmationDialog("Удалить событие?", isPresented: Binding(get: { state.deleting != nil }, set: { if !$0 { state.deleting = nil } }), titleVisibility: .visible, presenting: state.deleting) { e in
            if model.isRecurring(e) {
                Button("Только это событие", role: .destructive) { remove(e, futures: false) }
                Button("Это и все будущие", role: .destructive) { remove(e, futures: true) }
            } else {
                Button("Удалить", role: .destructive) { remove(e, futures: false) }
            }
            Button("Отмена", role: .cancel) {}
        } message: { Text($0.title) }
        .sheet(item: $draft) { d in
            EventEditorView(model: model, draft: d) { draft = nil }
                .frame(minWidth: 440, minHeight: 560)
        }
        .sheet(item: $importing) { input in
            EventImportSheet(model: model, input: input) { day in
                importing = nil
                if let day { state.go(to: Calendar.current.startOfDay(for: day)) }
            }
            .frame(minWidth: 440, minHeight: 520)
        }
        .calendarEventSheet(model: model, event: $state.sheetEvent)
        .sheet(item: $state.editing) { r in ReminderEditorView(draft: r) { state.editing = nil }.frame(minWidth: 440, minHeight: 520) }
        .alert("Не получилось сохранить", isPresented: Binding(get: { state.problem != nil }, set: { if !$0 { state.problem = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: { Text(state.problem ?? "") }
        .onChange(of: levelRaw) { _, _ in state.popover = nil }
        // The menu bar's Calendar menu and its shortcuts (MacCommands).
        .onReceive(NotificationCenter.default.publisher(for: .gmCalendarCommand)) { note in
            guard let raw = note.object as? String, let command = CalendarCommand(rawValue: raw) else { return }
            switch command {
            case .newEvent: newEvent(at: nil)
            case .today: today()
            case .previous: step(-1)
            case .next: step(1)
            case .day: levelRaw = Level.day.rawValue
            case .week: levelRaw = Level.week.rawValue
            case .month: levelRaw = Level.month.rawValue
            case .year: levelRaw = Level.year.rawValue
            case .reload: Task { await model.start(); await model.countInvitations() }
            }
        }
        .alert("Не получилось сохранить", isPresented: Binding(
            get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: { Text(model.notice ?? "") }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch level {
        case .month:
            MacMonthGrid(model: model, month: min(max(shownMonth, 0), index.count - 1), selected: $state.selected,
                         create: { newEvent(at: nil, day: $0) })
                .id(shownMonth)
                .transition(.opacity)
        case .year:
            MacYearGrid(year: index.year(of: min(max(shownMonth, 0), index.count - 1))) { day in
                state.go(to: day)
                withAnimation(Motion.smooth) { levelRaw = Level.day.rawValue }
            } openMonth: { m in
                shownMonth = m
                withAnimation(Motion.smooth) { levelRaw = Level.month.rawValue }
            }
            .task(id: index.year(of: shownMonth)) { await model.ensure(around: index.year(of: shownMonth)) }
        case .week, .day:
            HStack(spacing: 0) {
                MacHours(days: visibleDays, model: model, create: { newEvent(at: $0) })
                if level == .day {
                    Divider()
                    MacDayPane(model: model, day: selected)
                        .frame(width: 300)
                }
            }
            .task(id: Calendar.current.component(.year, from: selected)) {
                await model.ensure(around: Calendar.current.component(.year, from: selected))
            }
        }
    }

    private var visibleDays: [Date] {
        let cal = Calendar.current
        if level == .day { return [selected] }
        guard let week = cal.dateInterval(of: .weekOfYear, for: selected) else { return [selected] }
        return (0..<7).compactMap { cal.date(byAdding: .day, value: $0, to: week.start) }
    }

    // MARK: Bar

    /// The big title with "‹", "Today" and "›" at the right, above the days, in every view, as in the
    /// system calendar: three separate glass buttons, round arrows and a capsule between them.
    private var header: some View {
        HStack(alignment: .center) {
            titleView
            Spacer()
            HStack(spacing: 8) {
                Button { step(-1) } label: { Image(systemName: "chevron.left").frame(width: 14, height: 18) }
                    .buttonBorderShape(.circle)
                    .help(Text("Назад"))
                    .accessibilityLabel("Назад")
                Button { today() } label: { Text("Сегодня").padding(.horizontal, 6) }
                    .buttonBorderShape(.capsule)
                    .help(Text("Сегодня"))
                Button { step(1) } label: { Image(systemName: "chevron.right").frame(width: 14, height: 18) }
                    .buttonBorderShape(.circle)
                    .help(Text("Вперёд"))
                    .accessibilityLabel("Вперёд")
            }
            .glassButton()
            .controlSize(.large)
        }
        .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 8)
    }

    /// Day, week, month, year: the system's own segmented control, which the toolbar draws as glass.
    private var levelPicker: some View {
        Picker("Вид", selection: $levelRaw) {
            ForEach(Level.allCases) { Text($0.title).tag($0.rawValue) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    @ViewBuilder private var titleView: some View {
        let big = Font.system(size: 30)
        switch level {
        case .month:
            let start = index.starts[min(max(shownMonth, 0), index.count - 1)]
            (Text(start.formatted(.dateTime.month(.wide))).bold() + Text(" ") + Text(start.formatted(.dateTime.year())))
                .font(big)
        case .year:
            Text(String(index.year(of: min(max(shownMonth, 0), index.count - 1)))).font(big.bold())
        case .day:
            VStack(alignment: .leading, spacing: 0) {
                (Text(selected.formatted(.dateTime.day().month(.wide))).bold() + Text(" ") + Text(selected.formatted(.dateTime.year())))
                    .font(big)
                Text(weekNumbers ? WeekNumbers.weekdayAndWeek(of: selected) : selected.formatted(.dateTime.weekday(.wide))).font(.title2)
            }
        case .week:
            let first = visibleDays.first ?? selected
            let last = visibleDays.last ?? selected
            if Calendar.current.isDate(first, equalTo: last, toGranularity: .month) {
                (Text(first.formatted(.dateTime.month(.wide))).bold() + Text(" ") + Text(first.formatted(.dateTime.year())))
                    .font(big)
            } else {
                (Text("\(first.formatted(.dateTime.month(.abbreviated))) – \(last.formatted(.dateTime.month(.abbreviated)))").bold()
                    + Text(" ") + Text(last.formatted(.dateTime.year())))
                    .font(big)
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            NewEventMenu { newEvent(at: nil) } give: { importing = $0 } label: { Label("Новое событие", systemImage: "plus") }
                .help(Text("Новое событие"))
                .accessibilityLabel("Новое событие")
            Button { showInvitations = true } label: {
                Label {
                    Text("Приглашения")
                } icon: {
                Image(systemName: model.pendingInvitations > 0 ? "tray.full" : "tray")
                    .overlay(alignment: .topTrailing) {
                        if model.pendingInvitations > 0 {
                            Text("\(model.pendingInvitations)").font(.caption2.bold()).foregroundStyle(.white)
                                .padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15)
                                .background(.red, in: Capsule())
                                .offset(x: 9, y: -8)
                        }
                    }
                }
            }
            .help(Text("Входящие приглашения"))
            .accessibilityLabel("Входящие приглашения")
            .popover(isPresented: $showInvitations, arrowEdge: .bottom) {
                InvitationsSheet(model: model).frame(width: 380, height: 460)
            }
        }
        ToolbarItem(placement: .principal) {
            levelPicker
        }
    }

    private func newEvent(at start: Date?, day: Date? = nil) {
        if let day { draft = .new(on: day, model: model); return }
        draft = start.map { .new(starting: $0, model: model) } ?? .new(on: selected, model: model)
    }

    /// The events may still be on their way when the app was not running: asked for a few seconds.
    private func openPending() async {
        guard let id = model.pendingEventID else { return }
        defer { if model.pendingEventID == id { model.pendingEventID = nil } }
        for _ in 0..<20 {
            if let e = model.event(islandID: id) {
                state.go(to: e.start)
                state.picked = e.id
                state.sheetEvent = e
                return
            }
            try? await Task.sleep(for: .milliseconds(500))
            if Task.isCancelled { return }
        }
    }

    private func today() {
        let today = Calendar.current.startOfDay(for: .now)
        selected = today
        withAnimation(.easeInOut(duration: 0.22)) { shownMonth = index.index(of: today) }
    }

    private func step(_ direction: Int) {
        let cal = Calendar.current
        switch level {
        case .day: state.go(to: cal.date(byAdding: .day, value: direction, to: selected) ?? selected)
        case .week: state.go(to: cal.date(byAdding: .day, value: 7 * direction, to: selected) ?? selected)
        case .month:
            withAnimation(.easeInOut(duration: 0.22)) { shownMonth = min(max(shownMonth + direction, 0), index.count - 1) }
        case .year:
            withAnimation(.easeInOut(duration: 0.22)) { shownMonth = min(max(shownMonth + 12 * direction, 0), index.count - 1) }
        }
    }
}

// MARK: - Picking and opening an event

extension View {
    /// The system calendar's way with an event on the Mac: a click picks it, a
    /// double click opens it in a popover beside it.
    /// `place` tells apart the spots one event is drawn in, so only the clicked one opens.
    func macEventClicks(_ e: CalEvent, in place: String) -> some View {
        modifier(MacEventClicks(event: e, place: place))
    }
}

private extension View {
    /// The event, or the reminder, beside the spot it was opened from: half see-through, as the system's own.
    func macEventPopover(_ e: CalEvent, in place: String) -> some View { modifier(MacEventPopover(event: e, place: place)) }
}

private struct MacEventPopover: ViewModifier {
    let event: CalEvent
    let place: String
    @Bindable private var state = MacCalState.shared

    func body(content: Content) -> some View {
        content.popover(isPresented: Binding(get: { state.popover == MacCalState.key(event, place) }, set: { if !$0 { state.popover = nil } }), arrowEdge: .trailing) {
            Group {
                if let r = RemindersStore.shared.reminder(forEventID: event.eventID) {
                    ReminderCard(reminderID: r.id, done: { state.popover = nil }, beside: true).frame(width: 320)
                } else {
                    EventDetailView(model: CalendarStore.shared, event: event, done: { state.popover = nil }, beside: true).frame(width: 340, height: 520)
                }
            }
            .background(QuietStart())
            // Only the glass of the window itself: a material on it hid what is behind.
            .presentationBackground(.clear)
        }
    }
}

/// AppKit gives a new window's keys to its first field: the name of the event stood ready to be changed though nobody had
/// touched it, and Space went into it. This takes them instead.
private struct QuietStart: NSViewRepresentable {
    final class Quiet: NSView {
        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.initialFirstResponder = self
            // SwiftUI looks for a field once more after the window has come up.
            for wait in [0.0, 0.05, 0.2] {
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                    guard let self, let w = self.window, NSApp.currentEvent?.type != .leftMouseDown || wait == 0 else { return }
                    if w.firstResponder !== self { w.makeFirstResponder(self) }
                }
            }
        }
        // Keys it does not know are not worth a beep.
        override func keyDown(with event: NSEvent) { nextResponder?.keyDown(with: event) }
    }
    func makeNSView(context: Context) -> Quiet { Quiet() }
    func updateNSView(_ view: Quiet, context: Context) {}
}

private struct MacEventClicks: ViewModifier {
    let event: CalEvent
    let place: String
    @Bindable private var state = MacCalState.shared

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { state.open(event, in: place) }
            .onTapGesture {
                MacKeys.shared.leaveSearch()
                (state.picked, state.pickedEvent, state.pickedPlace) = (event.id, event, place)
            }
            .macEventPopover(event, in: place)
    }
}

// MARK: - Search

/// What the search field found, by day, as the system calendar lists it.
private struct MacSearchResults: View {
    let events: [CalEvent]
    let query: String
    let open: (CalEvent) -> Void

    var body: some View {
        let cal = Calendar.current
        let days = Dictionary(grouping: events) { cal.startOfDay(for: $0.start) }
        let order = days.keys.sorted()
        if events.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            List {
                ForEach(order, id: \.self) { day in
                    Section(day.formatted(.dateTime.weekday(.wide).day().month(.wide).year())) {
                        ForEach((days[day] ?? []).sorted { $0.start < $1.start }) { e in
                            Button { open(e) } label: {
                                HStack(spacing: 8) {
                                    Circle().fill(e.color).frame(width: 9, height: 9)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(e.title.isEmpty ? String(localized: "Без названия") : e.title)
                                        if !e.location.isEmpty {
                                            Text(e.location).font(.callout).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Text(e.allDay ? String(localized: "весь день")
                                         : "\(e.start.formatted(.dateTime.hour().minute()))–\(e.end.formatted(.dateTime.hour().minute()))")
                                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }
}

// MARK: - Year

/// One year as twelve small months, four across and three down, all of it in the
/// window as the system calendar draws it: month names in red, the days of the
/// neighbouring months in grey, today in a red circle. A click on a day opens it,
/// on a month's name the month.
private struct MacYearGrid: View {
    let year: Int
    let openDay: (Date) -> Void
    let openMonth: (Int) -> Void
    @AppStorage(WeekNumbers.key) private var weekNumbers = false

    var body: some View {
        GeometryReader { geo in
            let colW = (geo.size.width - 60 - 3 * 28) / 4
            let rowH = (geo.size.height - 30 - 2 * 18) / 3
            // A month is a name and seven rows of days: the size that fits both ways.
            // name 1.45 + gap 0.5 + names 1.2 + six weeks of 1.55 and 0.25 between.
            let unit = max(8, min(colW / (weekNumbers ? 11.6 : 9.5), (rowH - 4) / 13.4))
            Grid(horizontalSpacing: 28, verticalSpacing: 18) {
                ForEach(0..<3, id: \.self) { r in
                    GridRow {
                        ForEach(0..<4, id: \.self) { c in
                            let month = (year - MonthIndex.firstYear) * 12 + r * 4 + c
                            MacYearMonth(month: month, unit: unit, openDay: openDay) { openMonth(month) }
                                .frame(width: colW, height: rowH, alignment: .top)
                        }
                    }
                }
            }
            .padding(.horizontal, 30).padding(.top, 6)
        }
    }
}

private struct MacYearMonth: View {
    let month: Int
    let unit: CGFloat
    let openDay: (Date) -> Void
    let openMonth: () -> Void
    private let index = MonthIndex.shared
    @AppStorage(WeekNumbers.key) private var weekNumbers = false

    var body: some View {
        let cal = Calendar.current
        let start = index.starts[month]
        let lead = index.leading[month]
        let first = cal.date(byAdding: .day, value: -lead, to: start) ?? start
        let symbols = cal.veryShortStandaloneWeekdaySymbols
        let names = (0..<7).map { symbols[(cal.firstWeekday - 1 + $0) % 7] }
        let today = cal.startOfDay(for: .now)
        let model = CalendarStore.shared
        VStack(alignment: .leading, spacing: unit * 0.5) {
            Text(start, format: .dateTime.month(.wide)).font(.system(size: unit * 1.45)).foregroundStyle(.red)
                .padding(.leading, unit * (weekNumbers ? 2.4 : 0.4))
                .onTapGesture(perform: openMonth)
            Grid(horizontalSpacing: 0, verticalSpacing: unit * 0.25) {
                GridRow {
                    if weekNumbers { Color.clear.frame(width: unit * 2, height: 1) }
                    ForEach(0..<7, id: \.self) {
                        Text(names[$0]).font(.system(size: unit * 0.85, weight: .semibold)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                    }
                }
                ForEach(0..<6, id: \.self) { r in
                    GridRow {
                        if weekNumbers {
                            Text(WeekNumbers.number(of: cal.date(byAdding: .day, value: r * 7, to: first) ?? first))
                                .font(.system(size: unit * 0.88)).foregroundStyle(Color.secondary.opacity(0.6))
                                .padding(.trailing, unit * 0.6)
                                .frame(width: unit * 2, alignment: .trailing)
                        }
                        ForEach(0..<7, id: \.self) { c in
                            let day = cal.date(byAdding: .day, value: r * 7 + c, to: first) ?? first
                            let inMonth = cal.isDate(day, equalTo: start, toGranularity: .month)
                            let isToday = day == today
                            let busy = inMonth && !(model.days[day] ?? []).isEmpty
                            Text(day, format: .dateTime.day())
                                .font(.system(size: unit, weight: isToday ? .semibold : .regular))
                                .foregroundStyle(isToday ? Color.white
                                                 : inMonth ? (cal.isDateInWeekend(day) ? Color.secondary : Color.primary)
                                                 : Color.secondary.opacity(0.45))
                                .frame(maxWidth: .infinity, minHeight: unit * 1.55)
                                .background {
                                    if isToday { Circle().fill(.red).frame(width: unit * 1.7, height: unit * 1.7) }
                                    else if busy { Circle().fill(Color.primary.opacity(0.09)).frame(width: unit * 1.7, height: unit * 1.7) }
                                }
                                .contentShape(Rectangle())
                                .onTapGesture { if inMonth { openDay(day) } }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Day and week

/// The hours of one day, or of a week: all-day events in a row on top, the
/// hours with each event as a block where it happens, the weekend a shade
/// darker, a red line and the time for now. A click picks an event, a double
/// click opens it; a double click on an empty place makes a new one there, to
/// the quarter of an hour.
private struct MacHours: View {
    let days: [Date]
    let model: CalendarStore
    let create: (Date) -> Void
    @State private var lift: Lift?
    /// A whole-day event carried along the row, and how many days on.
    @State private var carried: (id: String, by: Int)?

    @Environment(\.colorScheme) private var scheme
    @Bindable private var state = MacCalState.shared
    /// The height of an hour: the system calendar shows twelve hours at a time in the window,
    /// so an hour is a twelfth of the height the hours have.
    @State private var hour: CGFloat = 52
    private let gutter: CGFloat = 60
    @AppStorage(WeekNumbers.key) private var weekNumbers = false
    private static let hoursShown: CGFloat = 12

    var body: some View {
        VStack(spacing: 0) {
            if days.count > 1 { header }
            Divider()
            if days.contains(where: { !(model.days[$0] ?? []).filter(\.allDay).isEmpty }) {
                allDay
                Divider()
            }
            GeometryReader { outer in
            ScrollViewReader { proxy in
                ScrollView {
                    GeometryReader { geo in
                        let column = (geo.size.width - gutter) / CGFloat(max(days.count, 1))
                        ZStack(alignment: .topLeading) {
                            weekend(column: column)
                            grid
                            ForEach(Array(days.enumerated()), id: \.offset) { index, day in
                                if index > 0 {
                                    Rectangle().fill(.quaternary).frame(width: 1, height: hour * 24)
                                        .offset(x: gutter + column * CGFloat(index))
                                }
                                ForEach(blocks(for: day)) { b in
                                    block(b, x: gutter + column * CGFloat(index), width: column)
                                        .opacity(lift?.event.id == b.event.id ? 0.35 : 1)
                                        .simultaneousGesture(carry(b, column: column))
                                        .background(alignment: .topLeading) { Color.clear.frame(width: 20, height: 12).modifier(Spot(id: "h|" + b.event.id)).offset(x: gutter + column * CGFloat(index) + 30, y: b.y + b.height / 2 - 6) }
                                }
                            }
                            if let l = lift { lifted(l, column: column) }
                            now(column: column)
                        }
                        .coordinateSpace(.named("macHours"))
                        .contentShape(Rectangle())
                        .gesture(SpatialTapGesture(count: 2).onEnded { tap in
                            let i = min(max(Int((tap.location.x - gutter) / column), 0), days.count - 1)
                            let minutes = (Double(tap.location.y / CGFloat(hour)) * 60 / 15).rounded(.down) * 15
                            create(Calendar.current.startOfDay(for: days[i]).addingTimeInterval(min(max(minutes, 0), 23 * 60 + 45) * 60))
                        })
                        .onTapGesture { state.picked = nil }
                    }
                    .frame(height: hour * 24)
                }
                .onAppear {
                    hour = max(outer.size.height / Self.hoursShown, 24)
                    // Today with now in the middle, another day from the morning.
                    let today = days.contains(where: Calendar.current.isDateInToday)
                    let h = today ? Calendar.current.component(.hour, from: .now) : 7
                    DispatchQueue.main.async { proxy.scrollTo("h\(h)", anchor: today ? .center : .top) }
                }
                .onChange(of: outer.size.height) { _, height in hour = max(height / Self.hoursShown, 24) }
            }
            }
        }
    }

    /// The days' names over their columns: the weekday, then the number; today's number in red.
    private var header: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: gutter, height: 1)
                .overlay(alignment: .trailing) {
                    if weekNumbers, let first = days.first {
                        Text(WeekNumbers.short(of: first)).font(.callout).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.7).fixedSize(horizontal: false, vertical: true)
                            .padding(.trailing, 10)
                    }
                }
            ForEach(days, id: \.self) { day in
                let today = Calendar.current.isDateInToday(day)
                HStack(spacing: 5) {
                    Text(day, format: .dateTime.weekday(.abbreviated))
                        .foregroundStyle(today ? Color.red : Color.primary)
                    Text(day, format: .dateTime.day())
                        .fontWeight(today ? .semibold : .regular)
                        .foregroundStyle(today ? Color.white : Color.primary)
                        .frame(minWidth: 24, minHeight: 24)
                        .background { if today { Circle().fill(.red) } }
                }
                .font(.title3)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { MacCalState.shared.go(to: day) }
            }
        }
        .padding(.vertical, 4)
    }

    /// The all-day events of the shown days, each one bar from its first shown day to its last, as the
    /// system calendar draws them; bars that would overlap go one under the other.
    private var allDayBars: [(event: CalEvent, first: Int, last: Int, row: Int)] {
        var spans: [String: (event: CalEvent, first: Int, last: Int)] = [:]
        var order: [String] = []
        for (i, day) in days.enumerated() {
            for e in (model.days[day] ?? []).filter(\.allDay) {
                if let have = spans[e.id] { spans[e.id] = (have.event, have.first, i) } else { spans[e.id] = (e, i, i); order.append(e.id) }
            }
        }
        let sorted = order.compactMap { spans[$0] }.sorted { ($0.first, -($0.last - $0.first)) < ($1.first, -($1.last - $1.first)) }
        var rowEnds: [Int] = []
        var out: [(CalEvent, Int, Int, Int)] = []
        for span in sorted {
            if let r = rowEnds.firstIndex(where: { $0 < span.first }) {
                rowEnds[r] = span.last; out.append((span.event, span.first, span.last, r))
            } else {
                rowEnds.append(span.last); out.append((span.event, span.first, span.last, rowEnds.count - 1))
            }
        }
        return out
    }

    private var allDay: some View {
        let bars = allDayBars
        let rows = (bars.map(\.row).max() ?? 0) + 1
        let rowHeight: CGFloat = 22
        return HStack(alignment: .top, spacing: 0) {
            Text("весь день").font(.caption).foregroundStyle(.secondary)
                .frame(width: gutter - 8, alignment: .trailing).padding(.top, 5)
            Spacer().frame(width: 8)
            GeometryReader { geo in
                let column = geo.size.width / CGFloat(max(days.count, 1))
                ZStack(alignment: .topLeading) {
                    ForEach(bars, id: \.event.id) { bar in
                        let e = bar.event
                        let picked = state.picked == e.id
                        HStack(spacing: 4) {
                            EventSign(event: e, picked: picked).imageScale(.small)
                            Text(e.title.isEmpty ? String(localized: "Без названия") : e.title).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .font(.callout.weight(.semibold))
                        .strikethrough(e.looksStruck)
                        .foregroundStyle(picked ? Color.white : e.ink(dark: scheme == .dark))
                        .padding(.horizontal, 9)
                        .frame(width: column * CGFloat(bar.last - bar.first + 1) - 3, height: rowHeight - 2)
                        .background(picked ? e.color : e.fill(dark: scheme == .dark).opacity(e.fillOpacity),
                                    in: Capsule())
                        .overlay { EventReplyMarks(event: e, shape: Capsule(), picked: picked) }
                        .opacity(picked ? e.replyOpacity : e.pageOpacity)
                        .macEventClicks(e, in: "allday-\(bar.first)")
                        .simultaneousGesture(DragGesture(minimumDistance: 5, coordinateSpace: .global)
                            .onChanged { v in
                                guard days.count > 1, model.canMove(e) else { return }
                                if carried == nil { state.popover = nil; state.picked = e.id }
                                let by = min(max(Int((v.translation.width / column).rounded()), -bar.last), days.count - 1 - bar.first)
                                if carried?.by != by { withAnimation(Motion.snappy) { carried = (e.id, by) } }
                            }
                            .onEnded { _ in
                                guard let c = carried else { return }
                                carried = nil
                                let cal = Calendar.current
                                guard c.by != 0, let start = cal.date(byAdding: .day, value: c.by, to: e.start), let end = cal.date(byAdding: .day, value: c.by, to: e.end) else { return }
                                if model.reschedule(e, start: start, end: end) { state.picked = e.moved(start: start, end: end).id } else { Haptics.play(.failure) }
                            })
                        .offset(x: column * CGFloat(bar.first + (carried?.id == e.id ? carried?.by ?? 0 : 0)) + 1, y: CGFloat(bar.row) * rowHeight)
                    }
                }
            }
            .frame(height: CGFloat(rows) * rowHeight)
        }
        .padding(.vertical, 4)
    }

    /// Saturday and Sunday a shade darker, as in the system calendar.
    private func weekend(column: CGFloat) -> some View {
        ForEach(Array(days.enumerated()), id: \.offset) { i, day in
            if days.count > 1, Calendar.current.isDateInWeekend(day) {
                Rectangle().fill(Color.primary.opacity(scheme == .dark ? 0.035 : 0.03))
                    .frame(width: column, height: hour * 24)
                    .offset(x: gutter + column * CGFloat(i))
            }
        }
    }

    private var grid: some View {
        VStack(spacing: 0) {
            ForEach(0..<24, id: \.self) { h in
                ZStack(alignment: .topLeading) {
                    Rectangle().fill(.quaternary).frame(height: 1).padding(.leading, gutter)
                    if h > 0 {
                        TimelineView(.everyMinute) { context in
                            // The hour's name gives way to the red time of now when they meet.
                            let near = abs(minutesOfDay(context.date) - Double(h * 60)) < 16
                                && days.contains(where: Calendar.current.isDateInToday)
                            Text(hourName(h)).font(.caption).foregroundStyle(.secondary)
                                .opacity(near ? 0 : 1)
                                .frame(width: gutter - 10, alignment: .trailing).offset(y: -8)
                        }
                    }
                }
                .frame(height: hour, alignment: .topLeading)
                .id("h\(h)")
            }
        }
    }

    /// The event as it is being carried or stretched by the pointer, and its times then.
    private struct Lift { let event: CalEvent; let part: Part; var start: Date; var end: Date }
    private enum Part { case whole, top, bottom }

    /// Taken in the middle it goes to another hour or day, at its upper or lower edge it is stretched; to the quarter of
    /// an hour. A reminder is a moment and is only moved.
    private func carry(_ b: Block, column: CGFloat) -> some Gesture {
        let e = b.event
        return DragGesture(minimumDistance: 4, coordinateSpace: .named("macHours"))
            .onChanged { v in
                guard model.canMove(e) else { return }
                let edge = min(7, b.height / 4), from = v.startLocation.y - b.y
                let part = lift?.part ?? (e.isReminder ? .whole : from < edge ? .top : from > b.height - edge ? .bottom : .whole)
                if lift == nil { state.popover = nil; state.picked = e.id }
                let cal = Calendar.current, by = (Double(v.translation.height / hour) * 4).rounded() * 900
                switch part {
                case .whole:
                    func place(_ x: CGFloat) -> Int { min(max(Int(((x - gutter) / column).rounded(.down)), 0), days.count - 1) }
                    let there = cal.date(byAdding: .day, value: place(v.location.x) - place(v.startLocation.x), to: e.start) ?? e.start
                    let day = cal.startOfDay(for: there), last = cal.date(bySettingHour: 23, minute: 45, second: 0, of: day) ?? day
                    let start = min(max(there.addingTimeInterval(by), day), last)
                    lift = Lift(event: e, part: part, start: start, end: start.addingTimeInterval(e.end.timeIntervalSince(e.start)))
                case .top: lift = Lift(event: e, part: part, start: min(e.start.addingTimeInterval(by), e.end.addingTimeInterval(-900)), end: e.end)
                case .bottom: lift = Lift(event: e, part: part, start: e.start, end: max(e.end.addingTimeInterval(by), e.start.addingTimeInterval(900)))
                }
            }
            .onEnded { _ in
                guard let l = lift else { return }
                withAnimation(Motion.smooth) {
                    lift = nil
                    guard l.start != e.start || l.end != e.end else { return }
                    if model.reschedule(e, start: l.start, end: l.end) {
                        let moved = e.moved(start: l.start, end: l.end)
                        (state.picked, state.pickedEvent) = (moved.id, moved)
                        if let i = days.firstIndex(where: { Calendar.current.isDate($0, inSameDayAs: l.start) }) { state.pickedPlace = "hours-\(Int(gutter + column * CGFloat(i)))" }
                    } else { Haptics.play(.failure) }
                }
            }
    }

    private func lifted(_ l: Lift, column: CGFloat) -> some View {
        let day = Calendar.current.startOfDay(for: l.start), i = days.firstIndex { Calendar.current.isDate($0, inSameDayAs: l.start) } ?? 0
        let y = l.start.timeIntervalSince(day) / 3600 * hour, length = max(l.end.timeIntervalSince(l.start) / 3600 * hour, 20)
        let top = l.start.formatted(.dateTime.hour().minute())
        return VStack(alignment: .leading, spacing: 1) {
            Text(l.event.title.isEmpty ? String(localized: "Без названия") : l.event.title).fontWeight(.semibold).lineLimit(1)
            if length >= 34 { Text(l.event.isReminder ? top : "\(top)–\(l.end.formatted(.dateTime.hour().minute()))").font(.callout).lineLimit(1) }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8).padding(.vertical, 2)
        .frame(width: column - 3, height: length - 1, alignment: .topLeading)
        .background(l.event.color, in: RoundedRectangle(cornerRadius: 5))
        .shadow(color: .black.opacity(0.22), radius: 8, y: 4)
        .overlay(alignment: .topLeading) {
            Text(l.part == .bottom ? l.end.formatted(.dateTime.hour().minute()) : top)
                .font(.caption.weight(.semibold)).foregroundStyle(.white)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(l.event.color, in: Capsule())
                .fixedSize()
                .offset(x: 4, y: l.part == .bottom ? length + 2 : -18)
        }
        .offset(x: gutter + column * CGFloat(i) + 1, y: y + 1)
        .allowsHitTesting(false)
    }

    private func hourName(_ h: Int) -> String {
        let date = Calendar.current.date(bySettingHour: h, minute: 0, second: 0, of: .now) ?? .now
        return date.formatted(.dateTime.hour().minute())
    }

    private func minutesOfDay(_ date: Date) -> Double {
        let cal = Calendar.current
        return Double(cal.component(.hour, from: date) * 60 + cal.component(.minute, from: date))
    }

    private struct Block: Identifiable {
        let event: CalEvent
        let at: HourPlace
        var y: CGFloat { at.y }
        var height: CGFloat { at.height }
        var id: String { event.id }
    }

    /// Where each timed event goes, as on the iPhone (`HourPlace`).
    private func blocks(for day: Date) -> [Block] {
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: day)
        let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart
        let items = (model.days[day] ?? []).filter { !$0.allDay }.map { e -> (event: CalEvent, from: Date, to: Date) in
            let s = max(e.start, dayStart)
            return (e, s, max(min(e.end, dayEnd), s.addingTimeInterval(20 * 60)))
        }.sorted { $0.from != $1.from ? $0.from < $1.from : $0.to > $1.to }
        let places = HourPlace.places(items.map { ($0.from, $0.to) }, since: dayStart, hour: CGFloat(hour), lowest: 20)
        return zip(items, places).map { Block(event: $0.event, at: $1) }
    }

    /// An event as the system calendar draws it: a tint of its calendar's colour
    /// with a bar of the colour on the left; the title, then the time and place.
    /// Picked, it is filled with the colour and its words turn white. Past events
    /// are paler (`pageOpacity`).
    private func block(_ b: Block, x: CGFloat, width: CGFloat) -> some View {
        let (left, w) = b.at.span(in: width)
        let e = b.event
        let picked = state.picked == e.id
        let ink = picked ? Color.white : e.ink(dark: scheme == .dark)
        // Its words stay above what lies over it.
        let free = min(b.height, b.at.clear), short = free < 34
        // The room the words have: the block less the bar with its margins, the padding and a symbol.
        let lineWidth = w - 2 - 11 - 5 - 16
        let repeats = e.remote?.hasRepeat == true
        return HStack(alignment: e.isReminder ? .center : .top, spacing: 0) {
            // The bar lies on the block, as in the system calendar: a thin rounded stick kept off
            // the block's edges, not the block's own left edge.
            if e.isReminder {
                Image(systemName: e.glyph).font(.callout.weight(.semibold))
                    .foregroundStyle(picked ? Color.white : e.color)
                    .padding(.leading, 4)
                    .onTapGesture { e.toggleReminder() }
            } else {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(picked ? Color.white.opacity(0.6) : e.ink(dark: scheme == .dark))
                    .frame(width: 3)
                    .padding(.vertical, 3).padding(.leading, 3)
            }
            VStack(alignment: .leading, spacing: 1) {
                if short {
                    (Text(e.title.isEmpty ? String(localized: "Без названия") : e.title).fontWeight(.semibold)
                        + Text("  ") + Text(e.start, format: .dateTime.hour().minute()))
                        .lineLimit(1)
                } else {
                    // As the system calendar: the title, then the place by a pin, then the time by a
                    // clock, each line only while there is room for it.
                    let line: CGFloat = 17
                    let rows = Int((free - 6) / line)
                    let place = !e.location.isEmpty && rows >= 3
                    let titleRows = max(1, rows - (place ? 3 : 1))
                    Text(e.title.isEmpty ? String(localized: "Без названия") : e.title)
                        .fontWeight(.semibold).lineLimit(titleRows)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, repeats ? 14 : 0)
                        .overlay(alignment: .topTrailing) {
                            if repeats { Image(systemName: "repeat").imageScale(.small).padding(.top, 2) }
                        }
                    if place {
                        // A word wider than the line is cut at the end, never broken in two
                        // ("Gebäud / e"), as the system calendar does.
                        Label { Text(e.location).lineLimit(MacWords.fits(e.location, in: lineWidth) ? 2 : 1) }
                            icon: { Image(systemName: "location.circle") }
                            .labelStyle(MacEventLineStyle())
                    }
                    if rows >= 2 {
                        Label {
                            // Too narrow for both: when it begins, never "10:00–…".
                            ViewThatFits(in: .horizontal) {
                                Text("\(e.start.formatted(.dateTime.hour().minute()))–\(e.end.formatted(.dateTime.hour().minute()))")
                                Text(e.start, format: .dateTime.hour().minute())
                            }
                            .lineLimit(1)
                        } icon: { Image(systemName: "clock") }
                            .labelStyle(MacEventLineStyle())
                    }
                }
            }
            .font(.callout)
            .strikethrough(e.looksStruck)
            .foregroundStyle(ink)
            .padding(.leading, 5).padding(.trailing, 4).padding(.vertical, short ? 1 : 3)
            Spacer(minLength: 0)
        }
        .frame(width: w - 2, height: b.height - 1, alignment: e.isReminder ? .leading : .topLeading)
        .background(picked ? e.color : e.fill(dark: scheme == .dark).opacity(e.fillOpacity), in: RoundedRectangle(cornerRadius: 5))
        .overlay { EventReplyMarks(event: e, shape: RoundedRectangle(cornerRadius: 5), picked: picked) }
        .clipShape(RoundedRectangle(cornerRadius: 5))
        // Over an earlier event, perhaps of the same colour: a thin edge of the page's colour parts the two.
        .background { if b.at.over { RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)).padding(-1) } }
        .opacity(picked ? e.replyOpacity : e.pageOpacity)
        .macEventClicks(e, in: "hours-\(Int(x))")
        .offset(x: x + left + 1, y: b.y + 1)
    }

    /// Now: the time in red in the gutter, a red line with a dot over today, a
    /// fainter one over the other days of the week.
    @ViewBuilder private func now(column: CGFloat) -> some View {
        if let i = days.firstIndex(where: Calendar.current.isDateInToday) {
            TimelineView(.everyMinute) { context in
                let y = minutesOfDay(context.date) / 60 * hour
                ZStack(alignment: .topLeading) {
                    Text(context.date, format: .dateTime.hour().minute())
                        .font(.caption.weight(.semibold)).foregroundStyle(.red)
                        .frame(width: gutter - 10, alignment: .trailing)
                        .offset(y: y - 8)
                    if days.count > 1 {
                        Rectangle().fill(.red.opacity(0.35)).frame(width: column * CGFloat(days.count), height: 1)
                            .offset(x: gutter, y: y)
                    }
                    Rectangle().fill(.red).frame(width: column, height: 1.5)
                        .offset(x: gutter + column * CGFloat(i), y: y - 0.25)
                    Circle().fill(.red).frame(width: 8, height: 8)
                        .offset(x: gutter + column * CGFloat(i) - 4, y: y - 3.5)
                }
            }
            .allowsHitTesting(false)
        }
    }
}

// MARK: - The pane of the day view

/// The right side of the day view, as in the system calendar: the month to move
/// about in, and the picked event with what it says (or the day's events when
/// none is picked).
private struct MacDayPane: View {
    let model: CalendarStore
    let day: Date
    @Bindable private var state = MacCalState.shared

    var body: some View {
        let events = (model.days[Calendar.current.startOfDay(for: day)] ?? []).sorted { ($0.allDay ? 0 : 1, $0.start) < ($1.allDay ? 0 : 1, $1.start) }
        VStack(alignment: .leading, spacing: 0) {
            MacSidebarMonth().padding(.horizontal, 6).padding(.top, 4)
            Divider()
            ScrollView {
                if let e = events.first(where: { $0.id == state.picked }) {
                    MacEventSummary(model: model, event: e)
                } else if events.isEmpty {
                    Text("Нет событий").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.top, 40)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(events) { e in
                            HStack(alignment: .top, spacing: 8) {
                                RoundedRectangle(cornerRadius: 1.5).fill(e.color).frame(width: 3, height: 34)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(e.title.isEmpty ? String(localized: "Без названия") : e.title).fontWeight(.semibold)
                                    Text(e.allDay ? String(localized: "весь день")
                                         : "\(e.start.formatted(.dateTime.hour().minute()))–\(e.end.formatted(.dateTime.hour().minute()))")
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .macEventClicks(e, in: "pane")
                        }
                    }
                    .padding(16)
                }
            }
        }
    }
}

/// What an event says, in the day view's pane: the title in its colour, the
/// place, the day and hours, the calendar, the people asked, the notes.
private struct MacEventSummary: View {
    let model: CalendarStore
    let event: CalEvent
    @Bindable private var state = MacCalState.shared

    var body: some View {
        let e = event
        let calendar = model.sources.flatMap(\.calendars).first { $0.id == e.calendarID }
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(e.title.isEmpty ? String(localized: "Без названия") : e.title)
                    .font(.title2.weight(.semibold)).strikethrough(e.looksStruck)
                if !e.location.isEmpty { MapsLink(address: e.location) }
            }
            Divider()
            VStack(alignment: .leading, spacing: 3) {
                Text(e.start.formatted(.dateTime.weekday(.wide).day().month(.wide).year()))
                if e.allDay {
                    Text("весь день").foregroundStyle(.secondary)
                } else {
                    Text("\(e.start.formatted(.dateTime.hour().minute()))–\(e.end.formatted(.dateTime.hour().minute()))")
                        .foregroundStyle(.secondary)
                }
            }
            if let calendar {
                HStack(spacing: 6) {
                    Circle().fill(calendar.color).frame(width: 9, height: 9)
                    Text(calendar.title)
                }
            }
            if !e.organizer.isEmpty {
                LabeledContent("Организатор", value: e.organizer)
            }
            if !e.attendees.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Участники").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(e.attendees, id: \.email) { a in
                        Text(a.name.isEmpty ? a.email : a.name).font(.callout)
                    }
                }
            }
            if !e.notes.isEmpty {
                Divider()
                Text(e.notes).font(.callout).textSelection(.enabled)
            }
            Button("Подробнее") { state.open(e, in: "summary") }
                .padding(.top, 4)
                .macEventPopover(e, in: "summary")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// An address that opens in Apple Maps when clicked.
struct MapsLink: View {
    let address: String

    var body: some View {
        Button {
            Task { await PlaceMaps.open(address) }
        } label: {
            Label(address, systemImage: "mappin.and.ellipse").foregroundStyle(.secondary).multilineTextAlignment(.leading)
        }
        .buttonStyle(.plain)
        .help("Открыть в Картах")
    }
}

// MARK: - Calendar info

/// Colours of calendars from the sidebar's menu and the info window.
@MainActor
enum MacCalendarColors {
    /// A filled circle in the colour, for menus (where symbols are drawn in one colour).
    static func dot(_ rgb: [Double], size: CGFloat = 14) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    /// Gives the calendar the colour, keeping its name.
    static func apply(_ rgb: [Double], to cal: CalInfo) {
        let model = CalendarStore.shared
        Task {
            if CalendarStore.isRemote(cal.id) {
                _ = await model.update(calendar: cal.id, title: nil, rgb: rgb)
            } else {
                _ = model.edit(calendar: cal.id, title: nil, rgb: rgb)
            }
        }
    }
}

/// The system colour panel, for "Custom Colour…". The colour is passed on once the person has
/// stopped dragging for a moment, so a server calendar is not changed on every step of a drag.
@MainActor
final class MacColorPanel: NSObject {
    static let shared = MacColorPanel()
    private var onChange: (([Double]) -> Void)?
    private var pending: Task<Void, Never>?

    func open(_ rgb: [Double], onChange: @escaping ([Double]) -> Void) {
        let panel = NSColorPanel.shared
        self.onChange = nil
        panel.showsAlpha = false
        panel.color = NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        self.onChange = onChange
        panel.setTarget(self)
        panel.setAction(#selector(changed(_:)))
        panel.isContinuous = true
        panel.orderFront(nil)
    }

    /// Stops passing colours on (the window that asked is gone).
    func close() {
        onChange = nil
        pending?.cancel()
        NSColorPanel.shared.setTarget(nil)
        NSColorPanel.shared.close()
    }

    @objc private func changed(_ panel: NSColorPanel) {
        guard let color = panel.color.usingColorSpace(.sRGB), let onChange else { return }
        let rgb = [Double(color.redComponent), Double(color.greenComponent), Double(color.blueComponent)]
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            onChange(rgb)
        }
    }
}

/// "Get Info" of a calendar, as the system calendar of the Mac draws it: the app's icon, the
/// name with the colour beside it, whether to ignore alerts, Cancel and OK. The same window makes
/// a new calendar.
struct MacCalendarInfoSheet: View {
    let model: CalendarStore
    /// nil: a new calendar.
    let calendar: CalInfo?
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var rgb: [Double]
    @State private var account: String
    @State private var ignoreAlerts: Bool
    @State private var problem: String?
    @State private var busy = false

    init(model: CalendarStore, calendar: CalInfo?) {
        self.model = model
        self.calendar = calendar
        _name = State(initialValue: calendar?.title ?? "")
        _rgb = State(initialValue: calendar?.rgb ?? CalendarPalette.named[4].rgb)
        _ignoreAlerts = State(initialValue: calendar.map { !CalendarAlerts.isOn($0.id) } ?? false)
        _account = State(initialValue: model.defaultAccountForNewCalendar ?? model.accountsForNewCalendar.first?.id ?? "")
    }

    private var canRename: Bool { calendar == nil || calendar?.renamable == true }
    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    private var title: String {
        guard let calendar else { return String(localized: "Новый календарь") }
        return String(localized: "Информация о «\(calendar.title)»")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 18) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 14) {
                    Text(title).font(.headline).lineLimit(1)
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 12) {
                        GridRow {
                            Text("Имя:").gridColumnAlignment(.trailing)
                            HStack(spacing: 8) {
                                TextField("", text: $name)
                                    .textFieldStyle(.roundedBorder)
                                    .disabled(!canRename)
                                    .onSubmit(save)
                                colorPopup
                            }
                        }
                        if calendar == nil, model.accountsForNewCalendar.count > 1 {
                            GridRow {
                                Text("Учётная запись:")
                                Picker("", selection: $account) {
                                    ForEach(model.accountsForNewCalendar, id: \.id) { Text($0.title).tag($0.id) }
                                }
                                .labelsHidden()
                                .fixedSize()
                            }
                        }
                        if let calendar, calendar.remote {
                            GridRow {
                                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                                Toggle("Игнорировать уведомления", isOn: $ignoreAlerts)
                                    .toggleStyle(.checkbox)
                            }
                        }
                    }
                }
            }
            if let note {
                Divider().padding(.top, 18)
                Text(note)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
            }
            if let problem {
                Text(problem).font(.callout).foregroundStyle(.red).padding(.top, 10)
            }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("OK", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || (canRename && trimmed.isEmpty))
            }
            .controlSize(.large)
            .padding(.top, 20)
        }
        .padding(20)
        .frame(width: 520)
        .onDisappear { MacColorPanel.shared.close() }
    }

    /// The grey note under the fields, only when there is something to say.
    private var note: String? {
        guard let calendar else { return nil }
        if calendar.remote, !calendar.writable {
            return String(localized: "Это общий календарь: его владелец открыл его вам только для чтения.")
        }
        if !canRename {
            return String(localized: "Имя этого календаря меняется там, где вы им управляете. Цвет меняется только на этом Mac.")
        }
        return nil
    }

    /// The colour beside the name: the dot and the arrows of a pop-up, the named colours and "Other…".
    private var colorPopup: some View {
        Menu {
            ForEach(CalendarPalette.named.indices, id: \.self) { i in
                Button {
                    rgb = CalendarPalette.named[i].rgb
                } label: {
                    Label { Text(CalendarPalette.named[i].name) } icon: { Image(nsImage: MacCalendarColors.dot(CalendarPalette.named[i].rgb)) }
                }
            }
            Divider()
            Button("Другой цвет…") {
                MacColorPanel.shared.open(rgb) { rgb = $0 }
            }
        } label: {
            Image(nsImage: MacCalendarColors.dot(rgb, size: 16))
        }
        .menuStyle(.button)
        .fixedSize()
        .help("Цвет")
    }

    private func save() {
        guard !busy, !(canRename && trimmed.isEmpty) else { return }
        busy = true
        Task {
            if let calendar {
                if calendar.remote, CalendarAlerts.isOn(calendar.id) == ignoreAlerts {
                    CalendarAlerts.set(calendar.id, on: !ignoreAlerts)
                    model.refreshAlerts()
                }
                let newTitle = canRename && trimmed != calendar.title ? trimmed : nil
                let ok: Bool
                if newTitle == nil, CalendarPalette.index(of: rgb) == CalendarPalette.index(of: calendar.rgb),
                   zip(rgb, calendar.rgb).allSatisfy({ abs($0 - $1) < 0.003 }) {
                    ok = true
                } else if CalendarStore.isRemote(calendar.id) {
                    ok = await model.update(calendar: calendar.id, title: newTitle, rgb: rgb)
                } else {
                    ok = model.edit(calendar: calendar.id, title: newTitle, rgb: rgb)
                }
                problem = ok ? nil : String(localized: "Не получилось сохранить")
            } else {
                problem = await model.create(calendar: trimmed, rgb: rgb, in: account.isEmpty ? nil : account)
            }
            busy = false
            if problem == nil { dismiss() }
        }
    }
}

/// A line under an event's title: a small symbol, then the words, both in the event's colour.
private struct MacEventLineStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

/// Whether every word of a text fits on one line of an event block, in the block's font.
@MainActor
enum MacWords {
    private static var cache: [String: CGFloat] = [:]

    static func fits(_ text: String, in width: CGFloat) -> Bool {
        widest(text) <= width
    }

    private static func widest(_ text: String) -> CGFloat {
        if let w = cache[text] { return w }
        let font = NSFont.preferredFont(forTextStyle: .callout)
        let w = text.split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map { (String($0) as NSString).size(withAttributes: [.font: font]).width }
            .max() ?? 0
        if cache.count > 2000 { cache.removeAll() }
        cache[text] = w
        return w
    }
}

// MARK: - Sharing

/// "Sharing Settings" of the system calendar on the Mac, in a popover by the calendar: its name,
/// "Shared With:" the people with how far each has answered, "Add Person…", "Public Calendar",
/// Done. A person's menu changes what they may do or stops sharing with them.
struct MacSharingWindow: View {
    let model: CalendarStore
    let calendar: CalInfo
    /// Told whether the calendar is shared, each time the server has said.
    let changed: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sharing: CalendarSharing?
    @State private var publicLink = ""
    @State private var busy = false
    @State private var problem: String?
    @State private var adding = false

    /// A calendar of a calendar server the app reads itself, which can be asked about sharing.
    static func isServerCalendar(_ calendar: CalInfo) -> Bool {
        guard calendar.remote, let p = CalendarStore.parts(of: calendar.id) else { return false }
        return p.account != "local" && p.account != "subs"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(calendar.title)
                .font(.title3.bold())
                .lineLimit(1)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
            if !Self.isServerCalendar(calendar) {
                if let info = model.appleSharing(of: calendar.id) { AppleSharingPeople(info: info) }
                if CalendarStore.isRemote(calendar.id) { note("Этот календарь хранится только в этом приложении. Делиться можно календарём iCloud или почтового аккаунта с сервером календарей.") }
                else { AppleSharingSteps(what: .calendar) }
            } else if let sharing {
                if !sharing.supported {
                    note("Этот сервер не предлагает общий доступ по CalDAV. Делитесь календарём там, где вы им управляете (например, в iCloud или на сервере).")
                } else {
                    peopleSection(sharing)
                    if sharing.publishSupported, !sharing.sharedWithMe { publicSection }
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Готово") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
            }
        }
        .padding(14)
        .frame(width: 320)
        .sheet(isPresented: $adding) {
            AddPersonSheet(model: model, calendar: calendar) { await load() }
        }
        .task { await load() }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func peopleSection(_ sharing: CalendarSharing) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if sharing.sharedWithMe {
                Text("Владелец: \(sharing.owner.split(separator: "/").last.map(String.init) ?? sharing.owner)")
                    .foregroundStyle(.secondary)
            } else {
                Text("Общий доступ:").foregroundStyle(.secondary)
            }
            ForEach(sharing.people, id: \.address) { person in
                HStack(spacing: 8) {
                    statusMark(person.status)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(name(person)).lineLimit(1)
                        Text(person.readOnly ? "Только просмотр" : "Просмотр и изменение")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if !sharing.sharedWithMe {
                        Menu {
                            personMenu(person)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.button)
                        .buttonStyle(.borderless)
                        .menuIndicator(.hidden)
                        .fixedSize()
                    }
                }
                .contextMenu { if !sharing.sharedWithMe { personMenu(person) } }
            }
            if sharing.people.isEmpty, !sharing.sharedWithMe {
                Text("Пока ни с кем").foregroundStyle(.tertiary)
            }
            if !sharing.sharedWithMe {
                Button { adding = true } label: { Label("Добавить человека…", systemImage: "person.badge.plus") }
                    .buttonStyle(.borderless)
                    .padding(.top, 2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder private func personMenu(_ person: CalendarSharee) -> some View {
        Button { set(person, readOnly: false) } label: {
            if !person.readOnly { Label("Просмотр и изменение", systemImage: "checkmark") } else { Text("Просмотр и изменение") }
        }
        Button { set(person, readOnly: true) } label: {
            if person.readOnly { Label("Только просмотр", systemImage: "checkmark") } else { Text("Только просмотр") }
        }
        Divider()
        Button("Прекратить доступ", role: .destructive) {
            Task {
                problem = await model.unshare(calendar: calendar.id, with: person.address)
                await load()
            }
        }
    }

    private var publicSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Публичный календарь", isOn: Binding(
                get: { !publicLink.isEmpty },
                set: { on in
                    busy = true
                    Task {
                        let result = await model.publish(calendar: calendar.id, on: on)
                        publicLink = result.link
                        problem = result.problem
                        busy = false
                    }
                }))
                .toggleStyle(.checkbox)
                .disabled(busy)
            Text("Разрешить всем, у кого есть ссылка, следить за этим календарём (только просмотр).")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 20)
            if !publicLink.isEmpty {
                HStack {
                    Text(publicLink).font(.caption).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(publicLink, forType: .string)
                    } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless)
                        .help(Text("Скопировать ссылку"))
                }
                .padding(.leading, 20)
            }
        }
    }

    private func name(_ p: CalendarSharee) -> String {
        if !p.name.isEmpty { return p.name }
        let bare = p.address.replacingOccurrences(of: "principal:", with: "").replacingOccurrences(of: "mailto:", with: "")
        return bare.split(separator: "/").last.map(String.init) ?? bare
    }

    @ViewBuilder private func statusMark(_ status: String) -> some View {
        switch status {
        case "accepted": Image(systemName: "checkmark.circle").foregroundStyle(.green).help(Text("Принял приглашение"))
        case "declined": Image(systemName: "xmark.circle").foregroundStyle(.red).help(Text("Отклонил приглашение"))
        case "invalid": Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help(Text("Адрес не найден"))
        default: Image(systemName: "clock").foregroundStyle(.secondary).help(Text("Приглашение отправлено"))
        }
    }

    private func set(_ person: CalendarSharee, readOnly: Bool) {
        guard person.readOnly != readOnly else { return }
        Task {
            problem = await model.share(calendar: calendar.id, with: person.address, readOnly: readOnly)
            await load()
        }
    }

    private func load() async {
        guard Self.isServerCalendar(calendar) else { return }
        let info = await model.sharing(of: calendar.id)
        sharing = info ?? CalendarSharing(supported: false, publishSupported: false, sharedWithMe: false, owner: "", publicUrl: "", people: [])
        publicLink = info?.publicUrl ?? ""
        if let info { changed(info.sharedWithMe || !info.people.isEmpty) }
    }
}
#endif
