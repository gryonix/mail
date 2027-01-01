#if os(iOS)
import SwiftUI

/// Asks the year list to go to a year.
struct YearJump: Equatable {
    let year: Int
    let animated: Bool
    let id = UUID()
}

/// The year level: each year is its number and twelve small months in four
/// rows. Laid out by hand like the month list (`YearLayout`), and each small
/// month is one drawing, not thirty views, so a year costs the same to show
/// whichever one it is.
struct YearLevel: View, Equatable {
    /// Under the hours it waits unseen, and a turn of the day has nothing to do with it: twelve months a year were looked through each time.
    nonisolated static func == (a: Self, b: Self) -> Bool { MainActor.assumeIsolated { a.start == b.start && a.jump == b.jump && a.pose == b.pose } }

    let model: CalendarStore
    /// The month to land on when the level is first shown.
    let start: Date
    @Binding var jump: YearJump?
    /// A month was touched.
    let open: (Int) -> Void
    /// The year at the top changed.
    let shown: (Int) -> Void
    let places: LevelPlaces
    /// The small month that is turning into the big one.
    let pose: YearPose

    private let index = MonthIndex.shared

    @State private var scroll: ScrollPosition
    @State private var bucket: Int
    @State private var viewport: CGFloat = 700
    @State private var width: CGFloat = 390
    @State private var topYear: Int
    @State private var probe = Probe()
    private final class Probe { var y: CGFloat = 0; var seen = Int.min }

    private static let margin: CGFloat = 700

    init(model: CalendarStore, start: Date, jump: Binding<YearJump?>,
         open: @escaping (Int) -> Void, shown: @escaping (Int) -> Void, places: LevelPlaces, pose: YearPose) {
        self.places = places
        self.pose = pose
        self.model = model
        self.start = start
        _jump = jump
        self.open = open
        self.shown = shown
        let year = Calendar.current.component(.year, from: start)
        let y = YearLayout.top(of: year)
        _scroll = State(initialValue: ScrollPosition(y: y))
        _bucket = State(initialValue: Int(y / 200))
        _topYear = State(initialValue: year)
    }

    var body: some View {
        ScrollView {
            ZStack(alignment: .topLeading) {
                Color.clear.frame(height: YearLayout.totalHeight)
                ForEach(visibleYears, id: \.self) { year in
                    yearBlock(year)
                        .offset(y: YearLayout.top(of: year))
                }
            }
        }
        .coordinateSpace(name: "yearArea")
        .scrollPosition($scroll)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { viewport = $0.height; width = $0.width; places.width = $0.width }
        // One handler: the year is worked out from the offset just reported. With two, the
        // second sometimes ran before the first had stored the new offset and read 0, which
        // is 1900: the store then dropped this year's events for 1900-1902.
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
            probe.y = y
            let b = Int(y / 200)
            guard b != probe.seen else { return }
            probe.seen = b
            bucket = b
            let year = MonthIndex.firstYear + Int((y + YearLayout.headerHeight) / YearLayout.blockHeight)
            if year != topYear { topYear = year; shown(year) }
        }
        .onChange(of: jump) { _, request in
            guard let request else { return }
            jump = nil
            topYear = request.year
            let y = YearLayout.top(of: request.year)
            if request.animated { withAnimation(Motion.smooth) { scroll.scrollTo(y: y) } } else { scroll.scrollTo(y: y) }
        }
        .onAppear { scroll.scrollTo(y: YearLayout.top(of: topYear)) }
    }

    private var visibleYears: [Int] {
        let from = CGFloat(bucket) * 200 - Self.margin
        let to = CGFloat(bucket) * 200 + viewport + Self.margin
        let first = max(0, Int(from / YearLayout.blockHeight))
        let last = min(YearLayout.years - 1, Int(max(to, 0) / YearLayout.blockHeight))
        guard first <= last else { return [] }
        return (first...last).map { MonthIndex.firstYear + $0 }
    }

    private func yearBlock(_ year: Int) -> some View {
        let now = Calendar.current.component(.year, from: .now)
        let gap = YearLayout.gap
        let cell = (width - YearLayout.side * 2 - gap * 2) / 3
        return VStack(alignment: .leading, spacing: 0) {
            Text(String(year))
                .font(.largeTitle.bold())
                .foregroundStyle(year == now ? Color.red : Color.primary)
                .padding(.horizontal, 16)
                .frame(height: YearLayout.headerHeight, alignment: .bottomLeading)
            VStack(spacing: YearLayout.rowSpacing) {
                ForEach(0..<4, id: \.self) { row in
                    HStack(spacing: gap) {
                        ForEach(0..<3, id: \.self) { col in
                            let m = (year - MonthIndex.firstYear) * 12 + row * 3 + col
                            MiniMonth(index: index, month: m, days: eventDays(m))
                                .equatable()
                                .frame(width: cell, height: YearLayout.monthHeight)
                                .contentShape(Rectangle())
                                .onTapGesture { open(m) }
                                .opacity(m == pose.month ? pose.small : 1)
                        }
                    }
                }
            }
            .padding(.horizontal, YearLayout.side)
            .padding(.top, YearLayout.topGap)
        }
        .frame(width: width, height: YearLayout.blockHeight, alignment: .topLeading)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("yearArea")).minY } action: { places.yearTops[year] = $0 }
    }

    /// The days of a month (1-based) that hold something.
    private func eventDays(_ m: Int) -> Set<Int> {
        guard let held = model.loadedYears, held.contains(index.year(of: m)) else { return [] }
        let cal = Calendar.current
        var out = Set<Int>()
        for d in 0..<index.dayCount[m] {
            if let day = cal.date(byAdding: .day, value: d, to: index.starts[m]), model.days[day]?.isEmpty == false {
                out.insert(d + 1)
            }
        }
        return out
    }
}

