#if os(iOS)
import SwiftUI
import UIKit

/// Tabs slide sideways in the order of the bar
@MainActor
final class TabSlide: NSObject, UITabBarControllerDelegate {
    private enum Key { nonisolated(unsafe) static var slide: UInt8 = 0 }

    private weak var theirs: (NSObject & UITabBarControllerDelegate)?
    private var isStill: () -> Bool = { false }

    static func install(on tabs: UITabBarController, isStill: @escaping () -> Bool = { false }) {
        guard !(tabs.delegate is TabSlide) else { return }
        let slide = TabSlide()
        slide.theirs = tabs.delegate as? (NSObject & UITabBarControllerDelegate)
        slide.isStill = isStill
        objc_setAssociatedObject(tabs, &Key.slide, slide, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        tabs.delegate = slide
    }

    // MARK: Everything else goes on

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || MainActor.assumeIsolated { theirs?.responds(to: selector) ?? false }
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        MainActor.assumeIsolated { theirs?.responds(to: selector) == true ? theirs : nil }
    }

    // MARK: The movement

    func tabBarController(_ tabs: UITabBarController, animationControllerForTransitionFrom from: UIViewController,
                          to: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        guard !isStill(), !UIAccessibility.isReduceMotionEnabled, tabs.view.window != nil,
              let a = Self.place(of: from, in: tabs), let b = Self.place(of: to, in: tabs), a != b else { return nil }
        let rtl = tabs.view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        return SlideAnimator(forward: (b > a) != rtl)
    }

    private static func place(of controller: UIViewController, in tabs: UITabBarController) -> Int? {
        if let place = tabs.viewControllers?.firstIndex(of: controller) { return place }
        if #available(iOS 18.0, *) { return tabs.tabs.firstIndex { $0.viewController === controller } }
        return nil
    }
}

/// Ends at once and only draws the movement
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
