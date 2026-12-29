#if os(iOS)
import ActivityKit
import SwiftUI
import WidgetKit

/// New mail on the Dynamic Island and the Lock Screen: the mail symbol, who wrote, the subject and
/// the start of the text. It opens by itself when the letter comes (the relay starts it with an
/// alert) and goes away after a few seconds; a tap opens the letter.
struct MailLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MailIslandAttributes.self) { context in
            MailBanner(a: context.attributes, summary: context.state.summary)
                .widgetURL(mailURL(context.attributes))
                .activityBackgroundTint(.black.opacity(0.35))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let a = context.attributes
            // Drawn: from here on a notification about this letter is a silent one, whoever sends it.
            let _ = IslandSeen.mark(acct: a.acct, mailbox: a.mailbox, uid: a.uid, count: a.count ?? 1)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "envelope.fill").font(.title2).foregroundStyle(mailTint(a)).padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    MailLines(a: a, summary: context.state.summary, inIsland: true)
                }
            } compactLeading: {
                MailGlyph(a: a)
            } compactTrailing: {
                // Nothing to see beside the envelope: it says "mail" by itself. The empty side is as wide
                // as the envelope, so that the island stands in the middle.
                MailGlyph(a: a).hidden().accessibilityHidden(true)
            } minimal: {
                MailGlyph(a: a)
            }
            .keylineTint(mailTint(a))
            .widgetURL(mailURL(a))
        }
    }
}

/// The envelope of the small island. The system crops a bare symbol there to a square, and an envelope
/// is wider than tall: it is fitted into a frame of its own.
private struct MailGlyph: View {
    let a: MailIslandAttributes

    var body: some View {
        Image(systemName: "envelope.fill").resizable().scaledToFit()
            .foregroundStyle(mailTint(a))
            .frame(width: 20, height: 15)
    }
}

private func mailTint(_ a: MailIslandAttributes) -> Color {
    Color(red: Double((a.rgb >> 16) & 0xFF) / 255, green: Double((a.rgb >> 8) & 0xFF) / 255, blue: Double(a.rgb & 0xFF) / 255)
}

/// Touching the island opens the letter it shows (the app answers `gryonixmail://message`).
private func mailURL(_ a: MailIslandAttributes) -> URL? {
    var parts = URLComponents()
    parts.scheme = "gryonixmail"
    parts.host = "message"
    parts.queryItems = [
        URLQueryItem(name: "acct", value: a.acct), URLQueryItem(name: "mailbox", value: a.mailbox),
        URLQueryItem(name: "uid", value: String(a.uid)),
        // What finds the letter when the relay's number is not the app's.
        URLQueryItem(name: "subj", value: a.subject), URLQueryItem(name: "from", value: a.sender),
    ]
    return parts.url
}

/// The three lines: who, the subject, the start of the text.
private struct MailLines: View {
    let a: MailIslandAttributes
    var summary: String? = nil
    /// The island is at most 160 points tall and cuts off what is below: one row for the subject and
    /// two for the text there, so nothing ends half-drawn under its edge.
    var inIsland = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(a.sender).font(.headline).lineLimit(1)
                if let n = a.count, n > 1 {
                    Text("+\(n - 1)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
            }
            Text(a.subject.isEmpty ? "—" : a.subject).font(.subheadline).lineLimit(inIsland ? 1 : 2)
            if let summary, !summary.isEmpty {
                Label { Text(summary).font(.footnote).lineLimit(inIsland ? 2 : 3) } icon: { Image(systemName: "sparkles").font(.caption) }
                    .foregroundStyle(.secondary)
            } else if !a.preview.isEmpty {
                Text(a.preview).font(.footnote).foregroundStyle(.secondary).lineLimit(inIsland ? 2 : 3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, inIsland ? 12 : 0)
        .padding(.bottom, inIsland ? 4 : 0)
    }
}

/// The Lock Screen card.
private struct MailBanner: View {
    let a: MailIslandAttributes
    var summary: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "envelope.fill").font(.title2).foregroundStyle(mailTint(a))
            VStack(alignment: .leading, spacing: 3) {
                MailLines(a: a, summary: summary)
                Text(a.account).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
        .padding(14)
    }
}
#endif
