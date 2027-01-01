import SwiftUI
import WidgetKit

// MARK: Pieces

private func timeText(_ e: WidgetEvent) -> String {
    if e.allDay { return String(localized: "весь день") }
    if e.isReminder { return e.start.formatted(date: .omitted, time: .shortened) }
    return "\(e.start.formatted(date: .omitted, time: .shortened))–\(e.end.formatted(date: .omitted, time: .shortened))"
}

private func dayTitle(_ day: Date) -> String {
    let cal = Calendar.current
    if cal.isDateInToday(day) { return String(localized: "Сегодня") }
    if cal.isDateInTomorrow(day) { return String(localized: "Завтра") }
    return day.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
}

private struct Nothing: View {
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "calendar").font(.title2)
            Text("Событий нет").font(.caption)
        }
        .foregroundStyle(.secondary)
    }
}

/// What sits behind a widget, as in the system calendar's.
private extension View {
    /// A touch beside the events opens the calendar.
    func calendarBackground() -> some View { widgetURL(CalendarLink.calendar).containerBackground(.background, for: .widget) }
}

/// The ring before an event; a reminder's is thin, and filled once it is done.
private struct Mark: View {
    let event: WidgetEvent
    let size: CGFloat, line: CGFloat
    var body: some View {
        Circle().strokeBorder(event.color, lineWidth: event.isReminder ? line / 2 : line)
            .overlay { if event.isDone { Circle().fill(event.color).padding(size * 0.2) } }
            .frame(width: size, height: size)
    }
}

/// A touch on an event opens that event. The small widget has only one place to touch: the calendar.
struct Opens<Content: View>: View {
    let event: WidgetEvent
    @ViewBuilder let content: Content
    @Environment(\.widgetFamily) private var family
    var body: some View {
        if family != .systemSmall, let link = event.link { Link(destination: link) { content } } else { content }
    }
}

