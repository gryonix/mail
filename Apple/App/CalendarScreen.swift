#if os(iOS)
import EventKit
import SwiftUI

/// The calendar tab. Events come from the system calendar (EventKit), so
/// whatever the person added in iOS Settings — Outlook, iCloud, subscriptions,
/// birthdays — is here without a server of ours.
///
/// Three levels, and the back button always goes one up, as in the system
/// calendar: a day (with its week) → the month → the year. All three stay built
/// and a change of level is only a zoom and a fade of layers that already
/// exist, which is what keeps it smooth. The tab bar stays at the bottom; the
/// calendar's own bar (today, calendars, invitations, new event) sits just
/// above it. Searching is the app's one Search, not a field here.
struct CalendarScreen: View {
    private enum Level: Int {
        case year, month, day
        /// The names `CalendarPlace` keeps them by.
        var kept: String { switch self { case .year: "year"; case .month: "month"; case .day: "day" } }
        init(kept: String) { self = kept == "year" ? .year : kept == "day" ? .day : .month }
    }

    private let model = CalendarStore.shared
    private let index = MonthIndex.shared
    @AppStorage("calendarMode") private var modeRaw = CalMode.details.rawValue
    /// How a day is shown: the hours of one day, the hours of two days side by
    /// side, or a list of its events.
    @AppStorage("calendarDayStyle") private var dayStyle = "day"
    @AppStorage(WeekNumbers.key) private var weekNumbers = false
    @AppStorage("calendarDayAsList") private var legacyDayAsList = false
    private var dayAsList: Bool { dayStyle == "list" }
    private var weekShown: Bool { dayStyle == "week" }
    private var mode: CalMode { CalMode(rawValue: modeRaw) ?? .details }

    @State private var level: Level
    @State private var selected: Date
    @State private var monthJump: MonthJump?
    @State private var yearJump: YearJump?
    /// The month at the top of the month list, and the year at the top of the year list.
    @State private var shownMonth: Int
    @State private var shownYear: Int
    /// The month the lists open at.
    private let firstMonth: Int
    @State private var dayFocus = 0
    @State private var sheet: CalSheet?
    @State private var openEvent: CalEvent?
    /// Built for one event: the calendar is not seen before it.
    @State private var waits = CalendarStore.shared.pendingEventID != nil || KeptPlace.keeps("calendar") && KeptPlace.read("calendarEvent", String.self) != nil
    @State private var width: CGFloat = 390
    /// The screen's y where the bottom bar (and the tab bar under it) begins.
    @State private var barTop: CGFloat = .infinity
    /// Where things are on the levels, and how each level is drawn while one turns into another.
    @State private var places = LevelPlaces()
    @State private var monthPose = MonthPose()
    @State private var yearPose = YearPose()
    @State private var yearSeen = 0.0
    @State private var daySeen = 0.0
    /// The letters over the day's strip stand exactly where the month's do: they change places, unseen.
    @State private var stripLetters = 0.0
    @State private var pinchFired = false
    /// A change of level is about to start: a second touch in that moment starts no other.
    @State private var moving = false
    @State private var showReminders = false

    /// Reminders has a tab of its own unless it was hidden from the tab bar.
    static var remindersTab: Bool {
        #if os(iOS)
        !TabBarLayout.hidden(UserDefaults.standard.string(forKey: TabBarLayout.hiddenKey) ?? "").contains("reminders")
        #else
        false
        #endif
    }

    private func openReminders() {
        if Self.remindersTab { MailStore.shared.requestedTab = "reminders" } else { showReminders = true }
    }

    private enum CalSheet: Identifiable {
        case calendars, invitations, newEvent(Date), newEventAt(Date), from(ImportInput)
        var id: String {
            switch self {
            case .calendars: "calendars"
            case .invitations: "invitations"
            case .newEvent(let d): "new-\(d.timeIntervalSince1970)"
            case .newEventAt(let d): "newat-\(d.timeIntervalSince1970)"
            case .from(let i): "from-\(i.id)"
            }
        }
    }

    init() {
        let last = CalendarPlace.last
        let level = Level(kept: last.level)
        let month = level == .day ? MonthIndex.shared.index(of: last.day) : last.month
        firstMonth = month
        _level = State(initialValue: level)
        _selected = State(initialValue: last.day)
        _shownMonth = State(initialValue: month)
        _shownYear = State(initialValue: MonthIndex.shared.year(of: month))
    }

    private var place: CalendarPlace {
        CalendarPlace(level: level.kept, day: selected, month: level == .year ? yearsMonth : shownMonth)
    }

    /// The month that stands for the year on screen: the one last shown when it is of that year.
    private var yearsMonth: Int {
        if index.year(of: shownMonth) == shownYear { return shownMonth }
        let now = index.index(of: .now)
        return index.year(of: now) == shownYear ? now : (shownYear - MonthIndex.firstYear) * 12
    }

