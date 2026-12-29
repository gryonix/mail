#if os(iOS)
import SwiftUI
import UIKit

/// The block "New Event" that a long press on an empty hour puts under the finger, as in Apple's Calendar
/// (filmed in the simulator, iOS 27, 2026-12-24): it grows out of the finger, an hour long and centred on it,
/// goes wherever the finger goes, with the nearest quarter of an hour named in the margin; at the top and the
/// bottom the hours run on under it, at the sides the days turn. Let go, it settles on that quarter and the
/// sheet for a new event comes up; it stays behind the sheet until that is closed.
///
/// It is worked out once a frame and read only by its own small view, so the page of hours is not made again
/// while the finger moves.
@MainActor
@Observable
final class NewBlock {
    /// The hours as they are on the screen, measured from the top left of their scroll view.
    struct Field: Equatable {
        /// Under the all-day events, and above the bars that float over the hours.
        var top: CGFloat = 0, bottom: CGFloat = 600
        var hour: CGFloat = 50, gutter: CGFloat = 64
        /// One day's width, and how many days are side by side.
        var column: CGFloat = 300, columns = 1
        var width: CGFloat { gutter + column * CGFloat(columns) + 8 }
    }

    private(set) var shown = false
    private(set) var frame = CGRect.zero
    /// The quarter it would be put down on (":15"); nothing at a full hour, which has its own label.
    private(set) var quarter = ""
    private(set) var quarterY: CGFloat = 0
    /// The finger has moved: the two handles show.
    private(set) var moved = false
    /// Pages the finger asked for by staying at a side, and which way the last one goes.
    private(set) var turns = 0
    @ObservationIgnored private(set) var turnStep = 1

    @ObservationIgnored var field = Field()
    /// The sheet of the new event is up: the block waits behind it.
    @ObservationIgnored var sheetIsUp = false
    @ObservationIgnored private(set) var held = false
    @ObservationIgnored private weak var scroll: UIScrollView?
    /// In the scroll view as it is seen, not in the hours, which may run under the finger.
    @ObservationIgnored private var finger = CGPoint.zero
    @ObservationIgnored private var from = CGPoint.zero
    @ObservationIgnored private var originX: CGFloat = 0
    @ObservationIgnored private var minutes = 60.0
    @ObservationIgnored private var start = 0.0
    @ObservationIgnored private var sideTime = 0.0
    @ObservationIgnored private var edgeTime = 0.0
    @ObservationIgnored private var beat: Beat?

