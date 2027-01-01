import Foundation
import Observation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// What the buttons above the keyboard show: the look of the place where the cursor stands.
@MainActor @Observable
final class NoteTools {
    var kind = NoteLine.Kind.body
    var right = false
    var bold = false
    var italic = false
    var under = false
    var strike = false
    var hasChecks = false
    var hasBlocks = false
    var writing = false
    var color: NoteRun.Mark?
    var link: String?
    var selecting = false
    /// `>>` was typed: a note is to be linked.
    var wantsNoteLink = false
    /// The find panel is open: the bar makes room for it.
    var finding = false
    /// The drawing the pencil is in, and whether a table is being written in: the keyboard then belongs to them.
    var drawing: NoteBlockModel?
    /// The table that is being written in.
    var table: NoteBlockModel?
    var inTable: Bool { table != nil }
    var leaveTable = 0
}

/// Everything that happens to the text of a note apart from ordinary typing, the same on the iPhone, iPad and Mac.
@MainActor
final class NoteWriter: NSObject {
    enum Look { case bold, italic, under, strike }

    let storage = NSTextStorage()
    let layout = NoteLayout()
    let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
    let tools = NoteTools()
    weak var view: NoteTextView?
    /// The words changed: to be kept.
    var onChange: (([NoteLine]) -> Void)?
    /// What a picture, a table or a file asks of the page: to be opened, renamed.
    var onAsk: ((NoteBlockModel, NoteBlockModel.Act) -> Void)?
    /// "Add Link" was asked for from the text.
    var onLink: (() -> Void)?
    /// "Attach File" and "Add to Playground" were asked for from the text.
    var onFile: (() -> Void)?
    var onPlayground: ((String) -> Void)?
    /// A mailbox keeps letters: words, lists and pictures, nothing else.
    var plain = false
    var locked = false
    /// A table just put in: the cursor goes into its first cell.
    var fresh: NoteBlockModel?
    private(set) lazy var blocks = NoteBlockViews(self)
    private var edited: NSRange?
    private var lastPlace = 0
    /// How the two lines around a new line end are to look, once it is in.
    private var ended: (at: Int, first: NoteLine, next: NoteLine)?
    /// The line that is being typed in, as it was before.
    private var was: (at: Int, line: NoteLine)?

    override init() {
        super.init()
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
    }

    private var string: NSString { storage.string as NSString }
    /// The last line end is not for the cursor.
    var end: Int { max(0, storage.length - 1) }

    var lines: [NoteLine] { NoteLook.lines(storage) }

    func show(_ lines: [NoteLine]) {
        let at = view?.selected.location ?? 0
        storage.setAttributedString(NoteLook.text(lines))
        for b in allBlocks { b.model.writer = self }
        for p in paragraphs(NSRange(location: 0, length: storage.length)) { tidy(p) }
        fold()
        blocks.wait()
        forgetGone()
        view?.selected = NSRange(location: min(at, end), length: 0)
        moved()
    }

    // MARK: Paragraphs

    private func paragraphs(_ r: NSRange) -> [NSRange] {
        var out: [NSRange] = [], at = r.location
        repeat {
            let p = string.paragraphRange(for: NSRange(location: min(at, end), length: 0))
            out.append(p)
            at = NSMaxRange(p)
        } while at < NSMaxRange(r) && at < storage.length
        return out
    }

    private func line(at p: NSRange) -> NoteLine {
        p.location < storage.length ? NoteLook.line(storage.attributes(at: p.location, effectiveRange: nil)) : NoteLine()
    }

    /// Makes a paragraph what `line` says; the look of its words stays.
    private func dress(_ p: NSRange, as line: NoteLine, hidden: Bool? = nil) {
        guard p.length > 0 else { return }
        let hidden = hidden ?? (storage.attribute(.noteHidden, at: p.location, effectiveRange: nil) != nil)
        storage.enumerateAttributes(in: p) { a, r, _ in
            var new = NoteLook.attributes(line, NoteLook.run(a), hidden: hidden)
            if let block = a[.attachment] { new[.attachment] = block }
            storage.setAttributes(new, range: r)
        }
        NoteLook.tags(storage, in: p)
    }

