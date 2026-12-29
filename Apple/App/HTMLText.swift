import Foundation

/// A letter's HTML cut into markup and the pieces of text between the tags, so
/// that only the text goes to a translator and the page — its layout, pictures,
/// links, colours — comes back exactly as it was, in the other language.
///
/// Nothing but visible text is handed over: not tags, not attributes, not
/// `<style>`, `<script>`, `<head>` or comments.
enum HTMLText {
    enum Part {
        case markup(String)
        /// Whitespace around a text node is kept as it was; the words go to the
        /// translator by their index in `texts`.
        case text(lead: String, index: Int, trail: String)
    }

    struct Split {
        var parts: [Part]
        /// The words of each text node, entities decoded, inner whitespace flattened.
        var texts: [String]
        /// Every text node with anything in it, figures and full stops too, as the page has them.
        var nodes: [Node] = []
    }

    struct Node {
        enum Break { case none, line, block }
        var text: String
        /// A space between it and the node before it.
        var spaced: Bool
        /// What stands between it and the node before it.
        var after: Break
        /// The link it is in, by number.
        var link: Int?
        /// It has a space of its own at the end: that is where the one before the next word goes.
        var trails = false
    }

    /// Several text nodes that make one sentence: "Ihre <b>Sendung</b> kommt am <a>Freitag</a>". Translated
    /// one by one they get the wrong endings and lose the sense, so they go to the translator together.
    struct Phrase {
        var nodes: [Node]
        /// How the page finds each node: its words between those of its neighbours. The same word may stand
        /// in several sentences, and not have the same ending in all of them.
        var keys: [String]
        var count: Int { nodes.reduce(0) { $0 + $1.text.count } }
    }

    static let keyMark = "\u{241F}"

    static func hasWords(_ s: String) -> Bool { s.unicodeScalars.lazy.filter { CharacterSet.letters.contains($0) }.prefix(2).count == 2 }

    /// What to translate, from the top of the page down: single texts and whole sentences.
    enum Unit { case text(String), phrase(Phrase) }

    static func units(_ nodes: [Node]) -> [Unit] {
        var out: [Unit] = []
        var i = 0
        while i < nodes.count {
            var j = i + 1, size = nodes[i].text.count
            while j < nodes.count, j - i < 60, size + nodes[j].text.count < 1600, belongs(nodes[j], to: nodes[j - 1]) {
                size += nodes[j].text.count
                j += 1
            }
            let group = nodes[i..<j]
            if group.count > 1, group.contains(where: { hasWords($0.text) }) {
                let keys = group.indices.map { k in
                    [k > 0 ? nodes[k - 1].text : "", nodes[k].text, k + 1 < nodes.count ? nodes[k + 1].text : ""].joined(separator: keyMark)
                }
                out.append(.phrase(Phrase(nodes: Array(group), keys: keys)))
            } else {
                out += group.filter { hasWords($0.text) }.map { .text($0.text) }
            }
            i = j
        }
        return out
    }

    private static func belongs(_ node: Node, to before: Node) -> Bool {
        func isDivider(_ s: String) -> Bool { s.count <= 3 && !s.isEmpty && s.allSatisfy { "|·•–—/-*›»".contains($0) } }
        guard node.after != .block, !isDivider(node.text), !isDivider(before.text) else { return false }
        // Two links side by side are a menu or two buttons.
        if let a = node.link, let b = before.link, a != b { return false }
        guard node.after == .line else { return true }
        // A line broken by hand in the middle of a sentence.
        guard let end = before.text.last, !".!?:;,)…\"“”»".contains(end) || end == "," && before.text.count >= 45 else { return false }
        return node.text.first?.isLowercase == true || before.text.count >= 55
    }

