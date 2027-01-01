import Foundation

/// The endings of Russian words. Apple's model does not officially have Russian and slips in the cases
/// ("к пятницы", "я вернётся"). A dictionary of forms (Tools/russian/build-forms.py) says which case, number and
/// gender a word can be; where words that belong together cannot agree, the one form that fits is put in.
/// Only what is certainly wrong counts: an unknown word, a name or a doubtful place is left alone.
final class RussianForms: @unchecked Sendable {
    static let shared: RussianForms? = Bundle.main.url(forResource: "russian", withExtension: "forms").flatMap(RussianForms.init)

    /// The text with the endings put right, and how many places are wrong still.
    struct Checked { let text: String; let faults: Int; let changes: [String] }

    /// The text with its endings put right when it is Russian; any other as it is.
    static func mended(_ text: String, code: String) -> Checked {
        guard code.hasPrefix("ru"), let shared else { return Checked(text: text, faults: 0, changes: []) }
        return shared.checked(text)
    }

    /// The same for a sentence in several pieces: what belongs together may stand on both sides of a tag.
    static func mended(_ parts: [String], code: String) -> [String] {
        let whole = parts.joined(), better = mended(whole, code: code)
        guard !better.changes.isEmpty else { return parts }
        let old = words(whole), new = words(better.text), own = parts.map(words)
        // A word cut by a tag: then it stays as it is.
        guard old.count == new.count, own.reduce(0, { $0 + $1.count }) == old.count else { return parts }
        var n = 0
        return zip(parts, own).map { part, list in
            var out = part
            for (k, w) in list.enumerated().reversed() where new[n + k].text != w.text { out.replaceSubrange(w.range, with: new[n + k].text) }
            n += list.count
            return out
        }
    }

    // MARK: The dictionary

    private let bytes: [UInt8]
    private let suffixes: Table, paradigms: Table, stems: Table, uses: Table
    private let tags: [UInt32]

    private struct Table {
        let count: Int, index: Int, body: Int
        init(_ b: [UInt8], at: Int) {
            count = RussianForms.long(b, at)
            index = at + 4
            body = index + 4 * (count + 1)
        }
        func range(_ b: [UInt8], _ i: Int) -> Range<Int> {
            body + RussianForms.long(b, index + 4 * i)..<body + RussianForms.long(b, index + 4 * i + 4)
        }
    }

    private static func long(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24 }
    private func short(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 }

    init?(_ url: URL) {
        guard let data = try? Data(contentsOf: url), data.count > 28, data.prefix(5) == Data("GMRU1".utf8) else { return nil }
        let b = [UInt8](data)
        bytes = b
        let at = (0..<5).map { Self.long(b, 8 + 4 * $0) }
        suffixes = Table(b, at: at[0])
        tags = (0..<Self.long(b, at[1])).map { UInt32(truncatingIfNeeded: Self.long(b, at[1] + 4 + 4 * $0)) }
        paradigms = Table(b, at: at[2])
        stems = Table(b, at: at[3])
        uses = Table(b, at: at[4])
    }

    /// One way to read a word.
    struct Reading {
        let tag: UInt32, paradigm: Int, stem: Int
        private func bits(_ from: UInt32, _ mask: UInt32) -> Int { Int(tag >> from & mask) }
        var pos: Int { bits(0, 15) }
        var kase: Int { bits(4, 7) }
        var isPlural: Bool { bits(7, 1) == 1 }
        var isSingular: Bool { bits(8, 1) == 1 }
        var gender: Int { bits(9, 3) }
        var person: Int { bits(11, 3) }
        var isPast: Bool { bits(13, 1) == 1 }
        var isNow: Bool { bits(14, 1) == 1 }
        /// 1 living, 2 not, 0 not said.
        var life: Int { bits(15, 3) }
        var isPronoun: Bool { bits(17, 1) == 1 }
        var isImperative: Bool { bits(18, 1) == 1 }
        var isSecond: Bool { bits(19, 1) == 1 }
        var isOrdinal: Bool { bits(20, 1) == 1 }
        var isFixed: Bool { bits(21, 1) == 1 }
        var isName: Bool { bits(22, 1) == 1 }
        var isNoun: Bool { pos == 1 }
        var isAdjective: Bool { pos == 2 || pos == 3 }
    }

    private static func letters(_ s: some StringProtocol) -> [UInt8]? {
        var out: [UInt8] = []
        for u in s.unicodeScalars {
            switch u.value {
            case 0x430...0x44F: out.append(UInt8(u.value - 0x430 + 0xE0))
            case 0x451: out.append(0xE5)
            case 0x2D: out.append(0x2D)
            default: return nil
            }
        }
        return out
    }