    private var shownMonthDate: Date { index.starts[min(max(shownMonth, 0), index.count - 1)] }

    var body: some View {
        NavigationStack {
            ZStack {
                levels
            }
            // Not at the top: the year goes on under the bar, as every list does.
            .clipShape(OpenTop())
            .handoff(day: selected)
            // The calendar runs on under the bottom bar and the tab bar, which
            // float over it as glass; it keeps its last rows clear of them by
            // scrolling, not by stopping short.
            // Also while a sheet over it has the keyboard up: the tab bar's room then counts as the
            // keyboard's, and the hours stopped short of it for a moment and were pushed away.
            .ignoresSafeArea(.all, edges: .bottom)
            .coordinateSpace(name: "calendarContent")
            // Pinching zooms a level too, as in the system calendar. On a day's
            // hours the pinch belongs to the hours.
            .gesture(SpreadGesture { state, scale, _ in pinched(state, scale) })
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomBar.onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY.rounded() } action: { barTop = $0 }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height + $0.safeAreaInsets.bottom } action: { places.covered = $0 }
            }
            // Nothing is typed here: the keyboard of a sheet over it pushed the hours away under it.
            .ignoresSafeArea(.keyboard)
            // Where the bars start: the hours scroll up to there, so the last ones can be read.
            .environment(\.calendarBarTop, barTop)
        }
        .task { await model.start() }
        .keeps(place) { last in
            let another = last.day != selected
            if another { selected = last.day }
            if level == .month, another || last.month != shownMonth { monthJump = MonthJump(month: last.month, animated: false) }
        }
        .onAppear { if level != .month { settle(on: level) } }
        .task { if index.year(of: firstMonth) != index.year(of: index.index(of: .now)) { await model.ensure(around: index.year(of: firstMonth)) } }
        // `-gmAutoMorph`: turns the month through its looks by itself, so a profiler can watch the
        // animation on a real phone without anyone touching it.
        .task {
            guard ProcessInfo.processInfo.arguments.contains("-gmAutoMorph") else { return }
            let order: [CalMode] = [.compact, .stacked, .details, .stacked, .compact, .details]
            var i = 0
            try? await Task.sleep(for: .seconds(4))
            while !Task.isCancelled {
                modeRaw = order[i % order.count].rawValue
                i += 1
                try? await Task.sleep(for: .seconds(2.2))
            }
        }
        .task { await model.countInvitations() }
        #if DEBUG
        // `-gmAutoCalendar`: goes through every movement by itself, so that their frames can be counted.
        .task {
            guard ProcessInfo.processInfo.arguments.contains("-gmAutoCalendar") else { return }
            func rest(_ s: Double = 1.3) async { try? await Task.sleep(for: .seconds(s)) }
            await rest(5)
            modeRaw = CalMode.details.rawValue
            await rest()
            // `-gmAutoLevels`: only the ways between year, month and day.
            let levelsOnly = ProcessInfo.processInfo.arguments.contains("-gmAutoLevels")
            for (scale, time) in levelsOnly ? [] : [(1.8, 1.1), (0.25, 1.2), (4.5, 1.2), (0.6, 0.35), (1.6, 0.35)] {
                await MonthLevel.autoPinch?(CGFloat(scale), time)
                await rest()
            }
            FrameMonitor.watch("today", seconds: 0.8); goToday(); await rest()
            go(.day); await rest()
            for step in levelsOnly ? [] : [1, 1, 1, 1, -1, -1, 3] {
                FrameMonitor.watch("day \(step)", seconds: 0.8)
                selected = Calendar.current.date(byAdding: .day, value: step, to: selected)!
                await rest()
            }
            back(); await rest()
            back(); await rest()
            monthJump = MonthJump(month: shownMonth, animated: false); go(.month); await rest()
            NSLog("gmAutoCalendar done")
        }
        #endif
        .onAppear {
            // The day's old on/off list switch became a three-way choice.
            if legacyDayAsList { legacyDayAsList = false; dayStyle = "list" }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .sheet(item: $sheet) { which in
            switch which {
            case .calendars:
                CalendarsSheet(model: model).grown("calendar.calendars")
            case .invitations:
                InvitationsSheet(model: model).grown("calendar.invitations")
            case .newEvent(let day):
                NewItemSheet(model: model, draft: .new(on: day, model: model), hasTime: false) { sheet = nil }.grown("calendar.new")
            case .newEventAt(let start):
                NewItemSheet(model: model, draft: .new(starting: start, model: model), hasTime: true) { sheet = nil }
            case .from(let input):
                EventImportSheet(model: model, input: input) { day in
                    sheet = nil
                    if let day { selected = Calendar.current.startOfDay(for: day) }
                }
            }
        }
        .modifier(WaitsForPlace(on: waits))
        .calendarEventSheet(model: model, event: $openEvent)
        // The event that was open when the app was closed.
        .task {
            if let id: String = KeptPlace.read("calendarEvent"), KeptPlace.keeps("calendar"), model.pendingEventID == nil, openEvent == nil { model.pendingEventID = id }
        }
        .onChange(of: openEvent.map { "\($0.eventID)|\(Int($0.start.timeIntervalSince1970))" }) { _, id in
            if let id, KeptPlace.keeps("calendar") { KeptPlace.write("calendarEvent", id) } else { KeptPlace.forget("calendarEvent") }
        }
        .onChange(of: KeptPlace.shared.left["calendar"]) {
            openEvent = nil
            selected = Calendar.current.startOfDay(for: .now)
            shownMonth = index.index(of: selected)
            monthJump = MonthJump(month: shownMonth, day: selected, animated: false)
            go(.month, jumped: true)
        }
        // Asked for in the menu of the tab.
        .onChange(of: model.wish, initial: true) { _, wish in
            guard let wish else { return }
            model.wish = nil
            switch wish {
            case .today: goToday()
            case .calendars: sheet = .calendars
            case .invitations: sheet = .invitations
            }
        }
        // From the Dynamic Island: open the event it showed. The events may still be on their way
        // (the app was not running), so ask for a few seconds.
        .task(id: model.pendingEventID) {
            guard let id = model.pendingEventID else { return }
            let still = MailStore.shared.isArriving || waits
            // Until the event's page lies over it: a picture later than the page is asked for.
            defer { Task { try? await Task.sleep(for: .milliseconds(150)); waits = false } }
            for step in 0..<60 {
                if let e = model.event(islandID: id) {
                    var how = Transaction()
                    how.disablesAnimations = still
                    if still { Arrival.still() }
                    withTransaction(how) {
                        selected = Calendar.current.startOfDay(for: e.start)
                        openEvent = e
                    }
                    model.pendingEventID = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(step < 40 ? 50 : 400))
                if Task.isCancelled { return }
            }
            model.pendingEventID = nil
        }
        // Reminders opens in this tab, over the calendar, and the tab bar stays under it.
        .overlay {
            if showReminders {
                RemindersScreen(close: { withAnimation(Motion.smooth) { showReminders = false } })
                    .background(Color.reminderPage)
                    .transition(.move(edge: .bottom))
            }
        }
        .animation(Motion.smooth, value: showReminders)
        // A reminder's banner was touched: Reminders opens on it.
        .onChange(of: RemindersStore.shared.pendingOpen, initial: true) { _, id in if id != nil && !Self.remindersTab { showReminders = true } }
        // Siri or a link asked for a day: go to it, also when the screen was only just made.
        .onChange(of: model.requestedDay) { _, _ in showRequestedDay() }
        .onAppear { showRequestedDay() }
        .alert("Не получилось сохранить", isPresented: Binding(
            get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: { Text(model.notice ?? "") }
    }

    // MARK: Levels

    private var levels: some View {
        ZStack {
            layer(.year) {
                YearLevel(model: model, start: index.starts[firstMonth], jump: $yearJump,
                          open: { month in
                              Haptics.play(.selection)
                              monthJump = MonthJump(month: month, animated: false)
                              shownMonth = month
                              go(.month)
                          },
                          shown: { year in
                              shownYear = year
                              // A level that is not seen still scrolls (it waits laid out under
                              // the others); only the one in use says which years to hold.
                              if level == .year { Task { await model.ensure(around: year) } }
                          },
                          places: places, pose: yearPose)
                    .equatable()
                    .scaleEffect(1 + (yearPose.scale - 1) * monthPose.grown, anchor: .topLeading)
                    .offset(x: yearPose.place.x * monthPose.grown, y: yearPose.place.y * monthPose.grown)
                    .opacity(yearSeen)
            }
            layer(.month) {
                MonthLevel(model: model, mode: mode, start: firstMonth, selected: $selected, jump: $monthJump,
                           shown: { m in
                               shownMonth = m
                               if level == .month { Task { await model.ensure(around: index.year(of: m)) } }
                           },
                           openDay: { day in
                               selected = day
                               // A tapped day opens as a day, even if the last look was a week.
                               if weekShown { dayStyle = "day" }
                               dayFocus += 1
                               go(.day)
                           },
                           openEvent: { openEvent = $0 },
                           setMode: { modeRaw = $0.rawValue },
                           places: places, pose: monthPose)
            }
            layer(.day) { dayLevel }
        }
    }

    /// A level is always there; only the one in use is seen and touched. How the levels turn into each
    /// other is in `CalendarZoom.swift`.
    ///
    /// Laid over the screen, not beside the others in it: a day waiting under the month, with events
    /// for the whole day, came out taller than the screen and moved the month and the buttons with it.
    private func layer<V: View>(_ which: Level, @ViewBuilder _ content: () -> V) -> some View {
        Color.clear
            .overlay(alignment: .top) { content() }
            .allowsHitTesting(which == level)
            .accessibilityHidden(which != level)
    }

    /// How far under its place the day still is, on its way from the month.
    private var fall: CGFloat { monthPose.drop * (1 - monthPose.parted) }

    /// Moves to the level above or below. `jumped`: the list it goes to was just told to go
    /// somewhere, and needs a frame to be there.
    private func go(_ next: Level, jumped: Bool = false) {
        guard next != level, !moving else { return }
        moving = true
        let from = level
        Task { @MainActor in
            // The day behind the month, or the list that was told to jump, is laid out first.
            try? await Task.sleep(for: .milliseconds(jumped ? 20 : 1))
            // Where the two levels meet: nothing on the screen moves by it.
            if from == .year || next == .year { aimYear(up: next == .year) } else { aimDay(jumped: jumped) }
            // Then everything starts at one moment, the bar's buttons too.
            try? await Task.sleep(for: .milliseconds(1))
            #if DEBUG
            FrameMonitor.watch("zoom \(from) → \(next)")
            #endif
            withAnimation(.smooth(duration: 0.3)) { level = next }
            if Motion.reduces { withAnimation(.easeInOut(duration: 0.2)) { settle(on: next) } } else { travel(from: from, to: next) }
            moving = false
            // Reading them waits until nothing moves any more.
            try? await Task.sleep(for: .milliseconds(450))
            // The level now in use holds its years (its own reports were ignored while hidden).
            guard level == next else { return }
            switch next {
            case .year: await model.ensure(around: shownYear)
            case .month: await model.ensure(around: index.year(of: shownMonth))
            case .day: await model.ensure(around: Calendar.current.component(.year, from: selected))
            }
        }
    }

    /// The big month and its small one in the year: each is laid over the other, number on number.
    private func aimYear(up: Bool) {
        guard let small = places.small(shownMonth, index: index) else { return }
        // On the way up the small month comes last, when the big one is as small as it.
        yearPose.small = up ? 0 : 1
        let row = places.rowHeight
        // The middle of the first row of numbers, under the letters.
        // The month does not always stand at its top: this one has today in the middle.
        let first = MonthIndex.headerHeight + LevelPlaces.numberInRow + index.top(of: shownMonth, rowHeight: row)
            - (up ? places.monthY : places.landing(shownMonth, day: nil, index: index))
        let down = YearLayout.dayRow / row
        monthPose.scale = CGSize(width: small.width / max(places.width, 1), height: down)
        monthPose.place = CGPoint(x: small.x, y: small.y - places.letters - first * down)
        let much = places.width / small.width
        yearPose.scale = much
        yearPose.place = CGPoint(x: -small.x * much, y: places.letters + first - small.y * much)
        yearPose.month = shownMonth
    }

    /// The week of the chosen day in the month, and its place over the hours.
    private func aimDay(jumped: Bool) {
        let row = places.rowHeight
        let y = jumped ? places.landing(shownMonth, day: selected, index: index) : places.monthY
        monthPose.day = selected
        monthPose.drop = max(index.rowTop(of: selected, rowHeight: row) - y + LevelPlaces.numberInRow - LevelPlaces.numberInStrip, 0)
    }

    /// The movement itself; the moments at which things fade are Apple's too.
    private func travel(from: Level, to next: Level) {
        switch (from, next) {
        case (.year, .month):
            withAnimation(LevelMotion.grow) { monthPose.grown = 1 }
            withAnimation(.easeOut(duration: 0.1)) { yearPose.small = 0 }
            withAnimation(.easeOut(duration: 0.2).delay(0.03)) { monthPose.rows = 1 }
            withAnimation(.easeInOut(duration: 0.3).delay(0.06)) { monthPose.letters = 1 }
            withAnimation(.easeInOut(duration: 0.17).delay(0.06)) { yearSeen = 0 }
        case (.month, .year):
            withAnimation(LevelMotion.grow) { monthPose.grown = 0 }
            withAnimation(.easeOut(duration: 0.18)) { monthPose.letters = 0 }
            withAnimation(.easeOut(duration: 0.16).delay(0.04)) { yearSeen = 1 }
            withAnimation(.easeInOut(duration: 0.14).delay(0.16)) { yearPose.small = 1; monthPose.rows = 0 }
        case (.month, .day):
            swapLetters(toStrip: true)
            withAnimation(LevelMotion.part) { monthPose.parted = 1 }
            withAnimation(.easeInOut(duration: 0.28)) { monthPose.rows = 0; daySeen = 1 }
        case (.day, .month):
            swapLetters(toStrip: false)
            withAnimation(LevelMotion.part) { monthPose.parted = 0 }
            withAnimation(.easeOut(duration: 0.16)) { monthPose.rows = 1 }
            withAnimation(.easeOut(duration: 0.24)) { daySeen = 0 }
        default:
            withAnimation(.easeInOut(duration: 0.25)) { settle(on: next) }
        }
    }

    /// The letters over the numbers are the same on both levels: they change hands at once. A week has
    /// its own names over the columns, so there the month's fade.
    private func swapLetters(toStrip: Bool) {
        if weekShown {
            withAnimation(.easeInOut(duration: 0.2)) { monthPose.letters = toStrip ? 0 : 1 }
        } else {
            monthPose.letters = toStrip ? 0 : 1
        }
        stripLetters = toStrip ? 1 : 0
    }

    /// Everything as it is when a level is at rest.
    private func settle(on which: Level) {
        level = which
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) {
            monthPose.grown = which == .year ? 0 : 1
            monthPose.parted = which == .day ? 1 : 0
        }
        yearPose.small = which == .year ? 1 : 0
        yearSeen = which == .year ? 1 : 0
        monthPose.rows = which == .month ? 1 : 0
        monthPose.letters = which == .month ? 1 : 0
        daySeen = which == .day ? 1 : 0
        stripLetters = which == .day ? 1 : 0
    }

    /// One level down by two fingers: only the year opens (the month it shows). Within the month and
    /// the day the fingers change the look, not the level; a level up is the button at the top left.
    private func deeper() {
        guard level == .year else { return }
        Haptics.play(.selection)
        let now = Calendar.current.dateComponents([.year, .month], from: .now)
        let m = (shownYear - MonthIndex.firstYear) * 12 + (now.year == shownYear ? (now.month ?? 1) - 1 : 0)
        monthJump = MonthJump(month: m, animated: false)
        shownMonth = m
        go(.month)
    }

    /// The looks of a day, from the narrowest to the widest: what two fingers step through.
    private static let dayStyles = ["day", "multi", "week"]

    /// One look wider (more days) or narrower, with a slow turn; false when there is none.
    @discardableResult
    private func stepDayStyle(wider: Bool) -> Bool {
        guard let i = Self.dayStyles.firstIndex(of: dayStyle) else { return false }
        let j = wider ? i + 1 : i - 1
        guard Self.dayStyles.indices.contains(j) else { return false }
        setDayStyle(Self.dayStyles[j])
        return true
    }

    /// Changes how the day is shown, the old look going away in the direction of the change.
    private func setDayStyle(_ new: String) {
        // Apple's changes the look with a plain cross-fade, nothing grows.
        withAnimation(.easeInOut(duration: 0.2)) { dayStyle = new }
        dayFocus += 1
    }

    /// A day's name in the week was tapped: that day, alone.
    private func narrowToDay(_ day: Date) {
        selected = Calendar.current.startOfDay(for: day)
        setDayStyle("day")
    }

    private func back() {
        Haptics.play(.selection)
        switch level {
        case .day:
            // The month of the day opens at its own top.
            let m = index.index(of: selected)
            monthJump = MonthJump(month: m, day: selected, animated: false)
            shownMonth = m
            go(.month, jumped: true)
        case .month:
            yearJump = YearJump(year: index.year(of: shownMonth), animated: false)
            shownYear = index.year(of: shownMonth)
            go(.year, jumped: true)
        case .year: break
        }
    }

    private func pinched(_ state: UIGestureRecognizer.State, _ scale: CGFloat) {
        switch state {
        case .began:
            // Only the year is opened by two fingers here: the month and the day have their own.
            pinchFired = level != .year
        case .changed:
            guard !pinchFired else { return }
            if scale > 1.22 { pinchFired = true; deeper() }
        default: break
        }
    }

    // MARK: Day

    private var dayLevel: some View {
        let cal = Calendar.current
        return VStack(spacing: 0) {
            // A week has the days' names over its columns: no strip above.
            if !weekShown {
                WeekStrip(selected: $selected, multi: dayStyle == "multi", fall: fall, seen: daySeen, letters: stripLetters)
            }
            VStack(spacing: 0) {
                if !weekShown { Divider() }
                // The old look and the new one lie over each other while one fades into the other.
                ZStack(alignment: .top) {
                if dayAsList {
                    VStack(spacing: 0) {
                        Text(selected, format: .dateTime.weekday(.wide).day().month(.wide).year())
                            .font(.title3.bold())
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, weekNumbers ? 2 : 4)
                        if weekNumbers {
                            Text(WeekNumbers.short(of: selected))
                                .font(.subheadline).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16).padding(.bottom, 4)
                        }
                        CalendarDayList(day: selected, events: model.days[selected] ?? []) { openEvent = $0 }
                    }
                    .transition(.opacity)
                    // A sideways swipe turns the day, as a page.
                    .pageSwipe { step in
                        if let next = cal.date(byAdding: .day, value: step, to: selected) {
                            Haptics.play(.selection)
                            withAnimation(.easeInOut(duration: 0.22)) { selected = next }
                        }
                    }
                } else {
                    // The hours follow the finger and turn the page themselves.
                    CalendarTimeline(
                        days: timelineDays,
                        eventsOn: { model.days[$0] ?? [] }, model: model,
                        open: { openEvent = $0 }, create: { sheet = .newEventAt($0) }, creating: creating, focus: dayFocus,
                        turn: { days in
                            if let next = cal.date(byAdding: .day, value: days, to: selected) { selected = next }
                        },
                        byWeek: weekShown,
                        // Past the smallest hours: one look wider, day → days → week. Past the
                        // largest: back again. A single day just zooms its hours.
                        zoomOut: dayStyle == "week" ? nil : { stepDayStyle(wider: true) },
                        zoomIn: dayStyle == "day" ? nil : { stepDayStyle(wider: false) },
                        pickDay: { narrowToDay($0) }, quiet: daySeen == 0)
                    .id(dayStyle)
                    .transition(.opacity)
                }
                }
            }
            .offset(y: fall)
            .opacity(daySeen)
        }
        // Events are read around the day that is shown.
        .task(id: Calendar.current.component(.year, from: selected)) {
            await model.ensure(around: Calendar.current.component(.year, from: selected))
        }
    }

    /// The sheet of an event made on the hours is up.
    private var creating: Bool { if case .newEventAt = sheet { true } else { false } }

    /// The days the hours show: one, two side by side, or the whole week of the chosen day.
    private var timelineDays: [Date] {
        let cal = Calendar.current
        switch dayStyle {
        // The chosen day and the next, as in the system calendar.
        case "multi": return [selected, cal.date(byAdding: .day, value: 1, to: selected) ?? selected]
        case "week":
            let start = cal.dateInterval(of: .weekOfYear, for: selected)?.start ?? selected
            return (0..<7).compactMap { cal.date(byAdding: .day, value: $0, to: start) }
        default: return [selected]
        }
    }

    // MARK: Bar

    private func backButton(_ name: Text) -> some View {
        Button { back() } label: {
            HStack(spacing: 2) {
                Image(systemName: "chevron.left")
                name
            }
        }
        .accessibilityLabel("Назад")
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        // The year is the top: nothing is above it, the tab bar is below. Each level has a button of
        // its own, so the bar turns one into the other as it does between two screens.
        if level == .month {
            ToolbarItem(placement: .topBarLeading) { backButton(Text(String(index.year(of: shownMonth)))) }
        } else if level == .day {
            ToolbarItem(placement: .topBarLeading) { backButton(Text(selected, format: .dateTime.month(.wide))) }
        }
        ToolbarItem(placement: .principal) {
            if level != .year {
                let month = level == .day ? selected : shownMonthDate
                (Text(month, format: .dateTime.month(.wide)) + Text(" ")
                    + Text(month, format: .dateTime.year()).foregroundStyle(.secondary))
                    .font(.headline)
            } else {
                // Without anything in it the bar goes away, and every level jumps by its height.
                Text(verbatim: " ").font(.headline).accessibilityHidden(true)
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            if level == .day {
                Menu {
                    Picker("Вид", selection: Binding(get: { dayStyle }, set: { setDayStyle($0) })) {
                        Label("День", systemImage: "calendar.day.timeline.left").tag("day")
                        Label("Несколько дней", systemImage: "rectangle.split.2x1").tag("multi")
                        Label("Неделя", systemImage: "rectangle.split.3x1").tag("week")
                        Label("Список", systemImage: "list.bullet").tag("list")
                    }
                } label: {
                    Image(systemName: dayStyle == "multi" ? "rectangle.split.2x1" : weekShown ? "rectangle.split.3x1" : dayAsList ? "list.bullet" : "calendar.day.timeline.left")
                }
                .accessibilityLabel("Вид")
            } else if level == .month {
                Menu {
                    Picker("Вид", selection: $modeRaw) {
                        ForEach([CalMode.compact, .stacked, .details]) { m in
                            Label(m.title, systemImage: m.symbol).tag(m.rawValue)
                        }
                        Divider()
                        Label(CalMode.list.title, systemImage: CalMode.list.symbol).tag(CalMode.list.rawValue)
                    }
                } label: {
                    Image(systemName: mode.symbol)
                }
            }
        }
    }

    /// The bottom bar of the system calendar, above the tab bar: today,
    /// calendars / invitations, and a new event. Search is the app's own.
    private var bottomBar: some View {
        HStack {
            Button { goToday() } label: {
                VStack(spacing: 0) {
                    Text(Date.now, format: .dateTime.weekday(.abbreviated)).font(.system(size: 9, weight: .bold)).textCase(.uppercase)
                    Text(Date.now, format: .dateTime.day()).font(.headline)
                }
                .frame(width: 50, height: 50)
            }
            .frosted(.regular.interactive(), in: .circle)
            .accessibilityLabel("Сегодня")
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Button { sheet = .calendars } label: { Image(systemName: "calendar").frame(width: 48, height: 50) }
                    .accessibilityLabel("Календари")
                    .grows("calendar.calendars", corner: 24)
                    // Held down: the island's switch, where it is wanted at once.
                    .contextMenu {
                        Toggle("Dynamic Island", isOn: Binding(get: { CalendarIsland.master }, set: { CalendarIsland.setMaster($0) }))
                    }
                // Reminders has its own tab; the button is only for when that tab is hidden.
                if !Self.remindersTab {
                    Button { openReminders() } label: { Image(systemName: "checklist").frame(width: 48, height: 50) }
                        .accessibilityLabel("Напоминания")
                }
                Button { sheet = .invitations } label: {
                    // As in the system calendar: a filled tray with the number of invitations waiting.
                    Image(systemName: model.pendingInvitations > 0 ? "tray.full.fill" : "tray").frame(width: 48, height: 50)
                        .overlay(alignment: .topTrailing) {
                            if model.pendingInvitations > 0 {
                                Text("\(model.pendingInvitations)").font(.caption2.weight(.bold)).foregroundStyle(.white)
                                    .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
                                    .background(.red, in: Capsule()).offset(x: 2, y: 4)
                            }
                        }
                }
                .accessibilityLabel("Приглашения")
                .grows("calendar.invitations", corner: 24)
            }
            .padding(.horizontal, 8)
            .frosted(.regular.interactive(), in: .capsule)
            Spacer(minLength: 8)
            NewEventMenu { sheet = .newEvent(selected) } give: { sheet = .from($0) } label: { Image(systemName: "plus").frame(width: 50, height: 50) }
                .frosted(.regular.interactive(), in: .circle)
                .accessibilityLabel("Новое событие")
                .grows("calendar.new", corner: 25)
        }
        .font(.title3)
        .foregroundStyle(.primary)
        .buttonStyle(.plain)
        // The edges line up with the tab bar below: its left edge, and the right
        // edge of its round search button, sit this far in from the screen's.
        .padding(.horizontal, width * 0.048)
        .padding(.top, 6)
        .padding(.bottom, 14)
        // The empty stretch between the buttons belongs to the bar: a tap there
        // must not reach the calendar beneath and pick a day.
        .background { Color.clear.contentShape(Rectangle()).onTapGesture {} }
    }

    private func showRequestedDay() {
        guard let day = model.requestedDay else { return }
        model.requestedDay = nil
        selected = Calendar.current.startOfDay(for: day)
        if level != .day { withAnimation(.easeInOut(duration: 0.25)) { settle(on: .day) } }
        dayFocus += 1
    }

    private func goToday() {
        Haptics.play(.selection)
        let today = Calendar.current.startOfDay(for: .now)
        selected = today
        switch level {
        case .year: yearJump = YearJump(year: Calendar.current.component(.year, from: today), animated: true)
        case .month: monthJump = MonthJump(month: index.index(of: today), day: today, animated: true)
        case .day: dayFocus += 1
        }
    }

}

