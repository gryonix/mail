import AppIntents
import SwiftUI

// What iOS 26 brought and iOS 18 has not. On iOS 26 and later (and on the Mac) every one of these is Apple's own;
// before it stands the nearest thing that system has. Used everywhere instead of the originals.

/// Apple's glass, or a thin material where there is none.
struct Frost: Sendable {
    var isInteractive = false
    var colour: Color?

    static let regular = Frost()
    func interactive(_ on: Bool = true) -> Frost { var f = self; f.isInteractive = on; return f }
    func tint(_ c: Color?) -> Frost { var f = self; f.colour = c; return f }

    @available(iOS 26.0, *)
    var glass: Glass { Glass.regular.tint(colour).interactive(isInteractive) }
}

extension View {
    @ViewBuilder
    func frosted(_ frost: Frost, in shape: some Shape) -> some View {
        if #available(iOS 26.0, *) { glassEffect(frost.glass, in: shape) } else {
            background {
                ZStack {
                    shape.fill(.regularMaterial)
                    if let c = frost.colour { shape.fill(c) }
                }
                .overlay { shape.stroke(.primary.opacity(0.08), lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.10), radius: 8, y: 2)
            }
        }
    }

    /// One piece of glass that turns into another.
    @ViewBuilder
    func frostedID(_ id: String, in space: Namespace.ID) -> some View {
        if #available(iOS 26.0, *) { glassEffectID(id, in: space) } else { self }
    }

    @ViewBuilder
    func glassButton(prominent: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            if prominent { buttonStyle(.glassProminent) } else { buttonStyle(.glass) }
        } else {
            if prominent { buttonStyle(.borderedProminent).buttonBorderShape(.capsule) } else { buttonStyle(.bordered).buttonBorderShape(.capsule) }
        }
    }

    /// A bar on the ground of the title above it.
    @ViewBuilder
    func topBar(spacing: CGFloat? = nil, @ViewBuilder _ bar: () -> some View) -> some View {
        if #available(iOS 26.0, *) { safeAreaBar(edge: .top, spacing: spacing, content: bar) } else {
            let bar = bar()
            safeAreaInset(edge: .top, spacing: spacing) { bar.frame(maxWidth: .infinity).background(.bar) }
        }
    }
}

struct FrostGroup<Content: View>: View {
    var spacing: CGFloat?
    @ViewBuilder let content: Content

    var body: some View {
        if #available(iOS 26.0, *) { GlassEffectContainer(spacing: spacing) { content } } else { content }
    }
}

/// The cross that closes a sheet.
struct CloseButton: View {
    let action: @MainActor () -> Void
    init(action: @escaping @MainActor () -> Void) { self.action = action }

    var body: some View {
        if #available(iOS 26.0, *) { Button(role: .close, action: action) } else {
            Button(action: action) { Image(systemName: "xmark").fontWeight(.semibold) }
        }
    }
}

/// The cross that gives up what was begun.
struct CancelButton: View {
    let action: @MainActor () -> Void
    init(action: @escaping @MainActor () -> Void) { self.action = action }

    var body: some View {
        if #available(iOS 26.0, *) { Button(role: .cancel, action: action) } else {
            Button(role: .cancel, action: action) { Text("Отмена") }
        }
    }
}

/// The tick that says it is done.
struct ConfirmButton: View {
    let action: @MainActor () -> Void
    init(action: @escaping @MainActor () -> Void) { self.action = action }

    var body: some View {
        if #available(iOS 26.0, *) { Button(role: .confirm, action: action) } else {
            Button(action: action) { Image(systemName: "checkmark").fontWeight(.semibold) }
        }
    }
}

/// The gap that parts the glass of two buttons in a bar.
struct BarSpace: ToolbarContent {
    enum Width { case fixed, flexible }
    let width: Width
    let placement: ToolbarItemPlacement
    init(_ width: Width, placement: ToolbarItemPlacement = .automatic) { (self.width, self.placement) = (width, placement) }