    func readings(_ word: String) -> [Reading] {
        guard let w = Self.letters(word.lowercased()), !w.isEmpty else { return [] }
        var out: [Reading] = []
        for cut in 0...w.count {
            guard let s = find(w[..<cut]) else { continue }
            let list = uses.range(bytes, s)
            for u in stride(from: list.lowerBound, to: list.upperBound, by: 2) {
                let p = short(u), rows = paradigms.range(bytes, p)
                for r in stride(from: rows.lowerBound, to: rows.upperBound, by: 4) where matches(suffixes.range(bytes, short(r)), w[cut...]) {
                    out.append(Reading(tag: tags[short(r + 2)], paradigm: p, stem: cut))
                }
            }
        }
        return out
    }

    /// The same for all forms of a word: "придём" and "прийти". More than one when the word can be read in several ways.
    func lexemes(_ word: String) -> [String] {
        let plain = word.lowercased().replacingOccurrences(of: "ё", with: "е")
        return Array(Set(readings(word).map { "\(plain.prefix($0.stem))/\($0.paradigm)" }))
    }

    /// 1, 2 or 3 and the number, for a verb that says who does it.
    func person(_ word: String) -> Int? {
        let who = Set(readings(word).map { $0.pos == 6 && $0.isNow && $0.person > 0 ? $0.person + ($0.isPlural ? 10 : 0) : 0 })
        return who.count == 1 && who != [0] ? who.first : nil
    }

    private func matches(_ r: Range<Int>, _ w: ArraySlice<UInt8>) -> Bool {
        r.count == w.count && zip(r, w).allSatisfy { (bytes[$0] == 0xB8 ? 0xE5 : bytes[$0]) == $1 }
    }

    private func find(_ s: ArraySlice<UInt8>) -> Int? {
        var low = 0, high = stems.count
        while low < high {
            let mid = (low + high) / 2, r = stems.range(bytes, mid)
            if bytes[r].lexicographicallyPrecedes(s) { low = mid + 1 } else { high = mid }
        }
        return low < stems.count && bytes[stems.range(bytes, low)].elementsEqual(s) ? low : nil
    }

    /// The other forms of the word as read, written like the word itself.
    private func forms(of word: String, as reading: Reading, where fits: (Reading) -> Bool) -> [String] {
        let rows = paradigms.range(bytes, reading.paradigm)
        return stride(from: rows.lowerBound, to: rows.upperBound, by: 4).compactMap { r in
            let form = Reading(tag: tags[short(r + 2)], paradigm: reading.paradigm, stem: reading.stem)
            guard form.pos == reading.pos, !form.isSecond, fits(form) else { return nil }
            let ending = bytes[suffixes.range(bytes, short(r))].map { b -> Character in
                b == 0xB8 ? "ё" : b == 0x2D ? "-" : Character(Unicode.Scalar(UInt32(b) - 0xE0 + 0x430)!)
            }
            let made = String(word.prefix(reading.stem)) + String(ending)
            return word.first?.isUppercase == true ? made.prefix(1).uppercased() + made.dropFirst() : made
        }
    }

    // MARK: What belongs together

    /// 1 nominative, 2 genitive, 3 dative, 4 accusative, 5 instrumental, 6 prepositional.
    private static let governs: [String: Set<Int>] = {
        var out: [String: Set<Int>] = [:]
        for (words, cases) in [("без для до от ото из изо у около после кроме вместо из-за из-под против среди возле вокруг ради", [2]), ("к ко", [3]),
                               ("через про сквозь", [4]), ("над перед между", [5]), ("при", [6]), ("в во на", [4, 6]), ("о об", [4, 6]),
                               ("за под", [4, 5]), ("с со", [2, 4, 5]), ("по", [3, 4, 6])] as [(String, Set<Int>)] {
            for w in words.split(separator: " ") { out[String(w)] = cases }
        }
        out["между"] = [2, 5]
        return out
    }()
    /// These stand for a noun as often as with one: "в котором врач…", "у каждого врач свой".
    private static let alone = #"^(котор|как(о|а|и)|так(о|а|и)|ч(ей|ь[а-яё]+)$|сам|вс[а-яё]+$|весь|один|одн|друг|кажд|перв|втор|последн|люб|эт|т(от|ого|ому|ем|ом|а|у|ой|о|е|ех|еми)$)"#

    private struct Word { var text: String; let range: Range<String.Index>; let joined: Bool }