    /// Where the finger is; called for every step of the press.
    func follow(_ g: UIGestureRecognizer) {
        if !held, g.state == .began { scroll = g.view.flatMap { hours(in: $0, under: g) } }
        guard let scroll, g.state != .cancelled, g.state != .failed else { return }
        let p = g.location(in: scroll)
        finger = CGPoint(x: p.x - scroll.contentOffset.x, y: p.y - scroll.contentOffset.y)
        if held, hypot(finger.x - from.x, finger.y - from.y) > 6, !moved {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.6)) { moved = true }
        }
    }

    /// The scroll view of the hours. SwiftUI hangs the press on a view as big as the screen, so it is looked
    /// for among what lies under the finger.
    private func hours(in view: UIView, under g: UIGestureRecognizer) -> UIScrollView? {
        guard !view.isHidden, view.bounds.contains(g.location(in: view)) else { return nil }
        if let s = view as? UIScrollView, abs(s.contentSize.height - field.hour * 24) < 2 { return s }
        for sub in view.subviews.reversed() { if let s = hours(in: sub, under: g) { return s } }
        return nil
    }

    /// The finger rested on an empty hour of a day.
    func begin(minutes: Double) {
        guard scroll != nil else { return }
        self.minutes = min(max(minutes, 15), 24 * 60)
        from = finger
        originX = field.gutter + field.column * CGFloat(column)
        held = true
        moved = false
        sideTime = 0
        edgeTime = 0
        place()
        withAnimation(UIAccessibility.isReduceMotionEnabled ? .easeOut(duration: 0.15) : .spring(response: 0.2, dampingFraction: 0.5)) { shown = true }
        beat = Beat { [weak self] in self?.step($0) }
    }

    /// The finger was lifted: the day's place among those on screen, and the minutes since its midnight.
    func drop() -> (column: Int, minutes: Double) {
        let day = column
        rest()
        withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
            quarter = ""
            moved = true
            frame.origin = CGPoint(x: field.gutter + field.column * CGFloat(day), y: start / 60 * field.hour - (scroll?.contentOffset.y ?? 0) + 1)
        }
        return (day, start)
    }

    func hide() {
        rest()
        guard shown else { return }
        withAnimation(.easeOut(duration: 0.2)) { shown = false; quarter = "" }
    }

    private func rest() {
        held = false
        beat = nil
    }

    private var column: Int {
        min(max(Int((finger.x - field.gutter) / max(field.column, 1)), 0), field.columns - 1)
    }

    private func step(_ dt: Double) {
        guard held, let scroll else { return }
        if moved {
            run(scroll, dt)
            turn(dt)
        }
        place()
    }

    /// At the top or the bottom the hours run on, faster the further the finger is past the edge.
    private func run(_ scroll: UIScrollView, _ dt: Double) {
        let height = minutes / 60 * field.hour
        let above = field.top - (finger.y - height / 2), below = finger.y + height / 2 - field.bottom
        guard height < field.bottom - field.top, max(above, below) > 0 else { edgeTime = 0; return }
        // Starts gently.
        edgeTime += dt
        let speed = (120 + 380 * min(max(above, below) / 60, 1)) * min(edgeTime / 0.35, 1)
        let least = -scroll.adjustedContentInset.top
        let most = max(scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height, least)
        let y = min(max(scroll.contentOffset.y + (above > below ? -speed : speed) * dt, least), most)
        if y != scroll.contentOffset.y { scroll.contentOffset.y = y }
    }

    /// At a side the days turn: soon, then one every second.
    private func turn(_ dt: Double) {
        let side = finger.x > field.width - 20 ? 1 : finger.x < 20 ? -1 : 0
        guard side != 0 else { sideTime = 0; return }
        sideTime += dt
        guard sideTime > 0.35 else { return }
        sideTime = -0.65
        turnStep = side
        turns += 1
    }

    private func place() {
        guard let scroll else { return }
        let height = minutes / 60 * field.hour, offset = scroll.contentOffset.y
        // Whole on the screen, and within the day.
        var y = min(max(finger.y - height / 2, field.top), max(field.bottom - height, field.top))
        y = min(max(y, -offset), max(24 * field.hour - height, 0) - offset)
        start = min(max(((y + offset) / field.hour * 4).rounded() * 15, 0), max(24 * 60 - minutes, 0))
        let next = CGRect(x: originX + finger.x - from.x, y: y, width: field.column - 3, height: height - 2)
        if next != frame { frame = next }
        let part = Int(start) % 60, name = part == 0 ? "" : String(format: ":%02d", part), nameY = start / 60 * field.hour - offset
        if name != quarter { quarter = name }
        if nameY != quarterY { quarterY = nameY }
    }

    /// Once for every frame of the screen, for as long as it is kept.
    private final class Beat: NSObject {
        private final class Target: NSObject {
            let run: (Double) -> Void
            private var last: CFTimeInterval?
            init(_ run: @escaping (Double) -> Void) { self.run = run }
            @objc func tick(_ link: CADisplayLink) {
                let now = link.timestamp
                run(min(last.map { now - $0 } ?? 0, 0.05))
                last = now
            }
        }
        private let link: CADisplayLink
        init(_ run: @escaping (Double) -> Void) {
            // The link keeps its target, not this object, so that letting go of this stops it.
            link = CADisplayLink(target: Target(run), selector: #selector(Target.tick))
            super.init()
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
        }
        deinit { link.invalidate() }
    }
}

struct NewBlockView: View {
    let block: NewBlock
    /// Asked only while the block is there.
    let color: () -> Color

    var body: some View {
        let narrow = block.frame.width < 70
        let color = block.shown ? color() : .clear
        ZStack(alignment: .topLeading) {
            if !block.quarter.isEmpty {
                Text(verbatim: block.quarter)
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(width: block.field.gutter - 7, alignment: .trailing)
                    .offset(y: block.quarterY - 8)
            }
            // The place stands still in the layout, so that the block grows around its own middle.
            ZStack {
                if block.shown {
                    RoundedRectangle(cornerRadius: 5).fill(color.opacity(0.95))
                        .overlay(alignment: .topLeading) {
                            Text("Новое событие")
                                .font(narrow ? .caption2.weight(.medium) : .subheadline.weight(.medium)).foregroundStyle(.white)
                                .lineLimit(narrow ? 2 : 1)
                                .padding(.horizontal, narrow ? 4 : 11).padding(.vertical, narrow ? 3 : 5)
                        }
                        .overlay(alignment: .topTrailing) { if block.moved { dot(color).offset(x: narrow ? -4 : -12, y: -4.5) } }
                        .overlay(alignment: .bottomLeading) { if block.moved { dot(color).offset(x: narrow ? 4 : 11, y: 4.5) } }
                        .transition(.asymmetric(insertion: UIAccessibility.isReduceMotionEnabled ? .opacity : .scale(scale: 0.4).combined(with: .opacity), removal: .opacity))
                }
            }
            .frame(width: max(block.frame.width, 0), height: max(block.frame.height, 0))
            .offset(x: block.frame.minX, y: block.frame.minY)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .allowsHitTesting(false)
    }

    private func dot(_ color: Color) -> some View {
        Circle().fill(.white).overlay(Circle().strokeBorder(color, lineWidth: 1)).frame(width: 9, height: 9)
            .transition(.scale)
    }
}
#endif
