import SwiftUI

/// A day a letter names, to be touched: with the event it would be.
struct LetterDate: Identifiable, Equatable {
    /// As the letter writes it.
    var said: String
    /// The words in front of it.
    var label: String
    var event: DetectedEvent
    var id: String { said }
}

extension MailEvents {
    /// The days still to come that a letter names, whatever they are about: the person says what is an event.
    static func datesToTouch(subject: String, body: String, sent: Date) -> [LetterDate] {
        let read = LetterDays(String(body.prefix(20_000)), sent: sent), cal = Calendar.current, today = cal.startOfDay(for: .now)
        var out: [LetterDate] = []
        for i in read.days.indices {
            let day = read.days[i]
            // "3/4" may be anything; a month's name, a year or the full stop of "14.01." make it a day.
            guard !day.closes, day.date >= today || (day.last ?? day.date) >= today, day.date < today.addingTimeInterval(2 * 365 * 86_400), !LetterDays.isAboutTheOrder(day.label),
                  day.said.range(of: #"\p{L}{3}|月|\d{4}|[./-]\d{1,2}[./-]\d{2}|\.$"#, options: .regularExpression) != nil,
                  !out.contains(where: { $0.said == day.said }) else { continue }
            var last = day.last ?? day.date
            if i + 1 < read.days.count, read.days[i + 1].closes, read.days[i + 1].date > day.date { last = read.days[i + 1].date }
            let time = LetterDays.time(on: day.date, read.hours(of: i, reach: 4), twoAreFromTo: false)
                ?? .init(start: day.date, end: cal.date(byAdding: .day, value: 1, to: last), allDay: true)
            // "We meet on …" is a sentence and no name.
            let line = read.lines[day.line], prose = LetterDays.has(String(line[..<day.range.lowerBound]), #"\b(on|at|by|am|den|der|dem|zum|bis|vom|le|du|au|el|il|al|em|dia|op|på|dnia|w|в|на|до|с|у|з|со)\s*(\p{L}{2,12}\.?,?\s*)?$|\p{Ll}\s*$"#) && !line[..<day.range.lowerBound].contains(":")
            let name = said(#"(thema|topic|subject|betreff|kurs|course|class|treffen|тема|курс|занятие|встреча|заняття|зустріч|sujet|cours|tema|curso|argomento|corso|temat|zajęcia|onderwerp|cursus|ämne|emne)"#, read.lines)
                ?? (prose ? nil : bookedNames(subject: subject, lines: read.lines, at: day.line, before: day.range.lowerBound).first { !$0.contains(": ") }) ?? cleanSubject(subject)
            var place = said(#"(treffpunkt|meeting (point|place)|место встречи|сбор|місце зустрічі|(lieu|point) de rendez-vous|punto de encuentro|punto d['’]incontro|ponto de encontro|miejsce spotkania|ontmoetingsplek|raum|room|зал|кабинет)"#, read.lines)
                ?? bookedPlace(lines: read.lines, at: day.line, not: [name])
            // Under the day there may be anything: "Topic: …", or how the letter goes on.
            if place.contains(": ") || prose && !read.lines.contains(where: { $0.contains(":") && $0.hasSuffix(place) }) { place = "" }
            out.append(LetterDate(said: day.said, label: day.label, event: DetectedEvent(
                source: .text, title: name.isEmpty ? String(localized: "Событие из письма") : name, start: time.start, end: time.end ?? time.start.addingTimeInterval(3600), allDay: time.allDay,
                location: place == name ? "" : place, notes: "", organizer: "", cancelled: false, repeatFrequency: nil, repeatInterval: 1, evidence: day.said, names: [name], url: meetingLink(in: body) ?? "")))
            if out.count == 12 { break }
        }
        return out
    }

    /// What stands after a word and a colon.
    private static func said(_ words: String, _ lines: [String]) -> String? {
        for line in lines {
            guard let r = line.range(of: "^" + words + #"\s*[:：]\s*"#, options: [.regularExpression, .caseInsensitive]) else { continue }
            let v = String(line[r.upperBound...])
            if (2...100).contains(v.count), v.contains(where: \.isLetter) { return v }
        }
        return nil
    }
}

/// How a sender writes about events, learnt from a day the person touched: the words before the day, before the title
/// and before the place. The next letter of this sender that is written so has its event found by itself. Kept on the
/// device only.
enum LearnedDates {
    struct Rule: Codable, Equatable {
        var label: String
        var title: String, titleLabel: String?
        var place: String, placeLabel: String?
        /// Without a word in front of the day only letters with such a subject are taken for the same.
        var subject: String
        func fits(_ other: String) -> Bool {
            let a = Set(words(subject)), b = Set(words(other))
            return !a.isEmpty && a.intersection(b).count * 2 >= max(a.count, b.count)
        }
        private func words(_ s: String) -> [String] { MailEvents.cleanSubject(s).lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init) }
    }

    private static let key = "learnedDates"
    private static let limit = 200

    static var all: [String: [Rule]] {
        get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([String: [Rule]].self, from: $0) } ?? [:] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }

    /// The last words in front of something, without marks: "Nächster Kurs am:" → "nächster kurs am".
    static func plain(_ s: String) -> String {
        s.lowercased().split(whereSeparator: { !$0.isLetter }).suffix(3).joined(separator: " ")
    }

    /// "Kurs: Yoga" → "kurs", when the letter has the value on a line with a word before it.
    private static func label(before value: String, in lines: [String]) -> String? {
        guard value.count > 1 else { return nil }
        for line in lines {
            guard let r = line.range(of: value, options: .caseInsensitive), r.upperBound == line.endIndex, line[..<r.lowerBound].trimmingCharacters(in: .whitespaces).hasSuffix(":") else { continue }
            let p = plain(String(line[..<r.lowerBound]))
            if !p.isEmpty { return p }
        }
        return nil
    }

    private static func value(after label: String, in lines: [String]) -> String? {
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), plain(String(line[..<colon])) == label else { continue }
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if (1...120).contains(v.count) { return v }
        }
        return nil
    }

    static func learn(from sender: String, date: LetterDate, subject: String, body: String, title: String, place: String) {
        let lines = LetterDays(body, sent: .now).lines
        let rule = Rule(label: plain(date.label), title: title, titleLabel: label(before: title, in: lines), place: place, placeLabel: label(before: place, in: lines), subject: subject)
        var rules = all, mine = (rules[sender.lowercased()] ?? []).filter { $0.label != rule.label }
        mine.append(rule)
        rules[sender.lowercased()] = Array(mine.suffix(3))
        if rules.count > limit, let any = rules.keys.first(where: { $0 != sender.lowercased() }) { rules[any] = nil }
        all = rules
    }

    static func knows(_ sender: String) -> Bool { all[sender.lowercased()] != nil }

    static func events(from sender: String, subject: String, body: String, sent: Date) -> [DetectedEvent] {
        guard let rules = all[sender.lowercased()] else { return [] }
        let dates = MailEvents.datesToTouch(subject: subject, body: body, sent: sent), lines = LetterDays(body, sent: sent).lines
        for rule in rules.reversed() {
            guard let d = rule.label.isEmpty ? (dates.count == 1 && rule.fits(subject) ? dates.first : nil) : dates.first(where: { plain($0.label) == rule.label }) else { continue }
            var e = d.event
            e.title = rule.titleLabel.flatMap { value(after: $0, in: lines) } ?? (rule.title == MailEvents.cleanSubject(rule.subject) ? MailEvents.cleanSubject(subject) : rule.title)
            e.names = [e.title]
            e.location = rule.placeLabel.flatMap { value(after: $0, in: lines) } ?? rule.place
            return [e]
        }
        return []
    }
}

/// The editor for a touched day; what the person makes of it is remembered for the sender's next letters.
struct MakesEvents: ViewModifier {
    let message: MessageHeader
    let words: String
    @Binding var date: LetterDate?
    @State private var draft: EventDraft?
    @State private var asked: LetterDate?
    /// The events around that day before the editor came up: a new one is the one it made.
    @State private var before: Set<String> = []

