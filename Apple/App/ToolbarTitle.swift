#if os(iOS)
import SwiftUI

/// The screen's name drawn on the same line as the toolbar buttons, big and
/// at the leading edge, instead of in a large-title band of its own above the
/// list. The system title is left empty, so the name is not on screen twice.
private struct ToolbarTitle: ViewModifier {
    let text: String

    func body(content: Content) -> some View {
        content
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text(text)
                        .font(.system(size: 30, weight: .bold))
                        .lineLimit(1)
                        .fixedSize()
                }
                .sharedBackgroundVisibility(.hidden)
            }
    }
}

extension View {
    func toolbarTitle(_ text: String) -> some View { modifier(ToolbarTitle(text: text)) }

    /// Only where the page is the top of its tab; beside other columns the bar keeps its small title.
    @ViewBuilder func toolbarTitle(_ text: String, on: Bool, otherwise: String = "") -> some View {
        if on { toolbarTitle(text) } else { navigationTitle(otherwise).navigationBarTitleDisplayMode(.inline) }
    }
}
#endif
