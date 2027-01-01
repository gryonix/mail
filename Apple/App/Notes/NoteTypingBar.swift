#if os(iOS)
import SwiftUI

/// The measures of the buttons under a note, the same for all of them.
enum NoteBar {
    static let icon: CGFloat = 21, side: CGFloat = 50
    /// Without the keyboard they lie at the edge, as far from below as from the side.
    @MainActor static var below: CGFloat {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return (scene?.keyWindow?.safeAreaInsets.bottom ?? 0) > 30 ? -10 : 10
    }
}

/// Holds the strip around it still up and down: a horizontal one gives way there as well, and the buttons slid out of the bar.
/// The pull itself is still the strip's, so that a finger going up or down over a button does not press it.
private struct OnlySideways: UIViewRepresentable {
    final class Finder: UIView {
        private weak var strip: UIScrollView?
        private var watch: NSKeyValueObservation?
        override func didMoveToWindow() { super.didMoveToWindow(); hold() }
        override func layoutSubviews() { super.layoutSubviews(); hold() }
        func hold() {
            var v = superview
            while let now = v, !(now is UIScrollView) { v = now.superview }
            guard let found = v as? UIScrollView else { return }
            if found.contentInsetAdjustmentBehavior != .never { found.contentInsetAdjustmentBehavior = .never }
            if !found.alwaysBounceVertical { found.alwaysBounceVertical = true }
            guard found !== strip else { return }
            strip = found
            watch = found.observe(\.contentOffset) { strip, _ in
                MainActor.assumeIsolated { if strip.contentOffset.y != 0 { strip.contentOffset.y = 0 } }
            }
        }
    }
    func makeUIView(context: Context) -> Finder { let v = Finder(); v.isUserInteractionEnabled = false; return v }
    func updateUIView(_ v: Finder, context: Context) { v.hold() }
}

/// The bar over the keyboard while a note is written: the buttons the person chose (`NoteBarTool`), in pages turned with the
/// finger. As soon as words are chosen it goes to their looks by itself.
struct NoteTypingBar<Files: View>: View {
    let writer: NoteWriter
    var plain = false
    let formats: () -> Void
    let check: () -> Void
    let draw: () -> Void
    @ViewBuilder let files: () -> Files

    @State private var width: CGFloat = 380
    @State private var place: Int? = 0
    /// It went to the looks because words were chosen, and goes back with them.
    @State private var went = false
    @AppStorage("notesLastMark") private var lastMark = NoteRun.Mark.purple.rawValue
    @AppStorage(NoteBarTool.key) private var stored = ""

    private var tools: NoteTools { writer.tools }

