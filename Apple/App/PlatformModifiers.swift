import SwiftUI
#if os(iOS)
import UIKit
#endif

extension View {
    /// `.navigationBarTitleDisplayMode(.inline)` exists on iOS only.
    @ViewBuilder func inlineNavigationTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    /// A field for a web address: no capitals, no corrections, the URL keyboard.
    @ViewBuilder func urlField() -> some View {
        #if os(iOS)
        keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        autocorrectionDisabled()
        #endif
    }

    /// A field for an address or host: no capitals, no corrections, the matching keyboard.
    @ViewBuilder func addressField(email: Bool = false, url: Bool = false) -> some View {
        #if os(iOS)
        keyboardType(email ? .emailAddress : (url ? .URL : .default))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        #else
        autocorrectionDisabled()
        #endif
    }

    @ViewBuilder func numberField() -> some View {
        #if os(iOS)
        keyboardType(.numberPad)
        #else
        self
        #endif
    }
}