    var allBlocks: [NoteBlock] {
        var out: [NoteBlock] = []
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { v, _, _ in if let b = v as? NoteBlock { out.append(b) } }
        return out
    }
    func place(of block: NoteBlockModel) -> NSRange? {
        var out: NSRange?
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { v, r, stop in
            if (v as? NoteBlock)?.model === block { out = r; stop.pointee = true }
        }
        return out
    }

    // MARK: Before and after typing

    /// False when the change has been made here in another way, or is not to be.
    func mayChange(_ r: NSRange, to text: String) -> Bool {
        guard storage.length > 0 else { return true }
        if NSMaxRange(r) > end {
            // Everything was selected: the last line end stays.
            let inside = NSRange(location: min(r.location, end), length: max(0, end - r.location))
            change { storage.replaceCharacters(in: inside, with: ""); return NSRange(location: inside.location, length: 0) }
            if !text.isEmpty { view?.insert(text) }
            return false
        }
        let p = string.paragraphRange(for: NSRange(location: r.location, length: 0)), line = line(at: p)
        if r.length > 0, touchesHidden(r) {
            // What cannot be seen is not deleted: it is shown first.
            if !(r.length > 1 && storage.attribute(.noteHidden, at: r.location, effectiveRange: nil) == nil) { unfold(r); return false }
        }
        if text == "\n", line.folded == true { unfold(p) }
        if text == "\n" && r.length == 0 {
            if p.length == 1 && (line.kind.isList || line.kind == .quote || line.indent > 0) {
                // Return on an empty point ends the list, one step at a time.
                change {
                    var l = line
                    if l.indent > 0 { l.indent -= 1 } else { l = NoteLine() }
                    dress(p, as: l)
                    return r
                }
                return false
            }
            var next = line, first = line
            next.done = false
            if line.kind.endsWithReturn { next = NoteLine() }
            if r.location == p.location && p.length > 1 && line.kind.endsWithReturn { first = NoteLine(); next = line }
            // The system puts the line end in itself: done here, the keyboard does not hear of it, and its next correction
            // goes over words it has never been told about.
            ended = (r.location, first, next)
            edited = NSRange(location: r.location, length: 1)
            view?.typingLook = NoteLook.attributes(first)
            return true
        }
        // Backspace before the first letter of a point: first it stops being one.
        if text.isEmpty, r.length == 1, let at = view?.selected, at.length == 0, at.location == r.location + 1,
           string.character(at: r.location) == 10 {
            let here = string.paragraphRange(for: at), mine = self.line(at: here)
            if mine.kind.isList || mine.kind == .quote || mine.indent > 0 {
                change { dress(here, as: NoteLine()); return at }
                return false
            }
        }
        // Words beside a picture go into a line of their own.
        if line.kind.isBlock, !text.isEmpty, r.length == 0 {
            change {
                let after = r.location > p.location
                let at = after ? NSMaxRange(p) - 1 : p.location
                storage.insert(NSAttributedString(string: after ? "\n" : "\n", attributes: NoteLook.attributes(NoteLine())), at: at)
                let new = after ? at + 1 : at
                dress(string.paragraphRange(for: NSRange(location: new, length: 0)), as: NoteLine())
                if after { dress(string.paragraphRange(for: NSRange(location: at, length: 0)), as: line) }
                return NSRange(location: new, length: 0)
            }
            view?.insert(text)
            return false
        }
        if text == "=", r.length == 0, let sum = NoteMath.result(of: string.substring(with: NSRange(location: p.location, length: r.location - p.location))) {
            // "12 * 4 =" is answered.
            change {
                let run = NoteLook.run(storage.attributes(at: max(p.location, r.location - 1), effectiveRange: nil))
                let words = NSMutableAttributedString(string: "=", attributes: NoteLook.attributes(line, run))
                var answer = run
                answer.color = .orange
                words.append(NSAttributedString(string: (r.location > p.location && string.character(at: r.location - 1) == 32 ? " " : "\u{2009}") + sum, attributes: NoteLook.attributes(line, answer)))
                storage.insert(words, at: r.location)
                return NSRange(location: r.location + words.length, length: 0)
            }
            return false
        }
        if text == ">", r.length == 0, r.location > p.location, string.character(at: r.location - 1) == 62, !plain { tools.wantsNoteLink = true }
        edited = NSRange(location: r.location, length: (text as NSString).length)
        was = r.location == p.location && NSMaxRange(r) >= NSMaxRange(p) ? nil : (p.location, line)
        return true
    }

