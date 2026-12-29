#if os(iOS)
import UIKit

/// Apple's own `UITabBar`, as wide as its buttons need, in a strip of glass that is scrolled with the finger.
/// The drop of glass is the system's. It sleeps while the strip is scrolled and wakes for a touch
/// that chooses; taken by the chosen button and pulled, it takes the strip along to the side it is pulled to.
@MainActor
final class TabStrip: UIView {
    /// How far the lifted drop may rise over the glass: the view is that much higher than the strip, above and below.
    static let rise: CGFloat = 20

    var onSelect: ((Int) -> Void)?

    private let track = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let clip = UIView(), clipMask = CAShapeLayer(), scroll = Scroll(), bar = UITabBar()
    private let glowMask = CAShapeLayer()
    /// At the side the pictures stand without words, and one cut in two looks broken: there they fade at the ends.
    private let fade = CAGradientLayer()
    /// A bar gathers the glass of all that lies in it, so the inner bar's own would show beside the strip. Here it is by itself.
    private let apart = UIVisualEffectView(effect: UIGlassContainerEffect())
    private let tap = TapGate(), pull = Pull()
    private var guarded: [ObjectIdentifier] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        // Where there is much room the bar would push its buttons together in the middle.
        traitOverrides.horizontalSizeClass = .compact
        track.cornerConfiguration = .capsule()
        track.isUserInteractionEnabled = false
        addSubview(track)
        addSubview(clip)
        clip.layer.mask = clipMask
        clip.addSubview(scroll)
        scroll.addSubview(apart)
        apart.contentView.addSubview(bar)
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.scrollsToTop = false
        scroll.clipsToBounds = false
        scroll.alwaysBounceHorizontal = true
        scroll.delegate = self
        let clear = UITabBarAppearance()
        clear.configureWithTransparentBackground()
        bar.standardAppearance = clear
        bar.scrollEdgeAppearance = clear
        bar.delegate = self
        tap.isOnDrop = { [weak self] in self?.isOnDrop($0) ?? false }
        pull.isOnDrop = tap.isOnDrop
        pull.addTarget(self, action: #selector(pulled))
        for g in [tap, pull] as [UIGestureRecognizer] {
            g.cancelsTouchesInView = false
            g.delaysTouchesEnded = false
            g.delegate = self
            addGestureRecognizer(g)
        }
        // The strip's own finger asks first where it was put down.
        scroll.panGestureRecognizer.require(toFail: pull)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    // MARK: Buttons

    /// On its end, at the side of an iPhone Duo: the whole strip is turned by a quarter, scrolling, drop and all, and made as
    /// narrow as Apple's bar is there. `place` is where it is to be seen.
    func stand(in place: CGRect, _ items: [(title: String, image: UIImage?)], button: CGFloat) {
        let k = place.width / Self.lying
        transform = .identity
        // Also while the phone lies on its side, where the bar would make itself flat.
        traitOverrides.verticalSizeClass = .regular
        updateTraitsIfNeeded()
        bounds = CGRect(x: 0, y: 0, width: place.height / k, height: Self.lying + 2 * Self.rise)
        center = CGPoint(x: place.midX, y: place.midY)
        transform = CGAffineTransform(rotationAngle: .pi / 2).scaledBy(x: k, y: k)
        // The buttons lie on their side with it; their pictures are drawn upright.
        fill(items.map { ("", $0.image.map { Self.upright($0, larger: 1 / k) }) }, width: max(CGFloat(items.count) * button / k + 8, place.height / k), margin: 0, height: 83)
        for (item, said) in zip(bar.items ?? [], items) { item.accessibilityLabel = said.title }
        // It lies in Apple's own glass.
        track.isHidden = true
        if clip.layer.mask !== fade {
            fade.startPoint = CGPoint(x: 0, y: 0.5)
            fade.endPoint = CGPoint(x: 1, y: 0.5)
            clip.layer.mask = fade
            fade.mask = clipMask
        }
        scrolled()
    }

    /// The height of Apple's bar at the bottom.
    private static let lying: CGFloat = 62

    func lie() {
        transform = .identity
        track.isHidden = false
        fade.mask = nil
        clip.layer.mask = clipMask
        traitOverrides.remove(UITraitVerticalSizeClass.self)
        updateTraitsIfNeeded()
    }

    private static func upright(_ image: UIImage, larger: CGFloat) -> UIImage {
        let size = CGSize(width: image.size.height * larger, height: image.size.width * larger)
        return UIGraphicsImageRenderer(size: size).image { c in
            c.cgContext.translateBy(x: size.width / 2, y: size.height / 2)
            c.cgContext.rotate(by: -.pi / 2)
            c.cgContext.scaleBy(x: larger, y: larger)
            image.draw(at: CGPoint(x: -image.size.width / 2, y: -image.size.height / 2))
        }.withRenderingMode(.alwaysTemplate)
    }

    /// `margin` is what Apple's bar leaves free beside its buttons, both sides together.
    func fill(_ items: [(title: String, image: UIImage?)], width: CGFloat, margin: CGFloat, height: CGFloat) {
        bar.items = items.enumerated().map { UITabBarItem(title: $1.title, image: $1.image, tag: $0) }
        rest()
        bar.frame.size = CGSize(width: width + margin, height: height)
        bar.layoutIfNeeded()
        need = width
        settle()
    }

    /// How wide the row of buttons is to be.
    private var need: CGFloat = 0

    var chosen: Int? {
        get { bar.selectedItem?.tag }
        set {
            let item = newValue.flatMap { n in bar.items?.first { $0.tag == n } }
            if bar.selectedItem !== item { bar.selectedItem = item }
        }
    }

    /// For VoiceOver, in the place of the bar below.
    var spoken: UIView { bar }

    private var row: (parent: UIView, buttons: [UIView])? { TabButtons.groups(in: bar.subviews).first }

    /// A button's place in this view, also where it is scrolled out of sight.
    func box(_ i: Int) -> CGRect? {
        guard let all = row?.buttons, all.indices.contains(i) else { return nil }
        return all[i].convert(all[i].bounds, to: self)
    }

    private var strip: CGRect { bounds.insetBy(dx: 0, dy: Self.rise) }

    /// The row of buttons exactly over the strip, without the glass the bar brings itself: the strip's stays where it is.
    func settle() {
        UIView.performWithoutAnimation {
            if swell == nil { track.frame = strip }
            clip.frame = bounds
            if scroll.frame != bounds { scroll.frame = bounds }
            bar.layoutIfNeeded()
            // On its side the phone's bar leaves more free beside its buttons than it says, and it says so late after a turn.
            if let short = row.map({ need - $0.parent.bounds.width }), short > 0.5, bar.frame.width < 2 * need {
                bar.frame.size.width += short
                bar.layoutIfNeeded()
            }
            guard let row else { return }
            let at = row.parent.convert(row.parent.bounds, to: bar)
            // No more beside the first and the last button than above and below them.
            let origin = CGPoint(x: -at.minX, y: Self.rise - at.minY)
            if bar.frame.origin != origin { bar.frame.origin = origin }
            let size = CGSize(width: max(at.width, strip.width), height: bounds.height)
            if scroll.contentSize != size { scroll.contentSize = size }
            // With every button in sight it is Apple's bar as it is.
            let scrolls = most > 0.5
            if scroll.isScrollEnabled != scrolls { scroll.isScrollEnabled = scrolls; tap.isEnabled = scrolls }
            let all = CGRect(origin: .zero, size: size)
            if apart.frame != all { apart.frame = all }
            for v in [apart, apart.contentView, bar] + bar.subviews { Self.bare(v) }
            for g in bar.gestureRecognizers ?? [] where !guarded.contains(ObjectIdentifier(g)) {
                guarded.append(ObjectIdentifier(g))
                g.require(toFail: tap)
            }
            scrolled()
        }
    }

    /// The bar has turned or changed its size: whatever still moves belongs to the old one.
    private func rest() {
        stopGliding()
        swell?.invalidate()
        swell = nil
        still = 0
        track.transform = .identity
    }

    private static func bare(_ v: UIView) {
        for l in glass(of: v) {
            // An empty mask as well: a touch makes the bar show the layer again.
            if l.mask == nil { l.mask = CALayer() }
            if !l.isHidden { l.isHidden = true }
        }
    }

    /// The layers with the glass behind a part of Apple's bar.
    static func glass(of v: UIView) -> [CALayer] {
        layers(of: v, "GlassGroup")
    }

    private static func layers(of v: UIView, _ kind: String) -> [CALayer] {
        ((v.layer.sublayers ?? []) + (v.layer.superlayer?.sublayers ?? [])).filter { l in l.delegate.map { String(describing: type(of: $0)).contains(kind) } ?? false }
    }

    // MARK: Scrolling

    private var most: CGFloat { max(0, scroll.contentSize.width - scroll.bounds.width) }

    /// A button in sight, and a little of the next one, which says that there is more.
    func reveal(_ i: Int, animated: Bool) {
        guard let s = box(i)?.offsetBy(dx: scroll.contentOffset.x, dy: 0) else { return }
        let more: CGFloat = 34
        var x = scroll.contentOffset.x
        if s.minX - more < x { x = s.minX - more }
        if s.maxX + more > x + scroll.bounds.width { x = s.maxX + more - scroll.bounds.width }
        let to = CGPoint(x: min(max(0, x), most), y: 0)
        guard to != scroll.contentOffset else { return }
        guard animated, window != nil, !UIAccessibility.isReduceMotionEnabled else { stopGliding(); scroll.contentOffset = to; return }
        glide(to: to.x)
    }

    private var gliding: CADisplayLink?, goal: CGFloat = 0, pace: CGFloat = 0

    /// Frame by frame and not as an animation of the offset: that one is at its end at once for everything that asks where
    /// the strip stands. The round end was drawn for the end too, and a button on its way in stood over it as a square.
    private func glide(to x: CGFloat) {
        goal = x
        guard gliding == nil else { return }
        pace = 0
        let link = CADisplayLink(target: Gliding(self), selector: #selector(Gliding.step))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        gliding = link
    }

    private func stopGliding() { gliding?.invalidate(); gliding = nil }

    private final class Gliding {
        weak var strip: TabStrip?
        init(_ strip: TabStrip) { self.strip = strip }
        @MainActor @objc func step(_ link: CADisplayLink) { if let strip { strip.glided(link.targetTimestamp - link.timestamp) } else { link.invalidate() } }
    }

    /// A spring without a bounce, as long as Apple's own of half a second.
    private func glided(_ time: CFTimeInterval) {
        // The finger has it.
        if scroll.isTracking || held != nil { return stopGliding() }
        let t = CGFloat(min(time, 1.0 / 30)), w: CGFloat = 2 * .pi / 0.5, away = scroll.contentOffset.x - goal
        let push = (pace + w * away) * t, fade = exp(-w * t), left = (away + push) * fade
        pace = (pace - w * push) * fade
        if abs(left) < 0.3 && abs(pace) < 6 { stopGliding(); scroll.contentOffset.x = goal } else { scroll.contentOffset.x = goal + left }
    }

    /// The drop may rise above the glass, but goes out of sight at the strip's round ends with the buttons.
    private func scrolled() {
        guard strip.width > 0 else { return }
        // As large as the glass is just now: under a finger it swells.
        let strip = track.frame, r = strip.height / 2
        // Little by little: the round end does not cut off at once what was whole a moment ago.
        func end(_ hidden: CGFloat) -> CGFloat { -Self.rise + (r + Self.rise) * min(1, max(0, hidden / 14)) }
        let left = end(scroll.contentOffset.x), right = end(most - scroll.contentOffset.x)
        let path = UIBezierPath(roundedRect: strip, cornerRadius: r)
        path.append(UIBezierPath(rect: CGRect(x: left, y: -Self.rise, width: bounds.width - left - right, height: bounds.height + 2 * Self.rise)))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clipMask.frame = bounds
        clipMask.path = path.cgPath
        if clip.layer.mask === fade {
            func clear(_ hidden: CGFloat) -> CGColor { UIColor.black.withAlphaComponent(1 - min(1, max(0, hidden / 20))).cgColor }
            let soft = min(0.4, 28 / bounds.width), solid = UIColor.black.cgColor
            fade.frame = bounds
            fade.colors = [clear(scroll.contentOffset.x), solid, solid, clear(most - scroll.contentOffset.x)]
            fade.locations = [0.02, soft, 1 - soft, 0.98].map { NSNumber(value: $0) }
        }
        spreadGlow()
        CATransaction.commit()
        for v in [apart, apart.contentView, bar] + bar.subviews { Self.bare(v) }
    }

    /// The light under a finger ends with the bar in here; pulled beyond its end, its edge would stand in the middle of the strip.
    private func spreadGlow() {
        guard let platter = row?.parent.superview,
              let glow = Self.layers(of: platter, "GlowContainer").first?.delegate as? UIView else { return }
        let more = bounds.width, wide = CGRect(x: -more, y: 0, width: platter.bounds.width + 2 * more, height: platter.bounds.height)
        if glow.frame != wide || glow.bounds.origin.x != -more {
            glow.frame = wide
            // What lies in it stays where the finger is.
            glow.bounds.origin.x = -more
            glow.subviews.first?.frame = wide
        }
        // Only inside the glass: at the strip's ends the mask is open for the drop.
        var glass = platter.convert(track.frame, from: self)
        if let by = swelling, let rest = row?.parent.bounds.size {
            let x = 1 + by.width / rest.width, y = 1 + by.height / rest.height, mid = CGPoint(x: platter.bounds.midX, y: platter.bounds.midY)
            glass = CGRect(x: mid.x + (glass.minX - mid.x) / x, y: mid.y + (glass.minY - mid.y) / y, width: glass.width / x, height: glass.height / y)
        }
        glowMask.path = UIBezierPath(roundedRect: glass, cornerRadius: glass.height / 2).cgPath
        if glow.layer.mask !== glowMask { glow.layer.mask = glowMask }
    }

    // MARK: Swelling

    private var swell: CADisplayLink?, still = 0
    /// From a touch until the glass has come to rest: nothing is to be laid out anew under it.
    var isMoving: Bool { swell != nil }

    /// Under a finger Apple's bar swells, and after the drop has landed it goes down again as on a spring: that is what makes
    /// the landing soft. The bar in here does so by itself; the strip's glass, which stands in for its own, goes along.
    private func followSwelling() {
        still = 0
        guard swell == nil else { return }
        let link = CADisplayLink(target: Swelling(self), selector: #selector(Swelling.step))
        link.add(to: .main, forMode: .common)
        swell = link
    }

    private final class Swelling {
        weak var strip: TabStrip?
        init(_ strip: TabStrip) { self.strip = strip }
        @MainActor @objc func step(_ link: CADisplayLink) { if let strip { strip.swollen() } else { link.invalidate() } }
    }

    private func swollen() {
        let by = swelling
        still = by == nil ? still + 1 : 0
        UIView.performWithoutAnimation {
            if let by {
                // As many points at each end as the bar in here gains, so that the ends lie on each other; but that one may be
                // twice as wide, and the round button stands eight points away.
                track.transform = CGAffineTransform(scaleX: 1 + min(by.width, 8) / max(strip.width, 1), y: 1 + by.height / max(strip.height, 1))
            } else { track.transform = .identity }
        }
        scrolled()
        guard still > 60, tap.numberOfTouches == 0, pull.numberOfTouches == 0 else { return }
        swell?.invalidate()
        swell = nil
        settle()
    }

    /// By how many points the bar in here is larger just now than it is at rest. Its layer keeps the size to itself; only what
    /// lies in it, measured from outside, shows it.
    private var swelling: CGSize? {
        guard let row, let shown = row.parent.layer.presentation(), let outside = layer.presentation() else { return nil }
        let now = shown.convert(shown.bounds, to: outside).size, rest = row.parent.bounds.size
        guard rest.width > 0, abs(now.width / rest.width - 1) > 0.0002 else { return nil }
        return CGSize(width: now.width - rest.width, height: now.height - rest.height)
    }

    // MARK: Touches

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { strip.contains(point) }

    private func isOnDrop(_ p: CGPoint) -> Bool { followSwelling(); return chosen.flatMap(box)?.contains(p) ?? false }

    /// The strip goes with the finger that holds the drop: at its end when the finger is at the strip's.
    private var held: (x: CGFloat, offset: CGFloat)?
    @objc private func pulled(_ g: Pull) {
        let x = g.location(in: self).x
        switch g.state {
        case .began: held = (g.start.x, scroll.contentOffset.x)
        case .changed:
            guard let held else { return }
            let edge: CGFloat = 44
            let way = x > held.x ? max(edge, strip.width - edge - held.x) : max(edge, held.x - edge)
            let part = min(1, abs(x - held.x) / way)
            scroll.contentOffset.x = held.offset + ((x > held.x ? most : 0) - held.offset) * part
        default: held = nil
        }
    }

    /// A button under the finger lets go of it once the strip moves.
    private final class Scroll: UIScrollView, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { g === panGestureRecognizer }
        override func touchesShouldCancel(in view: UIView) -> Bool { true }
    }

    /// Holds Apple's own touch back until the finger is up again where it was put down. One that moves is for scrolling.
    private final class TapGate: UIGestureRecognizer {
        var isOnDrop: ((CGPoint) -> Bool)?
        private var start = CGPoint.zero
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            start = location(in: view)
            if isOnDrop?(start) == true { state = .failed }
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            let p = location(in: view)
            if state == .possible, hypot(p.x - start.x, p.y - start.y) > 8 { state = .began } else if state != .possible { state = .changed }
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { state = state == .possible ? .failed : .ended }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .cancelled }
        override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
    }

    /// The finger that took the drop itself.
    private final class Pull: UIGestureRecognizer {
        var isOnDrop: ((CGPoint) -> Bool)?
        private(set) var start = CGPoint.zero
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            start = location(in: view)
            if isOnDrop?(start) != true { state = .failed }
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            if state == .possible { if abs(location(in: view).x - start.x) > 4 { state = .began } } else { state = .changed }
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { state = state == .possible ? .failed : .ended }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .cancelled }
        override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
    }
}

