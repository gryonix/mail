import ImagePlayground
import SwiftUI

/// What Apple's Notes adds to the menu over chosen words. On the iPhone and iPad in Apple's order,
/// as its pictures show: Delete under Paste, then the link, the divider, a file, the format and Playground, and after
/// them the system's Look Up, Translate, Find and Share. The menu of the Mac has the indentation and Markdown as well.
@MainActor
struct NoteMenuItem {
    var title: String
    var symbol = ""
    var on = false
    var color: NoteRun.Mark?
    var children: [[NoteMenuItem]] = []
    var act: () -> Void = {}

    /// The link: put in, or what can be done with the one under the cursor.
    private static func link(_ writer: NoteWriter) -> [NoteMenuItem] {
        if writer.linkRange != nil {
            return [
                NoteMenuItem(title: String(localized: "Изменить ссылку"), symbol: "link") { writer.editLink() },
                NoteMenuItem(title: String(localized: "Скопировать ссылку"), symbol: "doc.on.doc") { if let to = writer.linkHere { Self.copy(to) } },
                NoteMenuItem(title: String(localized: "Удалить ссылку"), symbol: "personalhotspot.slash") { writer.removeLink() },
            ]
        }
        return writer.plain ? [] : [NoteMenuItem(title: String(localized: "Добавить ссылку"), symbol: "link") { writer.onLink?() }]
    }

    private static func looks(_ writer: NoteWriter) -> [[NoteMenuItem]] {
        let tools = writer.tools
        func look(_ title: String, _ symbol: String, _ on: Bool, _ look: NoteWriter.Look) -> NoteMenuItem {
            NoteMenuItem(title: title, symbol: symbol, on: on) { writer.toggle(look) }
        }
        let looks = [look(String(localized: "Жирный"), "bold", tools.bold, .bold), look(String(localized: "Курсив"), "italic", tools.italic, .italic),
                     look(String(localized: "Подчёркнутый"), "underline", tools.under, .under), look(String(localized: "Зачёркнутый"), "strikethrough", tools.strike, .strike)]
        let mark = NoteMenuItem(title: String(localized: "Выделить"), symbol: "highlighter", on: tools.color != nil, children: [NoteRun.Mark.allCases.map { m in
            NoteMenuItem(title: m.name, on: tools.color == m, color: m) { writer.mark(m) }
        }])
        return writer.plain ? [looks] : [looks, [mark]]
    }

    private static func putIn(_ writer: NoteWriter) -> [[NoteMenuItem]] {
        writer.plain ? [] : [
            [NoteMenuItem(title: String(localized: "Вставить разделитель"), symbol: "text.line.3.summary") { writer.insert([NoteLine(.divider)]) }],
            [NoteMenuItem(title: String(localized: "Вложить файл"), symbol: "doc") { writer.onFile?() }],
        ]
    }

    private static func playground(_ writer: NoteWriter) -> [NoteMenuItem] {
        guard #available(iOS 18.1, *), !writer.plain, ImagePlaygroundViewController.isAvailable, let r = writer.view?.selected, r.length > 0 else { return [] }
        return [NoteMenuItem(title: String(localized: "Добавить в Playground"), symbol: "apple.image.playground") { writer.onPlayground?((writer.storage.string as NSString).substring(with: r)) }]
    }