    /// After typing, pasting, dictation, or the system's own undo.
    func changed() {
        guard view?.composing != true else { return }
        let r = edited.map { NSRange(location: min($0.location, end), length: min($0.length, end - min($0.location, end))) } ?? view?.selected ?? NSRange()
        edited = nil
        if storage.length == 0 || string.character(at: storage.length - 1) != 10 {
            let l = storage.length == 0 ? NoteLine(.title) : line(at: string.paragraphRange(for: NSRange(location: storage.length - 1, length: 0)))
            storage.append(NSAttributedString(string: "\n", attributes: NoteLook.attributes(l)))
        }
        if let e = ended, e.at < end {
            dress(string.paragraphRange(for: NSRange(location: e.at, length: 0)), as: e.first)
            dress(string.paragraphRange(for: NSRange(location: e.at + 1, length: 0)), as: e.next)
        } else if let w = was, w.at < storage.length, !w.line.kind.isBlock {
            // A correction of the only word in a line takes the line's look away with it.
            let p = string.paragraphRange(for: NSRange(location: w.at, length: 0))
            if line(at: p) != w.line { dress(p, as: w.line) }
        }
        ended = nil
        was = nil
        for p in paragraphs(r) { tidy(p) }
        fold()
        blocks.wait()
        forgetGone()
        moved()
        onChange?(lines)
    }

    // MARK: Folding

    private func touchesHidden(_ r: NSRange) -> Bool {
        var hit = false
        storage.enumerateAttribute(.noteHidden, in: r) { v, _, stop in if v != nil { hit = true; stop.pointee = true } }
        return hit
    }

    /// Lines under a folded heading are hidden, all others shown.
    private func fold() {
        guard storage.length > 0 else { return }
        var over: Int?
        for p in paragraphs(NSRange(location: 0, length: storage.length)) {
            let l = line(at: p)
            if let rank = l.kind.rank, let o = over, rank <= o { over = nil }
            let hide = over != nil, hidden = storage.attribute(.noteHidden, at: p.location, effectiveRange: nil) != nil
            if hide != hidden { dress(p, as: l, hidden: hide) }
            if over == nil, l.folded == true, let rank = l.kind.rank { over = rank }
        }
        for b in allBlocks { if let r = place(of: b.model) { b.model.hidden = storage.attribute(.noteHidden, at: r.location, effectiveRange: nil) != nil } }
    }

    func flip(heading p: NSRange) {
        var l = line(at: p)
        l.folded = l.folded == true ? nil : true
        storage.beginEditing()
        dress(p, as: l)
        fold()
        storage.endEditing()
        blocks.wait()
        if let at = view?.selected.location, at < storage.length, storage.attribute(.noteHidden, at: at, effectiveRange: nil) != nil { view?.selected = NSRange(location: NSMaxRange(p) - 1, length: 0) }
        view?.redraw(scroll: false)
        onChange?(lines)
    }

    /// Opens whatever hides this place.
    func unfold(_ r: NSRange) {
        for p in paragraphs(NSRange(location: 0, length: min(NSMaxRange(r), storage.length))) {
            var l = line(at: p)
            if l.folded == true { l.folded = nil; dress(p, as: l) }
        }
        fold()
        blocks.wait()
        view?.redraw(scroll: false)
        onChange?(lines)
    }

