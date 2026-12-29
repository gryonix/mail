import Foundation

/// "Стоматолог во вторник в 10": the dentist the person already had. Earlier events and reminders
/// about the same thing, so that one tap takes the full name, the place and the length from them.
extension SpokenEvent {
    struct Past: Identifiable, Hashable {
        let id = UUID()
        var title: String
        var date: Date?
        var place = ""
        var length: TimeInterval?
        var notes = ""
        var isReminder = false
    }

    /// Said of anything: alone they do not tell one event from another.
    private static let common = ["встреча", "созвон", "звонок", "событие", "дело", "прием", "визит", "запись", "кино", "обед", "ужин", "завтрак", "зустріч", "подія",
                                 "termin", "treffen", "besprechung", "anruf", "essen", "kino", "meeting", "call", "event", "appointment", "visit", "cinema", "lunch", "dinner"]

    /// The best few, the likeliest first; empty when nothing of before is about this.
    static func earlier(like found: Found, model: CalendarStore, now: Date = .now) async -> [Past] {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "debugPast") { return await matches(found, among: madeUp(now), now: now) }
        #endif
        let events = await model.events(from: now.addingTimeInterval(-730 * 86400), to: now.addingTimeInterval(180 * 86400))
        var all = events.filter { !$0.isSpecial }.map {
            Past(title: $0.title, date: $0.start, place: $0.location, length: $0.allDay ? nil : $0.end.timeIntervalSince($0.start))
        }
        all += RemindersStore.shared.items.map { Past(title: $0.title, date: $0.due ?? $0.completedAt ?? $0.createdAt, notes: String($0.notes.prefix(300)), isReminder: true) }
        return await matches(found, among: all, now: now)
    }

    static func matches(_ found: Found, among all: [Past], now: Date) async -> [Past] {
        func parts(_ s: String) -> [String] { s.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count > 2 } }
        func isCommon(_ w: String) -> Bool { common.contains { alike($0, w) } }
        let people = found.guests.map(\.chosen?.name).compactMap { $0 }.flatMap(parts) + found.guests.map(\.said).flatMap(parts)
        // What was said, and the same in the languages the calendar may be kept in.
        var asked = [parts(found.event.title)]
        var missing: [String] = []
        let own = ReplyWriting.language(of: found.event.title + " " + found.event.evidence)
        for code in Set((Locale.preferredLanguages + ["de", "en"]).map { String($0.prefix(2)) }) where code != own.prefix(2) {
            if let other = await SystemTranslator.translate(found.event.title, from: own, to: code) { asked.append(parts(other)) } else { missing.append(code) }
        }
        // Without the translator the model names the thing: "стоматолог" is a Zahnarzt.
        let names = missing.prefix(3).map { TranslateTarget.englishName(of: $0) }
        if !names.isEmpty, !asked[0].allSatisfy(isCommon), AIAssistant.isReady,
           let raw = try? await AIAssistant.complete(system: "The user message is the title of a calendar entry in \(TranslateTarget.englishName(of: own)). Write the same title in \(names.joined(separator: ", then in ")), one per line, with the usual everyday word. Nothing else.",
                                                     user: found.event.title, store: MailStore.shared, maxTokens: 60, temperature: 0) {
            asked += raw.split(whereSeparator: \.isNewline).map { parts(String($0)) }
        }
        var ranked: [(past: Past, score: Double)] = []
        for past in all {
            let there = parts(past.title)
            let same = asked.map { words in words.filter { w in !isCommon(w) && there.contains { alike($0, w) } }.count }.max() ?? 0
            let who = people.filter { p in there.contains { alike($0, p) } }.count
            guard same + who > 0, gives(past, found) else { continue }
            // Of equals the one with a place, then the latest.
            let age = past.date.map { abs(now.timeIntervalSince($0)) / (730 * 86400) } ?? 1
            ranked.append((past, Double(same * 2 + who * 2) + (past.place.isEmpty ? 0 : 1) + (past.isReminder ? 0 : 0.3) - min(age, 1)))
        }
        var seen = Set<String>()
        return ranked.sorted { $0.score > $1.score }.map(\.past)
            .filter { seen.insert($0.title.lowercased() + "|" + $0.place.lowercased()).inserted }.prefix(5).map { $0 }
    }

    /// Whether it knows something that was not said now.
    private static func gives(_ past: Past, _ found: Found) -> Bool {
        !past.place.isEmpty || !past.notes.isEmpty || past.title.count > found.event.title.count + 2
            || (past.length.map { abs($0 - 3600) > 60 } ?? false) && !found.lengthSaid
    }

    /// The draft with what the earlier one knows; the day, the hour and a place that was said stay.
    static func taking(_ past: Past, into draft: EventDraft, lengthSaid: Bool) -> EventDraft {
        var d = draft
        d.title = past.title
        if let length = past.length, length > 0, !lengthSaid, !d.allDay { d.end = d.start.addingTimeInterval(length) }
        func parts(_ s: String) -> [String] { s.split { !$0.isLetter && !$0.isNumber }.map(String.init) }
        // "In Berlin" is less than the address there.
        let said = parts(d.location), known = parts(past.place)
        if !past.place.isEmpty, said.allSatisfy({ w in known.contains { $0 == w || alike($0, w) } }) { d.location = past.place }
        if past.isReminder, d.notes.isEmpty { d.notes = past.notes }
        return d
    }

    #if DEBUG
    private static func madeUp(_ now: Date) -> [Past] {
        func ago(_ days: Double) -> Date { now.addingTimeInterval(-days * 86400) }
        return [
            Past(title: "Zahnarzt Dr. Weber", date: ago(200), place: "Musterstraße 5, 10115 Berlin", length: 1800),
            Past(title: "Zahnarzt Dr. Alt", date: ago(700), place: "Beispielweg 20, 10115 Berlin", length: 1800),
            Past(title: "Парикмахер у Лены", date: ago(40), place: "Beispielweg 12, 10117 Berlin", length: 2700),
            Past(title: "Встреча", date: ago(3), place: "Raum 5", length: 3600),
            Past(title: "Забрать велосипед из ремонта", date: ago(10), notes: "Квитанция 118, спросить Олега", isReminder: true),
            Past(title: "Math lecture", date: ago(5), place: "Raum C 101", length: 5400),
        ]
    }
    #endif
}
