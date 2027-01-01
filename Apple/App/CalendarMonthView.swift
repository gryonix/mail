import SwiftUI
import os
import QuartzCore

/// How the months are drawn. The first three scroll as one long strip and differ
/// in how much of each day they show; "List" keeps a compact month on top and
/// the selected day's events underneath.
enum CalMode: String, CaseIterable, Identifiable {
    case compact, stacked, details, list
    var id: String { rawValue }

    var title: String {
        switch self {
        case .compact: String(localized: "Компактный")
        case .stacked: String(localized: "Стопкой")
        case .details: String(localized: "Подробно")
        case .list: String(localized: "Список")
        }
    }
    var symbol: String {
        switch self {
        case .compact: "rectangle.split.3x1"
        case .stacked: "rectangle.grid.1x2"
        case .details: "rectangle.grid.2x2"
        case .list: "list.bullet.rectangle"
        }
    }
    /// Where the look stands on the scale of detail: dots 0, bars 1, pills 2.
    var level: CGFloat {
        switch self {
        case .compact, .list: 0
        case .stacked: 1
        case .details: 2
        }
    }

    /// The week's height between the three looks, so that it can change continuously. Past the
    /// last look (2) only the height goes on growing, up to `tallest` at 3.
    static func rowHeight(atLevel l: CGFloat) -> CGFloat {
        let c = min(max(l, 0), 3)
        if c <= 1 { return 62 + (98 - 62) * c }
        return c <= 2 ? 98 + (142 - 98) * (c - 1) : 142 + (tallest - 142) * (c - 2)
    }
    static let tallest: CGFloat = 290

    /// The other way: where on the scale of detail a week of this height stands.
    static func level(atHeight h: CGFloat) -> CGFloat {
        if h <= 98 { return max((h - 62) / (98 - 62), 0) }
        return h <= 142 ? 1 + (h - 98) / (142 - 98) : min(2 + (h - 142) / (tallest - 142), 3)
    }

    /// How many lines of events a day has room for under its number.
    static func lines(atHeight h: CGFloat) -> Int {
        3 + max(Int((h - 142) / (WeekSpans.pillHeight + WeekSpans.gap)), 0)
    }

    /// Height of one week in the strip.
    var rowHeight: CGFloat {
        switch self {
        case .compact, .list: 62
        case .stacked: 98
        case .details: 142
        }
    }
}

/// Asks the month list to go to a month. A new request each time, so the same
/// month asked twice still moves.
struct MonthJump: Equatable {
    let month: Int
    /// A day of it that has to be seen, however tall the weeks are.
    var day: Date?
    let animated: Bool
    let id = UUID()
}

#if os(iOS)
/// The month level: every month from 1900 to 2200 as one strip, as the system
/// calendar has it. A week crossing two months appears twice, each time with
/// only its own month's days.
struct MonthLevel: View {
    let model: CalendarStore
    let mode: CalMode
    @Binding var selected: Date
    @Binding var jump: MonthJump?
    /// The month at the top changed.
    let shown: (Int) -> Void
    /// A day was touched (not in "List").
    let openDay: (Date) -> Void
    let openEvent: (CalEvent) -> Void
    /// Two fingers chose another look for the months.
    var setMode: (CalMode) -> Void = { _ in }
    let places: LevelPlaces
    /// How it is drawn while the calendar goes to another level.
    let pose: MonthPose

    private let index = MonthIndex.shared
    @AppStorage(WeekNumbers.key) private var weekNumbers = false

    /// The mode being drawn: it follows `mode` a moment later, behind a short fade.
    @State private var drawn: CalMode
    @State private var fade = false
    /// While one look turns into another: how far along the scale of detail the rows are.
    @State private var detail: CGFloat
    @State private var morph: Morph?
    /// While two fingers change the look: the week's height at the start, and the place between them,
    /// in the list and on the screen: it stays under them.
    @State private var pinchBase: CGFloat?
    @State private var grip = Anchor(spot: .init(month: 0), at: 0)
    /// How tall the fingers left the weeks of the last look, on the scale of detail (2...3).
    @AppStorage("calendarWeekTall") private var tall = 2.0
    /// The day's list is there, and how much of its way up it has come. It slides over the weeks: making
    /// the weeks' own list shorter on every frame would lay everything out again and stop the motion.
    @State private var listed: Bool
    @State private var listUp: CGFloat
    /// How far beyond the screen rows exist. While the weeks change height only the ones just beside it; when
    /// it is still again the margin grows back step by step, a row or two a frame.
    @State private var reach: CGFloat = Self.margin
    /// While the look changes: how many rows, from the top, already have the looks that are not seen yet. They
    /// are made one row a frame: all at once they cost several frames.
    @State private var prepared: Int?
    @State private var spans = SpansCache()

