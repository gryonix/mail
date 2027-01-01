import SwiftUI

// MARK: - Events of a day

/// The events of one day, as a list: used under the month in "List" and as a
/// sheet in the other views.
struct CalendarDayList: View {
    let day: Date
    let events: [CalEvent]
    let open: (CalEvent) -> Void

    var body: some View {
        if events.isEmpty {
            ContentUnavailableView("Нет событий", systemImage: "calendar")
                .frame(maxHeight: .infinity)
        } else {
            List(events) { e in
                Button { open(e) } label: { CalendarEventRow(event: e).grows(Grow.event(e)) }
                    .buttonStyle(.plain)
            }
            .listStyle(.plain)
        }
    }
}

/// The mark before the title of an all-day event, drawn as Apple's Calendar does: a disc of the calendar's colour
/// with the sign cut out, white by day and black at night. A reminder has its round box.
struct EventSign: View {
    let event: CalEvent
    /// Picked on the Mac: the event itself has the colour, the sign is white.
    var picked = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let color = picked ? Color.white : event.stick(dark: scheme == .dark)
        if event.isReminder { Image(systemName: event.glyph).foregroundStyle(color) } else {
            Image(systemName: event.glyph)
                .symbolRenderingMode(.palette)
                .foregroundStyle(picked ? event.color : scheme == .dark ? .black : .white, color)
        }
    }
}

struct CalendarEventRow: View {
    let event: CalEvent
    var showsDate = false

    var body: some View {
        HStack(spacing: 12) {
            if event.isReminder {
                Image(systemName: event.glyph).font(.title2).foregroundStyle(event.color)
                    .onTapGesture { event.toggleReminder() }
            } else if event.allDay {
                EventSign(event: event).font(.title2)
            } else {
                Circle().strokeBorder(event.color, lineWidth: 3).frame(width: 24, height: 24)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(event.title.isEmpty ? String(localized: "Без названия") : event.title)
                    .font(.body.weight(event.allDay ? .semibold : .regular))
                    .lineLimit(2)
                if showsDate {
                    Text(event.start, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated).year())
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .opacity(EventSkipMarks.shared.isSkipped(event) ? 0.5 : 1)
            Spacer(minLength: 8)
            if event.allDay {
                Text("весь день").font(.subheadline).foregroundStyle(.secondary)
            } else {
                Text(event.start, format: .dateTime.hour().minute()).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .overlay { EventReplyMarks(event: event, shape: RoundedRectangle(cornerRadius: 8), skipOnly: true) }
        .contentShape(Rectangle())
    }
}


/// How an invitation's answer shows on the page, as the system calendar draws it: accepted is a
/// plain event, "maybe" carries slanted stripes, declined is struck through and faded, and one
/// not answered yet is a faint fill with a dashed edge.
extension CalEvent {
    var looksStruck: Bool { cancelled || reply == .declined }
    var isReminder: Bool { reminderDone != nil }
    /// As in Apple's Calendar: a reminder lies on grey, with words in the text colour; an event on a tint of its colour.
    func fill(dark: Bool, month: Bool = false) -> Color {
        guard isReminder else { return color.eventFill(dark: dark, month: month) }
        #if os(iOS)
        return dark ? Color.white.opacity(0.22) : Color.black.opacity(0.1)
        #else
        return dark ? Color(white: 0.22) : Color(white: 0.9)
        #endif
    }
    func stick(dark: Bool) -> Color { isReminder ? color : color.eventStick(dark: dark) }
    func detail(dark: Bool) -> Color { isReminder ? ink(dark: dark) : color.eventDetail(dark: dark) }
    func ink(dark: Bool) -> Color { isReminder ? (reminderDone == true ? Color.secondary : Color.primary) : color.eventInk(dark: dark) }
    /// The mark before the title: a reminder's round box (filled once done), or the sign of an all-day event.
    var glyph: String { isReminder ? (reminderDone == true ? "circle.inset.filled" : "circle") : isBirthday ? AllDaySign.birthday : isHoliday ? AllDaySign.holiday : AllDaySign.other }

    /// Ticks the reminder off, or back on, from the calendar.
    @MainActor func toggleReminder() {
        guard let r = RemindersStore.shared.reminder(forEventID: eventID) else { return }
        Haptics.play(.tap)
        RemindersStore.shared.toggle(r)
    }
    var replyOpacity: Double { reply == .declined ? 0.5 : 1 }
    /// Over: drawn paler than what is still to come. A reminder is never "over": one
    /// ticked off has grey words, one that is late is still to be done.
    @MainActor var isPast: Bool { !isReminder && end <= EventClock.shared.now }
    @MainActor var pageOpacity: Double { replyOpacity * (isPast ? 0.5 : 1) }
    var fillOpacity: Double { awaitsReply ? 0.35 : 1 }
}

/// The moment the pages tell past events by. It moves only when an event of today ends, so the pages are
/// not drawn again every minute.
@MainActor @Observable
final class EventClock {
    static let shared = EventClock()
    private(set) var now = Date.now
    @ObservationIgnored private var waiting: Task<Void, Never>?

    /// Today's events were read, or the app came back: takes the time, and again at the next end.
    func follow(_ today: [CalEvent]) {
        let current = Date.now
        let passed = today.contains { $0.end > now && $0.end <= current } || !Calendar.current.isDate(now, inSameDayAs: current)
        if passed { now = current }
        waiting?.cancel()
        let midnight = Calendar.current.startOfDay(for: current).addingTimeInterval(86_400)
        let next = min(today.map(\.end).filter { $0 > current }.min() ?? midnight, midnight)
        waiting = Task { [weak self] in
            // Counted by the clock on the wall: asleep, the device does not lose the minutes.
            try? await Task.sleep(until: .now + .seconds(next.timeIntervalSince(current) + 0.5), clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.now = .now
            self?.follow(CalendarStore.shared.eventsOfToday)
        }
    }
}

/// The stripes of "maybe", the lines across a skipped event and the dashed edge of "not answered",
/// laid over an event's block.
struct EventReplyMarks<S: InsettableShape>: View {
    let event: CalEvent
    let shape: S
    var picked = false
    /// Where the answer to an invitation is not drawn (lists, the month's small bars).
    var skipOnly = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let skipped = EventSkipMarks.shared.isSkipped(event)
        ZStack {
            if skipped {
                // Leaning the other way than "maybe", thin and clear: the event is crossed out.
                SlantedStripes(color: picked ? .white : event.detail(dark: scheme == .dark), step: 8, line: 1.2, back: true)
                    .opacity(0.65)
                    .clipShape(shape)
            } else if event.reply == .tentative && !event.cancelled && !skipOnly {
                SlantedStripes(color: picked ? .white : event.detail(dark: scheme == .dark))
                    .opacity(picked ? 0.3 : 0.28)
                    .clipShape(shape)
            }
            if event.awaitsReply && !picked && !skipOnly {
                shape.strokeBorder(event.color, style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
            }
        }
        .allowsHitTesting(false)
    }
}

/// Lines slanting up to the right (or, `back`, down to the right) across the whole space.
struct SlantedStripes: View {
    let color: Color
    var step: CGFloat = 7
    var line: CGFloat = 2.5
    var back = false
    var body: some View {
        Canvas { context, size in
            var path = Path()
            var x = -size.height
            while x < size.width {
                path.move(to: CGPoint(x: x, y: back ? 0 : size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: back ? size.height : 0))
                x += step
            }
            context.stroke(path, with: .color(color), lineWidth: line)
        }
    }
}
