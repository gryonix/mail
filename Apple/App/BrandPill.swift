#if os(iOS)
import SwiftUI
import UIKit

/// The name of the app right under the Dynamic Island or the notch, as in gryonixNexus: the phone itself covers
/// it, and it shows where the picture of the screen is without the cutout: in the app switcher, while the app
/// opens and closes, and on screenshots.
private struct BrandPill: View {
    @State private var topInset: CGFloat = 0
    /// An iPhone Duo has its camera at the side.
    @AppStorage(SideBar.key) private var hasSideBar = false

    /// Lower than this, the phone has neither a notch nor an island.
    private static let cutout: CGFloat = 30
    /// From here on it is an island.
    private static let island: CGFloat = 55

    var body: some View {
        Group {
            if topInset > Self.cutout, !hasSideBar, UIDevice.current.userInterfaceIdiom == .phone {
                mark.frame(maxWidth: .infinity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task {
            // The window has its insets a moment after the first frame.
            for _ in 0..<20 {
                let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
                // Opened, it is nearly square and has nothing in the middle of its top.
                if let size = window?.bounds.size, max(size.width, size.height) < 1.7 * min(size.width, size.height) { return }
                let inset = window?.safeAreaInsets.top ?? 0
                if inset > 0 { topInset = inset; break }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    @ViewBuilder private var mark: some View {
        let name = Text(verbatim: "gryonix").kerning(0.2).foregroundStyle(.white)
        if topInset >= Self.island {
            // The island is 36.7 pt high and ends 11 pt above the safe area; the plate stays 1.5 pt inside it.
            name.font(.system(size: 17, weight: .semibold, design: .rounded))
                .frame(width: 88, height: 33.7)
                .background(Color.accentColor, in: Capsule())
                .offset(y: -11 - 36.7 + 1.5)
        } else {
            name.font(.system(size: 13, weight: .semibold, design: .rounded))
                .padding(.horizontal, 10).padding(.vertical, 3)
                .background(Color.accentColor, in: Capsule())
                .offset(y: 5 - topInset)
        }
    }
}
#endif

import SwiftUI

extension View {
    /// Puts the name of the app under the cutout of the phone.
    @ViewBuilder func brandPill() -> some View {
        #if os(iOS)
        overlay(alignment: .top) { BrandPill() }
        #else
        self
        #endif
    }
}
