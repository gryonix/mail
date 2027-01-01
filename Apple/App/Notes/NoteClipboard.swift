import Foundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// What is copied out of a note and pasted into one, with its lists, headings and looks. Other apps get it as HTML and as
/// plain text with the numbers and marks written out; from them HTML, a web archive and RTF are read.
@MainActor
enum NoteClipboard {
    struct Clip: Codable {
        var lines: [NoteLine]
        /// Whole lines, not some words out of one: what stands after the cursor goes on in a line of its own.
        var whole: Bool
    }

    private static let own = "com.skaymer.gryonixmail.note-lines", html = "public.html", archive = "com.apple.webarchive"
    private static let rtf = "public.rtf", rtfd = "com.apple.flat-rtfd", text = "public.utf8-plain-text"

    // MARK: Copying

    static func put(_ clip: Clip) {
        guard !clip.lines.isEmpty else { return }
        let page = NoteHTML.write(clip.lines, picture: { NoteFileAccess.data($0) }), words = plain(clip.lines)
        var out: [String: Data] = [html: Data(page.utf8), text: Data(words.utf8)]
        if let lines = NoteFiles.encode(clip) { out[own] = lines }
        #if os(iOS)
        UIPasteboard.general.items = [out]
        #else
        let board = NSPasteboard.general
        board.clearContents()
        for type in [own, html, text] { if let data = out[type] { board.setData(data, forType: .init(type)) } }
        #endif
    }

    static func plain(_ lines: [NoteLine]) -> String {
        var numbers: [Int: Int] = [:]
        return lines.map { l in
            numbers = numbers.filter { l.kind.isList && ($0.key < l.indent || $0.key == l.indent && l.kind == .number) }
            guard l.kind == .number else { return l.kind.isList || l.kind.isBlock ? l.marked : l.runs.map(\.text).joined() }
            numbers[l.indent, default: 0] += 1
            return String(repeating: "    ", count: l.indent) + "\(numbers[l.indent]!). " + l.text
        }.joined(separator: "\n")
    }

    // MARK: Pasting

    private static func data(_ type: String) -> Data? {
        #if os(iOS)
        UIPasteboard.general.data(forPasteboardType: type)
        #else
        NSPasteboard.general.data(forType: .init(type))
        #endif
    }

    /// Nil when there is nothing but plain words: those the system pastes itself. `pictures` are the bytes the lines of
    /// pictures from elsewhere name by their number.
    static func take() -> (clip: Clip, pictures: [Data])? {
        if let clip = data(own).flatMap({ NoteFiles.decode(Clip.self, $0) }), !clip.lines.isEmpty { return (clip, []) }
        var pictures: [Data] = []
        func rich(_ lines: [NoteLine]) -> (Clip, [Data])? {
            guard lines.contains(where: { $0.kind != .body || $0.right == true || $0.runs.contains { !$0.sameLook(as: NoteRun()) } }) else { return nil }
            return (Clip(lines: lines, whole: lines.count > 1 || lines[0].kind != .body), pictures)
        }
        func read(_ page: Data) -> (Clip, [Data])? {
            guard let s = String(data: page, encoding: .utf8) ?? String(data: page, encoding: .utf16) else { return nil }
            pictures = []
            return rich(NoteHTML.read(s, titled: false) { data, _ in pictures.append(data); return "\(pictures.count - 1)" })
        }
        if let page = data(html), let found = read(page) { return found }
        if let whole = data(archive), let parts = try? PropertyListSerialization.propertyList(from: whole, format: nil) as? [String: Any],
           let page = (parts["WebMainResource"] as? [String: Any])?["WebResourceData"] as? Data, let found = read(page) { return found }
        pictures = []
        for (type, kind) in [(rtf, NSAttributedString.DocumentType.rtf), (rtfd, .rtfd)] {
            guard let data = data(type), let s = try? NSAttributedString(data: data, options: [.documentType: kind], documentAttributes: nil) else { continue }
            if let found = rich(lines(s)) { return found }
        }
        return nil
    }