    private static func words(_ text: String) -> [Word] {
        var out: [Word] = [], end = text.startIndex
        for m in text.matches(of: #/[\p{L}\p{N}]+(?:-[\p{L}\p{N}]+)*/#) {
            let gap = text[end..<m.range.lowerBound]
            out.append(Word(text: String(m.output), range: m.range, joined: !out.isEmpty && (gap == " " || gap == "\u{A0}")))
            end = m.range.upperBound
        }
        return out
    }

    func checked(_ text: String) -> Checked {
        var words = Self.words(text)
        var faults = 0, changes: [String] = []
        let was = words.map(\.text)
        // A word right after a comma may belong to one far before it.
        let commas = Set(words.indices.dropFirst().filter { text[words[$0 - 1].range.upperBound..<words[$0].range.lowerBound].contains(",") })
        for i in words.indices {
            let low = words[i].text.lowercased().replacingOccurrences(of: "ё", with: "е")
            // "могу ли вы": who is meant cannot be told.
            if low == "ли", i > 0, i + 1 < words.count, words[i].joined, words[i + 1].joined, let who = Self.persons[words[i + 1].text.lowercased()],
               let said = person(words[i - 1].text), said != who.person + (who.plural ? 10 : 0) { faults += 1; continue }
            // "верну буду"
            if i > 0, words[i].joined, ["буду", "будешь", "будет", "будем", "будете", "будут"].contains(low), person(words[i - 1].text) != nil { faults += 1; continue }
            let fix: [Int: String]??
            if let cases = Self.governs[low] { fix = phrase(words, from: i + 1, cases: cases) }
            else if low == "нет" { fix = phrase(words, from: i + 1, cases: [2]) }
            else if let who = Self.persons[low] { fix = verb(words, after: i, who) }
            else if ["нужен", "нужна", "нужны"].contains(low) { fix = needed(words, at: i) }
            else { fix = i > 0 && words[i].joined && Self.takesOver(words[i - 1].text) ? nil : agreeing(words, from: i, spaced: commas) }
            guard let wrong = fix else { continue }
            guard let put = wrong else { faults += 1; continue }
            for (n, w) in put { words[n].text = w }
        }
        var out = text
        for i in words.indices.reversed() where words[i].text != was[i] {
            out.replaceSubrange(words[i].range, with: words[i].text)
            changes.append(was[i] + " → " + words[i].text)
        }
        return Checked(text: out, faults: faults, changes: changes.reversed())
    }

    /// After a preposition, "нет", a numeral or a number the phrase is not checked again from its middle.
    private static func takesOver(_ word: String) -> Bool {
        let low = word.lowercased()
        return governs[low] != nil || low == "нет" || word.contains(where: \.isNumber)
    }

    private func isUsable(_ w: Word, first: Bool) -> Bool {
        w.joined && !w.text.contains(where: \.isNumber) && w.text.first?.isLowercase == true
    }

    private static func agree(_ a: Reading, _ n: Reading) -> Bool {
        guard a.kase == n.kase, a.isPlural == n.isPlural else { return false }
        if !a.isPlural, a.gender != 0, n.gender != 0, a.gender != n.gender { return false }
        if a.kase == 4, a.life == 1 && n.life == 2 || a.life == 2 && n.life == 1 { return false }
        return true
    }