    /// One kind for the whole paragraph, and the addresses in it made links.
    private func tidy(_ p: NSRange) {
        let line = line(at: p)
        var mixed = false
        storage.enumerateAttributes(in: p) { a, _, stop in
            if a[.noteKind] == nil || a[.paragraphStyle] == nil || NoteLook.line(a) != line { mixed = true; stop.pointee = true }
        }
        // The tags are found anew: one may just have been begun, or taken apart.
        var had: [NSRange] = []
        storage.enumerateAttribute(.noteTag, in: p) { v, r, _ in if v != nil { had.append(NSRange(location: r.location - p.location, length: r.length)) } }
        if mixed || had != NoteTags.ranges(in: string.substring(with: p)) { dress(p, as: line) }
        guard p.length > 5, let finder = Self.links else { return }
        let words = string.substring(with: p)
        guard words.contains(".") else { return }
        for hit in finder.matches(in: words, range: NSRange(location: 0, length: (words as NSString).length)) {
            guard let url = hit.url?.absoluteString else { continue }
            let r = NSRange(location: p.location + hit.range.location, length: hit.range.length)
            // Not while it is still being typed.
            guard let at = view?.selected.location, at > NSMaxRange(r) || at < r.location,
                  storage.attribute(.noteLink, at: r.location, effectiveRange: nil) as? String != url else { continue }
            var run = NoteLook.run(storage.attributes(at: r.location, effectiveRange: nil))
            run.link = url
            storage.setAttributes(NoteLook.attributes(line, run), range: r)
        }
    }

    private static let links = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// The cursor is somewhere else: what is typed there looks like what is there.
    func moved() {
        guard let view, storage.length > 0, !view.composing else { return }
        let r = view.selected
        if NSMaxRange(r) > end {
            view.selected = NSRange(location: min(r.location, end), length: max(0, end - r.location))
            return
        }
        if r.length == 0, storage.attribute(.noteHidden, at: r.location, effectiveRange: nil) != nil {
            // The cursor steps over what is folded away.
            var at = r.location
            if at >= lastPlace {
                while at < end, storage.attribute(.noteHidden, at: at, effectiveRange: nil) != nil { at += 1 }
                if storage.attribute(.noteHidden, at: at, effectiveRange: nil) != nil { at = lastPlace }
            } else {
                while at > 0, storage.attribute(.noteHidden, at: at, effectiveRange: nil) != nil { at -= 1 }
            }
            if at != r.location { view.selected = NSRange(location: at, length: 0); return }
        }
        lastPlace = r.location
        let p = string.paragraphRange(for: NSRange(location: r.location, length: 0)), line = line(at: p)
        let shows = view.hasCursor ? p.location : nil
        if layout.cursorLine != shows { layout.cursorLine = shows; view.redraw(scroll: false) }
        var run = NoteRun()
        if r.length > 0 || r.location == p.location { run = NoteLook.run(storage.attributes(at: r.location, effectiveRange: nil)) }
        else { run = NoteLook.run(storage.attributes(at: r.location - 1, effectiveRange: nil)) }
        let link = run.link
        // What follows a link does not belong to it.
        if run.link != nil && r.length == 0 { run.link = nil }
        view.typingLook = NoteLook.attributes(line.kind.isBlock ? NoteLine() : line, run)
        tell(line, run)
        if tools.link != link { tools.link = link }
        if tools.selecting != (r.length > 0) { tools.selecting = r.length > 0 }
    }

    private func tell(_ line: NoteLine, _ run: NoteRun) {
        func set<V: Equatable>(_ key: ReferenceWritableKeyPath<NoteTools, V>, _ v: V) { if tools[keyPath: key] != v { tools[keyPath: key] = v } }
        set(\.kind, line.kind)
        set(\.right, line.right == true)
        set(\.bold, run.bold == true)
        set(\.italic, run.italic == true)
        set(\.under, run.under == true)
        set(\.strike, run.strike == true)
        set(\.color, run.color)
        set(\.hasBlocks, allBlocks.contains { [.picture, .file].contains($0.model.line.kind) })
        var checks = false
        storage.enumerateAttribute(.noteKind, in: NSRange(location: 0, length: storage.length)) { v, _, stop in
            if v as? String == NoteLine.Kind.check.rawValue { checks = true; stop.pointee = true }
        }
        set(\.hasChecks, checks)
    }

    // MARK: The buttons

