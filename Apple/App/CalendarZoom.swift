import SwiftUI
#if os(iOS)
import UIKit
#endif

/// How the calendar goes from one level to another, measured frame by frame (90 a second) on Apple's own:
///
/// - year → month: the small month that was touched grows into the big one. The whole year grows with
///   it, evenly, and leaves over the edges; the big month starts squeezed into the small one's place.
/// - month → day: the strip of weeks parts at the touched week. That week and all above it go up, until
///   its numbers are the strip over the hours; the weeks below go down by as much, and the hours come up
///   between them. Nothing is scaled.
/// - back up is the same, backwards.
enum LevelMotion {
    /// The weeks parting: fitted to Apple's to within two points on every frame.
    static let part: Animation = .spring(response: 0.38, dampingFraction: 0.95)
    /// The month growing out of the year, a little slower.
    static let grow: Animation = .spring(response: 0.42, dampingFraction: 1)
}

/// Where things are on the levels right now. A class: it is written while lists scroll and must redraw nothing.
@MainActor
final class LevelPlaces {
    /// How far the month list is scrolled, and the height of one of its weeks.
    var monthY: CGFloat = 0
    var rowHeight: CGFloat = CalMode.details.rowHeight
    /// The height of the weekday letters over the months.
    var letters: CGFloat = 29
    var width: CGFloat = 390
    /// The top of each year's block on the year's area.
    var yearTops: [Int: CGFloat] = [:]

    /// From a week's top to the middle of its numbers.
    static let numberInRow: CGFloat = 23
    /// From the letters' line to the middle of the numbers in the strip over the hours.
    static let numberInStrip: CGFloat = 16

    /// How much of the months is seen: the height of their list, and what the floating bars cover of it.
    var monthHeight: CGFloat = 700
    var covered: CGFloat = 0
    /// The month stands over the day's list, and is this high there.
    var overList: CGFloat?
    /// What is seen of the weeks.
    var seen: CGFloat { overList ?? max(monthHeight - covered, rowHeight) }

    /// Where the list stands with today's week in the middle of what is seen: there it opens (the owner, 2026-12-31).
    func today(_ index: MonthIndex) -> CGFloat {
        max(index.rowTop(of: .now, rowHeight: rowHeight) + rowHeight / 2 - seen / 2, 0)
    }

    /// Today's week is about in the middle: the month is then today's, also when the end of the one before is over it.
    func isOnToday(_ y: CGFloat, _ index: MonthIndex) -> Bool { abs(today(index) - y) < max(rowHeight, 90) }

    /// Where the month list stands when it goes to a month. This month: with today in the middle, if `day` is seen
    /// then. Another: at its top, or, when the weeks are so tall that `day` would be out of sight there, with that
    /// day's week in the middle.
    func landing(_ month: Int, day: Date?, index: MonthIndex) -> CGFloat {
        let top = index.top(of: month, rowHeight: rowHeight), seen = seen
        if month == index.index(of: .now) {
            let y = today(index)
            guard let day, index.index(of: day) == month else { return y }
            let week = index.rowTop(of: day, rowHeight: rowHeight)
            return week >= y && week + rowHeight <= y + seen ? y : max(week - max((seen - rowHeight) / 2, 0), 0)
        }
        guard let day, index.index(of: day) == month else { return top }
        let week = index.rowTop(of: day, rowHeight: rowHeight)
        return week + rowHeight <= top + seen ? top : week - max((seen - rowHeight) / 2, 0)
    }

    #if os(iOS)
    /// The first row of numbers of a small month: its left edge, its middle and its width.
    func small(_ month: Int, index: MonthIndex) -> (x: CGFloat, y: CGFloat, width: CGFloat)? {
        guard let top = yearTops[index.year(of: month)] else { return nil }
        let cell = (width - YearLayout.side * 2 - YearLayout.gap * 2) / 3
        let row = CGFloat(month % 12 / 3), col = CGFloat(month % 3)
        let name = UIFont.preferredFont(forTextStyle: .subheadline).lineHeight.rounded(.up)
        return (YearLayout.side + col * (cell + YearLayout.gap),
                top + YearLayout.headerHeight + YearLayout.topGap + row * (YearLayout.monthHeight + YearLayout.rowSpacing)
                    + name + YearLayout.nameGap + YearLayout.dayRow / 2,
                cell)
    }
    #endif
}

/// How the month level is drawn between two levels.
struct MonthPose: Equatable {
    /// 0 squeezed into its place in the year, 1 as it is.
    var grown: CGFloat = 1
    var scale = CGSize(width: 0.32, height: 0.2)
    var place = CGPoint.zero
    /// 0 whole, 1 parted at the week of `day`, by `drop` each way.
    var parted: CGFloat = 0
    var day: Date?
    var drop: CGFloat = 0
    /// How much of the weeks, and of the letters over them, can be seen.
    var rows = 1.0
    var letters = 1.0

    func scale(_ whole: CGSize) -> CGSize {
        CGSize(width: whole.width + (1 - whole.width) * grown, height: whole.height + (1 - whole.height) * grown)
    }
}

/// How the year level is drawn: `out` 0 as it is, 1 grown until the small month is as big as the big one.
struct YearPose: Equatable {
    var scale: CGFloat = 3.2
    var place = CGPoint.zero
    /// The small month that turns into the big one, and how much of it can be seen.
    var month: Int?
    var small = 1.0
}
