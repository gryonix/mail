#if os(macOS)
import AppKit
import SwiftUI

/// Where the column with the list stands in the window: the bar of the sections fills the toolbar over it, from the line
/// on its left to the line on its right. A section without a list keeps the place of the last one.
@MainActor @Observable
final class MacListColumn {
    static let shared = MacListColumn()
    var column: ClosedRange<CGFloat>?
    /// Where the toolbar has put the bar. Asked only while the sidebar is folded away and the bar stands right of its button:
    /// the toolbar moves for half a second after the columns, and a bar as wide as that said for a moment made the window grow.
    var place: CGFloat = 0
    /// Between the strip and the lines on both sides. The toolbar gives half of it by itself, on the left and before what follows.
    static let gap: CGFloat = 8

    /// Up to where the next button of the toolbar may begin, right of the line.
    var width: CGFloat {
        guard let column else { return 340 }
        let start = column.lowerBound > 100 ? column.lowerBound + Self.gap / 2 : max(place, 170)
        return max(170, column.upperBound - start + Self.gap / 2)
    }
}

extension View {
    /// The column with the list of a section.
    func macListColumn() -> some View { modifier(ListColumnPlace()) }
}

private struct ListColumnPlace: ViewModifier {
    @Environment(\.sectionShown) private var shown
    @State private var column: ClosedRange<CGFloat>?

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: ClosedRange<CGFloat>.self) { let f = $0.frame(in: .global); return f.minX...max(f.minX, f.maxX) } action: { column = $0 }
            .onChange(of: shown ? column : nil, initial: true) { _, now in
                if let now, now.upperBound - now.lowerBound > 100, MacListColumn.shared.column != now { MacListColumn.shared.column = now }
            }
    }
}

/// The sections over the list. Apple's own switch, as wide as its names need, in a strip that is scrolled when they do not
/// all fit, as the bar at the bottom of the iPhone (`TabStrip`); when they fit, it fills the strip.
struct MacSectionBar: View {
    let names: [String]
    @Binding var chosen: String
    private var column: MacListColumn { .shared }

    var body: some View {
        SectionStrip(names: names, titles: names.map { TabBarLayout.title[$0] ?? $0 }, chosen: $chosen)
            .frame(height: 36)
            .glassEffect(.regular, in: .capsule)
            .padding(.leading, MacListColumn.gap / 2)
            .padding(.trailing, MacListColumn.gap * 1.5)
            .background { ToolbarPlace() }
            .frame(width: column.width)
    }
}

/// The toolbar places the bar; its width follows from where that is.
private struct ToolbarPlace: NSViewRepresentable {
    final class Probe: NSView {
        private var watching: NSObjectProtocol?
        override func viewDidMoveToWindow() {
            if let watching { NotificationCenter.default.removeObserver(watching) }
            // It is the toolbar's view around the bar that is moved, which tells no one below it.
            watching = window.map { NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: $0, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.tell() }
            } }
        }
        override func layout() { super.layout(); tell() }
        private func tell() {
            guard window != nil, bounds.width > 0 else { return }
            // The place the toolbar gave, not the bar in it: that one hangs over both ends while the place still grows.
            var place: NSView = self
            while let up = place.superview, !String(describing: type(of: place)).contains("ToolbarItemViewer") { place = up }
            guard place.superview != nil else { return }
            let x = place.convert(place.bounds, to: nil).minX
            guard x > 0, abs(MacListColumn.shared.place - x) > 0.5 else { return }
            DispatchQueue.main.async { MacListColumn.shared.place = x }
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ v: Probe, context: Context) {}
}

private struct SectionStrip: NSViewRepresentable {
    let names: [String]
    let titles: [String]
    @Binding var chosen: String

    func makeNSView(context: Context) -> MacStrip { MacStrip() }

    func updateNSView(_ strip: MacStrip, context: Context) {
        strip.onSelect = { chosen = names[$0] }
        strip.onMenu = { SectionMenuMac.menu(for: names[$0]) }
        strip.fill(titles)
        strip.choose(names.firstIndex(of: chosen))
    }
}