extension TabStrip: UIScrollViewDelegate, UITabBarDelegate, UIGestureRecognizerDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) { scrolled() }
    func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) { onSelect?(item.tag) }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// The system's private button views, by the view they lie in, from the left.
@MainActor
enum TabButtons {
    static func groups(in views: [UIView], but left: UIView? = nil) -> [(parent: UIView, buttons: [UIView])] {
        var groups: [(parent: UIView, buttons: [UIView])] = [], queue = views
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if view === left { continue }
            if String(describing: type(of: view)).contains("TabButton"), let parent = view.superview {
                if let i = groups.firstIndex(where: { $0.parent === parent }) { groups[i].buttons.append(view) } else { groups.append((parent, [view])) }
                continue
            }
            queue.append(contentsOf: view.subviews)
        }
        return groups.map { ($0.parent, $0.buttons.sorted { $0.frame.midX < $1.frame.midX }) }
    }

    /// What a button needs: on its side the phone's bar puts the picture beside the words, not over them.
    /// With `title`: what one like it needs for these words.
    static func width(of button: UIView, saying title: String? = nil) -> CGFloat {
        guard let label = first(UILabel.self, in: button) else { return 64 }
        let words = ceil(title.map { ($0 as NSString).size(withAttributes: [.font: label.font as Any]).width } ?? label.intrinsicContentSize.width)
        if let picture = first(UIImageView.self, in: button), picture.bounds.width > 1,
           abs(picture.convert(picture.bounds, to: button).midY - label.convert(label.bounds, to: button).midY) < 6 {
            return words + ceil(picture.bounds.width) + 36
        }
        return max(64, words + 18)
    }

    static func first<T: UIView>(_ kind: T.Type, in v: UIView) -> T? { (v as? T) ?? v.subviews.lazy.compactMap { first(kind, in: $0) }.first }
}
#endif
