#if os(iOS)
import SwiftUI
import UIKit

/// Changing tabs moves the screens sideways, as windows standing next to each other in the order of
/// the bar: a tab to the right comes in from the right. SwiftUI's TabView has no
/// hook for it, but it is drawn by a UITabBarController, whose delegate may give the movement. SwiftUI's
/// own delegate stays in charge of everything else: this one stands in front of it and passes all on.
@MainActor
final class TabSlide: NSObject, UITabBarControllerDelegate {
    private enum Key { nonisolated(unsafe) static var slide: UInt8 = 0 }

    private weak var theirs: (NSObject & UITabBarControllerDelegate)?
    private weak var store: MailStore?

    static func install(on bar: UITabBar, store: MailStore) {
        guard let tabs = bar.delegate as? UITabBarController, !(tabs.delegate is TabSlide) else { return }
        let slide = TabSlide()
        slide.theirs = tabs.delegate as? (NSObject & UITabBarControllerDelegate)
        slide.store = store
        objc_setAssociatedObject(tabs, &Key.slide, slide, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        tabs.delegate = slide
        DebugLog.write("tab slide: installed on \(type(of: tabs)), delegate \(slide.theirs.map { String(describing: type(of: $0)) } ?? "none")")
    }

    // MARK: Everything else goes to SwiftUI

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || MainActor.assumeIsolated { theirs?.responds(to: selector) ?? false }
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        MainActor.assumeIsolated { theirs?.responds(to: selector) == true ? theirs : nil }
    }

    // MARK: The movement

    func tabBarController(_ tabs: UITabBarController, animationControllerForTransitionFrom from: UIViewController,
                          to: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        // Coming up from the island or a notification: only the system's own opening is to be seen.
        let arriving = store?.tabSetArriving == true
        store?.tabSetArriving = false
        guard !Motion.reduces, !arriving, tabs.view.window != nil,
              let a = Self.place(of: from, in: tabs), let b = Self.place(of: to, in: tabs), a != b else { return nil }
        let rtl = tabs.view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        return SlideAnimator(forward: (b > a) != rtl)
    }

    private static func place(of controller: UIViewController, in tabs: UITabBarController) -> Int? {
        tabs.viewControllers?.firstIndex(of: controller) ?? tabs.tabs.firstIndex { $0.viewController === controller }
    }
}

/// The change itself is over at once and the movement is only drawn over it: UIKit takes no touches
/// while a transition runs, and the next tab, touched quickly, was lost.
private final class SlideAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let forward: Bool

    init(forward: Bool) { self.forward = forward }

    func transitionDuration(using context: (any UIViewControllerContextTransitioning)?) -> TimeInterval { 0 }

    func animateTransition(using context: any UIViewControllerContextTransitioning) {
        guard let from = context.view(forKey: .from), let to = context.view(forKey: .to) else {
            context.completeTransition(true)
            return
        }
        let box = context.containerView
        let old = from.snapshotView(afterScreenUpdates: false)
        if let end = context.viewController(forKey: .to).map(context.finalFrame(for:)), !end.isEmpty { to.frame = end }
        box.addSubview(to)
        to.layoutIfNeeded()
        context.completeTransition(true)
        guard let old, let host = to.superview else { return }

        let width = host.bounds.width * (forward ? 1 : -1)
        old.frame = to.frame
        old.isUserInteractionEnabled = false
        host.insertSubview(old, belowSubview: to)
        // No bounce, and most of the way done early: it follows the finger that touched the bar.
        func slide(_ layer: CALayer, from a: CGFloat, to b: CGFloat) {
            let move = CASpringAnimation(perceptualDuration: 0.36, bounce: 0)
            move.keyPath = "transform.translation.x"
            move.fromValue = a
            move.toValue = b
            move.duration = move.settlingDuration
            move.fillMode = .forwards
            move.isRemovedOnCompletion = b == 0
            layer.add(move, forKey: "tabSlide")
        }
        CATransaction.begin()
        CATransaction.setCompletionBlock { old.removeFromSuperview() }
        slide(to.layer, from: width, to: 0)
        slide(old.layer, from: 0, to: -width)
        CATransaction.commit()
    }
}
#endif
