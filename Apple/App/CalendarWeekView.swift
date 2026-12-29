#if os(iOS)
import SwiftUI

/// One week of the month strip: its numbers and its three looks, each a finished picture lying over the others.
/// While one look turns into another only how much of each is seen changes, and while the week grows nothing in
/// it does. The pictures are drawn beside the main thread and kept, so a movement never waits for one.
///
/// As SwiftUI views the days took a whole frame's time and more to lay out again on every frame of a pinch;
/// drawn in a `Canvas` each week waited for the graphics to take it.
struct WeekPicture: UIViewRepresentable {
    let days: [Date?]
    let plan: WeekPlan
    let level: CGFloat
    /// Whether the looks that are not seen yet may be made (`MonthLevel.prepared`).
    let ready: Bool
    let moving: Bool
    let list: Bool
    let today: Date
    let selected: Date?
    let width: CGFloat
    let weekNumbers: Bool
    /// Read by the month itself, so that an event that ended or was skipped draws the week again.
    let clock: Date
    let skipped: Set<String>

    func makeUIView(context: Context) -> WeekPictureView { WeekPictureView() }
    func updateUIView(_ view: WeekPictureView, context: Context) {
        view.show(self, dark: context.environment.colorScheme == .dark, scale: context.environment.displayScale)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: WeekPictureView, context: Context) -> CGSize? {
        CGSize(width: width, height: CalMode.tallest)
    }
}

final class WeekPictureView: UIView {
    /// The line and the numbers, then dots, bars, pills.
    private let sheets: [CALayer] = (0..<4).map { _ in CALayer() }
    /// What each was last asked to show.
    private var asked: [WeekDrawing?] = Array(repeating: nil, count: 4)
    private var made: [Bool] = Array(repeating: false, count: 4)
    private var seen: WeekPicture?
    private var look: (dark: Bool, scale: CGFloat, size: UIContentSizeCategory) = (false, 0, .unspecified)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        for s in sheets { s.anchorPoint = .zero; s.isHidden = true; layer.addSublayer(s) }
    }
    required init?(coder: NSCoder) { nil }

    func show(_ new: WeekPicture, dark: Bool, scale: CGFloat) {
        let size = traitCollection.preferredContentSizeCategory
        let restyled = look != (dark, scale, size)
        if restyled { look = (dark, scale, size) }
        let old = seen
        seen = new
        let same = !restyled && old != nil && old!.width == new.width && old!.days == new.days
        if !same || old!.today != new.today || old!.selected != new.selected || old!.weekNumbers != new.weekNumbers {
            draw(0, WeekDrawing.numbers(new, dark: dark, scale: scale))
        }
        if !same || old!.plan !== new.plan || old!.list != new.list || old!.clock != new.clock || old!.skipped != new.skipped {
            made = Array(repeating: false, count: 4)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 1...3 {
            // How much of each look shows at this level: one at rest, two crossing while they change.
            let weight = min(max(1 - abs(new.level - CGFloat(i - 1)) / 0.75, 0), 1)
            if !made[i], weight > 0.01 || (new.moving && new.ready) {
                made[i] = true
                draw(i, WeekDrawing.events(new, look: i, dark: dark, scale: scale))
            }
            sheets[i].isHidden = weight <= 0.01
            sheets[i].opacity = Float(weight)
        }
        CATransaction.commit()
    }

    private func draw(_ i: Int, _ drawing: WeekDrawing) {
        guard drawing != asked[i] else { return }
        asked[i] = drawing
        WeekPainter.shared.picture(drawing) { [weak self] image in
            // Another picture may have been asked for since; until one comes, the last stays.
            guard let self, self.asked[i] == drawing else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let sheet = self.sheets[i]
            sheet.contents = image
            sheet.contentsScale = drawing.scale
            sheet.bounds = CGRect(origin: .zero, size: drawing.size)
            sheet.position = CGPoint(x: 0, y: drawing.top)
            if i == 0 { sheet.isHidden = false }
            CATransaction.commit()
        }
    }

    // MARK: VoiceOver

    private struct Spoken: Equatable { let drawings: [WeekDrawing?], words: Bool }
    private var spoken: (of: Spoken, elements: [UIAccessibilityElement])?
    override var isAccessibilityElement: Bool { get { false } set {} }
    /// Asked for only when somebody reads the screen: the days, and in the last look their events.
    override var accessibilityElements: [Any]? {
        get {
            guard let seen else { return nil }
            // Kept: the reader holds them only loosely.
            let now = Spoken(drawings: asked, words: seen.level > 1.5)
            if let spoken, spoken.of == now { return spoken.elements }
            func said(_ label: String, _ frame: CGRect, _ traits: UIAccessibilityTraits = .staticText) -> UIAccessibilityElement {
                let e = UIAccessibilityElement(accessibilityContainer: self)
                e.accessibilityLabel = label
                e.accessibilityTraits = traits
                e.accessibilityFrameInContainerSpace = frame
                return e
            }
            let cell = seen.width / 7
            var out: [UIAccessibilityElement] = []
            if seen.weekNumbers, let day = seen.days.compactMap({ $0 }).first {
                out.append(said(WeekNumbers.short(of: day), CGRect(x: 0, y: -8, width: 20, height: 16)))
            }
            for (i, day) in seen.days.enumerated() {
                guard let day else { continue }
                // As the system calendar says it: "Thursday 24 December".
                out.append(said(day.formatted(.dateTime.weekday(.wide).day().month(.wide)), CGRect(x: cell * (CGFloat(i) + 0.5) - 17, y: 6, width: 34, height: 34),
                                day == seen.today ? [.button, .selected] : .button))
            }
            if seen.level > 1.5 {
                for p in WeekDrawing.events(seen, look: 3, dark: look.dark, scale: look.scale).pieces where !p.title.isEmpty {
                    out.append(said(p.title, p.rect.offsetBy(dx: 0, dy: WeekDrawing.eventsTop)))
                }
            }
            spoken = (now, out)
            return out
        }
        set {}
    }
}