/// How a page comes to rest, fitted to the paging of Apple's calendar (90 frames a second): a spring that
/// does not swing past its place and takes over the finger's speed, with a long soft end.
enum PageTiming {
    private static let pull = 20.0
    /// The turn under way, so that the strip over the page moves with it.
    static var turn: Animation = rest()

    /// `speed` is the finger's, towards where the page is going, over the way that is left.
    static func rest(speed: CGFloat = 0, over way: CGFloat = 1) -> Animation {
        // At `pull` the way left only fades out; anything faster would run past the page's place.
        let v = way > 1 ? min(max(Double(speed / way), 0), pull) : 0
        return .interpolatingSpring(mass: 1, stiffness: pull * pull, damping: 2 * pull, initialVelocity: v)
    }
}

/// Cuts at the sides and the bottom, not at the top.
private struct OpenTop: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY - 200, width: rect.width, height: rect.height + 200))
    }
}

/// Cuts only at the sides: what is taller than the row (the disc in flight) stays whole.
private struct SideClip: Shape {
    func path(in rect: CGRect) -> Path { Path(rect.insetBy(dx: 0, dy: -40)) }
}

/// The week of the chosen day, as the system calendar shows it above the hours.
/// Today is a red number, a red disc only when it is the chosen day. With two
/// days shown, the chosen day and the next are one capsule. The letters stay
/// where they are; when the chosen day is in another week the numbers slide
/// away like pages. The disc is one ball above the numbers: it flies to the new day, into the
/// next week too, and nothing cuts it.

