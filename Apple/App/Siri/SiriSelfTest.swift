#if DEBUG
import AppIntents
import Foundation

/// A run by the UI tests with `GM_UITEST_SIRI`: Siri's actions one after another on invented things, as the system calls
/// them. What each did is written where the test reads it. What asks for a yes first cannot be answered from here.
@available(iOS 27.0, macOS 27.0, *)
@MainActor
enum SiriSelfTest {
    static func run(into file: String) async {
        var out: [String] = []
        func check(_ what: String, _ work: () async throws -> String?) async {
            do { out.append(try await work().map { "BAD \(what): \($0)" } ?? "ok \(what)") } catch { out.append("BAD \(what): \(MailStore.text(for: error))") }
        }
        func want(_ ok: Bool, _ said: Any) -> String? { ok ? nil : "\(said)" }
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: .now))!
        let nine = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)!

        await check("repeats") {
            for r in ["FREQ=DAILY", "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,FR", "FREQ=MONTHLY;BYDAY=-1FR", "FREQ=YEARLY;COUNT=5"] {
                guard let rule = SiriTalk.rule(r), SiriTalk.rrule(rule) == r else { return "\(r) came back as \(SiriTalk.rule(r).flatMap(SiriTalk.rrule) ?? "nothing")" }
            }
            return nil
        }
        await check("reminder") {
            let list = SiriCreateReminderList()
            (list.type, list.name) = (.standard, "Siri list")
            guard let home = try await list.perform().value else { return "no list" }
            let new = SiriCreateReminder()
            (new.title, new.list, new.note, new.isFlagged, new.images, new.tags, new.urls) = ("Call the dentist", home, AttributedString("About Friday"), true, [], ["health"], [URL(string: "https://dentist.test")!])
            new.dueDate = SiriTalk.components(nine, allDay: false)
            guard let r = try await new.perform().value, let kept = RemindersStore.shared.reminder(id: r.id) else { return "not kept" }
            if let bad = want(kept.due == nine && !kept.dueAllDay && kept.flagged && kept.tags == ["health"] && kept.listKey == home.id && kept.notes == "About Friday" && kept.url == "https://dentist.test", kept) { return bad }
            let change = SiriUpdateReminder()
            (change.target, change.title, change.dueDate) = (r, "Call the doctor", SiriTalk.components(tomorrow, allDay: true))
            guard let again = try await change.perform().value, let now = RemindersStore.shared.reminder(id: again.id) else { return "lost by the change" }
            if let bad = want(now.title == "Call the doctor" && now.dueAllDay && now.flagged, now) { return bad }
            let tick = SiriUpdateReminder()
            (tick.target, tick.isCompleted) = (again, true)
            let done = try await tick.perform().value
            let found = try await SiriReminder.SiriReminderQuery().entities(matching: "doctor")
            return want(done?.isCompleted == true && found.contains { $0.id == again.id }, "ticked \(done?.isCompleted ?? false), found \(found.count)")
        }
        await check("note") {
            let new = SiriCreateNote()
            (new.name, new.content, new.attachments, new.isPinned) = (AttributedString("Holiday ideas"), AttributedString("Lisbon"), [], true)
            guard let n = try await new.perform().value else { return "no note" }
            let more = SiriAppendToNote()
            (more.target, more.content) = (n, AttributedString("Take the passport"))
            guard let after = try await more.perform().value, let kept = NotesStore.shared.notes[after.id] else { return "not kept" }
            if let bad = want(kept.pinned && kept.title == "Holiday ideas" && kept.lines.map(\.text).filter { !$0.isEmpty } == ["Holiday ideas", "Lisbon", "Take the passport"], kept.lines.map(\.text)) { return bad }
            let change = SiriUpdateNote()
            (change.target, change.name, change.isPinned) = (after, AttributedString("Trip"), false)
            let now = try await change.perform().value.flatMap { NotesStore.shared.notes[$0.id] }
            return want(now?.title == "Trip" && now?.pinned == false && now?.plainText.contains("Lisbon") == true, now?.lines.map(\.text) ?? [])
        }
        await check("locked note") {
            let n = NotesStore.shared.new(lines: [NoteLine(.title, "Safe"), NoteLine(.body, "the secret words")])
            NotesStore.shared.change([n.id]) { $0.sealed = Data([1]) }
            guard let locked = NotesStore.shared.notes[n.id], locked.isLocked else { return "not locked" }
            let told = SiriNote(locked)
            if told.content != nil { return "its words are told" }
            let more = SiriAppendToNote()
            (more.target, more.content) = (told, AttributedString("more"))
            do { _ = try await more.perform(); return "written into" } catch { return want(NotesStore.shared.notes[n.id]?.plainText.contains("more") == false, "changed") }
        }
        await check("event") {
            let model = CalendarStore.shared
            _ = await model.create(calendar: "Siri", rgb: [0.2, 0.5, 0.9], in: "dav|local")
            var home: SiriCalendar?
            for _ in 0..<50 where home == nil {
                home = try await SiriCalendar.SiriCalendarQuery().entities(matching: "Siri").first
                if home == nil { try await Task.sleep(for: .milliseconds(200)) }
            }
            guard let home else { return "no calendar" }
            let new = SiriCreateEvent()
            (new.title, new.startDate, new.calendar, new.isAllDay, new.attendees, new.location) = ("Dinner by Siri", nine, home, false, [], .address("Main Street 1"))
            new.recurrence = SiriTalk.rule("FREQ=WEEKLY")
            guard let e = try await new.perform().value, e.id != SiriEvent.unread else { return "not kept" }
            if let bad = want(e.startDate == nine && e.location?.words == "Main Street 1" && e.recurrence != nil, "\(e.startDate) \(e.location?.words ?? "-") \(e.recurrence as Any)") { return bad }
            let change = SiriUpdateEvent()
            (change.event, change.startDate, change.title) = (e, nine.addingTimeInterval(3600), "Late dinner")
            guard let moved = try await change.perform().value else { return "lost by the change" }
            return want(moved.id != SiriEvent.unread && moved.title == "Late dinner" && moved.startDate == nine.addingTimeInterval(3600) && moved.endDate.timeIntervalSince(moved.startDate) == e.endDate.timeIntervalSince(e.startDate),
                        "\(moved.title) \(moved.startDate)–\(moved.endDate)")
        }
        await check("draft") {
            let new = SiriCreateDraft()
            (new.to, new.cc, new.bcc, new.attachments) = (IntentSupport.people(from: "Tom Berger <tom@friends.test>"), [], [], [])
            (new.subject, new.body) = ("Late", AttributedString("Ten minutes late"))
            guard let d = try await new.perform().value else { return "no draft" }
            let change = SiriUpdateDraft()
            (change.target, change.subject) = (d, "A little late")
            _ = try await change.perform()
            let l = try SiriDrafts.letter(d.id)
            if let bad = want(l.subject == "A little late" && l.text == "Ten minutes late" && l.to.first?.contains("tom@friends.test") == true, "\(l.subject) \(l.to)") { return bad }
            let gone = SiriDeleteDraft()
            gone.entities = [d]
            _ = try await gone.perform()
            return want(!SiriDrafts.all().contains { $0.id == l.id }, "still there")
        }
        await check("person") {
            let found = await PeopleSiri.find("Klein")
            return want(found.contains { $0.name == "Peter Klein" }, found.map(\.name))
        }
        await check("search") {
            let find = SiriSearchInApp()
            find.criteria = StringSearchCriteria(term: "Exam")
            _ = try await find.perform()
            return nil
        }
        try? out.joined(separator: "\n").write(toFile: file, atomically: true, encoding: .utf8)
    }
}
#endif
