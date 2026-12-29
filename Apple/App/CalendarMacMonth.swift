#if os(macOS)
import SwiftUI

/// What the calendar window and its sidebar share: the day chosen and the month shown.
@Observable
final class MacCalState {
    static let shared = MacCalState()
    var selected = CalendarPlace.last.day
    var shownMonth = CalendarPlace.last.month
    /// The event picked with a click; drawn filled with its colour.
    var picked: String?
    /// Which spot of which event has its popover open (`key`).
    var popover: String? {
        willSet { if newValue != popover { MainActor.assumeIsolated { MacKeys.shared.rest() } } }
        didSet { if popover == nil, oldValue != nil { MainActor.assumeIsolated { MacKeys.shared.leaveSearch() } } }
    }
    /// The event last picked with a click and where it was drawn: Space opens it, as a double click does.
    var pickedEvent: CalEvent?
    /// Asked about before it is deleted by a key.
    var deleting: CalEvent?
    var pickedPlace = ""

    /// Space: the picked event's popover opens, or closes when it is open.
    @MainActor func togglePickedPopover() {
        if popover != nil { popover = nil } else if let e = pickedEvent { open(e, in: pickedPlace) }
    }
    /// What was typed into a popover could not be saved.
    var problem: String?
    /// An event opened as a sheet: from a link or another section.
    var sheetEvent: CalEvent?

    static func key(_ e: CalEvent, _ place: String) -> String { "\(place)|\(e.id)" }

    /// An event carried to another day of the month by the pointer.
    struct Lift { var event: CalEvent; var at: CGPoint; var target: Date }
    var lift: Lift?
    #if DEBUG
    /// Where the events of the month are drawn, for the test that carries one.
    @ObservationIgnored var spots: [String: CGRect] = [:]
    #endif

    /// A reminder whose details are being changed.
    var editing: Reminder?

    /// A double click, or Space: the event's popover beside it, a reminder's too.
    @MainActor func open(_ e: CalEvent, in place: String) {
        (picked, pickedEvent, pickedPlace) = (e.id, e, place)
        let key = Self.key(e, place)
        // The click that closes it may be the first of a double click on the same event: it opens again.
        guard popover == key else { popover = key; return }
        popover = nil
        Task { try? await Task.sleep(for: .milliseconds(120)); if popover == nil { popover = key } }
    }

    /// Goes to the month of a day and chooses it.
    func go(to day: Date) {
        selected = Calendar.current.startOfDay(for: day)
        shownMonth = MonthIndex.shared.index(of: day)
    }
}

/// The month the way the system calendar draws it on the Mac: one month filling the
/// window, a week to a row, the number at the top right of each day, the weekend a shade
/// darker, a timed event as a short stick of its calendar's colour with the title,
/// "N more" where the day is full, and events of several days as one band across the week.
struct MacMonthGrid: View {
    let model: CalendarStore
    let month: Int
    @Binding var selected: Date
    let create: (Date) -> Void

    private let index = MonthIndex.shared
    private let headerHeight: CGFloat = 34
    @AppStorage(WeekNumbers.key) private var weekNumbers = false

    var body: some View {
        let cal = Calendar.current
        let start = index.starts[month]
        let lead = index.leading[month]
        let total = lead + index.dayCount[month]
        let rows = (total + 6) / 7
        let first = cal.date(byAdding: .day, value: -lead, to: start) ?? start
        let symbols = cal.shortStandaloneWeekdaySymbols
        let names = (0..<7).map { symbols[(cal.firstWeekday - 1 + $0) % 7] }
        let today = cal.startOfDay(for: .now)

        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(0..<7, id: \.self) { i in
                    Text(names[i]).font(.title3)
                        .foregroundStyle(Color.primary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.trailing, 12)
                }
            }
            .frame(height: headerHeight)
            GeometryReader { geo in
                let rowH = geo.size.height / CGFloat(rows)
                VStack(spacing: 0) {
                    ForEach(0..<rows, id: \.self) { r in
                        let week = (0..<7).map { Optional(cal.date(byAdding: .day, value: r * 7 + $0, to: first) ?? first) }
                        let spans = WeekSpans(days: week, events: model.days)
                        HStack(spacing: 0) {
                            ForEach(0..<7, id: \.self) { c in
                                let day = cal.date(byAdding: .day, value: r * 7 + c, to: first) ?? first
                                MacDayCell(day: day, column: c,
                                           inMonth: cal.isDate(day, equalTo: start, toGranularity: .month),
                                           isToday: day == today, isSelected: day == selected,
                                           events: model.days[day] ?? [], height: rowH, width: geo.size.width / 7,
                                           bands: spans.bands(at: c),
                                           week: weekNumbers && c == 0 ? WeekNumbers.number(of: day) : nil)
                                    .frame(maxWidth: .infinity)
                                    .contentShape(Rectangle())
                                    .onTapGesture(count: 2) { selected = day; create(day) }
                                    .onTapGesture { selected = day; MacCalState.shared.picked = nil }
                            }
                        }
                        .frame(height: rowH)
                    }
                }
                .coordinateSpace(.named("macMonth"))
                .overlay(alignment: .topLeading) { MacMonthLift() }
            }
        }
        .task(id: index.year(of: month)) { await model.ensure(around: index.year(of: month)) }
    }
}

