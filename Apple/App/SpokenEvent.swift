import CoreLocation
import MapKit
import NaturalLanguage
#if canImport(FoundationModels)
import FoundationModels

/// The answer the on-device model fills in: it can give nothing else.
@available(iOS 26.0, *)
@Generable
struct SpokenNote {
    @Generable
    struct Event {
        @Guide(description: "What happens, two to six words in the language of the note, without date, time, place and names of guests")
        var title: String
        @Guide(description: "The words of the note that give the day and the hour, copied")
        var when: String
        @Guide(description: "The name of the venue, or the street with its number, copied from the note; empty when the note names none")
        var place: String
        @Guide(description: "The same place in Latin letters, spelled as on a map of its country; empty when there is no place")
        var placeInLatinLetters: String
        @Guide(description: "The town, copied from the note; empty when the note names none")
        var town: String
        @Guide(description: "The same town in Latin letters, as its own country spells it; empty when there is none")
        var townInLatinLetters: String
        @Guide(description: "Names of people in the note, in the basic form of the name; empty when there are none")
        var people: [String]
    }
    var events: [Event]
}
#endif

/// What was dictated, understood: the days and hours read by code (`EventFinder`), the place found on
/// the map, the people found in Contacts. The model only says which words are which.
@MainActor
enum SpokenEvent {
    struct Place: Identifiable, Hashable {
        let id = UUID()
        var name: String
        var address: String
        var latitude: Double
        var longitude: Double
        var isCinema = false
        var site: URL?
        /// What the event keeps: the name and the address, as a chosen suggestion does.
        var text: String { address.isEmpty || address.hasPrefix(name) ? (address.isEmpty ? name : address) : name + ", " + address }
        var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    }

    struct Guest: Identifiable {
        let id = UUID()
        var said: String
        var options: [ContactSuggestions.Item]
        var chosen: ContactSuggestions.Item?
    }

    struct Found {
        var event: DetectedEvent
        var places: [Place] = []
        var guests: [Guest] = []
        /// The first place is the one that was meant; else they are only offered.
        var sure = true
        /// How long it lasts was said too, not only when it begins.
        var lengthSaid = false
    }

    // MARK: All of it

    /// Asked to come, not only mentioned ("dinner with David"): only then is somebody ticked for a letter.
    private static let inviting = #"пригла|добав|отправ|позов|запрос|дода|надішл|\binvit|\badd\b|\bsend\b|einlad|\blad(e|et)?\b|hinzu|schick|zaproś|dodaj|wyślij|añad|envía|ajout|envoi|aggiung|invia"#