/// One small month in the year view, drawn in one pass by UIKit: a string
/// drawn there costs microseconds, where a SwiftUI text costs a view, and a
/// year has 365 of them.
private struct MiniMonth: View, Equatable {
    let index: MonthIndex
    let month: Int
    let days: Set<Int>

    static func == (a: MiniMonth, b: MiniMonth) -> Bool { a.month == b.month && a.days == b.days }

    var body: some View {
        let cal = Calendar.current
        let start = index.starts[month]
        let isCurrent = cal.isDate(start, equalTo: .now, toGranularity: .month)
        VStack(alignment: .leading, spacing: YearLayout.nameGap) {
            Text(start, format: .dateTime.month(.wide))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isCurrent ? Color.red : Color.primary)
            MiniDays(leading: index.leading[month], count: index.dayCount[month], marked: days,
                     today: isCurrent ? cal.component(.day, from: .now) : nil, firstWeekday: cal.firstWeekday)
        }
    }
}

private struct MiniDays: UIViewRepresentable {
    let leading: Int
    let count: Int
    let marked: Set<Int>
    let today: Int?
    let firstWeekday: Int

    func makeUIView(context: Context) -> MiniDaysView {
        let v = MiniDaysView()
        v.isOpaque = false
        v.backgroundColor = .clear
        v.contentMode = .redraw
        return v
    }

    func updateUIView(_ v: MiniDaysView, context: Context) {
        guard v.leading != leading || v.count != count || v.marked != marked || v.today != today || v.firstWeekday != firstWeekday || !v.asked else { return }
        v.asked = true
        v.leading = leading; v.count = count; v.marked = marked; v.today = today; v.firstWeekday = firstWeekday
        v.setNeedsDisplay()
    }
}

private final class MiniDaysView: UIView {
    var leading = 0, count = 30, firstWeekday = 2
    var marked = Set<Int>()
    var today: Int?
    /// It was told what to draw.
    var asked = false

    override func draw(_ rect: CGRect) {
        let col = bounds.width / 7
        let row = YearLayout.dayRow
        let regular = UIFont.systemFont(ofSize: 9)
        let bold = UIFont.systemFont(ofSize: 9, weight: .bold)
        for d in 1...max(count, 1) {
            let slot = leading + d - 1
            let c = slot % 7, r = slot / 7
            let center = CGPoint(x: col * (CGFloat(c) + 0.5), y: row * (CGFloat(r) + 0.5))
            // Columns follow the person's week; Saturday and Sunday are 7 and 1.
            let weekday = (firstWeekday - 1 + c) % 7 + 1
            let isToday = d == today
            if isToday {
                UIColor.systemRed.setFill()
                UIBezierPath(ovalIn: CGRect(x: center.x - 7, y: center.y - 7, width: 14, height: 14)).fill()
            }
            let color: UIColor = isToday ? .white : (weekday == 1 || weekday == 7 ? .secondaryLabel : .label)
            let text = NSString(string: String(d))
            let attributes: [NSAttributedString.Key: Any] = [.font: marked.contains(d) ? bold : regular, .foregroundColor: color]
            let size = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2), withAttributes: attributes)
        }
    }
}
#endif