    /// A place in the list, and where on the screen (from the top of the list) it is held.
    private struct Anchor: Equatable {
        var spot: MonthIndex.Spot
        var at: CGFloat
        /// In the middle of what is seen, however high that is.
        var middle = false
    }

    private struct Morph {
        /// How far it has come, and when its last frame was drawn. A frame that took long to make
        /// counts as a short one, so that none of the motion is lost to it.
        var elapsed = 0.0
        var last: Date?
        let from: CGFloat
        let to: CGFloat
        let anchor: Anchor
        /// Where the list stands at the start and at the end, when it also moves on the way.
        let slide: (from: CGFloat, to: MonthIndex.Spot)?
        /// How far up the day's list is at the start and at the end, when it comes or goes.
        let list: (from: CGFloat, to: CGFloat)?
    }
    /// The week's height now, which follows the morph frame by frame.
    private var rowH: CGFloat { CalMode.rowHeight(atLevel: detail) }
    @State private var scroll: ScrollPosition
    /// The offset in steps of `Self.step`: the rows are made again only when it changes.
    @State private var bucket: Int
    @State private var topMonth: Int
    @State private var viewport: CGFloat = 700
    /// The height under the letters, for the months and the day's list together.
    @State private var whole: CGFloat = 700
    @State private var width: CGFloat = 390
    @State private var held = 0
    @State private var holdTarget: Anchor?

    /// Where the list is, kept out of state so that scrolling does not redraw the view.
    private final class Probe { var y: CGFloat = 0; var nudge = false; var seen = Int.min }
    @State private var probe = Probe()

    /// Six short weeks: the month over the day's list.
    private static let monthOverList: CGFloat = CalMode.list.rowHeight * 6 - 8
    private static let step: CGFloat = 150
    private static let margin: CGFloat = 900
    private static let movingMargin: CGFloat = 160

    init(model: CalendarStore, mode: CalMode, start: Int, selected: Binding<Date>, jump: Binding<MonthJump?>,
         shown: @escaping (Int) -> Void, openDay: @escaping (Date) -> Void,
         openEvent: @escaping (CalEvent) -> Void, setMode: @escaping (CalMode) -> Void = { _ in },
         places: LevelPlaces, pose: MonthPose) {
        self.places = places
        self.pose = pose
        self.model = model
        self.mode = mode
        self.setMode = setMode
        _selected = selected
        _jump = jump
        self.shown = shown
        self.openDay = openDay
        self.openEvent = openEvent
        let idx = MonthIndex.shared
        let kept = UserDefaults.standard.object(forKey: "calendarWeekTall") as? Double ?? 2
        let level = mode == .details ? min(max(CGFloat(kept), 2), 3) : mode.level
        places.rowHeight = CalMode.rowHeight(atLevel: level)
        places.overList = mode == .list ? Self.monthOverList : nil
        let y = places.landing(start, day: nil, index: idx)
        _drawn = State(initialValue: mode)
        _detail = State(initialValue: level)
        _listed = State(initialValue: mode == .list)
        _listUp = State(initialValue: mode == .list ? 1 : 0)
        _scroll = State(initialValue: ScrollPosition(y: y))
        _bucket = State(initialValue: Int(y / Self.step))
        _topMonth = State(initialValue: start)
        // The list is held at this month from the first moment (see the hold below).
        _holdTarget = State(initialValue: Self.anchor(start, places: places, index: idx))
        _held = State(initialValue: 1)
    }