    /// nil: nothing wrong or nothing certain. `.some(nil)`: wrong, and more than one way to put it right.
    private func phrase(_ words: [Word], from start: Int, cases: Set<Int>?) -> [Int: String]?? {
        var chain: [(at: Int, read: [Reading])] = [], head: (at: Int, read: [Reading])?
        var i = start
        while i < words.count, isUsable(words[i], first: false), chain.count < 4 {
            let read = readings(words[i].text)
            guard !read.isEmpty, read.allSatisfy({ $0.pos != 0 && !$0.isName }) else { break }
            var only = read.filter(\.isAdjective)
            // "маленькая" is a noun too, but not one that could stand here.
            if only.count < read.count, read.contains(where: { $0.isNoun && cases?.contains($0.kase) ?? true }) { only = [] }
            if !only.isEmpty {
                // "у каждого свои значки", "у нашего огромная": the next one begins something else.
                if let before = chain.last, !before.read.contains(where: { a in only.contains { Self.agree(a, $0) } }), before.read.contains(where: { cases?.contains($0.kase) ?? true }) { break }
                chain.append((i, only)); i += 1; continue
            }
            if read.allSatisfy(\.isNoun) { head = (i, read) }
            break
        }
        guard let first = chain.first?.read ?? head?.read else { return nil }
        // "к пятому января", "в котором врач", "в присланном мамой письме": the noun may belong elsewhere.
        if let n = head, chain.contains(where: { c in
            c.read.contains { $0.isOrdinal || $0.pos == 3 } || words[c.at].text.lowercased().range(of: Self.alone, options: .regularExpression) != nil
        }), !chain.allSatisfy({ c in c.read.contains { a in n.read.contains { Self.agree(a, $0) } } }) { head = nil }
        let parts = chain + (head.map { [$0] } ?? [])
        func allowed(_ r: Reading) -> Bool { cases?.contains(r.kase) ?? true }
        // "пойти в гости", "в депутаты"
        if cases == [4, 6], first.contains(where: { $0.kase == 1 && $0.isPlural && $0.life == 1 }) { return nil }
        // Everything agrees in one reading?
        let ends = parts.last!.read.filter(allowed)
        if ends.contains(where: { e in parts.dropLast().allSatisfy { $0.read.contains { Self.agree($0, e) } } }) { return nil }
        // "на главной значок", "у больного температура": perhaps the noun is what the sentence is about.
        if head != nil, let c = chain.first, c.read.contains(where: allowed), head!.read.contains(where: { $0.kase == 1 }), !head!.read.contains(where: allowed) { return .some(nil) }
        // "к пятницы": one of it rather than many; a day of the week after "в" is "when".
        let days = parts.count == 1 && cases == [4, 6] && ["понедельник", "вторник", "сред", "четверг", "пятниц", "суббот", "воскресен"].contains { words[start].text.hasPrefix($0) }
        let cases = days ? [4] : cases
        // The fewest words to change; the noun keeps its number.
        var best: [[Int: String]] = [], least = Int.max
        let ones = parts.last!.read.filter { !$0.isPlural }
        for own in ones.isEmpty ? parts.last!.read : ones {
            for kase in cases.map(Array.init) ?? Array(1...6) {
                let target: (Reading) -> Bool = { $0.kase == kase && $0.isPlural == own.isPlural && (own.isNoun || $0.gender == own.gender) && ($0.life == 0 || own.life == 0 || $0.life == own.life) }
                let lasts = target(own) && own.kase == kase ? [words[parts.last!.at].text] : forms(of: words[parts.last!.at].text, as: own, where: target)
                guard let last = lasts.first, let goal = readings(last).first(where: { $0.paradigm == own.paradigm && target($0) }) else { continue }
                var put: [Int: String] = [:]
                if last != words[parts.last!.at].text { put[parts.last!.at] = last }
                var whole = true
                for c in parts.dropLast() where !c.read.contains(where: { Self.agree($0, goal) }) {
                    guard let r = c.read.first, let f = forms(of: words[c.at].text, as: r, where: { Self.agree($0, goal) }).first else { whole = false; break }
                    put[c.at] = f
                }
                guard whole, !put.isEmpty else { continue }
                if put.count < least { least = put.count; best = [put] } else if put.count == least, !best.contains(put) { best.append(put) }
            }
        }
        return .some(best.count == 1 ? best[0] : nil)
    }