/// Everything a picture is made of, worked out on the main thread. Two that are equal look the same, so the
/// calendar being read again draws nothing anew when nothing changed.
struct WeekDrawing: Hashable, @unchecked Sendable {
    struct Piece: Hashable {
        var rect: CGRect
        var color: UIColor
        var opacity = 1.0
        var corner: CGFloat = 0
        // Pills, and the numbers.
        var title = ""
        var ink = UIColor.label
        var fill: UIColor?
        var glyph: String?
        /// The sign inside its disc; nil for a reminder's box, which has one colour.
        var inside: UIColor?
        var mark: UIColor?
        var crossed: UIColor?
    }
    /// Words standing on their own, with their middle and their top (or middle) at a point.
    struct Words: Hashable {
        var text: String
        var at: CGPoint
        var font: UIFont
        var ink: UIColor
        var align: Align = .top
        enum Align { case top, middle, trailing }
    }

    var size: CGSize
    var scale: CGFloat
    /// Where the picture begins in the week.
    var top: CGFloat
    var pieces: [Piece] = []
    var words: [Words] = []
    var font = UIFont.preferredFont(forTextStyle: .caption2)

    static let eventsTop: CGFloat = 1 + WeekSpans.top

    /// The line over the week, its number on it, and the days' numbers.
    @MainActor static func numbers(_ w: WeekPicture, dark: Bool, scale: CGFloat) -> WeekDrawing {
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        let cell = w.width / 7, up: CGFloat = 8
        let first = w.days.firstIndex { $0 != nil } ?? 0, last = w.days.lastIndex { $0 != nil } ?? 6
        let lineStart = w.weekNumbers && first == 0 ? 20 : cell * CGFloat(first)
        let faint = UIColor.quaternaryLabel.resolvedColor(with: traits)
        let label = UIColor.label.resolvedColor(with: traits), second = UIColor.secondaryLabel.resolvedColor(with: traits)
        let red = UIColor.systemRed.resolvedColor(with: traits)
        var d = WeekDrawing(size: CGSize(width: w.width, height: up + 42), scale: scale, top: -up)
        d.pieces.append(Piece(rect: CGRect(x: lineStart, y: up, width: max(cell * CGFloat(last + 1) - lineStart, 0), height: 1), color: faint))
        let points = UIFont.preferredFont(forTextStyle: .title3).pointSize
        let medium = UIFont.systemFont(ofSize: points, weight: .medium), bold = UIFont.systemFont(ofSize: points, weight: .semibold)
        for (i, day) in w.days.enumerated() {
            guard let day else { continue }
            let isToday = day == w.today, middle = CGPoint(x: cell * (CGFloat(i) + 0.5), y: up + 23)
            if isToday || day == w.selected {
                d.pieces.append(Piece(rect: CGRect(x: middle.x - 17, y: middle.y - 17, width: 34, height: 34), color: isToday ? red : faint, corner: 17))
            }
            d.words.append(Words(text: day.formatted(.dateTime.day()), at: middle, font: isToday ? bold : medium,
                                 ink: isToday ? .white : Calendar.current.isDateInWeekend(day) ? second : label, align: .middle))
        }
        if w.weekNumbers, let day = w.days[first] {
            // On its line, just before where the line begins; this week's is red.
            let current = Calendar.current.isDate(day, equalTo: w.today, toGranularity: .weekOfYear)
            d.words.append(Words(text: WeekNumbers.number(of: day), at: CGPoint(x: lineStart - 3.3, y: up + 0.5),
                                 font: .systemFont(ofSize: 11, weight: .semibold), ink: current ? red : second, align: .trailing))
        }
        return d
    }

