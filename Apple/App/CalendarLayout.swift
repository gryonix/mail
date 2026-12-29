import SwiftUI

/// The arithmetic of the month list, for three centuries of months.
///
/// Every month has a header and a known number of week rows, and every row has
/// a known height, so where anything is comes from a sum, not from building the
/// views above it. The list is laid out by hand from this: the whole height is
/// reserved and only the rows near the screen exist. A jump by offset lands
/// exactly, and scrolling costs the same in 1900 as in 2026.
struct MonthIndex: Sendable {
    static let firstYear = 1900
    static let lastYear = 2200
    static let headerHeight: CGFloat = 42

    /// The first day of every month, from January of `firstYear`.
    let starts: [Date]
    /// Empty cells before the first of the month, in the week as the person's calendar starts it.
    let leading: [Int]
    let dayCount: [Int]
    let weeks: [Int]
    /// `weekPrefix[i]` is the number of week rows in the months before month `i`.
    let weekPrefix: [Int]

    var count: Int { starts.count }

    /// Built once, off the main actor if asked early (`warm()`); the first use waits for it.
    static let shared = MonthIndex.make()

    static func warm() { Task.detached(priority: .utility) { _ = MonthIndex.shared } }

    private static func make() -> MonthIndex {
        let cal = Calendar.current
        var starts: [Date] = [], leading: [Int] = [], dayCount: [Int] = [], weeks: [Int] = [], prefix: [Int] = []
        starts.reserveCapacity((lastYear - firstYear + 1) * 12)
        var total = 0
        for y in firstYear...lastYear {
            for m in 1...12 {
                guard let first = cal.date(from: DateComponents(year: y, month: m, day: 1)),
                      let n = cal.range(of: .day, in: .month, for: first)?.count else { continue }
                let lead = (cal.component(.weekday, from: first) - cal.firstWeekday + 7) % 7
                let w = (lead + n + 6) / 7
                starts.append(first); leading.append(lead); dayCount.append(n); weeks.append(w)
                prefix.append(total)
                total += w
            }
        }
        return MonthIndex(starts: starts, leading: leading, dayCount: dayCount, weeks: weeks, weekPrefix: prefix)
    }

    // MARK: Which month

    /// The index of the month holding a date, clamped to the range.
    func index(of date: Date) -> Int {
        let c = Calendar.current.dateComponents([.year, .month], from: date)
        let i = ((c.year ?? Self.firstYear) - Self.firstYear) * 12 + (c.month ?? 1) - 1
        return min(max(i, 0), count - 1)
    }

    func year(of index: Int) -> Int { Self.firstYear + index / 12 }

    // MARK: Where things are

    func top(of month: Int, rowHeight: CGFloat) -> CGFloat {
        CGFloat(month) * Self.headerHeight + CGFloat(weekPrefix[month]) * rowHeight
    }

    func totalHeight(rowHeight: CGFloat) -> CGFloat {
        top(of: count - 1, rowHeight: rowHeight) + Self.headerHeight + CGFloat(weeks[count - 1]) * rowHeight
    }