    func set(_ kind: NoteLine.Kind) {
        guard let r = view?.selected else { return }
        let all = paragraphs(r).filter { !line(at: $0).kind.isBlock }
        guard !all.isEmpty else { return }
        // The same button again takes a list away.
        let off = kind != .body && all.allSatisfy { line(at: $0).kind == kind }
        change {
            for p in all {
                var l = line(at: p)
                l.kind = off ? .body : kind
                l.done = false
                l.folded = nil
                if l.kind.isList { l.right = nil } else { l.indent = 0 }
                dress(p, as: l)
            }
            return r
        }
    }

    /// The chosen paragraphs at the left edge or at the right one. Lists stay where their marks are.
    func align(right: Bool) {
        guard let r = view?.selected else { return }
        change {
            for p in paragraphs(r) {
                var l = line(at: p)
                guard !l.kind.isBlock, !l.kind.isList else { continue }
                l.right = right ? true : nil
                dress(p, as: l)
            }
            return r
        }
    }

    func indent(by step: Int) {
        guard let r = view?.selected else { return }
        change {
            for p in paragraphs(r) {
                var l = line(at: p)
                guard !l.kind.isBlock else { continue }
                l.indent = min(max(l.indent + step, 0), 6)
                dress(p, as: l)
            }
            return r
        }
    }

    /// The chosen lines change places with the one before or after them; what is folded away under a heading goes along.
    func moveLines(up: Bool) {
        guard let r = view?.selected else { return }
        func hidden(_ p: NSRange) -> Bool { p.length > 0 && storage.attribute(.noteHidden, at: p.location, effectiveRange: nil) != nil }
        func next(_ at: Int) -> NSRange? { at < storage.length ? string.paragraphRange(for: NSRange(location: at, length: 0)) : nil }
        func withHidden(_ p: NSRange) -> NSRange {
            var p = p
            while let n = next(NSMaxRange(p)), hidden(n) { p.length += n.length }
            return p
        }
        let all = paragraphs(r)
        guard let first = all.first, let last = all.last else { return }
        let block = withHidden(NSRange(location: first.location, length: NSMaxRange(last) - first.location))
        var other: NSRange
        if up {
            guard block.location > 0 else { return }
            other = string.paragraphRange(for: NSRange(location: block.location - 1, length: 0))
            while other.location > 0, hidden(other) {
                let before = string.paragraphRange(for: NSRange(location: other.location - 1, length: 0))
                other = NSRange(location: before.location, length: NSMaxRange(other) - before.location)
            }
        } else {
            guard let n = next(NSMaxRange(block)) else { return }
            other = withHidden(n)
        }
        change {
            let a = storage.attributedSubstring(from: block), b = storage.attributedSubstring(from: other)
            let both = NSMutableAttributedString(attributedString: up ? a : b)
            both.append(up ? b : a)
            storage.replaceCharacters(in: NSUnionRange(block, other), with: both)
            return NSRange(location: r.location + (up ? -other.length : other.length), length: r.length)
        }
    }

    /// Marks the words with a colour; the same one again takes it away.
    func mark(_ color: NoteRun.Mark?) {
        guard let view else { return }
        let r = view.selected, new = tools.color == color ? nil : color
        if r.length == 0 {
            var run = NoteLook.run(view.typingLook)
            run.color = new
            let l = NoteLook.line(view.typingLook)
            view.typingLook = NoteLook.attributes(l, run)
            tell(l, run)
            return
        }
        rewrite(r) { $0.color = new }
    }

    private func rewrite(_ r: NSRange, _ edit: @escaping (inout NoteRun) -> Void) {
        change {
            storage.enumerateAttributes(in: r) { a, part, _ in
                guard a[.attachment] == nil else { return }
                var run = NoteLook.run(a)
                edit(&run)
                storage.setAttributes(NoteLook.attributes(NoteLook.line(a), run, hidden: a[.noteHidden] != nil), range: part)
            }
            for p in paragraphs(r) { NoteLook.tags(storage, in: p) }
            return r
        }
    }