    /// The events as dots (1), bars (2) or pills with words (3).
    @MainActor static func events(_ w: WeekPicture, look: Int, dark: Bool, scale: CGFloat) -> WeekDrawing {
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        func ui(_ c: Color) -> UIColor { UIColor(c).resolvedColor(with: traits) }
        let cell = w.width / 7, plan = w.plan
        var d = WeekDrawing(size: .zero, scale: scale, top: eventsTop)
        if look == 1 {
            d.size = CGSize(width: w.width, height: 7)
            for i in 0..<7 {
                let middle = cell * (CGFloat(i) + 0.5), events = plan.events[i]
                if events.count == 1 {
                    d.pieces.append(Piece(rect: CGRect(x: middle - 3.5, y: 0, width: 7, height: 7), color: ui(events[0].color), opacity: events[0].pageOpacity, corner: 3.5))
                } else {
                    // Several share one short bar with round ends.
                    let shown = events.prefix(4), wide = 28 / CGFloat(max(shown.count, 1))
                    for (n, e) in shown.enumerated() {
                        d.pieces.append(Piece(rect: CGRect(x: middle - 14 + CGFloat(n) * wide, y: 0, width: wide, height: 7), color: ui(e.color), opacity: e.pageOpacity, corner: -1))
                    }
                }
            }
            return d
        }
        let high = look == 2 ? WeekSpans.barHeight : WeekSpans.pillHeight, line = high + WeekSpans.gap
        func piece(_ e: CalEvent, x: CGFloat, width: CGFloat, line n: Int) -> Piece {
            var p = Piece(rect: CGRect(x: x, y: CGFloat(n) * line, width: max(width, 0), height: high), color: ui(e.color), opacity: e.pageOpacity, corner: high / 2)
            guard look == 3 else { return p }
            p.corner = 6
            p.title = e.title
            p.ink = e.allDay && !e.isReminder ? ui(e.ink(dark: dark)) : (e.reminderDone == true ? UIColor.secondaryLabel : .label).resolvedColor(with: traits)
            if e.allDay { p.fill = ui(e.fill(dark: dark, month: true)) }
            if e.isReminder || e.allDay {
                p.glyph = e.glyph
                if !e.isReminder { p.color = ui(e.stick(dark: dark)); p.inside = dark ? .black : .white }
            } else if !e.allDay {
                p.mark = ui(e.stick(dark: dark))
            }
            if EventSkipMarks.shared.isSkipped(e) { p.crossed = ui(e.detail(dark: dark)) }
            return p
        }
        for i in 0..<7 {
            for (n, e) in plan.spans.slots[i].prefix(plan.rooms[i]).enumerated() {
                if let e { d.pieces.append(piece(e, x: cell * CGFloat(i) + 1.5, width: cell - 3, line: n)) }
            }
            if plan.spans.hidden[i] > 0 {
                d.words.append(Words(text: "+\(plan.spans.hidden[i])", at: CGPoint(x: cell * (CGFloat(i) + 0.5), y: CGFloat(min(plan.rooms[i], plan.spans.slots[i].count)) * line),
                                     font: d.font, ink: UIColor.secondaryLabel.resolvedColor(with: traits)))
            }
        }
        if !w.list {
            for s in plan.spans.segments {
                d.pieces.append(piece(s.event, x: cell * CGFloat(s.from) + 1.5, width: cell * CGFloat(s.to - s.from + 1) - 3, line: s.lane))
            }
        }
        // Only as tall as it needs: every one of them is kept in memory.
        d.size = CGSize(width: w.width, height: CGFloat(plan.rooms.max() ?? 0) * line + ceil(d.font.lineHeight) + 4)
        return d
    }

    // MARK: Drawing (any thread)

