#if os(iOS)
import ActivityKit
import SwiftUI
import WidgetKit

/// "My Day" in the morning: it opens by itself, a tap opens the day.
struct DayLiveActivity: Widget {
    private static let url = URL(string: "gryonixmail://day")

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DayIslandAttributes.self) { context in
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "sun.horizon.fill").font(.title2).foregroundStyle(.orange)
                DayLines(title: context.attributes.title, lines: context.state.lines, most: 5)
            }
            .padding(14)
            .widgetURL(Self.url)
            .activityBackgroundTint(.black.opacity(0.35))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "sun.horizon.fill").font(.title2).foregroundStyle(.orange).padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    // The island is at most 160 points tall.
                    DayLines(title: context.attributes.title, lines: context.state.lines, most: 4).padding(.horizontal, 12).padding(.bottom, 4)
                }
            } compactLeading: {
                sun
            } compactTrailing: {
                if context.state.count > 0 { Text(context.state.count, format: .number).font(.callout.weight(.semibold)).monospacedDigit() } else { sun.hidden().accessibilityHidden(true) }
            } minimal: {
                sun
            }
            .keylineTint(.orange)
            .widgetURL(Self.url)
        }
    }

    private var sun: some View { Image(systemName: "sun.horizon.fill").resizable().scaledToFit().foregroundStyle(.orange).frame(width: 20, height: 16) }
}

private struct DayLines: View {
    let title: String
    let lines: [String]
    let most: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline).lineLimit(1)
            ForEach(Array(lines.prefix(most).enumerated()), id: \.offset) { Text($0.element).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
