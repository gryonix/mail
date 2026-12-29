import SwiftUI

/// The Favourites that show something other than letters.
struct OwnScreen: View {
    let scope: ListScope
    var folderStyle = false

    var body: some View {
        switch scope {
        case .upcoming: UpcomingView(folderStyle: folderStyle)
        case .myDay: DayView(folderStyle: folderStyle)
        case .parcels: ParcelsView(folderStyle: folderStyle)
        default: FilesView(folderStyle: folderStyle)
        }
    }
}

extension ListScope {
    /// Not a list of letters: `OwnScreen` shows it.
    var hasOwnScreen: Bool { [.files, .upcoming, .myDay, .parcels].contains(self) }
}

extension ListScope: Identifiable { var id: String { rawValue } }

#if os(iOS)
/// iPhone: a page of the Mailboxes asked for from outside opens in their tab, or by itself when that tab is hidden.
struct OpensPage: ViewModifier {
    let hasTab: Bool
    let open: (ListScope) -> Void
    @Environment(MailStore.self) private var store
    @State private var alone: ListScope?

    func body(content: Content) -> some View {
        content
            .onChange(of: store.requestedPage, initial: true) { _, page in
                guard let page else { return }
                store.requestedPage = nil
                store.selectedMessage = nil
                if hasTab { open(page) } else if page.hasOwnScreen { alone = page } else {
                    alone = nil
                    store.selectScope(page)
                    store.requestedTab = "mail"
                }
            }
            .sheet(item: $alone) { page in
                NavigationStack {
                    OwnScreen(scope: page, folderStyle: true)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть", systemImage: "xmark") { alone = nil } } }
                }
                .environment(\.listOwnsDetail, true)
            }
    }
}
#endif

/// "Upcoming" among the Favourites: tickets and bookings from the letters of every mailbox, the nearest first. A touch
/// opens the letter with everything it holds; beside it stands the way into the calendar.
struct UpcomingView: View {
    var folderStyle = false
    @Environment(MailStore.self) private var store
    @Environment(\.listOwnsDetail) private var ownsDetail
    @State private var typed = ""
    @State private var looking = false
    @State private var opened: CalEvent?
    @State private var adding: String?
    @State private var failed = false
    #if os(macOS)
    @Environment(\.sectionShown) private var sectionShown
    @State private var chosen: String?
    #endif

    private var query: String {
        #if os(macOS)
        store.searchText
        #else
        typed
        #endif
    }

    private var items: [UpcomingItem] {
        let words = query.lowercased().split(separator: " ")
        guard !words.isEmpty else { return store.upcoming }
        return store.upcoming.filter { i in
            let all = [i.event.title, i.event.location, i.letter.subject, i.letter.fromName, i.letter.fromAddr].joined(separator: "\n").lowercased()
            return words.allSatisfy { all.contains($0) }
        }
    }

    var body: some View {
        list
            .listStyle(.inset)
            .overlay {
                if items.isEmpty {
                    if !query.isEmpty {
                        ContentUnavailableView.search(text: query)
                    } else if looking || !store.upcomingRead {
                        ProgressView()
                    } else {
                        ContentUnavailableView("Ничего не предстоит", systemImage: "ticket", description: Text("Билеты и брони из писем появляются здесь сами."))
                    }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    #if os(macOS)
                    MacListHeader(name: Favourites.title(of: .upcoming), subtitle: subtitle)
                    #endif
                    FocusNote(kind: .mailboxes, stands: true)
                }
            }
            .toolbar { tools }
            #if os(iOS)
            .modifier(ListTitle(folderStyle: folderStyle, title: Favourites.title(of: .upcoming), subtitle: subtitle))
            .searchable(text: $typed, prompt: "Событие или место")
            .modifier(TabBarAway(on: folderStyle))
            .modifier(OpensLetter(on: folderStyle && ownsDetail))
            #else
            .navigationTitle("")
            #endif
            .calendarEventSheet(model: CalendarStore.shared, event: $opened)
            .alert("Не получилось сохранить", isPresented: $failed) {
                Button("Понятно", role: .cancel) {}
            } message: {
                Text("Календарь не принял изменения. Проверьте, что в нём можно писать.")
            }
            .task(id: store.shownAccounts.map(\.id)) {
                looking = true
                defer { looking = false }
                await store.readNewLetters()
                await store.refreshUpcoming()
                await store.readOldBookings()
            }
            // Added, moved or deleted in the calendar meanwhile.
            .onChange(of: store.upcoming.map { CalendarStore.shared.days[Calendar.current.startOfDay(for: $0.when.start)]?.count ?? 0 }) { _, _ in
                Task { await store.refreshUpcoming() }
            }
    }

    private var subtitle: String { String(localized: "Событий: \(items.count)") }

    // MARK: Rows

    private var months: [(title: String, items: [UpcomingItem])] {
        var out: [(title: String, items: [UpcomingItem])] = []
        for i in items {
            let name = i.when.start.formatted(.dateTime.month(.wide).year()), title = name.prefix(1).uppercased() + name.dropFirst()
            if out.last?.title == title { out[out.count - 1].items.append(i) } else { out.append((title, [i])) }
        }
        return out
    }

    @ViewBuilder
    private var rows: some View {
        ForEach(months, id: \.title) { month in
            Section(month.title) { ForEach(month.items) { row($0) } }
        }
    }

    #if os(macOS)
    private var list: some View {
        List(selection: $chosen) { rows }
            .contextMenu(forSelectionType: String.self) { ids in if let i = item(ids.first) { menu(i) } }
            .onChange(of: chosen) { _, id in if let i = item(id) { store.selectedMessage = i.letter } }
    }