    var body: some View {
        let all = NoteBarTool.chosen(stored).filter { !plain || $0.isForPlain }
        // On the iPad all of it stands there at once.
        let fits = width > CGFloat(all.count) * 40 + 24
        // The same room for every button, so that the pages look alike.
        let room = min((width - 24) / CGFloat(fits ? max(all.count, 1) : NoteBarTool.onPage), 52)
        let pages = fits ? [all] : stride(from: 0, to: all.count, by: NoteBarTool.onPage).map { Array(all[$0..<min($0 + NoteBarTool.onPage, all.count)]) }
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(Array(pages.enumerated()), id: \.offset) { n, page in
                    HStack(spacing: 0) {
                        ForEach(page) { t in
                            // The words of a cell have no looks of their own.
                            let off = tools.inTable && !t.isForCells || tools.kind.isList && (t == .left || t == .right)
                            tool(t, room).disabled(off).opacity(off ? 0.35 : 1)
                        }
                    }
                    .frame(width: width).id(n)
                }
            }
            .scrollTargetLayout()
            .background { OnlySideways() }
        }
        .scrollPosition(id: $place, anchor: .leading)
        .scrollTargetBehavior(.paging)
        .scrollDisabled(pages.count < 2)
        .frame(height: 48)
        .clipShape(.capsule)
        .overlay(alignment: .bottom) { if pages.count > 1 { dots(pages.count) } }
        // The glass lies under the buttons and does not answer the finger: as their own it was pulled along up and down, and
        // the menu of the paper clip grew out of the whole bar, which had to put itself together again afterwards.
        .background { Color.clear.frosted(.regular, in: .capsule) }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onChange(of: tools.selecting) { _, on in
            guard let looks = pages.firstIndex(where: { $0.contains(where: \.isLook) }), looks > 0 else { return }
            if on, (place ?? 0) == 0 { went = true; go(looks) } else if !on, went { went = false; go(0) }
        }
        .onChange(of: stored) { place = 0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("note.bar")
    }

    /// Which of the pages is shown.
    private func dots(_ count: Int) -> some View {
        HStack(spacing: 5) {
            ForEach(0..<count, id: \.self) { n in
                Circle().fill(.primary.opacity(n == place ?? 0 ? 0.6 : 0.2)).frame(width: 4, height: 4)
            }
        }
        .padding(.bottom, 4)
        .animation(Motion.smooth, value: place)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func go(_ page: Int) { withAnimation(Motion.smooth) { place = page } }

    @ViewBuilder private func tool(_ t: NoteBarTool, _ w: CGFloat) -> some View {
        switch t {
        case .outdent: button(t, w) { writer.indent(by: -1) }
        case .indent: button(t, w) { writer.indent(by: 1) }
        case .format: button(t, w, run: formats)
        case .check: button(t, w, tools.kind == .check, run: check)
        case .table:
            if let table = tools.table {
                Menu { NoteTableMenu(model: table) } label: { icon(t.symbol, w, true) }
                    .buttonStyle(.plain).accessibilityLabel(t.title).accessibilityIdentifier("note.tablecells")
            } else { button(t, w) { writer.insert(table: 2, 2) } }
        case .files:
            Menu { files() } label: { icon(t.symbol, w) }
                .buttonStyle(.plain).accessibilityLabel(t.title).accessibilityIdentifier("note.paperclip")
        case .draw: button(t, w, run: draw)
        case .bold: button(t, w, tools.bold) { writer.toggle(.bold) }
        case .italic: button(t, w, tools.italic) { writer.toggle(.italic) }
        case .under: button(t, w, tools.under) { writer.toggle(.under) }
        case .strike: button(t, w, tools.strike) { writer.toggle(.strike) }
        case .mark:
            // A touch marks with the last colour or takes it away, holding offers them all.
            Menu {
                ForEach(NoteRun.Mark.allCases, id: \.self) { m in
                    Button { mark(m) } label: { Label { Text(m.name) } icon: { m.dot(tools.color == m) } }
                }
            } label: {
                icon(t.symbol, w).foregroundStyle(tools.color.map { Color($0) } ?? .primary)
            } primaryAction: { mark(tools.color ?? NoteRun.Mark(rawValue: lastMark) ?? .purple) }
                .menuOrder(.fixed).buttonStyle(.plain).accessibilityLabel(t.title).accessibilityIdentifier("note.highlighter")
        case .link: button(t, w, tools.link != nil) { if writer.linkRange != nil { writer.editLink() } else { writer.onLink?() } }
        case .left: button(t, w, !tools.right) { writer.align(right: false) }
        case .right: button(t, w, tools.right) { writer.align(right: true) }
        case .up: button(t, w) { writer.moveLines(up: true) }
        case .down: button(t, w) { writer.moveLines(up: false) }
        case .quote:
            Button { Haptics.play(.tap); writer.set(.quote) } label: {
                HStack(spacing: 3) {
                    Capsule().frame(width: 2, height: 22)
                    RoundedRectangle(cornerRadius: 3, style: .continuous).opacity(0.55).frame(width: 19, height: 19)
                }
                .foregroundStyle(tools.kind == .quote ? Color.notes : .primary)
                .frame(width: w, height: 48).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel(t.title).accessibilityIdentifier("note.quote")
        case .bullets: button(t, w, tools.kind == .bullet) { writer.set(.bullet) }
        }
    }

    private func mark(_ m: NoteRun.Mark) {
        Haptics.play(.tap)
        lastMark = m.rawValue
        writer.mark(m)
    }

    private func icon(_ symbol: String, _ w: CGFloat, _ on: Bool = false) -> some View {
        Image(systemName: symbol).font(.system(size: NoteBar.icon, weight: .medium)).foregroundStyle(on ? Color.notes : .primary)
            .frame(width: w, height: 48).contentShape(Rectangle())
    }

    private func button(_ t: NoteBarTool, _ w: CGFloat, _ on: Bool = false, run: @escaping () -> Void) -> some View {
        Button { Haptics.play(.tap); run() } label: { icon(t.symbol, w, on) }
            .buttonStyle(.plain)
            .accessibilityLabel(t.title)
            .accessibilityIdentifier("note." + t.symbol)
            .accessibilityAddTraits(on ? .isSelected : [])
    }
}
#endif