final class MacStrip: NSScrollView {
    var onSelect: ((Int) -> Void)?
    var onMenu: ((Int) -> NSMenu)?
    let control = Switch()
    private let row = Row()

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        hasHorizontalScroller = false
        hasVerticalScroller = false
        verticalScrollElasticity = .none
        horizontalScrollElasticity = .allowed
        automaticallyAdjustsContentInsets = false
        contentView.drawsBackground = false
        wantsLayer = true
        layer?.masksToBounds = true
        control.trackingMode = .selectOne
        control.controlSize = .extraLarge
        control.borderShape = .capsule
        control.target = self
        control.action = #selector(picked)
        control.setAccessibilityLabel(String(localized: "Раздел"))
        control.strip = self
        row.control = control
        row.addSubview(control)
        documentView = row
        NotificationCenter.default.addObserver(self, selector: #selector(wasMoved), name: NSView.boundsDidChangeNotification, object: contentView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    func fill(_ titles: [String]) {
        guard titles != (0..<control.segmentCount).map({ control.label(forSegment: $0) ?? "" }) else { return }
        control.segmentCount = titles.count
        for (i, title) in titles.enumerated() { control.setLabel(title, forSegment: i) }
        needsLayout = true
    }

    /// Picked here and not yet told back: "My Day" is opened by way of Mail, and until then the old section is still
    /// said to be the chosen one. The strip ran back to it and then jumped.
    private var awaited: (now: Int, before: Int)?, told: Int?

    func choose(_ i: Int?) {
        told = i
        if let awaited {
            if i == awaited.before { return }
            self.awaited = nil
        }
        guard control.selectedSegment != i ?? -1 else { return }
        control.selectedSegment = i ?? -1
        if let i { reveal(i, animated: window != nil) }
    }

