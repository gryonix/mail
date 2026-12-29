#if os(iOS)
import AppIntents
import SwiftUI

/// What one island draws, with the words and the clock worked out: the same views draw the real island
/// (the widget extension) and the preview in the app's settings.
struct IslandContent {
    /// The occurrence the "Skip" button skips; nil in the preview, where the button is only drawn.
    var eventID: String?
    var title: String
    var place: String
    var notes: String
    var calendar: String
    var rgb: Int
    var start: Date
    var end: Date
    var until: Date
    /// "soon", "now" or "over" as the last update said it.
    var phase: String
    /// The system calls an activity stale from the event's start on.
    var stale: Bool
    var style: IslandStyle
    var allDay = false
    /// Whether the number counts. Not where nothing would tell it to turn at the event's start: the start itself
    /// stands there then, which stays true.
    var counts = true

    /// What the island shows now: the event, or what rings on it.
    init(_ a: CalendarEventAttributes, state: CalendarEventAttributes.ContentState, stale: Bool) {
        if let ring = state.ring, !stale, ring.until > .now {
            self.init(CalendarEventAttributes(ring, style: a.style), phase: "now", stale: false)
            return
        }
        self.init(a, phase: state.phase, stale: state.ring == nil ? stale : Date.now >= a.start)
        if let title = state.title { self.title = title }
        counts = state.ring == nil || Date.now >= a.start
    }

    init(_ a: CalendarEventAttributes, phase: String, stale: Bool) {
        eventID = a.eventID
        title = a.title; place = Self.oneLine(a.place); notes = Self.oneLine(a.notes ?? ""); calendar = a.calendar; rgb = a.rgb
        start = a.start; end = a.end; until = a.islandEnd
        self.phase = phase; self.stale = stale
        style = a.style ?? .standard
        // An alert's activity begins at the ring; the event's own hours are in its id.
        if let own = AlertIsland.parse(a.eventID) {
            start = own.start; end = own.end ?? own.start
            allDay = own.end == nil
            if allDay { style.hidden.insert(.time) }
            self.stale = false
            if self.phase != "over" { self.phase = "soon" }
        }
    }

    init(title: String, place: String, notes: String, calendar: String, rgb: Int, start: Date, end: Date, style: IslandStyle) {
        self.title = title; self.place = Self.oneLine(place); self.notes = Self.oneLine(notes); self.calendar = calendar; self.rgb = rgb
        self.start = start; self.end = end; until = end
        phase = Date.now >= start ? "now" : "soon"; stale = false
        self.style = style
    }

