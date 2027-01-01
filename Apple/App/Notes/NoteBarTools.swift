#if os(iOS)
import SwiftUI

/// The buttons of the bar over the keyboard, in the order they come in when nobody chose another one.
enum NoteBarTool: String, CaseIterable, Identifiable {
    case outdent, indent, format, check, table, files, draw
    case bold, italic, under, strike, mark, link, quote
    case left, right, up, down, bullets

    var id: Self { self }

    static let key = "notesBar"
    /// So many stand beside each other on an iPhone; the rest is on the next pages.
    static let onPage = 7

    /// The chosen ones, in their order: "bold,check,table". Nothing written down means all of them; a name an older or
    /// newer version wrote is passed over.
    static func chosen(_ stored: String) -> [NoteBarTool] {
        var out: [NoteBarTool] = []
        for t in stored.split(separator: ",").compactMap({ NoteBarTool(rawValue: String($0)) }) where !out.contains(t) { out.append(t) }
        return out.isEmpty ? allCases : out
    }

    static func stored(_ tools: [NoteBarTool]) -> String { tools == allCases ? "" : tools.map(\.rawValue).joined(separator: ",") }

    /// A note that lives in a mailbox knows only words, lists and files.
    var isForPlain: Bool { ![.table, .draw, .mark, .link].contains(self) }
    /// What the words of a table's cell can take.
    var isForCells: Bool { [.check, .table, .files, .draw].contains(self) }
    /// The looks of the words, wanted as soon as some are chosen.
    var isLook: Bool { [.bold, .italic, .under, .strike, .mark].contains(self) }

    var title: LocalizedStringKey {
        switch self {
        case .outdent: "Уменьшить отступ"
        case .indent: "Увеличить отступ"
        case .format: "Формат"
        case .check: "Список дел"
        case .table: "Таблица"
        case .files: "Вложения"
        case .draw: "Рисунок"
        case .bold: "Жирный"
        case .italic: "Курсив"
        case .under: "Подчёркнутый"
        case .strike: "Зачёркнутый"
        case .mark: "Цвет выделения"
        case .link: "Добавить ссылку"
        case .quote: "Блок цитаты"
        case .left: "По левому краю"
        case .right: "По правому краю"
        case .up: "Поднять строку"
        case .down: "Опустить строку"
        case .bullets: "Маркеры"
        }
    }

    var symbol: String {
        switch self {
        case .outdent: "decrease.indent"
        case .indent: "increase.indent"
        case .format: "textformat"
        case .check: "checklist"
        case .table: "tablecells"
        case .files: "paperclip"
        case .draw: "pencil.tip.crop.circle"
        case .bold: "bold"
        case .italic: "italic"
        case .under: "underline"
        case .strike: "strikethrough"
        case .mark: "highlighter"
        case .link: "link"
        case .quote: "text.quote"
        case .left: "text.alignleft"
        case .right: "text.alignright"
        case .up: "arrow.up.to.line"
        case .down: "arrow.down.to.line"
        case .bullets: "list.bullet"
        }
    }
}

/// Which buttons the bar has and in what order: a list that is always being edited.
struct NoteBarPage: View {
    @AppStorage(NoteBarTool.key) private var stored = ""

    private var tools: [NoteBarTool] { NoteBarTool.chosen(stored) }
    private var others: [NoteBarTool] { NoteBarTool.allCases.filter { !tools.contains($0) } }

    var body: some View {
        List {
            Section {
                ForEach(tools) { t in
                    HStack(spacing: 14) {
                        // The last one stays: an empty bar would be no bar.
                        change("minus.circle.fill", .red, "Убрать с панели", t) { set(tools.filter { $0 != t }) }
                            .disabled(tools.count == 1).opacity(tools.count == 1 ? 0.35 : 1)
                        row(t)
                    }
                    .deleteDisabled(true)
                }
                .onMove { from, to in
                    var all = tools
                    all.move(fromOffsets: from, toOffset: to)
                    set(all)
                }
            } header: { Text("На панели") } footer: {
                Text("На iPhone на одной странице панели семь кнопок, остальные на следующих. Тяните строки, чтобы поменять порядок.")
            }
            if !others.isEmpty {
                Section("Другие кнопки") {
                    ForEach(others) { t in
                        HStack(spacing: 14) {
                            change("plus.circle.fill", .green, "Добавить на панель", t) { set(tools + [t]) }
                            row(t)
                        }
                        .deleteDisabled(true).moveDisabled(true)
                    }
                }
            }
            if !stored.isEmpty {
                Section { Button("Сбросить", role: .destructive) { set(NoteBarTool.allCases) }.accessibilityIdentifier("note.bar.reset") }
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Панель заметок")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ t: NoteBarTool) -> some View {
        Label { Text(t.title) } icon: { Image(systemName: t.symbol).foregroundStyle(Color.notes) }
    }

    private func change(_ symbol: String, _ color: Color, _ name: LocalizedStringKey, _ t: NoteBarTool, run: @escaping () -> Void) -> some View {
        Button(action: run) { Image(systemName: symbol).font(.title3).symbolRenderingMode(.palette).foregroundStyle(.white, color) }
            .buttonStyle(.borderless)
            .accessibilityLabel(name)
            .accessibilityIdentifier("note.bar." + t.rawValue)
    }

    private func set(_ all: [NoteBarTool]) {
        Haptics.play(.selection)
        withAnimation(Motion.smooth) { stored = NoteBarTool.stored(all) }
        SettingsPages.changed(NoteBarTool.key)
    }
}
#endif
