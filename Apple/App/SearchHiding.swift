#if os(iOS)
import SwiftUI
import UIKit

/// The search field in the bar's drawer starts hidden, as in Apple Mail, and
/// the list still starts at its first row — from the first frame on, so the
/// field is never seen sliding away.
///
/// Scrolling to the first row (`ScrollViewReader.scrollTo(_, anchor: .top)`)
/// put that row under the bar: the row is placed against the bar as it is with
/// the field open, then the field folds away and the bar gets shorter, so the
/// top of the row ends up behind it. Here the list is moved by exactly the
/// field's height instead — what a finger pulling it up would do — so the
/// first row lands right under the folded bar.
private struct HideSearchUntilPulled: ViewModifier {
    let active: Bool
    let done: () -> Void

    func body(content: Content) -> some View {
        content.background {
            if active { SearchHider(done: done).frame(width: 0, height: 0) }
        }
    }
}

private struct SearchHider: UIViewRepresentable {
    let done: () -> Void

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ probe: Probe, context: Context) {
        probe.done = done
        probe.start()
    }

    final class Probe: UIView {
        var done: () -> Void = {}
        private var observer: CFRunLoopObserver?
        private var finished = false

        /// Looks at every turn of the run loop — including just ahead of Core
        /// Animation's commit, and the turns at launch that draw without the
        /// loop ever going to sleep — until the list is there to fold the
        /// field over. So the first frame with rows already has no
        /// field: nothing is seen sliding away. Gives up after three seconds.
        func start() {
            guard observer == nil, !finished else { return }
            let started = CACurrentMediaTime()
            let watch = CFRunLoopObserverCreateWithHandler(
                nil, CFRunLoopActivity.allActivities.rawValue, true, 1_999_000
            ) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if CACurrentMediaTime() - started > 3 { self.stop(); return }
                    if self.hideIfReady() { self.stop(); self.done() }
                }
            }
            observer = watch
            CFRunLoopAddObserver(CFRunLoopGetMain(), watch, .commonModes)
        }

        /// The app's very first frame is drawn before the run loop first goes
        /// round, so try right away too, when the probe joins the window.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, !finished, hideIfReady() else { return }
            stop()
            // Not from inside this layout pass: SwiftUI state changes after it.
            let done = self.done
            DispatchQueue.main.async { done() }
        }

        private func stop() {
            finished = true
            if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
            observer = nil
        }

        override func removeFromSuperview() {
            stop()
            super.removeFromSuperview()
        }

        /// `true` once the field is folded away, or there is nothing to fold;
        /// `false` to look again before the next frame.
        private func hideIfReady() -> Bool {
            guard window != nil, let controller = owningController else { return false }
            // Lay out now, ahead of the commit, so sizes are the ones about to be drawn.
            controller.navigationController?.view.layoutIfNeeded()
            guard let list = nearestList ?? Self.firstScrollView(in: controller.view),
                  list.contentSize.height > 0, list.bounds.height > 0 else { return false }
            guard let navigation = controller.navigationController,
                  let field = Self.firstSearchBar(in: navigation.navigationBar), field.bounds.height > 0 else { return false }
            let top = -list.adjustedContentInset.top
            // Only from the very top: a list the person already moved is left alone.
            guard abs(list.contentOffset.y - top) < 1, !list.isTracking else { return true }
            // A list shorter than the screen has nothing to hide the field
            // behind — or its rows are not laid out yet: look again later.
            guard list.contentSize.height + list.adjustedContentInset.top + list.adjustedContentInset.bottom
                    > list.bounds.height + field.bounds.height else { return false }
            // Moving the list by the field's height folds the field, as a finger
            // would. Folding makes the bar shorter, and UIKit then moves the list
            // up by that much once more; so, once the bar has its new height, the
            // list goes back to its first row, right under the folded bar.
            // All of it before the next frame is drawn.
            list.setContentOffset(CGPoint(x: list.contentOffset.x, y: top + field.bounds.height), animated: false)
            navigation.view.setNeedsLayout()
            navigation.view.layoutIfNeeded()
            list.setContentOffset(CGPoint(x: list.contentOffset.x, y: -list.adjustedContentInset.top), animated: false)
            // Should the bar settle a moment later after all, once more then.
            DispatchQueue.main.async { [weak list] in
                guard let list, !list.isTracking, !list.isDecelerating else { return }
                let settled = -list.adjustedContentInset.top
                if abs(list.contentOffset.y - settled) > 0.5 {
                    list.setContentOffset(CGPoint(x: list.contentOffset.x, y: settled), animated: false)
                }
            }
            return true
        }

        /// The list this probe sits behind: the nearest one up the view tree.
        private var nearestList: UIScrollView? {
            var view = superview
            while let here = view {
                if let list = Self.firstScrollView(in: here) { return list }
                view = here.superview
            }
            return nil
        }

        private var owningController: UIViewController? {
            var responder: UIResponder? = self
            while let next = responder?.next {
                if let controller = next as? UIViewController, controller.navigationController != nil { return controller }
                responder = next
            }
            return nil
        }

        private static func firstScrollView(in root: UIView) -> UIScrollView? {
            var queue = [root]
            while !queue.isEmpty {
                let view = queue.removeFirst()
                if let scroll = view as? UICollectionView ?? view as? UITableView { return scroll }
                queue.append(contentsOf: view.subviews)
            }
            return nil
        }

        private static func firstSearchBar(in root: UIView) -> UISearchBar? {
            var queue = [root]
            while !queue.isEmpty {
                let view = queue.removeFirst()
                if let bar = view as? UISearchBar, !bar.isHidden { return bar }
                queue.append(contentsOf: view.subviews)
            }
            return nil
        }
    }
}

extension View {
    /// Folds the bar's search field away once, when `active`; `done` says it happened.
    func hidesSearchUntilPulled(when active: Bool, done: @escaping () -> Void) -> some View {
        modifier(HideSearchUntilPulled(active: active, done: done))
    }
}
#endif