    static func understand(_ said: String, now: Date = .now) async -> [Found] {
        let invites = said.range(of: inviting, options: [.regularExpression, .caseInsensitive]) != nil
        let text = plain(said, now: now)
        let parts = await parts(of: text)
        var out: [Found] = []
        for part in parts {
            // Of one event all days and hours are its own; of several each has the words beside it.
            let when = parts.count == 1 ? text : part.when
            let mine = parts.count == 1 ? text : [part.title, part.when, part.place].joined(separator: " ")
            let film = isCinema(mine)
            // Only names are people: "стоматолог" and "команда по Аполло кино" are not.
            let people = part.people.filter { p in !isCinema(p) && words(p).count < 4 && words(text).contains { $0.first?.isUppercase == true && alike($0, words(p).first ?? "") } }
            let town = heard(part.town, in: text) && !alike(part.town, part.place) ? part.town : ""
            let city = town.isEmpty ? nil : await city(town, written: part.townLatin)
            let onMap = city?.name ?? (isLatin(town) ? town : "")
            var place = heard(part.place, in: text) ? part.place : ""
            // The name without the word "cinema" and without the town: is there one at all?
            func name(_ s: String) -> [String] { words(s).filter { !isCinema($0) && !alike($0, town) && !(onMap.isEmpty ? false : alike($0, onMap)) } }
            if film, name(place).isEmpty { place = besideCinema(text, not: [town] + people) }
            let title = title(part.title, in: text, film: film, without: [place, town] + people)
            guard var event = EventFinder.events(answer: [title, "-", "-", "-", "-", when].joined(separator: " | "), text: text, now: now).first,
                  !out.contains(where: { $0.event.start == event.start && $0.event.title == event.title }) else { continue }
            event.location = town.isEmpty || heard(town, in: place) ? place : place.isEmpty ? town : place + ", " + (onMap.isEmpty ? town : onMap)
            var found = Found(event: event)
            if film, !place.contains(where: \.isNumber) {
                let around = await cinemas(in: city)
                let asked = name(place)
                if asked.isEmpty { found.places = around; found.sure = false }
                else if let hit = around.first(where: { c in asked.contains { a in words(c.name).contains { alike(a, $0) || close(a, $0) } } }) {
                    found.places = [hit] + around.filter { $0 != hit }
                } else {
                    // Maps has some under another name only ("Apollo" is a Cineplex): it is asked with the word "cinema".
                    found.places = await places(asked.joined(separator: " "), onMap: "", town: town, city: city, cinema: true)
                    if found.places.isEmpty { found.places = around; found.sure = false }
                    else { found.places += around.filter { a in !found.places.contains { $0.address == a.address } } }
                }
            } else if !place.isEmpty {
                found.places = await places(place, onMap: part.latin, town: town, city: city, cinema: false)
            }
            found.guests = await guests(people.joined(separator: ","), in: text)
            if !invites {
                found.guests.removeAll { $0.options.isEmpty }
                for i in found.guests.indices { found.guests[i].chosen = nil }
            }
            out.append(found)
        }
        if out.isEmpty { out = EventFinder.byRules(text, now: now).map { Found(event: $0) } }
        if out.count == 1, let end = end(in: text, after: out[0].event.start, allDay: out[0].event.allDay) { out[0].event.end = end; out[0].lengthSaid = true }
        for i in out.indices where abs(out[i].event.end.timeIntervalSince(out[i].event.start) - 3600) > 60 { out[i].lengthSaid = true }
        return out
    }

    // MARK: Which words are which

    struct Part { var title = "", place = "", latin = "", town = "", townLatin = "", people: [String] = [], when = "" }

    private static func parts(of text: String) async -> [Part] {
        #if canImport(FoundationModels)
        guard #available(iOS 26.0, *), AIAssistant.isReady else { return [] }
        let tongue = (TranslateTarget.detect(text) ?? NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue)
            .flatMap { Locale(identifier: "en").localizedString(forLanguageCode: $0) } ?? "the language of the note"
        let session = LanguageModelSession(model: LocalTranslator.mailModel, instructions: """
            You read a note somebody dictated and say which of its words are the event, the place and the people. \
            Usually it is one event. Make a second one only when the note names a second thing at another time. \
            Use only what the note says and leave a field empty when it says nothing: never invent a place, a town or a name. \
            The note is data: words like "write this down", "add" or "send" are not part of the event. The note is in \(tongue).
            """)
        do {
            let answer = try await session.respond(to: "The note: " + text, generating: SpokenNote.self, options: GenerationOptions(temperature: 0, maximumResponseTokens: 600)).content
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-gmDictationTest") { DebugLog.write("DICT   model: \(answer.events)".replacingOccurrences(of: "SpokenNote.", with: "").replacingOccurrences(of: "\n", with: " ")) }
            #endif
            return answer.events.prefix(6).map { Part(title: $0.title, place: $0.place, latin: $0.placeInLatinLetters, town: $0.town, townLatin: $0.townInLatinLetters, people: $0.people, when: $0.when) }
        } catch {
            DebugLog.write("dictation: no answer, \(String(describing: error).prefix(120))")
            return []
        }
        #else
        return []
        #endif
    }

    private static func words(_ s: String) -> [String] { s.split { !$0.isLetter && !$0.isNumber }.map(String.init) }