/// The ring in the colour of the calendar, the title and the time, on a grey panel.
struct EventPanel: View {
    let event: WidgetEvent
    var showDay = false
    var dim = false
    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Mark(event: event, size: 14, line: 2.4).padding(.top, 2)
            VStack(alignment: .leading, spacing: 0) {
                Text(event.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(dim ? Color.secondary : Color.primary)
                HStack(spacing: 3) {
                    if showDay { Image(systemName: "clock").font(.system(size: 11)) }
                    Text(showDay ? event.start.formatted(date: .omitted, time: .shortened) : timeText(event))
                        .font(.system(size: 14)).lineLimit(1)
                }
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 7).padding(.vertical, 5)
        .background(Color.primary.opacity(0.13), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// An all-day event: a pill with its icon, and "all-day" at the right.
struct AllDayPill: View {
    let event: WidgetEvent
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode
    /// A tinted or clear Home Screen paints everything one colour: an opaque pill would hide its own words.
    private var full: Bool { mode == .fullColor }
    var body: some View {
        let ink = event.isReminder ? (event.isDone ? Color.secondary : Color.primary) : full ? event.color.eventInk(dark: scheme == .dark) : event.color
        return HStack(spacing: 6) {
            if event.isReminder || !full {
                Image(systemName: event.symbol ?? AllDaySign.other).font(.system(size: 13)).foregroundStyle(full ? event.color.eventStick(dark: scheme == .dark) : event.color)
            } else {
                Image(systemName: event.symbol ?? AllDaySign.other).font(.system(size: 13)).symbolRenderingMode(.palette)
                    .foregroundStyle(scheme == .dark ? .black : .white, event.color.eventStick(dark: scheme == .dark))
            }
            Text(event.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(ink).lineLimit(1)
            Spacer(minLength: 4)
            Text("весь день").font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 7).padding(.vertical, 5)
        .background(full ? event.color.eventFill(dark: scheme == .dark) : event.color.opacity(0.2), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// "WEDNESDAY" in red and the day's number under it.
struct DayHeader: View {
    let date: Date
    var size: CGFloat = 38
    var body: some View {
        VStack(alignment: .leading, spacing: -2) {
            Text(date, format: .dateTime.weekday(.wide)).font(.system(size: 13, weight: .semibold)).textCase(.uppercase)
                .foregroundStyle(.red).lineLimit(1).minimumScaleFactor(0.7)
            Text(date, format: .dateTime.day()).font(.system(size: size, weight: .regular, design: .rounded))
        }
    }
}

func eventsLeft(_ entry: CalendarEntry) -> [WidgetEvent] {
    let cal = Calendar.current
    let left = entry.events.filter { cal.isDate($0.start, inSameDayAs: entry.date) || ($0.start <= entry.date && $0.end > entry.date) }
    // A reminder whose time has passed is still to be done, but what comes next comes first.
    let late = { (e: WidgetEvent) in e.isReminder && !e.allDay && e.start < entry.date }
    let open = left.filter { !$0.isDone }
    return open.filter { !late($0) } + open.filter(late) + left.filter(\.isDone)
}

// MARK: Up Next

struct UpNextView: View {
    let entry: CalendarEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if family == .systemLarge || family == .systemExtraLarge { UpNextTimeline(entry: entry) }
        else {
            let today = eventsLeft(entry).filter { !$0.allDay }
            let shown = Array(today.prefix(family == .systemMedium ? 3 : 1))
            let content = VStack(alignment: .leading, spacing: 4) {
                if shown.isEmpty {
                    Text("Больше нет событий").font(.system(size: 14)).foregroundStyle(.secondary)
                } else {
                    ForEach(shown) { e in Opens(event: e) { EventPanel(event: e) } }
                }
                Spacer(minLength: 0)
            }
            if family == .systemMedium {
                HStack(alignment: .top, spacing: 12) {
                    DayHeader(date: entry.date).frame(width: 100, alignment: .leading)
                    content
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    DayHeader(date: entry.date)
                    content
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }
}

/// The large "Up Next": the day's hours in two columns, the line of now, the events where they stand.
private struct UpNextTimeline: View {
    let entry: CalendarEntry

    var body: some View {
        let cal = Calendar.current
        let hour = cal.component(.hour, from: entry.date)
        let first = max(0, min(hour - 1, 16))
        let dayStart = cal.startOfDay(for: entry.date)
        VStack(alignment: .leading, spacing: 6) {
            DayHeader(date: entry.date, size: 34)
            GeometryReader { g in
                let rowH = g.size.height / 8
                let colW = (g.size.width - 14) / 2
                ZStack(alignment: .topLeading) {
                    ForEach(0..<2, id: \.self) { c in
                        ForEach(0..<8, id: \.self) { r in
                            let h = first + c * 8 + r
                            HStack(spacing: 4) {
                                Text(String(format: "%02d", h)).font(.system(size: 11)).foregroundStyle(.secondary)
                                    .frame(width: 18, alignment: .trailing)
                                Rectangle().fill(.quaternary).frame(height: 1)
                            }
                            .frame(width: colW, height: 12)
                            .offset(x: CGFloat(c) * (colW + 14), y: CGFloat(r) * rowH)
                        }
                    }
                    ForEach(eventsLeft(entry).filter { !$0.allDay }) { e in
                        let m = e.start.timeIntervalSince(dayStart) / 60 - Double(first * 60)
                        let c = Int(m / 480)
                        if m >= 0, c < 2 {
                            let y = CGFloat(m.truncatingRemainder(dividingBy: 480) / 60) * rowH
                            let h = e.isReminder ? 22 : max(CGFloat(e.end.timeIntervalSince(e.start) / 3600) * rowH, 22)
                            Opens(event: e) {
                                HStack(spacing: 5) {
                                    Mark(event: e, size: 11, line: 2)
                                    Text(e.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 5)
                                .frame(width: colW - 24, height: min(h, rowH * 2), alignment: .topLeading)
                                .padding(.top, 3)
                                .background(Color.primary.opacity(0.13), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                            .offset(x: CGFloat(c) * (colW + 14) + 22, y: y + 5)
                        }
                    }
                    let nowM = entry.date.timeIntervalSince(dayStart) / 60 - Double(first * 60)
                    if nowM >= 0, nowM < 960 {
                        let c = Int(nowM / 480)
                        let y = CGFloat(nowM.truncatingRemainder(dividingBy: 480) / 60) * rowH + 6
                        ZStack(alignment: .leading) {
                            Rectangle().fill(.red).frame(height: 1.5)
                            Circle().fill(.red).frame(width: 6, height: 6)
                        }
                        .frame(width: colW - 16)
                        .offset(x: CGFloat(c) * (colW + 14) + 20, y: y)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct UpNextWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "gryonixMailUpNext2", intent: CalendarWidgetIntent.self, provider: CalendarProvider(days: 2)) { entry in
            UpNextView(entry: entry).calendarBackground()
        }
        .configurationDisplayName("Следующее")
        .description("Следите за ближайшими событиями и встречами.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

// MARK: List

struct EventListView: View {
    let entry: CalendarEntry
    @Environment(\.widgetFamily) private var family

    private enum Line: Identifiable {
        case day(Date), event(WidgetEvent, Bool)
        var id: String {
            switch self { case .day(let d): "d\(d.timeIntervalSince1970)"; case .event(let e, _): e.id }
        }
    }

    private var lines: [Line] {
        let limit = family == .systemLarge ? 12 : 4
        let cal = Calendar.current
        var out: [Line] = []
        var lastDay: Date?
        var weight = 0
        for e in entry.events {
            let day = cal.startOfDay(for: max(e.start, entry.date))
            let need = (lastDay == day ? 0 : 1) + (e.allDay ? 1 : 2)
            if weight + need > limit { break }
            if lastDay != day { out.append(.day(day)); lastDay = day; weight += 1 }
            out.append(.event(e, !cal.isDateInToday(day)))
            weight += e.allDay ? 1 : 2
        }
        return out
    }

    var body: some View {
        if entry.events.isEmpty { Nothing() }
        else {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(lines) { line in
                    switch line {
                    case .day(let d):
                        Text(listDay(d)).font(.system(size: 13, weight: .semibold)).textCase(.uppercase)
                            .foregroundStyle(Calendar.current.isDateInToday(d) ? Color.red : Color.primary)
                            .padding(.top, 3)
                    case .event(let e, let later):
                        Opens(event: e) { if e.allDay { AllDayPill(event: e) } else { EventPanel(event: e, showDay: true, dim: later) } }
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func listDay(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return d.formatted(.dateTime.weekday(.wide).day().month(.abbreviated)) }
        if cal.isDateInTomorrow(d) { return String(localized: "Завтра") }
        return d.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
    }
}

struct EventListWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "gryonixMailList2", intent: CalendarWidgetIntent.self, provider: CalendarProvider(days: 14)) { entry in
            EventListView(entry: entry).calendarBackground()
        }
        .configurationDisplayName("Список")
        .description("Компактный вид ближайших событий.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

// MARK: Month

struct MonthView: View {
    let entry: CalendarEntry
    var large = false

    var body: some View {
        let cal = Calendar.current
        let first = cal.date(from: cal.dateComponents([.year, .month], from: entry.date)) ?? entry.date
        let count = cal.range(of: .day, in: .month, for: first)?.count ?? 30
        let lead = (cal.component(.weekday, from: first) - cal.firstWeekday + 7) % 7
        let today = cal.component(.day, from: entry.date)
        let symbols = cal.veryShortStandaloneWeekdaySymbols
        let names = (0..<7).map { symbols[(cal.firstWeekday - 1 + $0) % 7] }
        let weekend = Set((0..<7).filter { cal.isDateInWeekend(cal.date(byAdding: .day, value: $0 - lead, to: first) ?? first) })
        let cells: [Int?] = Array(repeating: nil, count: lead) + (1...count).map { Optional($0) }
        let rows = stride(from: 0, to: cells.count, by: 7).map { Array(cells[$0..<min($0 + 7, cells.count)]) }

        VStack(spacing: 2) {
            Text(first.formatted(.dateTime.month(.wide))).textCase(.uppercase)
                .font(.system(size: large ? 15 : 13, weight: .semibold)).foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
            Grid(horizontalSpacing: 0, verticalSpacing: 1) {
                GridRow {
                    ForEach(0..<7, id: \.self) {
                        Text(names[$0]).font(.system(size: large ? 12 : 10, weight: .semibold))
                            .foregroundStyle(weekend.contains($0) ? Color.secondary : Color.primary).frame(maxWidth: .infinity)
                    }
                }
                ForEach(0..<rows.count, id: \.self) { r in
                    GridRow {
                        ForEach(0..<7, id: \.self) { c in
                            if c < rows[r].count, let day = rows[r][c] {
                                Text("\(day)")
                                    .font(.system(size: large ? 16 : 12, weight: day == today ? .bold : .medium))
                                    .foregroundStyle(day == today ? Color.white : (weekend.contains(c) ? Color.secondary : Color.primary))
                                    .frame(maxWidth: .infinity)
                                    .background { if day == today { Circle().fill(.red).frame(width: large ? 26 : 18, height: large ? 26 : 18) } }
                                    .frame(height: large ? 30 : 17)
                            } else {
                                Color.clear.frame(height: large ? 30 : 17)
                            }
                        }
                    }
                }
            }
        }
    }
}

struct MonthWidgetBody: View {
    let entry: CalendarEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .systemMedium:
                HStack(alignment: .top, spacing: 12) {
                    compactEvents(limit: 3).frame(maxWidth: .infinity, alignment: .topLeading)
                    MonthView(entry: entry).frame(maxWidth: .infinity)
                }
            case .systemLarge:
                VStack(spacing: 8) {
                    MonthView(entry: entry, large: true)
                    Divider()
                    compactEvents(limit: 3).frame(maxWidth: .infinity, alignment: .topLeading)
                }
            default:
                MonthView(entry: entry)
            }
        }
    }

    private func compactEvents(limit: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            let list = Array(eventsLeft(entry).prefix(limit))
            if list.isEmpty {
                Text("Больше нет событий").font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(list) { e in Opens(event: e) { if e.allDay { AllDayPill(event: e) } else { EventPanel(event: e) } } }
            }
            Spacer(minLength: 0)
        }
    }
}

struct MonthWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "gryonixMailMonth2", intent: CalendarWidgetIntent.self, provider: CalendarProvider(days: 1)) { entry in
            MonthWidgetBody(entry: entry).calendarBackground()
        }
        .configurationDisplayName("Месяц")
        .description("Следите за днём месяца.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

// MARK: Date

/// "Wed Dec" and the day big under it; on the Lock Screen the date, or the next events.
struct DateView: View {
    let entry: CalendarEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCircular:
            VStack(spacing: 0) {
                Text(entry.date, format: .dateTime.weekday(.abbreviated)).font(.caption2).textCase(.uppercase)
                Text(entry.date, format: .dateTime.day()).font(.system(.title2, design: .rounded).weight(.semibold))
            }
        case .accessoryInline:
            if let e = entry.events.first {
                Text("\(e.title) · \(e.allDay ? timeText(e) : e.start.formatted(date: .omitted, time: .shortened))")
            } else {
                Text(entry.date, format: .dateTime.weekday(.wide).day().month(.abbreviated))
            }
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 1) {
                if entry.events.isEmpty {
                    Text(entry.date, format: .dateTime.weekday(.wide).day().month(.abbreviated)).font(.caption.weight(.semibold))
                    Text("Событий нет").font(.caption2)
                } else {
                    ForEach(Array(entry.events.prefix(2))) { e in
                        Text(e.title).font(.caption.weight(.semibold)).lineLimit(1)
                        Text(timeText(e)).font(.caption2).lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        default:
            // Apple's "Date" widget, measured next to ours on the Home Screen: "Wed" red and "Dec"
            // grey, SF semibold at 16 % of the height, baseline at 28 %; the day under it, see `DayDigits`.
            // A line box starts 0.952 em above its baseline and is 1.193 em tall (SF Pro).
            GeometryReader { geo in
                let h = geo.size.height, w = geo.size.width
                let small = h * 0.159
                ZStack(alignment: .top) {
                    HStack(spacing: small * 0.2) {
                        Text(entry.date, format: .dateTime.weekday(.abbreviated)).foregroundStyle(.red)
                        Text(entry.date, format: .dateTime.month(.abbreviated)).foregroundStyle(.secondary)
                    }
                    .font(.system(size: small, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.6)
                    .padding(.top, h * 0.283 - small * 0.952)
                    DayDigits(text: entry.date.formatted(.dateTime.day()))
                        .fill(.primary)
                        .accessibilityLabel(Text(entry.date, format: .dateTime.day()))
                }
                .frame(width: w, height: h, alignment: .top)
            }
        }
    }
}

/// The day of Apple's "Date" widget: SF semibold at 60.4 % of the height, digits 2.6 % of a size closer
/// together, baseline at 82.3 %, and the corners of the strokes softly rounded, by 2.5 % of a size
/// (measured on the Home Screen, 2026-12-22). No font of the system has those corners (SF Rounded
/// rounds the whole stroke), so the outlines are taken from SF and their corners rounded.
struct DayDigits: Shape {
    let text: String

    func path(in rect: CGRect) -> Path {
        let size = rect.height * 0.604
        #if os(iOS)
        let font = UIFont.systemFont(ofSize: size, weight: .semibold)
        #else
        let font = NSFont.systemFont(ofSize: size, weight: .semibold)
        #endif
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, .kern: -size * 0.026]))
        let glyphs = CGMutablePath()
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run)
            var ids = [CGGlyph](repeating: 0, count: count), places = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(), &ids)
            CTRunGetPositions(run, CFRange(), &places)
            // The font of the run, not the one asked for: digits of another script come from another font.
            let used = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
            for (id, at) in zip(ids, places) {
                guard let glyph = CTFontCreatePathForGlyph(used, id, nil) else { continue }
                glyphs.addPath(glyph, transform: CGAffineTransform(translationX: at.x, y: at.y))
            }
        }
        let soft = Self.soften(glyphs, radius: size * 0.025)
        let ink = soft.boundingBoxOfPath
        guard !ink.isNull else { return Path() }
        // Glyphs are drawn upwards from the baseline.
        return Path(soft).applying(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: rect.midX - ink.midX, ty: rect.minY + rect.height * 0.8235))
    }

    /// Rounds the corners that stick out and leaves the rest of the outline where it was: the shape is
    /// made thinner by the radius, then as thick again with round joins.
    private static func soften(_ path: CGPath, radius: CGFloat) -> CGPath {
        let whole = path.normalized(using: .winding)
        let thin = whole.subtracting(whole.copy(strokingWithWidth: radius * 2, lineCap: .round, lineJoin: .miter, miterLimit: 10))
        return thin.union(thin.copy(strokingWithWidth: radius * 2, lineCap: .round, lineJoin: .round, miterLimit: 10))
    }
}

struct DateWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "gryonixMailDate2", intent: CalendarWidgetIntent.self, provider: CalendarProvider(days: 2)) { entry in
            DateView(entry: entry).calendarBackground()
        }
        .configurationDisplayName("Дата")
        .description("Следите за текущей датой.")
        #if os(iOS)
        .supportedFamilies([.systemSmall, .accessoryCircular, .accessoryInline, .accessoryRectangular])
        #else
        .supportedFamilies([.systemSmall])
        #endif
        // The small one is laid out against the whole widget, as Apple's is.
        .contentMarginsDisabled()
    }
}

@main
struct GryonixMailWidgets: WidgetBundle {
    var body: some Widget {
        DayWidget()
        UpNextWidget()
        DateWidget()
        MonthWidget()
        EventListWidget()
        InboxWidget()
        NewLetterControl()
        NewEventControl()
        NewReminderControl()
        #if os(iOS)
        EventLiveActivity()
        MailLiveActivity()
        DayLiveActivity()
        if #available(iOS 26.0, *) { UrgentAlarmActivity() }
        #endif
    }
}