    var body: some ToolbarContent {
        if #available(iOS 26.0, *) {
            ToolbarSpacer(width == .fixed ? .fixed : .flexible, placement: placement)
        } else {
            // Without glass there is nothing to part; at the bottom a wide gap still pushes the rest aside.
            ToolbarItem(placement: placement) { if width == .flexible { Spacer() } }
        }
    }
}

/// Whether this system has everything iOS 26 brought. The Mac always has.
enum Newer {
    static var system: Bool { if #available(iOS 26.0, *) { true } else { false } }
}

#if os(iOS)
import ActivityKit

extension ActivityState {
    /// Handed to iOS ahead of its time, which only iOS 26 takes.
    var isPending: Bool { if #available(iOS 26.0, *) { self == .pending } else { false } }
}

/// The search field at the bottom. Before iOS 26 the system puts it under the title by itself.
struct BottomSearch: ToolbarContent {
    var body: some ToolbarContent {
        if #available(iOS 26.0, *) { DefaultToolbarItem(kind: .search, placement: .bottomBar) } else {
            ToolbarItem(placement: .bottomBar) { Spacer() }
        }
    }
}

/// Words in the place of the title, without the glass a button would have.
struct BareLeading<Content: View>: ToolbarContent {
    @ViewBuilder let content: Content
    var body: some ToolbarContent {
        if #available(iOS 26.0, *) {
            ToolbarItem(placement: .topBarLeading) { content }.sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .topBarLeading) { content }
        }
    }
}

/// A line under the small title.
struct SubtitleItem<Content: View>: ToolbarContent {
    @ViewBuilder let content: Content
    var body: some ToolbarContent {
        if #available(iOS 26.0, *) { ToolbarItem(placement: .subtitle) { content } }
    }
}
#endif

extension View {
    /// How the letters go under the title: `hard` as one plate, `hidden` not at all.
    @ViewBuilder
    func topEdge(hard: Bool, hidden: Bool) -> some View {
        if #available(iOS 26.0, *) {
            scrollEdgeEffectStyle(hard ? .hard : .automatic, for: .top).scrollEdgeEffectHidden(hidden, for: .top)
        } else {
            #if os(iOS)
            toolbarBackground(hidden ? .hidden : .automatic, for: .navigationBar)
            #else
            self
            #endif
        }
    }

    @ViewBuilder
    func softTopEdge() -> some View {
        if #available(iOS 26.0, *) { scrollEdgeEffectStyle(.soft, for: .top) } else { self }
    }

    #if os(iOS)
    @ViewBuilder
    func rowInsets(vertical: CGFloat) -> some View {
        if #available(iOS 26.0, *) { listRowInsets(.vertical, vertical) } else { listRowInsets(EdgeInsets(top: vertical, leading: 16, bottom: vertical, trailing: 16)) }
    }

    /// The letters down the right side.
    @ViewBuilder
    func sideLetters(_ shown: Bool) -> some View {
        if #available(iOS 26.0, *) { listSectionIndexVisibility(shown ? .visible : .hidden) } else { self }
    }

    /// The round button opens the search at once.
    @ViewBuilder
    func searchOpens(_ at: Bool) -> some View {
        if #available(iOS 26.0, *) { tabViewSearchActivation(at ? .searchTabSelection : .automatic) } else { self }
    }
    #endif

    @ViewBuilder
    func playgroundSheet(isPresented: Binding<Bool>, concept: String, done: @escaping (URL) -> Void) -> some View {
        if #available(iOS 18.1, *) { imagePlaygroundSheet(isPresented: isPresented, concept: concept, onCompletion: done) } else { self }
    }

    @ViewBuilder
    func iconGap(_ gap: CGFloat) -> some View {
        if #available(iOS 26.0, *) { labelIconToTitleSpacing(gap) } else { self }
    }
}

extension Section where Parent: View, Content: View, Footer: View {
    @ViewBuilder
    func sideLetter(_ letter: String) -> some View {
        if #available(iOS 26.0, *) { sectionIndexLabel(letter) } else { self }
    }
}

extension View {
    /// What Siri takes "this" for.
    @ViewBuilder
    func onScreen(_ entity: EntityIdentifier?) -> some View {
        if #available(iOS 18.4, *) { appEntityIdentifier(entity) } else { self }
    }
}
