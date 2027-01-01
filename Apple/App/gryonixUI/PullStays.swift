#if os(iOS)
import SwiftUI
import UIKit

/// Behind a refreshed page: pulling refreshes, never closes
struct PullStays: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in self?.keepPull() }
        }

        /// The zoom's downward swipe goes; edge and pinch stay
        private func keepPull() {
            var view: UIView? = superview
            while let shown = view {
                if let swipe = shown.gestureRecognizers?.first(where: { $0.name?.hasSuffix("ZoomInteractiveDismissSwipeDown") == true }) {
                    swipe.isEnabled = false
                    return
                }
                view = shown.superview
            }
        }
    }
}
#endif
