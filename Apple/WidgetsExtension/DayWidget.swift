import SwiftUI
import WidgetKit

/// "My Day": what is left of today's events and reminders, and the letters that wait for an answer. A touch on one
/// opens it, beside them the same page in the app.
struct DayEntry: TimelineEntry {
    let date: Date
    let calendar: CalendarEntry
    let inbox: SharedInbox
}

struct DayProvider: TimelineProvider {
    private static var sample: DayEntry {
        let c = CalendarData.sample
        let l = SharedInbox.Letter(acct: "", mailbox: "", uid: 1, sender: "Anna Keller", subject: "Design review", preview: "Could we move it to 14:00?", date: .now, seen: true, vip: false)
        return DayEntry(date: c.date, calendar: c, inbox: SharedInbox(unread: 2, letters: [l], waiting: [l]))
    }

    private func now() -> [DayEntry] {
        let inbox = SharedInbox.load()
        return CalendarData.timeline(days: 1).entries.map { DayEntry(date: $0.date, calendar: $0, inbox: inbox) }
    }

    func placeholder(in context: Context) -> DayEntry { Self.sample }
    func getSnapshot(in context: Context, completion: @escaping (DayEntry) -> Void) { completion(context.isPreview ? Self.sample : now().first ?? Self.sample) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<DayEntry>) -> Void) {
        completion(Timeline(entries: now(), policy: .after(.now.addingTimeInterval(30 * 60))))
    }
}

struct DayWidgetView: View {
    let entry: DayEntry
    @Environment(\.widgetFamily) private var family

    private var waiting: [SharedInbox.Letter] { entry.inbox.waiting ?? [] }
    private var events: [WidgetEvent] { eventsLeft(entry.calendar).filter { !$0.isDone } }

    var body: some View {
        Group {
            switch family {
            case .systemSmall:
                VStack(alignment: .leading, spacing: 4) {
                    DayHeader(date: entry.date, size: 28)
                    lines(waiting.isEmpty ? 2 : 1)
                    Spacer(minLength: 0)
                    if !waiting.isEmpty { count }
                }
            case .systemMedium:
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        DayHeader(date: entry.date)
                        Spacer(minLength: 0)
                        if !waiting.isEmpty { count }
                    }
                    .frame(width: 100, alignment: .leading)
                    VStack(alignment: .leading, spacing: 4) {
                        lines(3)
                        Spacer(minLength: 0)
                    }
                }
            default:
                VStack(alignment: .leading, spacing: 4) {
                    DayHeader(date: entry.date)
                    lines(waiting.isEmpty ? 5 : 3)
                    if !waiting.isEmpty {
                        Text("Ждут вашего ответа").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary).padding(.top, 6)
                        ForEach(Array(waiting.prefix(2).enumerated()), id: \.offset) { _, l in
                            if let url = l.url { Link(destination: url) { letter(l) } } else { letter(l) }
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .privacySensitive()
        .widgetURL(SharedInbox.day)
        .containerBackground(.background, for: .widget)
    }

    private var count: some View {
        Label("\(waiting.count)", systemImage: "bubble.left.and.exclamationmark.bubble.right")
            .font(.system(size: 13, weight: .semibold)).foregroundStyle(.tint)
            .accessibilityLabel(Text("Ждут вашего ответа")).accessibilityValue(Text("\(waiting.count)"))
    }

    @ViewBuilder
    private func lines(_ n: Int) -> some View {
        if events.isEmpty { Text("Больше нет событий").font(.system(size: 14)).foregroundStyle(.secondary) }
        ForEach(events.prefix(n)) { e in Opens(event: e) { if e.allDay { AllDayPill(event: e) } else { EventPanel(event: e) } } }
    }

    private func letter(_ l: SharedInbox.Letter) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(l.sender).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            Text(l.subject.isEmpty ? String(localized: "Без темы") : l.subject).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

struct DayWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SharedInbox.dayKind, provider: DayProvider()) { DayWidgetView(entry: $0) }
            .configurationDisplayName("Мой день")
            .description("События, напоминания и письма, которые ждут ответа.")
            .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}