    var body: some View {
        VStack(spacing: 0) {
            weekdays
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { places.letters = $0 }
                .opacity(pose.letters)
            ZStack(alignment: .top) {
                ScrollView {
                    // Over the height and not in it: as wide as they were, the weeks kept the list from growing narrower when the phone turned.
                    Color.clear.frame(height: index.totalHeight(rowHeight: rowH)).overlay(alignment: .topLeading) { ZStack(alignment: .topLeading) { rows } }
                }
                .scrollPosition($scroll)
                .opacity(fade ? 0 : 1)
                .overlay {
                    // Ticks with the screen while the rows turn into another look.
                    if morph != nil {
                        TimelineView(.animation) { ctx in
                            Color.clear.onChange(of: ctx.date) { _, now in stepMorph(now) }
                        }
                        .allowsHitTesting(false)
                    }
                }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { viewport = $0.height; width = $0.width }
                // One handler, as in the year list: the month comes from the offset just reported,
                // never from a stored one that may still be 0 (January 1900).
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
                    probe.y = y
                    #if DEBUG && os(iOS)
                    if pinchBase != nil { FrameMonitor.astray(y - offset(of: grip)) }
                    #endif
                    places.monthY = y
                    let b = Int(y / Self.step)
                    if b != probe.seen {
                        probe.seen = b
                        bucket = b
                        // While a jump is held, the positions on the way are not the
                        // month shown, until the person scrolls.
                        if holdTarget != nil, scroll.isPositionedByUser { holdTarget = nil }
                    }
                    if holdTarget == nil { noteTop(y) }
                }
                // The system pulls a list back some time after the tab first
                // appears, with no one touching it, and undoes a jump made before
                // that. So a jump is held for a moment, and put back if it drifts.
                .task(id: held) {
                    guard held > 0, let target = holdTarget else { return }
                    for _ in 0..<30 {
                        try? await Task.sleep(for: .milliseconds(100))
                        if Task.isCancelled || holdTarget != target || scroll.isPositionedByUser { return }
                        let want = offset(of: target)
                        #if DEBUG
                        Logger(subsystem: "gm", category: "month").notice("hold want \(want) y \(probe.y) viewport \(viewport) total \(index.totalHeight(rowHeight: rowH))")
                        #endif
                        if abs(probe.y - want) > 2 {
                            probe.nudge.toggle()
                            scroll.scrollTo(y: want + (probe.nudge ? 0.01 : 0))
                        }
                    }
                    if holdTarget == target { holdTarget = nil }
                }
                // At rest the weeks end where the day's list begins; on the way it lies over them.
                .frame(height: listed && listUp == 1 ? Self.monthOverList : nil)
                .scaleEffect(pose.scale(pose.scale), anchor: .topLeading)
                .offset(x: pose.place.x * (1 - pose.grown), y: pose.place.y * (1 - pose.grown))
                .opacity(pose.rows)
                if listed {
                    VStack(spacing: 0) {
                        Divider()
                        CalendarDayList(day: selected, events: model.days[selected] ?? [], open: openEvent)
                    }
                    .frame(maxHeight: .infinity)
                    .background(.background)
                    .padding(.top, Self.monthOverList)
                    .offset(y: pose.drop * pose.parted + (whole - Self.monthOverList + 120) * (1 - listUp))
                    .opacity(pose.rows)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                whole = $0
                places.monthHeight = $0
                // At once, and not only at the next look of the hold.
                if let target = holdTarget, target.middle, morph == nil, pinchBase == nil { scroll.scrollTo(y: offset(of: target)) }
            }
        }
        .onAppear { places.rowHeight = rowH; place(topMonth) }
        #if DEBUG && os(iOS)
        .onAppear { offerAutoPinch() }
        #endif
        .onChange(of: detail) { places.rowHeight = rowH }
        #if os(iOS)
        // Two fingers change how much each day shows: dots, bars, pills, as the fingers move.
        .gesture(SpreadGesture { state, scale, place in pinched(state, scale, at: place.y - places.letters) })
        #endif
        .onChange(of: jump) { _, request in
            guard let request else { return }
            jump = nil
            go(to: request)
        }
        .onChange(of: mode) { _, new in changeMode(to: new) }
    }

    // MARK: Rows

    private var rows: some View {
        let rowHeight = rowH
        let from = CGFloat(bucket) * Self.step - reach
        let to = CGFloat(bucket) * Self.step + viewport + reach
        let today = Calendar.current.startOfDay(for: .now)
        // The week the list parts at on the way to a day: it and those above go up, the others down.
        let part = pose.day.map { index.rowTop(of: $0, rowHeight: rowHeight) + 1 } ?? .infinity
        let apart = pose.drop * pose.parted
        let all = index.rows(from: from, to: to, rowHeight: rowHeight)
        return ForEach(Array(all.enumerated()), id: \.element.id) { i, row in
            rowView(row, rowHeight: rowHeight, today: today, ready: prepared.map { i < $0 } ?? true)
                .frame(maxWidth: .infinity)
                .offset(y: row.y + (row.y < part ? -apart : apart))
        }
    }