    func image() -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { r in
            let ctx = r.cgContext
            // The dots of one day are cut out of one round-ended bar.
            let shared = pieces.filter { $0.corner < 0 }
            if !shared.isEmpty {
                ctx.saveGState()
                let ends = UIBezierPath()
                for run in Dictionary(grouping: shared, by: { Int($0.rect.midX / (size.width / 7)) }).values {
                    ends.append(UIBezierPath(roundedRect: run.dropFirst().reduce(run[0].rect) { $0.union($1.rect) }, cornerRadius: 3.5))
                }
                ends.addClip()
                for p in shared { p.color.withAlphaComponent(p.opacity).setFill(); ctx.fill(p.rect) }
                ctx.restoreGState()
            }
            for p in pieces where p.corner >= 0 {
                ctx.saveGState()
                ctx.setAlpha(p.opacity)
                if p.title.isEmpty, p.mark == nil, p.glyph == nil, p.fill == nil {
                    p.color.setFill()
                    UIBezierPath(roundedRect: p.rect, cornerRadius: p.corner).fill()
                } else {
                    pill(p, ctx)
                }
                ctx.restoreGState()
            }
            for w in words {
                let text = NSAttributedString(string: w.text, attributes: [.font: w.font, .foregroundColor: w.ink])
                let s = text.size()
                switch w.align {
                case .top: text.draw(at: CGPoint(x: w.at.x - s.width / 2, y: w.at.y))
                case .middle: text.draw(at: CGPoint(x: w.at.x - s.width / 2, y: w.at.y - s.height / 2))
                case .trailing: text.draw(at: CGPoint(x: w.at.x - s.width, y: w.at.y - s.height / 2))
                }
            }
        }.cgImage
    }

    /// As on the Mac: an all-day event its symbol and title in its colour on a tint of it; one with a time a
    /// short stick of the colour and the title in the text colour; a reminder its round box.
    private func pill(_ p: Piece, _ ctx: CGContext) {
        let r = p.rect, shape = UIBezierPath(roundedRect: r, cornerRadius: p.corner)
        if let fill = p.fill { fill.setFill(); shape.fill() }
        var x = r.minX + 4
        if let name = p.glyph,
           let sign = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 8)
               .applying(UIImage.SymbolConfiguration(paletteColors: p.inside.map { [$0, p.color] } ?? [p.color]))) {
            sign.draw(at: CGPoint(x: x, y: r.midY - sign.size.height / 2))
            x += sign.size.width + 3
        } else if let mark = p.mark {
            mark.setFill()
            UIBezierPath(roundedRect: CGRect(x: x, y: r.midY - 5.5, width: 3, height: 11), cornerRadius: 1.5).fill()
            x += 6
        }
        let room = r.maxX - 4 - x
        if room > 2 {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let high = ceil(font.lineHeight)
            NSAttributedString(string: p.title, attributes: [.font: font, .foregroundColor: p.ink, .paragraphStyle: style])
                .draw(in: CGRect(x: x, y: r.midY - high / 2, width: room, height: high))
        }
        if let crossed = p.crossed {
            shape.addClip()
            ctx.setAlpha(p.opacity * 0.65)
            crossed.setStroke()
            ctx.setLineWidth(1.2)
            for from in stride(from: r.minX - r.height, to: r.maxX, by: 8) {
                ctx.move(to: CGPoint(x: from, y: r.minY))
                ctx.addLine(to: CGPoint(x: from + r.height, y: r.maxY))
            }
            ctx.strokePath()
        }
    }
}

/// Draws the weeks beside the main thread and keeps the last ones.
@MainActor final class WeekPainter {
    static let shared = WeekPainter()

    private final class Key: NSObject {
        let drawing: WeekDrawing
        private let mark: Int
        init(_ d: WeekDrawing) { drawing = d; mark = d.hashValue }
        override var hash: Int { mark }
        override func isEqual(_ other: Any?) -> Bool { (other as? Key).map { $0.mark == mark && $0.drawing == drawing } ?? false }
    }

    private let kept: NSCache<Key, CGImage> = { let c = NSCache<Key, CGImage>(); c.totalCostLimit = 60_000_000; return c }()
    private let desk: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 3
        q.qualityOfService = .userInteractive
        return q
    }()

    func picture(_ drawing: WeekDrawing, then: @escaping @MainActor (CGImage?) -> Void) {
        let key = Key(drawing)
        if let hit = kept.object(forKey: key) { return then(hit) }
        desk.addOperation {
            let image = drawing.image()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let image { self.kept.setObject(image, forKey: key, cost: image.bytesPerRow * image.height) }
                    then(image)
                }
            }
        }
    }
}
#endif
