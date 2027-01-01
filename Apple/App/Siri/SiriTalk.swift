import AppIntents
import Foundation
import GeoToolbox

// What Siri and the app say differently: repeats, days without an hour, places, texts with their looks, files.

enum SiriTalk {
    // MARK: Repeats

    private static let days: [(Locale.Weekday, String)] = [(.monday, "MO"), (.tuesday, "TU"), (.wednesday, "WE"), (.thursday, "TH"), (.friday, "FR"), (.saturday, "SA"), (.sunday, "SU")]

    /// The rule as calendars write it; nil for one they cannot hold (every hour).
    static func rrule(_ rule: Calendar.RecurrenceRule) -> String? {
        var out: [String]
        switch rule.frequency {
        case .daily: out = ["FREQ=DAILY"]
        case .weekly: out = ["FREQ=WEEKLY"]
        case .monthly: out = ["FREQ=MONTHLY"]
        case .yearly: out = ["FREQ=YEARLY"]
        default: return nil
        }
        if rule.interval > 1 { out.append("INTERVAL=\(rule.interval)") }
        func name(_ d: Locale.Weekday) -> String { days.first { $0.0 == d }?.1 ?? "MO" }
        let on = rule.weekdays.map { d in
            switch d {
            case .every(let day): name(day)
            case .nth(let n, let day): "\(n)\(name(day))"
            @unknown default: "MO"
            }
        }
        if !on.isEmpty { out.append("BYDAY=" + on.joined(separator: ",")) }
        if !rule.daysOfTheMonth.isEmpty { out.append("BYMONTHDAY=" + rule.daysOfTheMonth.map(String.init).joined(separator: ",")) }
        if !rule.months.isEmpty { out.append("BYMONTH=" + rule.months.map { "\($0.index)" }.joined(separator: ",")) }
        if #available(iOS 18.2, *), let n = rule.end.occurrences { out.append("COUNT=\(n)") }
        let text = out.joined(separator: ";")
        guard #available(iOS 18.2, *) else { return text }
        return rule.end.date.map { ReminderRepeat.with(text, until: $0) } ?? text
    }

    /// Back again. What has more in it than this knows is told by its frequency.
    static func rule(_ rrule: String) -> Calendar.RecurrenceRule? {
        var said: [String: String] = [:]
        for p in rrule.uppercased().split(separator: ";") {
            let kv = p.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { said[kv[0]] = kv[1] }
        }
        let every: [String: Calendar.RecurrenceRule.Frequency] = ["DAILY": .daily, "WEEKLY": .weekly, "MONTHLY": .monthly, "YEARLY": .yearly]
        guard let frequency = said["FREQ"].flatMap({ every[$0] }) else { return nil }
        var rule = Calendar.RecurrenceRule(calendar: .current, frequency: frequency, interval: said["INTERVAL"].flatMap(Int.init) ?? 1)
        rule.weekdays = (said["BYDAY"] ?? "").split(separator: ",").compactMap { part in
            guard let day = days.first(where: { $0.1 == part.suffix(2) })?.0 else { return nil }
            return Int(part.dropLast(2)).map { .nth($0, day) } ?? .every(day)
        }
        rule.daysOfTheMonth = (said["BYMONTHDAY"] ?? "").split(separator: ",").compactMap { Int($0) }
        if let n = said["COUNT"].flatMap(Int.init) { rule.end = .afterOccurrences(n) } else if let day = ReminderRepeat.until(rrule) { rule.end = .afterDate(day) }
        return rule
    }

    /// The repeats the calendar's editor has. "Every week on Monday" of an event on a Monday is every week.
    static func choice(_ rule: Calendar.RecurrenceRule, start: Date) throws -> RepeatChoice {
        var rule = rule
        let cal = Calendar.current, c = cal.dateComponents([.weekday, .day, .month], from: start)
        if case .every(let day)? = rule.weekdays.first, rule.weekdays.count == 1, rule.frequency == .weekly, days.firstIndex(where: { $0.0 == day }) == ((c.weekday ?? 1) + 5) % 7 { rule.weekdays = [] }
        if rule.frequency == .monthly || rule.frequency == .yearly, rule.daysOfTheMonth == [c.day ?? 0] { rule.daysOfTheMonth = [] }
        if rule.frequency == .yearly, rule.months.map(\.index) == [c.month ?? 0] { rule.months = [] }
        guard let text = rrule(rule), case let found = RepeatChoice(rrule: text), found != .other else {
            throw SiriError(String(localized: "Такой повтор можно задать только в самом приложении."))
        }
        return found
    }

    // MARK: Days

    /// A day alone, or a day and its hour.
    static func due(_ c: DateComponents) -> (date: Date, allDay: Bool)? {
        guard let date = (c.calendar ?? .current).date(from: c) else { return nil }
        return c.hour == nil ? (Calendar.current.startOfDay(for: date), true) : (date, false)
    }

    static func components(_ date: Date, allDay: Bool) -> DateComponents {
        Calendar.current.dateComponents(allDay ? [.calendar, .year, .month, .day] : [.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: date)
    }

    // MARK: Texts and files

    static func plain(_ text: AttributedString?) -> String { text.map { String($0.characters) } ?? "" }

    static func attachment(_ file: IntentFile) -> OutgoingAttachment {
        OutgoingAttachment(filename: file.filename, mimeType: file.type?.preferredMIMEType ?? "application/octet-stream", data: file.data)
    }

    @available(iOS 26.0, *)
    static func place(_ p: PlaceDescriptor) -> String {
        let address = p.representations.lazy.compactMap { r in if case .address(let a) = r { a } else { nil } }.first
        return [p.commonName, address].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: ", ")
    }

    static func check(_ problem: String?) throws { if let problem { throw SiriError(problem) } }
}