private struct MacDayCell: View {
    let day: Date
    let column: Int
    let inMonth: Bool
    let isToday: Bool
    let isSelected: Bool
    let events: [CalEvent]
    let height: CGFloat
    let width: CGFloat
    /// The week's events of several days by the line each keeps over its run (nil: a free line).
    let bands: [CalEvent?]
    /// The number of the week, in the corner of its first day.
    let week: String?
    @Environment(\.colorScheme) private var scheme
    @Bindable private var state = MacCalState.shared

    private var capacity: Int { max(1, Int((height - 34) / 23)) }

    var body: some View {
        let ids = Set(bands.compactMap { $0?.id })
        let lines = bands + events.filter { !ids.contains($0.id) }.map { Optional($0) }
        let shown = lines.count > capacity ? Array(lines.prefix(max(capacity - 1, 0))) : lines
        let more = events.count - shown.compactMap { $0 }.count
        VStack(spacing: 2) {
            number
            ForEach(Array(shown.enumerated()), id: \.offset) { _, e in
                if let e { chip(e) } else { Color.clear.frame(height: 21) }
            }
            if more > 0 {
                Text("ещё \(more)").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 18)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Calendar.current.isDateInWeekend(day) || !inMonth
                    ? Color.primary.opacity(scheme == .dark ? 0.035 : 0.03) : Color.clear)
        .background { Color.accentColor.opacity(state.lift?.target == day ? 0.16 : 0).animation(Motion.smooth, value: state.lift?.target) }
        .overlay(alignment: .topLeading) { Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1) }
        .overlay(alignment: .topLeading) { Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1) }
    }

    private var number: some View {
        let cal = Calendar.current
        let label = cal.component(.day, from: day) == 1
            ? day.formatted(.dateTime.day().month(.abbreviated))
            : day.formatted(.dateTime.day())
        return HStack(alignment: .firstTextBaseline) {
            if let week {
                Text(week).font(.callout).foregroundStyle(Color.secondary.opacity(0.7)).padding(.leading, 6)
            }
            Spacer(minLength: 0)
            Text(label)
                .font(.title3.weight(isToday ? .semibold : .regular))
                .foregroundStyle(isToday ? Color.white : (inMonth ? Color.primary : Color.secondary.opacity(0.7)))
                .padding(.horizontal, isToday ? 7 : 0)
                .background { if isToday { Capsule().fill(.red) } }
        }
        .padding(.trailing, 6).padding(.top, 3).padding(.bottom, 1)
    }

    @ViewBuilder private func chip(_ e: CalEvent) -> some View {
        if let reminder = RemindersStore.shared.reminder(forEventID: e.eventID) {
            line(e, mark: .reminder(done: reminder.completed))
        } else if e.allDay || !Calendar.current.isDate(e.start, inSameDayAs: e.end.addingTimeInterval(-1)) {
            band(e)
        } else {
            line(e, mark: .bar)
        }
    }

    /// Taken with the pointer and put down on another day: the hour stays.
    private func carry(_ e: CalEvent) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named("macMonth"))
            .onChanged { v in
                guard CalendarStore.shared.canMove(e) else { return }
                let to = Calendar.current.date(byAdding: .day, value: days(v), to: day) ?? day
                if state.lift == nil { state.popover = nil; state.picked = e.id }
                state.lift = .init(event: e, at: v.location, target: to)
            }
            .onEnded { v in
                guard state.lift != nil else { return }
                let by = days(v), cal = Calendar.current
                withAnimation(Motion.smooth) {
                    state.lift = nil
                    guard by != 0, let start = cal.date(byAdding: .day, value: by, to: e.start), let end = cal.date(byAdding: .day, value: by, to: e.end) else { return }
                    if CalendarStore.shared.reschedule(e, start: start, end: end) {
                        let moved = e.moved(start: start, end: end)
                        (state.picked, state.pickedEvent, state.pickedPlace) = (moved.id, moved, "month-\(Int((cal.date(byAdding: .day, value: by, to: day) ?? day).timeIntervalSince1970))")
                    } else { Haptics.play(.failure) }
                }
            }
    }

    /// How many days on the pointer is, by the squares it went over.
    private func days(_ v: DragGesture.Value) -> Int {
        func square(_ p: CGPoint) -> (Int, Int) { (min(max(Int((p.x / width).rounded(.down)), 0), 6), Int((max(p.y, 0) / height).rounded(.down))) }
        let a = square(v.startLocation), b = square(v.location)
        return (b.1 - a.1) * 7 + b.0 - a.0
    }

    private enum Mark { case bar, reminder(done: Bool) }

    /// A timed event as the system calendar shows it in a month: a short rounded stick of the
    /// calendar's colour and the title, no time; a reminder has its round box instead of the stick.
    /// Picked, the line is filled with the colour and its words turn white.
    private func line(_ e: CalEvent, mark: Mark) -> some View {
        let picked = state.picked == e.id
        let tint = picked ? Color.white : e.ink(dark: scheme == .dark)
        return HStack(spacing: 5) {
            switch mark {
            case .bar:
                RoundedRectangle(cornerRadius: 1.5).fill(tint).frame(width: 3, height: 14)
            case .reminder(let done):
                Image(systemName: done ? "circle.inset.filled" : "circle")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(picked ? Color.white : e.color)
                    .onTapGesture { e.toggleReminder() }
            }
            Text(e.title.isEmpty ? String(localized: "Без названия") : e.title).font(.callout).lineLimit(1)
                .strikethrough(e.looksStruck)
                .italic(e.awaitsReply)
            Spacer(minLength: 0)
        }
        .foregroundStyle(picked ? Color.white : e.reminderDone == true ? Color.secondary : Color.primary)
        .opacity(picked ? e.replyOpacity : e.pageOpacity)
        .padding(.horizontal, 6)
        .frame(height: 21)
        .background { if picked { RoundedRectangle(cornerRadius: 6).fill(e.color) } }
        .overlay { EventReplyMarks(event: e, shape: RoundedRectangle(cornerRadius: 6), picked: picked, skipOnly: true) }
        .padding(.horizontal, 3)
        .opacity(state.lift?.event.id == e.id ? 0.35 : 1)
        .contentShape(Rectangle())
        .simultaneousGesture(carry(e))
        .modifier(Spot(id: e.id))
        .macEventClicks(e, in: "month-\(Int(day.timeIntervalSince1970))")
    }

    /// An all-day event, or one of several days: a filled rounded band that runs on across the
    /// days it covers and is rounded only where it begins and ends.
    private func band(_ e: CalEvent) -> some View {
        let cal = Calendar.current
        let lastDay = cal.startOfDay(for: e.end.addingTimeInterval(-1))
        let startsHere = cal.isDate(e.start, inSameDayAs: day)
        let endsHere = cal.isDate(lastDay, inSameDayAs: day)
        let showTitle = startsHere || column == 0
        let left = startsHere || column == 0
        let right = endsHere || column == 6
        let r: CGFloat = 10.5
        let picked = state.picked == e.id
        return HStack(spacing: 4) {
            if showTitle {
                EventSign(event: e, picked: picked).font(.footnote)
                Text(e.title.isEmpty ? String(localized: "Без названия") : e.title).font(.callout).lineLimit(1)
                    .strikethrough(e.looksStruck)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(picked ? Color.white : e.ink(dark: scheme == .dark))
        .padding(.leading, left ? 9 : 0)
        .frame(height: 21)
        .background(picked ? e.color : e.fill(dark: scheme == .dark).opacity(e.fillOpacity),
                    in: UnevenRoundedRectangle(topLeadingRadius: left ? r : 0, bottomLeadingRadius: left ? r : 0,
                                               bottomTrailingRadius: right ? r : 0, topTrailingRadius: right ? r : 0))
        .overlay {
            EventReplyMarks(event: e, shape: UnevenRoundedRectangle(topLeadingRadius: left ? r : 0, bottomLeadingRadius: left ? r : 0,
                                                                   bottomTrailingRadius: right ? r : 0, topTrailingRadius: right ? r : 0),
                            picked: picked)
        }
        .opacity(picked ? e.replyOpacity : e.pageOpacity)
        .padding(.leading, startsHere ? 3 : 0).padding(.trailing, endsHere ? 3 : 0)
        .opacity(state.lift?.event.id == e.id ? 0.35 : 1)
        .contentShape(Rectangle())
        .simultaneousGesture(carry(e))
        .modifier(Spot(id: e.id))
        .macEventClicks(e, in: "month-\(Int(day.timeIntervalSince1970))")
    }
}

struct Spot: ViewModifier {
    let id: String
    func body(content: Content) -> some View {
        #if DEBUG
        content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { MacCalState.shared.spots[id] = $0 }
        #else
        content
        #endif
    }
}

/// The event under the pointer on its way to another day.
private struct MacMonthLift: View {
    private let state = MacCalState.shared

    var body: some View {
        if let l = state.lift {
            Text(l.event.title.isEmpty ? String(localized: "Без названия") : l.event.title).font(.callout.weight(.medium)).lineLimit(1)
                .foregroundStyle(.white)
                .padding(.horizontal, 9).frame(height: 22).frame(maxWidth: 170)
                .background(l.event.color, in: Capsule())
                .shadow(color: .black.opacity(0.22), radius: 8, y: 4)
                .fixedSize()
                .position(l.at)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }
}

/// The small month at the bottom of the sidebar: pick a day to go there.
struct MacSidebarMonth: View {
    /// Instead of going there in the calendar.
    var pick: ((Date) -> Void)?
    @Bindable private var state = MacCalState.shared
    private let index = MonthIndex.shared
    @State private var shown = MonthIndex.shared.index(of: .now)
    @AppStorage(WeekNumbers.key) private var weekNumbers = false

    var body: some View {
        let cal = Calendar.current
        let start = index.starts[shown]
        let lead = index.leading[shown]
        let first = cal.date(byAdding: .day, value: -lead, to: start) ?? start
        let symbols = cal.veryShortStandaloneWeekdaySymbols
        let names = (0..<7).map { symbols[(cal.firstWeekday - 1 + $0) % 7] }
        let today = cal.startOfDay(for: .now)
        VStack(spacing: 6) {
            HStack {
                Button { shown = max(shown - 1, 0) } label: { Image(systemName: "chevron.left") }.buttonStyle(.plain)
                Spacer()
                Text(start.formatted(.dateTime.month(.wide).year())).font(.headline)
                Spacer()
                Button { shown = min(shown + 1, index.count - 1) } label: { Image(systemName: "chevron.right") }.buttonStyle(.plain)
            }
            Grid(horizontalSpacing: 0, verticalSpacing: 3) {
                GridRow {
                    if weekNumbers { Color.clear.frame(width: 24, height: 1) }
                    ForEach(0..<7, id: \.self) { Text(names[$0]).font(.callout.weight(.semibold)).frame(maxWidth: .infinity) }
                }
                ForEach(0..<6, id: \.self) { r in
                    GridRow {
                        if weekNumbers {
                            // The numbers stand left of a line that runs down along all the weeks.
                            Text(WeekNumbers.number(of: cal.date(byAdding: .day, value: r * 7, to: first) ?? first))
                                .font(.callout).foregroundStyle(Color.secondary.opacity(0.7))
                                .padding(.trailing, 4)
                                .frame(width: 24, alignment: .trailing)
                                .frame(minHeight: 26)
                                .overlay(alignment: .trailing) {
                                    Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1).padding(.vertical, -1.5)
                                }
                        }
                        ForEach(0..<7, id: \.self) { c in
                            let day = cal.date(byAdding: .day, value: r * 7 + c, to: first) ?? first
                            let inMonth = cal.isDate(day, equalTo: start, toGranularity: .month)
                            Button { if let pick { pick(day) } else { state.go(to: day) } } label: {
                                Text(day.formatted(.dateTime.day()))
                                    .font(.callout.weight(day == today ? .bold : .regular))
                                    .foregroundStyle(day == today ? Color.white : (inMonth ? (c >= 5 ? Color.secondary : Color.primary) : Color.secondary.opacity(0.5)))
                                    .frame(maxWidth: .infinity, minHeight: 26)
                                    .background {
                                        if day == today { Circle().fill(.red).frame(width: 26, height: 26) }
                                        else if pick == nil, day == state.selected { Circle().fill(Color.primary.opacity(0.15)).frame(width: 26, height: 26) }
                                    }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .onChange(of: state.shownMonth) { _, m in shown = m }
    }
}
#endif