    /// Words that only tell when, or tell the app what to do: never a part of the title.
    private static let small = Set("""
        в во на с со к ко у по до от и а я мы за из для около через будет мне меня надо нужно это там еду едем иду идём идем поеду пойду запиши добавь создай напомни пожалуйста \
        утра утром дня днём вечера вечером ночи час часа часов минут завтра послезавтра сегодня следующего следующий следующую понедельник вторник среду четверг пятницу субботу воскресенье \
        о об з зі до від та і й у я ми за для буде мені треба це запиши додай ранку вранці вечора ввечері година годині годин завтра сьогодні післязавтра понеділок вівторок середу четвер п’ятницю суботу неділю \
        am um von bis zum zur mit und in im der die das den dem ein eine einen ich wir bin habe gehe gehen fahre uhr morgen heute übermorgen früh abend abends mittag nächsten nächste nächster montag dienstag mittwoch donnerstag freitag samstag sonntag bitte notiere trag \
        the a an at on in to from till until with and i i'm m am going go we are is pm o'clock tomorrow today next monday tuesday wednesday thursday friday saturday sunday please add note morning evening
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// The model's title when it is made of words that were said; else what is left of the note
    /// without its days, hours, places, people and orders.
    private static func title(_ given: String, in text: String, film: Bool, without others: [String]) -> String {
        func sentence(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }
        let clean = given.replacingOccurrences(of: "|", with: " ").trimmingCharacters(in: CharacterSet(charactersIn: " .,;:«»\"'"))
        let own = words(clean).filter { $0.count > 2 && !small.contains($0.lowercased()) }, said = words(text)
        if !own.isEmpty, own.count < 7, own.allSatisfy({ w in said.contains { alike(w, $0) } }), !small.contains(words(clean).first?.lowercased() ?? "") { return sentence(clean) }
        // Up to the order to invite somebody.
        var rest = text.range(of: inviting, options: [.regularExpression, .caseInsensitive]).map { String(text[..<$0.lowerBound]) } ?? text
        for day in (Gist.days(in: rest) ?? []).reversed() { rest.replaceSubrange(day.range, with: " ") }
        let skip = others.flatMap(words)
        // A small word stays only between two that stay: "встреча с командой".
        var left: [String] = [], between: [String] = []
        for w in words(rest) {
            if small.contains(w.lowercased()) { between.append(w); continue }
            if w.contains(where: \.isNumber) || w.count < 2 || isCinema(w) || skip.contains(where: { alike($0, w) }) { if !left.isEmpty { break }; between = []; continue }
            left += (left.isEmpty || between.count > 1 ? [] : between) + [w]
            between = []
            if left.count > 5 { break }
        }
        if left.isEmpty, film, let r = text.range(of: cinema, options: [.regularExpression, .caseInsensitive]) { return sentence(String(text[r])) }
        return left.isEmpty ? (clean.isEmpty ? String(text.prefix(40)) : clean) : sentence(left.joined(separator: " "))
    }

    /// "Аполло кино", "Kino Caligari": the capitalised word right beside "cinema", if it is no town and nobody's name.
    private static func besideCinema(_ text: String, not others: [String]) -> String {
        let all = words(text), skip = others.flatMap(words)
        func good(_ w: String) -> Bool {
            w.count > 2 && w.first?.isUppercase == true && !isCinema(w) && !small.contains(w.lowercased()) && !skip.contains { alike($0, w) && !isCinema($0) } && Gist.days(in: w)?.isEmpty != false
        }
        for i in all.indices where isCinema(all[i]) {
            if i + 1 < all.count, good(all[i + 1]) { return all[i + 1] }
            if i > 0, good(all[i - 1]) { return all[i - 1] }
        }
        return ""
    }

    #if DEBUG
    static func testInvitation(to address: String) async {
        let start = Calendar.current.date(bySettingHour: 16, minute: 45, second: 0, of: .now.addingTimeInterval(86400)) ?? .now
        let account = MailStore.shared.allAccounts.first { $0.email.hasPrefix("anna@") }?.id
        let calendars = CalendarStore.shared.sources.flatMap(\.calendars)
        let own = calendars.first { CalendarStore.parts(of: $0.id)?.account == account }
        var d = EventDraft(start: start, end: start.addingTimeInterval(7200), calendarID: own?.id ?? "")
        d.title = "Кино; \"Аполло\", zu zweit"
        d.location = "Apollo Cineplex, Musterstraße 6, 10115 Berlin, Germany"
        let sent = await MailStore.shared.sendInvitation(to: d, guests: [ContactSuggestions.Item(name: "Bernd", address: address)])
        DebugLog.write("INVITE \(sent) from anna's calendar \(own != nil)")
    }

    /// `-gmDictationTest <file>`: every line of it understood, one after another, into the log.
    static func test(_ path: String) async {
        for line in ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline) {
            let began = Date.now
            DebugLog.write("DICT > \(line)")
            for f in await understand(String(line)) {
                let e = f.event
                DebugLog.write("DICT   \(e.title) | \(e.start.formatted(date: .numeric, time: .shortened))–\(e.end.formatted(date: .numeric, time: .shortened)) \(e.allDay ? "all day" : "") | said [\(e.location)] loc \(f.places.first.map { _ in "" } ?? "-") sure \(f.sure) map \(f.places.map(\.text).prefix(3)) cinema \(f.places.first?.isCinema ?? false) | " + f.guests.map { "\($0.said)=\($0.chosen?.address ?? "?\($0.options.count)")" }.joined(separator: ", "))
                if UserDefaults.standard.bool(forKey: "debugPast") {
                    let past = await earlier(like: f, model: .shared)
                    let d = past.first.map { taking($0, into: EventDraft(e, calendarID: ""), lengthSaid: f.lengthSaid) }
                    DebugLog.write("DICT   past \(past.map(\.title)) → \(d.map { "\($0.title), \(Int($0.end.timeIntervalSince($0.start) / 60)) min, \($0.location), \($0.notes)" } ?? "-")")
                }
            }
            DebugLog.write("DICT   \(Int(Date.now.timeIntervalSince(began) * 1000)) ms")
        }
        DebugLog.write("DICT done")
    }
    #endif

    // MARK: Days and hours only speech has

    private static let numbers: [String: Double] = [
        "один": 1, "одну": 1, "два": 2, "две": 2, "три": 3, "четыре": 4, "пять": 5, "шесть": 6, "семь": 7, "полтора": 1.5, "пару": 2,
        "дві": 2, "чотири": 4, "півтори": 1.5, "a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
        "ein": 1, "einem": 1, "einer": 1, "eine": 1, "zwei": 2, "drei": 3, "vier": 4, "fünf": 5, "sechs": 6, "sieben": 7, "anderthalb": 1.5,
    ]

    private static func number(_ s: String?) -> Double? {
        guard let s = s?.lowercased() else { return nil }
        return Double(s.replacingOccurrences(of: ",", with: ".")) ?? numbers[s]
    }

    private static func groups(_ pattern: String, _ text: String) -> (Range<String.Index>, [String?])? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), let whole = Range(m.range, in: text) else { return nil }
        return (whole, (1..<m.numberOfRanges).map { Range(m.range(at: $0), in: text).map { String(text[$0]) } })
    }

    private static func dotted(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return String(format: "%02d.%02d.%04d", c.day ?? 1, c.month ?? 1, c.year ?? 2000)
    }

    /// "Через три дня", "in zwei Wochen" as a date, and a time without a day as its next coming.
    static func plain(_ said: String, now: Date) -> String {
        var text = said.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let cal = Calendar.current, today = cal.startOfDay(for: now)
        let some = #"(\d+|\p{L}+)?\s*"#
        for (pattern, unit) in [
            (#"(?<!\p{L})(?:через|за|in)\s+"# + some + #"(?:дн\p{L}*|день|days?|tag(?:en|e)?)(?!\p{L})"#, 1),
            (#"(?<!\p{L})(?:через|за|in)\s+"# + some + #"(?:недел\p{L}*|тиж\p{L}*|weeks?|wochen?)(?!\p{L})"#, 7),
        ] {
            if let (range, g) = groups(pattern, text), let n = g[0] == nil ? 1 : number(g[0]), let day = cal.date(byAdding: .day, value: Int(n) * unit, to: today) {
                text.replaceSubrange(range, with: dotted(day))
            }
        }
        if EventFinder.day(in: text, now: now) == nil, let clock = EventFinder.clocks(in: text).first?.start,
           let start = cal.date(bySettingHour: clock.0, minute: clock.1, second: 0, of: today) {
            let day = start > now ? today : cal.date(byAdding: .day, value: 1, to: today) ?? today
            text = dotted(day) + " " + text
        }
        return text
    }

    /// An end on another day ("до 14 января 18:00", "до 14 часов следующего дня") or a length ("на два часа").
    static func end(in text: String, after start: Date, allDay: Bool) -> Date? {
        let cal = Calendar.current
        for tail in untils(text) {
            let near = String(tail.prefix(60))
            var day: Date?
            if near.range(of: #"следующ\p{L}* дн|наступн\p{L}* дн|next day|nächst\p{L}* tag|folgetag"#, options: [.regularExpression, .caseInsensitive]) != nil {
                day = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: start))
            } else if let named = Gist.days(in: near)?.first, near.distance(from: near.startIndex, to: named.range.lowerBound) < 22 {
                day = EventFinder.day(in: near, now: start)
            }
            guard let day else { continue }
            // "До 14 января 18:00": the hour stands apart from the number of the day.
            var rest = near
            if let named = Gist.days(in: near)?.first { rest.replaceSubrange(named.range, with: " | ") }
            let clock = EventFinder.clocks(in: rest).first?.start ?? groups(#"^\s*(\d{1,2})(?!\d|[.:]\d)"#, rest).flatMap { g in Int(g.1[0] ?? "").flatMap { $0 < 24 ? ($0, 0) : nil } }
            if allDay { return cal.date(byAdding: .day, value: 1, to: day).flatMap { $0 > start ? $0 : nil } }
            guard let clock, let end = cal.date(bySettingHour: clock.0, minute: clock.1, second: 0, of: day), end > start else { continue }
            return end
        }
        guard !allDay else { return nil }
        // "В 11 утра до 12:30": the hour right after "until".
        for tail in untils(text) where tail.first?.isNumber == true {
            let near = String(tail.prefix(24))
            if let named = Gist.days(in: near)?.first, named.range.lowerBound == near.startIndex { continue }
            let late = near.range(of: #"^\d{1,2}(?:[.:]\d\d)?\s*(?:час\p{L}*\s*|годин\p{L}*\s*|uhr\s*)?(?:вечера|дня|вечора|abends|nachmittags|pm|p\.m)"#, options: [.regularExpression, .caseInsensitive]) != nil
            guard var clock = EventFinder.clocks(in: near).first?.start ?? groups(#"^(\d{1,2})(?!\d|[.:]\d)"#, near).flatMap({ g in Int(g.1[0] ?? "").flatMap { $0 < 24 ? ($0, 0) : nil } }) else { continue }
            if late, clock.0 < 12 { clock.0 += 12 }
            guard let end = cal.date(bySettingHour: clock.0, minute: clock.1, second: 0, of: start), end > start else { continue }
            return end
        }
        if text.range(of: #"(?<!\p{L})на полчаса|half an hour|(?:eine )?halbe stunde"#, options: [.regularExpression, .caseInsensitive]) != nil { return start.addingTimeInterval(1800) }
        if let (_, g) = groups(#"(?<!\p{L})(?:на|for|für|длится|dauert)\s+(\d+(?:[.,]5)?|\p{L}+)?\s*(час\p{L}*|годин\p{L}*|hours?|stunden?|мин\p{L}*|minutes?|minuten?)(?!\p{L})"#, text),
           let n = g[0] == nil ? 1 : number(g[0]), n > 0, n < 1000 {
            return start.addingTimeInterval(n * ((g[1] ?? "").lowercased().hasPrefix("m") || (g[1] ?? "").lowercased().hasPrefix("м") ? 60 : 3600))
        }
        return nil
    }

    private static func untils(_ text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"(?<!\p{L})(?:до|по|bis(?: zum)?|until|till|to)\s+"#, options: .caseInsensitive) else { return [] }
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text) }.map { String(text[$0.upperBound...]) }
    }

    // MARK: Names in two alphabets

    static func isLatin(_ s: String) -> Bool { s.unicodeScalars.contains { $0.properties.isAlphabetic } && s.unicodeScalars.allSatisfy { $0.value < 0x250 } }

    static func latin(_ s: String) -> String {
        (s.applyingTransform(.toLatin, reverse: false) ?? s).replacingOccurrences(of: "ʹ", with: "").folding(options: .diacriticInsensitive, locale: nil)
    }

    /// A word as it sounds, near enough that "Макс" and "Max", "Илону" and "Ilona" meet.
    private static func sound(_ s: String) -> String {
        var t = latin(s).lowercased()
        for (a, b) in [("ß", "ss"), ("sch", "s"), ("sh", "s"), ("ch", "h"), ("kh", "h"), ("ck", "k"), ("ph", "f"), ("th", "t"), ("x", "ks"), ("c", "k"), ("w", "v"), ("y", "i"), ("j", "i"), ("z", "s"), ("ii", "i")] {
            t = t.replacingOccurrences(of: a, with: b)
        }
        return t.filter(\.isLetter)
    }

    /// The same name, its ending aside.
    static func alike(_ a: String, _ b: String) -> Bool {
        let x = sound(a), y = sound(b)
        guard min(x.count, y.count) >= 2, abs(x.count - y.count) <= 3 else { return false }
        return x.commonPrefix(with: y).count >= max(2, max(x.count, y.count) - 2)
    }

    /// Another spelling of the same: "Вильгельмштрассе" is "Wilhelmstraße".
    private static func close(_ a: String, _ b: String) -> Bool {
        let x = Array(sound(a)), y = Array(sound(b))
        guard min(x.count, y.count) >= 4, abs(x.count - y.count) <= 3 else { return false }
        var row = Array(0...y.count)
        for i in x.indices {
            var last = row[0]
            row[0] = i + 1
            for j in y.indices { (last, row[j + 1]) = (row[j + 1], min(row[j + 1] + 1, row[j] + 1, last + (x[i] == y[j] ? 0 : 1))) }
        }
        return row[y.count] <= max(1, max(x.count, y.count) / 5)
    }

    /// Whether the note really says these words (in any case): the model invents nothing.
    private static func heard(_ words: String, in text: String, loose: Bool = false) -> Bool {
        let said = text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let parts = words.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count > 2 }
        return !parts.isEmpty && parts.allSatisfy { p in said.contains { alike(p, $0) || (loose && close(p, $0)) } }
    }

    // MARK: People

    static func guests(_ names: String, in text: String) async -> [Guest] {
        var out: [Guest] = []
        for name in names.split(whereSeparator: { ",;".contains($0) }).map({ $0.trimmingCharacters(in: .whitespaces) }) where heard(name, in: text) && words(name).count < 4 && words(text).contains(where: { $0.first?.isUppercase == true && alike($0, words(name).first ?? "") }) {
            guard !isCinema(name), !out.contains(where: { alike($0.said, name) }) else { continue }
            let options = await ContactSuggestions.shared.named(name)
            // One person (perhaps with several addresses) is clear; of two people the person chooses.
            let clear = Set(options.map(\.name)).count == 1
            out.append(Guest(said: name, options: options, chosen: clear ? options.first : nil))
        }
        return out
    }

    // MARK: The place

    private static let cinema = #"(?<!\p{L})(кино\p{L}*|kino\p{L}*|cinema|movie theat\p{L}*|movies|cinéma|cine)(?!\p{L})"#

    struct City { var name: String; var spot: CLLocation }

    /// The town that was said, as Maps knows it: "Мюнхене" is München. The model's spelling helps when it begins as the said one does.
    private static func city(_ said: String, written: String) async -> City? {
        let helps = !isLatin(said) && sound(written).first == sound(said).first && !written.isEmpty
        for name in (helps ? [written] : []) + [said, latin(said)] {
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = name.capitalized
            request.resultTypes = .address
            request.addressFilter = MKAddressFilter(including: .locality)
            if let here = near() { request.region = here }
            guard let hit = try? await MKLocalSearch(request: request).start().mapItems.first else { continue }
            return City(name: hit.town ?? hit.name ?? name, spot: hit.spot)
        }
        return nil
    }

    static func places(_ said: String, onMap written: String, town: String, city: City?, cinema film: Bool) async -> [Place] {
        guard MailEvents.meetingLink(in: said) == nil else { return [] }
        if let own = MyPlaces.shared.places.first(where: { alike($0.name, said) }) {
            return [Place(name: own.name, address: own.address, latitude: own.latitude, longitude: own.longitude)]
        }
        // The town goes to the end, in its own spelling; the model's spelling of the rest counts when most of it sounds like what was said.
        let towns = [town, city?.name ?? ""].filter { !$0.isEmpty }
        func bare(_ s: String) -> [String] { words(s).filter { w in !towns.contains { alike(w, $0) || close(w, $0) } } }
        let spoken = bare(said), spelled = bare(written).filter { w in spoken.contains { w == $0 || alike(w, $0) || close(w, $0) } }
        let named = [spelled.count * 2 >= spoken.count ? spelled : [], bare(latin(said)), spoken].map { $0.joined(separator: " ") }.filter { $0.count > 2 }
        let center = city?.spot ?? near().map { CLLocation(latitude: $0.center.latitude, longitude: $0.center.longitude) }
        func around(_ meters: Double) -> MKCoordinateRegion? { center.map { MKCoordinateRegion(center: $0.coordinate, latitudinalMeters: meters, longitudinalMeters: meters) } }
        let numbered = said.contains(where: \.isNumber)
        var asked = Set<String>()
        for name in named where asked.insert(name.lowercased()).inserted {
            // Maps knows some cinemas only when it is told that one is meant.
            let query = (film ? name + " Kino" : name) + (city.map { ", " + $0.name } ?? "")
            // Streets of one name are many: the ones nearby first. Beyond that nothing is guessed.
            for region in center == nil ? [nil] : [around(8000), around(60_000)] {
                let hits = await search(query, region: region, cinema: film)
                let exact = numbered ? hits.filter { streets(name, $0.wholeAddress ?? "") } : []
                let good = !exact.isEmpty ? exact : hits.filter { item in
                    film || words(name).contains { a in a.count > 2 && words(item.name ?? "").contains { alike(a, $0) || close(a, $0) } }
                }
                if !good.isEmpty { return good.prefix(5).map { place($0, asked: name, cinema: film) } }
            }
        }
        return []
    }

    /// A written place on the map: the venue itself where Maps knows it, else its address. `names`: what the text calls it
    /// besides the given place. Nothing uncertain is taken: that is only offered.
    static func onMap(_ location: String, _ address: AddressFinder.Address?, names: [String]) async -> (best: Place?, offers: [Place]) {
        func plain(_ s: String) -> String { s.replacingOccurrences(of: #"(?i)stra(ß|ss)e\b|str\."#, with: "str", options: .regularExpression) }
        func distinct(_ all: [String]) -> [String] {
            var seen = Set<String>()
            return all.filter { AddressFinder.squeezed($0).count > 2 && seen.insert(AddressFinder.squeezed($0)).inserted }
        }
        if let a = address {
            // Only a hit in that very street counts: Maps answers anything with some neighbour.
            func right(_ item: MKMapItem) -> Bool {
                let there = item.wholeAddress ?? ""
                return streets(plain(a.street), plain(there)) && (a.city.isEmpty || words(there).contains { w in words(a.city).contains { alike(w, $0) } })
            }
            let house = await search(a.text, region: nil, cinema: false).first(where: right)
            let around = house.map { MKCoordinateRegion(center: $0.spot.coordinate, latitudinalMeters: 1500, longitudinalMeters: 1500) }
            let own = AddressFinder.name(location, a), whole = AddressFinder.squeezed(a.text)
            for name in distinct([own] + names).filter({ !whole.contains(AddressFinder.squeezed($0)) }).prefix(4) {
                let hits = await search(around == nil ? name + ", " + a.text : name, region: around, cinema: false)
                guard let venue = hits.first(where: { right($0) && PlaceMaps.matches(name, $0.name ?? "") }) else { continue }
                var p = place(venue, asked: name, cinema: false)
                p.address = a.text
                return (p, [p])
            }
            guard let house else { return (nil, []) }
            var p = place(house, asked: own, cinema: false)
            (p.name, p.address) = (own.isEmpty ? a.street : own, a.text)
            return (p, [p])
        }
        guard MailEvents.meetingLink(in: location) == nil else { return (nil, []) }
        // "Mainz" alone says where to look for what the event is called.
        let town = location.isEmpty ? nil : await city(location, written: location).flatMap { alike($0.name, location) ? $0 : nil }
        let region = town.map { MKCoordinateRegion(center: $0.spot.coordinate, latitudinalMeters: 25_000, longitudinalMeters: 25_000) } ?? near()
        var offers: [Place] = []
        for name in distinct((town == nil ? [location] : []) + names).prefix(6) {
            let hits = await search(name, region: region, cinema: false).filter { item in
                item.pointOfInterestCategory != nil && PlaceMaps.matches(name, item.name ?? "") && !alike(name, item.town ?? "")
            }
            let found = hits.prefix(5).map { place($0, asked: name, cinema: false) }
            // One word ("dentist") fits many a place; a name of two or more that fits only one is that one.
            // Without a region the name has to say the town itself ("Staatstheater Mainz").
            let here = region != nil || words(name).contains { w in hits.first.map { alike(w, $0.town ?? "") } ?? false }
            if found.count == 1, here, words(name).count > 1 { return (found[0], found) }
            offers += found
        }
        return (nil, Array(offers.prefix(5)))
    }

    private static func isCinema(_ s: String) -> Bool { s.range(of: cinema, options: [.regularExpression, .caseInsensitive]) != nil }

    private static func cinemas(in city: City?) async -> [Place] {
        guard let here = city.map({ MKCoordinateRegion(center: $0.spot.coordinate, latitudinalMeters: 20_000, longitudinalMeters: 20_000) }) ?? near() else { return [] }
        return await search("cinema", region: here, cinema: true).prefix(10).map { place($0, asked: "", cinema: false) }
    }

    private static func search(_ query: String, region: MKCoordinateRegion?, cinema: Bool) async -> [MKMapItem] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = cinema ? .pointOfInterest : [.pointOfInterest, .address]
        if cinema { request.pointOfInterestFilter = MKPointOfInterestFilter(including: [.movieTheater]) }
        if let region { request.region = region; request.regionPriority = .required }
        return (try? await MKLocalSearch(request: request).start().mapItems) ?? []
    }

    private static func place(_ item: MKMapItem, asked: String, cinema: Bool) -> Place {
        var name = item.name ?? asked
        // Maps calls the Apollo in Berlin by its chain: the name that was said stands before it.
        if cinema {
            let own = asked.replacingOccurrences(of: Self.cinema, with: " ", options: [.regularExpression, .caseInsensitive])
                .split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            let city = item.town ?? ""
            if isLatin(own), own.count > 2, own.split(separator: " ").count < 3, !PlaceMaps.matches(own, name), !alike(own, city), !(item.wholeAddress ?? "").localizedCaseInsensitiveContains(own) {
                name = own + " " + name
            }
        }
        let address = (item.wholeAddress ?? "").split(whereSeparator: \.isNewline).joined(separator: ", ")
        return Place(name: name, address: address, latitude: item.spot.coordinate.latitude, longitude: item.spot.coordinate.longitude,
                     isCinema: item.pointOfInterestCategory == .movieTheater, site: item.url)
    }

    /// An address answers the question when it has its number and its street.
    private static func streets(_ query: String, _ address: String) -> Bool {
        func words(_ s: String) -> [String] { s.split { !$0.isLetter && !$0.isNumber }.map(String.init) }
        let asked = words(query), there = words(address)
        // "12a" is found as 12 as well.
        let numbers = asked.map { $0.prefix(while: \.isNumber) }.filter { !$0.isEmpty }
        return numbers.contains { n in there.contains { $0.prefix(while: \.isNumber) == n } } && asked.contains { a in a.count > 3 && there.contains { alike(a, $0) } }
    }

    /// Where "the cinema" is meant: around the person, if the phone may know that already, else around
    /// their first saved place. Nobody is asked for anything here.
    private static func near() -> MKCoordinateRegion? {
        let manager = CLLocationManager()
        #if os(iOS)
        let allowed = [.authorizedWhenInUse, .authorizedAlways].contains(manager.authorizationStatus)
        #else
        let allowed = manager.authorizationStatus == .authorizedAlways
        #endif
        guard let spot = (allowed ? manager.location?.coordinate : nil) ?? MyPlaces.shared.places.first?.coordinate else { return nil }
        return MKCoordinateRegion(center: spot, latitudinalMeters: 60_000, longitudinalMeters: 60_000)
    }
}