    /// Line breaks inside a note would end a one-line field after its first word ("UDE-E212…"): the
    /// pieces are joined instead, so the text fills the whole width and the dots come only at its very end.
    static func oneLine(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    var isReminder: Bool { eventID?.hasPrefix(ReminderIsland.prefix) == true }
    /// A reminder or an event's alert: "Snooze" instead of "Skip".
    var isShort: Bool { eventID.map(ShortIsland.matches) == true }
    var over: Bool { phase == "over" || Date.now >= until }
    var running: Bool { !over && (phase == "now" || stale || Date.now >= start) }
    var tint: Color { style.tint.color ?? Color(rgb: rgb) }
    var clockEnd: Date { running ? max(end, .now.addingTimeInterval(1)) : max(start, .now.addingTimeInterval(1)) }
}

extension Color {
    init(rgb: Int) {
        self.init(red: Double((rgb >> 16) & 0xFF) / 255, green: Double((rgb >> 8) & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
    }
}

extension IslandStyle.Tint {
    /// Nil: the colour of the event's own calendar.
    var color: Color? {
        switch self {
        case .calendar: nil
        case .blue: .blue
        case .green: .green
        case .teal: .teal
        case .purple: .purple
        case .pink: .pink
        case .orange: .orange
        case .red: .red
        case .white: .white
        }
    }
}

/// The counting number: until the start before it, until the end after it.
struct IslandClock: View {
    let content: IslandContent
    let big: Bool

    /// The small island may leave the seconds out: "1:23" for an hour and more, the minutes alone under it.
    private var hidesSeconds: Bool { !big && !content.style.compactSeconds }

    var body: some View {
        Group {
            if content.over {
                Image(systemName: "checkmark.circle.fill")
            } else if !content.counts {
                Text(content.start, format: .dateTime.hour().minute()).lineLimit(1)
            } else if big {
                Text(timerInterval: Date.now...content.clockEnd, countsDown: true, showsHours: true)
            } else {
                // The island is as wide as what it shows: "1:29:05", "29:05", "1:29" or "29". The system
                // has no digital format without seconds (at minute precision it writes "13 minutes"), so
                // its own timer counts on and its last ":ss" is cut off. The widths are measured by the
                // layout in the island's own font, never guessed: a guessed width left "13:" on the
                // phone (2026-12-21), where the island's font is not the app's.
                ClockFit(dropsSeconds: hidesSeconds) {
                    Text(timerInterval: Date.now...content.clockEnd, countsDown: true, showsHours: true)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(1)
                    Text(verbatim: ":00").lineLimit(1).opacity(0)
                    Text(verbatim: "00:00:00").lineLimit(1).opacity(0)
                    Text(verbatim: longest).lineLimit(1).opacity(0)
                }
                .clipped()
            }
        }
        .font(Self.font(big: big))
        .multilineTextAlignment(.trailing)
    }

    /// The longest the number gets from now on: it only counts down.
    private var longest: String {
        let left = content.clockEnd.timeIntervalSinceNow
        return left >= 36_000 ? "00:00:00" : left >= 3_600 ? "0:00:00" : "00:00"
    }

    private static func font(big: Bool) -> Font {
        big ? .title3.monospacedDigit().weight(.semibold) : .caption.monospacedDigit().weight(.semibold)
    }

}

/// Gives a counting timer just the width of its number, with or without the seconds. Four views: the
/// timer, ":00", "00:00:00" and the longest number it will show; the last three are invisible and only
/// measured, in the same font. A timer asks for more width than it fills and shortens itself to dots in
/// less, so it is set right-aligned in a box as wide as "00:00:00"; the clipping takes the empty left of
/// that box away and, without the seconds, exactly the ":ss" on its right.
struct ClockFit: Layout {
    let dropsSeconds: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 4 else { return .zero }
        let longest = subviews[3].sizeThatFits(.unspecified)
        return CGSize(width: max(ceil(longest.width) - cut(subviews), 0), height: longest.height)
    }

    private func cut(_ subviews: Subviews) -> CGFloat { dropsSeconds ? subviews[1].sizeThatFits(.unspecified).width : 0 }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 4 else { return }
        let box = ceil(subviews[2].sizeThatFits(.unspecified).width)
        subviews[0].place(at: CGPoint(x: bounds.maxX + cut(subviews), y: bounds.minY),
                          anchor: .topTrailing, proposal: ProposedViewSize(width: box, height: bounds.height))
        // The measuring views stay out of sight.
        for view in subviews.dropFirst() { view.place(at: CGPoint(x: bounds.minX - 10_000, y: bounds.minY), proposal: .unspecified) }
    }
}

/// The right-hand side of the wide island: the words, then the number.
struct IslandTrailingBlock: View {
    let content: IslandContent
    /// In the island the words stand beside the number, not above it: the island is at most 160 points
    /// tall, and every point the top row takes is cut off the lines below.
    var inIsland = false

    var body: some View {
        Group {
            if inIsland {
                // With the hours the number needs the room of the words: it went over to a second line
                // ("1:29:5", "5"). The words give way, never the number.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) { words.fixedSize(); number }
                    number
                }
            } else {
                VStack(alignment: .trailing, spacing: 2) { words; IslandClock(content: content, big: true) }
            }
        }
        .padding(.trailing, 4)
    }

