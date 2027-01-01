import SwiftUI
import UserNotifications

/// What a day holds, for the screen "My Day" and for the notice of the morning.
struct DayPlan {
    let day: Date
    var events: [CalEvent] = []
    var reminders: [Reminder] = []

    /// `day` is today or later; what is late counts to it.
    @MainActor init(_ day: Date) {
        self.day = day
        let cal = Calendar.current, start = cal.startOfDay(for: day), end = cal.date(byAdding: .day, value: 1, to: start) ?? start
        events = (CalendarStore.shared.days[start] ?? []).filter { !$0.isReminder && !$0.cancelled && $0.reply != .declined && !EventSkips.isSkipped($0) }
            .sorted { $0.allDay != $1.allDay ? $0.allDay : $0.start < $1.start }
        let store = RemindersStore.shared
        reminders = store.items.filter { r in
            guard let due = r.due else { return false }
            return due < end && (!r.completed || store.lingering.contains(r.id))
        }
        .sorted { ($0.due ?? .distantPast, $0.title) < ($1.due ?? .distantPast, $1.title) }
    }
}

/// The overview of the morning: one notice, on the iPhone an island where it can be had (`DayIsland`), at the hour the person chose, with the day's events, its reminders and how
/// many letters wait for an answer. It is made on the device and planned a few days ahead, so that it comes although
/// the app was not opened; whatever changes meanwhile changes the words. A day that holds nothing has no notice.
@MainActor
enum DayBrief {
    /// Minutes from midnight, "0" for never, "-1" for when the person gets up. The Mac has none until it is asked
    /// for: two devices would say the same.
    static let key = "dayBriefTime"
    #if os(iOS)
    static let usual = "-1"
    #else
    static let usual = "0"
    #endif
    nonisolated static let notice = "gm-day-"
    private static let ahead = 4
    private static var planned = false

    private static var setting: Int { Int(UserDefaults.standard.string(forKey: key) ?? usual) ?? 0 }