    static func split(_ html: String) -> Split {
        let b = Array(html.utf8)
        let n = b.count
        var parts: [Part] = []
        var texts: [String] = []
        var markup = [UInt8]()   // markup gathered between text nodes
        var i = 0
        var textStart = 0
        var nodes: [Node] = []
        var after = Node.Break.block
        var spaced = false
        var link: Int?, links = 0

        func flushMarkup() {
            if !markup.isEmpty { parts.append(.markup(String(decoding: markup, as: UTF8.self))); markup.removeAll(keepingCapacity: true) }
        }
        func isLetter(_ c: UInt8) -> Bool { (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) }
        func lower(_ c: UInt8) -> UInt8 { (c >= 0x41 && c <= 0x5A) ? c + 32 : c }
        func find(_ needle: String, from: Int) -> Int? {
            let nb = Array(needle.utf8)
            guard !nb.isEmpty, n >= nb.count, from <= n - nb.count else { return nil }
            var k = from
            outer: while k <= n - nb.count {
                for j in 0..<nb.count where lower(b[k + j]) != nb[j] { k += 1; continue outer }
                return k
            }
            return nil
        }
        func startsWith(_ s: String, at k: Int) -> Bool {
            let sb = Array(s.utf8)
            guard k + sb.count <= n else { return false }
            for j in 0..<sb.count where lower(b[k + j]) != sb[j] { return false }
            return true
        }
        /// The text node `b[textStart..<end]`.
        func text(upTo end: Int) {
            guard end > textStart else { return }
            let raw = String(decoding: b[textStart..<end], as: UTF8.self)
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let words = decode(trimmed).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if words.isEmpty { spaced = true } else {
                nodes.append(Node(text: words, spaced: spaced || after != .none || raw.first?.isWhitespace == true, after: after, link: link, trails: raw.last?.isWhitespace == true))
                after = .none
                spaced = raw.last?.isWhitespace == true
            }
            let letters = trimmed.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
            guard letters >= 2 else { markup.append(contentsOf: b[textStart..<end]); return }
            let leadEnd = raw.firstIndex { !$0.isWhitespace } ?? raw.endIndex
            let trailStart = raw.lastIndex { !$0.isWhitespace }.map { raw.index(after: $0) } ?? raw.endIndex
            flushMarkup()
            let flat = decode(trimmed).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            parts.append(.text(lead: String(raw[..<leadEnd]), index: texts.count, trail: String(raw[trailStart...])))
            texts.append(flat)
        }

        while i < n {
            guard b[i] == 0x3C else { i += 1; continue }                       // '<'
            let next = i + 1 < n ? b[i + 1] : 0
            guard isLetter(next) || next == 0x2F || next == 0x21 || next == 0x3F else { i += 1; continue }
            text(upTo: i)

            if startsWith("<!--", at: i) {
                let end = find("-->", from: i + 4).map { $0 + 3 } ?? n
                markup.append(contentsOf: b[i..<end])
                i = end; textStart = i
                continue
            }
            // To the closing '>', not fooled by one inside an attribute value.
            var j = i + 1
            var quote: UInt8 = 0
            while j < n {
                let c = b[j]
                if quote != 0 { if c == quote { quote = 0 } }
                else if c == 0x22 || c == 0x27 { quote = c }
                else if c == 0x3E { break }
                j += 1
            }
            let tagEnd = min(j + 1, n)
            markup.append(contentsOf: b[i..<tagEnd])

            var k = i + 1
            let closing = k < n && b[k] == 0x2F
            if closing { k += 1 }
            var name = ""
            while k < tagEnd, isLetter(b[k]) || (b[k] >= 0x30 && b[k] <= 0x39) { name.append(Character(UnicodeScalar(lower(b[k])))); k += 1 }
            let selfClosing = tagEnd >= 2 && b[tagEnd - 2] == 0x2F
            if name == "a" { if closing { link = nil } else { links += 1; link = links } }
            if name == "br" {
                if after == .none { after = .line } else { after = .block }
            } else if !name.isEmpty, !inline.contains(name) || (!closing && isBlock(b[i..<tagEnd])) { after = .block }

            i = tagEnd
            textStart = i
            // What is inside these is not text on the page.
            if !closing, !selfClosing, ["style", "script", "title", "head", "noscript"].contains(name),
               let end = find("</" + name, from: tagEnd) {
                markup.append(contentsOf: b[tagEnd..<end])
                i = end; textStart = i
            }
        }
        text(upTo: n)
        flushMarkup()
        return Split(parts: parts, texts: texts, nodes: nodes)
    }

    /// Tags a sentence goes on through.
    private static let inline: Set<String> = [
        "a", "b", "strong", "i", "em", "u", "s", "span", "font", "small", "big", "sub", "sup", "mark", "code", "abbr", "cite",
        "ins", "del", "strike", "tt", "label", "bdo", "bdi", "time", "wbr", "q", "acronym", "kbd", "var", "style", "script", "title",
    ]
    private static func isBlock(_ tag: ArraySlice<UInt8>) -> Bool {
        tag.count > 20 && String(decoding: tag, as: UTF8.self).range(of: #"display\s*:\s*(block|inline-block|table|flex)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The page again, with the texts replaced (index for index).
    static func join(_ parts: [Part], texts: [String]) -> String {
        var out = ""
        for part in parts {
            switch part {
            case .markup(let m): out += m
            case .text(let lead, let index, let trail): out += lead + encode(texts[index]) + trail
            }
        }
        return out
    }

    // MARK: Entities

    private static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "ndash": "–", "mdash": "—",
        "hellip": "…", "laquo": "«", "raquo": "»", "euro": "€", "copy": "©", "reg": "®", "trade": "™",
        "auml": "ä", "ouml": "ö", "uuml": "ü", "Auml": "Ä", "Ouml": "Ö", "Uuml": "Ü", "szlig": "ß",
        "bdquo": "„", "ldquo": "“", "rdquo": "”", "lsquo": "‘", "rsquo": "’", "bull": "•", "middot": "·",
    ]

    static func decode(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        var rest = Substring(s)
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            rest = rest[amp...]
            if let semi = rest.prefix(12).firstIndex(of: ";") {
                let name = rest[rest.index(after: rest.startIndex)..<semi]
                var replacement: String?
                if name.hasPrefix("#x") || name.hasPrefix("#X"), let v = UInt32(name.dropFirst(2), radix: 16), let u = UnicodeScalar(v) {
                    replacement = String(Character(u))
                } else if name.hasPrefix("#"), let v = UInt32(name.dropFirst()), let u = UnicodeScalar(v) {
                    replacement = String(Character(u))
                } else {
                    replacement = named[String(name)]
                }
                if let replacement {
                    out += replacement
                    rest = rest[rest.index(after: semi)...]
                    continue
                }
            }
            out.append("&")
            rest = rest.dropFirst()
        }
        return out + rest
    }

    static func encode(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