    @ViewBuilder
    private func rowView(_ row: MonthIndex.Row, rowHeight: CGFloat, today: Date, ready: Bool) -> some View {
        if let week = row.week {
            let days = index.days(month: row.month, week: week)
            WeekPicture(days: days, plan: spans.plan(row.id, days: days, model: model, lines: CalMode.lines(atHeight: rowHeight)),
                        level: min(detail, 2), ready: ready, moving: morph != nil || pinchBase != nil, list: drawn == .list, today: today,
                        selected: drawn == .list ? selected : nil, width: width, weekNumbers: weekNumbers,
                        clock: EventClock.shared.now, skipped: EventSkipMarks.shared.keys)
                .frame(width: width, height: CalMode.tallest)
                .allowsHitTesting(false)
                .frame(height: rowHeight, alignment: .top)
                .contentShape(Rectangle())
                // One touch handler for the week (seven per week made every frame of a turn dearer).
                .onTapGesture(count: 1, coordinateSpace: .named("calendarContent")) { point in
                    let column = min(max(Int(point.x / max(width / 7, 1)), 0), 6)
                    if let day = days[column] { tap(day) }
                }
        } else {
            let start = index.starts[row.month]
            let column = index.leading[row.month]
            VStack(alignment: .leading, spacing: 0) {
                Spacer(minLength: 0)
                Text(start, format: .dateTime.month(.abbreviated))
                    .font(.title3.weight(.semibold))
                    .padding(.leading, width / 7 * CGFloat(column) + 10)
                    // The line under it is the week's own, which leaves room for the week's number. Two lay here, one
                    // under the other, and the upper one went through the number.
                    .padding(.bottom, 5)
            }
            .frame(height: MonthIndex.headerHeight)
        }
    }

    private func tap(_ day: Date) {
        Haptics.play(.selection)
        selected = day
        if drawn != .list { openDay(day) }
    }

