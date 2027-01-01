import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Motion that gives way to the person's Reduce Motion setting — the same small
/// vocabulary as gryonixNexus: smooth for things that open and close, snappy for
/// things that change place.
@MainActor
enum Motion {
    static var reduces: Bool {
        #if DEBUG
        // An animation without an end makes a UI test wait a minute at every step.
        if UITest.server != nil, ProcessInfo.processInfo.environment["GM_UITEST_MOTION"] == nil { return true }
        #endif
        #if os(iOS)
        return UIAccessibility.isReduceMotionEnabled
        #else
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #endif
    }

    /// Opening and closing: a disclosure, a banner.
    static var smooth: Animation? { reduces ? nil : .smooth(duration: 0.32) }
    /// Things that move or leave: a row going away, a list changing.
    static var snappy: Animation? { reduces ? nil : .snappy(duration: 0.3) }
    /// Something small that answers a touch: a chevron that turns.
    static var spring: Animation? { reduces ? nil : .spring(duration: 0.36, bounce: 0.25) }
    /// A screen's content replaced by another.
    static var crossfade: AnyTransition { reduces ? .identity : .opacity.animation(.smooth(duration: 0.25)) }

    /// `withAnimation` that is quiet when motion is reduced.
    static func run(_ animation: Animation?, _ body: () -> Void) {
        if let animation { withAnimation(animation, body) } else { body() }
    }
}
