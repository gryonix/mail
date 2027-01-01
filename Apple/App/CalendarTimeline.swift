#if os(iOS)
import SwiftUI
import os

/// One day, or two side by side, as the system calendar draws them: a row for
/// all-day events, then the hours down the page with each event as a block where
/// it happens, and on today a red line at the present time.
///
/// The page scrolls like any scroll view. What is done to it goes through UIKit
/// recognizers (`CalendarGestures.swift`), which leave the scrolling alone:
/// a long press on an empty place makes a new event there, a long press on an
/// event picks it up (a small menu, handles to stretch it) and it is dragged to
/// another time, two fingers stretch the hours. Everything snaps to a quarter
/// of an hour.
struct CalendarTimeline: View {
    @Environment(\.calendarBarTop) private var barTop
    @AppStorage(WeekNumbers.key) private var weekNumbers = false
    /// The screen's y where this scroll view ends.
    @State private var bottomY: CGFloat = 0
    /// Only from a bar that stands below the top of the hours, and never more than bars can take. When the
    /// calendar opens for the first time the bar says for a moment that it is at -35, and the hours have no
    /// height yet: a scroll view is then as tall as its margin, the margin grew with it, by 211 points a
    /// round, and the app hung until iOS closed it.
    private var clearance: CGFloat { barTop.isFinite && barTop > topY ? min(max(0, bottomY - barTop), 260) : 0 }
    let days: [Date]
    let eventsOn: (Date) -> [CalEvent]
    let model: CalendarStore
    let open: (CalEvent) -> Void
    /// A long press on an empty place: the moment to start a new event at.
    let create: (Date) -> Void
    /// The sheet of that event is up.
    var creating = false
    /// Changes when the page should go back to its first hour (the day was
    /// opened, or "today" was pressed).
    var focus = 0
    /// A page turn: how many days to move the shown days by (the number of days
    /// on the page, forward or back).
    var turn: (Int) -> Void = { _ in }
    /// A whole week on the page: it turns a week at a time.
    var byWeek = false
    /// Two fingers pinched past the smallest hours (a wider view: day → week →
    /// month), or spread past the largest (back to a closer one).
    var zoomOut: (() -> Void)? = nil
    var zoomIn: (() -> Void)? = nil
    /// A tap on a day's name in a week: open that day.
    var pickDay: ((Date) -> Void)? = nil
    /// Nobody sees the hours now: another day is simply there, no page turns to it.
    var quiet = false

    /// The height of one hour, which two fingers change; kept between visits,
    /// one for a day and one for a week. At the smallest the whole day fills
    /// what is seen of the hours, as in the system calendar.
    static let hourRange: ClosedRange<CGFloat> = 14...140
    @AppStorage("calendarHourHeight") private var hourStored = 50.0
    @AppStorage("calendarWeekHourHeight") private var weekHourStored = 30.0
    /// The height of the hours between the bars that float over them.
    @State private var seenHeight: CGFloat = 0
    /// The screen's y where this scroll view begins.
    @State private var topY: CGFloat = 0
    /// What of the hours is seen: from the top of the scroll view to where the bars begin.
    private var seen: CGFloat { barTop.isFinite && barTop > topY ? barTop - topY - allDayHeight(of: shown) : seenHeight }
    private var lowest: CGFloat { max(Self.hourRange.lowerBound, seen / 24) }
    /// A week's columns are narrow: its hours grow less, so a spread soon opens the day.
    private var highest: CGFloat { byWeek ? 80 : Self.hourRange.upperBound }
    private var hour: CGFloat {
        min(max(CGFloat(byWeek ? weekHourStored : hourStored), lowest), highest)
    }
    private func setHour(_ v: CGFloat) { if byWeek { weekHourStored = Double(v) } else { hourStored = Double(v) } }
    private let gutter: CGFloat = 64
    private let step = 15.0

    @State private var position = ScrollPosition()
    @State private var labels = HourLabels.make()

    /// What the gestures need to know about the page. A class, so that the
    /// scroll offset changing sixty times a second does not rebuild the view.
    private final class Probe {
        var offsetY: CGFloat = 0
        var viewHeight: CGFloat = 600
        var width: CGFloat = 390
        /// While pinching: the hour height at the start, and the moment under
        /// the fingers, so that moment stays under them.
        var pinchBase: CGFloat?
        var pinchFocusY: CGFloat = 0
        var pinchFocusHours: CGFloat = 0
        /// A change of view was made by this pinch already.
        var pinchFired = false
    }
    @State private var probe = Probe()

    // Working with events.
    private enum Handle { case move, top, bottom }
    private struct Edit {
        let event: CalEvent
        let handle: Handle
        var start: Date
        var end: Date
    }
    private struct Pick {
        let event: CalEvent
        let handle: Handle
        let from: CGPoint
    }
    @State private var selectedID: String?
    /// Where a copied event may be put down: an empty place that was held.
    /// Counts the long presses, so each one brings its menu up again.
    @State private var holds = 0
    @State private var pasteSpot: (start: Date, at: CGPoint)?
    @Environment(\.openURL) private var openURL
    @State private var edit: Edit?
    @State private var pick: Pick?
    /// The new event under the finger.
    @State private var newBlock = NewBlock()
    @State private var confirmDelete: CalEvent?
    /// How far the finger has pulled the columns sideways, and whether they are
    /// still settling after it let go.
    @State private var slide = Slide()
    private var drag: CGFloat {
        get { slide.x }
        nonmutating set { slide.x = newValue }
    }
    @State private var settling = false
    @State private var viewWidth: CGFloat = 390
    @Environment(\.colorScheme) private var scheme

    private var firstDay: Date { shown.first ?? .now }
    private var columnWidth: CGFloat { (probe.width - gutter - 8) / CGFloat(max(shown.count, 1)) }

    // MARK: Paging

    /// The days on screen while a turn settles, so the page that is leaving
    /// stays what it was while the choice of day has already moved on.
    @State private var frozen: [Date]?
    /// The days last taken note of. Another day chosen by a tap is drawn only once the slide to it is set up:
    /// for one drawing the pages stood around the new day, and all that was made for the old one was thrown away.
    @State private var landed: [Date]?
    private var shown: [Date] { frozen ?? landed ?? days }
    private var pageSize: Int { max(shown.count, 1) }

    /// While a tap on a day (or "today") slides the page over, the days it
    /// slides to, and on which side they wait.
    @State private var incoming: [Date]?
    @State private var incomingSide = 1

    /// The days of the page before (-1), this one (0) or the next (1).
    private func pageDays(_ p: Int) -> [Date] {
        let cal = Calendar.current
        if strip {
            // Several days move one day at a time, as one strip: the day before, the days on
            // screen, the day after.
            switch p {
            case ..<0: return shown.first.map { f in (1...Self.stripReach).reversed().compactMap { cal.date(byAdding: .day, value: -$0, to: f) } } ?? []
            case 0: return shown
            default: return shown.last.map { l in (1...Self.stripReach).compactMap { cal.date(byAdding: .day, value: $0, to: l) } } ?? []
            }
        }
        if let incoming, p == incomingSide { return incoming }
        return shown.compactMap { cal.date(byAdding: .day, value: p * pageSize, to: $0) }
    }

    /// The three pages. One day at a time a page goes by its day, not by its place: when the turn is over the
    /// page that came is the one in the middle, and nothing of it is made again.
    private struct Page: Identifiable { let id: Int; let place: Int }
    private var pages: [Page] {
        let places = [-1, 0, 1]
        guard !multi else { return places.map { Page(id: $0, place: $0) } }
        return places.map { p in Page(id: pageDays(p).first.map { Int($0.timeIntervalSinceReferenceDate / 3600) } ?? p, place: p) }
    }