    /// The lines of a text from Pages, TextEdit or Word. Its lists have their marks written into the words.
    static func lines(_ s: NSAttributedString) -> [NoteLine] {
        let all = s.string as NSString
        var out: [NoteLine] = [], at = 0
        while at < all.length {
            var p = all.paragraphRange(for: NSRange(location: at, length: 0))
            at = NSMaxRange(p)
            let style = s.attribute(.paragraphStyle, at: p.location, effectiveRange: nil) as? NSParagraphStyle
            while p.length > 0, let c = Unicode.Scalar(all.character(at: NSMaxRange(p) - 1)), CharacterSet.newlines.contains(c) { p.length -= 1 }
            var line = NoteLine()
            if let lists = style?.textLists, let list = lists.last {
                switch list.markerFormat {
                case .hyphen: line.kind = .dash
                case .box, .check: line.kind = .check
                default: line.kind = list.isOrdered ? .number : .bullet
                }
                line.indent = min(lists.count - 1, 6)
                let mark = all.range(of: "^\\t[^\\t]*\\t", options: .regularExpression, range: p)
                if mark.location != NSNotFound { p = NSRange(location: NSMaxRange(mark), length: NSMaxRange(p) - NSMaxRange(mark)) }
            } else if style?.alignment == .right { line.right = true }
            s.enumerateAttributes(in: p) { a, r, _ in
                guard a[.attachment] == nil else { return }
                var run = NoteRun(text: all.substring(with: r))
                #if os(iOS)
                let traits = (a[.font] as? UIFont)?.fontDescriptor.symbolicTraits ?? []
                if traits.contains(.traitBold) { run.bold = true }
                if traits.contains(.traitItalic) { run.italic = true }
                #else
                let traits = (a[.font] as? NSFont)?.fontDescriptor.symbolicTraits ?? []
                if traits.contains(.bold) { run.bold = true }
                if traits.contains(.italic) { run.italic = true }
                #endif
                run.link = (a[.link] as? URL)?.absoluteString ?? a[.link] as? String
                if run.link == nil, (a[.underlineStyle] as? Int ?? 0) != 0 { run.under = true }
                if (a[.strikethroughStyle] as? Int ?? 0) != 0 { run.strike = true }
                line.runs.append(run)
            }
            out.append(line)
        }
        while let l = out.last, l.text.isEmpty, !l.kind.isList { out.removeLast() }
        return out
    }
}

extension NoteWriter {
    /// False when nothing is chosen.
    @discardableResult
    func copyChosen() -> Bool {
        guard let r = view?.selected, r.length > 0 else { return false }
        let s = storage.string as NSString, p = s.paragraphRange(for: NSRange(location: r.location, length: 0))
        var lines = chosenLines.map(\.unfolded)
        let ends = s.character(at: NSMaxRange(r) - 1) == 10
        // Some words out of one line are words, not a point of its list.
        if lines.count == 1, !lines[0].kind.isBlock, r.location > p.location || NSMaxRange(r) < NSMaxRange(p) - 1 {
            var l = NoteLine()
            l.runs = lines[0].runs
            lines = [l]
        }
        NoteClipboard.put(.init(lines: lines, whole: ends))
        return true
    }

    func cutChosen() -> Bool {
        guard copyChosen() else { return false }
        view?.insert("")
        return true
    }

    /// False when the words are plain, for the system to paste.
    func pasteRich() -> Bool {
        guard let (clip, pictures) = NoteClipboard.take() else { return false }
        let lines = plain ? clip.lines.flatMap(Self.simple) : clip.lines
        guard !lines.isEmpty else { return false }
        guard lines.contains(where: { $0.file != nil }) else { paste(lines, whole: clip.whole); return true }
        let locked = locked
        Task {
            // A file belongs to one note: what is pasted gets a copy.
            var out: [NoteLine] = []
            for var l in lines {
                guard let file = l.file else { out.append(l); continue }
                if let n = Int(file) {
                    guard pictures.indices.contains(n), let made = await NotePictures.add(pictures[n], locked: locked) else { continue }
                    (l.file, l.width, l.height) = (made.file, made.width, made.height)
                } else {
                    guard let data = NoteFileAccess.data(file),
                          let made = await NotePictures.add(file: data, name: l.name ?? "", ext: NoteFileAccess.plainExtension(file), kind: l.kind, locked: locked) else { continue }
                    l.file = made.file
                }
                out.append(l)
            }
            if !out.isEmpty { paste(out, whole: clip.whole) }
        }
        return true
    }

    /// What a mailbox can keep of a line.
    private static func simple(_ line: NoteLine) -> [NoteLine] {
        switch line.kind {
        case .table: return (line.cells ?? []).map { NoteLine(.body, $0.joined(separator: "\t")) }
        case .divider, .drawing, .file, .audio: return []
        case .picture, .body, .bullet, .dash, .number, .check: return [line]
        default:
            var l = NoteLine()
            l.runs = line.runs
            return [l]
        }
    }
}
