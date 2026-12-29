import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Vibration, as in gryonixNexus: three levels (all, important only, off), set in
/// the Settings app, and a short vocabulary of what a moment feels like.
@MainActor
enum Haptics {
    static let levelKey = "hapticsLevel"

    enum Feel {
        /// An ordinary press.
        case tap
        /// Something is removed.
        case weighty
        /// An operation finished, or was refused.
        case success, failure
        /// A choice changed: a tab, a disclosure.
        case selection

        var isImportant: Bool {
            switch self {
            case .weighty, .success, .failure: true
            case .tap, .selection: false
            }
        }
    }

    private static var level: String { UserDefaults.standard.string(forKey: levelKey) ?? "all" }

    static func play(_ feel: Feel) {
        switch level {
        case "off": return
        case "important": guard feel.isImportant else { return }
        default: break
        }
        #if os(iOS)
        switch feel {
        case .selection: selector.selectionChanged(); selector.prepare()
        case .tap: impact(.light).impactOccurred()
        case .weighty: impact(.rigid).impactOccurred()
        case .success: notifier.notificationOccurred(.success)
        case .failure: notifier.notificationOccurred(.error)
        }
        #else
        let pattern: NSHapticFeedbackManager.FeedbackPattern
        switch feel {
        case .tap, .success: pattern = .generic
        case .selection: pattern = .alignment
        case .weighty, .failure: pattern = .levelChange
        }
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
        #endif
    }

    #if os(iOS)
    private static var generators: [UIImpactFeedbackGenerator.FeedbackStyle: UIImpactFeedbackGenerator] = [:]
    private static let notifier = UINotificationFeedbackGenerator()
    private static let selector = UISelectionFeedbackGenerator()

    private static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) -> UIImpactFeedbackGenerator {
        if let existing = generators[style] {
            defer { existing.prepare() }
            return existing
        }
        let generator = UIImpactFeedbackGenerator(style: style)
        generators[style] = generator
        generator.prepare()
        return generator
    }
    #endif
}
