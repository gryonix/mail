import Foundation

/// A note as the HTML of a letter, and back. Apple's Notes and any mail program can read it; what they wrote is
/// read too: their lines are `<div>`s, their lists `<ul>` and `<ol>`.
enum NoteHTML {
    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// `picture` gives the bytes of a picture's file: they travel inside the letter.
    static func write(_ lines: [NoteLine], picture: (String) -> Data?, block: (NoteLine) -> String? = { _ in nil }) -> String {
        var out = "<html><head><meta charset=\"utf-8\"></head><body>", open: [(tag: String, start: String)] = []
        func close(to depth: Int) { while open.count > depth { out += "</\(open.removeLast().tag)>" } }
        for line in lines {
            if line.kind.isList {
                let tag = line.kind == .number ? "ol" : "ul", start = line.kind == .check ? "ul class=\"check\"" : line.kind == .dash ? "ul class=\"dash\"" : tag
                // Lists of another kind at the same depth begin anew.
                if open.count > line.indent, open[line.indent].start != start { close(to: line.indent) }
                close(to: line.indent + 1)
                while open.count <= line.indent { out += "<\(start)>"; open.append((tag, start)) }
                out += (line.kind == .check ? "<li class=\"\(line.done ? "done" : "open")\">" : "<li>") + words(line) + "</li>"
                continue
            }
            close(to: 0)
            let inside = words(line).isEmpty ? "<br>" : words(line), edge = line.right == true ? "text-align:right" : ""
            let look = edge.isEmpty ? "" : " style=\"\(edge)\""
            let shift = line.indent > 0 ? " data-indent=\"\(line.indent)\" style=\"text-indent:\(line.indent * 2)em\(edge.isEmpty ? "" : ";" + edge)\"" : look
            switch line.kind {
            case .title: out += "<h1\(look)>\(inside)</h1>"
            case .heading: out += "<h2\(look)>\(inside)</h2>"
            case .subheading: out += "<h3\(look)>\(inside)</h3>"
            case .mono: out += "<pre\(look)>\(words(line).isEmpty ? " " : inside)</pre>"
            case .quote: out += "<blockquote\(look)>\(inside)</blockquote>"
            case .picture:
                guard let file = line.file, let data = picture(file) else { continue }
                out += "<div><img\(line.size == "s" ? " class=\"s\"" : "") name=\"\(escape(file))\" width=\"\(Int(line.width ?? 0))\" height=\"\(Int(line.height ?? 0))\" src=\"data:image/jpeg;base64,\(data.base64EncodedString())\"></div>"
            case .table:
                out += "<table>" + (line.cells ?? []).map { "<tr>" + $0.map { "<td>\(escape($0))</td>" }.joined() + "</tr>" }.joined() + "</table>"
            case .divider: out += "<hr>"
            case .drawing, .file, .audio: out += block(line) ?? "<div>\(escape(line.name ?? ""))</div>"
            default: out += "<div\(shift)>\(inside)</div>"
            }
        }
        close(to: 0)
        return out + "</body></html>"
    }

    private static func words(_ line: NoteLine) -> String {
        line.runs.map { r in
            // Two spaces in a row, or one at the end, would be lost in HTML.
            var s = escape(r.text).replacingOccurrences(of: "  ", with: " \u{a0}")
            if s.first == " " { s = "\u{a0}" + s.dropFirst() }
            if r.strike == true { s = "<s>\(s)</s>" }
            if r.under == true { s = "<u>\(s)</u>" }
            if r.italic == true { s = "<i>\(s)</i>" }
            if r.bold == true { s = "<b>\(s)</b>" }
            if let c = r.color { s = "<span class=\"mark-\(c.rawValue)\" style=\"color:\(Self.colors[c]!);background-color:\(Self.colors[c]!)33\">\(s)</span>" }
            if let l = r.link { s = "<a href=\"\(escape(l))\">\(s)</a>" }
            return s
        }.joined()
    }

    private static let colors: [NoteRun.Mark: String] = [.purple: "#af52de", .pink: "#ff2d55", .orange: "#ff9500", .mint: "#00a99d", .blue: "#007aff"]

    // MARK: Reading

    /// `picture` keeps the bytes of a picture and says the name of its file.
    /// A whole note begins with its title; a pasted part (`titled` false) does not.
    static func read(_ html: String, titled: Bool = true, picture: (Data, String?) -> String?) -> [NoteLine] {
        var lines: [NoteLine] = [], line = NoteLine(), run = NoteRun(), lists: [NoteLine.Kind] = []
        var bold: [Bool] = [], spans: [NoteRun] = [], italic = 0, under = 0, strike = 0, links: [String] = [], colors: [NoteRun.Mark?] = [], table: [[String]]?, skip = 0, pre = 0, begun = false
        func end() {
            if begun { lines.append(line) }
            line = NoteLine(lists.last ?? .body)
            begun = false
        }
        func add(_ text: String) {
            guard !text.isEmpty, skip == 0 else { return }
            run.bold = bold.contains(true) || spans.last?.bold == true ? true : nil
            run.italic = italic > 0 || spans.last?.italic == true ? true : nil
            run.under = under > 0 || spans.last?.under == true && links.isEmpty ? true : nil
            run.strike = strike > 0 || spans.last?.strike == true ? true : nil
            run.link = links.last.flatMap { $0.isEmpty ? nil : $0 }
            run.color = colors.last ?? nil
            if table != nil {
                // The words of a cell.
                if let r = table!.indices.last, let c = table![r].indices.last { table![r][c] += text }
                return
            }
            run.text = text
            begun = true
            if let l = line.runs.last, l.sameLook(as: run) { line.runs[line.runs.count - 1].text += text } else { line.runs.append(run) }
        }
        var rest = html[...]
        while let at = rest.firstIndex(of: "<") {
            words(String(rest[..<at]))
            if rest[at...].hasPrefix("<!--") {
                guard let e = rest[at...].range(of: "-->") else { rest = ""; break }
                rest = rest[e.upperBound...]
                continue
            }
            guard let close = rest[at...].firstIndex(of: ">") else { rest = ""; break }
            tag(rest[rest.index(after: at)..<close])
            rest = rest[rest.index(after: close)...]
        }
        words(String(rest))
        end()
        while let l = lines.last, l.text.isEmpty, !l.kind.isBlock { lines.removeLast() }
        if !titled { return lines }
        if lines.first?.kind == .body { lines[0].kind = .title }
        return lines.isEmpty ? [NoteLine(.title)] : lines

        func words(_ raw: String) {
            var s = raw
            if pre == 0 {
                // Line ends and rows of spaces between the tags mean nothing.
                s = s.replacingOccurrences(of: "[ \\t\\r\\n]+", with: " ", options: .regularExpression)
                if !begun { s = String(s.drop { $0 == " " }) }
            }
            for (i, part) in entities(s).split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if i > 0 { begun = true; let kind = line.kind; end(); line.kind = kind }
                add(part.replacingOccurrences(of: "\u{a0}", with: " "))
            }
        }

        func tag(_ t: Substring) {
            let off = t.hasPrefix("/"), name = t.drop { $0 == "/" }.prefix { $0.isLetter || $0.isNumber }.lowercased(), step = off ? -1 : 1
            func start(_ kind: NoteLine.Kind) { end(); if !off { line.kind = kind; line.right = right(t); begun = kind != .body } }
            switch name {
            case "head", "style", "script", "title": skip = max(0, skip + step)
            case "b", "strong": 
                // Google Docs puts everything it copies into a `<b>` that is not bold.
                if off { _ = bold.popLast() } else { bold.append(!has("font-weight:\\s*(normal|400)", t)) }
            case "i", "em": italic = max(0, italic + step)
            case "u": under = max(0, under + step)
            case "s", "strike", "del": strike = max(0, strike + step)
            case "a": if off { _ = links.popLast() } else { links.append(entities(value("href", t) ?? "")) }
            case "h1": start(.title)
            case "h2": start(.heading)
            case "h3", "h4", "h5", "h6": start(.subheading)
            case "blockquote": start(.quote)
            case "pre": start(.mono); pre = max(0, pre + step)
            case "ul", "ol":
                end()
                if off { _ = lists.popLast() } else {
                    let look = value("class", t) ?? ""
                    lists.append(name == "ol" ? .number : look.contains("check") ? .check : look.lowercased().contains("dash") ? .dash : .bullet)
                }
                line.kind = lists.last ?? .body
            case "li":
                end()
                if !off {
                    line.kind = lists.last ?? .bullet
                    line.indent = max(0, lists.count - 1)
                    line.done = line.kind == .check && (value("class", t) ?? "").contains("done")
                    begun = true
                }
            case "span":
                if off { _ = spans.popLast() } else {
                    var look = spans.last ?? NoteRun()
                    if has("font-weight:\\s*(bold|[6-9]00)", t) { look.bold = true } else if has("font-weight:", t) { look.bold = nil }
                    if has("font-style:\\s*italic", t) { look.italic = true }
                    if has("text-decoration[a-z-]*:[^;]*underline", t) { look.under = true }
                    if has("text-decoration[a-z-]*:[^;]*line-through", t) { look.strike = true }
                    spans.append(look)
                }
                if off { _ = colors.popLast() } else { colors.append(NoteRun.Mark.allCases.first { (value("class", t) ?? "").contains("mark-\($0.rawValue)") } ?? colors.last ?? nil) }
            case "table":
                if !off { end(); table = [] } else if let rows = table {
                    table = nil
                    let wide = rows.map(\.count).max() ?? 0
                    guard wide > 0 else { return }
                    line = NoteLine(.table)
                    line.cells = rows.map { ($0 + Array(repeating: "", count: wide - $0.count)).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } }
                    begun = true
                    end()
                }
            case "tr" where table != nil: if !off { table!.append([]) }
            case "td" where table != nil, "th" where table != nil: if !off { if table!.isEmpty { table!.append([]) }; table![table!.count - 1].append("") }
            case "br" where table != nil: add("\n")
            case "div" where table != nil, "p" where table != nil: break
            case "hr": if !off { end(); line = NoteLine(.divider); begun = true; end() }
            case "div", "p", "tr":
                // A block inside a point of a list is that point's own.
                if !lists.isEmpty { return }
                end()
                if !off { line.indent = Int(value("data-indent", t) ?? "") ?? 0; line.right = right(t) }
            case "br":
                // An empty line is a `<br>` in a block of its own; elsewhere it breaks the line.
                let kind = line.kind, l = line.indent, edge = line.right
                begun = true
                end()
                if !lists.isEmpty { return }
                if kind != .body && !lines.isEmpty { line.kind = kind; line.indent = l; line.right = edge }
            case "img":
                guard let src = value("src", t), src.hasPrefix("data:"), let comma = src.firstIndex(of: ","),
                      let data = Data(base64Encoded: String(src[src.index(after: comma)...]), options: .ignoreUnknownCharacters),
                      let file = picture(data, value("name", t)) else { return }
                end()
                line = NoteLine(.picture)
                line.file = file
                if value("class", t) == "s" { line.size = "s" }
                line.width = Double(value("width", t) ?? "") ?? 400
                line.height = Double(value("height", t) ?? "") ?? 300
                begun = true
                end()
            default: break
            }
        }
    }

    private static func right(_ tag: Substring) -> Bool? { has(#"text-align:\s*right"#, tag) ? true : nil }

    /// Whether the style of the tag says this.
    private static func has(_ style: String, _ tag: Substring) -> Bool {
        value("style", tag)?.range(of: style, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func value(_ name: String, _ tag: Substring) -> String? {
        guard let at = tag.range(of: name + "=", options: .caseInsensitive), at.upperBound < tag.endIndex else { return nil }
        let quote = tag[at.upperBound]
        guard quote == "\"" || quote == "'" else { return String(tag[at.upperBound...].prefix { !$0.isWhitespace }) }
        return String(tag[tag.index(after: at.upperBound)...].prefix { $0 != quote })
    }

    private static func entities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        let known = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{a0}"]
        var out = "", rest = s[...]
        while let at = rest.firstIndex(of: "&") {
            out += rest[..<at]
            let after = rest.index(after: at)
            guard let end = rest[after...].prefix(12).firstIndex(of: ";") else { out += "&"; rest = rest[after...]; continue }
            let name = rest[after..<end]
            if let plain = known[String(name)] { out += plain }
            else if name.hasPrefix("#"), let n = name.dropFirst().lowercased().hasPrefix("x") ? UInt32(name.dropFirst(2), radix: 16) : UInt32(name.dropFirst()), let u = Unicode.Scalar(n) { out.unicodeScalars.append(u) }
            else { out += "&\(name);" }
            rest = rest[rest.index(after: end)...]
        }
        return out + rest
    }
}