    /// Two or more days side by side.
    private var multi: Bool { pageSize > 1 }
    /// Several days that move one day at a time (a week moves a week at a time).
    private var strip: Bool { multi && !byWeek }
    /// How many days wait out of sight on each side of the strip: as far as a flick can run.
    static let stripReach = 4
    /// Days the chosen day has already moved during this drag of the strip.
    @State private var scrubbed = 0
    /// The column a page's first day stands in, counted from the first day on screen.
    private func baseIndex(_ p: Int) -> Int {
        if byWeek { return p * pageSize }
        return multi ? (p < 0 ? -Self.stripReach : (p > 0 ? pageSize : 0)) : 0
    }
    /// Where a page stands sideways: whole pages side by side for one day; for several days
    /// the strip only moves with the finger.
    private func pageX(_ p: Int, _ width: CGFloat) -> CGFloat { multi ? 0 : CGFloat(p) * width }
    /// How far a turn slides: a whole page for one day, one column for several.
    /// The width of one day's column in the strip.
    private var dayColumn: CGFloat { max((viewWidth - gutter - 8) / CGFloat(pageSize), 1) }
    private var slideWidth: CGFloat {
        if byWeek { return max(viewWidth - gutter - 8, 1) }
        return multi ? max((viewWidth - gutter - 8) / CGFloat(pageSize), 1) : max(viewWidth, 1)
    }

    /// The columns of several days, from the ones waiting at the left to those at the right, each by its day: once a turn
    /// is over every column is still the same one a place further, and only the day that came new is drawn. Until 2026-12-31
    /// they went by their places, and at the end of every turn all of them were made again: a stop of up to a tenth of a second.
    private struct Column: Identifiable { let id: Date; let index: Int }
    private var columns: [Column] {
        (-1...1).flatMap { p in pageDays(p).enumerated().map { Column(id: $1, index: $0 + baseIndex(p)) } }
    }

    @State private var settleGeneration = 0

    private func swiped(_ phase: SideSwipeGesture.Phase) {
        guard edit == nil, pick == nil else { return }
        switch phase {
        case .changed(let x):
            // A finger on a page that is still settling takes it over: the
            // page goes to where it was heading and the new drag starts there.
            if settling { finishSettling() }
            if strip {
                // The columns follow the finger as one strip; the chosen day (the first
                // column) moves on as soon as a column is more than half past, as in the
                // system calendar.
                if frozen == nil { frozen = shown; scrubbed = 0 }
                drag = x
                let cw = slideWidth
                let n = max(-Self.stripReach, min(Self.stripReach, Int((-x / cw).rounded())))
                if n != scrubbed {
                    Haptics.play(.selection)
                    turn(n - scrubbed)
                    scrubbed = n
                }
                return
            }
            drag = x
        case .ended(let x, let v) where strip:
            // Where the strip would coast to at this speed, caught on the nearest day.
            let cw = slideWidth
            let projected = x + v * 0.18
            let n = max(-Self.stripReach, min(Self.stripReach, Int((-projected / cw).rounded())))
            settleStrip(n, velocity: v)
        case .ended(let x, let v):
            let w = slideWidth
            // A quarter of the page (of the column, for several days), or any quick flick, turns it.
            var step = 0
            if x < -w * 0.25 || (v < -300 && x < -12) { step = 1 }
            else if x > w * 0.25 || (v > 300 && x > 12) { step = -1 }
            settle(step, velocity: v)
        case .cancelled:
            if strip { settleStrip(0, velocity: 0) } else { settle(0, velocity: 0) }
        }
    }