    /// A link on the chosen words, or put in with a name of its own.
    func link(_ to: String, name: String) {
        guard let view else { return }
        var r = view.selected
        // `>>` was only the way here.
        if r.length == 0, r.location >= 2, string.substring(with: NSRange(location: r.location - 2, length: 2)) == ">>" { r = NSRange(location: r.location - 2, length: 2) }
        change {
            let p = string.paragraphRange(for: NSRange(location: r.location, length: 0))
            var l = line(at: p), run = NoteRun()
            if l.kind.isBlock { l = NoteLine() }
            run.link = to
            let words = name.isEmpty ? r.length > 0 ? string.substring(with: r) : to : name
            storage.replaceCharacters(in: r, with: NSAttributedString(string: words, attributes: NoteLook.attributes(l, run)))
            var end = r.location + (words as NSString).length
            // Not grown onto the word before it.
            if r.length == 0, r.location > p.location, !string.substring(with: NSRange(location: r.location - 1, length: 1)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                storage.insert(NSAttributedString(string: " ", attributes: NoteLook.attributes(l, NoteRun())), at: r.location)
                end += 1
            }
            return NSRange(location: end, length: 0)
        }
    }

    /// The whole link around the cursor.
    var linkRange: NSRange? {
        guard let at = view?.selected.location, storage.length > 0 else { return nil }
        var r = NSRange()
        for i in [at, at - 1] where i >= 0 && i < storage.length {
            if storage.attribute(.noteLink, at: i, longestEffectiveRange: &r, in: NSRange(location: 0, length: storage.length)) != nil { return r }
        }
        return nil
    }
    func removeLink() { if let r = linkRange { rewrite(r) { $0.link = nil } } }

    func toggle(_ look: Look) {
        guard let view else { return }
        let r = view.selected
        func flip(_ run: inout NoteRun, _ on: Bool) {
            let v: Bool? = on ? true : nil
            switch look {
            case .bold: run.bold = v
            case .italic: run.italic = v
            case .under: run.under = v
            case .strike: run.strike = v
            }
        }
        func has(_ run: NoteRun) -> Bool {
            switch look {
            case .bold: run.bold == true
            case .italic: run.italic == true
            case .under: run.under == true
            case .strike: run.strike == true
            }
        }
        if r.length == 0 {
            // For what is typed next.
            var run = NoteLook.run(view.typingLook)
            flip(&run, !has(run))
            let l = NoteLook.line(view.typingLook)
            view.typingLook = NoteLook.attributes(l, run)
            tell(l, run)
            return
        }
        var all = true
        storage.enumerateAttributes(in: r) { a, _, _ in if !has(NoteLook.run(a)) { all = false } }
        change {
            storage.enumerateAttributes(in: r) { a, part, _ in
                var run = NoteLook.run(a)
                flip(&run, !all)
                var new = NoteLook.attributes(NoteLook.line(a), run, hidden: a[.noteHidden] != nil)
                if let block = a[.attachment] { new[.attachment] = block }
                storage.setAttributes(new, range: part)
            }
            for p in paragraphs(r) { NoteLook.tags(storage, in: p) }
            return r
        }
    }

    func check(_ p: NSRange) {
        change {
            var l = line(at: p)
            l.done.toggle()
            dress(p, as: l)
            if UserDefaults.standard.string(forKey: "notesSortChecked") == "auto" { sink(at: p) }
            return view?.selected ?? NSRange()
        }
    }

    /// In every list what is ticked goes below what is not.
    func sinkChecked() {
        change {
            var at = 0
            while at < storage.length {
                let p = string.paragraphRange(for: NSRange(location: at, length: 0))
                at = max(NSMaxRange(p), line(at: p).kind == .check ? sink(at: p) : 0)
            }
            return view?.selected ?? NSRange()
        }
    }

