import Foundation

/// The addresses a text states, and which of them belongs to an event found in it. A model that reads the text often
/// answers with the town alone ("Mainz") although the street stands beside it.
enum AddressFinder {
    struct Address: Equatable {
        var street: String
        var zip = ""
        var city = ""
        var country = ""
        var range: Range<String.Index>
        /// On one line, as an event keeps it.
        var text: String {
            [street, [zip, city].filter { !$0.isEmpty }.joined(separator: " "), country].filter { !$0.isEmpty }.joined(separator: ", ")
        }
    }

    static func all(in text: String) -> [Address] {
        guard let finder = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.address.rawValue) else { return [] }
        return finder.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            guard let parts = m.addressComponents, let range = Range(m.range, in: text) else { return nil }
            func part(_ key: NSTextCheckingKey) -> String { (parts[key] ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            // "Wir treffen uns Musterstraße 5": the end of the sentence before it is no part of the street.
            var words = part(.street).split(separator: " ")
            while words.count > 2, let first = words.first, first.first?.isLowercase == true, !first.hasSuffix(".") { words.removeFirst() }
            let street = words.joined(separator: " ")
            guard street.contains(where: \.isNumber), street.contains(where: \.isLetter) else { return nil }
            return Address(street: street, zip: part(.zip), city: part(.city), country: part(.country), range: range)
        }
    }

    /// `alone`: the only event of the text. `own`: the person's own addresses, which stand on letters as the receiver's.
    static func address(for location: String, words: String, in text: String, alone: Bool, own: [String] = []) -> Address? {
        var found = all(in: text).filter { a in !own.contains { squeezed($0).contains(squeezed(a.street)) } }
        // The address itself was given as the place.
        if let said = found.first(where: { squeezed(location).contains(squeezed($0.street)) }) { return said }
        let distinct = Set(found.map { squeezed($0.street) }).count
        if location.isEmpty { return alone && distinct == 1 ? found.first : nil }
        // Another town was named: not this address.
        let place = squeezed(location)
        let same = found.filter { !$0.city.isEmpty && (place.contains(squeezed($0.city)) || squeezed($0.city).contains(place)) }
        if !same.isEmpty { found = same } else if !alone { return beside(location, found, in: text) }
        if found.count < 2 || distinct == 1 { return found.first }
        // Several: the one that stands nearest to what was said of the event.
        guard let at = text.range(of: words, options: .caseInsensitive) ?? text.range(of: location, options: .caseInsensitive) else { return nil }
        return found.min { gap($0.range, at, text) < gap($1.range, at, text) }
    }

    /// The address on the line of the place, or on one of the two after it.
    private static func beside(_ location: String, _ found: [Address], in text: String) -> Address? {
        guard let at = text.range(of: location, options: .caseInsensitive) else { return nil }
        return found.first { a in a.range.lowerBound >= at.upperBound && text[at.upperBound..<a.range.lowerBound].filter(\.isNewline).count < 3 }
    }

    private static func gap(_ a: Range<String.Index>, _ b: Range<String.Index>, _ text: String) -> Int {
        a.upperBound <= b.lowerBound ? text.distance(from: a.upperBound, to: b.lowerBound) : b.upperBound <= a.lowerBound ? text.distance(from: b.upperBound, to: a.lowerBound) : 0
    }

    /// The place with its address: the name before it, unless that is only the town or the street again.
    static func joined(_ location: String, _ a: Address) -> String {
        let name = name(location, a)
        return name.isEmpty ? a.text : name + ", " + a.text
    }

    /// What the place is called apart from its address.
    static func name(_ location: String, _ a: Address) -> String {
        let place = squeezed(location)
        if squeezed(a.text).contains(place) { return "" }
        guard let r = location.range(of: a.street, options: .caseInsensitive) else { return place.contains(squeezed(a.street)) ? "" : location }
        return location[..<r.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:·-–|")))
    }

    /// What stands right above an address is usually the name of the place.
    static func above(_ a: Address, in text: String) -> [String] {
        let before = text[..<text.lineRange(for: a.range).lowerBound].split(whereSeparator: \.isNewline).suffix(3).reversed()
        let same = String(text[text.lineRange(for: a.range).lowerBound..<a.range.lowerBound])
        return ([same] + before.map(String.init)).map { $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ",;:·-–|"))) }
            .filter { (3...70).contains($0.count) && $0.filter(\.isNumber).count < 3 }
    }

    /// The short lines around the day of an event, one of which may name the place.
    static func beside(_ words: String, in text: String) -> [String] {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let at = lines.firstIndex { !words.isEmpty && $0.localizedCaseInsensitiveContains(words) } ?? 0
        return lines[max(0, at - 3)..<min(lines.count, at + 4)].filter { l in
            (5...60).contains(l.count) && l.contains(" ") && !l.contains(where: \.isNumber) && !".!?".contains(l.last!)
        }
    }

    static func squeezed(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
}
