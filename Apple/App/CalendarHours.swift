import NaturalLanguage
import SwiftUI

/// Where the timed events of a day stand, measured on Apple's Calendar (iOS 27, one day and two days, 2026-12-31):
/// those that begin within three quarters of an hour of each other share the width in columns; one that begins later
/// lies over the earlier one, moved in just enough for the earlier one's bar to be seen, and goes on to the right edge.
struct HourPlace {
    var y: CGFloat
    var height: CGFloat
    var column = 0
    var columns = 1
    /// How many bars of earlier events it leaves free at its left.
    var level = 0
    /// It lies over an earlier event.
    var over = false
    /// How much of its top nothing lies over: its words stay in there.
    var clear: CGFloat

    /// Its left edge and its width in a day as wide as this.
    func span(in day: CGFloat) -> (x: CGFloat, width: CGFloat) {
        let one = day / CGFloat(columns), step = min(11, day * 0.08) * CGFloat(level)
        return (one * CGFloat(column) + step, max(one - step, 8))
    }

    static let apart: TimeInterval = 45 * 60

    /// `items` in the order they begin; `lowest`: no block is lower than that.
    static func places(_ items: [(from: Date, to: Date)], since start: Date, hour: CGFloat, lowest: CGFloat) -> [HourPlace] {
        var out = items.map { i -> HourPlace in
            let h = max(i.to.timeIntervalSince(i.from) / 3600 * hour, lowest)
            return HourPlace(y: i.from.timeIntervalSince(start) / 3600 * hour, height: h, clear: h)
        }
        // Where the hours are drawn very low, three quarters of one are less than a line of words.
        let near = max(apart, hour > 0 ? 20 / hour * 3600 : 0)
        func meet(_ a: Int, _ b: Int) -> Bool { items[a].from < items[b].to && items[b].from < items[a].to }
        var done = Set<Int>()
        for i in items.indices where !done.contains(i) {
            // Everything that begins close to one of the group and at the same time as it.
            var group = [i]
            for j in items.indices where j > i && !done.contains(j) {
                if group.contains(where: { meet($0, j) && items[j].from.timeIntervalSince(items[$0].from) < near }) { group.append(j) }
            }
            var ends: [Date] = []
            for g in group {
                if let c = ends.firstIndex(where: { $0 <= items[g].from }) { ends[c] = items[g].to; out[g].column = c }
                else { ends.append(items[g].to); out[g].column = ends.count - 1 }
            }
            for g in group {
                out[g].columns = ends.count
                done.insert(g)
            }
        }
        for j in items.indices {
            let left = CGFloat(out[j].column) / CGFloat(out[j].columns), right = CGFloat(out[j].column + 1) / CGFloat(out[j].columns)
            for i in items.indices where i < j && meet(i, j) {
                let l = CGFloat(out[i].column) / CGFloat(out[i].columns), r = CGFloat(out[i].column + 1) / CGFloat(out[i].columns)
                if abs(l - left) < 0.02 { out[j].level = max(out[j].level, out[i].level + 1) }
                if left < r - 0.02, l < right - 0.02 {
                    out[i].clear = min(out[i].clear, max(out[j].y - out[i].y, 0))
                    out[j].over = true
                }
            }
        }
        return out
    }
}

#if os(iOS)
/// The clock before an event's time in Apple's Calendar: its hands stand at ten past ten. The system's own "clock"
/// shows nine, and no other symbol is this one.
struct ClockSign: View {
    @ScaledMetric(relativeTo: .caption) private var size = 9.0

    var body: some View {
        Hands().stroke(style: StrokeStyle(lineWidth: size * 0.085, lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
            .alignmentGuide(.firstTextBaseline) { $0.height * 0.94 }
            .accessibilityHidden(true)
    }

    private struct Hands: Shape {
        func path(in r: CGRect) -> Path {
            let d = r.width
            func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.midX + x * d, y: r.midY + y * d) }
            var p = Path(ellipseIn: r.insetBy(dx: d * 0.0425, dy: d * 0.0425))
            p.move(to: at(-0.15, -0.13)); p.addLine(to: at(0, 0.02)); p.addLine(to: at(0.23, -0.2))
            return p
        }
    }
}

/// Long words may be broken where their language breaks them ("Teamge-spräch"), as in Apple's Calendar: SwiftUI breaks
/// them anywhere or not at all.
@MainActor enum SoftHyphens {
    private static var made: [String: String] = [:]

    /// Only in the words that are wider than the `room` of a line: the others go to the next line whole.
    static func put(into text: String, room: CGFloat, font: UIFont) -> String {
        guard text.split(whereSeparator: \.isWhitespace).contains(where: { $0.count >= 8 }) else { return text }
        let key = "\(Int(room))|\(Int(font.pointSize * 10))|\(text)"
        if let hit = made[key] { return hit }
        func isTooWide(_ word: Substring) -> Bool {
            word.count >= 8 && word.allSatisfy(\.isLetter) && (String(word) as NSString).size(withAttributes: [.font: font]).width > room
        }
        // The language is asked for only where there is something to break: that is the slow part.
        guard text.split(separator: " ").contains(where: isTooWide) else { return keep(key, text) }
        let known = NLLanguageRecognizer()
        known.languageHints = Dictionary(uniqueKeysWithValues: Set(Locale.preferredLanguages.prefix(4).compactMap { Locale(identifier: $0).language.languageCode?.identifier }).map { (NLLanguage($0), 0.3) })
        known.processString(text)
        let guesses = [known.dominantLanguage?.rawValue].compactMap { $0 } + Locale.preferredLanguages
        guard let locale = guesses.lazy.map({ Locale(identifier: $0) as CFLocale }).first(where: CFStringIsHyphenationAvailableForLocale) else { return keep(key, text) }
        var out = ""
        for word in text.split(separator: " ", omittingEmptySubsequences: false) {
            if !out.isEmpty { out += " " }
            guard isTooWide(word) else { out += word; continue }
            let whole = String(word) as NSString
            var cuts: [Int] = [], at = whole.length
            while at > 3 {
                let cut = CFStringGetHyphenationLocationBeforeIndex(whole, at, CFRange(location: 0, length: whole.length), 0, locale, nil)
                guard cut != kCFNotFound, cut > 2, cut < at else { break }
                cuts.append(cut)
                at = cut
            }
            let parts = NSMutableString(string: whole)
            for c in cuts { parts.insert("\u{00AD}", at: c) }
            out += parts as String
        }
        return keep(key, out)
    }

    private static func keep(_ text: String, _ out: String) -> String {
        if made.count > 2000 { made.removeAll() }
        made[text] = out
        return out
    }
}
#endif