    /// The moment of the notice on that day: five minutes after an alarm that was stopped, else the hour chosen or
    /// learnt (8:00 until something is).
    private static func moment(on day: Date) -> Date? {
        let cal = Calendar.current, chosen = setting
        guard chosen != 0 else { return nil }
        if cal.isDateInToday(day), let alarm = WakeTimes.alarmToday { return alarm.addingTimeInterval(300) }
        let m = chosen > 0 ? chosen : WakeTimes.expected(on: day) ?? 480
        return cal.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: day)
    }

    /// What was planned, by day, and under which setting: a day that had its notice gets no second one because an
    /// alarm rings later or something new was learnt.
    private struct Plan: Codable { var setting: Int; var at: [String: Date] }
    private static var plans: Plan {
        get { UserDefaults.standard.data(forKey: "dayBriefPlans").flatMap { try? JSONDecoder().decode(Plan.self, from: $0) } ?? Plan(setting: setting, at: [:]) }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "dayBriefPlans") }
    }

    #if DEBUG
    /// For the check: as if today's notice had been shown a minute ago.
    static func pretendTodayCame() { plans.at = plans.at.mapValues { Calendar.current.isDateInToday($0) ? .now.addingTimeInterval(-60) : $0 } }
    #endif

    /// Soon, and once for however much changed together.
    static func changed() {
        guard !planned else { return }
        planned = true
        Task {
            try? await Task.sleep(for: .seconds(3))
            planned = false
            await plan()
        }
    }

    /// `asked`: by the alarm. Then it comes even on a day that holds nothing: whoever set it up waits for it.
    static func plan(asked: Bool = false) async {
        await BirthdayNotice.plan()
        let center = UNUserNotificationCenter.current(), cal = Calendar.current
        let there = await center.pendingNotificationRequests().filter { $0.identifier.hasPrefix(notice) }
        // Nothing is read yet: what was planned before is better than nothing.
        guard asked || setting == 0 || !CalendarStore.shared.days.isEmpty || !RemindersStore.shared.items.isEmpty else { return }
        let store = MailStore.shared, waiting = store.askedRead ? store.askedOfMe.count : SharedInbox.load().waiting?.count ?? 0
        var wanted: [String: (UNMutableNotificationContent, DateComponents)] = [:]
        var onIsland: Set<String> = []
        var before = plans, after = Plan(setting: setting, at: [:])
        if before.setting != setting { before.at = [:] }
        do {
            for n in 0..<ahead {
                guard let day = cal.date(byAdding: .day, value: n, to: cal.startOfDay(for: .now)) else { continue }
                let name = cal.dateComponents([.year, .month, .day], from: day), id = "\(notice)\(name.year!)-\(name.month!)-\(name.day!)"
                if let had = before.at[id], had <= .now { after.at[id] = had; continue }
                guard let at = moment(on: day), at > .now else { continue }
                // Who waits today may have an answer in three days.
                let soon = at.timeIntervalSinceNow < 86_400
                let alarm = n == 0 && WakeTimes.alarmToday != nil
                guard let body = text(DayPlan(day), waiting: soon ? waiting : 0) ?? (alarm ? String(localized: "Событий нет") : nil) else { continue }
                #if os(iOS)
                let plan = DayPlan(day)
                if await DayIsland.plan(id, title: title(day), lines: body.components(separatedBy: "\n"), count: plan.events.count + plan.reminders.count { !$0.completed }, at: at) {
                    after.at[id] = at
                    onIsland.insert(id)
                    continue
                }
                #endif
                let content = UNMutableNotificationContent()
                content.title = title(day)
                content.body = body
                content.sound = .default
                content.userInfo = ["screen": "day"]
                #if os(iOS)
                // The Sleep focus may still be on.
                if alarm { content.interruptionLevel = .timeSensitive }
                #endif
                after.at[id] = at
                wanted[id] = (content, cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: at))
            }
        }
        plans = after
        #if os(iOS)
        await DayIsland.keep(onIsland)
        #endif
        center.removePendingNotificationRequests(withIdentifiers: there.map(\.identifier).filter { wanted[$0] == nil })
        for (id, (content, parts)) in wanted {
            if let old = there.first(where: { $0.identifier == id }), old.content.body == content.body, old.content.title == content.title,
               let t = old.trigger as? UNCalendarNotificationTrigger, t.dateComponents.hour == parts.hour, t.dateComponents.minute == parts.minute, t.dateComponents.second == parts.second { continue }
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
        }
    }

    static func afterAlarm() async {
        WakeTimes.alarmStopped()
        _ = await IntentSupport.mail()
        await CalendarStore.shared.start()
        if RemindersStore.shared.items.isEmpty { await RemindersStore.shared.reload(network: false) }
        await plan(asked: true)
    }

    /// "Thursday, 25 December"
    static func title(_ day: Date) -> String {
        let s = day.formatted(.dateTime.weekday(.wide).day().month(.wide))
        return s.prefix(1).uppercased() + s.dropFirst()
    }

    /// Nil for a day with nothing in it.
    static func text(_ plan: DayPlan, waiting: Int) -> String? {
        var lines = plan.events.prefix(4).map { e in
            let name = e.title.isEmpty ? String(localized: "Без названия") : e.title
            return e.allDay ? name : e.start.formatted(.dateTime.hour().minute()) + "  " + name
        }
        if plan.events.count > 4 { lines[3] += "  +\(plan.events.count - 4)" }
        let open = plan.reminders.filter { !$0.completed }
        if !open.isEmpty {
            let names = open.prefix(2).map(\.title).filter { !$0.isEmpty }.joined(separator: ", ")
            lines.append(String(localized: "Напоминания") + ": " + (names.isEmpty ? "\(open.count)" : names + (open.count > 2 ? "  +\(open.count - 2)" : "")))
        }
        let parcels = MailStore.shared.parcels.filter { $0.comes(on: plan.day) }
        if !parcels.isEmpty { lines.append(String(localized: "Посылки") + ": " + parcels.prefix(2).map { $0.parcel.item.isEmpty ? $0.parcel.shop : $0.parcel.item }.joined(separator: ", ")) }
        if waiting > 0 { lines.append(String(localized: "Ждут вашего ответа") + ": \(waiting)") }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    #if os(macOS)
    static func showInCalendar(_ day: Date) {
        CalendarStore.shared.requestedDay = day
        MailStore.shared.requestedTab = "calendar"
    }
    #endif

    static func open(_ page: ListScope = .myDay) {
        let store = MailStore.shared
        #if os(iOS)
        DayIsland.end(seen: true)
        if page == .myDay, TabBarLayout.shows("day") { return store.requestedTab = "day" }
        if UIDevice.current.userInterfaceIdiom == .phone { return store.requestedPage = page }
        #endif
        store.show(MailSelection(scope: page, account: store.selectedAccountID, mailbox: store.selectedMailbox))
        store.requestedTab = "mail"
    }
}

