#if os(iOS)
import SwiftUI
import UIKit

/// UIKit gesture recognizers for the hours of a day.
///
/// SwiftUI's own gestures on the content of a scroll view fight with the
/// scrolling: a drag that begins at once, or a simultaneous one, took the touch
/// from the scroll view and the day could not be scrolled at all. UIKit's
/// recognizers sit beside the scroll view's pan the way they do in the system
/// calendar: a long press waits for its time and only then takes the touch, a
/// pinch needs two fingers, and a recognizer that is asked first
/// (`shouldBegin`) can decline, leaving the touch to the scroll view.

/// A press that is held for a while, then followed as the finger moves.
struct HoldGesture: UIGestureRecognizerRepresentable {
    /// How long the finger must rest.
    var duration: TimeInterval
    /// How far it may drift while waiting.
    var drift: CGFloat = 10
    /// Asked at touch-down with the place; false leaves the touch to others.
    var wants: (CGPoint) -> Bool = { _ in true }
    /// Every step of the press as UIKit has it, before `action`.
    var track: (UIGestureRecognizer) -> Void = { _ in }
    /// The state and the finger's place in the view the gesture is on.
    var action: (UIGestureRecognizer.State, CGPoint) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var wants: (CGPoint) -> Bool = { _ in true }
        let converter: CoordinateSpaceConverter
        init(converter: CoordinateSpaceConverter) { self.converter = converter }
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            // The place in the view the gesture is on, not in UIKit's host view,
            // which is as big as the screen.
            wants(converter.localLocation)
        }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            // The pinch and a hold on the same hours do not exclude each other.
            other is UIPinchGestureRecognizer
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator(converter: converter) }

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let g = UILongPressGestureRecognizer()
        g.minimumPressDuration = duration
        g.allowableMovement = drift
        g.delegate = context.coordinator
        return g
    }

    func updateUIGestureRecognizer(_ g: UILongPressGestureRecognizer, context: Context) {
        g.minimumPressDuration = duration
        g.allowableMovement = drift
        context.coordinator.wants = wants
    }

    func handleUIGestureRecognizerAction(_ g: UILongPressGestureRecognizer, context: Context) {
        // Same as the pinch: a view being taken away has no place to give at its last call.
        let live = g.state != .cancelled && g.state != .failed
        track(g)
        action(g.state, live ? context.converter.localLocation : .zero)
    }
}

/// Two fingers moving apart or together.
struct SpreadGesture: UIGestureRecognizerRepresentable {
    /// The state, the scale since the fingers touched, and the place between them.
    var action: (UIGestureRecognizer.State, CGFloat, CGPoint) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPinchGestureRecognizer {
        let g = UIPinchGestureRecognizer()
        g.delegate = context.coordinator
        return g
    }

    func updateUIGestureRecognizer(_ g: UIPinchGestureRecognizer, context: Context) {}

    func handleUIGestureRecognizerAction(_ g: UIPinchGestureRecognizer, context: Context) {
        // A view that is being taken away (the look of the day changed under the fingers) still
        // gets its last call, and asking such a view for a place crashes: only a pinch that goes on or ended has one.
        let live = g.state != .cancelled && g.state != .failed
        action(g.state, g.scale, live ? context.converter.localLocation : .zero)
    }
}

/// A sideways drag that turns the page. It declines a drag that starts out
/// mostly vertical, so the scrolling of the hours is left alone, and once it
/// has begun it keeps the hours from scrolling with it.
struct SideSwipeGesture: UIGestureRecognizerRepresentable {
    enum Phase {
        /// The finger moved: how far sideways since it began.
        case changed(CGFloat)
        /// The finger lifted: the distance and the speed sideways.
        case ended(CGFloat, CGFloat)
        case cancelled
    }
    var action: (Phase) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let pan = g as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: pan.view)
            // A thumb swipe is rarely level: lean sideways is enough.
            return abs(v.x) > abs(v.y) * 1.15
        }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            // Not with another drag: a scroll view would move the hours up and
            // down while the day is being turned. Nor while a held event or a new one follows the finger.
            !(other is UIPanGestureRecognizer) && !(other is UILongPressGestureRecognizer)
        }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            // The scroll view waits to hear whether this is a sideways drag.
            other is UIPanGestureRecognizer && other.view is UIScrollView
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let g = UIPanGestureRecognizer()
        g.delegate = context.coordinator
        g.maximumNumberOfTouches = 1
        return g
    }

    func updateUIGestureRecognizer(_ g: UIPanGestureRecognizer, context: Context) {}

    func handleUIGestureRecognizerAction(_ g: UIPanGestureRecognizer, context: Context) {
        switch g.state {
        case .began, .changed: action(.changed(g.translation(in: g.view).x))
        case .ended: action(.ended(g.translation(in: g.view).x, g.velocity(in: g.view).x))
        case .cancelled, .failed: action(.cancelled)
        default: break
        }
    }
}
#endif

#if os(iOS)
/// The system's own edit menu ("Cut | Copy | Delete | Duplicate ›") over a place on the hours, as
/// Apple's Calendar shows it on a picked event: it keeps itself on the screen and folds what does
/// not fit behind its arrow. Shown as soon as the view appears, and again when `key` changes.
struct EditMenuPresenter: UIViewRepresentable {
    let key: String
    let menu: () -> UIMenu

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.backgroundColor = .clear
        let interaction = UIEditMenuInteraction(delegate: context.coordinator)
        view.addInteraction(interaction)
        context.coordinator.interaction = interaction
        context.coordinator.menu = menu
        view.placed = { [weak c = context.coordinator] in c?.present(self.key) }
        return view
    }

    func updateUIView(_ view: Host, context: Context) {
        let c = context.coordinator
        c.menu = menu
        view.placed = { [weak c] in c?.present(self.key) }
        if c.shown != key { view.setNeedsLayout() }
    }

    static func dismantleUIView(_ view: Host, coordinator: Coordinator) {
        coordinator.interaction?.dismissMenu()
    }

    /// Only a place for the menu to point at: every touch goes to what is under it.
    final class Host: UIView {
        var placed: () -> Void = {}
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
        override func layoutSubviews() {
            super.layoutSubviews()
            guard window != nil, bounds.width > 0 else { return }
            // After this pass, when the view stands where it belongs.
            DispatchQueue.main.async { [weak self] in self?.placed() }
        }
    }

    @MainActor final class Coordinator: NSObject, @preconcurrency UIEditMenuInteractionDelegate {
        var interaction: UIEditMenuInteraction?
        var menu: () -> UIMenu = { UIMenu() }
        var shown: String?

        func present(_ key: String) {
            guard shown != key, let interaction, let view = interaction.view, view.window != nil else { return }
            shown = key
            let place = UIEditMenuConfiguration(identifier: nil, sourcePoint: CGPoint(x: view.bounds.midX, y: 0))
            // Above the event, as in the system calendar; below it only when there is no room.
            place.preferredArrowDirection = .down
            interaction.presentEditMenu(with: place)
        }

        func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                                 suggestedActions: [UIMenuElement]) -> UIMenu? { menu() }

        func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
            interaction.view?.bounds ?? .null
        }
    }
}
#endif
