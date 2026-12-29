import Foundation

/// What a letter about an event says beyond a date: the facts it carries for machines, the name of a
/// show on a booking, and whether the calendar already has it.
extension MailEvents {
    // MARK: Facts for machines

    /// The reservations and events a letter states in its hidden `application/ld+json` part: exact, like a calendar file.
    static func markup(html: String) -> [DetectedEvent] {
        guard html.range(of: "ld+json", options: .caseInsensitive) != nil,
              let re = try? NSRegularExpression(pattern: #"<script[^>]*ld\+json[^>]*>([\s\S]*?)</script>"#, options: .caseInsensitive) else { return [] }
        var out: [DetectedEvent] = []
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)).prefix(10) {
            guard let r = Range(m.range(at: 1), in: html) else { continue }
            let raw = html[r].replacingOccurrences(of: #"<!--|-->|<!\[CDATA\[|\]\]>"#, with: "", options: .regularExpression)
            guard let json = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) else { continue }
            for thing in things(json) {
                // Several tickets for one evening are one event.
                if let e = event(thing), !out.contains(where: { $0.title == e.title && $0.start == e.start }) { out.append(e) }
            }
        }
        return out
    }

    private static func things(_ json: Any) -> [[String: Any]] {
        if let list = json as? [Any] { return list.flatMap(things) }
        guard let one = json as? [String: Any] else { return [] }
        if let graph = one["@graph"] { return things(graph) }
        // Several legs of one journey, each a reservation of its own.
        if let legs = one["subReservation"] as? [Any], !legs.isEmpty { return things(legs) }
        return [one]
    }

    private static func event(_ t: [String: Any]) -> DetectedEvent? {
        func type(_ d: [String: Any]) -> String {
            let raw = d["@type"] as? String ?? (d["@type"] as? [String])?.first ?? ""
            return raw.split(separator: "/").last.map(String.init) ?? raw
        }
        func name(_ v: Any?) -> String {
            let s = v as? String ?? (v as? [String: Any])?["name"] as? String ?? ((v as? [Any])?.first as? [String: Any])?["name"] as? String ?? ""
            return plain(html: s).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func place(_ v: Any?) -> String {
            guard let d = v as? [String: Any] ?? (v as? [Any])?.first as? [String: Any] else { return name(v) }
            var parts = [name(d)]
            if let a = d["address"] as? [String: Any] {
                parts.append(name(a["streetAddress"]))
                parts.append([name(a["postalCode"]), name(a["addressLocality"])].filter { !$0.isEmpty }.joined(separator: " "))
            } else { parts.append(name(d["address"])) }
            return parts.filter { !$0.isEmpty }.joined(separator: ", ")
        }
        func date(_ v: Any?) -> (Date, Bool)? {
            guard let s = v as? String, !s.isEmpty else { return nil }
            if let d = WalletTicket.date(s) { return (d, false) }
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            for (format, whole) in [("yyyy-MM-dd'T'HH:mm:ss", false), ("yyyy-MM-dd'T'HH:mm", false), ("yyyy-MM-dd", true)] {
                f.dateFormat = format
                if let d = f.date(from: s) { return (d, whole) }
            }
            return nil
        }

        let kind = type(t), of = t["reservationFor"] as? [String: Any] ?? (t["reservationFor"] as? [Any])?.first as? [String: Any] ?? [:]
        var title = "", where_ = "", start: (Date, Bool)?, end: (Date, Bool)?, length: TimeInterval = 7200
        switch kind {
        case "FlightReservation":
            func code(_ k: String) -> String { let a = of[k] as? [String: Any] ?? [:]; return name(a["iataCode"]).isEmpty ? name(a) : name(a["iataCode"]) }
            let number = name(of["flightNumber"]), line = name((of["airline"] as? [String: Any])?["iataCode"])
            title = (number.hasPrefix(line) ? number : line + number) + " " + code("departureAirport") + " → " + code("arrivalAirport")
            where_ = name(of["departureAirport"]); start = date(of["departureTime"]); end = date(of["arrivalTime"]); length = 3600
        case "TrainReservation", "BusReservation":
            let bus = kind.hasPrefix("Bus"), from = name(of[bus ? "departureBusStop" : "departureStation"]), to = name(of[bus ? "arrivalBusStop" : "arrivalStation"])
            title = [name(of[bus ? "busNumber" : "trainNumber"]), from + " → " + to].filter { !$0.isEmpty }.joined(separator: " ")
            where_ = from; start = date(of["departureTime"]); end = date(of["arrivalTime"]); length = 3600
        case "FoodEstablishmentReservation":
            title = name(of); where_ = place(of); start = date(t["startTime"]); end = date(t["endTime"])
        case "LodgingReservation":
            // The nights: from the day of coming to the day of going, whole.
            guard let come = date(t["checkinTime"] ?? t["checkinDate"]), let go = date(t["checkoutTime"] ?? t["checkoutDate"]) else { return nil }
            title = name(of); where_ = place(of); start = (Calendar.current.startOfDay(for: come.0), true); end = (Calendar.current.startOfDay(for: go.0), true)
        case _ where kind == "EventReservation" || kind == "Event" || kind.hasSuffix("Event"):
            let e = kind == "EventReservation" ? of : t
            title = name(e); where_ = place(e["location"]); start = date(e["startDate"]); end = date(e["endDate"])
        default: return nil
        }
        title = title.trimmingCharacters(in: .whitespaces)
        guard title.contains(where: \.isLetter), let (s, whole) = start else { return nil }
        var stop = end?.0 ?? s
        if whole { stop = Calendar.current.date(byAdding: .day, value: 1, to: max(stop, s)) ?? s } else if stop <= s { stop = s.addingTimeInterval(length) }
        let state = (t["reservationStatus"] as? String ?? t["eventStatus"] as? String ?? "").lowercased()
        return DetectedEvent(source: .ticket, title: title, start: s, end: stop, allDay: whole, location: where_ == title ? "" : where_, notes: "", organizer: "",
                             cancelled: state.contains("cancel"), repeatFrequency: nil, repeatInterval: 1, evidence: "")
    }

    // MARK: Bookings

    /// Tickets, a table, a room: such a letter is about one thing with a name of its own. ("Ticket #41" is a help desk.)
    static func isBooking(_ text: String) -> Bool {
        LetterDays.has(text, #"\b(?:tages|saison|museums)karte|\be?-?tickets?\b(?!\s*(?:#|id|nr|no))|"# + bookingWords)
            // An order with a line for the event in it.
            || LetterDays.has(text, #"(?m)^\s*(veranstaltung|event|vorstellung|konzert|show|performance|мероприятие|спектакль|концерт|подія|вистава|événement|spectacle|evento|espectáculo|spettacolo|wydarzenie|voorstelling|evenement|evenemang)\s*[:：]"#) && LetterDays.has(text, boughtWords)
    }

    /// Subjects worth reading the letter for: an order may be anything, also tickets.
    static let orderWords = #"bestell|\border|auftrag|verschoben|verlegt|abgesagt|cancel|resched|postpone|\bmoved\b|заказ|перен[её]с|перенос|отмен|замовлен|скасован|commande|annul|report[ée]|pedido|cancela|aplazad|ordine|rinviat|zamówien|odwołan|przełożon|bestelling|geannuleerd|verplaatst|encomenda|objednávk|zrušen|beställning|inställ|ordre|aflyst|tilau|peru|narudžb|naročil|rendelés|comand|поръчк|užsakym|pasūtīj|tellimu|παραγγελ|ordú|ordni|注文|订单"#

    /// Tickets, tables and rooms in the languages of the app (the English "ticket" is looked at apart).
    static let bookingWords = #"(?:eintritts|fahr|bord|flug|konzert|theater|kino|opern?|sitzplatz)karte|\breserviert\b|\breserved\b|\bregist(?:ered|ration)\b|you['’]re going|\border for\b|bestellung für|\b(?:mobil|online|fest|konzert|festival|bus|bahn)\p{L}*ticket|\bkarten\b|buchung|reservierung|\bbooking|reservation|boarding pass|réservation|\bbillets?\b|\bbillett?er|\bentradas?\b|\breserva\b|"#
        + #"bigliett|prenotazion|\b(?:tus|sus) entradas|\bbilet|rezerwacj|vstupenk|jízdenk|\blístk|rezervac|rezerváci|biljett|bokning|\bliput?\b|\blippu|varaus|\bpilet|bilietai|biļete|bilhete|ingressos?\b|ulaznic|vstopnic|\bjegy|foglalás|kaartjes|\breservering|ticéid|"#
        + #"билет|бронир|бронь|квит(?:к|ок)|εισιτήρι|κράτηση|チケット|予約|门票|門票|车票|机票|预订|订单"#

    /// The name of what was booked, as the letter writes it: after "Event:", in quotes in the subject,
    /// or above the date, where the name comes first and "ballet by …" under it. The likeliest first; empty when
    /// no line looks like a name.
    static func bookedNames(subject: String, body: String, said: String) -> [String] {
        let lines = LetterDays(body, sent: .now).lines
        let first = said.split(whereSeparator: { $0.isNewline || $0 == "·" }).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let at = first.isEmpty ? nil : lines.firstIndex { $0.contains(first) }
        return bookedNames(subject: subject, lines: lines, at: at, before: at.flatMap { lines[$0].range(of: first)?.lowerBound })
    }

    /// `at`: the line of the day, `before`: where the day stands on it, `from`: the first line that is not about another day.
    static func bookedNames(subject: String, lines: [String], at: Int?, before: String.Index?, from: Int = 0) -> [String] {
        for (i, line) in lines.enumerated().dropFirst(from) {
            guard let r = line.range(of: #"^(veranstaltung|event|title|titel|show|vorstellung|konzert|film|movie|restaurant|hotel|unterkunft|property|was|what|artist|artiste|künstler|мероприятие|событие|спектакль|концерт|фильм|ресторан|отель|подія|вистава|événement|spectacle|evento|espectáculo|película|spettacolo|wydarzenie|seans|evenement|voorstelling|evenemang|esemény|előadás|公演名|公演|イベント名?|演出|名称|活动)\s*[:：]\s*"#,
                                     options: [.regularExpression, .caseInsensitive]) else { continue }
            let rest = String(line[r.upperBound...])
            if let name = named(rest.isEmpty && i + 1 < lines.count ? lines[i + 1] : rest) { return [name] }
        }
        if from == 0, let r = subject.range(of: #"[‘"„“«»]([^"“”„«»]{3,70})["“”»«]"#, options: .regularExpression),
           let name = named(subject[r].trimmingCharacters(in: CharacterSet(charactersIn: "‘\"„“”«»"))) { return [name] }
        var names: [String] = []
        if let at, lines.indices.contains(at) {
            // "Ihr Ticket: Der Nussknacker, Fr. 26.12.2026, 19:30 Uhr" on one line.
            if let before {
                var own = String(lines[at][..<before]).replacingOccurrences(of: #"[\s,;·•(–—|-]*(\p{L}{2,12}\.?,?)?[\s,;·•(–—|-]*$"#, with: "", options: .regularExpression)
                if let r = own.range(of: #".*[:!?]\s+"#, options: .regularExpression) { own.removeSubrange(r) }
                if let name = booked(in: own) { return [name] }
                if own.count >= 6, !LetterDays.has(own, #"\s(wird|ist|sind|findet|wurde|is|are|will|takes|has|was|состоится|пройд[её]т|перенес[её]н\p{L}*|est|aura|sarà|será|odbędzie)$"#), let name = named(own) { return [name] }
            }
            for line in lines[max(from, at - 5)..<max(from, at)].reversed() {
                if let name = named(line) { names.insert(name, at: 0) } else if !names.isEmpty { break }
            }
            // "Enjoy the show!" is said to the person; a name may end so too, when there is no other.
            if names.contains(where: { !$0.hasSuffix("!") }) { names.removeAll { $0.hasSuffix("!") } }
        }
        // The one the subject speaks of is the name.
        let known = names.filter { let w = words(of: $0, in: subject, plainToo: false); return w.all > 0 && w.known * 2 > w.all }
        if from == 0, known.isEmpty, let told = inSubject(subject, lines: lines) { return [told] + names.filter { $0 != told } }
        return known + names.filter { !known.contains($0) }
    }

    /// The name in a sentence about a booking: "your reservation for 4 people at Villa Verde on Thursday".
    private static func booked(in sentence: String) -> String? {
        let what = #"(?:tickets?|\p{L}*karten|billets?|entradas?|biglietti|bilety|bilet|билет\p{L}*|квитк\p{L}*|order|bestellung|reservation|reservierung|booking|buchung|table|tisch|tavolo|mesa|réservation|prenotazione|reserva|rezerwacja|kaartjes|biljetter|billetter|бронирование|бронь)"#
        let into = #"(?:for|für|pour|para|per|na|на|at|bei|beim|im|in|chez|en|presso|da|в|у|do|voor|till|til)"#
        // The latest "for" or "at" with a name behind it: "for 4 people at …".
        guard let r = sentence.range(of: #"\b(?i:"# + what + #")\b[^:.!?]{0,40}?\s(?i:"# + into + #")\s+(?:(?:der|dem|den|the|la|le|il|el)\s+(?:(?i:unterkunft|show|konzert|concert|event|veranstaltung|restaurant)\s+)?)?(?=[\p{Lu}„“"«])"#, options: .regularExpression) else { return nil }
        let name = sentence[r.upperBound...]
            .replacingOccurrences(of: #"\s*(?:\b(?:is|are|has|have|was|ist|sind|wurde|est|sont|è|są|jest)\s+\p{Ll}.*|\b(?:on|am|um|le|il|el|dnia)\b(?:\s+(?:\p{L}+,?\s*)?\d.*|\s+\p{L}+,?\s*)?|подтвержд.*|bestätigt.*|confirmed.*|[–—|(!].*|\s-\s.*)$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " \"„“”«».,"))
        return name.first?.isUppercase == true ? named(name) : nil
    }

    /// "Your tickets for The Paper Moons are confirmed", "Ihre Buchung im Hotel Alpenblick", "Reservierung – Gasthaus Linde".
    private static func inSubject(_ subject: String, lines: [String]) -> String? {
        let clean = cleanSubject(subject)
        if let name = booked(in: clean) { return name }
        // A part of the subject that the letter repeats on a line of its own.
        for part in clean.components(separatedBy: CharacterSet(charactersIn: ":–—|")).flatMap({ $0.components(separatedBy: " - ") }) {
            guard let name = named(part) else { continue }
            if lines.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { return name }
        }
        return nil
    }

    private static func isDay(_ s: String) -> Bool {
        let months = monthWords.map { NSRegularExpression.escapedPattern(for: $0.0) }.joined(separator: "|")
        return s.range(of: #"\d{1,2}[./]\s?\d{1,2}[./]|\b\d{1,2}(\.|st|nd|rd|th)?\s+("# + months + ")|\\b(" + months + #")\p{L}*\.?\s+\d{1,2}\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Where it is: after "Venue:", or under the day and its hours, with the street when that follows.
    static func bookedPlace(lines: [String], at: Int?, not names: [String]) -> String {
        func street(_ i: Int) -> String {
            guard i < lines.count, (6...90).contains(lines[i].count), lines[i].contains(where: \.isNumber), lines[i].contains(where: \.isLetter),
                  let d = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.address.rawValue),
                  let m = d.firstMatch(in: lines[i], range: NSRange(lines[i].startIndex..., in: lines[i])), let r = Range(m.range, in: lines[i]), r.lowerBound == lines[i].startIndex else { return "" }
            return ", " + lines[i]
        }
        for (i, line) in lines.enumerated() {
            guard let r = line.range(of: #"^(ort|veranstaltungsort|spielort|spielstätte|adresse|address|venue|location|where|wo|kino|cinema|theater|theatre|место|место проведения|адрес|где|місце|адреса|де|lieu|lugar|luogo|miejsce|adres|adress|local|dove|dónde|où|plats|plaats|locatie|helyszín|místo|miesto|会場|場所|场馆|地点|地址)\s*[:：]\s*"#, options: [.regularExpression, .caseInsensitive]) else { continue }
            let rest = String(line[r.upperBound...]), own = !rest.isEmpty
            let place = own || i + 1 >= lines.count ? rest : lines[i + 1]
            if (3...120).contains(place.count), place.contains(where: \.isLetter) { return place + street(own ? i + 1 : i + 2) }
        }
        guard let at else { return "" }
        for i in (at + 1)..<max(at + 1, min(at + 5, lines.count)) {
            // The hours stand between the day and the place.
            if hasClockTime(lines[i]) || isDay(lines[i]) { continue }
            guard let place = named(lines[i]), !names.contains(place) else { return "" }
            return place + street(i + 1)
        }
        return ""
    }

    /// A line that can be a name: short, no sentence, no label, no greeting, no price or hour.
    static func named(_ line: String) -> String? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard (2...80).contains(t.count), t.filter(\.isLetter).count >= (t.unicodeScalars.contains { $0.value > 0x2E80 } ? 2 : 3), t.split(whereSeparator: \.isWhitespace).count <= 10,
              let last = t.last, !":.,;?。、：".contains(last) || t.hasSuffix("..."), t.first?.isLowercase != true, !hasClockTime(t), !isDay(t), !t.contains("@"), !t.contains("://") else { return nil }
        let not = #"^(gültig|valid|datum|date|termin|ort|venue|wann|when|wo|where|uhrzeit|zeit|time|einlass|beginn|preis|price|platz|seat|reihe|row|block|kategorie|anzahl|menge|summe|gesamt|total|hinfahrt|rückfahrt|check-?in|check-?out|anreise|abreise|abfahrt|ankunft|from|von|nach|gleis|personen|persons?|people|guests?|zimmer|screen|saal|sitz|to|an|cc|subject|betreff|sent|gesendet|fwd?|кому|тема|от|дата|место|время|цена|ряд)\b"#
            + #"|vielen dank|thank|danke|спасибо|hallo|hello|guten (tag|morgen|abend)|sehr geehrte|\bdear\b|liebe[rs]?\b|здравствуйте|уважаем|bonjour|merci|hola|gracias|ciao|grazie"#
            + #"|\b(ihre?|your|ваш[аие]?|deine?|votre|vos|su|sus|tu|tus)\b|bestell|auftrag|\border\b|buchung|booking|reservier|reservation|rechnung|invoice|zahl|payment|\bpaid\b|оплат|заказ|брон|билет|квитк"#
            + #"|eintrittskarte|\be?-?tickets?\b|^(table|tisch|tavolo|mesa|stolik|стол\p{L}*)\b.{0,8}\d|"# + bookingWords + #"|übersicht|details|zusammenfassung|summary|wallet|download|herunterladen|print|\bpdf\b|€|\$|£|\beur\b|\d{5,}"#
        return t.range(of: not, options: [.regularExpression, .caseInsensitive]) == nil ? t : nil
    }

    // MARK: Titles that stand up to the letter

    static func isPaid(_ text: String) -> Bool {
        text.range(of: #"(?<!noch nicht )(?<!nicht )(?<!un)bezahlt|zahlung(?: \p{L}+){0,3} (?:eingegangen|erhalten|erfolgt|erfolgreich)|zahlungseingang|(?:been|already|fully|you|amount) paid|\bpaid (?:in full|with|via)|payment (?:was |has been |is )?(?:received|confirmed|successful|complete)|(?<!не )(?<!не)оплачен|оплата (?:получена|прошла)|(?<!не )сплачен|déjà payé|paiement (?:reçu|accepté)|pago (?:recibido|confirmado)|pagamento (?:ricevuto|confermato)"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Whether a title thought up by the model is about this letter: most of its words stand there, and one that is paid is
    /// not called a payment. (2026-12-25: tickets paid long ago were offered as "Payment due", in English, in a German letter.)
    static func fits(_ title: String, letter: String) -> Bool {
        if isPaid(letter), title.range(of: #"payment|\bdue\b|\bpay\b|invoice|zahl|fällig|rechnung|оплат|плат[её]ж|счёт|счет|paiement|facture|pago|pagamento|fattura"#,
                                       options: [.regularExpression, .caseInsensitive]) != nil { return false }
        let (all, known) = words(of: title, in: letter)
        return all == 0 || known * 2 > all
    }

    /// How many words of the title carry a meaning, and how many of them the text has (their beginnings: endings change).
    static func words(of title: String, in text: String, plainToo: Bool = true) -> (all: Int, known: Int) {
        let low = text.lowercased()
        let small: Set<String> = ["with", "from", "your", "for", "the", "and", "mit", "für", "und", "der", "die", "das", "dem", "den", "ihr", "ihre", "eine", "einen", "beim", "для", "ваш", "ваша", "ваше", "или", "при",
                                  "chez", "avec", "pour", "votre", "une", "les", "des", "con", "para", "por", "una", "los", "las", "del", "della"]
        let common: Set<String> = ["termin", "meeting", "event", "call", "ticket", "tickets", "konzert", "treffen", "встреча", "билет", "билеты", "звонок", "концерт", "concert", "appointment", "reminder", "geburtstag", "birthday"]
        let list = title.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            .filter { ($0.count >= 3 || $0.unicodeScalars.contains { $0.value > 0x2E80 }) && !small.contains($0) && (plainToo || !common.contains($0)) }
        return (list.count, list.filter { low.contains($0.count > 4 ? String($0.prefix(max(4, $0.count - 3))) : $0) }.count)
    }

    /// The alphabet most of the letters are of; nil for a text without any.
    private static func script(_ s: String) -> Int? {
        var n = [0, 0, 0, 0]
        for u in s.unicodeScalars.prefix(4000) where u.properties.isAlphabetic {
            switch u.value {
            case ..<0x370: n[0] += 1
            case ..<0x400: n[1] += 1
            case ..<0x530: n[2] += 1
            default: n[3] += 1
            }
        }
        return n.max().flatMap { $0 > 0 ? n.firstIndex(of: $0) : nil }
    }

    // MARK: Is it in the calendar

    /// An event of the calendar, with the link it carries.
    struct Held {
        var title: String, start: Date, end: Date, allDay: Bool, link: String
        var place = ""
    }

    /// Whether the calendar's event is the one the letter talks about, whatever it is called there: made from this
    /// letter (or another one of the conversation), or at the same hour with a name the letter has too.
    static func isSame(_ held: Held, _ e: DetectedEvent, letter: String, ids: Set<String>, alone: Bool) -> Bool {
        let apart = abs(held.start.timeIntervalSince(e.start))
        if let id = URL(string: held.link).flatMap(LetterLink.messageID), ids.contains(id), alone || apart < 3600 { return true }
        // An invitation has a number of its own, looked at elsewhere.
        guard e.source != .invitation else { return false }
        if held.allDay == e.allDay, apart < 300 {
            let (_, known) = words(of: held.title, in: letter + "\n" + e.title)
            if known > 0 { return true }
            // At the same hour in the same place it is the same thing, whatever it is called.
            let spot = words(of: held.place, in: letter)
            if spot.known > 0, spot.known * 2 >= spot.all { return true }
            // "Щелкунчик" for a letter about "Der Nussknacker": names in two alphabets cannot be compared, the hour can.
            if isBooking(letter), !e.allDay, let own = script(held.title), let theirs = script(letter), own != theirs { return true }
        }
        // Tickets: doors at half past six, the show at half past seven; or kept by hand for the whole day.
        guard isBooking(letter), Calendar.current.isDate(held.start, inSameDayAs: e.start), held.allDay || e.allDay || apart <= 5400 else { return false }
        let (all, known) = words(of: held.title, in: letter + "\n" + e.title, plainToo: false)
        return known > 0 && known * 2 >= all
    }
}

#if DEBUG
extension MailEvents {
    /// What goes wrong with invented letters, a line each.
    static func check() -> [String] {
        var wrong: [String] = []
        func same<T: Equatable>(_ what: String, _ got: T, _ want: T) { if got != want { wrong.append("\(what): \(got), not \(want)") } }
        let cal = Calendar.current
        let day = cal.date(bySettingHour: 19, minute: 30, second: 0, of: cal.date(byAdding: .day, value: 20, to: .now)!)!
        let f = DateFormatter()
        f.locale = Locale(identifier: "de_DE"); f.dateFormat = "EE dd.MM.yyyy"
        let subject = "Ihre Bestellung 4711881", said = f.string(from: day)
        let body = "Guten Tag Max Muster,\nvielen Dank für Ihre Bestellung. Ihre Zahlung ist eingegangen.\n\nDer Nussknacker\nBallett von P. I. Tschaikowsky\n\(said), 19:30 Uhr\nStadthalle Musterstadt\n2 Tickets, 98,00 €"
        let e = inWords(subject: subject, body: body, sent: .now).first
        same("the hour of the show", e?.start, day)
        same("the name of the show", e?.title, "Der Nussknacker")
        same("the place of the show", e?.location, "Stadthalle Musterstadt")
        same("the length of the show", e.map { $0.end.timeIntervalSince($0.start) }, 7200)
        same("the name after its label", bookedNames(subject: "", body: "Veranstaltung: Der Nussknacker\nDatum: \(said)", said: said), ["Der Nussknacker"])
        same("the name on the line of the date", bookedNames(subject: "", body: "Der Nussknacker, \(said) 19:30 Uhr", said: String(said.dropFirst(4))), ["Der Nussknacker"])
        same("the name in the subject", bookedNames(subject: "Tickets: „Der Nussknacker“", body: "", said: ""), ["Der Nussknacker"])
        same("no name", bookedNames(subject: "", body: "Ihre Bestellung 12\n\(said), 19:30 Uhr", said: said), [])
        let letter = subject + "\n" + body
        for (title, ok) in [("Payment due", false), ("Zahlung fällig", false), ("Der Nussknacker", true), ("Ballett Nussknacker", true), ("Concert evening", false)] { same("the title \(title)", fits(title, letter: letter), ok) }
        for (text, paid) in [("Status: bezahlt", true), ("noch nicht bezahlt", false), ("unbezahlt", false), ("must be paid by Friday", false), ("Payment received", true), ("Счёт оплачен", true), ("не оплачен", false), ("Payment is due", false)] {
            same("paid: \(text)", isPaid(text), paid)
        }
        same("a rent that is due", fits("Rent payment due", letter: "Your rent payment is due on Friday at 12:00."), true)
        let table = "<table><tr><td><b>Der Nussknacker</b></td></tr><tr><td>Datum:</td><td>\(said)</td></tr><tr><td>Uhrzeit:</td><td>19:30 Uhr</td></tr><tr><td>Tickets f&uuml;r 2&nbsp;Personen</td></tr></table>"
        for (words, hour) in [("14.01.2027", false), ("20.12.", false), ("18.30", true), ("19:30", true), ("14 Uhr", true), ("7 pm", true), ("14.01.2027 um 19.30 Uhr", true)] { same("an hour in \(words)", hasClockTime(words), hour) }
        same("the words of a page", plain(html: "f&uuml;r 98,00&#8239;&euro; &amp; mehr"), "für 98,00\u{202F}€ & mehr")
        let paged = inWords(subject: subject, body: words(of: MessageBody(uid: 1, html: table, text: "Der NussknackerDatum:\(said)Uhrzeit:19:30 Uhr", attachments: [])), sent: .now).first
        same("a table: the hour", paged?.start, day)
        same("a table: the name", paged?.title, "Der Nussknacker")
        // Ordinary letters go on as before.
        let en = DateFormatter(), ru = DateFormatter()
        en.locale = Locale(identifier: "en_US"); en.dateFormat = "d MMMM yyyy"; ru.locale = Locale(identifier: "ru_RU"); ru.dateFormat = "d MMMM yyyy"
        let next = cal.date(bySettingHour: 15, minute: 0, second: 0, of: cal.date(byAdding: .day, value: 1, to: .now)!)!
        for (name, words, want) in [("Dinner", "Let's meet on \(en.string(from: day)) at 19:30.", day as Date?), ("Встреча", "Давайте встретимся \(ru.string(from: day)) в 19:30.", day),
                                    ("Treffen", "Wir sehen uns morgen um 15 Uhr.", next), ("Tomorrow", "See you tomorrow at 3 pm.", next), ("Invoice", "Sent on \(said). Nothing else.", nil)] {
            let found = inWords(subject: "Re: " + name, body: words, sent: .now).first
            same("the hour in \(name)", found?.start, want)
            if want != nil { same("the title of \(name)", found?.title, name) }
        }
        wrong += LetterSamples.check() + AskedSamples.check()
        guard let e else { return wrong }
        func held(_ title: String, _ hours: Double = 0, link: String = "", allDay: Bool = false, place: String = "") -> Bool {
            isSame(Held(title: title, start: allDay ? cal.startOfDay(for: day) : day.addingTimeInterval(hours * 3600), end: day.addingTimeInterval(7200), allDay: allDay, link: link, place: place), e, letter: letter, ids: ["a@b"], alone: true)
        }
        same("under a name of its own", held("Nussknacker Ballett"), true)
        same("with the doors", held("Nussknacker", -1), true)
        same("for the whole day", held("Nussknacker", allDay: true), true)
        same("in another language, from this letter", held("Щелкунчик", link: "message:%3Ca@b%3E"), true)
        same("another event of that hour", held("Zahnarzt"), false)
        same("in another alphabet at that hour", held("Щелкунчик"), true)
        same("in another alphabet at another hour", held("Зубной", -1), false)
        same("under any name in that place", held("Abend mit Oma", place: "Stadthalle, Musterstadt"), true)
        same("another place at that hour", held("Abend mit Oma", place: "Kino Lumen"), false)
        same("another event of that day", held("Meeting", -1), false)
        let json = #"<html><head><script type="application/ld+json">[{"@type":"EventReservation","reservationFor":{"@type":"Event","name":"Der Nussknacker","startDate":"2027-01-26T19:30:00+01:00","location":{"name":"Stadthalle","address":{"streetAddress":"Ring 1","postalCode":"10115","addressLocality":"Berlin"}}}}]</script></head></html>"#
        let facts = markup(html: json)
        same("the facts", facts.map(\.title), ["Der Nussknacker"])
        same("the place", facts.first?.location, "Stadthalle, Ring 1, 10115 Berlin")
        same("the start", facts.first?.start, WalletTicket.date("2027-01-26T18:30:00Z"))
        let links = WalletLinks.find(html: """
            <a href="https://t.example.test/c?a=1&amp;b=2"><span>Apple Wallet</span></a> <a href='https://pay.google.com/gp/v/save/abc'><img alt="Speichern"></a>
            <a href="https://support.apple.com/wallet">What is Apple Wallet?</a> Apple Wallet: <a href="https://t.example.test/two">hier herunterladen</a> <a href="https://t.example.test/x">Impressum</a>
            """, text: nil)
        same("Wallet links", links.map { "\($0.kind) \($0.url.absoluteString)" }, ["apple https://t.example.test/c?a=1&b=2", "google https://pay.google.com/gp/v/save/abc", "apple https://t.example.test/two"])
        same("Wallet links in plain words", WalletLinks.find(html: nil, text: "Apple Wallet:\nhttps://a.test/p\nGoogle Wallet: https://b.test/q\nWebsite: https://c.test").map { "\($0.kind) \($0.url.absoluteString)" },
             ["apple https://a.test/p", "google https://b.test/q"])
        let other = WalletLinks.find(html: """
            <a href=https://t.example.test/bare>In Wallet speichern</a> <a href="http://click.example.test/x">Add to Apple Wallet</a> <a href="https://t.example.test/s">Add to Samsung Wallet</a>
            <a href="https://t.example.test/pay"><img src="https://i.example.test/google_pay.png" alt="Pay with Google Pay"></a> Speichern Sie Ihr Ticket in Apple Wallet. <a href="https://t.example.test/i">Impressum</a>
            <a href="https://bank.example.test/c">Add your debit card to Apple Wallet</a> <a href="https://t.example.test/g"><img src="https://i.example.test/add_to_google_wallet.svg"></a>
            <table><tr><td>Apple Wallet</td><td><a href="https://t.example.test/cell">Download</a></td></tr></table> <a href="https://t.example.test/fr">Ajouter à Cartes d’Apple Wallet</a> <a href="https://t.example.test/ru">Добавить в Wallet</a>
            """, text: nil)
        same("Wallet links of other shops", other.map { "\($0.kind) \($0.url.lastPathComponent)" }, ["apple bare", "apple x", "google g", "apple cell", "apple fr", "apple ru"])
        same("no Wallet links", WalletLinks.find(html: #"<a href="https://bank.test">Your wallet</a>"#, text: nil).count, 0)
        return wrong
    }
}
#endif
