import Foundation
import NaturalLanguage

/// What of a letter is about persons: it is kept back, and a number stands in its place.
enum Personal {
    /// Who wrote the letter and to whom, as its head says: these names are certain, the rest is found by guessing.
    @TaskLocal static var people: [String] = []

    private static let common: Set<String> = ["bitte", "wir", "sie", "ihr", "ihre", "ihren", "ihrem", "ihrer", "ihnen", "herr", "herrn", "frau", "danke", "hallo", "liebe", "lieber", "guten", "sehr", "leider", "please", "dear", "hello", "thanks", "you", "your", "we"]

    /// A hundred characters and more without a space are a code or a link, no word (Chinese, Japanese and Thai have no
    /// spaces). One character stands for them while the rest is looked through: the searches took twenty seconds over 20,000.
    private static let run = try! NSRegularExpression(pattern: #"[^\s\p{Han}\p{Hiragana}\p{Katakana}\p{Thai}\p{Lao}\p{Khmer}\p{Myanmar}\x{3000}-\x{303F}\x{FF00}-\x{FFEF}]{100,}|\x{E000}"#)
    private static let stand: Unicode.Scalar = "\u{E000}"

    static func mask(_ item: LetterTranslator.Item, code: String) -> (item: LetterTranslator.Item, hidden: [String]) {
        var item = item, hidden: [String] = []
        for k in item.nodes.indices {
            let whole = item.nodes[k].text as NSString
            let runs = run.matches(in: whole as String, range: NSRange(location: 0, length: whole.length)).map { whole.substring(with: $0.range) }
            let text = runs.isEmpty ? whole as String : run.stringByReplacingMatches(in: whole as String, range: NSRange(location: 0, length: whole.length), withTemplate: String(Character(stand)))
            var out = "", at = text.startIndex, next = 0
            for r in personal(in: text, code: code) where r.lowerBound >= at {
                out += text[at..<r.lowerBound]
                var word = ""
                for c in text[r].unicodeScalars {
                    if c == stand, runs.indices.contains(next) { word += runs[next]; next += 1 } else { word.unicodeScalars.append(c) }
                }
                // The same name is the same number, or the sentence falls apart.
                let n = hidden.firstIndex(of: word) ?? { hidden.append(word); return hidden.count - 1 }()
                out += "[[\(n + 1)]]"
                at = r.upperBound
            }
            item.nodes[k].text = out + text[at...]
        }
        return (item, hidden)
    }

    static func unmask(_ words: [String], _ hidden: [String]) -> [String]? {
        guard !hidden.isEmpty else { return words }
        let whole = words.joined()
        for n in hidden.indices where !whole.contains("[[\(n + 1)]]") { return nil }
        let out = words.map { word in
            word.replacing(#/\[\[(\d+)\]\]/#) { m in Int(m.output.1).flatMap { hidden.indices.contains($0 - 1) ? hidden[$0 - 1] : nil } ?? "" }
        }
        return out.contains { $0.contains("[[") } ? nil : out
    }

    /// Names of people and companies, addresses, links, telephone numbers, sums, full dates, every number of three digits
    /// or more, and codes of letters and digits (customers, contracts, accounts, passwords).
    private static func personal(in text: String, code: String) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        func add(_ pattern: String, group: Int = 0) {
            guard let re = try? NSRegularExpression(pattern: pattern) else { return }
            for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let r = Range(m.range(at: group), in: text) { found.append(r) }
            }
        }
        // Everything that may go on for long has an end: where words have no spaces, a whole text is one "word".
        add(#"\x{E000}"#)
        add(#"[^\s@]{1,100}@[^\s@]{1,250}\.\w+"#)
        add(#"\d{3,}"#)
        add(#"(https?://|www\.)\S+"#)
        add(#"\b[A-Z]{2}\d{2}(\s?[A-Z0-9]{4}){3,7}(\s?[A-Z0-9]{1,4})?\b"#)
        add(#"\+?\d[\d /\-]{6,}\d"#)
        // Any run of letters, digits and their dividers with three digits in it, or with letters and digits mixed.
        add(#"(?<![\p{L}\d])(?=[\p{L}\d./_-]{0,100}\d[./_-]?\d[./_-]?\d)[\p{L}\d]+(?:[./_-]+[\p{L}\d]+)*"#)
        add(#"(?<![\p{L}\d])(?=\p{L}{0,100}\d)(?=\d{0,100}\p{L})(?!\d{1,2}(?:st|nd|rd|th|h|am|pm|x|kg|g|km|m|cm|mm|l|ml|min|°C)\b)[\p{L}\d]+(?:[-_][\p{L}\d]+)*(?![\p{L}\d])"#)
        // Digits in groups: "12 345 678 901", "4111 1111 1111 1111".
        add(#"\d{2,}(?:[  ./-]\d{2,}){2,}"#)
        // Sums.
        add(#"(?:[€$£]|EUR|USD|CHF)\s?\d(?:[\d.,'  ]*\d)?"#)
        // A car's plate.
        add(#"\b[A-ZÄÖÜ]{1,3}[- ][A-Z]{1,2}[- ]\d{1,4}[EH]?\b"#)
        add(#"\d[\d.,']*(?=\s?(?:[€$£]|EUR|USD|CHF|Euro)(?![\p{L}]))"#)
        // What is called a number, a code or a password, however short.
        add(#"(?i)(?:\bnr\.?|nummer|\bno\.|number|\bcode|\bpin|\btan|passwor[dt]|kennwort|\bid|zeichen|login|benutzername|username|#)\s*(?:lautet|ist|is)?\s*[:.#]?\s*((?=[^\s,;)]*[\d_!?$%&*#])[^\s,;)<]+)"#, group: 1)
        add(#"\b(?:Herrn?|Frau|Mr\.?|Mrs\.?|Ms\.?|Dr\.|Prof\.)\s+((?:(?:Dr|Prof)\.\s+)*\p{Lu}[\p{L}'-]+(?:\s+\p{Lu}[\p{L}'-]+)?)"#, group: 1)
        add(#"^(?:Hallo|Hi|Hey|Hello|Dear|Liebe|Lieber|Moin)\s+(\p{Lu}[\p{L}'-]+(?:\s+\p{Lu}[\p{L}'-]+)?)\s*[,!]"#, group: 1)
        add(#"\p{Lu}[\p{L}-]*(?:straße|strasse|str\.|weg|platz|allee|gasse|ufer|Street|Road|Avenue)\s*\d+\s?[a-z]?\b"#)
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType([.address, .phoneNumber, .link]).rawValue) {
            for m in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard var r = Range(m.range, in: text) else { continue }
                // "an Lindenstraße 8b"
                while m.resultType == .address, let w = text[r].split(separator: " ").first, w.first?.isLowercase == true, w.endIndex < r.upperBound {
                    r = text.index(after: w.endIndex)..<r.upperBound
                }
                found.append(r)
            }
        }
        // In German the tagger takes "Wir", "Bitte" and "Juni" for names: every noun has a capital there.
        var symbols = Calendar(identifier: .gregorian)
        symbols.locale = Locale(identifier: code)
        let days = Set((symbols.monthSymbols + symbols.weekdaySymbols + symbols.standaloneMonthSymbols).map { $0.lowercased() })
        let kinds = NLTagger(tagSchemes: [.lexicalClass])
        kinds.string = text
        kinds.setLanguage(NLLanguage(rawValue: String(code.prefix(2))), range: text.startIndex..<text.endIndex)
        func isEveryday(_ word: Substring, _ at: String.Index) -> Bool {
            if days.contains(word.lowercased()) { return true }
            let kind = kinds.tag(at: at, unit: .word, scheme: .lexicalClass).0
            return kind != nil && ![.noun, .otherWord, .personalName, .organizationName].contains(kind!) || common.contains(word.lowercased())
        }
        for name in people.flatMap({ $0.split(whereSeparator: { !$0.isLetter && $0 != "-" && $0 != "'" }) }) where name.count >= 3 && !common.contains(name.lowercased()) {
            add("(?i)(?<![\\p{L}])" + NSRegularExpression.escapedPattern(for: String(name)) + "(?=s?(?![\\p{L}]))")
        }
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        tagger.setLanguage(NLLanguage(rawValue: String(code.prefix(2))), range: text.startIndex..<text.endIndex)
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType, options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, r in
            guard tag == .personalName || tag == .organizationName, text[r].first?.isUppercase == true else { return true }
            // "Herr Krause" is a name after a title, "Sie Ihre" is none.
            var words = text[r].split(separator: " ")
            while let w = words.first, isEveryday(w, w.startIndex) { words.removeFirst() }
            while let w = words.last, isEveryday(w, w.startIndex) { words.removeLast() }
            if let a = words.first, let b = words.last { found.append(a.startIndex..<b.endIndex) }
            return true
        }
        // From the left, those that touch as one.
        var out: [Range<String.Index>] = []
        for r in found.sorted(by: { $0.lowerBound < $1.lowerBound }) where !r.isEmpty {
            if let last = out.last, r.lowerBound < last.upperBound { out[out.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound) } else { out.append(r) }
        }
        return out
    }
}
