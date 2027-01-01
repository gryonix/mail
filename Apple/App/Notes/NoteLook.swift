import SwiftUI
#if os(iOS)
import UIKit
typealias NoteFont = UIFont
typealias NoteColor = UIColor
typealias NoteImage = UIImage
#else
import AppKit
typealias NoteFont = NSFont
typealias NoteColor = NSColor
typealias NoteImage = NSImage
#endif

extension NSAttributedString.Key {
    /// What a paragraph is, on every character of it, its line end too.
    static let noteKind = Self("noteKind"), noteDone = Self("noteDone"), noteIndent = Self("noteIndent"), noteRight = Self("noteRight")
    /// What the person made of the words. The font follows from this and the kind.
    static let noteBold = Self("noteBold"), noteItalic = Self("noteItalic"), noteUnder = Self("noteUnder"), noteStrike = Self("noteStrike")
    static let noteLink = Self("noteLink"), noteColor = Self("noteColor")
    /// A heading whose lines are folded away, and a line that is.
    static let noteFolded = Self("noteFolded"), noteHidden = Self("noteHidden")
    /// A word that is a tag: only its colour, found anew after each change.
    static let noteTag = Self("noteTag")
}

extension Color {
    /// The yellow of Notes: deeper on white, where the bright one could not be read.
    static var notes: Color {
        #if os(iOS)
        Color(uiColor: NoteLook.tint)
        #else
        Color(nsColor: NoteLook.tint)
        #endif
    }
}

/// How the paragraphs and words of a note look.
enum NoteLook {
    #if os(iOS)
    static let step: CGFloat = 32, circle: CGFloat = 22
    #else
    static let step: CGFloat = 24, circle: CGFloat = 15
    #endif

