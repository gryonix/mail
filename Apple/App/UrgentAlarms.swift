#if os(iOS)
import Foundation
import SwiftUI
import AlarmKit

/// "Urgent" reminders, as Apple's Reminders rings them since iOS 26: at their due time an alarm goes off
/// like the Clock's, full screen and loud, until it is stopped. AlarmKit does the ringing. It shows in the
/// colour of the reminder's list, with "Snooze" beside the stop; snoozed, it counts down on the island
/// (`UrgentAlarmActivity`).
@MainActor
enum UrgentAlarms {
    /// As long as the Clock's own snooze.
    private static var snooze: TimeInterval {
        #if DEBUG
        // `-debugUrgentSnooze <seconds>`: nobody waits nine minutes for a test.
        let test = UserDefaults.standard.double(forKey: "debugUrgentSnooze")
        if test > 0 { return test }
        #endif
        return 9 * 60
    }

    nonisolated private static let key = "urgentAlarms"
    /// The alarms iOS holds, by reminder id: the alarm's id, its time and its title.
    nonisolated private static var scheduled: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// Whether an alarm rings for this reminder at that moment: then nothing else does, no island and no notification.
    nonisolated static func rings(_ id: String, at: Date) -> Bool {
        scheduled[id]?.split(separator: "|", maxSplits: 2).dropFirst().first.map { $0 == "\(Int(at.timeIntervalSince1970))" } ?? false
    }

    /// Asks once, when the person first marks a reminder urgent.
    static func askIfNeeded() async {
        guard #available(iOS 26.0, *) else { return }
        if AlarmManager.shared.authorizationState == .notDetermined { _ = try? await AlarmManager.shared.requestAuthorization() }
    }

    private static var last: Task<Void, Never>?

    /// One pass at a time: two at once would each set an alarm, and only one of them could be taken off again.
    static func reschedule(_ items: [Reminder]) {
        // Before iOS 26 no app may ring like the Clock: an urgent reminder comes as the others do.
        guard #available(iOS 26.0, *) else { return }
        let before = last
        last = Task {
            await before?.value
            await pass(items)
        }
    }

    @available(iOS 26.0, *)
    private static func pass(_ items: [Reminder]) async {
        // Not read yet is not "none": the alarms stay.
        guard RemindersStore.shared.loaded else { return }
        let manager = AlarmManager.shared, extras = ReminderExtras.shared
        let old = scheduled
        let urgent = items.filter { !$0.completed && extras.isUrgent($0.id) && $0.due != nil && !$0.dueAllDay }
        var now: [String: String] = [:]
        if manager.authorizationState == .authorized {
            let held = (try? manager.alarms) ?? []
            var kept: Set<UUID> = []
            // It has rung: stopped or not, no island or notification comes for the same moment afterwards.
            for r in urgent where r.due! <= .now {
                guard let was = old[r.id], rings(r.id, at: r.due!), let id = UUID(uuidString: String(was.prefix(36))) else { continue }
                // Snoozed again and again it stays longer than the hour.
                guard r.due! > .now.addingTimeInterval(-3600) || held.contains(where: { $0.id == id }) else { continue }
                now[r.id] = was
                kept.insert(id)
            }
            for r in urgent.filter({ $0.due! > .now }).sorted(by: { $0.due! < $1.due! }).prefix(20) {
                let title = r.title.isEmpty ? String(localized: "Напоминание") : r.title
                let list = RemindersStore.shared.list(r.listKey)
                let rgb = list?.rgb ?? [0.89, 0.36, 0.55], symbol = extras.icon(r.listKey)
                let hex = rgb.prefix(3).reduce(0) { $0 << 8 | Int(min(max($1, 0), 1) * 255) }
                let what = "\(Int(r.due!.timeIntervalSince1970))|\(title)|\(list?.title ?? "")|\(symbol)|\(hex)"
                // As it was: left alone.
                if let was = old[r.id], was.hasSuffix("|" + what), let id = UUID(uuidString: String(was.prefix(36))), held.contains(where: { $0.id == id }) {
                    kept.insert(id)
                    now[r.id] = was
                    continue
                }
                let words = LocalizedStringResource(stringLiteral: title)
                let again = AlarmButton(text: "Отложить", textColor: .white, systemImageName: "zzz")
                let alert = if #available(iOS 26.1, *) {
                    AlarmPresentation.Alert(title: words, secondaryButton: again, secondaryButtonBehavior: .countdown)
                } else {
                    AlarmPresentation.Alert(title: words, stopButton: AlarmButton(text: "Остановить", textColor: .white, systemImageName: "stop.circle"),
                                            secondaryButton: again, secondaryButtonBehavior: .countdown)
                }
                let attributes = AlarmAttributes(
                    presentation: AlarmPresentation(alert: alert, countdown: AlarmPresentation.Countdown(title: words)),
                    metadata: UrgentReminderMeta(eventID: ReminderIsland.key(r.id, at: r.due!), title: title, list: list?.title ?? "", symbol: symbol, rgb: hex),
                    tintColor: Color(rgb: hex))
                let id = UUID()
                do {
                    _ = try await manager.schedule(id: id, configuration: AlarmManager.AlarmConfiguration(
                        countdownDuration: Alarm.CountdownDuration(preAlert: nil, postAlert: snooze), schedule: .fixed(r.due!), attributes: attributes))
                    kept.insert(id)
                    now[r.id] = "\(id.uuidString)|\(what)"
                } catch {
                    DebugLog.write("urgent alarm not set: \(error)")
                }
            }
            for a in held where !kept.contains(a.id) {
                if a.state == .alerting {
                    // Ringing for a reminder that was ticked off, deleted or put off.
                    try? manager.stop(id: a.id)
                } else {
                    try? manager.cancel(id: a.id)
                }
            }
        }
        guard now != old else { return }
        scheduled = now
        DebugLog.write("urgent alarms: \(now.count) wanted, \((try? manager.alarms.count) ?? -1) held by iOS")
        // What the alarm rings now, the island and the notification leave to it, and the other way round.
        if RemindersStore.shared.loaded { ReminderNotifier.reschedule(RemindersStore.shared.items) }
    }
}
#endif
