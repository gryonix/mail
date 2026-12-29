import Foundation

/// The answer to a sum typed into a note: "3 × (4 + 1.5)", as Apple's Notes gives it after "=".
enum NoteMath {
    static func result(of line: String) -> String? {
        guard UserDefaults.standard.string(forKey: "notesMath") != "off" else { return nil }
        // The sum is what stands last on the line; words before it are only words.
        let allowed = CharacterSet(charactersIn: "0123456789.,+-−*×·/÷^()%  \u{a0}")
        let scalars = Array(line.unicodeScalars)
        var from = scalars.count
        while from > 0, allowed.contains(scalars[from - 1]) { from -= 1 }
        var s = String(String.UnicodeScalarView(scalars[from...])).trimmingCharacters(in: .whitespaces)
        // "Total - 5": the dash belongs to the words.
        if from > 0 { while let f = s.first, "+*×·/÷^%,.".contains(f) { s.removeFirst() } }
        var signs = 0
        for (i, c) in s.enumerated() where i > 0 && "+-−*×·/÷^%".contains(c) { signs += 1 }
        guard signs > 0, s.contains(where: \.isNumber) else { return nil }
        var reader = Reader(s)
        guard let value = reader.sum(), reader.atEnd, value.isFinite else { return nil }
        return value.formatted(.number.precision(.fractionLength(0...6)).grouping(.automatic))
    }

    private struct Reader {
        private var s: [Character]
        private var i = 0
        private let comma = Locale.current.decimalSeparator == ","
        init(_ text: String) { s = text.filter { !$0.isWhitespace } }
        var atEnd: Bool { i == s.count }
        private var next: Character? { i < s.count ? s[i] : nil }
        private mutating func take(_ any: String) -> Character? {
            guard let n = next, any.contains(n) else { return nil }
            i += 1
            return n
        }

        mutating func sum() -> Double? {
            guard var v = product() else { return nil }
            while let sign = take("+-−") {
                guard let w = product() else { return nil }
                v = sign == "+" ? v + w : v - w
            }
            return v
        }
        private mutating func product() -> Double? {
            guard var v = power() else { return nil }
            while let sign = take("*×·/÷") {
                guard let w = power() else { return nil }
                v = "/÷".contains(sign) ? v / w : v * w
            }
            return v
        }
        private mutating func power() -> Double? {
            guard let v = one() else { return nil }
            if take("^") != nil { return power().map { pow(v, $0) } }
            return v
        }
        private mutating func one() -> Double? {
            if take("-−") != nil { return one().map { -$0 } }
            if take("(") != nil {
                guard let v = sum(), take(")") != nil else { return nil }
                return take("%") != nil ? v / 100 : v
            }
            var digits = ""
            while let n = next, n.isASCII && n.isNumber || n == "." || n == "," { digits.append(n); i += 1 }
            // One sign parts the whole from the rest, the other one the thousands.
            let clean = comma ? digits.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: ".")
                              : digits.replacingOccurrences(of: ",", with: "")
            guard let v = Double(clean) else { return nil }
            return take("%") != nil ? v / 100 : v
        }
    }
}