    func body(content: Content) -> some View {
        content
            .onChange(of: date) { _, now in
                guard let now else { return }
                date = nil
                Haptics.play(.selection)
                Task {
                    await CalendarStore.shared.ready()
                    before = Set(await near(now.event).map(\.id))
                    var d = EventDraft(now.event, calendarID: CalendarStore.shared.defaultCalendarID)
                    if d.url.isEmpty, !message.messageId.isEmpty { d.url = LetterLink.to(message) }
                    asked = now
                    draft = d
                }
            }
            .sheet(item: $draft, onDismiss: { Task { await learn() } }) { d in
                EventEditorView(model: CalendarStore.shared, draft: d) { draft = nil }
                    #if os(macOS)
                    .frame(minWidth: 440, minHeight: 560)
                    #endif
            }
    }

    private func near(_ e: DetectedEvent) async -> [CalEvent] {
        await CalendarStore.shared.eventsEverywhere(from: e.start.addingTimeInterval(-40 * 86_400), to: e.end.addingTimeInterval(40 * 86_400))
    }

    /// Nothing is said by the editor: whether the event was kept shows in the calendar.
    private func learn() async {
        guard let asked else { return }
        self.asked = nil
        let model = CalendarStore.shared, link = message.messageId.isEmpty ? "" : LetterLink.to(message)
        for wait in [0.5, 1.5, 4] {
            try? await Task.sleep(for: .seconds(wait))
            guard let kept = await near(asked.event).first(where: { e in
                guard !before.contains(e.id) else { return false }
                let url = e.remote?.url ?? model.ekEvent(for: e)?.url?.absoluteString ?? ""
                return !url.isEmpty && (url == link || url == asked.event.url)
            }) else { continue }
            LearnedDates.learn(from: message.fromAddr, date: asked, subject: message.subject, body: words, title: kept.title, place: kept.location)
            // A later letter of the conversation that moves it finds it.
            let ids = ([message.messageId, message.inReplyTo] + message.references.split(whereSeparator: \.isWhitespace).map(String.init))
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")) }.filter { !$0.isEmpty }.map { "id:" + $0 }
            let orders = MailEventLinks.orderNumbers(in: message.subject + "\n" + words).map { "order:" + $0 }
            MailEventLinks.remember(keys: ids + orders, title: kept.title, start: kept.start, end: kept.end, location: kept.location, url: link, notes: "", letter: message.dateUnix)
            return
        }
    }
}

enum LetterDateLinks {
    static let scheme = "gm-day"
    static func index(_ url: URL) -> Int? { url.scheme == scheme ? Int(url.absoluteString.dropFirst(scheme.count + 1)) : nil }