/// "My Day", the first tab and one of the Favourites: whose birthday it is, today's events and reminders, the notes that go
/// with the day (`NoteHabits`), tomorrow, what comes after it,
/// the parcels, the letters that wait for an answer, and today's mail by how much it matters.
struct DayView: View {
    var folderStyle = false
    #if os(macOS)
    /// The Mac spreads the day over the window: what comes next beside the small month, today, and what came by mail.
    enum Part { case ahead, today, letters }
    var part = Part.today
    #else
    private enum Part { case ahead, today, letters }
    #endif
    /// As a tab: the page open over it. There it also leads to everything that is coming up and to all parcels.
    var page: Binding<ListScope?>?
    @Environment(MailStore.self) private var store
    @Environment(\.listOwnsDetail) private var ownsDetail
    @State private var clock = EventClock.shared
    @State private var calendar = CalendarStore.shared
    @State private var reminders = RemindersStore.shared
    @State private var notes = NotesStore.shared
    @State private var people = PeopleStore.shared
    @State private var birthdays = Birthdays.shared
    @State private var mail: [DayMail.Weight: [MessageHeader]] = [:]
    @AppStorage("dayMailOpen") private var openWeights = "high,medium"
    @State private var opened: CalEvent?
    @State private var editing: Reminder?

    private var tomorrow: Date { Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: clock.now)) ?? clock.now }

    var body: some View {
        list
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    #if os(macOS)
                    if part == .today { MacListHeader(name: Favourites.title(of: .myDay), subtitle: DayBrief.title(clock.now)) {} }
                    if part == .ahead { MacSidebarMonth { DayBrief.showInCalendar($0) }.padding(.horizontal, 14).padding(.vertical, 8) }
                    #endif
                    if shows(.letters) { FocusNote(kind: .mailboxes, stands: true) }
                }
            }
            #if os(iOS)
            .toolbar { tools }
            .modifier(ListTitle(folderStyle: folderStyle, title: Favourites.title(of: .myDay), subtitle: DayBrief.title(clock.now)))
            .modifier(TabBarAway(on: folderStyle))
            .modifier(OpensLetter(on: (folderStyle || page != nil) && ownsDetail && page?.wrappedValue == nil))
            .navigationDestination(item: page ?? .constant(nil)) { DayPage(scope: $0).grown("day|\($0)") }
            #else
            .navigationTitle("")
            #endif
            .calendarEventSheet(model: calendar, event: $opened)
            .sheet(item: $editing) { r in ReminderEditorSheet(draft: r) { editing = nil }.grown(Grow.reminder(r)) }
            .task {
                await calendar.start()
                if reminders.items.isEmpty { await reminders.reload() }
                await notes.load()
                // Only looks: the question for the address book belongs to the section.
                await people.load()
            }
            .task(id: "\(store.cacheTick)|\(store.objectWillChangeTick)|\(store.askedOfMe.count)|\(store.shownAccounts.map(\.id))") {
                guard shows(.letters) else { return }
                // What is known at once, then what the model says of the new ones, in one go.
                for asking in [false, true] {
                    let found = await store.mailOfToday(asking: asking)
                    guard !Task.isCancelled else { return }
                    if found != mail { Motion.run(mail.isEmpty ? nil : Motion.smooth) { mail = found } }
                }
            }
    }

    // MARK: Rows

    #if os(macOS)
    private func shows(_ p: Part) -> Bool { part == p }
    /// Everything that is coming, not the pressing alone.
    private let full = true
    #else
    private func shows(_: Part) -> Bool { true }
    private var full: Bool { page != nil }
    #endif

    @ViewBuilder
    private var rows: some View {
        let born = birthdays.from(clock.now, days: 1), bornSoon = !full ? [] : Array(birthdays.from(tomorrow, days: 10).prefix(4))
        let today = DayPlan(clock.now), next = DayPlan(tomorrow).events.filter { e in !(e.isBirthday && bornSoon.contains { e.title.contains($0.who.name) }) }
        // Who stands in the section of the birthdays is not repeated among the events.
        let events = today.events.filter { e in !(e.isBirthday && born.contains { e.title.contains($0.who.name) }) }
        let pages = NoteHabits.shared.suggestions(on: clock.now, events: today.events + next)
        let after = Calendar.current.date(byAdding: .day, value: 1, to: tomorrow) ?? tomorrow
        // Each stands under its own day; what the calendar shows there already is not repeated.
        let now = store.upcoming.filter { $0.held == nil && $0.when.start < tomorrow }
        let soon = store.upcoming.filter { i in i.when.start >= tomorrow && i.when.start < after && !next.contains { $0.id == i.held?.id } }
        let later = !full ? [] : Array(store.upcoming.filter { $0.when.start >= after }.prefix(3))
        // To be at home for, or to be fetched; in the tab the others after them.
        let pressing = store.parcels.filter { $0.comes(on: clock.now) || $0.parcel.state == .ready || $0.parcel.state == .failed }
        let parcels = !full ? pressing
            : pressing + store.parcels.filter { p in !pressing.contains { $0.id == p.id } }.prefix(max(0, 3 - pressing.count))
        #if os(macOS)
        if part == .letters, parcels.isEmpty, store.askedOfMe.isEmpty, !mail.values.contains(where: { !$0.isEmpty }) {
            Section("Почта за сегодня") { Text("Писем за сегодня нет").foregroundStyle(.secondary) }
        }
        if part == .ahead, next.isEmpty, soon.isEmpty { Section("Завтра") { Text("Событий нет").foregroundStyle(.secondary) } }
        #endif
        if shows(.today), !born.isEmpty {
            Section(born.count == 1 ? "День рождения" : "Дни рождения") { ForEach(born) { BirthdayCard(one: $0) } }
        }
        if shows(.today) {
            Section(page == nil ? String(localized: "События") : DayBrief.title(clock.now)) {
                if events.isEmpty && now.isEmpty { Text("Событий нет").foregroundStyle(.secondary) }
                ForEach(events) { eventRow($0) }
                ForEach(now) { bookingRow($0) }
            }
        }
        if shows(.today), !today.reminders.isEmpty {
            Section("Напоминания") {
                ForEach(today.reminders) { r in
                    ReminderRowView(reminder: r, tint: reminders.list(r.listKey)?.color ?? .blue) { editing = r }
                }
            }
        }
        if shows(.today), !pages.isEmpty {
            Section("Заметки к этому дню") { ForEach(pages) { DayNoteRow(one: $0) } }
        }
        if shows(.ahead), !(next.isEmpty && soon.isEmpty) {
            Section("Завтра") {
                ForEach(next.prefix(4)) { eventRow($0) }
                ForEach(soon) { bookingRow($0) }
            }
        }
        if shows(.ahead), !bornSoon.isEmpty {
            Section("Скоро дни рождения") { ForEach(bornSoon) { BirthdayRow(one: $0) } }
        }
        if shows(.ahead), !later.isEmpty {
            Section("Предстоящее") {
                ForEach(later) { bookingRow($0) }
                if store.upcoming.count > later.count { all(.upcoming) }
            }
        }
        if shows(.letters), !parcels.isEmpty {
            Section("Посылки") {
                ForEach(parcels) { i in letterButton(i.letter, id: "p|" + i.id) { ParcelFace(item: i) } }
                if full, store.parcels.count > parcels.count { all(.parcels) }
            }
        }
        if shows(.letters), !store.askedOfMe.isEmpty {
            Section {
                ForEach(store.askedOfMe.prefix(5), id: \.rowKey) { askedRow($0) }
                if store.askedOfMe.count > 5 { all(.needsAnswer) }
            } header: { Text("Ждут вашего ответа") }
        }
        if shows(.letters), mail.values.contains(where: { !$0.isEmpty }) {
            Section("Почта за сегодня") {
                ForEach(DayMail.Weight.allCases) { w in
                    if let list = mail[w], !list.isEmpty {
                        DisclosureGroup(isExpanded: isOpen(w)) {
                            ForEach(list, id: \.rowKey) { m in letterButton(m, id: "l|" + m.rowKey) { LetterLine(letter: m).padding(.vertical, Self.air) } }
                        } label: {
                            HStack {
                                Label(w.title, systemImage: w.symbol)
                                Spacer(minLength: 8)
                                Text(list.count, format: .number).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    #if os(macOS)
    /// The letters of a group that is opened stand close there.
    private static let air: CGFloat = 5
    #else
    private static let air: CGFloat = 0
    #endif

    private func isOpen(_ w: DayMail.Weight) -> Binding<Bool> {
        Binding(get: { openWeights.split(separator: ",").contains { $0 == w.rawValue } }, set: { on in
            var now = openWeights.split(separator: ",").map(String.init).filter { $0 != w.rawValue }
            if on { now.append(w.rawValue) }
            openWeights = now.joined(separator: ",")
        })
    }

    private func bookingRow(_ i: UpcomingItem) -> some View {
        letterButton(i.letter, id: "b|" + i.id) {
            HStack(spacing: 12) {
                DayTile(date: i.when.start)
                VStack(alignment: .leading, spacing: 2) {
                    Text(i.held?.title ?? i.event.title).font(.headline).lineLimit(2)
                    Text(EventWhen.text(i.when.start, i.when.end, allDay: i.when.allDay)).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        }
    }

    /// A letter that waits, and beside it the way to say that it does not (any more).
    @ViewBuilder
    private func askedRow(_ m: MessageHeader) -> some View {
        HStack(spacing: 8) { letterButton(m, id: "a|" + m.rowKey) { LetterLine(letter: m) }; settleButton(m) }
            .swipeActions(edge: .trailing) {
                Button { settle(m) } label: { Label("Ответ не нужен", systemImage: "checkmark") }.tint(.green)
            }
            .contextMenu { NoAnswerButton(letters: [m]) }
    }

    private func settleButton(_ m: MessageHeader) -> some View {
        Button { settle(m) } label: {
            Image(systemName: "checkmark.circle").font(.title2).foregroundStyle(.tint).frame(width: 40, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Ответ не нужен")
        .help("Ответ не нужен")
    }

    private func settle(_ m: MessageHeader) {
        Haptics.play(.success)
        store.settle([m])
    }

    private func all(_ scope: ListScope) -> some View {
        Button("Показать все") {
            Haptics.play(.selection)
            if let page { page.wrappedValue = scope } else { DayBrief.open(scope) }
        }
        .grows("day|\(scope)")
    }

    private func eventRow(_ e: CalEvent) -> some View {
        Button { opened = e } label: {
            #if os(macOS)
            MacDayEvent(event: e).opacity(e.isPast ? 0.5 : 1)
            #else
            CalendarEventRow(event: e).opacity(e.isPast ? 0.5 : 1).grows(Grow.event(e))
            #endif
        }
        .buttonStyle(.plain)
    }

    #if os(macOS)
    /// Groups on cards, as in the System Settings; a bare list with lines across the column looked awful.
    private var list: some View {
        Form { rows }.formStyle(.grouped).scrollContentBackground(part == .ahead ? .hidden : .automatic)
    }

    private func letterButton(_ m: MessageHeader, id: String, @ViewBuilder _ face: () -> some View) -> some View {
        let on = store.selectedMessage.map { $0.rowKey == m.rowKey } ?? false
        return Button { store.selectedMessage = m } label: {
            face()
                .contentShape(Rectangle())
                .background {
                    if on { RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.16)).padding(.horizontal, -7).padding(.vertical, -5) }
                }
                .grows(Grow.letter(m))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
    #else
    private var list: some View { List { rows }.listStyle(.insetGrouped) }

    private func letterButton(_ m: MessageHeader, id: String, @ViewBuilder _ face: () -> some View) -> some View {
        Button {
            Haptics.play(.selection)
            store.selectedMessage = m
        } label: { face().contentShape(Rectangle()) }
        .buttonStyle(.plain)
    }
    #endif

    #if os(iOS)
    @ToolbarContentBuilder
    private var tools: some ToolbarContent {
        if !folderStyle && page == nil { ToolbarItem { MailboxChooser() } }
    }
    #endif
}

#if os(iOS)
/// What "Show All" opens in the tab of the day.
private struct DayPage: View {
    let scope: ListScope
    @Environment(MailStore.self) private var store

    var body: some View {
        if scope.hasOwnScreen { OwnScreen(scope: scope, folderStyle: true) } else {
            MessageList(folderStyle: true)
                .searchable(text: Binding(get: { store.searchText }, set: { store.searchText = $0 }), prompt: "Поиск в почте")
                .mailSearchScopes(store)
                .task(id: scope) { if store.scope != scope { store.selectScope(scope) } }
        }
    }
}
#endif

#if os(macOS)
/// An event of the day: its hours at the left, one under the other, then the bar in the calendar's colour.
private struct MacDayEvent: View {
    let event: CalEvent

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .trailing, spacing: 1) {
                if event.allDay { Text("весь день").font(.caption).foregroundStyle(.secondary) } else {
                    Text(event.start, format: .dateTime.hour().minute()).font(.callout.weight(.medium))
                    Text(event.end, format: .dateTime.hour().minute()).font(.caption).foregroundStyle(.secondary)
                }
            }
            .monospacedDigit()
            .frame(width: 56, alignment: .trailing)
            Capsule().fill(event.color).frame(width: 4).frame(minHeight: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(event.title.isEmpty ? String(localized: "Без названия") : event.title).fontWeight(.medium).lineLimit(2)
                if !event.location.isEmpty { Text(event.location).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}
#endif

/// A letter in two lines: who and when, and what about.
private struct LetterLine: View {
    let letter: MessageHeader

    var body: some View {
        let date = Date(timeIntervalSince1970: TimeInterval(letter.dateUnix))
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if !letter.seen { Circle().fill(.blue).frame(width: 9, height: 9).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 } }
                if VIP.contains(letter.fromAddr) { Image(systemName: "star.fill").font(.caption).foregroundStyle(.yellow) }
                Text(letter.fromName.isEmpty ? letter.fromAddr : letter.fromName).font(.headline).lineLimit(1)
                Spacer(minLength: 8)
                Text(Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.day().month(.abbreviated)))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Text(letter.subject.isEmpty ? String(localized: "Без темы") : letter.subject).font(.subheadline).lineLimit(1)
            if !letter.preview.isEmpty { Text(letter.preview.split(whereSeparator: \.isNewline).joined(separator: " ")).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
        }
        .accessibilityElement(children: .combine)
    }
}

private extension MessageHeader {
    var rowKey: String { "\(accountId)|\(mailbox)|\(uid)" }
}