    @ViewBuilder
    private var words: some View {
        if content.style.captions {
            Text(content.over ? "Завершено" : content.running ? "Конец через" : content.counts ? "Начало через" : "Начало")
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    /// A counting text takes all the width it is offered: an unseen number gives it its own.
    @ViewBuilder
    private var number: some View {
        if content.over { IslandClock(content: content, big: true) }
        else {
            Text(verbatim: content.clockEnd.timeIntervalSinceNow >= 36_000 ? "00:00:00" : content.clockEnd.timeIntervalSinceNow >= 3600 ? "0:00:00" : "00:00")
                .font(.title3.monospacedDigit().weight(.semibold)).lineLimit(1).opacity(0).fixedSize().accessibilityHidden(true)
                .overlay(alignment: .trailing) { IslandClock(content: content, big: true).lineLimit(1) }
        }
    }
}

/// "Skip": this one time the event is not followed any more (no island, no alert). In the wide island it
/// stands in the top row where the calendar's symbol was, in the calendar's colour, so it takes no
/// height from the lines below.
struct IslandSkipButton: View {
    let content: IslandContent

    var body: some View {
        if content.over {
            Image(systemName: "calendar").font(.title2).foregroundStyle(content.tint)
        } else if let id = content.eventID {
            Button(intent: SkipEventIntent(eventID: id)) { face }.buttonStyle(.plain)
        } else {
            face
        }
    }

    private var face: some View {
        Label("Пропустить", systemImage: "forward.end.fill")
            .labelStyle(.titleAndIcon)
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundStyle(content.tint)
            .padding(.horizontal, 10)
            .frame(minHeight: 30)
            .background(content.tint.opacity(0.25), in: Capsule())
            // The whole capsule takes the touch, not the words alone.
            .contentShape(Capsule())
    }
}

// MARK: A reminder, or an event's alert

/// How a press shows at once, before the app has answered: a toggle is drawn by the system in its
/// other state the moment it is touched; a button is not.
private struct PressedCapsule: ToggleStyle {
    let tint: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.monospacedDigit().weight(.semibold))
            .lineLimit(1).minimumScaleFactor(0.7)
            .foregroundStyle(configuration.isOn ? Color.black : Color.primary)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(configuration.isOn ? AnyShapeStyle(tint) : AnyShapeStyle(Color.gray.opacity(0.28)), in: Capsule())
            // A finger's height: a touch beside a button opens the app instead.
            .padding(.vertical, 4)
            .contentShape(Rectangle())
    }
}

private struct PressedBox: ToggleStyle {
    let tint: Color
    func makeBody(configuration: Configuration) -> some View {
        Image(systemName: configuration.isOn ? "circle.inset.filled" : "circle")
            .font(.system(size: 26, weight: .regular)).foregroundStyle(tint)
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }
}

/// The reminder's round box, as in the calendar and the lists: a tap ticks it off.
struct IslandRoundBox: View {
    let content: IslandContent
    var body: some View {
        Toggle(isOn: false, intent: ShortIslandIntent(eventID: content.eventID ?? "", minutes: 0)) { Text("Выполнено") }
            .toggleStyle(PressedBox(tint: content.tint))
            .accessibilityLabel(Text("Выполнено"))
    }
}

/// "Snooze": the wheel in the app.
struct IslandWheelLink: View {
    let content: IslandContent
    private var wheel: URL {
        var c = URLComponents()
        c.scheme = "gryonixmail"; c.host = "snooze"
        c.queryItems = [URLQueryItem(name: "id", value: content.eventID ?? "")]
        return c.url ?? URL(string: "gryonixmail://snooze")!
    }
    var body: some View {
        Link(destination: wheel) {
            Label("Отложить", systemImage: "timer").labelStyle(.titleAndIcon)
                .font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                .foregroundStyle(content.tint)
                .padding(.horizontal, 11).frame(minHeight: 32)
                .background(content.tint.opacity(0.28), in: Capsule())
                .contentShape(Capsule())
        }
    }
}

/// The top left of the wide island: the list's symbol, or the time left to the event.
struct ShortIslandLeading: View {
    let content: IslandContent
    var body: some View {
        if content.isReminder || content.allDay {
            Image(systemName: content.isReminder ? "checklist" : "calendar").font(.title3).foregroundStyle(content.tint).frame(minHeight: 32)
        } else {
            HStack(spacing: 8) {
                // The calendar's symbol here too, as the list's on a reminder.
                Image(systemName: "calendar").font(.title3).foregroundStyle(content.tint)
                // A counting text fills the width it is given: here its number stands at the left edge.
                Text(timerInterval: Date.now...content.clockEnd, countsDown: true, showsHours: true)
                    .font(.title3.monospacedDigit().weight(.semibold))
                    .multilineTextAlignment(.leading).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 32)
        }
    }
}

/// What rings, and when to ring again. Everything fits the island's 160 points: one line of details.
struct ShortIslandBody: View {
    let content: IslandContent
    var inIsland = false