    /// The month whose block holds an offset.
    func month(at y: CGFloat, rowHeight: CGFloat) -> Int {
        var lo = 0, hi = count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if top(of: mid, rowHeight: rowHeight) <= y { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// A place in the list that stays the same place when the weeks change height:
    /// so far into a month's header, then so many weeks (and parts of one) under it.
    struct Spot: Equatable {
        var month: Int
        var header: CGFloat = 0
        var weeks: CGFloat = 0
    }

    func spot(at y: CGFloat, rowHeight: CGFloat) -> Spot {
        let m = month(at: y, rowHeight: rowHeight)
        let into = y - top(of: m, rowHeight: rowHeight)
        return Spot(month: m, header: min(into, Self.headerHeight),
                    weeks: max(into - Self.headerHeight, 0) / rowHeight)
    }

    func y(of spot: Spot, rowHeight: CGFloat) -> CGFloat {
        top(of: spot.month, rowHeight: rowHeight) + spot.header + spot.weeks * rowHeight
    }

    /// One line of the list: a month's header, or one of its weeks.
    struct Row: Identifiable {
        let month: Int
        /// nil for the header.
        let week: Int?
        let y: CGFloat
        var id: Int { month * 8 + (week.map { $0 + 1 } ?? 0) }
    }

    /// Where the week holding a day stands in the list.
    func rowTop(of day: Date, rowHeight: CGFloat) -> CGFloat {
        let m = index(of: day)
        let d = Calendar.current.component(.day, from: day) - 1
        return top(of: m, rowHeight: rowHeight) + Self.headerHeight + CGFloat((leading[m] + d) / 7) * rowHeight
    }

    /// The lines that intersect a span of offsets.
    func rows(from: CGFloat, to: CGFloat, rowHeight: CGFloat) -> [Row] {
        var out: [Row] = []
        var m = month(at: max(from, 0), rowHeight: rowHeight)
        while m < count {
            let top = top(of: m, rowHeight: rowHeight)
            if top > to { break }
            if top + Self.headerHeight >= from { out.append(Row(month: m, week: nil, y: top)) }
            for w in 0..<weeks[m] {
                let y = top + Self.headerHeight + CGFloat(w) * rowHeight
                if y + rowHeight >= from && y <= to { out.append(Row(month: m, week: w, y: y)) }
            }
            m += 1
        }
        return out
    }

    /// The days of one week row, nil where the cell belongs to another month.
    func days(month m: Int, week w: Int) -> [Date?] {
        let key = m * 8 + w
        if let hit = Self.dayCache.rows[key] { return hit }
        let cal = Calendar.current
        let out: [Date?] = (0..<7).map { col in
            let d = w * 7 + col - leading[m]
            guard d >= 0, d < dayCount[m] else { return nil }
            return cal.date(byAdding: .day, value: d, to: starts[m])
        }
        // The rows are asked for on every frame while the weeks change height; the dates of a row never
        // change, and working them out with the calendar is the slow part. Asked from the main thread only.
        if Self.dayCache.rows.count > 4000 { Self.dayCache.rows.removeAll(keepingCapacity: true) }
        Self.dayCache.rows[key] = out
        return out
    }

    private final class DayCache: @unchecked Sendable { var rows: [Int: [Date?]] = [:] }
    private static let dayCache = DayCache()
}

/// The numbers of the weeks, shown where Apple's Calendar shows them when its "Week Numbers" is on.
enum WeekNumbers {
    static let key = "calendarWeekNumbers"

    static func number(of day: Date) -> String { String(Calendar.current.component(.weekOfYear, from: day)) }
    /// "W52", in each language as Apple writes it.
    static func short(of day: Date) -> String { String(localized: "Нед \(number(of: day))") }
    /// "Tuesday, Week 52", under the date of the Mac's day view.
    static func weekdayAndWeek(of day: Date) -> String {
        String(localized: "\(day.formatted(.dateTime.weekday(.wide))), неделя \(number(of: day))")
    }
}

/// The year list: each year is a heading and twelve small months in four rows.
enum YearLayout {
    static let headerHeight: CGFloat = 58
    static let monthHeight: CGFloat = 132
    static let rowSpacing: CGFloat = 8
    /// The edges, the space between small months, over the first of them, under a month's name, and a row of days.
    static let side: CGFloat = 16
    static let gap: CGFloat = 14
    static let topGap: CGFloat = 4
    static let nameGap: CGFloat = 3
    static let dayRow: CGFloat = 15
    static var blockHeight: CGFloat { headerHeight + 4 * monthHeight + 3 * rowSpacing + 14 }
    static var years: Int { MonthIndex.lastYear - MonthIndex.firstYear + 1 }
    static func top(of year: Int) -> CGFloat { CGFloat(year - MonthIndex.firstYear) * blockHeight }
    static var totalHeight: CGFloat { CGFloat(years) * blockHeight }
}

private struct CalendarBarTop: EnvironmentKey {
    static let defaultValue: CGFloat = .infinity
}

extension EnvironmentValues {
    /// The screen's y (global) where the calendar's bottom bar begins, under which the tab bar is too.
    /// Scrolling content ends above it, so that its last row is not hidden.
    var calendarBarTop: CGFloat {
        get { self[CalendarBarTop.self] }
        set { self[CalendarBarTop.self] = newValue }
    }
}