    #if os(iOS)
    /// The whole menu, with the system's own part around ours.
    static func menu(_ writer: NoteWriter, _ system: [UIMenuElement]) -> UIMenu {
        let chosen = (writer.view?.selected.length ?? 0) > 0
        var ours = [link(writer)]
        if chosen {
            ours += putIn(writer) + [[NoteMenuItem(title: String(localized: "Формат"), symbol: "bold.italic.underline", children: looks(writer))], playground(writer)]
        }
        let own: [UIMenuElement] = ours.filter { !$0.isEmpty }.map { UIMenu(options: .displayInline, children: $0.map(\.element)) }
        func id(_ e: UIMenuElement) -> UIMenu.Identifier? { (e as? UIMenu)?.identifier }
        // The system's Bold, Italic and Underline would stand there a second time.
        var out = system.filter { id($0) != .format && id($0) != .textStyle }
        if chosen {
            let delete = UIAction(title: String(localized: "Удалить"), image: UIImage(systemName: "trash"), attributes: .destructive) { _ in writer.view?.insert("") }
            out.insert(delete, at: (out.firstIndex { id($0) == .standardEdit } ?? -1) + 1)
        }
        let after = out.firstIndex { [.lookup, .find, .share].contains(id($0)) } ?? out.count
        out.insert(contentsOf: own, at: after)
        return UIMenu(children: out)
    }
    #else
    /// In groups, as they are parted by a line.
    static func groups(_ writer: NoteWriter) -> [[NoteMenuItem]] {
        let tools = writer.tools, chosen = (writer.view?.selected.length ?? 0) > 0
        func style(_ title: String, _ kind: NoteLine.Kind) -> NoteMenuItem {
            NoteMenuItem(title: title, on: tools.kind == kind) { if tools.kind != kind { writer.set(kind) } }
        }
        func list(_ title: String, _ symbol: String, _ kind: NoteLine.Kind) -> NoteMenuItem {
            NoteMenuItem(title: title, symbol: symbol, on: tools.kind == kind) { writer.set(kind) }
        }
        var out: [[NoteMenuItem]] = []
        if !writer.plain {
            let styles = [style(String(localized: "note.style.title", defaultValue: "Название", comment: "The biggest text style of a note"), .title),
                          style(String(localized: "Заголовок"), .heading), style(String(localized: "Подзаголовок"), .subheading),
                          style(String(localized: "note.style.body", defaultValue: "Текст", comment: "The plain text style of a note"), .body),
                          style(String(localized: "Моноширинный"), .mono)]
            let lists = [list(String(localized: "Маркированный список"), "list.bullet", .bullet), list(String(localized: "Список с тире"), "list.dash", .dash),
                         list(String(localized: "Нумерованный список"), "list.number", .number), list(String(localized: "Контрольный список"), "checklist", .check),
                         list(String(localized: "Цитата"), "text.quote", .quote)]
            out.append([
                NoteMenuItem(title: String(localized: "Формат"), symbol: "textformat", children: looks(writer) + [styles, lists]),
                NoteMenuItem(title: String(localized: "Отступ"), symbol: "increase.indent", children: [[
                    NoteMenuItem(title: String(localized: "Увеличить отступ"), symbol: "increase.indent") { writer.indent(by: 1) },
                    NoteMenuItem(title: String(localized: "Уменьшить отступ"), symbol: "decrease.indent") { writer.indent(by: -1) }], [
                    NoteMenuItem(title: String(localized: "По левому краю"), symbol: "text.alignleft", on: !tools.right) { writer.align(right: false) },
                    NoteMenuItem(title: String(localized: "По правому краю"), symbol: "text.alignright", on: tools.right) { writer.align(right: true) }]]),
            ])
        }
        let link = link(writer)
        if !link.isEmpty { out.append(link) }
        out += putIn(writer)
        let play = playground(writer)
        if !play.isEmpty { out.append(play) }
        var markdown: [NoteMenuItem] = []
        if chosen { markdown.append(NoteMenuItem(title: String(localized: "Скопировать как Markdown"), symbol: "document.on.document") { Self.copy(NoteMarkdown.write(writer.chosenLines)) }) }
        if hasText, !writer.plain {
            markdown.append(NoteMenuItem(title: String(localized: "Вставить как Markdown"), symbol: "document.on.clipboard") { if let t = pasted { writer.replaceChosen(with: NoteMarkdown.read(t)) } })
        }
        if !markdown.isEmpty { out.append(markdown) }
        return out
    }
    #endif

    #if os(iOS)
    private static func copy(_ s: String) { UIPasteboard.general.string = s }

    var element: UIMenuElement {
        let image = color.map { UIImage(systemName: "circle.fill")!.withTintColor(NoteLook.color($0), renderingMode: .alwaysOriginal) } ?? UIImage(systemName: symbol)
        if children.isEmpty { return UIAction(title: title, image: image, state: on ? .on : .off) { _ in act() } }
        return UIMenu(title: title, image: image, children: children.count == 1 ? children[0].map(\.element) : children.map { UIMenu(options: .displayInline, children: $0.map(\.element)) })
    }
    #else
    private static func copy(_ s: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }
    private static var hasText: Bool { NSPasteboard.general.availableType(from: [.string]) != nil }
    private static var pasted: String? { NSPasteboard.general.string(forType: .string) }

    private final class Item: NSMenuItem {
        var act: () -> Void = {}
        @objc func run() { act() }
    }

    var element: NSMenuItem {
        let item = Item(title: title, action: nil, keyEquivalent: "")
        item.image = color.map { m in
            NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)!.withSymbolConfiguration(.init(paletteColors: [NoteLook.color(m)]))!
        } ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        if children.isEmpty {
            item.act = act
            item.target = item
            item.action = #selector(Item.run)
            item.state = on ? .on : .off
        } else {
            let sub = NSMenu(title: title)
            for (n, group) in children.enumerated() {
                if n > 0 { sub.addItem(.separator()) }
                group.forEach { sub.addItem($0.element) }
            }
            item.submenu = sub
        }
        return item
    }
    #endif
}

extension NoteWriter {
    /// Where the link under the cursor leads.
    var linkHere: String? { linkRange.flatMap { storage.attribute(.noteLink, at: $0.location, effectiveRange: nil) as? String } }

    /// The page of the link, with the whole link chosen: what is written there takes its place.
    func editLink() {
        guard let r = linkRange else { return }
        view?.selected = r
        onLink?()
    }

    /// The chosen words with their looks and the kinds of their lines.
    var chosenLines: [NoteLine] {
        guard let r = view?.selected, r.length > 0 else { return [] }
        return NoteLook.lines(storage.attributedSubstring(from: r))
    }

    /// Lines in the place of what is chosen.
    func replaceChosen(with lines: [NoteLine]) {
        guard let view, !lines.isEmpty else { return }
        if view.selected.length > 0 { view.insert("") }
        insert(lines)
    }
}
