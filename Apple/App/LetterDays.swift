import Foundation
import NaturalLanguage

/// The days and hours a letter writes, in any language of the app, and what each of them is: the day of the show or the
/// day it was ordered, the doors or the beginning, there or back. The phone's own reader knows only the phone's language.
struct LetterDays {
    enum Role { case start, doors, end, none }

    struct Day {
        var date: Date, line: Int, range: Range<String.Index>, said: String
        /// The last day of "14.–16.01.2027".
        var last: Date?
        /// The words in front of it, those of the line above when it stands alone.
        var label: String
        /// Right after another day and a dash or "until": where that one ends.
        var closes = false
    }

    struct Clock {
        var hour: Int, minute: Int, line: Int, range: Range<String.Index>
        var role = Role.none
        /// The end of "19:30 – 22:00".
        var until: (hour: Int, minute: Int)?
    }

    let lines: [String]
    private(set) var days: [Day] = []
    private(set) var clocks: [Clock] = []

    init(_ text: String, sent: Date) {
        lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "•*|\u{200B}\u{200C}\u{200E}\u{200F}\u{00AD}\u{FEFF}\u{2060}"))) }.filter { !$0.isEmpty }
        let months = Months(text), american = Self.isAmerican(text)
        for (i, line) in lines.enumerated() where !Self.isHead(lines, i) {
            let found = Self.days(in: line, at: i, above: i > 0 ? lines[i - 1] : "", months: months, american: american, sent: sent)
            days += found
            clocks += Self.clocks(in: line, at: i, above: i > 0 ? lines[i - 1] : "", days: found)
        }
    }

    /// "Date: …" between "From:" and "Subject:": when a letter that was passed on had been written, not when something is.
    private static func isHead(_ lines: [String], _ i: Int) -> Bool {
        guard has(lines[i], #"^(date|sent|datum|gesendet|дата|отправлено|надіслано|envoyé|enviado( el| em)?|fecha|data|inviato|verzonden|data|wysłano|datum|odesláno|odoslané|poslano|skickat|sendt|dato|lähetetty|saadetud|elküldve|trimis|išsiųsta|nosūtīts|изпратено|στάλθηκε|发送时间|日期|送信日時|日時)\s*[:：]"#) else { return false }
        let near = lines[max(0, i - 4)...min(lines.count - 1, i + 4)]
        return near.contains { has($0, #"^(from|von|от|від|de|da|van|od|från|fra|lähettäjä|saatja|feladó|de la|nuo|no|από|发件人|差出人)\s*[:：].*\p{L}"#) }
            && near.contains { has($0, #"^(subject|betreff|тема|objet|asunto|assunto|oggetto|onderwerp|temat|předmět|predmet|zadeva|ämne|emne|aihe|teema|tárgy|subiect|tema|temats|относно|θέμα|主题|件名)\s*[:：]"#) }
    }

    /// A day in a letter is told apart from a day of the order, of the invoice, of a birth.
    static func isAboutTheOrder(_ label: String) -> Bool {
        has(label, #"^\W*(created|opened|updated|last (update|change)|erstellt|eröffnet|angelegt|создан\p{L}*|открыт\p{L}*|створен\p{L}*|créé|creado|creato|criado|aangemaakt|utworzon\p{L}*)( on| am| le| el| il| em| op)?\s*:|bestell(datum|t am|ung vom)|order(ed)? (date|on|placed)|placed on|purchas|gekauft|kaufdatum|buchungsdatum|gebucht am|booked on|booking date|rechnung|invoice|issued|ausgestellt|printed|gesendet|\bsent\b|"#
            + #"дата (заказа|покупки|оформления)|оформлен|заказан|куплен|commandé|date de (la )?commande|achat|fecha de (compra|pedido)|comprad|acquist|data (dell')?ordine|zamówieni[ea] z|data zam|besteld|geburt|geb\.|birth|рожд|\b(book|buy|buchen|kaufen|sichern|bestellen|забронируй\p{L}*|купи\p{L}*|réservez|prenota|reserva|compra)\b.{0,20}\b(by|until|before|bis|до|avant|entro|hasta)\b"#)
    }

    /// "Until", "valid to", "cancel by": the last day for something and not the day itself.
    static func isDeadline(_ label: String) -> Bool {
        has(label, #"\b(bis|until|till|by|before|vor|due|entro|hasta|jusqu['’]?au?|avant|tot|för|senest|viimeistään|do|до|по|к)\b\s*(zum|den|the|il|el|le|dnia)?\s*(\p{L}{2,10}\.?,?)?\s*$"#)
            || !has(label, #"(gültig|valid|geldig|ważn\p{L}*|действ\p{L}*)\s+(nur |only |tylko |только )?(am|on|op|dnia|w dniu|for|für|на)\b"#) && has(label, #"storn|cancel|kündig|gültig|valid|expir|fällig|zahlbar|deadline|frist|widerruf|returns? (accepted|until|by|within|possible)|отмен|действ|возврат|оплатить|annul|échéance|scad|caduc|válid|ważn|geldig|giltig"#)
    }

    static func has(_ s: String, _ pattern: String) -> Bool { s.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }

    /// "01/14/2027 7:30 PM": the month first, when the letter is from there.
    private static func isAmerican(_ text: String) -> Bool {
        if has(text, #"(?<!\d)(0?[1-9]|1[0-2])/(1[3-9]|2\d|3[01])/\d{2}"#) { return true }
        if has(text, #"(?<!\d)(1[3-9]|2\d|3[01])/(0?[1-9]|1[0-2])/\d{2}"#) { return false }
        return has(text, #"\d\s?[ap]\.?m\b"#) && has(text, #"US\$|\$\s?\d|\b[A-Z]{2} \d{5}\b"#)
    }

    // MARK: Months

    /// The names of the months in every language of the app, as the system writes them.
    private struct Months {
        private static let languages = ["en", "de", "ru", "uk", "bg", "cs", "da", "el", "es", "et", "fi", "fr", "ga", "hr", "hu", "it", "lt", "lv", "mt", "nl", "pl", "pt", "ro", "sk", "sl", "sv", "nb", "tr"]
        private static let all: [String: [String: Int]] = Dictionary(uniqueKeysWithValues: languages.map { ($0, names($0)) })
        /// Names that mean one month here and another there (listopad), by language.
        private static let common: [String: Int] = {
            var out: [String: Int] = [:]
            for l in languages { for (word, n) in all[l] ?? [:] where out[word] == nil { out[word] = n } }
            return out
        }()
        private static let unsure: Set<String> = Set(languages.flatMap { l in (all[l] ?? [:]).filter { common[$0.key] != $0.value }.map(\.key) })
        private let own: [String: Int]

        init(_ text: String) {
            // Asked only when it matters.
            guard text.lowercased().split(whereSeparator: { !$0.isLetter }).contains(where: { Self.unsure.contains(String($0)) }) else { own = [:]; return }
            let r = NLLanguageRecognizer()
            r.languageConstraints = Self.languages.map { NLLanguage($0) }
            r.processString(text)
            own = r.dominantLanguage.flatMap { Self.all[$0.rawValue] } ?? [:]
        }

        private static func names(_ language: String) -> [String: Int] {
            let f = DateFormatter()
            f.locale = Locale(identifier: language)
            f.calendar = Calendar(identifier: .gregorian)
            var out: [String: Int] = [:]
            for list in [f.monthSymbols, f.standaloneMonthSymbols, f.shortMonthSymbols, f.shortStandaloneMonthSymbols] {
                for (i, name) in (list ?? []).enumerated() {
                    let word = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
                    if word.count >= 3, word.allSatisfy(\.isLetter), out[word] == nil { out[word] = i + 1 }
                }
            }
            return out
        }

        func callAsFunction(_ word: String) -> Int? {
            let w = word.lowercased()
            if let n = own[w] ?? Self.common[w] { return n }
            // Other endings ("в январе") by how the name begins.
            guard w.count >= 4 else { return MailEvents.monthWords.first { $0.0 == w }?.1 }
            return MailEvents.monthWords.first { $0.0.count >= 4 && w.hasPrefix($0.0) && w.count <= $0.0.count + 4 }?.1
        }
    }

    // MARK: Days

    private static func regex(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: .caseInsensitive) }
    private static let yearFirst = #"(?:(?<!\d)(\d{4})\.?\s*(?:m\.|gada|г\.)?\s*)?"#
    private static let cjk = regex(#"(?:(\d{4})\s*年\s*)?(\d{1,2})\s*月\s*(\d{1,2})\s*日"#)
    private static let iso = regex(#"(?<![\d./-])(20\d{2})([-./])\s?(\d{1,2})\2\s?(\d{1,2})(?!\d)"#)
    private static let dayMonth = regex(yearFirst + #"(?:(?<![\d.,:/])(\d{1,2})\.?\s?(?:[-–—]|bis|to|al?|до)\s?)?(?<![\d,:/])(\d{1,2})(?:\.º|\.|st|nd|rd|th|º|er|\s?d\.|-?го|-?е)?\s*(?:de\s+|of\s+|d['’]\s?|ta['’]\s?)?(\p{L}{3,})\.?(?:,?\s*(?:de[l]?\s+)?(\d{4}))?"#)
    private static let monthDay = regex(yearFirst + #"(?<!\p{L})(\p{L}{3,})\.?\s+(\d{1,2})(?:st|nd|rd|th|\.)?(?![\d:]|[.]\d)(?:\s?[-–]\s?(\d{1,2})(?![\d:.]))?(?:,?\s*(\d{4})(?!\d))?"#)
    private static let numeric = regex(#"(?:(?<![\d.,:/])(\d{1,2})\.?\s?[-–—]\s?)?(?<![\d./,:-])(\d{1,2})([./-])\s?(\d{1,2})(?:\3\s?(\d{4}|\d{2})(?![\d:.]\d|\d)|(\.)(?!\d))?(?!\d)"#)

    private static func days(in line: String, at i: Int, above: String, months: Months, american: Bool, sent: Date) -> [Day] {
        guard line.contains(where: \.isNumber) else { return [] }
        let cal = Calendar(identifier: .gregorian), whole = NSRange(line.startIndex..., in: line)
        var out: [Day] = []
        func add(_ m: NSTextCheckingResult, _ y: Int?, _ month: Int, _ day: Int, first: Int? = nil, last: Int? = nil) {
            guard let r = Range(m.range, in: line), !out.contains(where: { $0.range.overlaps(r) }), (1...12).contains(month), (1...31).contains(day) else { return }
            func date(_ d: Int) -> Date? {
                var year = y.map { $0 < 100 ? 2000 + $0 : $0 } ?? cal.component(.year, from: sent)
                guard (2000...2100).contains(year) else { return nil }
                // Without a year it is the next one after the letter was written, however long ago that was.
                if y == nil, let d = cal.date(from: DateComponents(year: year, month: month, day: d)), d < cal.startOfDay(for: sent) { year += 1 }
                guard let made = cal.date(from: DateComponents(year: year, month: month, day: d)), cal.component(.day, from: made) == d else { return nil }
                return cal.startOfDay(for: made)
            }
            guard let one = date(first ?? day) else { return }
            out.append(Day(date: one, line: i, range: r, said: line[r].trimmingCharacters(in: .whitespaces), last: first != nil ? date(day) : last.flatMap(date), label: ""))
        }
        func each(_ re: NSRegularExpression, _ body: (NSTextCheckingResult, (Int) -> String?) -> Void) {
            for m in re.matches(in: line, range: whole) {
                body(m) { n in m.range(at: n).location == NSNotFound ? nil : Range(m.range(at: n), in: line).map { String(line[$0]) } }
            }
        }
        func int(_ s: String?) -> Int? { s.flatMap { Int($0) } }
        each(cjk) { m, g in add(m, int(g(1)), int(g(2)) ?? 0, int(g(3)) ?? 0) }
        each(iso) { m, g in add(m, int(g(1)), int(g(3)) ?? 0, int(g(4)) ?? 0) }
        each(dayMonth) { m, g in
            guard let month = months(g(4) ?? "") else { return }
            add(m, int(g(5)) ?? int(g(1)), month, int(g(3)) ?? 0, first: int(g(2)))
        }
        each(monthDay) { m, g in
            guard let month = months(g(2) ?? "") else { return }
            add(m, int(g(5)) ?? int(g(1)), month, int(g(3)) ?? 0, last: int(g(4)))
        }
        each(numeric) { m, g in
            guard let a = int(g(2)), let b = int(g(4)), let sign = g(3) else { return }
            let year = int(g(5))
            if year == nil {
                // "10.05" is an hour and "1/2" a half, unless a weekday or "on" stands before it.
                let before = Range(m.range, in: line).map { String(line[..<$0.lowerBound].suffix(14)) } ?? ""
                guard sign == ".", g(6) != nil || has(before, #"\b(am|den|vom|on|le|il|el|dne|dnia|mo|di|mi|do|fr|sa|so)\.?,?\s*$|(пн|вт|ср|чт|пт|сб|вс|нд)\.?,?\s*$"#) || sign == "/" && has(before, #"\b(on|le|el|il|dia|día)\s*$"#) else { return }
            }
            let turn = sign == "/" && american ? a <= 12 : b > 12 && a <= 12 && sign == "/"
            add(m, year, turn ? a : b, turn ? b : a, first: turn ? nil : int(g(1)))
        }
        out.sort { $0.range.lowerBound < $1.range.lowerBound }
        var from = line.startIndex
        for n in out.indices {
            let own = line[from..<out[n].range.lowerBound].trimmingCharacters(in: .whitespaces)
            // Alone on its line, or after its weekday: what it is for stands above.
            let bare = !own.contains(where: \.isLetter) || own.filter(\.isLetter).count <= 12 && !own.contains(":") && !own.contains(" ")
            out[n].label = String((n == 0 && bare && !above.contains(where: \.isNumber) ? above + " " + own : own).suffix(60))
            out[n].closes = n > 0 && has(own, #"^(\p{L}{0,12}\.?,?\s*)?([-–—]|bis|to|until|al?|до|do|au|tot|–)\s*(\p{L}{0,12}\.?,?)?$"#)
            from = out[n].range.upperBound
        }
        return out
    }

    // MARK: Hours

    private static let mark = #"a\.?\s?m\b\.?|p\.?\s?m\b\.?|π\.?\s?μ\.?|μ\.?\s?μ\.?|de\.|du\.|ÖÖ|ÖS"#
    private static let unit = #"uhr|uur|ч(?=[\s.,]|$)|час\p{L}*|годин\p{L}*|óra\p{L}*"#
    private static let clock = regex(#"(上午|下午|晚上|午前|午後)?\s?(?<![\d.,:/-])(\d{1,2})(?::([0-5]\d)(?::[0-5]\d)?(?!\d)|\.([0-5]\d)(?![.\d]?\d|\s?(?:€|eur|\$|£|%|kr|zł|km))|\s?h\s?([0-5]\d)(?!\d)|\s?時\s?(?:([0-5]?\d)\s?分)?|(?=\s?(?:"# + mark + "|" + unit + #"|h(?![\p{L}\d]))))\s?(?:("# + mark + ")|(" + unit + #"|h(?![\p{L}\d])))?"#)

    private static let doors = #"einlass|türöffnung|saalöffnung|\bdoors?\b|admission|boarding|\bgate|ouverture|\bportes\b|apertura|puertas|cancelli|\bвход|двер|вхід|otwarcie|bramy|deuren|insläpp|dörr|kapunyit|ajtó|ovet|開場|入場|入场|开门|\bopen\b"#
    private static let ends = #"\bende\b|\bends?\b|\buntil\b|\bbis\b|ankunft|\ban\b|arriv|прибыт|приб\.|прибут|окончан|конец|кінець|\bfin\b|\bfine\b|przyjazd|aankomst|llegada|chegada|einde|koniec|konec|příjezd|érkez|ankomst|check-?out|abreise|終演|结束"#
    private static let starts = #"beginn?|start|\bshow|vorstellung|uhrzeit|\btime|depart|départ|abfahrt|abflug|отправл|вылет|відправл|начал|почат|kick-?off|anstoß|vertrek|aanvang|odjazd|wylot|salida|partenza|partida|saída|inicio|início|inizio|début|séance|odjezd|začát|indul|kezd|avgång|afgang|lähtö|alkaa|időpont|godz|\bkl\b|klo|開演|開始|开演|开始"#

    static func role(_ label: String) -> Role {
        func last(_ p: String) -> String.Index? {
            var at: String.Index?, from = label.startIndex
            while let r = label.range(of: p, options: [.regularExpression, .caseInsensitive], range: from..<label.endIndex) { at = r.lowerBound; from = r.upperBound > from ? r.upperBound : label.index(after: from); if from >= label.endIndex { break } }
            return at
        }
        // "Einlass ab 18:30" are the doors all the same.
        let d = last(doors), e = last(ends), s = last(starts)
        if let d, max(e ?? label.startIndex, s ?? label.startIndex) <= d || label[d...].count <= 24 && e == nil { return .doors }
        guard let best = [e, s].compactMap({ $0 }).max() else { return .none }
        return best == e ? .end : .start
    }

    private static func clocks(in line: String, at i: Int, above: String, days: [Day]) -> [Clock] {
        guard line.contains(where: \.isNumber) else { return [] }
        var out: [Clock] = [], marks: [String?] = []
        for m in clock.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
            func g(_ n: Int) -> String? { m.range(at: n).location == NSNotFound ? nil : Range(m.range(at: n), in: line).map { String(line[$0]).lowercased() } }
            guard let digits = Range(m.range(at: 2), in: line), let end = Range(m.range, in: line)?.upperBound, !days.contains(where: { $0.range.contains(digits.lowerBound) }), let hour = Int(line[digits]), hour < 25 else { continue }
            let before = String(line[..<digits.lowerBound].suffix(24)), sign = g(7) ?? g(1)
            // "19.30" is a price too: something near it has to say that it is an hour.
            if g(4) != nil, sign == nil, g(8) == nil, days.isEmpty, role(before) == .none, !has(before, #"\b(um|von|bis|at|om|klo?|kl|ore|alle|dalle|ob|od|do|o godz|в|о|с|ab)\b\.?\s*$|[-–]\s*$"#) { continue }
            // Money and measures: "$98:00", "12 h".
            if has(before, #"[€$£]\s?$"#) { continue }
            out.append(Clock(hour: hour, minute: Int(g(3) ?? g(4) ?? g(5) ?? g(6) ?? "") ?? 0, line: i, range: digits.lowerBound..<end))
            marks.append(sign)
        }
        guard !out.isEmpty else { return [] }
        func afternoon(_ s: String?) -> Bool? {
            guard let s = s?.replacingOccurrences(of: " ", with: "") else { return nil }
            if ["p", "μ", "下", "晚"].contains(where: s.hasPrefix) || s == "午後" || s == "du." || s == "ös" { return true }
            return false
        }
        for n in out.indices {
            // "7 – 9 PM": the first takes the mark of the second, unless that puts it behind it.
            var pm = afternoon(marks[n])
            if pm == nil, n + 1 < out.count, let next = afternoon(marks[n + 1]), isRange(line[out[n].range.upperBound..<out[n + 1].range.lowerBound]) { pm = next && out[n].hour <= out[n + 1].hour % 12 ? true : next ? nil : false }
            if let pm { if pm, out[n].hour < 12 { out[n].hour += 12 } else if !pm, out[n].hour == 12 { out[n].hour = 0 } }
            if out[n].hour == 24 { out[n].hour = 23; out[n].minute = 59 }
        }
        // "18:30 Einlass, 19:30 Beginn": there the words stand after the hours.
        let stops = days.map(\.range.upperBound) + out.map(\.range.upperBound)
        func before(_ n: Int) -> String { let at = out[n].range.lowerBound; return String(line[(stops.filter { $0 <= at }.max() ?? line.startIndex)..<at].suffix(40)) }
        func after(_ n: Int) -> String {
            let at = out[n].range.upperBound
            return String(line[at..<((days.map(\.range.lowerBound) + out.map(\.range.lowerBound)).filter { $0 >= at }.min() ?? line.endIndex)].prefix(30))
        }
        let behind = role(before(0)) == .none && !(out.count > 1 && isRange(line[out[0].range.upperBound..<out[1].range.lowerBound])) && has(after(0), #"^\W{0,3}("# + doors + "|" + starts + "|" + ends + ")")
        for n in out.indices {
            var words = behind ? after(n) : before(n)
            if n == 0, !behind, days.isEmpty, !words.contains(where: \.isLetter), !above.contains(where: \.isNumber) { words = above }
            out[n].role = role(words)
        }
        var n = 0
        while n + 1 < out.count {
            if isRange(line[out[n].range.upperBound..<out[n + 1].range.lowerBound]) {
                out[n].until = (out[n + 1].hour, out[n + 1].minute)
                out.remove(at: n + 1)
            }
            n += 1
        }
        return out
    }

    private static func isRange(_ between: Substring) -> Bool {
        has(String(between), #"^\s*(uhr|h|uur)?\s*([-–—]|to|until|till|bis|und|and|до|à|a|al|alle|do|tot|til|till|\+)\s*(um|las|kl\.?)?\s*$"#)
    }

    // MARK: What is on a day

    struct Time {
        var start: Date, end: Date?, allDay = false
    }

    static func on(_ day: Date, _ hour: Int, _ minute: Int) -> Date { Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day }

    /// The hours that belong to a day: beside it, then on the lines under it as far as the next day, then on the one above it.
    func hours(of n: Int, reach: Int) -> [Clock] {
        let day = days[n], next = n + 1 < days.count ? days[n + 1] : nil
        let beside = clocks.filter { c in
            c.line == day.line && c.range.lowerBound >= day.range.upperBound && (next?.line != day.line || c.range.lowerBound < next!.range.lowerBound)
                && lines[day.line].distance(from: day.range.upperBound, to: c.range.lowerBound) <= 90
        }
        let end = min(next?.line ?? Int.max, day.line + reach + 1)
        let under = next?.line == day.line ? [] : clocks.filter { c in c.line > day.line && (c.line < end || c.line == next?.line && c.line <= day.line + reach && c.range.upperBound <= next!.range.lowerBound && role(of: next!) != .none) }
        if !(beside + under).isEmpty { return beside + under }
        let left = clocks.filter { $0.line == day.line && $0.range.upperBound <= day.range.lowerBound }
        if !left.isEmpty { return left }
        return reach > 0 && (n == 0 || days[n - 1].line < day.line - 1) ? clocks.filter { $0.line == day.line - 1 } : []
    }

    private func role(of day: Day) -> Role { Self.role(day.label) }

    /// When it begins, of the hours of one day: the hour called so, else the first that is not the doors or the end.
    static func time(on day: Date, _ hours: [Clock], twoAreFromTo: Bool) -> Time? {
        guard let begin = hours.first(where: { $0.role == .start }) ?? hours.first(where: { $0.role == .none }) ?? hours.first(where: { $0.role == .doors }) else { return nil }
        let start = on(day, begin.hour, begin.minute)
        var end = begin.until.map { on(day, $0.hour, $0.minute) }
        if end == nil, let last = hours.last(where: { $0.role == .end }) { end = on(day, last.hour, last.minute) }
        if end == nil, twoAreFromTo, let last = hours.last(where: { $0.role == .none && $0.line > begin.line }) { end = on(day, last.hour, last.minute) }
        // Past midnight.
        if let e = end, e <= start { end = Calendar.current.date(byAdding: .day, value: 1, to: e) }
        return Time(start: start, end: end)
    }
}

extension MailEvents {
    // MARK: Everything the words say

    /// The events the words of a letter speak of, the first one first: a booking may be there and back.
    static func inWords(subject: String, body: String, sent: Date) -> [DetectedEvent] {
        let body = Gist.answerAlone(subject: subject, body)
        let text = withoutFooter(String(body.prefix(12_000)))
        let parcel = LetterDays.has(subject, #"paket|parcel|package|sendung|посылк|курьер|colis|pacco|paquete|paczk|pakket"#)
        if !parcel, isBooking(subject + "\n" + text) {
            let booked = booked(subject: subject, body: text, sent: sent)
            if let booked { return booked }
        }
        return fromText(subject: subject, body: body, sent: sent).map { [$0] } ?? []
    }

    private static let tripWords = #"bahn|fahrkarte|hinfahrt|\bflug|flight|boarding|\btrains?\b|\bzug\b|gleis|abfahrt|abflug|departure|\bbus|coach|ferry|fähre|поезд|поїзд|рейс|вагон|вылет|отправлени|потяг|автобус|autobus|\bvols?\b|voyage|\btgv\b|embarquement|treno|\bvolo\b|binario|vuelo|\btren\b|andén|pociąg|\blot\b|peron|trein|vlucht|spoor|\btåg|\btog\b|\bfly\b|flyg|juna|lento|vlak|vonat|járat|comboio|\bvoo\b"#
    private static let stayWords = #"hotel|hostel|pension\b|zimmer|\brooms?\b|\bnights?\b|nächte|übernacht|unterkunft|apartment|ferienwohnung|отел|гостиниц|номер|ноч|готел|chambre|\bnuits?\b|habitaci|noches|camera|notti|pokój|pokoj|noclegi|kamer|nacht"#
    private static let comeWords = #"check-?in|anreise|\barriv|заезд|заїзд|arrivée|llegada|entrada|zameldow|przyjazd|aankomst|ankomst|příjezd|érkezés"#
    private static let goWords = #"check-?out|abreise|\bdepart|выезд|виїзд|départ|salida|partenza|wymeldow|wyjazd|vertrek|avresa|odjezd|távozás"#
    private static let doneWords = #"bestell|\border|buchung|bestätig|confirm|\bbooked|\byour (e-?)?tickets?\b|\bihre? (tickets?|karten|fahrkarte)|deine? tickets?|you['’]re going|заказ|ваш\p{L}* (билет|бронь)|оформлен|réservation|vos billets|tus entradas|reserva|i tuoi biglietti|prenotazione|twoje bilety|zamówieni|rezerwacj"#

    /// Something the person has booked: tickets, a table, a room, a visit to the doctor. Not what is offered to
    /// them ("Tickets on sale now") and not a support ticket.
    static func isBooked(_ text: String) -> Bool {
        (isBooking(text) || LetterDays.has(text, visitWords)) && (LetterDays.has(text, boughtWords) || !LetterDays.has(text, offerWords))
    }

    /// "Appointment confirmed" says nothing in a calendar: with whom it is does. The word is the letter's own. Nil when
    /// the title names more than that, or the sender has no name.
    static func visitTitle(_ title: String, subject: String, text: String, from: String) -> String? {
        let who = from.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        guard who.count > 2, !who.contains("@"), LetterDays.has(subject + "\n" + text, visitWords) else { return nil }
        let rest = title.replacingOccurrences(of: visitPlain, with: " ", options: [.regularExpression, .caseInsensitive])
        guard !rest.contains(where: \.isLetter),
              let word = visitNames.first(where: { LetterDays.has(title + "\n" + subject + "\n" + text, $0.0) })?.1 else { return nil }
        return "\(word): \(who)"
    }

    private static let visitPlain = #"(?<!\p{L})(your|the|is|has been|appointments?|confirmed|confirmation|reminder|for|of|on|with|ihr(e|en|em|er)?|dein(e|en|em|er)?|termin(bestätigung|erinnerung|e|s)?|bestätig(t|ung)|erinnerung|an|am|ist|der|den|ваш(а|у|е|ей)?|вы|о|к|на|при[её]ме?|врачу|запис(ь|и|ан|ана|аны)|подтвержд(ена|ение|ена)|напоминание|ви|до|лікаря|запис(у|ані)?|підтвердж(ено|ення)|нагадування|про|votre|rappel|de|rendez-vous|confirm(é|ée|ation|ado|ada|ação|ación)|du|tu|su|la|cita|recordatorio|il|tuo|suo|appuntamento|conferma(to)?|promemoria|a|sua|consulta|marcação|lembrete|da|twoja|wizyt(a|y|ę)|potwierdz(enie|ona)|przypomnienie|je|uw|afspraak|bevestig(d|ing)|herinnering)(?!\p{L})"#
    private static let visitNames = [("appointment", "Appointment"), ("termin", "Termin"), ("запис(ь|и|ан)", "Запись"), ("запис", "Запис"), ("rendez-vous", "Rendez-vous"), (#"\bcita\b"#, "Cita"),
                                     ("appuntamento", "Appuntamento"), ("consulta", "Consulta"), ("wizyt", "Wizyta"), ("afspraak", "Afspraak")]

    /// Said only of what is bought already: the advertisement under such a letter changes nothing.
    static let boughtWords = #"(bestell|buchungs|auftrags|reservierungs|vorgangs)-?(nummer|nr|code|bestätigung)|(order|booking|reservation|confirmation) ?(number|no\b|nr|#|id|reference|ref|code|confirm)|(is|are|has been|have been) (confirmed|booked)|thank(s| you) for your (order|purchase|booking)|danke? für (ihre|deine) (bestellung|buchung|reservierung)|"#
        + #"номер (заказа|брони|бронирования|замовлення)|(заказ|замовлення) (№|#|оформлен|оплачен|сплачен)|спасибо за (заказ|покупку)|дякуємо за (замовлення|покупку)|num[ée]ro de (commande|réservation|pedido|reserva)|merci pour votre (commande|achat|réservation)|gracias por (tu|su) (compra|pedido|reserva)|numero (d['’]ordine|di prenotazione|ordine)|grazie per (il tuo|l['’])|"#
        + #"número (da|de) (encomenda|reserva)|obrigad[oa] pela (sua )?(compra|reserva)|numer (zamówienia|rezerwacji)|dziękujemy za (zakup|zamówienie|rezerwację)|(bestel|boekings|reserverings)nummer|bedankt voor je|(ordre|order|booknings|boknings)nummer|tilausnumero|varausnumero|číslo (objednávky|rezerv)|děkujeme za|ďakujeme za|broj (narudžbe|rezervacije)|številka (naročila|rezervacije)|(rendelés|foglalási) ?szám|"#
        + #"număr(ul)? (comenzii|rezervării)|номер на (поръчка|резервация)|užsakymo n|pasūtījuma n|tellimuse n|αριθμός (παραγγελίας|κράτησης)|予約番号|注文番号|予約完了|订单(号|编号)"#

    private static let visitWords = #"termin(bestätigung|erinnerung)|(ihr|dein)(en|em)? termin\b|\byour appointment|appointment (is )?(confirmed|reminder)|(вы записаны|ваша запись|запись подтвержд|напомина\p{L}+ о (записи|при[её]ме))|(ви записані|ваш запис|запис підтвердж)|(votre|rappel de) rendez-vous|(tu|su) cita\b|(il tuo|il suo) appuntamento|(a sua|sua) (consulta|marcação)|(twoja|przypomnienie o) wizy|je afspraak|uw afspraak|din tid\b|(vaše|vaša|vaš) (objednávk\p{L}* k|termín|termin|pregled)|ajanvarau|időpontja|programarea (ta|dvs)|予約のお知らせ|预约(成功|提醒)"#
    private static let offerWords = #"on sale (now|from|soon|today)|now on sale|(get|grab|buy|book|secure|reserve) (your |the |a )?(tickets?|seats?|places?|spots?|passes?|table)( now| today| here|!)|book (now|today|your stay)|early[- ]bird|presale|pre-sale|\b\d{1,2} ?% (off|rabatt|günstiger)|last chance|limited (offer|time)|tickets? (from|ab|starting at|dès|desde|da|vanaf|från|fra|od|от|від) ?[€$£]?\d|vorverkauf|jetzt (tickets?|karten|buchen|sichern|bestellen|reservieren)|tickets? (jetzt )?(sichern|kaufen|erhältlich)|(sichern|sichere) (sie sich|dir)|noch karten|restkarten|"#
        + #"(купите|покупайте|успейте|забронируйте|бронируйте|приобре(тите|сти)|спешите|билеты (уже )?в продаже|старт продаж|скидк)|(купуйте|встигніть|придбайте|забронюйте|квитки (вже )?у продажу|знижк)|réservez|achetez|en vente|à partir de \d|compra (tus|ya)|reserva (ya|ahora|tu)|a la venta|entradas desde|acquista|prenota (ora|subito|il tuo)|in vendita|compre já|à venda|reserve já|kup (bilet|teraz)|w sprzedaży|zarezerwuj|boek nu|koop (je|nu)|te koop|köp (dina )?biljett|boka nu|till salu|køb (dine )?billet|bestil nu|osta (liput|piletid)|varaa nyt|myynnissä|müügil|"#
        + #"kup(te|te si)? (vstupenky|lístky)|v prodeji|v predaji|rezervujte|kupi(te)? (ulaznice|vstopnice|karte)|u prodaji|v prodaji|rezerviraj|vásárol(j|jon)|kapható|foglalj|cumpăr(ă|ați)|la vânzare|rezerv(ă|ați) acum|купете|в продажба|pirkite|parduodami|pērc(iet)?|pārdošanā|αγοράστε|σε πώληση|κλείστε|ceannaigh|ar díol|ixtri|għall-bejgħ|発売|立即(购买|预订)|开售|unsere (nächsten )?veranstaltungen|upcoming (shows|events)|support ticket|helpdesk|\bsla\b"#

    static func isCalledOff(subject: String, _ text: String) -> Bool {
        let off = #"\babgesagt|fällt (leider )?aus\b|entfällt|\bcancel+ed\b|отмен[её]н|скасован|annulé|cancelad[oa]|annullat|odwołan|geannuleerd|zrušen|inställ|aflyst|avlyst|peruttu"#
        return LetterDays.has(subject, off) || LetterDays.has(text, #"(veranstaltung|event|show|konzert|concert|termin|appointment|reservation|booking|flight|flug|zug|train|buchung|reservierung|мероприятие|концерт|спектакль|рейс|поезд)\b[^.\n]{0,40}("# + off + ")")
    }

    /// Nil when the letter names no day: then "tonight" and the like are looked for.
    private static func booked(subject: String, body: String, sent: Date) -> [DetectedEvent]? {
        let read = LetterDays(body, sent: sent), lines = read.lines, cal = Calendar.current
        let text = subject + "\n" + body, today = cal.startOfDay(for: .now)
        guard !read.days.isEmpty else { return nil }
        var good = read.days.indices.filter { i in
            let d = read.days[i]
            return !LetterDays.isAboutTheOrder(d.label) && (d.closes || !LetterDays.isDeadline(d.label)) && d.date < Date.now.addingTimeInterval(2 * 365 * 86400)
        }
        // Moved from one day to another: only the new one counts.
        let moved = LetterDays.has(text, #"verlegt|verlegung|verschoben|\bmoved\b|reschedul|postponed|new date|перенес|перенос|reporté|spostat|rinviat|aplazad|przełożon|verplaatst"#)
        let to = moved ? good.filter { LetterDays.has(read.days[$0].label, #"\b(auf|to|на|au|al|na|naar)( den| the)?\s*(\p{L}{2,12}\.?,?)?\s*$|\b(neue[rs]?|new|нов\p{L}+|nouvelle|nuev[ao]|nuova|now[aey]|nieuwe)\b"#) } : []
        if !to.isEmpty { good = to }
        // Said in the subject, or of the event itself; "free cancellation" is no such thing.
        let cancelled = isCalledOff(subject: subject, text)
        func make(_ title: String?, _ names: [String], _ t: LetterDays.Time, _ place: String, _ day: LetterDays.Day, length: TimeInterval) -> DetectedEvent {
            let name = title ?? names.first ?? cleanSubject(subject)
            return DetectedEvent(source: .text, title: name.isEmpty ? String(localized: "Событие из письма") : name, start: t.start, end: t.end ?? t.start.addingTimeInterval(length), allDay: t.allDay,
                                 location: place == name ? "" : place, notes: "", organizer: "", cancelled: cancelled, repeatFrequency: nil, repeatInterval: 1, evidence: day.said,
                                 names: title.map { [$0] } ?? names, url: meetingLink(in: body) ?? "")
        }
        func after(_ d: Date, _ n: Int) -> Date { cal.date(byAdding: .day, value: n, to: d) ?? d }

        // A room: from the day of coming to the day of going.
        if LetterDays.has(text, stayWords), let come = good.first(where: { LetterDays.has(read.days[$0].label, comeWords) }),
           let go = read.days.indices.first(where: { $0 > come && LetterDays.has(read.days[$0].label, goWords) }), read.days[go].date > read.days[come].date {
            guard read.days[go].date >= today else { return [] }
            let day = read.days[come]
            let names = bookedNames(subject: subject, lines: lines, at: day.line, before: day.range.lowerBound)
            let house = names.first { LetterDays.has($0, stayWords) } ?? lines.first { LetterDays.has($0, #"\b(hotel|hostel|pension|resort|\binn\b|отель|гостиница|готель)\b"#) && named($0) != nil }
            return [make(house, names, .init(start: day.date, end: after(read.days[go].date, 1), allDay: true), bookedPlace(lines: lines, at: nil, not: names), day, length: 0)]
        }

        let trip = LetterDays.has(text, tripWords), routes = routes(lines, trip: trip)
        var out: [DetectedEvent] = [], used: Set<Int> = [], days: Set<Date> = []
        var floor = 0, back: Int?
        for (k, i) in good.enumerated() {
            let day = read.days[i]
            if day.line == back { continue }
            // Where the one before ends: arrival on the next day, the last day of a festival.
            if day.closes || k > 0 && LetterDays.role(day.label) == .end { continue }
            let nextOwn = good.dropFirst(k + 1).first.map { read.days[$0] }
            let hours = read.hours(of: i, reach: 8)
            // The day may be named again in the small print, with nothing beside it.
            if hours.isEmpty, good.contains(where: { $0 != i && !read.hours(of: $0, reach: 8).isEmpty && (trip || read.days[$0].date == day.date) }) { continue }
            var t = LetterDays.time(on: day.date, hours, twoAreFromTo: trip) ?? .init(start: day.date, end: after(day.last ?? day.date, 1), allDay: true)
            // "Leipzig Hbf 14.01. an 11:18": the other end of the way, with the day said again.
            if trip, !t.allDay, t.end == nil, let nextOwn, let c = read.hours(of: good[k + 1], reach: 0).first, c.role == .end {
                let end = LetterDays.on(nextOwn.date, c.hour, c.minute)
                if end > t.start { t.end = end }
            }
            if let nextOwn, nextOwn.date > day.date || trip {
                if nextOwn.closes, t.allDay { t.end = after(nextOwn.date, 1) }
                if !nextOwn.closes, LetterDays.role(nextOwn.label) == .end, !t.allDay, let c = read.hours(of: good[k + 1], reach: 2).first {
                    let end = LetterDays.on(nextOwn.date, c.hour, c.minute)
                    if end > t.start { t.end = end }
                }
            }
            if !t.allDay, day.last == nil, let e = t.end, e.timeIntervalSince(t.start) > 36 * 3600 { t.end = nil }
            // A car, a bicycle: taken here and given back there.
            if routes.isEmpty, let nextOwn, LetterDays.has(nextOwn.label, #"\breturn\b|drop-?off|rückgabe|возврат|restitution|devolución|riconsegna|zwrot"#), LetterDays.has(day.label, #"pick-?up|abholung|получени|retrait|recogida|ritiro|odbiór"#), !t.allDay {
                t.end = read.hours(of: good[k + 1], reach: 2).first.map { LetterDays.on(nextOwn.date, $0.hour, $0.minute) } ?? after(nextOwn.date, 1)
                back = nextOwn.line
            }
            guard (t.end ?? t.start.addingTimeInterval(3600)) > .now else { continue }

            if !routes.isEmpty {
                let stop = nextOwn?.line ?? lines.count
                let near = routes.indices.filter { !used.contains($0) }
                guard let r = near.first(where: { routes[$0].line >= day.line && routes[$0].line < max(stop, day.line + 1) }) ?? near.last(where: { routes[$0].line < day.line }) ?? near.first else { continue }
                used.insert(r)
                out.append(make(routes[r].from + " → " + routes[r].to, [], t, routes[r].from, day, length: 3600))
            } else {
                let names = bookedNames(subject: subject, lines: lines, at: day.line, before: day.range.lowerBound, from: floor)
                // A day without an hour and without a name is no event yet.
                if t.allDay, names.isEmpty { continue }
                // The same thing once more, or another evening of a letter that sells and does not confirm.
                if let first = out.first, !LetterDays.has(text, doneWords) || names.isEmpty || first.names.first == names.first { days.insert(day.date); continue }
                out.append(make(nil, names, t, bookedPlace(lines: lines, at: day.line, not: names), day, length: 7200))
            }
            days.insert(day.date)
            floor = max(day.line, hours.map(\.line).max() ?? 0) + 1
        }
        // A list of evenings on sale is nobody's booking.
        if days.count >= 4, routes.isEmpty, !LetterDays.has(text, doneWords) { return [] }
        if out.isEmpty, good.isEmpty { return LetterDays.has(text, #"\b(today|tonight|tomorrow|heute|morgen|сегодня|завтра|сьогодні|demain|aujourd|domani|oggi|hoy|mañana)\b"#) ? nil : [] }
        return Array(out.sorted { $0.start < $1.start }.prefix(3))
    }

    // MARK: From where to where

    private struct Route { var from: String, to: String, line: Int }

    private static func routes(_ lines: [String], trip: Bool) -> [Route] {
        func stop(_ s: some StringProtocol) -> String? {
            var t = String(s).replacingOccurrences(of: #"^.{0,24}:\s+"#, with: "", options: .regularExpression)
            // The train's or the flight's number, and the word before it.
            t = t.replacingOccurrences(of: #"^(?:\p{L}{3,10}\.?\s+)?(?:\p{Lu}{1,3}\s?)?\d{2,5}\p{L}?,?\s+"#, with: "", options: .regularExpression)
            t = t.replacingOccurrences(of: #"[,(]?\s*(\b(am|on)\s+\S*\d|\d{1,2}[.:]\d{2}).*$"#, with: "", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: " ,;*"))
            guard (2...45).contains(t.count), let c = t.first, c.isUppercase || c == "(" || c.unicodeScalars.first!.value > 0x2E80, t.split(separator: " ").count <= 6, t.filter(\.isNumber).count <= 2 else { return nil }
            return t
        }
        var out: [Route] = []
        for (i, line) in lines.enumerated() where line.count <= 110 {
            if let r = line.range(of: #"\s*(→|➔|➜|➝|➞|⟶|⇒|►|▸|✈\x{FE0F}?|-+>|=>)\s*"#, options: .regularExpression), let a = stop(line[..<r.lowerBound]), let b = stop(line[r.upperBound...]) {
                out.append(Route(from: a, to: b, line: i))
            } else if trip, let r = line.range(of: #"\s+[-–—]\s+"#, options: .regularExpression), line[r.upperBound...].range(of: #"\s+[-–—]\s+"#, options: .regularExpression) == nil,
                      let a = stop(line[..<r.lowerBound]), let b = stop(line[r.upperBound...]), !LetterDays.has(line, #"\d{1,2}:\d{2}"#), named(b) != nil {
                out.append(Route(from: a, to: b, line: i))
            } else if trip, let r = line.range(of: #"^(von|from|de|départ de|da|od|z|из|откуда|звідки|van|desde|origen|origin|skąd|från|fra|departure airport|abflughafen)\s*:\s*"#, options: [.regularExpression, .caseInsensitive]), let a = stop(line[r.upperBound...]) {
                for j in (i + 1)..<max(i + 1, min(i + 5, lines.count)) {
                    guard let q = lines[j].range(of: #"^(nach|to|à|a|do|в|куда|куди|naar|hasta|destino|destination|dokąd|till?|arrival airport|zielflughafen)\s*:\s*"#, options: [.regularExpression, .caseInsensitive]),
                          let b = stop(lines[j][q.upperBound...]) else { continue }
                    out.append(Route(from: a, to: b, line: i))
                    break
                }
            }
        }
        // The same way named twice in a heading and under it.
        return out.enumerated().filter { n, r in !out[..<n].contains { $0.from == r.from && $0.to == r.to } }.map(\.element)
    }
}