    private var details: String {
        var out: [String] = []
        if !content.isReminder && !content.allDay { out.append(content.start.formatted(date: .omitted, time: .shortened)) }
        out += [content.place, content.calendar]
        return out.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                // The circle itself, not its larger touch area, stands at the edge of the buttons below.
                if content.isReminder { IslandRoundBox(content: content).padding(.leading, -7) }
                else { Capsule().fill(content.tint).frame(width: 4, height: 36).padding(.horizontal, 6) }
                // A title too long for one line (several rings of one minute) takes the details' line too.
                ViewThatFits(in: .horizontal) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(content.title).font(.headline).lineLimit(1).fixedSize()
                        if !details.isEmpty { Text(details).font(.footnote.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1) }
                    }
                    Text(content.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                }
            }
            // The box and its words at the left edge, under the symbol.
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            HStack(spacing: 6) {
                ForEach(ShortIsland.choices, id: \.self) { m in
                    Toggle(isOn: false, intent: ShortIslandIntent(eventID: content.eventID ?? "", minutes: m)) { Text(ShortIsland.text(minutes: m)) }
                        .toggleStyle(PressedCapsule(tint: content.tint))
                }
            }
        }
        .padding(.horizontal, inIsland ? 4 : 0).padding(.bottom, inIsland ? 4 : 0)
    }
}

/// The Lock Screen card.
struct ShortIslandBanner: View {
    let content: IslandContent
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                ShortIslandLeading(content: content)
                Spacer(minLength: 8)
                IslandWheelLink(content: content)
            }
            ShortIslandBody(content: content)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

/// A side of a reminder's small island: the list symbol, and the time it is due.
struct ReminderCompactSide: View {
    let content: IslandContent
    let edge: HorizontalAlignment

    private var symbol: some View { Image(systemName: "checklist").foregroundStyle(content.tint) }
    private var time: some View {
        Text(content.start, format: .dateTime.hour().minute()).font(.caption.monospacedDigit().weight(.semibold)).lineLimit(1)
    }

    var body: some View {
        if edge == .leading { IslandEvenSide(edge: edge) { symbol } other: { time } }
        else { IslandEvenSide(edge: edge) { time } other: { symbol } }
    }
}

/// One side of a small island, as wide as the wider of the two sides. The system puts each side right
/// against the camera and draws the island around them, so sides of different widths push the whole
/// island off the middle of the screen.
struct IslandEvenSide<Own: View, Other: View>: View {
    /// Which edge of the island this side touches: `.leading` or `.trailing`.
    let edge: HorizontalAlignment
    @ViewBuilder let own: Own
    /// The other side: only measured, never seen or read out.
    @ViewBuilder let other: Other

    var body: some View {
        ZStack(alignment: Alignment(horizontal: edge, vertical: .center)) {
            other.hidden().accessibilityHidden(true)
            own
        }
    }
}

/// The two sides of the small island of an event, equally wide.
struct IslandCompactSide: View {
    let content: IslandContent
    let edge: HorizontalAlignment

    var body: some View {
        if edge == .leading {
            IslandEvenSide(edge: edge) { IslandCompactLeading(content: content) } other: { IslandCompactTrailing(content: content) }
        } else {
            IslandEvenSide(edge: edge) { IslandCompactTrailing(content: content) } other: { IslandCompactLeading(content: content) }
        }
    }
}

/// The left of the small island, and the only side of the smallest one.
struct IslandCompactLeading: View {
    let content: IslandContent

    var body: some View {
        switch content.style.leading {
        case .icon:
            Image(systemName: "calendar").foregroundStyle(content.tint)
        case .dot:
            Circle().fill(content.tint).frame(width: 12, height: 12)
        case .letters:
            Text(String(content.title.trimmingCharacters(in: .whitespaces).prefix(2)))
                .font(.caption.weight(.bold)).foregroundStyle(content.tint).lineLimit(1)
        }
    }
}

/// The right of the small island.
struct IslandCompactTrailing: View {
    let content: IslandContent

    var body: some View {
        switch content.style.trailing {
        case .countdown:
            IslandClock(content: content, big: false)
        case .startTime:
            Text(content.start, format: .dateTime.hour().minute())
                .font(.caption.monospacedDigit().weight(.semibold))
        case .nothing:
            EmptyView()
        }
    }
}

