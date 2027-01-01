#if os(iOS)
import ActivityKit
import AlarmKit
import SwiftUI
import WidgetKit

/// An urgent reminder that was snoozed, until it rings again: the list's symbol, what it is, the time left.
/// The ringing itself is drawn by the system, with the symbol and words the app gave it (`UrgentAlarms`).
@available(iOS 26.0, *)
struct UrgentAlarmActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AlarmAttributes<UrgentReminderMeta>.self) { context in
            let a = UrgentAlarmContent(context.attributes, context.state)
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    UrgentAlarmSymbol(content: a, size: 40)
                    UrgentAlarmWords(content: a)
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 0) {
                        UrgentAlarmCaption(content: a)
                        UrgentAlarmClock(content: a).font(.system(size: 28, weight: .semibold, design: .rounded).monospacedDigit())
                    }
                }
                UrgentAlarmButtons(content: a)
            }
            .padding(16)
            .activityBackgroundTint(.black.opacity(0.35))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let a = UrgentAlarmContent(context.attributes, context.state)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { UrgentAlarmSymbol(content: a, size: 36).padding(.leading, 4) }
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 0) {
                        UrgentAlarmCaption(content: a)
                        UrgentAlarmClock(content: a).font(.title2.monospacedDigit().weight(.semibold))
                    }
                    .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        UrgentAlarmWords(content: a)
                        UrgentAlarmButtons(content: a)
                    }
                    .padding(.horizontal, 4).padding(.bottom, 4)
                }
            } compactLeading: {
                Image(systemName: "alarm.fill").foregroundStyle(a.tint)
            } compactTrailing: {
                UrgentAlarmClock(content: a).font(.caption.monospacedDigit().weight(.semibold)).frame(maxWidth: 44)
            } minimal: {
                Image(systemName: "alarm.fill").foregroundStyle(a.tint)
            }
            .keylineTint(a.tint)
        }
    }
}

@available(iOS 26.0, *)
private struct UrgentAlarmContent {
    let id: String
    let meta: UrgentReminderMeta
    let tint: Color
    /// When it rings again; nil while it rings.
    let fires: Date?

    init(_ a: AlarmAttributes<UrgentReminderMeta>, _ state: AlarmPresentationState) {
        id = state.alarmID.uuidString
        meta = a.metadata ?? UrgentReminderMeta()
        tint = a.tintColor
        if case .countdown(let c) = state.mode { fires = c.fireDate } else { fires = nil }
    }
}

@available(iOS 26.0, *)
private struct UrgentAlarmSymbol: View {
    let content: UrgentAlarmContent
    let size: CGFloat
    var body: some View {
        Image(systemName: content.meta.symbol)
            .font(.system(size: size * 0.48, weight: .semibold)).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(content.tint, in: Circle())
            .accessibilityHidden(true)
    }
}

@available(iOS 26.0, *)
private struct UrgentAlarmWords: View {
    let content: UrgentAlarmContent
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(content.meta.title).font(.headline).lineLimit(1)
            HStack(spacing: 4) {
                Image(systemName: "alarm.fill").imageScale(.small)
                Text("Срочно")
                if !content.meta.list.isEmpty { Text(verbatim: "· \(content.meta.list)") }
            }
            .font(.footnote).foregroundStyle(content.tint).lineLimit(1)
        }
    }
}

@available(iOS 26.0, *)
private struct UrgentAlarmCaption: View {
    let content: UrgentAlarmContent
    var body: some View {
        if content.fires != nil { Text("Звонит снова через").font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8) }
    }
}

@available(iOS 26.0, *)
private struct UrgentAlarmClock: View {
    let content: UrgentAlarmContent
    var body: some View {
        if let fires = content.fires {
            // A counting text takes all the width there is: only as much as its number needs, or the title is cut.
            Text(verbatim: "00:00").lineLimit(1).fixedSize().hidden().overlay(alignment: .trailing) {
                Text(timerInterval: Date.now...max(fires, .now.addingTimeInterval(1)), countsDown: true, showsHours: true)
                    .multilineTextAlignment(.trailing).lineLimit(1)
            }
        } else {
            Image(systemName: "bell.and.waves.left.and.right.fill").foregroundStyle(content.tint)
        }
    }
}

@available(iOS 26.0, *)
private struct UrgentAlarmButtons: View {
    let content: UrgentAlarmContent
    var body: some View {
        HStack(spacing: 8) {
            Button(intent: ShortIslandIntent(eventID: content.meta.eventID, minutes: 0)) {
                face("Выполнено", "checkmark.circle.fill", content.tint.opacity(0.35))
            }
            Button(intent: StopUrgentAlarmIntent(alarmID: content.id)) {
                face("Остановить", "stop.circle.fill", .gray.opacity(0.3))
            }
        }
        .buttonStyle(.plain)
    }

    private func face(_ words: LocalizedStringKey, _ symbol: String, _ back: Color) -> some View {
        Label(words, systemImage: symbol).labelStyle(.titleAndIcon)
            .font(.footnote.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(back, in: Capsule())
            .contentShape(Capsule())
    }
}
#endif
