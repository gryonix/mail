import Foundation
#if os(iOS)
import UIKit
#endif

/// The mornings of this device, for the overview "when I get up". Kept on the device only.
///
/// iOS tells no app about the alarms of Clock; an automation of Shortcuts does ("Alarm is stopped", which runs
/// `AfterAlarmIntent`). Without one the first use after a night counts.
@MainActor
enum WakeTimes {
    private static let key = "wakeTimes", usedKey = "wakeLastUsed", lockedKey = "wakeLastLocked"
    /// Read-only lines of the Settings app.
    nonisolated static let workdays = "wakeWorkdays", weekend = "wakeWeekend"

    private(set) static var mornings: [WakeModel.Morning] = {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([WakeModel.Morning].self, from: $0) } ?? []
    }() {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(mornings), forKey: key) }
    }

    /// When today's alarm was stopped, the last one if there were several.
    static var alarmToday: Date? {
        let at = UserDefaults.standard.object(forKey: "wakeAlarm") as? Date
        return at.flatMap { Calendar.current.isDateInToday($0) ? $0 : nil }
    }

    static func alarmStopped(at now: Date = .now) {
        // One after lunch is for a nap or the oven.
        guard (3..<14).contains(Calendar.current.component(.hour, from: now)) else { return }
        UserDefaults.standard.set(now, forKey: "wakeAlarm")
        UserDefaults.standard.set(now, forKey: usedKey)
        let new = morning(now, alarm: true)
        if let i = today(now) {
            // The second alarm of a morning is when one really gets up; one hours later is for something else.
            if !mornings[i].alarm || new.minutes - mornings[i].minutes < 120 { mornings[i] = new }
        } else {
            add(new)
        }
        show()
    }

    /// The app is on the screen, or runs behind a phone that is unlocked.
    static func look(active: Bool, at now: Date = .now) {
        let d = UserDefaults.standard
        #if os(iOS)
        guard UIApplication.shared.isProtectedDataAvailable else { return d.set(now, forKey: lockedKey) }
        // A phone without a passcode always says it is unlocked: that says nothing.
        if !active, now.timeIntervalSince(d.object(forKey: lockedKey) as? Date ?? .distantPast) > 12 * 3600 { return }
        #else
        guard active else { return }
        #endif
        let rest = now.timeIntervalSince(d.object(forKey: usedKey) as? Date ?? .distantPast)
        d.set(now, forKey: usedKey)
        // Not somebody who is still up, and not the first start of the app.
        guard (3 * 3600...3 * 86_400).contains(rest), (5..<12).contains(Calendar.current.component(.hour, from: now)), today(now) == nil else { return }
        add(morning(now, alarm: false))
        show()
    }

    /// When the overview is to come on that day, by what was learnt; nil while too little is known.
    static func expected(on day: Date) -> Int? {
        guard let usual = WakeModel.usual(on: day, from: mornings) else { return nil }
        // Where an alarm says it, this is only for the morning it does not ring.
        return usual + (WakeModel.byAlarm(on: day, from: mornings) ? 45 : 5)
    }

    /// What was learnt, for the settings.
    static func text(weekend: Bool) -> String {
        let cal = Calendar.current
        for n in 1...7 {
            guard let day = cal.date(byAdding: .day, value: n, to: .now), cal.isDateInWeekend(day) == weekend else { continue }
            guard let m = WakeModel.usual(on: day, from: mornings, sameWeekday: false), let at = cal.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: day) else { break }
            return at.formatted(date: .omitted, time: .shortened)
        }
        return "—"
    }

    static func show() {
        UserDefaults.standard.set(text(weekend: false), forKey: workdays)
        UserDefaults.standard.set(text(weekend: true), forKey: weekend)
    }

    private static func morning(_ at: Date, alarm: Bool) -> WakeModel.Morning {
        let t = Calendar.current.dateComponents([.hour, .minute], from: at)
        return .init(day: at, minutes: (t.hour ?? 0) * 60 + (t.minute ?? 0), alarm: alarm)
    }
    private static func today(_ now: Date) -> Int? { mornings.lastIndex { Calendar.current.isDate($0.day, inSameDayAs: now) } }
    /// A little over two years.
    private static func add(_ m: WakeModel.Morning) { mornings = Array((mornings + [m]).suffix(800)) }
}
