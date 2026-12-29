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

/// The bar over the keyboard while a note is written, button for button as in Apple's Notes: over the whole width, drawn along with the finger. What is put in, then the looks of the words, then the
/// lines. As soon as words are chosen it goes to their looks by itself.
struct NoteTypingBar<Files: View>: View {
    let writer: NoteWriter
    var plain = false
    let formats: () -> Void
    let check: () -> Void
    let draw: () -> Void
    @ViewBuilder let files: () -> Files

    @State private var width: CGFloat = 380
    @State private var place: Part? = .insert
    /// It went to the looks because words were chosen, and goes back with them.
    @State private var went = false
    @AppStorage("notesLastMark") private var lastMark = NoteRun.Mark.purple.rawValue

    private enum Part: Hashable { case insert, look, lines }
    private var tools: NoteTools { writer.tools }
    /// On the iPad all of it stands there at once.
    private var fits: Bool { width > 17 * 46 }
    private func room(_ count: CGFloat) -> CGFloat { fits ? (width - 16) / 17 : (width - 16) / count }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                // The next group looks in at the edge, so that one sees that there is more.
                HStack(spacing: 0) { insert(room(plain ? 3.4 : 5.4)) }.id(Part.insert)
                // The words of a cell have no looks of their own.
                Group {
                    HStack(spacing: 0) { looks(room(plain ? 4.4 : 6.4)) }.id(Part.look)
                    HStack(spacing: 0) { lines(room(6)) }.id(Part.lines)
                }
                .disabled(tools.inTable).opacity(tools.inTable ? 0.35 : 1)
            }
            .scrollTargetLayout()
            .padding(.horizontal, 8)
        }
        .scrollPosition(id: $place, anchor: .leading)
        .scrollTargetBehavior(.viewAligned(limitBehavior: .never))
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: 48)
        .clipShape(.capsule)
        .glassEffect(.regular.interactive(), in: .capsule)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onChange(of: tools.selecting) { _, on in
            if on, place == .insert || place == nil { went = true; go(.look) } else if !on, went { went = false; go(.insert) }
        }
        .accessibilityIdentifier("note.bar")
    }

    private func go(_ p: Part) { withAnimation(Motion.smooth) { place = p } }

    @ViewBuilder private func insert(_ w: CGFloat) -> some View {
        button("Формат", "textformat", w, run: formats).disabled(tools.inTable).opacity(tools.inTable ? 0.35 : 1)
        button("Список дел", "checklist", w, tools.kind == .check, run: check)
        if let table = tools.table {
            Menu { NoteTableMenu(model: table) } label: { icon("tablecells", w, true) }
                .buttonStyle(.plain).accessibilityLabel("Таблица").accessibilityIdentifier("note.tablecells")
        } else if !plain { button("Таблица", "tablecells", w) { writer.insert(table: 2, 2) } }
        Menu { files() } label: { icon("paperclip", w) }
            .buttonStyle(.plain).accessibilityLabel("Вложения").accessibilityIdentifier("note.paperclip")
        if !plain { button("Рисунок", "pencil.tip.crop.circle", w, run: draw) }
    }

    @ViewBuilder private func looks(_ w: CGFloat) -> some View {
        button("Жирный", "bold", w, tools.bold) { writer.toggle(.bold) }
        button("Курсив", "italic", w, tools.italic) { writer.toggle(.italic) }
        button("Подчёркнутый", "underline", w, tools.under) { writer.toggle(.under) }
        button("Зачёркнутый", "strikethrough", w, tools.strike) { writer.toggle(.strike) }
        if !plain {
            // A touch marks with the last colour or takes it away, holding offers them all.
            Menu {
                ForEach(NoteRun.Mark.allCases, id: \.self) { m in
                    Button { mark(m) } label: { Label { Text(m.name) } icon: { m.dot(tools.color == m) } }
                }
            } label: {
                icon("highlighter", w).foregroundStyle(tools.color.map { Color($0) } ?? .primary)
            } primaryAction: { mark(tools.color ?? NoteRun.Mark(rawValue: lastMark) ?? .purple) }
                .menuOrder(.fixed).buttonStyle(.plain).accessibilityLabel("Цвет выделения").accessibilityIdentifier("note.highlighter")
            button("Добавить ссылку", "link", w, tools.link != nil) { if writer.linkRange != nil { writer.editLink() } else { writer.onLink?() } }
        }
    }

    @ViewBuilder private func lines(_ w: CGFloat) -> some View {
        button("Левее", "decrease.indent", w) { writer.indent(by: -1) }
        button("Правее", "increase.indent", w) { writer.indent(by: 1) }
        button("Поднять строку", "arrow.up.to.line", w) { writer.moveLines(up: true) }
        button("Опустить строку", "arrow.down.to.line", w) { writer.moveLines(up: false) }
        Button { Haptics.play(.tap); writer.set(.quote) } label: {
            HStack(spacing: 3) {
                Capsule().frame(width: 2, height: 22)
                RoundedRectangle(cornerRadius: 3, style: .continuous).opacity(0.55).frame(width: 19, height: 19)
            }
            .foregroundStyle(tools.kind == .quote ? Color.notes : .primary)
            .frame(width: w, height: 48).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel("Блок цитаты").accessibilityIdentifier("note.quote")
        button("Маркеры", "list.bullet", w, tools.kind == .bullet) { writer.set(.bullet) }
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

    private func button(_ title: LocalizedStringKey, _ symbol: String, _ w: CGFloat, _ on: Bool = false, run: @escaping () -> Void) -> some View {
        Button { Haptics.play(.tap); run() } label: { icon(symbol, w, on) }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityIdentifier("note." + symbol)
            .accessibilityAddTraits(on ? .isSelected : [])
    }
}
#endif