    private var weekdays: some View {
        let cal = Calendar.current
        let symbols = cal.veryShortStandaloneWeekdaySymbols
        let order = (0..<7).map { symbols[(cal.firstWeekday - 1 + $0) % 7] }
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(0..<7, id: \.self) { i in
                    Text(order[i]).font(.caption.weight(.semibold)).frame(maxWidth: .infinity)
                }
            }
            .padding(.vertical, 6)
            Divider()
        }
    }

    // MARK: Moving

    #if DEBUG && os(iOS)
    /// `-gmAutoCalendar`: the fingers' part played by the app itself, for measuring: a UI test reads the
    /// whole screen in the middle of its own pinch and stops everything for a second.
    static var autoPinch: ((CGFloat, Double) async -> Void)?
    private func offerAutoPinch() {
        guard ProcessInfo.processInfo.arguments.contains("-gmAutoCalendar") else { return }
        Self.autoPinch = { end, seconds in
            pinched(.began, 1, at: 330)
            let from = CACurrentMediaTime()
            while true {
                let t = min((CACurrentMediaTime() - from) / seconds, 1), eased = t * t * (3 - 2 * t)
                pinched(.changed, pow(end, eased), at: 330 + 12 * sin(t * 9))
                if t == 1 { break }
                try? await Task.sleep(for: .milliseconds(8))
            }
            pinched(.ended, end, at: 330)
        }
    }
    #endif

    private func place(_ month: Int) {
        let to = Self.anchor(month, places: places, index: index)
        hold(to)
        scroll.scrollTo(y: offset(of: to))
    }

    /// This month: today's week in the middle; another: its beginning at the top.
    private static func anchor(_ month: Int, places: LevelPlaces, index: MonthIndex) -> Anchor {
        guard month == index.index(of: .now) else { return Anchor(spot: .init(month: month), at: 0) }
        return Anchor(spot: middleOfToday(index), at: 0, middle: true)
    }
    private static func middleOfToday(_ index: MonthIndex) -> MonthIndex.Spot {
        let m = index.index(of: .now), day = Calendar.current.component(.day, from: .now) - 1
        return MonthIndex.Spot(month: m, header: MonthIndex.headerHeight, weeks: CGFloat((index.leading[m] + day) / 7) + 0.5)
    }

    private func hold(_ anchor: Anchor) {
        holdTarget = anchor
        held += 1
    }

    /// Where the list has to stand for a place in it to be where it is held on the screen.
    private func offset(of anchor: Anchor) -> CGFloat {
        max(index.y(of: anchor.spot, rowHeight: rowH) - (anchor.middle ? places.seen / 2 : anchor.at), 0)
    }

    private func noteTop(_ y: CGFloat) {
        // The month whose name comes under the bar is the one shown, not the one whose last line leaves.
        let m = places.isOnToday(y, index) ? index.index(of: .now) : index.month(at: y + MonthIndex.headerHeight, rowHeight: rowH)
        if m != topMonth { topMonth = m; shown(m) }
    }

    private func go(to request: MonthJump) {
        topMonth = request.month
        shown(request.month)
        let y = places.landing(request.month, day: request.day, index: index)
        if request.animated {
            // A slide is left alone: holding it would cut it short.
            holdTarget = nil
            withAnimation(Motion.smooth) { scroll.scrollTo(y: y) }
        } else {
            let to = Self.anchor(request.month, places: places, index: index)
            hold(to.middle && abs(offset(of: to) - y) < 1 ? to : Anchor(spot: index.spot(at: y, rowHeight: rowH), at: 0))
            scroll.scrollTo(y: y)
        }
    }

    /// Where a look stands on the scale of detail; the last keeps the height the fingers left it at.
    private func level(of m: CalMode) -> CGFloat { m == .details ? CGFloat(min(max(tall, 2), 3)) : m.level }

    /// The looks turn into each other in one continuous motion, as Apple's do: the dots stretch into
    /// bars and the bars into pills while the weeks grow, and the week at the top stays there. The day's
    /// list comes up from below while the weeks over it draw together to one short month.
    private func changeMode(to new: CalMode) {
        // The fingers carry the rows themselves; only the bar's symbol follows here.
        if pinchBase != nil { drawn = new; return }
        #if DEBUG && os(iOS)
        FrameMonitor.watch("mode → \(new.rawValue)", seconds: 0.8)
        #endif
        guard !Motion.reduces else { return fadeMode(to: new) }
        drawn = new
        let onToday = places.isOnToday(probe.y, index) || new == .list && topMonth == index.index(of: .now)
        places.overList = new == .list ? Self.monthOverList : nil
        if new == .list { listed = true }
        if onToday {
            // Today stays in the middle, or comes there.
            let middle = Self.anchor(index.index(of: .now), places: places, index: index)
            turn(to: level(of: new), anchor: middle, slide: (probe.y - offset(of: middle), middle.spot),
                 list: new == .list ? (listUp, 1) : listed ? (listUp, 0) : nil)
        } else if new == .list {
            // The month begins at the top there: the list goes to it on the way.
            let start = MonthIndex.Spot(month: topMonth)
            turn(to: level(of: new), anchor: Anchor(spot: start, at: 0),
                 slide: (probe.y - index.y(of: start, rowHeight: rowH), start), list: (listUp, 1))
        } else {
            turn(to: level(of: new), anchor: Anchor(spot: index.spot(at: max(probe.y, 0), rowHeight: rowH), at: 0),
                 list: listed ? (listUp, 0) : nil)
        }
    }

    /// For those who asked for less motion: the new look takes the old one's place behind a short fade.
    private func fadeMode(to new: CalMode) {
        let month = topMonth
        withAnimation(.easeOut(duration: 0.09)) { fade = true }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            // The offsets seen while the rows change height belong to no month:
            // the list is held at this one until it settles.
            drawn = new
            detail = level(of: new)
            listed = new == .list
            places.overList = listed ? Self.monthOverList : nil
            places.rowHeight = rowH
            listUp = listed ? 1 : 0
            place(month)
            bucket = Int(offset(of: Self.anchor(month, places: places, index: index)) / Self.step)
            try? await Task.sleep(for: .milliseconds(30))
            withAnimation(.easeIn(duration: 0.16)) { fade = false }
        }
    }

    /// The spring's time, fitted to Apple's turn from one look to another.
    private static let turnTime = 0.32

    private func turn(to level: CGFloat, anchor: Anchor, slide: (from: CGFloat, to: MonthIndex.Spot)? = nil,
                      list: (from: CGFloat, to: CGFloat)? = nil) {
        hold(anchor)
        startMoving()
        morph = Morph(from: detail, to: level, anchor: anchor, slide: slide, list: list)
    }

    #if os(iOS)
    /// The weeks grow and shrink with the fingers, around the place between them, through the three looks
    /// and on past the last. Let go, they settle on the nearest look; past the last they stay as tall as
    /// they were left. The list look is chosen by hand only.
    private func pinched(_ state: UIGestureRecognizer.State, _ scale: CGFloat, at y: CGFloat) {
        guard drawn != .list else { return }
        switch state {
        case .began:
            #if DEBUG
            FrameMonitor.watch("pinch", seconds: 12)
            #endif
            morph = nil
            startMoving()
            pinchBase = rowH
            grip = Anchor(spot: index.spot(at: max(probe.y + y, 0), rowHeight: rowH), at: y)
            hold(grip)
        case .changed:
            guard let base = pinchBase, scale > 0 else { return }
            detail = CalMode.level(atHeight: base * scale)
            prepareMore()
            grip.at = y
            holdTarget = grip
            stand(at: offset(of: grip))
            let near = look(at: detail)
            if near != mode { Haptics.play(.selection); setMode(near) }
        case .ended, .cancelled, .failed:
            guard pinchBase != nil else { return }
            #if DEBUG
            FrameMonitor.stop(after: 0.5)
            #endif
            let near = look(at: detail)
            if near != mode { setMode(near) }
            pinchBase = nil
            drawn = near
            if near == .details { tall = Double(max(detail, 2)) }
            turn(to: level(of: near), anchor: grip)
        default: break
        }
    }

    private func look(at detail: CGFloat) -> CalMode { detail < 0.5 ? .compact : detail < 1.5 ? .stacked : .details }
    #endif

    private func stand(at y: CGFloat) {
        scroll.scrollTo(y: y)
        bucket = Int(y / Self.step)
    }

    /// One frame of the turn: a spring that does not swing past its end.
    private func stepMorph(_ now: Date) {
        guard let m = morph else { return }
        let step = m.last.map { min(max(now.timeIntervalSince($0), 0), 1 / 40) } ?? 0
        let elapsed = m.elapsed + step
        morph?.elapsed = elapsed
        morph?.last = now
        let w = 2 * .pi / Self.turnTime * elapsed
        let left = w > 9 ? 0 : CGFloat((1 + w) * exp(-w))
        detail = m.to + (m.from - m.to) * left
        prepareMore()
        var y = offset(of: m.anchor)
        if let slide = m.slide { y += slide.from * left }
        stand(at: y)
        if let list = m.list { listUp = list.to + (list.from - list.to) * left }
        guard left == 0 else { return }
        if drawn != .list { listed = false }
        morph = nil
        prepared = nil
        noteTop(y)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            while morph == nil, pinchBase == nil, reach < Self.margin {
                reach = min(reach + 60, Self.margin)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func startMoving() {
        reach = Self.movingMargin
        if prepared == nil { prepared = 0 }
    }

    private func prepareMore() { if let n = prepared, n < 60 { prepared = n + 1 } }
}

// MARK: - A week in the strip

/// What a week shows: its events by day, its lines, and how many of them each day has room for.
@MainActor final class WeekPlan {
    let version: Int
    let events: [[CalEvent]]
    let spans: WeekSpans
    let rooms: [Int]
    init(version: Int, days: [Date?], events all: [Date: [CalEvent]], lines: Int) {
        self.version = version
        events = days.map { $0.flatMap { all[$0] } ?? [] }
        let spans = WeekSpans(days: days, events: all, lines: lines)
        self.spans = spans
        rooms = spans.slots.map { WeekSpans.visibleLines($0.count, of: lines) }
    }
}

/// The plans of the weeks last drawn: they are asked for on every frame of a movement, and working one out
/// goes through the calendar for every event.
@MainActor private final class SpansCache {
    private var plans: [Int: WeekPlan] = [:]
    func plan(_ row: Int, days: [Date?], model: CalendarStore, lines: Int) -> WeekPlan {
        let version = model.daysVersion, key = row * 64 + min(lines, 63)
        if let hit = plans[key], hit.version == version { return hit }
        if plans.count > 600 { plans.removeAll(keepingCapacity: true) }
        let made = WeekPlan(version: version, days: days, events: model.days, lines: lines)
        plans[key] = made
        return made
    }
}

#endif

// MARK: - Events of several days

/// One week's events that run over more than one of its days: each gets a line of its own
/// for its whole run, and the days keep that line free, so the event is drawn as one band
/// from its first day to its last, as the system calendar draws it.
struct WeekSpans {
    struct Segment: Identifiable {
        let event: CalEvent
        let lane: Int
        let from: Int
        let to: Int
        var id: String { "\(event.id)-\(lane)-\(from)" }
    }

    static let barHeight: CGFloat = 5
    static let pillHeight: CGFloat = 18
    static let gap: CGFloat = 3
    /// Under the number: the cell's top padding, the number and the space after it.
    static let top: CGFloat = 5 + 34 + 4

    /// How many lines a day shows when it has this many: when they do not all fit, the last says "+n".
    static func visibleLines(_ count: Int, of lines: Int) -> Int { count <= lines ? count : lines - 1 }

    let slots: [[CalEvent?]]
    let segments: [Segment]
    /// Per day: how many of its events are not drawn.
    let hidden: [Int]

    init(days: [Date?], events: [Date: [CalEvent]], lines: Int = 3) {
        let cal = Calendar.current
        func several(_ e: CalEvent) -> Bool {
            let last = cal.startOfDay(for: e.end > e.start ? e.end.addingTimeInterval(-1) : e.start)
            return last > cal.startOfDay(for: e.start)
        }
        // Each event of several days, with the columns of this week it is on.
        var runs: [(event: CalEvent, from: Int, to: Int)] = []
        var at: [String: Int] = [:]
        for (c, day) in days.enumerated() {
            guard let day else { continue }
            for e in events[day] ?? [] where several(e) {
                if let i = at[e.id], runs[i].to == c - 1 { runs[i].to = c }
                else { at[e.id] = runs.count; runs.append((e, c, c)) }
            }
        }
        runs.removeAll { $0.from == $0.to }
        runs.sort { $0.from != $1.from ? $0.from < $1.from : ($0.to - $0.from) > ($1.to - $1.from) }
        // Each takes the first line free over its whole run.
        var lanes: [[Bool]] = []
        var placed: [(event: CalEvent, lane: Int, from: Int, to: Int)] = []
        for r in runs {
            var lane = 0
            while lane < lanes.count, lanes[lane][r.from...r.to].contains(true) { lane += 1 }
            if lane == lanes.count { lanes.append(Array(repeating: false, count: 7)) }
            for c in r.from...r.to { lanes[lane][c] = true }
            placed.append((r.event, lane, r.from, r.to))
        }
        let spanning = Set(placed.map(\.event.id))
        var slots: [[CalEvent?]] = Array(repeating: [], count: 7)
        for (c, day) in days.enumerated() {
            guard let day else { continue }
            let mine = placed.filter { $0.from <= c && c <= $0.to }
            let used = (mine.map(\.lane).max() ?? -1) + 1
            var line: [CalEvent?] = Array(repeating: nil, count: used)
            line += (events[day] ?? []).filter { !spanning.contains($0.id) }.map { Optional($0) }
            slots[c] = line
        }
        var hidden = Array(repeating: 0, count: 7)
        for (c, day) in days.enumerated() {
            guard let day else { continue }
            let room = Self.visibleLines(slots[c].count, of: lines)
            let bands = placed.filter { $0.from <= c && c <= $0.to && $0.lane < room }.count
            let own = slots[c].prefix(room).compactMap { $0 }.count
            hidden[c] = max((events[day] ?? []).count - bands - own, 0)
        }
        // A band shows only on the days that still have room for its line.
        var segments: [Segment] = []
        for p in placed {
            var c = p.from
            while c <= p.to {
                guard p.lane < Self.visibleLines(slots[c].count, of: lines) else { c += 1; continue }
                var end = c
                while end + 1 <= p.to, p.lane < Self.visibleLines(slots[end + 1].count, of: lines) { end += 1 }
                segments.append(Segment(event: p.event, lane: p.lane, from: c, to: end))
                c = end + 1
            }
        }
        self.slots = slots
        self.segments = segments
        self.hidden = hidden
        var bands: [[CalEvent?]] = Array(repeating: [], count: 7)
        for c in 0..<7 {
            let mine = placed.filter { $0.from <= c && c <= $0.to }
            var line: [CalEvent?] = Array(repeating: nil, count: (mine.map(\.lane).max() ?? -1) + 1)
            for p in mine { line[p.lane] = p.event }
            bands[c] = line
        }
        self.byLane = bands
    }

    private let byLane: [[CalEvent?]]

    /// The events of several days on this day, each at the line it keeps all week.
    func bands(at column: Int) -> [CalEvent?] { byLane[column] }
}
