#if os(iOS)
import SwiftUI
import UIKit

/// The iPhone's bar when it has more buttons than Apple's holds: a strip that is scrolled with the finger, as in gryonixNexus.
/// It lies in the bar of the tab view, over that one's buttons, and takes its place, pictures and words
/// from them; the bar below goes on holding the pages, the room at the bottom and the way it leaves. Where those
/// buttons are not found, that bar is simply left as it is.
@available(iOS 26.0, *)
@MainActor
final class SectionBar: UIView {
    private var names: [String] = [], titles: [String] = []
    private var chosen = ""
    private var onSelect: ((String) -> Void)?
    private var onAgain: (() -> Void)?

    /// Where the strip and the round button stand.
    private var place = CGRect.zero, round: CGRect?
    private let strip = TabStrip()
    private let roundTrack: UIVisualEffectView = {
        let glass = UIGlassEffect(style: .regular)
        glass.isInteractive = true
        return UIVisualEffectView(effect: glass)
    }()
    private let roundImage = UIImageView()
    private var hiddenGestures: [UIGestureRecognizer] = []
    /// What was asked for last, and the size it was laid out for.
    private var wanted: [String] = [], laid = CGSize.zero, turning: Task<Void, Never>?

    private init(bar: UITabBar) {
        super.init(frame: bar.bounds)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(roundTrack)
        addSubview(strip)
        strip.onSelect = { [weak self] i in
            if let self, self.names.indices.contains(i) { self.choose(self.names[i]) }
        }
        roundTrack.cornerConfiguration = .capsule()
        roundTrack.contentView.addSubview(roundImage)
        roundTrack.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(search)))
        roundTrack.isAccessibilityElement = true
        isHidden = true
        bar.addSubview(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    static func on(_ bar: UITabBar) -> SectionBar {
        bar.subviews.lazy.compactMap { $0 as? SectionBar }.first ?? SectionBar(bar: bar)
    }

    // MARK: What it shows

    func show(_ names: [String], chosen: String, select: @escaping (String) -> Void, again: @escaping () -> Void) {
        onSelect = select
        onAgain = again
        wanted = names
        let was = self.chosen, stood = !isHidden, stoodAt = place
        self.chosen = chosen
        guard names.count > 5, build(names) else { return giveBack() }
        takeOver()
        let at = names.firstIndex(of: chosen)
        strip.chosen = at
        roundImage.tintColor = chosen == "search" ? tintColor : .label
        roundTrack.accessibilityTraits = chosen == "search" ? [.button, .selected] : .button
        if let at, was != chosen || !stood || place != stoodAt { strip.reveal(at, animated: stood && place == stoodAt && !Motion.reduces) }
    }

    /// The phone was turned: the tab view lays its buttons out anew over some frames, and the strip goes with them.
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laid else { return }
        let first = laid == .zero
        laid = bounds.size
        guard !first, !isHidden else { return }
        turning?.cancel()
        turning = Task { [weak self] in
            for i in 0..<40 {
                guard !Task.isCancelled, let self, let select = self.onSelect, let again = self.onAgain else { return }
                self.show(self.wanted, chosen: self.chosen, select: select, again: again)
                try? await Task.sleep(for: .milliseconds(i < 25 ? 16 : 40))
            }
        }
    }

    private func build(_ names: [String]) -> Bool {
        guard let bar = superview as? UITabBar else { return false }
        // The tab view's own buttons: those of the strip, and the round one.
        if bar.bounds.height > bar.bounds.width { return buildSide(names) }
        if stands { stands = false; strip.lie(); place = .zero; uncover() }
        let groups = TabButtons.groups(in: bar.subviews.filter { $0 !== self })
        let alone = groups.first { $0.buttons.count == 1 }?.buttons[0], count = alone == nil ? names.count : names.count - 1
        let rows = groups.filter { !String(describing: type(of: $0.parent)).contains("Selected") }
        // The tab view holds eight; the settings may stand here without a button of its own there (`SettingsGuest`).
        let guest = names.firstIndex(of: "settings")
        // An iPhone Duo's bar holds only a few of them, also where it lies at the bottom of the opened phone.
        let few = rows.first { $0.buttons.count > 1 && $0.buttons.count < count - 1 }
        guard let row = rows.first(where: { $0.buttons.count == count }) ?? rows.first(where: { guest != nil && $0.buttons.count == count - 1 }) ?? few else { return false }
        var place = row.parent.convert(row.parent.bounds, to: self), round = alone.map { $0.convert($0.bounds, to: self) }
        var free = place.minX
        isWider = false
        var titles = row.buttons.map { TabButtons.first(UILabel.self, in: $0)?.text ?? "" }
        var pictures = row.buttons.map { TabButtons.first(UIImageView.self, in: $0)?.image }
        var widths = row.buttons.map { TabButtons.width(of: $0) }
        if let guest, row.buttons.count == count - 1, let like = row.buttons.first {
            let title = TabBarLayout.title["settings"] ?? ""
            titles.insert(title, at: guest)
            pictures.insert(UIImage(systemName: "gearshape.fill", withConfiguration: pictures.first??.symbolConfiguration), at: guest)
            widths.insert(TabButtons.width(of: like, saying: title), at: guest)
        }
        if row.buttons.count < count - 1, let like = row.buttons.first {
            let own = names.filter { alone == nil || $0 != "search" }, how = pictures.first??.symbolConfiguration
            titles = own.map { TabBarLayout.title[$0] ?? $0 }
            pictures = own.map { UIImage(systemName: (TabBarLayout.symbol[$0] ?? "circle") + ".fill", withConfiguration: how) ?? UIImage(systemName: TabBarLayout.symbol[$0] ?? "circle", withConfiguration: how) }
            widths = titles.map { TabButtons.width(of: like, saying: $0) }
            // As wide as they need and the screen has, the round button beside it; both in the middle.
            let gap: CGFloat = 8, beside = round.map { $0.width + gap } ?? 0
            let width = min(widths.reduce(8, +), bounds.width - 40 - beside)
            place = CGRect(x: (bounds.width - width - beside) / 2, y: place.minY, width: width, height: place.height)
            // Apple's place is no measure for this one.
            free = 21
            isWider = true
            round = round.map { CGRect(origin: CGPoint(x: place.maxX + gap, y: $0.minY), size: $0.size) }
        }
        guard place.width > 100, place.height > 30, !titles.contains("") else { return false }
        guard place != self.place || round != self.round || names != self.names || titles != self.titles else { if !strip.isMoving { strip.settle() }; return true }
        self.place = place
        self.round = round
        self.names = names
        self.titles = titles
        UIView.performWithoutAnimation {
            strip.frame = place.insetBy(dx: 0, dy: -TabStrip.rise)
            // Room for every button: its words and nine points to each side. In one screen's width they lie over each other.
            let width = widths.reduce(8, +)
            strip.fill(zip(titles, pictures).map { TabStrip.Button(title: $0, iconName: "", identifier: "", picture: $1) }, width: max(width, place.width), margin: 2 * free, height: bar.bounds.height)
            roundTrack.isHidden = round == nil
            if let round, let alone {
                let picture = TabButtons.first(UIImageView.self, in: alone)
                roundTrack.frame = round
                roundImage.image = picture?.image?.withRenderingMode(.alwaysTemplate)
                roundImage.preferredSymbolConfiguration = picture?.preferredSymbolConfiguration
                roundImage.contentMode = .center
                roundImage.frame = picture.map { $0.convert($0.bounds, to: alone) } ?? CGRect(origin: .zero, size: round.size)
                roundTrack.accessibilityLabel = TabBarLayout.title["search"]
            }
        }
        return true
    }

    /// iPhone Duo: Apple's bar stands at the side with room for five buttons. The strip takes that very place, with all of
    /// them, scrolled up and down.
    private var stands = false
    /// Apple's own buttons. They lie beside the bar's view there, not in it, in one glass with the buttons of the page. That
    /// glass stays; the strip lies in it over them, where the touches arrive.
    private weak var covered: UIView?
    private var hold: UIGestureRecognizer?
    /// Apple's own round button below, held for its menu as well.
    private weak var roundBelow: UIView?

    private func uncover() {
        covered?.layer.mask = nil
        covered?.isUserInteractionEnabled = true
        covered?.accessibilityElementsHidden = false
        covered = nil
        if let hold { strip.removeGestureRecognizer(hold) }
        hold = nil
        if strip.superview !== self { addSubview(strip) }
    }

    private var apart: Bool { UserDefaults.standard.object(forKey: TabBarLayout.detachedKey) as? Bool ?? true }

    private func buildSide(_ names: [String]) -> Bool {
        isWider = false
        showApples()
        guard let window, let bar = superview as? UITabBar,
              let row = TabButtons.groups(in: window.subviews, except: self).first(where: { $0.parent.bounds.height > 1.5 * $0.parent.bounds.width }),
              let platter = row.parent.superview, let box = platter.superview else { uncover(); return false }
        // Back in the bar's own view: Apple has put the whole bar away, over a page that has none.
        if platter.isDescendant(of: bar) { uncover(); return false }
        // Where the search has a round button of its own below, that one is Apple's and stays.
        let names = apart ? names.filter { $0 != "search" } : names
        // What the buttons lie in gives every touch to them alone, so one further out.
        let glass = box.superview ?? box, place = row.parent.convert(row.parent.bounds, to: self)
        guard place.height > 100, place.width > 30 else { return false }
        let moved = covered !== platter || strip.superview !== glass
        if moved {
            uncover()
            covered = platter
            glass.addSubview(strip)
        }
        // The menu of a long touch may come to the bar later than the strip.
        if hold == nil { hold = bar.gestureRecognizers?.lazy.compactMap { $0.delegate as? TabBarMenuPresenter }.first?.attach(to: strip, of: bar) }
        if apart, let own = bar.gestureRecognizers?.lazy.compactMap({ $0.delegate as? TabBarMenuPresenter }).first,
           let lone = TabButtons.groups(in: window.subviews, except: self).first(where: { $0.buttons.count == 1 })?.parent.superview, lone !== roundBelow, lone !== platter {
            roundBelow = lone
            own.attach(to: lone, of: bar)
        }
        if platter.layer.mask == nil { platter.layer.mask = CALayer() }
        platter.isUserInteractionEnabled = false
        platter.accessibilityElementsHidden = true
        guard moved || !stands || place != self.place || names != self.names else { if !strip.isMoving { strip.settle() }; return true }
        stands = true
        self.place = place
        self.round = nil
        self.names = names
        titles = names.map { TabBarLayout.title[$0] ?? $0 }
        let how = UIImage.SymbolConfiguration(pointSize: 22, weight: .medium)
        UIView.performWithoutAnimation {
            roundTrack.isHidden = true
            strip.stand(in: row.parent.convert(row.parent.bounds, to: glass), zip(names, titles).map { name, title in
                let symbol = TabBarLayout.symbol[name] ?? "circle"
                return TabStrip.Button(title: title, iconName: "", identifier: "", picture: UIImage(systemName: symbol + ".fill", withConfiguration: how) ?? UIImage(systemName: symbol, withConfiguration: how))
                // Half a button at the end says that there is more.
            }, step: place.height / (CGFloat(max(row.buttons.count, 3)) + 0.5))
        }
        return true
    }

    // MARK: In the place of the tab view's buttons, and back

    private func takeOver() {
        guard let bar = superview as? UITabBar else { return }
        if bar.subviews.last !== self { bar.bringSubviewToFront(self) }
        // Again each time: the bar makes its parts anew when a section comes or goes.
        for v in bar.subviews where v !== self && v.layer.mask == nil { v.layer.mask = CALayer() }
        for l in glass(of: bar) where l.mask == nil { l.mask = CALayer() }
        clearApples(in: bar)
        for g in bar.gestureRecognizers ?? [] where g.isEnabled && !(g.delegate is TabBarMenuPresenter) {
            g.isEnabled = false
            hiddenGestures.append(g)
        }
        bar.accessibilityElements = stands ? nil : [strip.spoken] + (round == nil ? [] : [roundTrack])
        isHidden = false
    }

    /// The strip leaves Apple's place: a mask spares the glass of the buttons there, so they are made clear
    private var isWider = false
    private var cleared: [UIView] = []

    private func clearApples(in bar: UITabBar) {
        guard isWider else { return showApples() }
        for v in bar.subviews where v !== self && v.alpha > 0 {
            v.alpha = 0
            cleared.append(v)
        }
    }

    private func showApples() {
        for v in cleared { v.alpha = 1 }
        cleared = []
    }

    private func giveBack() {
        guard !isHidden, let bar = superview as? UITabBar else { return }
        for v in bar.subviews where v !== self { v.layer.mask = nil }
        for l in glass(of: bar) { l.mask = nil }
        showApples()
        uncover()
        for g in hiddenGestures { g.isEnabled = true }
        hiddenGestures = []
        bar.accessibilityElements = nil
        isHidden = true
    }

    /// A part's glass lies beside its own layer, not in it.
    private func glass(of bar: UITabBar) -> [CALayer] {
        bar.subviews.filter { $0 !== self }.flatMap(TabStrip.glass)
    }

    // MARK: Touches

    /// The button at a point of the bar, for the menu of a long touch.
    func held(at p: CGPoint) -> (name: String, box: CGRect)? {
        guard !isHidden else { return nil }
        if let round = stands ? roundBelow.map({ $0.convert($0.bounds, to: self) }) : round, round.contains(p) { return ("search", round) }
        guard place.contains(p) else { return nil }
        let all = names.indices.compactMap { i in strip.box(i).map { (name: names[i], box: strip.convert($0, to: self)) } }
        guard let s = all.min(by: { hypot($0.box.midX - p.x, $0.box.midY - p.y) < hypot($1.box.midX - p.x, $1.box.midY - p.y) }) else { return nil }
        return (s.name, s.box.intersection(place))
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        !isHidden && !stands && (place.contains(point) || round?.contains(point) == true)
    }

    @objc private func search() { choose("search") }

    private func choose(_ name: String) {
        if name == chosen { onAgain?() } else { onSelect?(name) }
    }
}