/// The lines of the wide island and of the Lock Screen card, in the order the person chose, each
/// as long as it needs to be (up to the number of lines they allowed).
struct IslandLines: View {
    let content: IslandContent
    /// In the island itself: the lines are fitted into the room the island has (see `IslandFit`), and
    /// the rounded corners need a little room at the sides.
    var inIsland = false

    var body: some View {
        let fit = inIsland ? IslandFit(content) : nil
        let fields = fit?.fields ?? content.style.shown
        // The calendar's symbol before the lines, as the box before a reminder. Beside
        // "Skip" it left the button too little room for its word in most languages.
        HStack(alignment: .top, spacing: IslandFit.symbolGap) {
            // Over, that symbol already stands in the place of "Skip".
            if inIsland && !content.over {
                Image(systemName: "calendar").font(.title3).foregroundStyle(content.tint).frame(width: IslandFit.symbolWidth)
            }
            texts(fields, fit)
        }
        .padding(.leading, 4).padding(.trailing, inIsland ? 12 : 4)
        .padding(.bottom, inIsland ? IslandFit.bottomInset : 0)
    }

    private func texts(_ fields: [IslandStyle.Field], _ fit: IslandFit?) -> some View {
        VStack(alignment: .leading, spacing: IslandFit.spacing) {
            ForEach(fields, id: \.self) { field in
                line(field, lines: fit?.lines[field])
            }
            if fit?.progress ?? (content.style.progress && content.running) {
                ProgressView(timerInterval: content.start...max(content.end, content.start.addingTimeInterval(1)), countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
                    .tint(content.tint)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// `lines`: how many the island leaves for it; nil on the Lock Screen (what the person chose).
    @ViewBuilder
    private func line(_ field: IslandStyle.Field, lines: Int?) -> some View {
        let style = content.style
        switch field {
        case .title:
            if !content.title.isEmpty {
                Text(content.title).font(.headline).lineLimit(lines ?? style.titleLines).fixedSize(horizontal: false, vertical: true)
            }
        case .time:
            Text("\(content.start, format: .dateTime.hour().minute())–\(content.end, format: .dateTime.hour().minute())")
                .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
        case .place:
            if !content.place.isEmpty {
                iconLine("mappin.and.ellipse", content.place, lines: lines ?? style.placeLines)
            }
        case .notes:
            if !content.notes.isEmpty {
                iconLine("note.text", content.notes, lines: lines ?? style.notesLines)
            }
        case .calendar:
            if !content.calendar.isEmpty {
                Text(content.calendar).font(.caption).foregroundStyle(content.tint).lineLimit(1)
            }
        }
    }
}

extension IslandLines {
    /// A line of text with a small symbol in front, the symbol the same size on every line.
    fileprivate func iconLine(_ symbol: String, _ text: String, lines: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).font(.caption).foregroundStyle(content.tint).frame(width: 16)
            Text(text).font(.footnote).lineLimit(lines).truncationMode(.tail).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The wide island is never taller than 160 points; what does not fit is cut off at its bottom edge,
/// half a line showing under a black band. So before drawing, the lines are given room the way a
/// person would: every line first gets one row (a line that does not fit even so is left out), then
/// the rows that are left go, in the person's order, to the lines whose text needs more, never more
/// than they allowed.
struct IslandFit {
    /// The height the lines may take below the top row (icon and number): the island's 160 points
    /// less the top row and the system's margins, measured on the simulator.
    static let budget: CGFloat = 100
    static let spacing: CGFloat = 2
    static let bottomInset: CGFloat = 4
    /// The text's width in the island, a little narrower than the narrowest phone with an island
    /// gives it, so a line is never counted shorter than it is drawn.
    static let textWidth: CGFloat = 308 - symbolWidth - symbolGap
    static let symbolWidth: CGFloat = 24
    static let symbolGap: CGFloat = 8

    var fields: [IslandStyle.Field] = []
    var lines: [IslandStyle.Field: Int] = [:]
    var progress = false

    init(_ content: IslandContent) {
        let style = content.style
        let present = style.shown.filter { !Self.text(of: $0, in: content).isEmpty }
        var left = Self.budget
        let wantsProgress = style.progress && content.running
        if wantsProgress { left -= Self.progressHeight + Self.spacing }
        for field in present {
            let row = Self.rowHeight(field) + (fields.isEmpty ? 0 : Self.spacing)
            guard row <= left else { break }
            fields.append(field)
            lines[field] = 1
            left -= row
        }
        progress = wantsProgress
        for field in fields {
            let need = min(Self.linesNeeded(field, in: content), Self.allowed(field, style))
            while lines[field, default: 1] < need, Self.rowHeight(field) <= left {
                lines[field, default: 1] += 1
                left -= Self.rowHeight(field)
            }
        }
    }

    private static var progressHeight: CGFloat { 6 }

    private static func font(_ field: IslandStyle.Field) -> UIFont {
        switch field {
        case .title: UIFont.preferredFont(forTextStyle: .headline)
        case .calendar: UIFont.preferredFont(forTextStyle: .caption1)
        default: UIFont.preferredFont(forTextStyle: .footnote)
        }
    }

    static func rowHeight(_ field: IslandStyle.Field) -> CGFloat { ceil(font(field).lineHeight) }

    static func allowed(_ field: IslandStyle.Field, _ style: IslandStyle) -> Int {
        switch field {
        case .title: style.titleLines
        case .place: style.placeLines
        case .notes: style.notesLines
        default: 1
        }
    }

    static func text(of field: IslandStyle.Field, in content: IslandContent) -> String {
        switch field {
        case .title: content.title
        case .time: "–"
        case .place: content.place
        case .notes: content.notes
        case .calendar: content.calendar
        }
    }

    /// How many rows the text takes at the island's width (the place and the notes have a symbol in front).
    static func linesNeeded(_ field: IslandStyle.Field, in content: IslandContent, width room: CGFloat = textWidth) -> Int {
        let width = room - (field == .place || field == .notes ? 22 : 0)
        let box = (text(of: field, in: content) as NSString).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin],
            attributes: [.font: font(field)], context: nil)
        return max(1, Int(ceil(box.height / font(field).lineHeight - 0.01)))
    }
}

/// The Lock Screen card. Every text has the card's whole width: the clock stands on the line of the
/// hours, "Skip" at the bottom beside the progress bar, so nothing is cut to half a line.
struct IslandBanner: View {
    let content: IslandContent

    var body: some View {
        let fit = BannerFit(content)
        HStack(alignment: .top, spacing: BannerFit.barGap) {
            RoundedRectangle(cornerRadius: 2).fill(content.tint).frame(width: BannerFit.bar)
            VStack(alignment: .leading, spacing: BannerFit.spacing) {
                if let first = fit.texts.first, first == .title { line(first, fit) }
                clockRow
                ForEach(fit.texts.filter { $0 != .title || fit.texts.first != .title }, id: \.self) { line($0, fit) }
                if !content.over { footer(fit) }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, BannerFit.sidePadding)
        .padding(.vertical, BannerFit.edgePadding)
    }

    /// The hours, and what is left on the right.
    private var clockRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if content.style.shown.contains(.time) {
                Text("\(content.start, format: .dateTime.hour().minute())–\(content.end, format: .dateTime.hour().minute())")
                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            }
            Spacer(minLength: 4)
            if content.style.captions {
                Text(content.over ? "Завершено" : content.running ? "Конец через" : content.counts ? "Начало через" : "Начало")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
            }
            // A counting text takes all the width it is offered: an unseen number gives it its own.
            Text(verbatim: content.clockEnd.timeIntervalSinceNow >= 3600 ? "00:00:00" : "00:00")
                .font(.title3.monospacedDigit().weight(.semibold)).opacity(0).fixedSize()
                .overlay(alignment: .trailing) { IslandClock(content: content, big: true).lineLimit(1) }
        }
    }

    /// The calendar's name over the progress bar, and the button.
    private func footer(_ fit: BannerFit) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if fit.calendar {
                    Text(content.calendar).font(.caption).foregroundStyle(content.tint).lineLimit(1)
                }
                if fit.progress {
                    ProgressView(timerInterval: content.start...max(content.end, content.start.addingTimeInterval(1)), countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
                        .tint(content.tint)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            IslandSkipButton(content: content).fixedSize()
        }
        .padding(.top, 2)
    }

    @ViewBuilder
    private func line(_ field: IslandStyle.Field, _ fit: BannerFit) -> some View {
        let lines = fit.lines[field] ?? 1
        switch field {
        case .title: Text(content.title).font(.headline).lineLimit(lines).minimumScaleFactor(BannerFit.shrink)
        case .place: symbolLine("mappin.and.ellipse", content.place, lines)
        case .notes: symbolLine("note.text", content.notes, lines)
        case .time, .calendar: EmptyView()
        }
    }

    private func symbolLine(_ symbol: String, _ text: String, _ lines: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).font(.caption).foregroundStyle(content.tint).frame(width: 16)
            Text(text).font(.footnote).lineLimit(lines).minimumScaleFactor(BannerFit.shrink)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// How many rows each text of the Lock Screen card gets. The system cuts a card off at 160 points, so
/// each text first has one row, and the room that is left goes to those that need more: one row at a
/// time in turn, so a long address does not take everything from the notes.
struct BannerFit {
    static let bar: CGFloat = 4
    static let barGap: CGFloat = 10
    static let spacing: CGFloat = 2
    static let sidePadding: CGFloat = 14
    static let edgePadding: CGFloat = 10
    /// A text a little too long for its rows is drawn this much smaller before it is cut.
    static let shrink: CGFloat = 0.82
    private static let height: CGFloat = 160 - 2 * edgePadding
    /// The card on the narrowest iPhone; on a wider one the texts only need fewer rows.
    private static let width: CGFloat = 345 - 2 * sidePadding - bar - barGap

    /// The title, the place and the notes, those there are, in the person's order.
    var texts: [IslandStyle.Field] = []
    var lines: [IslandStyle.Field: Int] = [:]
    var calendar = false
    var progress = false

    init(_ content: IslandContent) {
        let style = content.style
        texts = style.shown.filter { $0 != .time && $0 != .calendar && !IslandFit.text(of: $0, in: content).isEmpty }
        calendar = style.shown.contains(.calendar) && !content.calendar.isEmpty
        progress = style.progress && content.running
        for f in texts { lines[f] = 1 }

        // The row of the clock, and the button's (30 points and the 2 over it).
        var left = Self.height - ceil(UIFont.preferredFont(forTextStyle: .title3).lineHeight)
        if !content.over { left -= 32 + Self.spacing }
        for f in texts { left -= IslandFit.rowHeight(f) + Self.spacing }
        var growing = texts
        while !growing.isEmpty {
            for f in growing {
                // A title that fits on one row a little smaller stays on it: the row goes to the others.
                let room = f == .title ? Self.width / Self.shrink : Self.width
                let need = min(IslandFit.linesNeeded(f, in: content, width: room), IslandFit.allowed(f, style))
                if lines[f, default: 1] < need, IslandFit.rowHeight(f) <= left {
                    lines[f, default: 1] += 1
                    left -= IslandFit.rowHeight(f)
                } else {
                    growing.removeAll { $0 == f }
                }
            }
        }
    }
}

/// The small and the wide island drawn with the real views, black, as they look on the phone.
struct IslandPreview: View {
    let content: IslandContent

    var body: some View {
        VStack(spacing: 18) {
            compact
            expanded
        }
        .frame(maxWidth: .infinity)
        .environment(\.colorScheme, .dark)
    }

    private var compact: some View {
        HStack(spacing: 0) {
            IslandCompactSide(content: content, edge: .leading)
            Spacer(minLength: 134)
            IslandCompactSide(content: content, edge: .trailing)
        }
        .padding(.horizontal, 10)
        .frame(height: 37)
        .background(Capsule().fill(Color.black))
        .fixedSize()
    }

    private var expanded: some View {
        VStack(spacing: 8) {
            HStack(alignment: .center) {
                IslandSkipButton(content: content).padding(.leading, 4)
                Spacer(minLength: 8)
                IslandTrailingBlock(content: content, inIsland: true)
            }
            IslandLines(content: content, inIsland: true)
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 14)
        // As tall as the real island can be, and cut the same way, so the preview never promises more.
        .frame(maxHeight: 160, alignment: .top)
        .clipped()
        .background(RoundedRectangle(cornerRadius: 44, style: .continuous).fill(Color.black))
        .padding(.horizontal, 12)
    }
}
#endif