    #if os(iOS)
    static let tint = UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 1, green: 0.84, blue: 0.04, alpha: 1) : UIColor(red: 0.87, green: 0.62, blue: 0.02, alpha: 1) }
    static var text: NoteColor { .label }
    static var faint: NoteColor { .secondaryLabel }
    static var ring: NoteColor { .tertiaryLabel }
    #else
    static let tint = NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(red: 1, green: 0.84, blue: 0.04, alpha: 1) : NSColor(red: 0.87, green: 0.62, blue: 0.02, alpha: 1)
    }
    static var text: NoteColor { .labelColor }
    static var faint: NoteColor { .secondaryLabelColor }
    static var ring: NoteColor { .tertiaryLabelColor }
    #endif

    static func font(_ kind: NoteLine.Kind, bold: Bool, italic: Bool) -> NoteFont {
        let style: NoteFont.TextStyle, weight: NoteFont.Weight
        switch kind {
        case .title: (style, weight) = (.title1, .bold)
        case .heading: (style, weight) = (.title2, bold ? .heavy : .bold)
        case .subheading: (style, weight) = (.title3, bold ? .bold : .semibold)
        default: (style, weight) = (.body, bold ? .bold : .regular)
        }
        let size = NoteFont.preferredFont(forTextStyle: style).pointSize
        var font = kind == .mono ? NoteFont.monospacedSystemFont(ofSize: size * 0.88, weight: weight) : NoteFont.systemFont(ofSize: size, weight: weight)
        if italic {
            #if os(iOS)
            if let d = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.traitItalic)) { font = UIFont(descriptor: d, size: size) }
            #else
            font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            #endif
        }
        return font
    }

    static func paragraph(_ kind: NoteLine.Kind, indent: Int, right: Bool = false) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        // A point of a list moves as a whole, of any other paragraph only the first row does.
        let left = kind.isList ? step * CGFloat(indent + 1) : kind == .quote ? 16 : 0
        p.headIndent = left
        p.firstLineHeadIndent = kind.isList || right ? left : left + step * CGFloat(indent)
        if right { p.alignment = .right }
        p.lineSpacing = 2
        switch kind {
        case .title: p.paragraphSpacing = 6
        case .heading: p.paragraphSpacingBefore = 8; p.paragraphSpacing = 3
        case .subheading: p.paragraphSpacingBefore = 5; p.paragraphSpacing = 2
        case .check: p.paragraphSpacing = 6
        case .picture, .table, .drawing, .file, .audio: p.paragraphSpacingBefore = 4; p.paragraphSpacing = 8
        default: p.paragraphSpacing = 3
        }
        return p
    }

    static func color(_ mark: NoteRun.Mark) -> NoteColor {
        switch mark {
        case .purple: .systemPurple
        case .pink: .systemPink
        case .orange: .systemOrange
        case .mint: .systemMint
        case .blue: .systemBlue
        }
    }

    /// Hardly any height is left of a line that is folded away; its words stay in the text.
    private static let nothing: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        (p.minimumLineHeight, p.maximumLineHeight, p.lineSpacing) = (0.01, 0.01, 0)
        return p
    }()

    /// Everything a character carries: what it is, and what it looks like because of that.
    static func attributes(_ line: NoteLine, _ run: NoteRun = NoteRun(), hidden: Bool = false) -> [NSAttributedString.Key: Any] {
        let done = line.kind == .check && line.done
        var a: [NSAttributedString.Key: Any] = [
            .noteKind: line.kind.rawValue, .noteIndent: line.indent, .noteDone: done,
            .font: font(line.kind, bold: run.bold == true, italic: run.italic == true),
            .paragraphStyle: paragraph(line.kind, indent: line.indent, right: line.right == true),
            .foregroundColor: done || line.kind == .quote ? faint : text,
        ]
        if run.bold == true { a[.noteBold] = true }
        if run.italic == true { a[.noteItalic] = true }
        if run.under == true { a[.noteUnder] = true; a[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if run.strike == true { a[.noteStrike] = true; a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if let link = run.link {
            a[.noteLink] = link
            a[.underlineStyle] = NSUnderlineStyle.single.rawValue
            if !done { a[.foregroundColor] = tint }
        }
        if let mark = run.color {
            a[.noteColor] = mark.rawValue
            a[.backgroundColor] = color(mark).withAlphaComponent(0.2)
            if !done { a[.foregroundColor] = color(mark) }
        }
        if line.right == true { a[.noteRight] = true }
        if line.folded == true { a[.noteFolded] = true }
        if hidden {
            a[.noteHidden] = true
            a[.font] = NoteFont.systemFont(ofSize: 0.01)
            a[.paragraphStyle] = nothing
            a[.foregroundColor] = NoteColor.clear
            for k in [NSAttributedString.Key.backgroundColor, .underlineStyle, .strikethroughStyle] { a[k] = nil }
        }
        return a
    }

    static func run(_ a: [NSAttributedString.Key: Any], text: String = "") -> NoteRun {
        NoteRun(text: text, bold: a[.noteBold] as? Bool, italic: a[.noteItalic] as? Bool, under: a[.noteUnder] as? Bool,
                strike: a[.noteStrike] as? Bool, link: a[.noteLink] as? String, color: (a[.noteColor] as? String).flatMap(NoteRun.Mark.init(rawValue:)))
    }

    /// The kind of a paragraph, without its words.
    static func line(_ a: [NSAttributedString.Key: Any]) -> NoteLine {
        var l = NoteLine((a[.noteKind] as? String).flatMap(NoteLine.Kind.init(rawValue:)) ?? .body)
        l.done = a[.noteDone] as? Bool ?? false
        l.indent = a[.noteIndent] as? Int ?? 0
        l.right = a[.noteRight] as? Bool
        l.folded = a[.noteFolded] as? Bool
        return l
    }

    // MARK: Lines to text, and back

    /// Every line ends with a line end, the last one too: so an empty line has a character that knows what it is.
    static func text(_ lines: [NoteLine]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for line in lines.isEmpty ? [NoteLine(.title)] : lines {
            if line.kind.isBlock {
                let s = NSMutableAttributedString(attachment: NoteBlock(line))
                s.addAttributes(attributes(line), range: NSRange(location: 0, length: s.length))
                out.append(s)
            } else {
                for run in line.runs { out.append(NSAttributedString(string: run.text, attributes: attributes(line, run))) }
            }
            out.append(NSAttributedString(string: "\n", attributes: attributes(line)))
            if !line.kind.isBlock { let n = line.runs.reduce(1) { $0 + ($1.text as NSString).length }; tags(out, in: NSRange(location: out.length - n, length: n)) }
        }
        return out
    }

    static func lines(_ text: NSAttributedString) -> [NoteLine] {
        let s = text.string as NSString
        var out: [NoteLine] = [], at = 0
        while at < s.length {
            let p = s.paragraphRange(for: NSRange(location: at, length: 0))
            at = NSMaxRange(p)
            var line = line(text.attributes(at: p.location, effectiveRange: nil))
            var words = p
            if words.length > 0, s.character(at: NSMaxRange(words) - 1) == 10 { words.length -= 1 }
            text.enumerateAttributes(in: words) { a, r, _ in
                if let block = a[.attachment] as? NoteBlock { line = MainActor.assumeIsolated { block.model.line }; return }
                if line.kind.isBlock { return }
                let run = run(a, text: s.substring(with: r))
                if let last = line.runs.last, last.sameLook(as: run) { line.runs[line.runs.count - 1].text += run.text } else { line.runs.append(run) }
            }
            // Its picture or table was deleted: what is left is an ordinary line.
            if line.kind.isBlock && !holds(text, words) { line = NoteLine() }
            out.append(line)
        }
        return out
    }
}

extension NoteLook {
    static func holds(_ text: NSAttributedString, _ r: NSRange) -> Bool {
        var found = false
        text.enumerateAttribute(.attachment, in: r) { a, _, stop in if a is NoteBlock { found = true; stop.pointee = true } }
        return found
    }

    /// The colour of the tags in a paragraph, laid over what its words look like.
    static func tags(_ text: NSMutableAttributedString, in p: NSRange) {
        let words = (text.string as NSString).substring(with: p)
        for r in NoteTags.ranges(in: words) {
            let at = NSRange(location: p.location + r.location, length: r.length)
            if text.attribute(.noteHidden, at: at.location, effectiveRange: nil) != nil { return }
            text.addAttributes([.noteTag: true, .foregroundColor: tint], range: at)
        }
    }
}

// MARK: - The marks before the lines

/// Draws the circles, dots, dashes and numbers of the lists and the bar of a quote. They are not characters: nothing
/// to select, to copy or to delete by accident.
final class NoteLayout: NSLayoutManager {
    /// The line with the cursor: a heading there shows that it can be folded.
    var cursorLine: Int?

    override func drawBackground(forGlyphRange glyphs: NSRange, at origin: CGPoint) {
        super.drawBackground(forGlyphRange: glyphs, at: origin)
        guard let storage = textStorage, let context = Self.context else { return }
        let s = storage.string as NSString, shown = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        var at = s.paragraphRange(for: NSRange(location: min(shown.location, s.length), length: 0)).location
        while at < min(NSMaxRange(shown), s.length) {
            let p = s.paragraphRange(for: NSRange(location: at, length: 0))
            at = NSMaxRange(p)
            let line = NoteLook.line(storage.attributes(at: p.location, effectiveRange: nil))
            if storage.attribute(.noteHidden, at: p.location, effectiveRange: nil) != nil { continue }
            if let c = chevron(line, p) { draw(chevron: c, line.folded == true, context, origin) }
            guard line.kind.isList || line.kind == .quote else { continue }
            draw(line, p, storage, context, origin)
        }
    }

    private static var context: CGContext? {
        #if os(iOS)
        UIGraphicsGetCurrentContext()
        #else
        NSGraphicsContext.current?.cgContext
        #endif
    }

    /// The middle of the mark of a line, in the text container.
    private func middle(_ line: NoteLine, _ p: NSRange) -> CGPoint {
        let glyph = glyphIndexForCharacter(at: p.location)
        let row = lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let font = textStorage?.attribute(.font, at: p.location, effectiveRange: nil) as? NoteFont ?? NoteLook.font(.body, bold: false, italic: false)
        return CGPoint(x: NoteLook.step * CGFloat(line.indent) + NoteLook.circle / 2 + 1, y: row.minY + location(forGlyphAt: glyph).y - font.capHeight / 2)
    }

    /// The circle of the to-do whose line is at this height, for a finger or the mouse before the words.
    func check(at point: CGPoint) -> NSRange? {
        guard let storage = textStorage, storage.length > 0, let box = textContainers.first else { return nil }
        let glyph = glyphIndex(for: CGPoint(x: max(point.x, 0), y: point.y), in: box)
        let p = (storage.string as NSString).paragraphRange(for: NSRange(location: characterIndexForGlyph(at: glyph), length: 0))
        let line = NoteLook.line(storage.attributes(at: p.location, effectiveRange: nil))
        guard line.kind == .check, storage.attribute(.noteHidden, at: p.location, effectiveRange: nil) == nil else { return nil }
        let m = middle(line, p), near = NoteLook.step * 0.72
        return abs(point.x - m.x) < near && abs(point.y - m.y) < max(near, 20) ? p : nil
    }

    // MARK: Folding

    /// Where the small arrow behind a heading is; nil when it has none.
    private func chevron(_ line: NoteLine, _ p: NSRange) -> CGPoint? {
        guard line.kind.rank != nil, p.location > 0, p.length > 1, line.folded == true || cursorLine == p.location else { return nil }
        let glyphs = glyphRange(forCharacterRange: NSRange(location: NSMaxRange(p) - 2, length: 1), actualCharacterRange: nil)
        let last = boundingRect(forGlyphRange: glyphs, in: textContainers[0]), width = textContainers[0].size.width
        return CGPoint(x: min(last.maxX + 17, width - 10), y: last.midY)
    }

    private func draw(chevron at: CGPoint, _ folded: Bool, _ c: CGContext, _ origin: CGPoint) {
        let x = at.x + origin.x, y = at.y + origin.y, r: CGFloat = 4.5
        c.saveGState()
        c.setStrokeColor((folded ? NoteLook.tint : NoteLook.ring).cgColor)
        c.setLineWidth(2.2)
        c.setLineCap(.round)
        c.setLineJoin(.round)
        c.addLines(between: folded ? [CGPoint(x: x - r / 2, y: y - r), CGPoint(x: x + r / 2, y: y), CGPoint(x: x - r / 2, y: y + r)]
                                   : [CGPoint(x: x - r, y: y - r / 2), CGPoint(x: x, y: y + r / 2), CGPoint(x: x + r, y: y - r / 2)])
        c.strokePath()
        c.restoreGState()
    }

    /// The heading whose arrow is at this place.
    func fold(at point: CGPoint) -> NSRange? {
        guard let storage = textStorage, storage.length > 0, let box = textContainers.first else { return nil }
        let glyph = glyphIndex(for: CGPoint(x: max(point.x, 0), y: point.y), in: box)
        let p = (storage.string as NSString).paragraphRange(for: NSRange(location: characterIndexForGlyph(at: glyph), length: 0))
        guard let c = chevron(NoteLook.line(storage.attributes(at: p.location, effectiveRange: nil)), p) else { return nil }
        return abs(point.x - c.x) < 20 && abs(point.y - c.y) < 20 ? p : nil
    }

    private func draw(_ line: NoteLine, _ p: NSRange, _ storage: NSTextStorage, _ c: CGContext, _ origin: CGPoint) {
        var m = middle(line, p)
        m.x += origin.x
        m.y += origin.y
        c.saveGState()
        defer { c.restoreGState() }
        switch line.kind {
        case .check:
            let r = NoteLook.circle / 2, box = CGRect(x: m.x - r, y: m.y - r, width: 2 * r, height: 2 * r)
            guard line.done else {
                c.setStrokeColor(NoteLook.ring.cgColor)
                c.setLineWidth(r > 9 ? 1.5 : 1.2)
                c.strokeEllipse(in: box.insetBy(dx: 0.8, dy: 0.8))
                return
            }
            c.setFillColor(NoteLook.tint.cgColor)
            c.fillEllipse(in: box)
            c.setStrokeColor(CGColor(gray: 1, alpha: 1))
            c.setLineWidth(r * 0.19)
            c.setLineCap(.round)
            c.setLineJoin(.round)
            c.move(to: CGPoint(x: m.x - r * 0.42, y: m.y + r * 0.04))
            c.addLine(to: CGPoint(x: m.x - r * 0.1, y: m.y + r * 0.38))
            c.addLine(to: CGPoint(x: m.x + r * 0.42, y: m.y - r * 0.36))
            c.strokePath()
        case .bullet:
            let r = NoteLook.step * 0.09
            c.setFillColor(NoteLook.text.cgColor)
            c.fillEllipse(in: CGRect(x: m.x - r, y: m.y - r, width: 2 * r, height: 2 * r))
        case .dash:
            c.setFillColor(NoteLook.text.cgColor)
            c.fill(CGRect(x: m.x - NoteLook.step * 0.16, y: m.y - 0.6, width: NoteLook.step * 0.32, height: 1.3))
        case .number:
            let font = NoteLook.font(.body, bold: false, italic: false)
            let s = NSAttributedString(string: "\(number(of: p, line.indent, storage)).", attributes: [.font: font, .foregroundColor: NoteLook.text])
            let size = s.size()
            // Up against the words, as in Apple's Notes: "9." and "10." end at the same place.
            s.draw(at: CGPoint(x: origin.x + NoteLook.step * CGFloat(line.indent + 1) - 8 - size.width, y: m.y + font.capHeight / 2 - font.ascender))
        case .quote:
            let rows = boundingRect(forGlyphRange: glyphRange(forCharacterRange: p, actualCharacterRange: nil), in: textContainers[0])
            c.setFillColor(NoteLook.ring.cgColor)
            c.fill(CGRect(x: origin.x + 1, y: origin.y + rows.minY, width: 3, height: rows.height))
        default: break
        }
    }

    /// Counts back over the lines that belong to the same list.
    private func number(of p: NSRange, _ indent: Int, _ storage: NSTextStorage) -> Int {
        let s = storage.string as NSString
        var n = 1, at = p.location
        while at > 0 {
            let before = s.paragraphRange(for: NSRange(location: at - 1, length: 0))
            at = before.location
            let line = NoteLook.line(storage.attributes(at: at, effectiveRange: nil))
            guard line.kind.isList, line.indent >= indent else { break }
            if line.indent > indent { continue }
            guard line.kind == .number else { break }
            n += 1
        }
        return n
    }
}

extension NoteRun.Mark {
    /// Its circle for a menu, which gives every plain symbol the colour of its words.
    @MainActor func dot(_ chosen: Bool) -> Image {
        let name = chosen ? "checkmark.circle.fill" : "circle.fill"
        #if os(iOS)
        return Image(uiImage: (UIImage(systemName: name) ?? UIImage()).withTintColor(NoteLook.color(self), renderingMode: .alwaysOriginal))
        #else
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(paletteColors: chosen ? [.white, NoteLook.color(self)] : [NoteLook.color(self)])) ?? NSImage()
        image.isTemplate = false
        return Image(nsImage: image)
        #endif
    }
}

extension NoteLook {
    /// Under a file or a recording. Not see-through: lifted by its menu it would turn dark.
    static var card: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemBackground)
        #else
        Color(nsColor: .quaternarySystemFill)
        #endif
    }
}
