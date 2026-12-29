import SwiftUI
import WidgetKit

/// The newest letters of all inboxes and how many are unread. A tap on one opens it.
struct InboxEntry: TimelineEntry {
    let date: Date
    let inbox: SharedInbox
}

struct InboxProvider: TimelineProvider {
    /// Made-up letters for the gallery.
    private static var sample: SharedInbox {
        func l(_ n: Int, _ who: String, _ what: String, _ text: String, _ min: Double, seen: Bool = false, vip: Bool = false) -> SharedInbox.Letter {
            .init(acct: "", mailbox: "", uid: n, sender: who, subject: what, preview: text, date: .now.addingTimeInterval(-min * 60), seen: seen, vip: vip)
        }
        return SharedInbox(unread: 2, letters: [
            l(1, "Anna Keller", "Design review", "Could we move it to 14:00?", 4, vip: true),
            l(2, "Tom Berger", "Game night", "Friday at seven, will you come?", 38),
            l(3, "Peter Collins", "Slides", "Here they are.", 95, seen: true),
        ])
    }

    func placeholder(in context: Context) -> InboxEntry { InboxEntry(date: .now, inbox: Self.sample) }
    func getSnapshot(in context: Context, completion: @escaping (InboxEntry) -> Void) {
        let have = SharedInbox.load()
        completion(InboxEntry(date: .now, inbox: context.isPreview && have.letters.isEmpty ? Self.sample : have))
    }
    /// The app says when something changed; midnight turns "10:32" into "Yesterday".
    func getTimeline(in context: Context, completion: @escaping (Timeline<InboxEntry>) -> Void) {
        let midnight = Calendar.current.startOfDay(for: .now.addingTimeInterval(86_400))
        completion(Timeline(entries: [InboxEntry(date: .now, inbox: SharedInbox.load())], policy: .after(midnight)))
    }
}

private struct LetterRow: View {
    let letter: SharedInbox.Letter
    var lines: Int

    private var when: String {
        Calendar.current.isDateInToday(letter.date) ? letter.date.formatted(date: .omitted, time: .shortened)
            : letter.date.formatted(.dateTime.day().month(.abbreviated))
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle().fill(letter.seen ? Color.clear : Color.accentColor).frame(width: 7, height: 7).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 3) {
                    if letter.vip { Image(systemName: "star.fill").font(.system(size: 9)).foregroundStyle(.yellow) }
                    Text(letter.sender).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 4)
                    if lines > 0 { Text(when).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).fixedSize() }
                }
                Text(letter.subject.isEmpty ? String(localized: "Без темы") : letter.subject).font(.system(size: 13)).lineLimit(1)
                if lines > 1, !letter.preview.isEmpty { Text(letter.preview).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1) }
            }
        }
    }
}

struct InboxWidgetView: View {
    let entry: InboxEntry
    @Environment(\.widgetFamily) private var family

    private var count: Int { family == .systemLarge ? 6 : family == .systemMedium ? 3 : 2 }

    var body: some View {
        switch family {
        #if os(iOS)
        case .accessoryCircular:
            VStack(spacing: 0) {
                Image(systemName: "envelope.fill").font(.system(size: 15))
                Text("\(entry.inbox.unread)").font(.system(.title3, design: .rounded).weight(.semibold)).minimumScaleFactor(0.6)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Входящие"))
            .accessibilityValue(Text("\(entry.inbox.unread)"))
            .lockScreen()
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 1) {
                if let l = entry.inbox.letters.first {
                    HStack(spacing: 3) {
                        Image(systemName: "envelope.fill").font(.caption2)
                        Text(l.sender).font(.caption.weight(.semibold)).lineLimit(1)
                    }
                    Text(l.subject.isEmpty ? String(localized: "Без темы") : l.subject).font(.caption2).lineLimit(1)
                    if !l.preview.isEmpty { Text(l.preview).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                } else {
                    Label("Писем нет", systemImage: "envelope").font(.caption)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .lockScreen(entry.inbox.letters.first?.url)
        #endif
        default: tray
        }
    }

    private var tray: some View {
        let letters = entry.inbox.letters.prefix(count)
        return VStack(alignment: .leading, spacing: family == .systemLarge ? 9 : 5) {
            HStack(spacing: 5) {
                Image(systemName: "tray.fill").foregroundStyle(.tint)
                Text("Входящие").font(.system(size: 14, weight: .bold)).lineLimit(1)
                Spacer(minLength: 2)
                if entry.inbox.unread > 0 { Text("\(entry.inbox.unread)").font(.system(size: 14, weight: .bold).monospacedDigit()).foregroundStyle(.tint) }
            }
            if letters.isEmpty {
                Text("Писем нет").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ForEach(Array(letters.enumerated()), id: \.offset) { _, letter in
                    let row = LetterRow(letter: letter, lines: family == .systemSmall ? 0 : family == .systemMedium ? 1 : 2)
                    if family != .systemSmall, let url = letter.url { Link(destination: url) { row } } else { row }
                }
                Spacer(minLength: 0)
            }
        }
        .privacySensitive()
        .widgetURL(family == .systemSmall ? letters.first?.url ?? SharedInbox.link : SharedInbox.link)
        .containerBackground(.background, for: .widget)
    }
}

#if os(iOS)
private extension View {
    func lockScreen(_ link: URL? = nil) -> some View {
        privacySensitive().widgetURL(link ?? SharedInbox.link).containerBackground(.clear, for: .widget)
    }
}
#endif

struct InboxWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SharedInbox.widgetKind, provider: InboxProvider()) { InboxWidgetView(entry: $0) }
            .configurationDisplayName("Входящие")
            .description("Новые письма всех ящиков.")
            #if os(iOS)
            .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryCircular, .accessoryRectangular])
            #else
            .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
            #endif
    }
}