    private func item(_ id: String?) -> UpcomingItem? { items.first { $0.id == id } }
    #else
    private var list: some View { List { rows } }
    #endif

    private func row(_ i: UpcomingItem) -> some View {
        HStack(spacing: 12) {
            #if os(iOS)
            Button { show(i) } label: { face(i) }.buttonStyle(.plain)
            #else
            face(i)
            #endif
            calendarButton(i)
        }
        #if os(iOS)
        .contextMenu { menu(i) }
        #endif
    }

    private func face(_ i: UpcomingItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            DayTile(date: i.when.start)
            VStack(alignment: .leading, spacing: 2) {
                Text(i.held?.title ?? i.event.title).font(.headline).lineLimit(2)
                Text(EventWhen.text(i.when.start, i.when.end, allDay: i.when.allDay)).font(.subheadline).foregroundStyle(.secondary)
                if !i.event.location.isEmpty { Text(i.event.location).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                Text(i.letter.fromName.isEmpty ? i.letter.fromAddr : i.letter.fromName).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func calendarButton(_ i: UpcomingItem) -> some View {
        if let held = i.held {
            Button { opened = held } label: { Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(.green).frame(width: 44, height: 44).contentShape(Rectangle()) }
                .buttonStyle(.borderless)
                .accessibilityLabel("Уже в календаре")
                .help("Уже в календаре")
        } else if adding == i.id {
            ProgressView().controlSize(.small).frame(width: 44, height: 44)
        } else {
            Menu { CalendarChoices { add(i, $0) } } label: {
                Image(systemName: "calendar.badge.plus").font(.title3).foregroundStyle(.red).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .menuIndicator(.hidden)
            .buttonStyle(.borderless)
            .fixedSize()
            .accessibilityLabel("В календарь")
            .help("В календарь")
        }
    }

    @ViewBuilder
    private func menu(_ i: UpcomingItem) -> some View {
        Button("Показать письмо", systemImage: "envelope") { show(i) }
        if let held = i.held {
            Button("Открыть событие", systemImage: "calendar") { opened = held }
        } else {
            Menu("В календарь", systemImage: "calendar.badge.plus") { CalendarChoices { add(i, $0) } }
        }
        Divider()
        Button("Убрать из списка", systemImage: "eye.slash") {
            Haptics.play(.selection)
            Upcoming.hide(i)
            Motion.run(Motion.smooth) { store.upcoming.removeAll { $0.id == i.id } }
        }
    }

    private func show(_ i: UpcomingItem) {
        Haptics.play(.selection)
        store.selectedMessage = i.letter
    }

    private func add(_ i: UpcomingItem, _ calendar: String) {
        Haptics.play(.selection)
        adding = i.id
        Task {
            let done = await store.addToCalendar(i, calendar)
            adding = nil
            if done { Haptics.play(.success) } else { failed = true }
        }
    }

    @ToolbarContentBuilder
    private var tools: some ToolbarContent {
        #if os(iOS)
        if folderStyle { DefaultToolbarItem(kind: .search, placement: .bottomBar) } else { ToolbarItem { MailboxChooser() } }
        #else
        if sectionShown {
            ToolbarItem { MailboxChooser() }
            ToolbarItem {
                Button { store.compose() } label: { Label("Новое письмо", systemImage: "square.and.pencil") }.help("Новое письмо")
            }
        }
        #endif
    }
}

/// A leaf of the calendar: the month in red, the day under it.
struct DayTile: View {
    let date: Date

    var body: some View {
        VStack(spacing: 0) {
            Text(date, format: .dateTime.month(.abbreviated)).font(.caption2.weight(.bold)).textCase(.uppercase)
                .foregroundStyle(.white).frame(maxWidth: .infinity).padding(.vertical, 2).background(.red)
            Text(date, format: .dateTime.day()).font(.title2.weight(.semibold)).frame(maxHeight: .infinity)
        }
        .frame(width: 46, height: 50)
        .background(.background, in: RoundedRectangle(cornerRadius: 9))
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.quaternary))
        .accessibilityHidden(true)
    }
}

/// Which calendar something goes to: the person decides that each time.
struct CalendarChoices: View {
    let choose: (String) -> Void

    var body: some View {
        ForEach(CalendarStore.shared.writableSources) { source in
            Section(source.title) {
                ForEach(source.calendars) { c in
                    Button { choose(c.id) } label: {
                        Label { Text(CalendarStore.shared.menuTitle(c, in: source)) } icon: { ColorDot.image(c.rgb) }
                    }
                }
            }
        }
    }
}

enum EventWhen {
    /// "Thursday 14 January, 19:30–21:30"
    static func text(_ start: Date, _ end: Date, allDay: Bool) -> String {
        let e = (start: start, end: end, allDay: allDay)
        let cal = Calendar.current
        let day = Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide)
        if e.allDay {
            let last = cal.date(byAdding: .day, value: -1, to: e.end) ?? e.end
            if cal.isDate(last, inSameDayAs: e.start) || last < e.start {
                return e.start.formatted(day) + ", " + String(localized: "весь день")
            }
            return e.start.formatted(day) + " – " + last.formatted(day)
        }
        let time = Date.FormatStyle.dateTime.hour().minute()
        if cal.isDate(e.start, inSameDayAs: e.end) {
            return e.start.formatted(day) + ", " + e.start.formatted(time) + "–" + e.end.formatted(time)
        }
        return e.start.formatted(day.hour().minute()) + " – " + e.end.formatted(day.hour().minute())
    }
}