struct WeekStrip: View {
    @Binding var selected: Date
    let multi: Bool
    /// How far under its place the row of numbers still is (on its way from the month), and how much
    /// of it and of the letters over it can be seen.
    var fall: CGFloat = 0
    var seen = 1.0
    var letters = 1.0
    /// While the disc moves to another day it swells and clears a little, like glass, as in
    /// the system calendar.
    @State private var swelling = false

    /// The first day of the week on show, and of the one sliding in.
    @State private var anchor: Date?
    @State private var incoming: Date?
    @State private var phase: CGFloat = 0
    @State private var direction: CGFloat = 1
    @State private var width: CGFloat = 390

    private var cal: Calendar { Calendar.current }
    private func weekStart(_ d: Date) -> Date { cal.dateInterval(of: .weekOfYear, for: d)?.start ?? cal.startOfDay(for: d) }

    var body: some View {
        let current = anchor ?? weekStart(selected)
        let names = (0..<7).map { cal.veryShortStandaloneWeekdaySymbols[(cal.firstWeekday - 1 + $0) % 7] }
        return VStack(spacing: 2) {
            HStack(spacing: 0) {
                ForEach(0..<7, id: \.self) { i in
                    Text(names[i]).font(.caption.weight(.semibold)).frame(maxWidth: .infinity)
                }
            }
            .opacity(letters)
            ZStack(alignment: .topLeading) {
                // With two days shown, one capsule lies under the chosen day and the next.
                if multi {
                    Capsule().fill(Color.secondary.opacity(0.28))
                        .frame(width: width / 7 + 40, height: 40)
                        .offset(x: discX)
                        .animation(seen == 0 ? nil : flight, value: selected)
                }
                pages(current, onDisc: false)
                ball(ZStack {
                    // Clearer in the air, yet nothing below shows through: neither the number nor the capsule.
                    Circle().fill(Color(uiColor: .systemBackground))
                    Circle().fill((cal.isDateInToday(selected) ? Color.red : Color.primary).opacity(swelling ? 0.6 : 1))
                })
                // The numbers once more in the disc's own colour, seen only where the disc is.
                pages(current, onDisc: true)
                    .mask(alignment: .topLeading) { ball(Circle().fill(.black)) }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .frame(height: 40)
            .clipShape(SideClip())
            .offset(y: fall)
            .opacity(seen)
        }
        .padding(.vertical, 6)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onAppear { anchor = weekStart(selected) }
        .onChange(of: selected) { _, new in
            let target = weekStart(new)
            // Unseen, the strip is simply on the new day.
            if seen == 0 { anchor = target; incoming = nil; phase = 0; return }
            swell()
            guard let shown = anchor, target != shown else { return }
            if incoming != nil { anchor = target; incoming = nil; phase = 0; return }
            direction = target > shown ? 1 : -1
            incoming = target
            phase = 0
            withAnimation(PageTiming.turn) { phase = 1 } completion: {
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { anchor = target; incoming = nil; phase = 0 }
            }
        }
    }

    private var column: Int { max(0, cal.dateComponents([.day], from: weekStart(selected), to: selected).day ?? 0) }
    private var discX: CGFloat { (CGFloat(column) + 0.5) * width / 7 - 20 }
    private var flight: Animation { Motion.reduces ? .easeInOut(duration: 0.2) : .spring(response: 0.38, dampingFraction: 0.8) }

    /// The ball: it grows a little in the air and settles on its day.
    private func ball(_ look: some View) -> some View {
        look
            .frame(width: 40, height: 40)
            .scaleEffect(swelling ? 1.22 : 1)
            .offset(x: discX)
            .animation(seen == 0 ? nil : flight, value: selected)
            .allowsHitTesting(false)
    }

    private func swell() {
        guard !Motion.reduces else { return }
        withAnimation(.easeOut(duration: 0.12)) { swelling = true } completion: {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { swelling = false }
        }
    }

    /// The week on show and, while the weeks turn, the one coming in.
    private func pages(_ current: Date, onDisc: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            numbers(of: current, onDisc: onDisc)
                .offset(x: -direction * phase * width)
            if let incoming {
                numbers(of: incoming, onDisc: onDisc)
                    .offset(x: direction * (1 - phase) * width)
            }
        }
    }

    private func numbers(of start: Date, onDisc: Bool) -> some View {
        let week: [Date] = (0..<7).compactMap { cal.date(byAdding: .day, value: $0, to: start) }
        return HStack(spacing: 0) {
            ForEach(Array(week.enumerated()), id: \.offset) { _, day in
                Button {
                    Haptics.play(.selection)
                    withAnimation(.easeInOut(duration: 0.2)) { selected = day }
                } label: {
                    Text(day, format: .dateTime.day())
                        .font(.title3.weight(.medium))
                        .foregroundStyle(numberColor(day, onDisc: onDisc))
                        .frame(width: 40, height: 40)
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(cal.isDate(day, inSameDayAs: selected) ? .isSelected : [])
            }
        }
    }

    private func numberColor(_ day: Date, onDisc: Bool) -> Color {
        if onDisc { return cal.isDateInToday(selected) ? .white : Color(uiColor: .systemBackground) }
        if cal.isDateInToday(day) { return .red }
        let next = cal.date(byAdding: .day, value: 1, to: selected) ?? selected
        if multi, cal.isDate(day, inSameDayAs: selected) || cal.isDate(day, inSameDayAs: next) { return .primary }
        return cal.isDateInWeekend(day) ? .secondary : .primary
    }
}
#endif