/// Puts the scrolling bar into the tab view's own and keeps it in step with it.
struct ScrollingBar: ViewModifier {
    let on: Bool
    let names: [String], chosen: String
    let select: (String) -> Void
    @Environment(MailStore.self) private var store
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var type

    func body(content: Content) -> some View {
        content
            .onChange(of: chosen) { show() }
            .task(id: "\(on) \(names) \(chosen) \(store.tabBarIsAway) \(phase == .active) \(type)") {
                guard on else { return }
                for i in 0..<30 {
                    if Task.isCancelled { return }
                    show()
                    try? await Task.sleep(for: .milliseconds(i < 10 ? 16 : 60))
                }
            }
    }

    private func show() {
        guard on, let bar = MenuInstaller.tabBar() else { return }
        let again = { [weak bar] in if let tabs = bar?.delegate as? UITabBarController { Self.toTheTop(tabs) } }
        if #available(iOS 26.0, *) { SectionBar.on(bar).show(names, chosen: chosen, select: select, again: again) } else {
            PlainSectionBar.on(bar).show(names, chosen: chosen, select: select, again: again)
        }
    }

    /// The chosen section touched again: back to its first page, and there up to the first line, as in Apple's bar.
    private static func toTheTop(_ tabs: UITabBarController) {
        func stack(_ c: UIViewController?) -> UINavigationController? {
            guard let c else { return nil }
            return (c as? UINavigationController) ?? c.children.lazy.compactMap { stack($0) }.first
        }
        guard let page = tabs.selectedViewController else { return }
        if let nav = stack(page), nav.viewControllers.count > 1 { nav.popToRootViewController(animated: true); return }
        var queue: [UIView] = [stack(page)?.topViewController?.view ?? page.view]
        while !queue.isEmpty {
            let v = queue.removeFirst()
            if let list = v as? UIScrollView, list.scrollsToTop, list.isScrollEnabled, list.bounds.height > 200, list.contentSize.height > list.bounds.height {
                list.setContentOffset(CGPoint(x: list.contentOffset.x, y: -list.adjustedContentInset.top), animated: true)
                return
            }
            queue.append(contentsOf: v.subviews)
        }
    }
}
#endif