    /// Says where the list around this line ends. A point takes along what is indented under it.
    @discardableResult
    private func sink(at p: NSRange) -> Int {
        var start = p.location, stop = NSMaxRange(p)
        while start > 0 {
            let b = string.paragraphRange(for: NSRange(location: start - 1, length: 0))
            if line(at: b).kind != .check { break }
            start = b.location
        }
        while stop < storage.length {
            let n = string.paragraphRange(for: NSRange(location: stop, length: 0))
            if line(at: n).kind != .check { break }
            stop = NSMaxRange(n)
        }
        let all = paragraphs(NSRange(location: start, length: stop - start)), least = all.map { line(at: $0).indent }.min() ?? 0
        var items: [(done: Bool, range: NSRange)] = []
        for q in all {
            let l = line(at: q)
            if l.indent == least || items.isEmpty { items.append((l.done, q)) } else { items[items.count - 1].range.length += q.length }
        }
        let sorted = items.filter { !$0.done } + items.filter(\.done)
        guard sorted.map(\.range) != items.map(\.range) else { return stop }
        let new = NSMutableAttributedString()
        for i in sorted { new.append(storage.attributedSubstring(from: i.range)) }
        storage.replaceCharacters(in: NSRange(location: start, length: stop - start), with: new)
        return stop
    }

    /// The point under the cursor, for the keyboard.
    func checkHere() {
        guard let r = view?.selected else { return }
        let p = string.paragraphRange(for: NSRange(location: r.location, length: 0))
        if line(at: p).kind == .check { check(p) }
    }

    func checkAll(_ done: Bool) {
        change {
            for p in paragraphs(NSRange(location: 0, length: storage.length)) {
                var l = line(at: p)
                guard l.kind == .check, l.done != done else { continue }
                l.done = done
                dress(p, as: l)
            }
            return view?.selected ?? NSRange()
        }
    }

    func removeChecked() {
        change {
            for p in paragraphs(NSRange(location: 0, length: storage.length)).reversed() {
                let l = line(at: p)
                if l.kind == .check && l.done { storage.deleteCharacters(in: p) }
            }
            if storage.length == 0 { storage.append(NoteLook.text([NoteLine()])) }
            return NSRange(location: min(view?.selected.location ?? 0, end), length: 0)
        }
    }

    func insert(table rows: Int, _ columns: Int) {
        var l = NoteLine(.table)
        l.cells = Array(repeating: Array(repeating: "", count: columns), count: rows)
        insert([l])
        fresh = allBlocks.last { $0.model.line == l }?.model
    }

    /// Lines put in where the cursor is: a picture, a pasted text.
    func insert(_ lines: [NoteLine]) {
        guard !lines.isEmpty else { return }
        goUnderTable()
        let r = view?.selected ?? NSRange(location: end, length: 0)
        change {
            let p = string.paragraphRange(for: NSRange(location: r.location, length: 0))
            let empty = p.length == 1, text = NoteLook.text(lines + (empty && NSMaxRange(p) < storage.length ? [] : [NoteLine()]))
            let at = empty ? p.location : NSMaxRange(p)
            storage.replaceCharacters(in: empty ? p : NSRange(location: at, length: 0), with: text)
            for b in allBlocks { b.model.writer = self }
            return NSRange(location: min(at + text.length - (empty && at + text.length < storage.length ? 0 : 1), end), length: 0)
        }
    }

    /// Lines put in at the cursor, in the place of what is chosen. Words go on in the line the cursor is in, and what
    /// stood after the cursor goes on after the last.
    func paste(_ new: [NoteLine], whole: Bool) {
        guard !new.isEmpty, storage.length > 0 else { return }
        goUnderTable()
        var r = view?.selected ?? NSRange(location: end, length: 0)
        r = NSRange(location: min(r.location, end), length: max(0, min(r.length, end - min(r.location, end))))
        if r.length > 0, touchesHidden(r) { unfold(r) }
        change {
            let first = string.paragraphRange(for: NSRange(location: r.location, length: 0)), last = string.paragraphRange(for: NSRange(location: NSMaxRange(r), length: 0))
            let span = NSUnionRange(first, last), here = line(at: first)
            func part(_ from: Int, _ to: Int) -> NoteLine? { to > from ? NoteLook.lines(storage.attributedSubstring(from: NSRange(location: from, length: to - from))).first : nil }
            let before = part(first.location, r.location), after = part(NSMaxRange(r), NSMaxRange(last) - 1)
            var out = new
            if var b = before {
                // A list keeps its first number or mark: it begins under the words.
                if b.kind.isBlock || out[0].kind.isBlock || out[0].kind.isList && (whole || new.count > 1) { out.insert(b, at: 0) } else { b.runs += out[0].runs; out[0] = b }
            } else if out[0].kind == .body, !here.kind.isBlock {
                // Words in an empty point or title become its words.
                var l = here
                l.runs = out[0].runs
                out[0] = l
            }
            let words = NoteLook.text(out).length
            var at = span.location + words - 1
            if let a = after {
                if whole || a.kind.isBlock || out[out.count - 1].kind.isBlock { out.append(a) } else { out[out.count - 1].runs += a.runs }
            } else if out[out.count - 1].kind.isBlock {
                if NSMaxRange(span) == storage.length { out.append(NoteLine()) }
                at += 1
            }
            storage.replaceCharacters(in: span, with: NoteLook.text(out))
            for b in allBlocks { b.model.writer = self }
            return NSRange(location: at, length: 0)
        }
    }

