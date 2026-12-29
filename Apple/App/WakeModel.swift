import Foundation

/// When somebody usually gets up, out of the mornings seen so far. Only arithmetic: no settings, no clock.
enum WakeModel {
    struct Morning: Codable, Equatable {
        /// Any moment of that day.
        var day: Date
        /// Minutes from midnight, by the clock of that morning.
        var minutes: Int
        /// Told by an alarm that was stopped; otherwise the first time the device was used.
        var alarm: Bool
    }

    /// The minute of that day, or nil while too little is known. Weekends stand by themselves.
    static func usual(on day: Date, from mornings: [Morning], sameWeekday: Bool = true, _ cal: Calendar = .current) -> Int? {
        let weekend = cal.isDateInWeekend(day), alike = mornings.filter { cal.isDateInWeekend($0.day) == weekend }
        guard var m = lately(day, alike, sameWeekday, cal) else { return nil }
        // The season: a year ago the mornings after this date were earlier or later than those before it, and so
        // they will be now. 364 days, for the same day of the week.
        if let then = cal.date(byAdding: .day, value: -364, to: day), let before = lately(then, alike, sameWeekday, cal) {
            let next = alike.filter { (0..<12).contains(days(from: then, to: $0.day, cal)) }.map { (minutes: $0.minutes, weight: 1.0) }
            if next.count >= (weekend ? 3 : 6), let after = middle(next) { m += min(max(after - before, -90), 90) }
        }
        return Int((Double(m) / 5).rounded()) * 5
    }

    /// Out of the last weeks: the newest mornings count most, those of the same day of the week more than others.
    private static func lately(_ day: Date, _ mornings: [Morning], _ sameWeekday: Bool, _ cal: Calendar) -> Int? {
        let weekday = cal.component(.weekday, from: day)
        let known = mornings.compactMap { m -> (minutes: Int, weight: Double)? in
            let age = days(from: m.day, to: day, cal)
            guard (1...60).contains(age) else { return nil }
            return (m.minutes, pow(0.5, Double(age) / 9) * (sameWeekday && cal.component(.weekday, from: m.day) != weekday ? 0.5 : 1))
        }
        return known.count >= 3 ? middle(known) : nil
    }

    /// The middle one, not the average: a single night out moves nothing.
    private static func middle(_ known: [(minutes: Int, weight: Double)]) -> Int? {
        let all = known.reduce(0) { $0 + $1.weight }
        var sum = 0.0
        for k in known.sorted(by: { $0.minutes < $1.minutes }) {
            sum += k.weight
            if sum >= all / 2 { return k.minutes }
        }
        return nil
    }

    private static func days(from a: Date, to b: Date, _ cal: Calendar) -> Int {
        cal.dateComponents([.day], from: cal.startOfDay(for: a), to: cal.startOfDay(for: b)).day ?? 0
    }

    /// Whether the person gets up by an alarm on days like this one.
    static func byAlarm(on day: Date, from mornings: [Morning], _ cal: Calendar = .current) -> Bool {
        let weekend = cal.isDateInWeekend(day)
        let last = mornings.filter { cal.isDateInWeekend($0.day) == weekend && $0.day < cal.startOfDay(for: day) }.sorted { $0.day < $1.day }.suffix(4)
        return last.filter(\.alarm).count >= 2
    }
}