    /// Underlines the days in the page, as Apple Mail does with what it recognises, and makes the numbers and
    /// addresses blue links where the page is black on white. Only the app's own script runs there.
    static func script(_ marks: [LetterMark]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: marks.map { ["s": $0.said, "h": $0.link] }), let json = String(data: data, encoding: .utf8) else { return nil }
        return """
        (function(d){
          if(!document.body)return 0;
          var skip={SCRIPT:1,STYLE:1,TEXTAREA:1,NOSCRIPT:1,TITLE:1},c=0,own=/rgba\\(0, 0, 0, 0\\)|transparent/.test(getComputedStyle(document.body).backgroundColor);
          var re=d.map(function(s){return new RegExp(s.s.replace(/[.*+?^${}()|[\\]\\\\]/g,'\\\\$&').replace(/\\s+/g,'\\\\s+'));});
          var w=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT),n,all=[];
          while((n=w.nextNode())){var p=n.parentNode;if(p&&!skip[p.nodeName]&&!(p.closest&&p.closest('a,#gm-line')))all.push(n);}
          while(all.length&&c<90){
            n=all.shift();
            for(var i=0;i<re.length;i++){
              var m=re[i].exec(n.nodeValue);if(!m||!m[0])continue;
              var mid=n.splitText(m.index),rest=mid.splitText(m[0].length),a=document.createElement('a'),h,q;
              h=d[i].h,q=(getComputedStyle(n.parentNode).color.match(/[\\d.]+/g)||[0,0,0]).map(Number);
              a.href=h;a.className='gm-day';
              a.style.cssText=h.indexOf('\(scheme):')===0?'color:inherit;text-decoration:underline;text-decoration-color:rgba(128,128,128,.9);text-underline-offset:2px;-webkit-touch-callout:none':
                (own||q[0]+q[1]+q[2]<330?'color:-apple-system-blue;text-decoration:none':'color:inherit;text-decoration:underline;text-underline-offset:2px');
              mid.parentNode.insertBefore(a,mid);a.appendChild(mid);
              all.unshift(n,rest);c++;break;
            }
          }
          return c;
        })(\(json))
        """
    }

    /// Takes the marks away again: a translation looks for the letter's words as they stood.
    static let clear = """
    [].forEach.call(document.querySelectorAll('a.gm-day'),function(a){var p=a.parentNode;while(a.firstChild)p.insertBefore(a.firstChild,a);p.removeChild(a);p.normalize();});
    """
}