    // MARK: Pictures, tables, files

    /// A block was changed from within: a cell written, a name given.
    func changed(_ block: NoteBlockModel) { onChange?(lines) }

    /// The table being written in, or the drawing under the pencil, may be gone: deleted, undone, or written anew on
    /// another device. Its view tells nobody, and the bar would wait for it for ever.
    func forgetGone() {
        if let t = tools.table, place(of: t) == nil { tools.table = nil }
        if let d = tools.drawing, place(of: d) == nil { tools.drawing = nil }
    }

    /// The words are written in again, so no cell is.
    func leaveCells() {
        guard tools.table != nil else { return }
        tools.table = nil
        tools.leaveTable += 1
    }

    /// From a cell to the line under its table: what the bar puts in goes there.
    func goUnderTable() {
        guard let t = tools.table, let r = place(of: t) else { return }
        let next = NSMaxRange(string.paragraphRange(for: r))
        if next >= storage.length {
            change { storage.append(NoteLook.text([NoteLine()])); return NSRange(location: end, length: 0) }
        } else { view?.selected = NSRange(location: next, length: 0) }
        leaveCells()
    }

    func remove(_ block: NoteBlockModel) {
        guard let r = place(of: block) else { return }
        change { storage.deleteCharacters(in: string.paragraphRange(for: r)); if storage.length == 0 { storage.append(NoteLook.text([NoteLine()])) }; return NSRange(location: min(r.location, end), length: 0) }
    }

    func replace(_ block: NoteBlockModel, with lines: [NoteLine]) {
        guard let r = place(of: block) else { return }
        change {
            let p = string.paragraphRange(for: r), new = NoteLook.text(lines)
            storage.replaceCharacters(in: p, with: new)
            return NSRange(location: min(p.location + new.length - 1, end), length: 0)
        }
    }

    func setSize(_ size: String?) {
        for b in allBlocks where [.picture, .file].contains(b.model.line.kind) { b.model.line.size = size }
        blocks.wait()
        onChange?(lines)
    }

    // MARK: Undo

    /// A change of our own, undone in one step.
    private func change(_ body: () -> NSRange) {
        let before = NSAttributedString(attributedString: storage), at = view?.selected ?? NSRange()
        view?.told {
            storage.beginEditing()
            let next = body()
            storage.endEditing()
            settle(next)
        }
        keep(before, at)
    }

    private func settle(_ r: NSRange) {
        forgetGone()
        fold()
        blocks.wait()
        view?.selected = NSRange(location: min(r.location, end), length: min(r.length, max(0, end - r.location)))
        view?.redraw(scroll: true)
        moved()
        onChange?(lines)
    }

    private func keep(_ before: NSAttributedString, _ at: NSRange) {
        view?.undoManager?.registerUndo(withTarget: self) { me in
            MainActor.assumeIsolated {
                let now = NSAttributedString(attributedString: me.storage), here = me.view?.selected ?? NSRange()
                me.view?.told {
                    me.storage.setAttributedString(before)
                    me.settle(at)
                }
                me.keep(now, here)
            }
        }
    }
}