    @objc fileprivate func picked() {
        let i = control.selectedSegment
        guard i >= 0 else { return }
        reveal(i, animated: true)
        if let told, told != i {
            awaited = (i, told)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard let self, awaited?.now == i else { return }
                awaited = nil
                choose(self.told)
            }
        }
        onSelect?(i)
    }

    // MARK: Layout

    /// What each name needs, with the room around it that Apple's switch gives.
    private var needs: [CGFloat] {
        let font = control.font ?? .systemFont(ofSize: 13)
        return (0..<control.segmentCount).map { ceil(((control.label(forSegment: $0) ?? "") as NSString).size(withAttributes: [.font: font]).width) + 28 }
    }

    private var laidOut: (width: CGFloat, names: [CGFloat]) = (0, [])

    /// Where the strip stands. The toolbar makes a new one for almost every section: it goes on from where the last one was.
    private static var last: CGFloat?
    @objc private func wasMoved() { if window != nil, laidOut.width > 0 { Self.last = min(max(0, moved), most) } }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let needs = needs, all = needs.reduce(0, +)
        guard bounds.width > 0, laidOut.width != bounds.width || laidOut.names != needs else { return }
        let before = laidOut.width == 0 ? Self.last : nil
        laidOut = (bounds.width, needs)
        // With room to spare every name gets the same share of it.
        let spare = max(0, bounds.width - all) / CGFloat(max(1, needs.count))
        for (i, w) in needs.enumerated() { control.setWidth(w + spare, forSegment: i) }
        control.sizeToFit()
        let fits = control.frame.width <= bounds.width + CGFloat(needs.count) * 3
        row.frame = NSRect(x: 0, y: 0, width: fits ? bounds.width : control.frame.width, height: bounds.height)
        control.frame = NSRect(x: 0, y: (bounds.height - control.frame.height) / 2, width: row.frame.width, height: control.frame.height)
        horizontalScrollElasticity = fits ? .none : .allowed
        if let before { scroll(to: min(max(0, before), most)) }
        guard control.selectedSegment >= 0 else { return }
        guard before != nil else { return reveal(control.selectedSegment, animated: false) }
        DispatchQueue.main.async { [weak self] in
            guard let self, control.selectedSegment >= 0 else { return }
            reveal(control.selectedSegment, animated: true)
        }
    }

    // MARK: Scrolling

    private var most: CGFloat { max(0, row.frame.width - bounds.width) }

    /// How far the strip has been moved. The system's view stops at the ends: what is pulled beyond them, the names go by themselves.
    private var moved: CGFloat { contentView.bounds.minX - control.frame.minX }

    private func scroll(to x: CGFloat) {
        let inside = min(max(0, x), most)
        contentView.setBoundsOrigin(NSPoint(x: inside, y: 0))
        reflectScrolledClipView(contentView)
        control.setFrameOrigin(NSPoint(x: inside - x, y: control.frame.minY))
    }

    /// A name in sight, and a little of the next one, which says that there is more.
    fileprivate func reveal(_ i: Int, animated: Bool) {
        guard most > 0.5 else { return }
        let more: CGFloat = 34, left = (0..<i).reduce(0) { $0 + control.width(forSegment: $1) }, right = left + control.width(forSegment: i)
        var x = moved
        if left - more < x { x = left - more }
        if right + more > x + bounds.width { x = right + more - bounds.width }
        x = min(max(0, x), most)
        guard abs(x - moved) > 0.5 else { return }
        stopGliding()
        guard animated, !Motion.reduces else { return scroll(to: x) }
        control.setFrameOrigin(NSPoint(x: 0, y: control.frame.minY))
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.4
            c.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0.2, 0.1, 1)
            contentView.animator().setBoundsOrigin(NSPoint(x: x, y: 0))
        }
    }

    /// A mouse wheel turns up and down only: here that is to the side.
    override func scrollWheel(with event: NSEvent) {
        guard most > 0.5 else { return }
        stopGliding()
        guard !event.hasPreciseScrollingDeltas, event.scrollingDeltaX == 0, event.scrollingDeltaY != 0 else { return super.scrollWheel(with: event) }
        let x = min(max(0, contentView.bounds.minX - event.scrollingDeltaY * 24), most)
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.18
            contentView.animator().setBoundsOrigin(NSPoint(x: x, y: 0))
        }
    }

    // MARK: The mouse, as the finger on the iPhone's strip

    /// Where the names stand in the control.
    fileprivate func names(of i: Int) -> ClosedRange<CGFloat> {
        let all = (0..<control.segmentCount).map { control.width(forSegment: $0) }, sum = max(1, all.reduce(0, +))
        let k = control.bounds.width / sum, left = all.prefix(i).reduce(0, +) * k
        return left...(left + all[i] * k)
    }

    /// Whether the press took the glass itself. Beside it the strip is what is moved.
    fileprivate func isOnGlass(_ event: NSEvent) -> Bool {
        let i = control.selectedSegment
        return i >= 0 && names(of: i).contains(control.convert(event.locationInWindow, from: nil).x)
    }

    fileprivate var scrolls: Bool { most > 0.5 }

    /// Pressed beside the glass: the strip goes with the mouse, and on by itself when it is let go in motion.
    /// False when the mouse did not move: that was a click on a name.
    fileprivate func drag(from down: NSEvent) -> Bool {
        stopGliding()
        let from = moved, start = down.locationInWindow.x
        var moving = false, trail: [(t: TimeInterval, x: CGFloat)] = []
        while let e = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let x = e.locationInWindow.x
            if e.type == .leftMouseUp {
                guard moving else { NSApp.postEvent(e, atStart: true); return false }
                let last = trail.last { e.timestamp - $0.t > 0.03 } ?? trail.first
                let fresh = trail.last.map { e.timestamp - $0.t < 0.08 } ?? false
                let pace = last.map { fresh && e.timestamp > $0.t ? -(x - $0.x) / CGFloat(e.timestamp - $0.t) : 0 } ?? 0
                glide(at: pace)
                return true
            }
            if !moving, abs(x - start) > 3 { moving = true }
            guard moving else { continue }
            trail = trail.suffix(12) + [(e.timestamp, x)]
            scroll(to: pulled(from - (x - start)))
        }
        return moving
    }

    /// Beyond its end the strip follows less and less.
    private func pulled(_ x: CGFloat) -> CGFloat {
        func less(_ over: CGFloat) -> CGFloat { (1 - 1 / (over * 0.55 / bounds.width + 1)) * bounds.width }
        return x < 0 ? -less(-x) : x > most ? most + less(x - most) : x
    }

    private var gliding: CADisplayLink?, pace: CGFloat = 0, pull: (() -> CGFloat?)?

    fileprivate func stopGliding() { gliding?.invalidate(); gliding = nil; pull = nil }

    private func start() {
        gliding?.invalidate()
        gliding = displayLink(target: self, selector: #selector(step))
        gliding?.add(to: .main, forMode: .common)
    }

    private func glide(at pace: CGFloat) {
        self.pace = Motion.reduces ? 0 : pace
        start()
    }

    /// The glass is led by Apple's switch; the strip goes along beneath it, so that every name comes under it:
    /// at its end when the mouse is at the strip's.
    fileprivate func followGlass(from down: NSEvent) {
        stopGliding()
        let held = convert(down.locationInWindow, from: nil).x, offset = moved, edge: CGFloat = 30
        pull = { [weak self] in
            guard let self, let window else { return nil }
            let x = convert(pointer?() ?? window.mouseLocationOutsideOfEventStream, from: nil).x
            guard abs(x - held) > 3 else { return nil }
            let way = x > held ? max(edge, bounds.width - edge - held) : max(edge, held - edge)
            return offset + ((x > held ? most : 0) - offset) * min(1, abs(x - held) / way)
        }
        start()
    }
    /// For the test copy, whose mouse is not the real one.
    var pointer: (() -> NSPoint)?

    @objc private func step(_ link: CADisplayLink) {
        guard window != nil else { return stopGliding() }
        let dt = CGFloat(min(0.05, max(0.001, link.targetTimestamp - link.timestamp))), x = moved
        if let pull {
            guard let goal = pull(), abs(goal - x) > 0.1 else { return }
            return scroll(to: x + (goal - x) * (1 - exp(-dt / 0.03)))
        }
        let end = min(max(0, x), most)
        if abs(end - x) > 0.3 {
            // Over the end: what is left of the pace is caught and the strip comes back, without swinging.
            let k: CGFloat = 14
            pace += (-k * k * (x - end) - 2 * k * pace) * dt
        } else if abs(pace) < 8 {
            scroll(to: end)
            return stopGliding()
        } else { pace *= exp(-dt / 0.42) }
        scroll(to: x + pace * dt)
    }

    /// The narrow band over and under the names belongs to them.
    private final class Row: NSView {
        weak var control: Switch?
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) { control?.mouseDown(with: event) }
        override func menu(for event: NSEvent) -> NSMenu? { control?.menu(for: event) }
    }

    final class Switch: NSSegmentedControl {
        fileprivate weak var strip: MacStrip?
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func menu(for event: NSEvent) -> NSMenu? {
            guard let strip else { return nil }
            let x = convert(event.locationInWindow, from: nil).x
            return (0..<segmentCount).first { strip.names(of: $0).contains(x) }.flatMap { strip.onMenu?($0) }
        }

        override func mouseDown(with event: NSEvent) {
            guard let strip, strip.scrolls else { return super.mouseDown(with: event) }
            if strip.isOnGlass(event) {
                strip.followGlass(from: event)
                super.mouseDown(with: event)
                strip.stopGliding()
                if selectedSegment >= 0 { strip.reveal(selectedSegment, animated: true) }
            } else if !strip.drag(from: event) {
                super.mouseDown(with: event)
            }
        }
    }
}
#endif