    /// The strip runs on to `n` days from where the drag began and the chosen day lands there.
    private func settleStrip(_ n: Int, velocity: CGFloat) {
        if frozen == nil { frozen = shown; scrubbed = 0 }
        let target = -CGFloat(n) * slideWidth
        let remaining = abs(target - drag)
        PageTiming.turn = PageTiming.rest(speed: velocity * (target < drag ? -1 : 1), over: remaining)
        settling = true
        settleGeneration += 1
        let generation = settleGeneration
        let rest = n - scrubbed
        scrubbed = n
        withAnimation(PageTiming.turn) {
            drag = target
            if rest != 0 { Haptics.play(.selection); turn(rest) }
        } completion: {
            guard generation == settleGeneration else { return }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                frozen = nil
                drag = 0
                settling = false
                scrubbed = 0
            }
        }
    }

    /// A day chosen by a tap rather than a swipe: the page slides to it, from the
    /// right when it is later, from the left when it is earlier.
    private func slide(from old: [Date], to new: [Date]) {
        guard let o = old.first, let n = new.first, !Calendar.current.isDate(o, inSameDayAs: n),
              viewWidth > 0, edit == nil, pick == nil else { return }
        let side = n > o ? 1 : -1
        if multi {
            // One day on: the strip slides one column (a week: one week); further than that, it just lands.
            let cal = Calendar.current
            guard let gap = cal.dateComponents([.day], from: cal.startOfDay(for: o), to: cal.startOfDay(for: n)).day,
                  abs(gap) == (byWeek ? pageSize : 1) else { return }
            finishSettling()
            frozen = old
            settling = true
            settleGeneration += 1
            let generation = settleGeneration
            PageTiming.turn = PageTiming.rest()
            withAnimation(PageTiming.turn) {
                drag = -CGFloat(side) * slideWidth
            } completion: {
                guard generation == settleGeneration else { return }
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { frozen = nil; drag = 0; settling = false }
            }
            return
        }
        finishSettling()
        frozen = old
        incoming = new
        incomingSide = side
        settling = true
        settleGeneration += 1
        let generation = settleGeneration
        PageTiming.turn = PageTiming.rest()
        withAnimation(PageTiming.turn) {
            drag = -CGFloat(side) * viewWidth
        } completion: {
            guard generation == settleGeneration else { return }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                frozen = nil
                incoming = nil
                drag = 0
                settling = false
            }
        }
    }

    /// Jumps to the end of a settling turn without waiting for its animation.
    private func finishSettling() {
        settleGeneration += 1
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            incoming = nil
            frozen = nil
            drag = 0
            settling = false
            scrubbed = 0
        }
    }

    /// The page goes the rest of the way at the speed the finger had, so a
    /// slow push settles slowly and a flick is over at once; the chosen day
    /// moves on with it.
    private func settle(_ step: Int, velocity: CGFloat) {
        let w = slideWidth
        let target = -CGFloat(step) * w
        let remaining = abs(target - drag)
        #if DEBUG
        FrameMonitor.watch("page", seconds: 0.9)
        #endif
        PageTiming.turn = PageTiming.rest(speed: velocity * (target < drag ? -1 : 1), over: remaining)
        settling = true
        settleGeneration += 1
        let generation = settleGeneration
        if step != 0 { frozen = shown }
        withAnimation(PageTiming.turn) {
            drag = target
            if step != 0 { Haptics.play(.selection); turn(byWeek ? step * pageSize : step) }
        } completion: {
            guard generation == settleGeneration else { return }
            // The next page is now where this one was: swap them without a seam.
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                frozen = nil
                drag = 0
                settling = false
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            titleRow
            // With all-day events the line is under them, not over them, as in the system calendar.
            Divider().opacity(multi && allDayHeight == 0 ? 1 : 0)
            ScrollView {
                GeometryReader { geo in
                    let cw = (geo.size.width - gutter - 8) / CGFloat(pageSize)
                    ZStack(alignment: .topLeading) {
                        if multi { several(columnWidth: cw, width: geo.size.width) } else {
                            ForEach(pages) { page($0.place, columnWidth: cw, width: geo.size.width) }.modifier(Slid(slide: slide))
                        }
                    }
                    .coordinateSpace(name: "hours")
                    .frame(width: geo.size.width, height: hour * 24, alignment: .topLeading)
                    .contentShape(Rectangle())
                    // A long press on an event picks it up; on an empty place, a new one.
                    .gesture(HoldGesture(duration: 0.45, wants: { !onHandle($0) }, track: { newBlock.follow($0) }, action: holdChanged))
                    // The handles of a picked event are dragged at once.
                    .gesture(HoldGesture(duration: 0, drift: .infinity, wants: onHandle, action: handleChanged))
                    // Two fingers: the hours grow or shrink around the fingers.
                    .gesture(SpreadGesture(action: pinched))
                }
                .frame(height: hour * 24)
            }
            .contentMargins(.bottom, clearance, for: .scrollContent)
            // Room to pull the first hours out from under the all-day events.
            .contentMargins(.top, allDayHeight, for: .scrollContent)
            .overlay { NewBlockView(block: newBlock) { newColor } }
            .overlay(alignment: .top) { allDayRow }
            .onChange(of: blockField, initial: true) { _, now in newBlock.field = now }
            .onChange(of: creating) { _, up in
                newBlock.sheetIsUp = up
                if !up { newBlock.hide() }
            }
            .onChange(of: newBlock.turns) { _, _ in
                if strip { settleStrip(newBlock.turnStep, velocity: 0) } else { settle(newBlock.turnStep, velocity: 0) }
            }
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY.rounded() } action: { bottomY = $0 }
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY.rounded() } action: { topY = $0 }
            .scrollPosition($position)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
                probe.offsetY = y
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-gmAutoCalendar") { Logger(subsystem: "gm", category: "hitch").notice("hours at \(y) strip \(allDayHeight)") }
                #endif
            }
            .onScrollGeometryChange(for: CGFloat.self) {
                ($0.containerSize.height - $0.contentInsets.top - $0.contentInsets.bottom).rounded()
            } action: { _, h in
                guard h > 0 else { return }
                let first = seenHeight == 0
                seenHeight = h
                // Before the first picture: the day used to slide in at midnight and jump to its hour on the way.
                if first { position.scrollTo(y: start()) }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { probe.viewHeight = $0.height; probe.width = $0.width }
            .onAppear { landed = days; scroll(animated: false) }
            .onChange(of: focus) { _, _ in scroll(animated: false) }
            .frame(maxHeight: .infinity)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewWidth = $0 }
        .onChange(of: days) { old, new in
            landed = new
            // A swipe moves the day itself while it settles; only a tap lands here idle.
            guard !quiet, !settling, frozen == nil else { return }
            slide(from: old, to: new)
        }
        .gesture(SideSwipeGesture(action: swiped))
        #if DEBUG
        // `-gmTurnDays`: the finger's part played by the app, day after day, to measure what a turn costs.
        .task { await turnForMeasuring() }
        #endif
    }

    #if DEBUG
    private func turnForMeasuring() async {
        guard ProcessInfo.processInfo.arguments.contains("-gmTurnDays") else { return }
        try? await Task.sleep(for: .seconds(6))
        for round in 0..<24 {
            let way: CGFloat = round % 12 < 6 ? -1 : 1, whole = slideWidth * way
            for i in 1...10 {
                swiped(.changed(whole * 0.07 * CGFloat(i)))
                try? await Task.sleep(for: .milliseconds(16))
            }
            swiped(.ended(whole * 0.7, way * 900))
            try? await Task.sleep(for: .milliseconds(450))
        }
    }
    #endif

    /// Several days: the hours stay where they are while the columns slide, the days before and after out of sight at the sides.
    private func several(columnWidth cw: CGFloat, width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            hours
            ZStack(alignment: .topLeading) {
                ForEach(columns) { c in
                    ZStack(alignment: .topLeading) {
                        events(of: c.id, onScreen: (0..<pageSize).contains(c.index), columnWidth: cw)
                        // A line on each day's left edge, as in the system calendar.
                        if strip { Rectangle().fill(.quaternary).frame(width: 1, height: hour * 24).offset(x: gutter) }
                        nowLine(day: c.id, first: c.index == 0, width: cw)
                    }
                    .offset(x: cw * CGFloat(c.index))
                    // With the mask open for the picked event's shadow the neighbours would show beside the columns.
                    .opacity(isOpen && !(0..<pageSize).contains(c.index) ? 0 : 1)
                }
                if let edit { editPreview(edit, columnWidth: cw) }
            }
            .frame(width: width, height: hour * 24, alignment: .topLeading)
            .modifier(Slid(slide: slide))
            .mask(alignment: .topLeading) { columnMask }
            menus(columnWidth: cw)
        }
        .frame(width: width, height: hour * 24, alignment: .topLeading)
    }

    private var hours: some View {
        HoursGrid(hour: hour, gutter: gutter, labels: labels)
            .equatable()
            .contentShape(Rectangle())
            .onTapGesture { selectedID = nil; pasteSpot = nil }
    }

    /// Columns going out at the left pass under the hour labels, not over them. At rest the picked event's shadow may reach
    /// past the columns.
    private var isOpen: Bool { selectedID != nil && !settling && drag == 0 }
    @ViewBuilder private var columnMask: some View {
        if isOpen { Rectangle().padding(-24) } else { sideMask }
    }

    private func events(of day: Date, onScreen: Bool, columnWidth cw: CGFloat) -> some View {
        let all = eventsOn(day)
        return Kept(key: LayerKey(day: day, events: all, hour: hour, width: cw, dark: scheme == .dark,
                                  selected: onScreen ? all.first { $0.id == selectedID }?.id : nil,
                                  moving: edit?.handle == .move ? all.first { $0.id == edit?.event.id }?.id : nil,
                                  cut: model.clip?.cut == true ? all.first { $0.id == model.clip?.event.id }?.id : nil)) {
            eventLayer(day, onScreen: onScreen, columnWidth: cw)
        }
        .equatable()
    }

    /// One day with its hours. The page before and the page after stand beside this one, out of sight.
    private func page(_ p: Int, columnWidth cw: CGFloat, width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            hours
            ZStack(alignment: .topLeading) {
                if let day = pageDays(p).first {
                    events(of: day, onScreen: p == 0, columnWidth: cw)
                    if p == 0, let edit { editPreview(edit, columnWidth: cw) }
                    nowLine(day: day, first: true, width: cw)
                }
            }
            .frame(width: width, height: hour * 24, alignment: .topLeading)
            .mask(alignment: .topLeading) { if p == 0 { columnMask } else { sideMask } }
            if p == 0 { menus(columnWidth: cw) }
        }
        .frame(width: width, height: hour * 24, alignment: .topLeading)
        .offset(x: pageX(p, width))
    }

    /// All that the events of a page are drawn from.
    private struct LayerKey: Equatable {
        let day: Date, events: [CalEvent], hour: CGFloat, width: CGFloat, dark: Bool
        let selected: String?, moving: String?, cut: String?
    }

    // MARK: Headers

    private var titleRow: some View {
        ZStack(alignment: .topLeading) {
            if multi {
                // Each day's name over its own column, moving with the columns.
                let cw = dayColumn
                ZStack(alignment: .topLeading) {
                    ForEach(columns) { c in
                        dayTitle(c.id, narrow: cw < 70)
                            .frame(width: cw, height: titleHeight)
                            .overlay(alignment: .leading) {
                                if strip { Rectangle().fill(.quaternary).frame(width: 1) }
                            }
                            .offset(x: gutter + cw * CGFloat(c.index))
                    }
                }
                .frame(width: viewWidth, height: titleHeight, alignment: .topLeading)
                .modifier(Slid(slide: slide))
                .mask(alignment: .topLeading) { sideMask }
            } else {
                ForEach(pages) { page in
                    titles(pageDays(page.place))
                        .frame(width: viewWidth, height: titleHeight)
                        .offset(x: CGFloat(page.place) * viewWidth)
                }
                .modifier(Slid(slide: slide))
            }
        }
        .frame(height: titleHeight, alignment: .topLeading)
        .clipped()
        // The week's number: at the edge beside one day's name, over the hours' names beside several.
        .overlay(alignment: multi ? .leading : .topLeading) {
            if weekNumbers {
                Text(WeekNumbers.short(of: firstDay))
                    .font(.subheadline).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .frame(width: multi ? gutter - 4 : nil, alignment: .trailing)
                    .padding(.leading, multi ? 0 : 16).padding(.top, multi ? 0 : 8.5)
                    .allowsHitTesting(false)
            }
        }
    }

    private var titleHeight: CGFloat { multi && dayColumn < 70 ? 44 : 36 }

    /// A day's name over its column: "Thu – 17. Dec", or in a narrow week column
    /// the short name over the number, today's number on a red disc.
    @ViewBuilder
    private func dayTitle(_ day: Date, narrow: Bool) -> some View {
        let today = Calendar.current.isDateInToday(day)
        if narrow {
            Button { pickDay?(day) } label: {
                VStack(spacing: 1) {
                    Text(day, format: .dateTime.weekday(.abbreviated)).font(.caption2.weight(.semibold))
                        .foregroundStyle(today ? Color.red : Color.secondary)
                    Text(day, format: .dateTime.day()).font(.subheadline.weight(.semibold))
                        .foregroundStyle(today ? Color.white : Color.primary)
                        .frame(width: 26, height: 26)
                        .background { if today { Circle().fill(.red) } }
                }
            }
            .buttonStyle(.plain)
        } else {
            Text("\(day.formatted(.dateTime.weekday(.abbreviated))) – \(day.formatted(.dateTime.day().month(.abbreviated)))")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(today ? Color.red : Color.primary)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
    }

    /// "Tuesday – 15. Dec 2026" for one day; "Thu – 17. Dec" over each column
    /// for several, as the system calendar writes them.
    private func titles(_ ds: [Date]) -> some View {
        HStack(spacing: 0) {
            if ds.count == 1, let d = ds.first {
                Text("\(d.formatted(.dateTime.weekday(.wide))) – \(d.formatted(.dateTime.day().month(.abbreviated).year()))")
                    .frame(maxWidth: .infinity)
            } else {
                Color.clear.frame(width: gutter, height: 1)
                ForEach(ds, id: \.self) { day in
                    Text("\(day.formatted(.dateTime.weekday(.abbreviated))) – \(day.formatted(.dateTime.day().month(.abbreviated)))")
                        .foregroundStyle(Calendar.current.isDateInToday(day) ? Color.red : Color.primary)
                        .frame(maxWidth: .infinity)
                }
                Color.clear.frame(width: 8, height: 1)
            }
        }
        .font(.subheadline.weight(.semibold))
        .padding(.vertical, 6)
    }

    /// The all-day events, lying over the hours, which keep their place whatever the day has: as in the system
    /// calendar every page brings its own, as tall as it needs. Until 2026-12-24 they stood above the hours and
    /// took their new height once the page had come to rest, and everything jumped.
    private var allDayRow: some View {
        ZStack(alignment: .topLeading) {
            if multi {
                let cw = dayColumn
                ZStack(alignment: .topLeading) {
                    ForEach(columns) { c in
                        Kept(key: allDayKey(c.id, width: cw)) { allDayColumn(c.id, narrow: cw < 70) }
                            .equatable()
                            .frame(width: cw, alignment: .top)
                            .offset(x: gutter + cw * CGFloat(c.index))
                    }
                }
                .frame(width: viewWidth, height: allDayHeight, alignment: .topLeading)
                .modifier(Slid(slide: slide))
                .mask(alignment: .topLeading) { sideMask }
                .background(.background)
                .overlay(alignment: .bottom) { Divider() }
                Text("весь день")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(width: gutter - 8, alignment: .trailing)
                    .padding(.top, 9)
                    .padding(.trailing, 8)
            } else {
                ForEach(pages) { page in
                    let p = page.place, ds = pageDays(p), height = allDayHeight(of: ds)
                    if height > 0, let day = ds.first {
                        Kept(key: allDayKey(day, width: viewWidth)) { allDayPage(ds) }
                            .equatable()
                            .frame(width: viewWidth, height: height, alignment: .top)
                            .background(.background)
                            .overlay(alignment: .bottom) { Divider() }
                            .offset(x: CGFloat(p) * viewWidth)
                    } else {
                        Divider().frame(width: viewWidth).offset(x: CGFloat(p) * viewWidth)
                    }
                }
                .modifier(Slid(slide: slide))
            }
        }
        // Several days side by side share one strip, which grows and shrinks as they move.
        .frame(width: viewWidth, height: multi ? allDayHeight : nil, alignment: .topLeading)
        .clipped()
    }

    private func allDayKey(_ day: Date, width: CGFloat) -> LayerKey {
        LayerKey(day: day, events: eventsOn(day).filter(\.allDay), hour: narrow ? narrowPill : allDayPill, width: width, dark: scheme == .dark, selected: nil, moving: nil, cut: nil)
    }

    /// The height of one all-day event (measured on the system calendar), and of one in a narrow column of a week.
    @ScaledMetric(relativeTo: .footnote) private var allDayPill: CGFloat = 23.5
    @ScaledMetric(relativeTo: .caption2) private var narrowPill: CGFloat = 20
    private var narrow: Bool { multi && dayColumn < 70 }

    /// What these days need for their all-day events: nothing when they have none.
    private func allDayHeight(of ds: [Date]) -> CGFloat {
        let most = ds.map { eventsOn($0).count(where: \.allDay) }.max() ?? 0
        // A single day has them two in a row.
        let rows = CGFloat(multi ? most : (most + 1) / 2)
        return rows == 0 ? 0 : rows * (narrow ? narrowPill : allDayPill) + (rows - 1) * 2 + Self.allDayPadding.top + Self.allDayPadding.bottom
    }

    private static let allDayPadding = EdgeInsets(top: 4.5, leading: 0, bottom: 4, trailing: 0)

    /// Between the heights of the two places the page is at now. In a straight line from one to the other, so
    /// that the settling, which only knows where it ends, keeps in step with the page.
    private var allDayHeight: CGFloat {
        // The same whichever way it goes: then the finger's movement is none of this view's business.
        let still = allDayHeight(of: shown), reach = strip ? Self.stripReach : 1
        if (1...reach).allSatisfy({ allDayHeight(of: standing($0)) == still && allDayHeight(of: standing(-$0)) == still }) { return still }
        let wide = strip ? dayColumn : slideWidth
        let at = -drag / wide, before = at.rounded(.down)
        let a = allDayHeight(of: standing(Int(before)))
        guard at != before else { return a }
        return a + (allDayHeight(of: standing(Int(before) + 1)) - a) * (at - before)
    }

    /// The days on screen once the page has gone `n` steps on: days in the strip, else whole pages.
    private func standing(_ n: Int) -> [Date] {
        guard strip, n != 0 else { return pageDays(n) }
        return shown.compactMap { Calendar.current.date(byAdding: .day, value: n, to: $0) }
    }

    /// Shows everything right of the hour labels: columns sliding out at the left pass under them.
    private var sideMask: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: gutter)
            Rectangle()
            // Right of the columns: the next page waits there, out of sight.
            Color.clear.frame(width: 8)
        }
    }

    /// One day's all-day events, for the strip of several days.
    private func allDayColumn(_ day: Date, narrow: Bool = false) -> some View {
        VStack(spacing: 2) {
            ForEach(eventsOn(day).filter(\.allDay)) { e in
                allDayEvent(e, narrow: narrow)
            }
        }
        .padding(.horizontal, 2)
        .padding(Self.allDayPadding)
    }

    private func allDayEvent(_ e: CalEvent, narrow: Bool = false) -> some View {
        Button { open(e) } label: {
            HStack(spacing: narrow ? 2 : 4) {
                if !narrow { EventSign(event: e).font(.system(size: 16)) }
                Text(e.title.isEmpty ? String(localized: "Без названия") : e.title)
                    .font(narrow ? .caption2.weight(.semibold) : .footnote.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(e.ink(dark: scheme == .dark))
            .padding(.leading, narrow ? 4 : 3).padding(.trailing, narrow ? 4 : 8)
            .frame(height: narrow ? narrowPill : allDayPill)
            .background(e.fill(dark: scheme == .dark).opacity(e.fillOpacity), in: Capsule())
            .overlay { EventReplyMarks(event: e, shape: Capsule()) }
            .strikethrough(e.looksStruck)
            .opacity(e.pageOpacity)
        }
        .buttonStyle(.plain)
        .grows(Grow.event(e))
    }

    /// A single day's, two in a row; the last of an odd number has the whole row.
    private func allDayPage(_ ds: [Date]) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Text("весь день")
                .font(.caption).foregroundStyle(.secondary)
                .frame(width: gutter - 8, height: allDayPill, alignment: .trailing)
                .padding(.trailing, 8)
            ForEach(ds, id: \.self) { day in
                let all = eventsOn(day).filter(\.allDay)
                VStack(spacing: 2) {
                    ForEach(Array(stride(from: 0, to: all.count, by: 2)), id: \.self) { first in
                        HStack(spacing: 1.5) {
                            ForEach(all[first..<min(first + 2, all.count)]) { allDayEvent($0).frame(maxWidth: .infinity) }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 2)
            }
            Color.clear.frame(width: 8, height: 1)
        }
        .padding(Self.allDayPadding)
    }

    // MARK: Hours

    /// The hour lines and their labels. Equatable: it is drawn again only when
    /// the height of an hour changes, not on every scroll or drag.
    private struct HoursGrid: View, Equatable {
        let hour: CGFloat
        let gutter: CGFloat
        let labels: [String]

        var body: some View {
            VStack(spacing: 0) {
                ForEach(0..<24, id: \.self) { h in
                    ZStack(alignment: .topLeading) {
                        Rectangle().fill(.quaternary).frame(height: 1).padding(.leading, gutter)
                        // Small hours: a label every second or third hour, so they never run together.
                        if h > 0 && h % (hour < 20 ? 3 : (hour < 30 ? 2 : 1)) == 0 {
                            Text(labels[h])
                                .font(.caption).foregroundStyle(.secondary)
                                .frame(width: gutter - 10, alignment: .trailing)
                                .offset(y: -8)
                        }
                    }
                    .frame(height: hour, alignment: .topLeading)
                }
            }
        }
    }

    private enum HourLabels {
        static func make() -> [String] {
            let cal = Calendar.current
            let base = cal.startOfDay(for: .now)
            return (0..<24).map { h in
                (cal.date(bySettingHour: h, minute: 0, second: 0, of: base) ?? base).formatted(.dateTime.hour().minute())
            }
        }
    }

    // MARK: Events

    private struct Placed: Identifiable {
        let event: CalEvent
        let at: HourPlace
        var y: CGFloat { at.y }
        var height: CGFloat { at.height }
        var id: String { event.id }
    }

    /// Where each timed event goes (`HourPlace`).
    private func placed(_ day: Date) -> [Placed] {
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: day)
        let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart
        let items = eventsOn(day).filter { !$0.allDay }.map { e -> (event: CalEvent, from: Date, to: Date) in
            let s = max(e.start, dayStart)
            return (e, s, max(min(e.end, dayEnd), s.addingTimeInterval(20 * 60)))
        }.sorted { $0.from != $1.from ? $0.from < $1.from : $0.to > $1.to }
        let places = HourPlace.places(items.map { ($0.from, $0.to) }, since: dayStart, hour: hour, lowest: min(24, max(hour * 0.75, 12)))
        return zip(items, places).map { Placed(event: $0.event, at: $1) }
    }

    /// Every block with the day column it is in.
    private func allPlaced() -> [(index: Int, block: Placed)] {
        shown.enumerated().flatMap { index, day in placed(day).map { (index, $0) } }
    }

    private func frame(_ p: Placed, index: Int, columnWidth cw: CGFloat) -> CGRect {
        let (x, w) = p.at.span(in: cw)
        return CGRect(x: gutter + cw * CGFloat(index) + x, y: p.y + 1, width: w - 3, height: p.height - 2)
    }

    /// What an event block looks like; `solid` is the picked-up state.
    /// `clear`: how much of its top no other event lies over.
    private func face(_ event: CalEvent, height: CGFloat, width: CGFloat, solid: Bool, clear: CGFloat = .infinity) -> some View {
        // As in the system calendar: title and time in the colour of the calendar
        // on a tint of it; white on the colour itself when the event is picked up.
        let ink: Color = solid ? .white : event.ink(dark: scheme == .dark)
        let compact = width < 60
        // A reminder's box and title stand in the middle of its block; an event's words at its top.
        return HStack(alignment: event.isReminder ? .center : .top, spacing: compact ? 3 : 6) {
            if event.isReminder {
                // As in Apple's Calendar: the reminder's round box in its list's colour; a tap on it ticks it off.
                Image(systemName: event.glyph)
                    .font(compact || height < 20 ? .caption2.weight(.semibold) : .subheadline.weight(.semibold))
                    .foregroundStyle(solid ? .white : event.color)
            } else {
                Capsule().fill(solid ? .white : event.stick(dark: scheme == .dark)).frame(width: compact ? 2 : 3)
            }
            Group {
                if compact || height <= 38 {
                    title(event, room: width - (compact ? 11 : 21), small: compact || height < 20).font(compact || height < 20 ? .caption2.weight(.semibold) : .subheadline.weight(.semibold))
                        // Under 36 points a word would stand letter under letter: one line there.
                        .lineLimit(compact && width >= 36 ? max(Int(min(clear, height) / 13), 1) : 1)
                } else {
                    // As in the system calendar: the whole title, the place (else the notes) under it, and the time
                    // where all of it has room. The title goes before the time: what does not fit whole is left out,
                    // and nothing sticks out of the block.
                    let about = about(event), marks = width >= 90
                    // Inside of it: less the bar, the space after it and the margins.
                    let line = Self.timeWidth(event, marks: marks) <= width - 21
                    ViewThatFits(in: .vertical) {
                        words(event, room: width - 21, about: about, time: line ? .line : .two, solid: solid, marks: marks, whole: true)
                        if about != nil { words(event, room: width - 21, about: about, time: .none, solid: solid, marks: marks, whole: true) }
                        words(event, room: width - 21, about: nil, time: line ? .line : .start, solid: solid, marks: marks, whole: true)
                        words(event, room: width - 21, about: nil, time: .none, solid: solid, marks: marks, whole: true)
                        words(event, room: width - 21, about: nil, time: .none, solid: solid, marks: marks, whole: false)
                    }
                    .frame(maxHeight: min(clear, height) - 3, alignment: .top)
                    .padding(.bottom, -3)
                }
            }
            .foregroundStyle(ink)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, compact ? 3 : 6).padding(.vertical, event.isReminder ? 0 : height < 20 ? 1 : 4)
        .frame(width: width, height: height, alignment: event.isReminder ? .leading : .topLeading)
        .background(solid ? AnyShapeStyle(event.color)
                    // An invitation not answered yet is only outlined, as in the system calendar.
                    : AnyShapeStyle(event.fill(dark: scheme == .dark).opacity(event.awaitsReply ? 0.35 : 1)),
                    in: RoundedRectangle(cornerRadius: compact ? 5 : 8))
        .overlay { EventReplyMarks(event: event, shape: RoundedRectangle(cornerRadius: compact ? 5 : 8), picked: solid) }
        .opacity(solid ? event.replyOpacity : event.pageOpacity)
    }

    private func title(_ event: CalEvent, room: CGFloat, small: Bool = false) -> some View {
        let font = UIFont.preferredFont(forTextStyle: small ? .caption2 : .subheadline)
        let name = event.title.isEmpty ? String(localized: "Без названия") : event.title
        return Text(SoftHyphens.put(into: name, room: room, font: .systemFont(ofSize: font.pointSize, weight: .semibold))).strikethrough(event.looksStruck).accessibilityLabel(name)
    }

    /// What the block says under the title: the address, else the notes without their links.
    private func about(_ event: CalEvent) -> (symbol: String, text: String)? {
        func line(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let place = line(event.location)
        if !place.isEmpty { return ("location.circle", place) }
        let notes = event.notes.prefix(1000).split(whereSeparator: \.isNewline).filter { !$0.contains("://") }.joined(separator: " ")
        let said = line(String(notes.prefix(200)))
        return said.isEmpty ? nil : ("text.alignleft", said)
    }

    private enum TimeWords { case none, line, two, start }

    /// How wide "10:00–11:00" is, with its clock.
    private static func timeWidth(_ event: CalEvent, marks: Bool) -> CGFloat {
        let text = event.start.formatted(.dateTime.hour().minute()) + "–" + event.end.formatted(.dateTime.hour().minute())
        let font = UIFont.preferredFont(forTextStyle: .caption1)
        return ((text as NSString).size(withAttributes: [.font: font]).width + (marks ? font.pointSize + 4 : 0)).rounded(.up)
    }

    /// `marks`: with the small symbols; a narrow block keeps the room for the words.
    /// `whole`: every line in full, to see whether it fits; otherwise the last words give way.
    private func words(_ event: CalEvent, room: CGFloat, about: (symbol: String, text: String)?, time: TimeWords, solid: Bool, marks: Bool, whole: Bool) -> some View {
        let from = event.start.formatted(.dateTime.hour().minute()), to = event.end.formatted(.dateTime.hour().minute())
        return VStack(alignment: .leading, spacing: 0) {
            title(event, room: room).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: whole).layoutPriority(1)
            Group {
                if let about {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        if marks { Image(systemName: about.symbol).imageScale(.small) }
                        Text(about.text).fixedSize(horizontal: false, vertical: whole)
                    }
                }
                if time != .none {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        if marks { ClockSign() }
                        Group {
                            switch time {
                            // Too narrow for one line: under each other. No room for that either: when it begins.
                            case .two: VStack(alignment: .leading, spacing: 0) { Text("\(from)–"); Text(to) }
                            case .start: Text(from)
                            default: Text("\(from)–\(to)")
                            }
                        }
                        .lineLimit(1)
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(solid ? .white : event.detail(dark: scheme == .dark))
        }
    }

    private func eventLayer(_ day: Date, onScreen: Bool, columnWidth cw: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(placed(day)) { p in
                let f = frame(p, index: 0, columnWidth: cw)
                let selected = onScreen && selectedID == p.event.id
                let ghost = edit.map { $0.event.id == p.event.id && $0.handle == .move } ?? false
                face(p.event, height: f.height, width: f.width, solid: selected, clear: p.at.clear)
                    // Lifted off the page while picked, as in the system calendar; pale while cut.
                    .shadow(color: .black.opacity(selected ? 0.22 : 0), radius: 10, y: 6)
                    .opacity(ghost || (model.clip?.cut == true && model.clip?.event.id == p.event.id) ? 0.3 : 1)
                    .onTapGesture(coordinateSpace: .local) { at in
                        if selectedID != nil { selectedID = nil }
                        // A reminder's round box ticks it off; the rest of the block opens it.
                        else if p.event.isReminder && at.x < 30 { p.event.toggleReminder() }
                        else { open(p.event) }
                    }
                    .grows(Grow.event(p.event), corner: 7)
                    .overlay { if selected { handleDots(p.event, width: f.width, height: f.height) } }
                    .offset(x: f.minX, y: f.minY)
                    .accessibilityAddTraits(.isButton)
            }
        }
    }

    // MARK: Pick up, create, move, stretch

    private func minutes(_ dy: CGFloat) -> TimeInterval {
        (Double(dy / hour) * 60 / step).rounded() * step * 60
    }

    private func shifted(_ e: CalEvent, _ handle: Handle, by dy: CGFloat) -> (Date, Date) {
        let dt = minutes(dy)
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: e.start)
        let dayEnd = dayStart.addingTimeInterval(24 * 3600)
        let quarter = step * 60
        switch handle {
        case .move:
            let length = e.end.timeIntervalSince(e.start)
            let s = min(max(e.start.addingTimeInterval(dt), dayStart), dayEnd.addingTimeInterval(-length))
            return (s, s.addingTimeInterval(length))
        case .top:
            return (min(max(e.start.addingTimeInterval(dt), dayStart), e.end.addingTimeInterval(-quarter)), e.end)
        case .bottom:
            return (e.start, max(min(e.end.addingTimeInterval(dt), dayEnd), e.start.addingTimeInterval(quarter)))
        }
    }

    /// The two round handles of the picked event: top right and bottom left.
    private func handleCenters(columnWidth cw: CGFloat) -> (top: CGPoint, bottom: CGPoint)? {
        guard let id = selectedID, let hit = allPlaced().first(where: { $0.block.event.id == id }),
              hit.block.event.editable, !hit.block.event.isReminder else { return nil }
        let f = frame(hit.block, index: hit.index, columnWidth: cw)
        return (CGPoint(x: f.maxX - 8, y: f.minY), CGPoint(x: f.minX + 8, y: f.maxY))
    }

    private func onHandle(_ p: CGPoint) -> Bool {
        guard edit == nil, let c = handleCenters(columnWidth: columnWidth) else { return false }
        return hypot(p.x - c.top.x, p.y - c.top.y) < 24 || hypot(p.x - c.bottom.x, p.y - c.bottom.y) < 24
    }

    private func handleDots(_ e: CalEvent, width: CGFloat, height: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            // A reminder is a moment: moved, not stretched.
            if e.editable, !e.isReminder {
                dot(e).position(x: width - 8, y: 0)
                dot(e).position(x: 8, y: height)
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    private func dot(_ e: CalEvent) -> some View {
        Circle().fill(.white).overlay(Circle().strokeBorder(e.color, lineWidth: 2)).frame(width: 12, height: 12)
    }

    /// The long press: began → pick up the event under the finger, or make a
    /// new one on an empty place; changed → drag; ended → keep.
    private func holdChanged(_ state: UIGestureRecognizer.State, _ spot: CGPoint) {
        switch state {
        case .began:
            holds += 1
            let cw = columnWidth
            if let hit = allPlaced().last(where: { frame($0.block, index: $0.index, columnWidth: cw).contains(spot) }) {
                pasteSpot = nil
                selectedID = hit.block.event.id
                Haptics.play(.selection)
                if hit.block.event.editable { pick = Pick(event: hit.block.event, handle: .move, from: spot) }
                return
            }
            // An empty place: a new event there, centred on the finger.
            selectedID = nil
            Haptics.play(.selection)
            if model.clip == nil { newBlock.begin(minutes: Double(Prefs.newEventMinutes)); return }
            // With an event cut or copied: paste it here, or make a new one.
            let column = min(max(Int((spot.x - gutter) / cw), 0), shown.count - 1)
            let day = Calendar.current.startOfDay(for: shown[column])
            let snapped = ((Double(spot.y / hour) * 60 - 30) / step).rounded() * step
            let start = day.addingTimeInterval(min(max(snapped, 0), 23 * 60) * 60)
            pasteSpot = (start, spot)
        case .changed:
            guard let pick else { return }
            drag(pick, to: spot)
        case .ended where newBlock.held:
            putNewBlock()
        case .ended, .cancelled, .failed:
            if newBlock.held { newBlock.hide() } else { commit() }
        default: break
        }
    }

    /// The finger let the new event go: it settles, and its sheet comes up.
    private func putNewBlock() {
        let (column, minutes) = newBlock.drop()
        Haptics.play(.selection)
        // A page may still be turning: `days` is where it is going.
        let day = days.indices.contains(column) ? days[column] : firstDay
        let hour = Calendar.current.startOfDay(for: day)
        // By the clock, not by the seconds: a day may have 23 or 25 hours.
        let start = Calendar.current.date(bySettingHour: Int(minutes) / 60, minute: Int(minutes) % 60, second: 0, of: hour) ?? hour.addingTimeInterval(minutes * 60)
        Task {
            try? await Task.sleep(for: .milliseconds(200))
            create(start)
            try? await Task.sleep(for: .seconds(1))
            // Something else was in the way of the sheet.
            if !newBlock.sheetIsUp, !newBlock.held { newBlock.hide() }
        }
    }

    private var newColor: Color {
        let id = model.defaultCalendarID
        return model.newEventCalendars.first { $0.id == id }?.color ?? .blue
    }

    /// What the new event needs to know of the hours.
    private var blockField: NewBlock.Field {
        .init(top: allDayHeight, bottom: barTop.isFinite && barTop > topY ? barTop - topY : probe.viewHeight,
              hour: hour, gutter: gutter, column: dayColumn, columns: pageSize)
    }

    private func handleChanged(_ state: UIGestureRecognizer.State, _ spot: CGPoint) {
        switch state {
        case .began:
            guard let c = handleCenters(columnWidth: columnWidth), let id = selectedID,
                  let hit = allPlaced().first(where: { $0.block.event.id == id }) else { return }
            let top = hypot(spot.x - c.top.x, spot.y - c.top.y) < hypot(spot.x - c.bottom.x, spot.y - c.bottom.y)
            pick = Pick(event: hit.block.event, handle: top ? .top : .bottom, from: spot)
        case .changed:
            guard let pick else { return }
            drag(pick, to: spot)
        case .ended, .cancelled, .failed:
            commit()
        default: break
        }
    }

    private func drag(_ pick: Pick, to spot: CGPoint) {
        let dy = spot.y - pick.from.y
        guard abs(dy) >= 2 || edit != nil else { return }
        let (s, f) = shifted(pick.event, pick.handle, by: dy)
        edit = Edit(event: pick.event, handle: pick.handle, start: s, end: f)
    }

    private func commit() {
        pick = nil
        guard let e = edit else { return }
        edit = nil
        guard e.start != e.event.start || e.end != e.event.end else { return }
        if model.reschedule(e.event, start: e.start, end: e.end) {
            selectedID = e.event.moved(start: e.start, end: e.end).id
            Haptics.play(.success)
        } else {
            Haptics.play(.failure)
        }
    }

    /// The event as it is being dragged, solid, with its new time in the margin.
    private func editPreview(_ e: Edit, columnWidth cw: CGFloat) -> some View {
        let cal = Calendar.current
        let column = shown.firstIndex { cal.isDate($0, inSameDayAs: e.event.start) } ?? 0
        let day = cal.startOfDay(for: e.event.start)
        let y = e.start.timeIntervalSince(day) / 3600 * hour
        let h = max(e.end.timeIntervalSince(e.start) / 3600 * hour, min(24, max(hour * 0.75, 12)))
        let moved = e.event.moved(start: e.start, end: e.end)
        return ZStack(alignment: .topLeading) {
            face(moved, height: h - 2, width: cw - 3, solid: true)
                .offset(x: gutter + cw * CGFloat(column), y: y + 1)
            Text(e.start, format: .dateTime.hour().minute())
                .font(.caption.weight(.bold)).foregroundStyle(.white)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(e.event.color, in: Capsule())
                .offset(x: 2, y: y - 9)
        }
        .allowsHitTesting(false)
    }

    // MARK: Pinch

    private func pinched(_ state: UIGestureRecognizer.State, _ scale: CGFloat, _ spot: CGPoint) {
        switch state {
        case .began:
            probe.pinchBase = hour
            probe.pinchFired = false
            probe.pinchFocusY = spot.y - probe.offsetY
            probe.pinchFocusHours = spot.y / hour
        case .changed:
            guard let base = probe.pinchBase, !probe.pinchFired else { return }
            let wanted = base * scale
            // Past the smallest hours the view widens (day → week → month); past the
            // largest it narrows again. Once per pinch.
            if wanted < lowest * 0.72, let zoomOut {
                probe.pinchFired = true
                Haptics.play(.selection)
                zoomOut()
                return
            }
            if wanted > highest * 1.2, let zoomIn {
                probe.pinchFired = true
                Haptics.play(.selection)
                zoomIn()
                return
            }
            let next = min(max(wanted, lowest), highest)
            setHour(next)
            position.scrollTo(y: max(0, probe.pinchFocusHours * next - probe.pinchFocusY))
        default:
            probe.pinchBase = nil
        }
    }

    // MARK: Menu of the selected event

    /// The picked event with its frame on the hours, for the menu to point at.
    private func selectedPlacement(columnWidth cw: CGFloat) -> (event: CalEvent, frame: CGRect)? {
        guard let id = selectedID, let hit = allPlaced().first(where: { $0.block.event.id == id }) else { return nil }
        return (hit.block.event, frame(hit.block, index: hit.index, columnWidth: cw))
    }

    /// The menus stand beside the columns' mask, not inside it: a menu over the left column reaches
    /// over the hour labels.
    @ViewBuilder
    private func menus(columnWidth cw: CGFloat) -> some View {
        if edit == nil, pick == nil, !settling, let picked = selectedPlacement(columnWidth: cw) {
            EditMenuPresenter(key: "\(holds) \(picked.event.id)") { eventMenu(picked.event) }
                .frame(width: picked.frame.width, height: picked.frame.height)
                // At the event itself: asked of the whole view, the question pointed at its top edge (2026-12-30).
                .confirmationDialog("Повторяющееся событие", isPresented: Binding(
                    get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }), titleVisibility: .visible) {
                    Button("Только это событие", role: .destructive) { remove(futures: false) }
                    Button("Это и все будущие", role: .destructive) { remove(futures: true) }
                    Button("Отмена", role: .cancel) {}
                }
                .offset(x: picked.frame.minX, y: picked.frame.minY)
        }
        if let spot = pasteSpot {
            EditMenuPresenter(key: "\(holds) \(spot.start.timeIntervalSince1970)") { pasteMenu(spot.start) }
                .frame(width: 2, height: 2)
                .offset(x: spot.at.x, y: spot.at.y)
        }
    }

    private func action(_ title: String.LocalizationValue, _ symbol: String? = nil, destructive: Bool = false,
                        on: Bool = false, _ run: @escaping () -> Void) -> UIAction {
        UIAction(title: String(localized: title), image: symbol.flatMap { UIImage(systemName: $0) },
                 attributes: destructive ? .destructive : [], state: on ? .on : .off) { _ in run() }
    }

    /// What Apple's Calendar offers on a picked event, in its order.
    private func eventMenu(_ e: CalEvent) -> UIMenu {
        if let r = RemindersStore.shared.reminder(forEventID: e.eventID) { return reminderMenu(r) }
        var first: [UIMenuElement] = []
        if e.editable { first.append(action("Вырезать", "scissors") { take(e, cut: true) }) }
        // Only what can be pasted: into a calendar that takes changes.
        if e.remote.map({ !$0.readOnly }) ?? e.editable { first.append(action("Скопировать", "document.on.document") { take(e, cut: false) }) }
        var middle: [UIMenuElement] = []
        if e.editable {
            middle.append(action("Удалить", destructive: true) {
                if model.isRecurring(e) { confirmDelete = e }
                else { selectedID = nil; Haptics.play(model.delete(e, futures: false) ? .weighty : .failure) }
            })
            middle.append(action("Дублировать") { selectedID = nil; Haptics.play(model.duplicate(e) ? .success : .failure) })
        }
        if let link = MailEvents.meetingLink(in: [e.remote?.url ?? "", e.location, e.notes].joined(separator: "\n")),
           let url = URL(string: link) {
            middle.append(action("Подключиться") { selectedID = nil; openURL(url) })
        }
        if !e.location.isEmpty, MailEvents.meetingLink(in: e.location) == nil {
            middle.append(action("Открыть в Картах") { selectedID = nil; Task { await PlaceMaps.open(e.location) } })
        }
        var answers: [UIMenuElement] = []
        if e.reply != .none, !e.cancelled, let r = e.remote, !r.readOnly {
            answers = [
                action("Принять", "checkmark.circle", on: e.reply == .accepted) { answer(e, .accepted) },
                action("Возможно", "questionmark.circle", on: e.reply == .tentative) { answer(e, .tentative) },
                action("Отклонить", "xmark.circle", on: e.reply == .declined) { answer(e, .declined) },
            ]
        }
        if first.isEmpty, middle.isEmpty, answers.isEmpty { middle = [action("Открыть") { selectedID = nil; open(e) }] }
        return UIMenu(children: [
            UIMenu(options: .displayInline, preferredElementSize: .medium, children: first),
            UIMenu(options: .displayInline, children: middle),
            UIMenu(options: .displayInline, children: answers),
        ].filter { !$0.children.isEmpty })
    }

    /// The same menu on a picked reminder: what its row in the lists offers. A tap on the reminder opens it.
    private func reminderMenu(_ r: Reminder) -> UIMenu {
        let store = RemindersStore.shared, urgent = ReminderExtras.shared.isUrgent(r.id)
        let writable = store.list(r.listKey)?.writable ?? true
        var first: [UIMenuElement] = [], middle: [UIMenuElement] = []
        if writable {
            first.append(action(r.completed ? "Не выполнено" : "Выполнено", r.completed ? "circle" : "checkmark.circle") {
                selectedID = nil; Haptics.play(.tap); store.toggle(r)
            })
            if !r.completed { first.append(action("Отложить", "timer") { selectedID = nil; SnoozeDesk.shared.open = SnoozeTarget(r) }) }
            middle.append(action("Удалить", destructive: true) { selectedID = nil; Haptics.play(.weighty); store.delete(r) })
            middle.append(action("Дублировать") {
                selectedID = nil
                Task { if let problem = await store.duplicate(r) { model.notice = problem } else { Haptics.play(.success) } }
            })
        }
        // The alarm at the due time: this device's own mark, also in a list that takes no changes.
        if r.hasTime, !r.completed { middle.append(action(urgent ? "Не срочно" : "Срочно") { selectedID = nil; Haptics.play(.tap); store.setUrgent(r, !urgent) }) }
        if writable { middle.append(action(r.flagged ? "Снять флажок" : "Флажок") { selectedID = nil; Haptics.play(.tap); store.toggleFlag(r) }) }
        middle.append(action("Показать в Напоминаниях") { selectedID = nil; store.pendingOpen = r.id })
        return UIMenu(children: [
            UIMenu(options: .displayInline, preferredElementSize: .medium, children: first),
            UIMenu(options: .displayInline, children: middle),
        ].filter { !$0.children.isEmpty })
    }

    private func pasteMenu(_ start: Date) -> UIMenu {
        UIMenu(children: [
            action("Вставить") { pasteSpot = nil; Haptics.play(model.paste(at: start) ? .success : .failure) },
            action("Новое событие") { pasteSpot = nil; create(start) },
        ])
    }

    private func take(_ e: CalEvent, cut: Bool) {
        selectedID = nil
        model.clip = CalendarStore.Clip(event: e, cut: cut)
        Haptics.play(.selection)
    }

    private func answer(_ e: CalEvent, _ r: CalEvent.Reply) {
        selectedID = nil
        guard e.reply != r else { return }
        Task { if let problem = await model.respond(e, r).problem { model.notice = problem } }
    }

    private func remove(futures: Bool) {
        guard let e = confirmDelete else { return }
        confirmDelete = nil
        selectedID = nil
        Haptics.play(model.delete(e, futures: futures) ? .weighty : .failure)
    }

    // MARK: Now

    @ViewBuilder
    private func nowLine(day: Date, first: Bool, width: CGFloat) -> some View {
        if Calendar.current.isDateInToday(day) {
            TimelineView(.everyMinute) { context in
                let cal = Calendar.current
                let minutes = Double(cal.component(.hour, from: context.date) * 60 + cal.component(.minute, from: context.date))
                ZStack(alignment: .topLeading) {
                    Rectangle().fill(.red).frame(width: width + (first ? 4 : 0), height: 1.5)
                        .offset(x: gutter - (first ? 4 : 0))
                    if first {
                        Text(context.date, format: .dateTime.hour().minute())
                            .font(.caption.weight(.bold)).foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.red, in: Capsule())
                            .offset(x: 4, y: -10)
                    }
                }
                .offset(y: minutes / 60 * hour)
            }
            .allowsHitTesting(false)
        }
    }

    // MARK: Scrolling

    /// Today opens with now in the middle; another day at its first event, or
    /// at eight in the morning.
    private func scroll(animated: Bool) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(animated ? 0 : 80))
            let y = start()
            if animated {
                withAnimation(Motion.smooth) { position.scrollTo(y: y) }
            } else {
                position.scrollTo(y: y)
            }
        }
    }

    private func start() -> CGFloat {
        let cal = Calendar.current
        if shown.contains(where: cal.isDateInToday) {
            let now = CGFloat(Date.now.timeIntervalSince(cal.startOfDay(for: .now)) / 3600) * hour
            return min(max(now - seen / 2, 0), max(hour * 24 - seen, 0))
        }
        guard let first = shown.flatMap({ eventsOn($0).filter { !$0.allDay }.map(\.start) }).min() else { return 8 * hour }
        return CGFloat(max(0, cal.component(.hour, from: max(first, cal.startOfDay(for: firstDay))) - 1)) * hour
    }
}

