import SwiftUI

/// Pages grow out of the touched place, from iOS 18
@MainActor
enum Grow {
    /// Places on screen something can grow out of
    fileprivate static var there: [String: Int] = [:]
    /// A page is just growing over the others
    static var covers: Bool { came.timeIntervalSinceNow > -0.6 }
    fileprivate static var came = Date.distantPast
    private static var touched: (id: String, at: Date)?

    /// A pressed button says where it stands
    static func touch(_ id: String) { touched = (id, .now) }

    /// The button of a bar pressed just now
    static var button: String? { touched.flatMap { $0.at.timeIntervalSinceNow > -4 ? $0.id : nil } }

    fileprivate static func has(_ id: String) -> Bool { there[id, default: 0] > 0 || button == id }

    /// The name of the place that opens this value
    static func page(_ value: some Hashable) -> String { "page|\(type(of: value))|\(value.hashValue)" }

    /// This place if shown, else the button just pressed
    static func place(_ id: String) -> String? { has(id) ? id : button }
}

extension EnvironmentValues {
    /// Of one section: the same thing may stand in two
    @Entry var growRoom: Namespace.ID?
    /// Of the whole window, for its own sheets
    @Entry var growWindow: Namespace.ID?
}

/// Goes around a navigation stack, or around the window
struct GrowRoom: ViewModifier {
    var window = false
    @Namespace private var room

    func body(content: Content) -> some View {
        if window { content.environment(\.growWindow, room) } else { content.environment(\.growRoom, room) }
    }
}

extension View {
    /// A page with the same id grows from here
    @ViewBuilder func grows(_ id: String, corner: CGFloat? = nil, inWindow: Bool = false) -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *) { modifier(GrowSource(id: id, corner: corner, inWindow: inWindow)) } else { self }
        #else
        self
        #endif
    }

    /// For the label of a menu in a bar
    @ViewBuilder func standsHere(_ id: String) -> some View {
        if #available(iOS 26.0, macOS 26.0, tvOS 26.0, *) { counted(id) } else { self }
    }

    fileprivate func counted(_ id: String) -> some View {
        onAppear { Grow.there[id, default: 0] += 1 }
            .onDisappear { if let n = Grow.there[id] { Grow.there[id] = n > 1 ? n - 1 : nil } }
    }

    /// On the page or the sheet that opens
    @ViewBuilder func grown(_ id: String?, inWindow: Bool = false) -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *) { modifier(Grown(id: id, inWindow: inWindow)) } else { self }
        #else
        self
        #endif
    }
}

#if os(iOS)
@available(iOS 18.0, *)
private struct GrowSource: ViewModifier {
    let id: String
    let corner: CGFloat?
    /// Plain words need room, or the round corners cut them
    private var margin: CGFloat { corner == nil ? 8 : 0 }
    let inWindow: Bool
    @Environment(\.growRoom) private var room
    @Environment(\.growWindow) private var window

    func body(content: Content) -> some View {
        if let room = inWindow ? window : room {
            content
                .padding(margin)
                .matchedTransitionSource(id: id, in: room) { $0.clipShape(RoundedRectangle(cornerRadius: corner ?? 14, style: .continuous)) }
                .padding(-margin)
                .counted(id)
        } else { content }
    }
}

@available(iOS 18.0, *)
private struct Grown: ViewModifier {
    let id: String?
    let inWindow: Bool
    @Environment(\.growRoom) private var room
    @Environment(\.growWindow) private var window
    /// Decided once: a change would build the page anew
    @State private var from: String?
    @State private var shown = false

    init(id: String?, inWindow: Bool) {
        (self.id, self.inWindow) = (id, inWindow)
        _from = State(initialValue: id.flatMap { Grow.has($0) ? $0 : nil })
    }

    func body(content: Content) -> some View {
        if let from, let space = inWindow ? window : room {
            // The current id: the page may turn to the next.
            content.navigationTransition(.zoom(sourceID: inWindow ? from : id ?? from, in: space))
                .onAppear { if !inWindow, !shown { (shown, Grow.came) = (true, .now) } }
        } else { content }
    }
}

#endif

extension ToolbarContent {
    /// For a button of a bar, from iOS 26
    @ToolbarContentBuilder func growsButton(_ id: String, _ space: Namespace.ID?) -> some ToolbarContent {
        #if os(iOS)
        if #available(iOS 26.0, *), let space { matchedTransitionSource(id: id, in: space) } else { self }
        #else
        self
        #endif
    }
}
