import Foundation

/// A note as Markdown, and Markdown as the lines of a note.
enum NoteMarkdown {
    static func write(_ lines: [NoteLine]) -> String {
        var out: [String] = [], numbers: [Int: Int] = [:]
        for l in lines {
            let space = String(repeating: "    ", count: l.indent), words = l.runs.map(mark).joined()
            if l.kind != .number { numbers = [:] }
            switch l.kind {
            case .title: out.append(words.isEmpty ? "" : "# " + words)
            case .heading: out.append("## " + words)
            case .subheading: out.append("### " + words)
            case .mono: out.append("    " + l.runs.map(\.text).joined())
            case .bullet, .dash: out.append(space + "- " + words)
            case .number:
                numbers[l.indent, default: 0] += 1
                out.append(space + "\(numbers[l.indent]!). " + words)
            case .check: out.append(space + (l.done ? "- [x] " : "- [ ] ") + words)
            case .quote: out.append("> " + words)
            // Right under a line of words it would make a heading of that line.
            case .divider:
                if out.last?.isEmpty == false { out.append("") }
                out += ["---", ""]
            case .picture: out.append("![](\(l.file ?? ""))")
            case .drawing, .file, .audio: out.append("[\(l.name ?? "")](\(l.file ?? ""))")
            case .table:
                let rows = l.cells ?? []
                // Without an empty line before it nothing takes it for a table.
                if out.last?.isEmpty == false { out.append("") }
                defer { out.append("") }
                for (i, r) in rows.enumerated() {
                    out.append("| " + r.map { $0.replacingOccurrences(of: "|", with: "\\|") }.joined(separator: " | ") + " |")
                    if i == 0 { out.append("|" + r.map { _ in " --- |" }.joined()) }
                }
            case .body: out.append(words)
            }
        }
        return out.joined(separator: "\n")
    }

    private static func mark(_ r: NoteRun) -> String {
        let bare = r.text.trimmingCharacters(in: .whitespaces)
        guard !bare.isEmpty else { return r.text }
        var s = bare
        if r.bold == true { s = "**\(s)**" }
        if r.italic == true { s = "*\(s)*" }
        if r.strike == true { s = "~~\(s)~~" }
        if let l = r.link { s = "[\(s)](\(l))" }
        // The spaces stay outside of the signs.
        return r.text.replacingOccurrences(of: bare, with: s)
    }

    static func read(_ text: String) -> [NoteLine] {
        var out: [NoteLine] = [], table: [[String]] = [], code = false
        func endTable() {
            guard !table.isEmpty else { return }
            var l = NoteLine(.table)
            let wide = table.map(\.count).max() ?? 1
            l.cells = table.map { $0 + Array(repeating: "", count: wide - $0.count) }
            out.append(l)
            table = []
        }
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            if raw.hasPrefix("```") { code.toggle(); continue }
            if code { out.append(NoteLine(.mono, raw)); continue }
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("|"), line.hasSuffix("|"), line.count > 2 {
                let cells = line.dropFirst().dropLast().replacingOccurrences(of: "\\|", with: "\u{1}").components(separatedBy: "|").map { $0.replacingOccurrences(of: "\u{1}", with: "|").trimmingCharacters(in: .whitespaces) }
                if !cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "-: ".contains($0) } }) { table.append(cells) }
                continue
            }
            endTable()
            var kind = NoteLine.Kind.body, words = line, done = false
            let indent = min(raw.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } / 2, 6)
            if line == "---" || line == "***" || line == "___" { out.append(NoteLine(.divider)); continue }
            if let n = line.range(of: "^#{1,6} ", options: .regularExpression) {
                kind = [1: .title, 2: .heading][line[n].count - 1] ?? .subheading
                words = String(line[n.upperBound...])
            } else if let n = line.range(of: "^[-*+] \\[[ xX]\\] ", options: .regularExpression) {
                (kind, done, words) = (.check, line[n].lowercased().contains("x"), String(line[n.upperBound...]))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") { (kind, words) = (.bullet, String(line.dropFirst(2))) }
            else if let n = line.range(of: "^\\d{1,3}[.)] ", options: .regularExpression) { (kind, words) = (.number, String(line[n.upperBound...])) }
            else if line.hasPrefix(">") { (kind, words) = (.quote, line.dropFirst().trimmingCharacters(in: .whitespaces)) }
            var l = NoteLine(kind)
            l.done = done
            if kind.isList { l.indent = indent / 2 }
            l.runs = runs(words)
            out.append(l)
        }
        endTable()
        return out
    }

    private static func runs(_ s: String) -> [NoteRun] {
        guard let text = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else { return s.isEmpty ? [] : [NoteRun(text: s)] }
        return text.runs.map { r in
            let look = r.inlinePresentationIntent ?? []
            return NoteRun(text: String(text[r.range].characters), bold: look.contains(.stronglyEmphasized) ? true : nil, italic: look.contains(.emphasized) ? true : nil,
                           strike: look.contains(.strikethrough) ? true : nil, link: r.link?.absoluteString)
        }
    }
}