extension View {
    /// A sideways swipe turns the page: -1 back, 1 forward.
    func pageSwipe(_ turn: @escaping (Int) -> Void) -> some View {
        gesture(SideSwipeGesture { phase in
            // A list has no neighbouring page to pull in: one turn at the end.
            guard case .ended(let x, let v) = phase, abs(x) > 60 || abs(v) > 500 else { return }
            turn(x < 0 ? 1 : -1)
        })
    }
}

/// A part of a page that is made again only when what it is drawn from changes: the page around it is worked
/// out anew at both ends of every turn.
/// How far the pages are pulled sideways. In an object of its own: it changes in every frame, and only what moves asks for it.
@MainActor @Observable
private final class Slide { var x: CGFloat = 0 }

private struct Slid: ViewModifier {
    let slide: Slide
    func body(content: Content) -> some View { content.modifier(Shift(x: slide.x)) }

    /// Moves the drawing as a whole. With `.offset` every word and block in it was given its new place in every frame.
    private struct Shift: GeometryEffect {
        var x: CGFloat
        var animatableData: CGFloat { get { x } set { x = newValue } }
        func effectValue(size: CGSize) -> ProjectionTransform { ProjectionTransform(CGAffineTransform(translationX: x, y: 0)) }
    }
}

private struct Kept<Key: Equatable, Content: View>: View, Equatable {
    let key: Key
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
    nonisolated static func == (a: Self, b: Self) -> Bool { a.key == b.key }
}
#endif