    /// "новая стол": an adjective right before its noun.
    private func agreeing(_ words: [Word], from i: Int, spaced: Set<Int>) -> [Int: String]?? {
        guard i + 1 < words.count, words[i + 1].joined, words[i].text.first?.isLowercase == true || i == 0 || !words[i].joined else { return nil }
        // "небольшой парковочный место": all the adjectives before the noun.
        if i + 2 < words.count, words[i + 2].joined, i == 0 || !words[i].joined || !readings(words[i - 1].text).contains(where: { $0.pos == 8 || $0.isAdjective }) {
            let one = readings(words[i].text), two = readings(words[i + 1].text), noun = readings(words[i + 2].text)
            func isPlain(_ r: [Reading], _ w: Word) -> Bool {
                !r.isEmpty && r.allSatisfy { $0.pos == 2 && !$0.isOrdinal && !$0.isFixed } && w.text.lowercased().range(of: Self.alone, options: .regularExpression) == nil
            }
            if isPlain(one, words[i]), isPlain(two, words[i + 1]), isUsable(words[i + 2], first: false), !spaced.contains(i),
               !noun.isEmpty, noun.allSatisfy({ $0.isNoun && !$0.isName && !$0.isPlural || $0.isNoun && $0.isPlural }),
               one.contains(where: { a in two.contains { Self.agree(a, $0) } }),
               !one.contains(where: { a in noun.contains { Self.agree(a, $0) } }), !two.contains(where: { a in noun.contains { Self.agree(a, $0) } }),
               !one.allSatisfy(\.isPlural) {
                let goals = noun.filter { n in one.contains { $0.kase == n.kase && !n.isPlural } }
                let made = Set(goals.compactMap { goal -> [String]? in
                    guard let a = forms(of: words[i].text, as: one[0], where: { Self.agree($0, goal) }).first,
                          let b = forms(of: words[i + 1].text, as: two[0], where: { Self.agree($0, goal) }).first else { return nil }
                    return [a, b]
                })
                return .some(made.count == 1 ? [i: made.first![0], i + 1: made.first![1]] : nil)
            }
        }
        // "два новых письма", "рад новой встрече": what stands before may rule the adjective.
        if i > 0, words[i].joined, words[i - 1].text.contains(where: \.isNumber) || readings(words[i - 1].text).contains(where: { $0.pos == 8 || $0.isAdjective }) { return nil }
        let a = readings(words[i].text)
        guard !a.isEmpty, a.allSatisfy({ $0.pos == 2 && !$0.isOrdinal && !$0.isFixed }),
              i == 0 || words[i].joined || !spaced.contains(i), !words[i].text.lowercased().hasPrefix("равн"),
              words[i].text.lowercased().range(of: Self.alone, options: .regularExpression) == nil,
              isUsable(words[i + 1], first: false) else { return nil }
        let n = readings(words[i + 1].text)
        guard !n.isEmpty, n.allSatisfy({ $0.isNoun && !$0.isName }), !a.contains(where: { r in n.contains { Self.agree(r, $0) } }) else { return nil }
        // "прежние порядок и вкладки"
        if a.allSatisfy(\.isPlural), n.allSatisfy(\.isSingular) { return .some(nil) }
        // The case is not known here, so the adjective follows the noun.
        let made = Set(n.flatMap { goal in a.prefix(1).flatMap { forms(of: words[i].text, as: $0) { Self.agree($0, goal) } } })
        return .some(made.count == 1 ? [i: made.first!] : nil)
    }

    private static let persons: [String: (person: Int, plural: Bool, gender: Int)] = [
        "я": (1, false, 0), "ты": (2, false, 0), "он": (3, false, 1), "она": (3, false, 2), "оно": (3, false, 3), "мы": (1, true, 0), "вы": (2, true, 0), "они": (3, true, 0),
    ]

    /// "я вернётся", "мы придёте", "она пришёл".
    private func verb(_ words: [Word], after i: Int, _ who: (person: Int, plural: Bool, gender: Int)) -> [Int: String]?? {
        var n = i + 1
        while n < words.count, words[n].joined, ["не", "уже", "ещё", "также", "тоже", "скоро", "точно", "обязательно", "сейчас"].contains(words[n].text.lowercased()) { n += 1 }
        guard n < words.count, isUsable(words[n], first: false) else { return nil }
        let read = readings(words[n].text)
        guard !read.isEmpty, read.allSatisfy({ $0.pos == 6 && !$0.isImperative }) else { return nil }
        func fits(_ r: Reading) -> Bool {
            r.isPlural == who.plural && !r.isImperative && (r.isPast ? who.plural || who.gender == 0 || r.gender == who.gender : r.person == who.person)
        }
        guard !read.contains(where: fits) else { return nil }
        let made = Set(read.flatMap { own in forms(of: words[n].text, as: own) { fits($0) && $0.isPast == own.isPast && $0.isNow == own.isNow } })
        return .some(made.count == 1 ? [n: made.first!] : nil)
    }

    /// "нужен парковка"
    private func needed(_ words: [Word], at i: Int) -> [Int: String]?? {
        var n = i + 1
        while n < words.count, isUsable(words[n], first: false), !readings(words[n].text).isEmpty, readings(words[n].text).allSatisfy(\.isAdjective) { n += 1 }
        guard n < words.count, isUsable(words[n], first: false) else { return nil }
        let noun = readings(words[n].text)
        guard !noun.isEmpty, noun.allSatisfy({ $0.isNoun && !$0.isName }) else { return nil }
        let own = readings(words[i].text).filter { $0.pos == 4 }, named = noun.filter { $0.kase == 1 }
        guard let base = own.first, !named.isEmpty else { return nil }
        func fits(_ a: Reading, _ b: Reading) -> Bool { a.isPlural == b.isPlural && (a.isPlural || b.gender == 0 || a.gender == b.gender) }
        guard !own.contains(where: { a in named.contains { fits(a, $0) } }) else { return nil }
        let made = Set(named.flatMap { b in forms(of: words[i].text, as: base) { fits($0, b) } })
        return .some(made.count == 1 ? [i: made.first!] : nil)
    }
}
