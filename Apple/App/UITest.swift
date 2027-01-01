#if DEBUG
import Contacts
import EventKit
import UserNotifications

/// Every question to the person for contacts, calendars, reminders and notifications is answered "denied"
/// before it reaches the system. Returns what could not be replaced: then the app could still ask.
enum SystemQuestions {
    static func denyAll() -> [String] {
        var missing: [String] = []
        func replace(_ cls: AnyClass, _ name: String, onClass: Bool = false, _ block: Any) {
            let sel = NSSelectorFromString(name)
            guard let m = onClass ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel) else { missing.append(name); return }
            method_setImplementation(m, imp_implementationWithBlock(block))
        }
        let denied: @convention(block) (AnyObject, Int) -> Int = { _, _ in 2 }
        let refuse: @convention(block) (AnyObject, Int, @escaping @convention(block) (Bool, NSError?) -> Void) -> Void = { _, _, done in done(false, nil) }
        let refuseAll: @convention(block) (AnyObject, @escaping @convention(block) (Bool, NSError?) -> Void) -> Void = { _, done in done(false, nil) }
        replace(CNContactStore.self, "authorizationStatusForEntityType:", onClass: true, denied)
        replace(CNContactStore.self, "requestAccessForEntityType:completionHandler:", refuse)
        replace(EKEventStore.self, "authorizationStatusForEntityType:", onClass: true, denied)
        replace(EKEventStore.self, "requestFullAccessToEventsWithCompletion:", refuseAll)
        replace(EKEventStore.self, "requestFullAccessToRemindersWithCompletion:", refuseAll)
        replace(UNUserNotificationCenter.self, "requestAuthorizationWithOptions:completionHandler:", refuse)
        return missing
    }
}

/// A run by the UI tests (`Apple/UITests`), in the simulator only: made-up mailboxes on a server inside the
/// test, a mail folder of its own, settings as after a first installation. What the simulator's app had
/// before is put back at its next ordinary start.
enum UITest {
    #if targetEnvironment(simulator)
    static let server = ProcessInfo.processInfo.environment["GM_UITEST"]
    #else
    static let server: String? = nil
    #endif

    private static let environment = ProcessInfo.processInfo.environment
    /// A folder of notes that the page "Import Notes" reads by itself: the system's file window belongs to another app.
    static let notes = server == nil ? nil : environment["GM_UITEST_NOTES"]

    private static let kept = URL.documentsDirectory.appending(path: "settings-before-uitest.plist")

    /// Before anything else of the app runs.
    static func begin() {
        guard let domain = Bundle.main.bundleIdentifier else { return }
        let d = UserDefaults.standard
        guard server != nil else {
            #if targetEnvironment(simulator)
            if let old = NSDictionary(contentsOf: kept) as? [String: Any] {
                d.setPersistentDomain(old, forName: domain)
                try? FileManager.default.removeItem(at: kept)
            }
            #endif
            return
        }
        if !FileManager.default.fileExists(atPath: kept.path) {
            (d.persistentDomain(forName: domain) as NSDictionary?)?.write(to: kept, atomically: true)
        }
        // The second start of a test that looks at what the app remembers.
        if environment["GM_UITEST_KEEP"] == nil { d.removePersistentDomain(forName: domain) }
        // The pictures: at the end of a month the invented week stands in the next one.
        if environment["GM_UITEST_STORE"] != nil, Calendar.current.component(.day, from: .now) > 20 {
            var place = CalendarPlace.now
            place.month += 1
            place.keep()
        }
        let missing = SystemQuestions.denyAll()
        if !missing.isEmpty { print("UITEST could not silence", missing); exit(4) }
    }

    #if os(iOS)
    nonisolated(unsafe) private static var left = false
    /// `GM_UITEST_TAP`: a touch on the notice of the letter with this subject. The app was not running, or, with
    /// `GM_UITEST_TAP_BACK`, waits in the background: told at the moment the system tells it.
    @MainActor static func tapNotice() {
        guard server != nil, let subject = environment["GM_UITEST_TAP"] else { return }
        func tap() {
            let store = MailStore.shared
            for a in store.accounts {
                let rows = (try? store.engine.cachedMessages(accountId: a.id, mailbox: "INBOX", limit: 100, offset: 0, sort: .dateNewest)) ?? []
                guard let m = rows.first(where: { $0.subject == subject }) else { continue }
                return NotificationRouter.open(["account": m.accountId, "mailbox": m.mailbox, "uid": NSNumber(value: m.uid)])
            }
            // Pushed, and not on the phone yet: the notice knows its subject and sender only.
            guard let a = store.accounts.first else { return }
            NotificationRouter.open(["account": a.id, "mailbox": "INBOX", "uid": NSNumber(value: 4_000_000), "subj": subject, "from": "Tom Berger"])
        }
        guard environment["GM_UITEST_TAP_BACK"] != nil else { return tap() }
        // A start tells of coming to the front as well.
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in left = true }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in
            if left { left = false; MainActor.assumeIsolated(tap) }
        }
    }

    /// `GM_UITEST_HANDOFF`: what the app offered to other devices when it last went to the background is handed to it at
    /// this start, as from a device where the mailbox and the letter have other numbers. `GM_UITEST_HANDOFF_MID`: another letter.
    @MainActor static func handOver() {
        guard server != nil, let asked = environment["GM_UITEST_HANDOFF"] else { return }
        let key = "uitestHandoff"
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { if let now = HandoffDesk.shared.offered { UserDefaults.standard.set(now, forKey: key) } }
        }
        guard asked == "take", let kept = UserDefaults.standard.dictionary(forKey: key), let type = kept["type"] as? String, var info = kept["info"] as? [String: Any] else { return }
        if info["account"] != nil { (info["account"], info["uid"]) = ("of-the-other-device", NSNumber(value: 4_000_000)) }
        if let mid = environment["GM_UITEST_HANDOFF_MID"] { info["mid"] = mid }
        let activity = NSUserActivity(activityType: type)
        activity.userInfo = info
        HandoffArrival.take(activity)
    }
    #endif

    /// 2026-12-25: an event put into the calendar from a letter and then changed by hand was offered to be changed back.
    @MainActor
    private static func changedByHand(_ store: MailStore) async -> String {
        let model = CalendarStore.shared
        _ = await model.create(calendar: "UI test", rgb: [0.2, 0.5, 0.9], in: "dav|local")
        var calendar: String?
        for _ in 0..<50 where calendar == nil {
            calendar = model.sources.flatMap(\.calendars).first { $0.title == "UI test" }?.id
            if calendar == nil { try? await Task.sleep(for: .milliseconds(200)) }
        }
        guard let calendar else { return "no calendar" }
        let start = Calendar.current.date(bySettingHour: 19, minute: 30, second: 0, of: .now.addingTimeInterval(20 * 86_400))!
        func reader(_ id: String, after hours: Int64, _ text: String) -> LetterReader {
            let m = MessageHeader(accountId: "t", mailbox: "INBOX", uid: UInt32(hours + 10), subject: "Winter Gala", fromName: "Hall", fromAddr: "tickets@hall.test", toAddrs: "", ccAddrs: "", replyTo: "",
                                  messageId: "<\(id)@hall.test>", inReplyTo: id == "a" ? "" : "<a@hall.test>", references: "", dateUnix: Int64(Date.now.timeIntervalSince1970) + hours * 3600, seen: true,
                                  flagged: false, hasAttachments: false, preview: "", size: 0)
            return LetterReader(message: m, letter: MessageBody(uid: 1, html: nil, text: text, attachments: []), store: store, words: text)
        }
        func event(_ minutes: Double, place: String = "Hall") -> DetectedEvent {
            let at = start.addingTimeInterval(minutes * 60)
            return DetectedEvent(source: .ticket, title: "Winter Gala", start: at, end: at.addingTimeInterval(7200), allDay: false, location: place, notes: "", organizer: "", cancelled: false,
                                 repeatFrequency: nil, repeatInterval: 1, evidence: "")
        }
        let first = reader("a", after: 0, "Your tickets"), said = event(0)
        guard await first.add(said, to: calendar, among: [said], tickets: []) else { return "not added" }
        var out: [String] = []
        func held() async -> CalEvent? {
            await model.eventsEverywhere(from: start.addingTimeInterval(-40 * 86_400), to: start.addingTimeInterval(40 * 86_400)).first { $0.title.hasPrefix("Winter Gala") }
        }
        func change(_ edit: (inout EventDraft) -> Void) async {
            guard let e = await held() else { out.append("not there to change"); return }
            var d = EventDraft(remote: e)
            edit(&d)
            let error = await model.saveRemote(d, futures: false), now = await held()?.start
            if error != nil || now != d.start { out.append("WRONG saved: \(error ?? "yes"), \(d.start) and there is \(String(describing: now))") }
        }
        func look(_ what: String, _ r: LetterReader, _ e: DetectedEvent, offered: Bool) async {
            let c = await r.compare([e]), got = c.changed[e.id] != nil, there = c.there.contains(e.id)
            out.append("\(got == offered && there != offered ? "ok" : "WRONG") \(what): offered \(got), there \(there)" + (got == offered ? "" : " \(String(describing: c.changed[e.id])) all \(await model.eventsEverywhere(from: start.addingTimeInterval(-40 * 86_400), to: start.addingTimeInterval(40 * 86_400)).filter { $0.title.hasPrefix("Winter") }.map(\.start))"))
        }
        await look("as added", first, said, offered: false)
        await change { $0.start += 45 * 60; $0.end += 45 * 60 }
        await look("moved by hand, its own letter", first, said, offered: false)
        await look("moved by hand, the tickets come", reader("b", after: 1, "Your tickets for the Winter Gala"), said, offered: false)
        await look("moved by hand, a later letter names the doors", reader("c", after: 2, "See you at the Winter Gala"), event(-30), offered: false)
        await look("moved by hand, a later letter says it was moved", reader("d", after: 3, "The Winter Gala has been postponed, the new time is 21:30"), event(120), offered: true)
        await change { $0.location = "Back door"; $0.title = "Winter Gala with Grandma" }
        await look("renamed and another place", first, said, offered: false)
        await change { $0.start += 10 * 86_400; $0.end += 10 * 86_400 }
        await look("ten days later", first, said, offered: false)
        await change { $0.start = start; $0.end = start.addingTimeInterval(7200); $0.location = "Hall"; $0.title = "Winter Gala" }
        await look("as it was, a later letter with another time", reader("e", after: 4, "Winter Gala at 20:30"), event(60), offered: true)
        await look("as it was, an earlier letter with another time", reader("f", after: -4, "Winter Gala at 20:30"), event(60), offered: false)
        return out.joined(separator: "\n")
    }

    /// An event of today that leads to a letter, in a calendar of the app's own.
    @MainActor
    private static func addEvent(link: String) async {
        let model = CalendarStore.shared
        _ = await model.create(calendar: "UI test", rgb: [0.2, 0.5, 0.9], in: "dav|local")
        for _ in 0..<50 {
            if let c = model.sources.flatMap(\.calendars).first(where: { $0.title == "UI test" }) {
                let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: .now)!
                var draft = EventDraft(start: noon, end: noon.addingTimeInterval(3600), calendarID: c.id)
                draft.title = "Dentist"
                draft.url = link
                if let error = await model.saveRemote(draft, futures: false) { print("UITEST event:", error) }
                // And reminders of today, one of them for every day.
                for (title, rule, hour) in [("Water the plants", "FREQ=DAILY", 14), ("Call the bank", "", 16)] {
                    var r = Reminder(accountID: "local", listID: "reminders")
                    r.title = title
                    r.rrule = rule
                    r.due = Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: .now)
                    if let error = await RemindersStore.shared.save(r) { print("UITEST reminder:", error) }
                }
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        print("UITEST event: no calendar")
    }

    /// Tickets the person has put in the calendar by hand, under a name of their own: "name|unix time".
    @MainActor
    private static func addHeld(_ what: String) async {
        let parts = what.split(separator: "|").map(String.init), model = CalendarStore.shared
        guard parts.count == 2, let at = Double(parts[1]) else { return }
        _ = await model.create(calendar: "Theatre", rgb: [0.2, 0.5, 0.9], in: "dav|local")
        for _ in 0..<50 {
            if let c = model.sources.flatMap(\.calendars).first(where: { $0.title == "Theatre" }) {
                let start = Date(timeIntervalSince1970: at)
                var draft = EventDraft(start: start, end: start.addingTimeInterval(9000), calendarID: c.id)
                draft.title = parts[0]
                if let error = await model.saveRemote(draft, futures: false) { print("UITEST held:", error) }
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Invented meetings, one of them every week, in a calendar of the app's own.
    @MainActor
    static func addMeetings() async {
        let model = CalendarStore.shared, cal = Calendar.current
        guard let c = model.sources.flatMap(\.calendars).first(where: { $0.title == "Own" }) else { return }
        for (title, days, hour, place, notes, weekly) in [("Design review, part 1; plan", 3, 10, "Room 4, Hauptstraße 5", "Join: https://meet.google.com/abc-defg-hij\nBring the \\ drafts", true),
                                                          ("Обед с командой – обсудить планы на следующий год и поездку в горы", 1, 13, "Café Größenwahn", "", false)] {
            let start = cal.date(bySettingHour: hour, minute: 0, second: 0, of: cal.date(byAdding: .day, value: days, to: .now)!)!
            var draft = EventDraft(start: start, end: start.addingTimeInterval(3600), calendarID: c.id)
            draft.title = title
            draft.location = place
            draft.notes = notes
            if weekly { draft.repeatChoice = .weekly }
            if let error = await model.saveRemote(draft, futures: false) { print("UITEST meeting:", error) }
        }
        try? await Task.sleep(for: .seconds(2))
    }

    /// A whole day of every kind: holidays and another calendar by address, and an own event.
    @MainActor
    static func addAllDays(server: String) async {
        let model = CalendarStore.shared
        for (file, name) in [("holidays", "Holidays in Testland"), ("sport", "Sport")] {
            if let error = await model.subscribe(url: "\(server)/\(file).ics", name: name) { print("UITEST feed:", error) }
        }
        _ = await model.create(calendar: "Own", rgb: [0.2, 0.5, 0.9], in: "dav|local")
        for _ in 0..<50 {
            if let c = model.sources.flatMap(\.calendars).first(where: { $0.title == "Own" }) {
                let day = Calendar.current.startOfDay(for: .now)
                var draft = EventDraft(start: day, end: day, calendarID: c.id)
                draft.title = "Day off"
                draft.allDay = true
                if let error = await model.saveRemote(draft, futures: false) { print("UITEST all-day:", error) }
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// A week of an invented person, for the pictures of the App Store (`Tools/store-screenshots.sh`).
    @MainActor
    private static func addStoreWeek() async {
        let model = CalendarStore.shared, cal = Calendar.current
        for (name, rgb) in [("Home", [0.20, 0.48, 0.96]), ("Work", [0.95, 0.55, 0.15]), ("Family", [0.22, 0.70, 0.42])] { _ = await model.create(calendar: name, rgb: rgb, in: "dav|local") }
        func id(_ name: String) -> String? { model.sources.flatMap(\.calendars).first { $0.title == name }?.id }
        for _ in 0..<50 where id("Family") == nil { try? await Task.sleep(for: .milliseconds(100)) }
        let week: [(String, String, Int, Double, Double, String)] = [
            ("Team breakfast", "Work", 0, 9, 1, "Kitchen, 2nd floor"), ("Design review", "Work", 0, 11, 1, "Room 4"), ("Lunch with Tom", "Home", 0, 13, 1, "Café Linden"),
            ("Pick up Mia from school", "Family", 0, 15.5, 0.5, ""), ("Yoga", "Home", 0, 18, 1, "Studio Nord"), ("Dentist", "Home", 1, 10, 0.75, "Dr. Beispiel"),
            ("Project plan", "Work", 1, 14, 1.5, "Room 2"), ("Swimming", "Family", 2, 16, 1.5, "Pool"), ("Call with Clara", "Work", 2, 9.5, 0.5, ""),
            ("Game night", "Home", 3, 19, 3, "At Tom’s"), ("Winter concert", "Family", 4, 17, 2, "School hall"), ("Farmers’ market", "Home", 5, 10, 1.5, "Old Square"),
            ("Dinner with grandparents", "Family", 6, 18, 2, ""), ("Planning", "Work", 7, 10, 1, "Room 4"), ("Haircut", "Home", 9, 12, 0.5, ""), ("Museum", "Family", 12, 11, 2, "City Museum"),
            ("Planning", "Work", -1, 10, 1, "Room 4"), ("Running", "Home", -2, 8, 1, "Park"), ("Parents’ evening", "Family", -4, 18, 1, "School"), ("Workshop", "Work", -6, 13, 3, "")]
        for (title, calendar, days, hour, long, place) in week {
            guard let c = id(calendar), let day = cal.date(byAdding: .day, value: days, to: cal.startOfDay(for: .now)) else { continue }
            let start = day.addingTimeInterval(hour * 3600)
            var draft = EventDraft(start: start, end: start.addingTimeInterval(long * 3600), calendarID: c)
            draft.title = title
            draft.location = place
            if let error = await model.saveRemote(draft, futures: false) { print("UITEST store event:", error) }
        }
        for (title, days, hour, flagged) in [("Water the plants", 0, 17.0, false), ("Send the plan to Clara", 0, 16, true), ("Book the train to Hamburg", 1, 12, false), ("Buy a present for Mia", 2, 18, true),
                                             ("Return the library books", 3, 10, false), ("Pay the electricity bill", 5, 9, false)] {
            var r = Reminder(accountID: "local", listID: "reminders")
            r.title = title
            r.flagged = flagged
            r.due = cal.date(byAdding: .day, value: days, to: cal.startOfDay(for: .now))
            // Today without an hour: it would be late, and red, in the evening.
            if days == 0 { r.dueAllDay = true } else { r.due?.addTimeInterval(hour * 3600) }
            if title.contains("present") { r.place = ReminderPlace(title: "Old Square Market", latitude: 52.5219, longitude: 13.4132) }
            if let error = await RemindersStore.shared.save(r) { print("UITEST store reminder:", error) }
        }
        // The simulator keeps the notes: once is enough.
        await NotesStore.shared.load()
        guard !NotesStore.shared.folders.contains(where: { $0.name == "Trips" }) else { return }
        let notes = NotesStore.shared, trips = notes.addFolder("Trips").id
        _ = notes.addFolder("Recipes")
        func note(_ title: String, _ lines: [NoteLine], in folder: String? = nil, pinned: Bool = false, hours: Double) {
            var n = Note(folder: folder ?? NoteFolder.first, lines: [NoteLine(.title, title)] + lines)
            n.pinned = pinned
            n.modified = .now.addingTimeInterval(-hours * 3600)
            n.created = n.modified
            notes.add(n)
        }
        func check(_ text: String, _ done: Bool = false) -> NoteLine { var l = NoteLine(.check, text); l.done = done; return l }
        note("Lentil soup", [NoteLine(.body, "Red lentils, carrots, ginger, coconut milk. Twenty minutes.")], hours: 60)
        note("Ideas for the garden", [NoteLine(.body, "Lavender by the wall, tomatoes where the sun stays longest.")], hours: 30)
        note("Books to read", [NoteLine(.body, "Ask Lena for the one about lighthouses.")], hours: 9)
        note("Weekend in Hamburg", [NoteLine(.body, "Train on Saturday at 8:12, back on Sunday evening."), check("Book the hotel", true), check("Tickets for the harbour tour", true), check("Pack the raincoats"),
                                    check("Ask Tom about the café"), NoteLine(.body, "Mia wants to see the model railway.")], in: trips, pinned: true, hours: 1)
        await notes.written()
    }

    /// What is wrong, a line each.
    @MainActor
    private static func check() -> [String] {
        var wrong: [String] = []
        func same<T: Equatable>(_ what: String, _ got: T, _ want: T) { if got != want { wrong.append("\(what): \(got), not \(want)") } }
        if let bad = MissingAttachment.check() { wrong.append(bad) }
        wrong += Addressed.check() + MailEvents.check() + Upcoming.check() + ParcelSamples.check()
        for (full, first) in [("Maximilian Berger", "Maximilian"), ("Berger, Maximilian", "Maximilian"), ("Prof. Weber", "Prof. Weber"), ("\"Anna\"", "Anna"),
                              ("shop@x.test", ""), ("", ""), ("Dr. Anna Keller", "Anna")] { same("first name of \(full)", LetterTemplate.firstName(full), first) }
        // The model's word on a letter, and what is made of it: a person stays a person.
        for (name, address, said, kind) in [("Tom Berger", "tom@friends.test", MailCategory.transactions, MailCategory.primary), ("Jürgen Groß", "j.gross@firma.test", .updates, .primary),
                                            ("Lena", "lena77@gmail.com", .updates, .primary), ("Tom Berger", "tom@friends.test", .promotions, .promotions),
                                            ("Shop", "shop@shop.test", .transactions, .transactions), ("City Theatre", "tickets@citytheatre.test", .transactions, .transactions),
                                            ("Order Desk", "order@shop.test", .transactions, .transactions)] {
            let m = MessageHeader(accountId: "t", mailbox: "INBOX", uid: 1, subject: "Tent for Sunday", fromName: name, fromAddr: address, toAddrs: "", ccAddrs: "", replyTo: "", messageId: "",
                                  inReplyTo: "", references: "", dateUnix: 0, seen: false, flagged: false, hasAttachments: false, preview: "", size: 0)
            same("the kind of \(address)", MailCategorizer.settled(said, m), kind)
        }
        let t = LetterTemplate(text: "Hello, {name}!\nBye {имя}")
        same("a text with a name", t.filled(name: "Tom"), "Hello, Tom!\nBye Tom")
        same("a text without one", t.filled(name: ""), "Hello!\nBye")
        for name in ["Праздники: Германия", "Holidays in Germany", "Deutsche Feiertage", "Jours fériés en France", "Festività in Italia", "日本の祝日", "中国节假日",
                     "Свята України", "Dny – svátky", "Święta w Polsce", "Días festivos en España", "Praznici u Hrvatskoj", "Nederlandse feestdagen"] {
            same("holidays in \(name)", AllDaySign.holdsHolidays(name), true)
        }
        for name in ["Sport", "Calendar", "Работа", "Festival", "Birthdays", "Arbeit"] { same("holidays in \(name)", AllDaySign.holdsHolidays(name), false) }
        #if os(iOS)
        // Only a server of one's own may put words on the island.
        UserDefaults.standard.set("https://push.example.test", forKey: PushRelay.urlKey)
        defer { UserDefaults.standard.removeObject(forKey: PushRelay.urlKey) }
        for id in ["uitest-0", "uitest-1"] {
            Delivery.set(AccountDelivery(push: true, detail: .full), for: id)
            MailIsland.set(id, on: true)
        }
        same("islands", LiveEvents.mailAccounts, ["uitest-0", "uitest-1"])
        FocusView.apply(mailboxes: ["uitest-1"], calendars: nil)
        same("islands during a Focus", LiveEvents.mailAccounts, ["uitest-1"])
        same("a VIP's island during a Focus", FocusView.shared.hidesMailboxes, true)
        FocusView.shared.setIgnored(true)
        same("islands with everything shown", LiveEvents.mailAccounts, ["uitest-0", "uitest-1"])
        FocusView.apply(mailboxes: nil, calendars: nil)
        same("islands after it", LiveEvents.mailAccounts, ["uitest-0", "uitest-1"])
        #endif
        return wrong
    }

    @MainActor
    static func addMailboxes(_ store: MailStore) async {
        if let path = environment["GM_UITEST_BYHAND"] { return try! await changedByHand(store).write(toFile: path, atomically: true, encoding: .utf8) }
        DebugLog.write("uitest: \(environment["GM_UITEST_USERS"] ?? "-") on \(server ?? "-"), there already \(store.allAccounts.map(\.id))")
        // Without users: a start with the mailboxes of the one before, that looks at what is remembered.
        guard let server, environment["GM_UITEST_USERS"] != "" else { return }
        for (i, user) in (environment["GM_UITEST_USERS"] ?? "").split(separator: ",").enumerated() {
            await store.accountTest(jmap: server, user: String(user), password: "made-up", id: "uitest-\(i)")
        }
        // The app was starting all the while: it may have asked for the folders of a mailbox half added.
        store.dismissError()
        // Unless a link that started the app has gone to "My Day".
        let last = UserDefaults.standard.string(forKey: "lastTab")
        if store.scope != .myDay { store.selectScope(.allInboxes) }
        #if os(iOS)
        // The tests begin with the letters.
        if last == nil || last == "mail" || last == "inbox" { store.requestedTab = "mail" }
        #endif
        // Every kind of mail: which one a letter is, the model decides, and not always the same way.
        store.setCategory(.all)
        if let path = environment["GM_UITEST_PEOPLE"] {
            Task { while !FileManager.default.fileExists(atPath: path) { try? await Task.sleep(for: .milliseconds(300)) }; PeopleBook.changeMadeUp() }
        }
        if let path = environment["GM_UITEST_VCF"] { PeopleAsk.open(URL(filePath: path)); store.requestedTab = "contacts" }
        if let link = environment["GM_UITEST_EVENT"] { await addEvent(link: link) }
        #if os(iOS)
        // As another app opens an event it knows by the system's id and the start; and one that is not there.
        if let link = environment["GM_UITEST_LINK"] {
            try? await Task.sleep(for: .seconds(1))
            let e = CalendarStore.shared.days.values.joined().first { $0.title == "Dentist" }
            let at = Int(e?.start.timeIntervalSince1970 ?? 0) + (link == "gone" ? 86_400 * 40 : 0)
            let id = link == "gone" ? "no-such-event" : (e?.eventID ?? "").addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
            if let url = URL(string: "gryonixmail://calendar?event=\(id)&start=\(at)") { await UIApplication.shared.open(url) }
        }
        #endif
        // The same link for a test that opens it while the app is closed.
        for _ in 0..<20 where environment["GM_UITEST_LINK_TO"] != nil && !CalendarStore.shared.days.values.joined().contains(where: { $0.title == "Dentist" }) {
            try? await Task.sleep(for: .milliseconds(500))
        }
        if let path = environment["GM_UITEST_LINK_TO"], let e = CalendarStore.shared.days.values.joined().first(where: { $0.title == "Dentist" }) {
            let id = e.eventID.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
            try? "gryonixmail://calendar?event=\(id)&start=\(Int(e.start.timeIntervalSince1970))".write(toFile: path, atomically: true, encoding: .utf8)
        }
        #if os(iOS)
        if let path = environment["GM_UITEST_ISLANDS"] { try? await IslandChecks.run().write(toFile: path, atomically: true, encoding: .utf8) }
        #endif
        if let held = environment["GM_UITEST_HELD"] { await addHeld(held) }
        if let path = environment["GM_UITEST_DAY"] {
            // The notice of tomorrow morning, as it is planned where no island can be had.
            #if os(iOS)
            DayIsland.off = true
            #endif
            try? await Task.sleep(for: .seconds(4))
            await DayBrief.plan()
            let there = await UNUserNotificationCenter.current().pendingNotificationRequests().filter { $0.identifier.hasPrefix(DayBrief.notice) }
            let said = there.compactMap { n in (n.trigger as? UNCalendarNotificationTrigger).map { "\($0.dateComponents.hour ?? -1):\($0.dateComponents.minute ?? -1) \(n.content.title)\n\(n.content.body)" } }.joined(separator: "\n--\n")
            let allowed = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .authorized
            let today = DayBrief.text(DayPlan(.now), waiting: 2) ?? "-"
            // An alarm is stopped now: today's comes in five minutes. And once it came, a second alarm brings none.
            UserDefaults.standard.set(Date.now, forKey: "wakeAlarm")
            await DayBrief.plan(asked: true)
            func inMinutes() async -> [Int] {
                await UNUserNotificationCenter.current().pendingNotificationRequests().filter { $0.identifier.hasPrefix(DayBrief.notice) }
                    .compactMap { ($0.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate() }.map { Int(($0.timeIntervalSinceNow / 60).rounded()) }.filter { $0 < 60 }
            }
            let first = await inMinutes()
            DayBrief.pretendTodayCame()
            await DayBrief.plan(asked: true)
            let second = await inMinutes()
            print("ALARM", first, second)
            UserDefaults.standard.removeObject(forKey: "wakeAlarm")
            let alarm = !allowed || first == [5] && second.isEmpty ? "alarm ok" : "alarm wrong: \(first) \(second)"
            try? "\(allowed ? said : "not allowed")\n== \n\(today)\n\(alarm)".write(toFile: path, atomically: true, encoding: .utf8)
        }
        if environment["GM_UITEST_STORE"] != nil { await addStoreWeek() }
        if let path = environment["GM_UITEST_COPY"] { await CopyCheck.begin(path) }
        if let server = environment["GM_UITEST_FEEDS"] { await addAllDays(server: server) }
        // As the system would: a Focus that leaves some mailboxes, and a button of Control Center.
        if let boxes = environment["GM_UITEST_FOCUS"] { FocusView.apply(mailboxes: boxes.split(separator: ",").map(String.init), calendars: nil) }
        if let path = environment["GM_UITEST_CHECKS"] { try? check().joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8) }
        if let path = environment["GM_UITEST_READ"] { try? await ReadNoticesCheck.run(.shared).write(toFile: path, atomically: true, encoding: .utf8) }
        if let what = environment["GM_UITEST_NEW"].flatMap(QuickNew.init) { QuickNew.open?(what) }
    }
}

#if os(iOS)
import SwiftUI

/// Presses every button of the islands and the notices with no server to take it, and looks at what would still
/// ring (`testAnAnswerIsNotRungAgain`). 2026-12-24: "Done" was forgotten and the reminder rang a second time.
@MainActor
enum AnswerCheck {
    static let wanted = UITest.server != nil && ProcessInfo.processInfo.environment["GM_UITEST_ANSWERS"] != nil
    private static var wrong: [String] = []
    private static var store: RemindersStore { .shared }

    private static func check(_ what: String, _ got: [Date], _ want: [Date]) {
        let off = got.count != want.count || zip(got.sorted(), want.sorted()).contains { abs($0.timeIntervalSince($1)) > 61 }
        print("ANSWERS", off ? "WRONG" : "ok", what, got.map { $0.formatted(date: .numeric, time: .standard) })
        if off { wrong.append("\(what): \(got.map { Int($0.timeIntervalSinceNow / 60) }) min, not \(want.map { Int($0.timeIntervalSinceNow / 60) })") }
    }
    private static func check(_ what: String, _ ok: Bool) {
        print("ANSWERS", ok ? "ok" : "WRONG", what)
        if !ok { wrong.append(what) }
    }

    /// What still rings for the reminder of that name.
    private static func rings(_ title: String) -> [Date] {
        store.items.filter { $0.title == title && !$0.completed }.flatMap { ReminderNotifier.rings($0) }.map(\.at).filter { $0 > .now }
    }

    private static var made = 0
    /// Due in an hour and a half or more, with an early alert. Each has minutes of its own: what rings in one
    /// minute is one island, and a button on it answers for all.
    private static func make(_ title: String, rrule: String = "") async -> Reminder? {
        var r = Reminder(accountID: "local", listID: "reminders")
        r.title = title
        r.due = Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 / 60).rounded() * 60 + Double(100 + 2 * made) * 60)
        made += 1
        r.alertMinutes = 15
        r.rrule = rrule
        if let error = await store.save(r) { wrong.append(error); return nil }
        let kept = store.items.first { $0.title == title }
        check("\(title), untouched", rings(title), [r.due!, r.due!.addingTimeInterval(-900)])
        return kept
    }

    private static func press(_ r: Reminder, _ minutes: Int?) async {
        await SnoozeDesk.shared.fromIsland(ReminderIsland.key(r.id, at: ReminderNotifier.rings(r)[0].at), title: r.title, minutes: minutes)
    }

    static func run() async -> String {
        await store.reload(network: false)
        let after = { (m: Int) in Date.now.addingTimeInterval(Double(m) * 60) }
        let cal = Calendar.current
        // "Tomorrow" is the day after today: late in the evening these are due tomorrow already, and stay there.
        let next = { (due: Date) in
            let t = cal.dateComponents([.hour, .minute], from: due)
            return cal.date(bySettingHour: t.hour!, minute: t.minute!, second: 0, of: cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: .now))!)!
        }
        var all: [(title: String, want: [Date])] = []

        for m in ShortIsland.choices {
            PendingTicks.lost = 1000
            guard let r = await make("Snooze \(m)") else { continue }
            let old = ReminderNotifier.rings(r).map { ReminderIsland.key(r.id, at: $0.at) }
            await press(r, m)
            all.append((r.title, [after(m)]))
            check("\(r.title): the relay's old islands are taken off", old.allSatisfy(AnsweredRings.contains))
        }
        PendingTicks.lost = 1000
        for (title, action) in [("Hour", ReminderNotifier.hourAction), ("Tomorrow", ReminderNotifier.tomorrowAction), ("Completed", ReminderNotifier.completeAction)] {
            guard let r = await make(title) else { continue }
            await ReminderNotifier.handle(action: action, reminderID: r.id)
            all.append((title, title == "Hour" ? [after(60)] : title == "Tomorrow" ? [next(r.due!)] : []))
        }
        if let r = await make("Done") {
            await press(r, nil)
            all.append((r.title, []))
        }
        if let r = await make("Snooze, then done") {
            await press(r, 33)
            if let now = store.items.first(where: { $0.title == r.title }) { await press(now, nil) }
            all.append((r.title, []))
        }
        if let r = await make("Snooze twice") {
            await press(r, 7)
            if let now = store.items.first(where: { $0.title == r.title }) { await press(now, 45) }
            all.append((r.title, [after(45)]))
        }
        if let r = await make("To its own time") {
            await press(r, Int((r.due!.timeIntervalSinceNow / 60).rounded()))
            all.append((r.title, [r.due!]))
            check("To its own time: its island may come", !AnsweredRings.contains(ReminderIsland.key(r.id, at: r.due!)))
        }
        // A repeating one: only this turn is put off, the ones after it keep their time.
        var later: [String: [Date]] = [:]
        let turns = { (r: Reminder, days: Int) in [r.due!, r.due!.addingTimeInterval(-900)].map { cal.date(byAdding: .day, value: days, to: $0)! } }
        if let r = await make("Every day", rrule: "FREQ=DAILY") {
            await press(r, 30)
            all.append((r.title, [after(30)]))
            later[r.title] = [after(30)] + turns(r, 1)
        }
        if let r = await make("Every week, tomorrow", rrule: "FREQ=WEEKLY") {
            await ReminderNotifier.handle(action: ReminderNotifier.tomorrowAction, reminderID: r.id)
            all.append((r.title, [next(r.due!)]))
            later[r.title] = [next(r.due!)] + turns(r, 7)
        }
        if let r = await make("Every day, tomorrow", rrule: "FREQ=DAILY") {
            await ReminderNotifier.handle(action: ReminderNotifier.tomorrowAction, reminderID: r.id)
            all.append((r.title, [next(r.due!)]))
            later[r.title] = (next(r.due!) == turns(r, 1)[0] ? [] : [next(r.due!)]) + turns(r, 1)
        }
        if let r = await make("Every day, then done", rrule: "FREQ=DAILY") {
            await press(r, 33)
            if let now = store.items.first(where: { $0.title == r.title }) { await press(now, nil) }
            all.append((r.title, []))
            later[r.title] = turns(r, 1)
        }
        for x in all { check("\(x.title), no server", rings(x.title), x.want) }
        await store.reload(network: false)
        for x in all { check("\(x.title), read again", rings(x.title), x.want) }
        // The server is there again.
        PendingTicks.lost = 0
        let waiting = PendingTicks.shared.items
        check("\(all.count) answers wait for the server", waiting.count == all.count)
        for i in waiting {
            do { try await store.tickAgain(i); PendingTicks.shared.drop(i) } catch { wrong.append("not taken: \(error)") }
        }
        await store.reload(network: false)
        for x in all { check("\(x.title), taken by the server", rings(x.title), later[x.title] ?? x.want) }
        // With the server there from the start, and pressed twice in a row.
        if let r = await make("Every day, at once", rrule: "FREQ=DAILY") {
            async let first: Void = press(r, 30)
            async let second: Void = press(r, 45)
            _ = await (first, second)
            await store.reload(network: false)
            check(r.title, rings(r.title), [after(45)] + turns(r, 1))
            if let once = store.items.first(where: { $0.title == r.title && $0.rrule.isEmpty }) { await press(once, nil) }
            await store.reload(network: false)
            check("\(r.title), done", rings(r.title), turns(r, 1))
        }
        check("nothing waits any more", PendingTicks.shared.items.isEmpty)
        // A list that takes no changes: it keeps its time, the phone rings at the new one.
        if let r = await make("Refused") {
            PendingTicks.lost = -1
            await press(r, 30)
            check("Refused", rings(r.title), [after(30)])
            PendingTicks.lost = 0
        }
        // Given a time by hand afterwards: both alerts are back.
        if var r = store.items.first(where: { $0.title == "Snooze 5" }) {
            r.due = Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 / 60).rounded() * 60 + 7200)
            _ = await store.save(r)
            check("Snooze 5, changed by hand", rings(r.title), [r.due!, r.due!.addingTimeInterval(-900)])
        }
        await events()
        return wrong.isEmpty ? "ANSWERS OK" : "WRONG\n" + wrong.joined(separator: "\n")
    }

    private static func events() async {
        let model = CalendarStore.shared
        await model.start()
        _ = await model.create(calendar: "Answers", rgb: [0.2, 0.7, 0.35], in: "dav|local")
        for _ in 0..<50 where !model.sources.flatMap(\.calendars).contains(where: { $0.title == "Answers" }) { try? await Task.sleep(for: .milliseconds(100)) }
        guard let c = model.sources.flatMap(\.calendars).first(where: { $0.title == "Answers" }) else { wrong.append("no calendar"); return }
        let start = Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 / 60).rounded() * 60 + 2400)
        for title in ["Put off", "Skipped"] {
            var d = EventDraft(start: start, end: start.addingTimeInterval(3600), calendarID: c.id)
            d.title = title
            d.alert = .m30
            d.alert2 = .m5
            if let error = await model.saveRemote(d, futures: false) { wrong.append(error) }
            for _ in 0..<50 where !model.alertEvents.contains(where: { $0.title == title }) { try? await Task.sleep(for: .milliseconds(100)) }
            guard let e = model.alertEvents.first(where: { $0.title == title }) else { wrong.append("no event \(title)"); continue }
            let first = start.addingTimeInterval(-1800), second = start.addingTimeInterval(-300)
            check("event \(title), untouched", EventNotifier.fireDates(e), [first, second])
            let keys = [first, second].map { AlertIsland.key(e.eventID, start: e.start, end: e.end, at: $0) } + [EventSkips.key(e)]
            if title == "Put off" {
                await SnoozeDesk.shared.fromIsland(keys[0], title: title, minutes: 15)
                check("event put off", EventNotifier.fireDates(e), [first, second, Date.now.addingTimeInterval(900)])
            } else {
                SkippedEvents.set(keys[2], end: e.end, skipped: true)
                EventSkips.skippedFromIsland(keys[2])
                check("event skipped", EventNotifier.fireDates(e), [])
                check("event skipped: the relay's islands are taken off", keys.allSatisfy(AnsweredRings.contains))
                SkippedEvents.set(keys[2], end: e.end, skipped: false)
                check("event not skipped any more", EventNotifier.fireDates(e), [first, second])
                check("event not skipped any more: its islands may come", !keys.contains(where: AnsweredRings.contains))
            }
        }
    }
}

struct AnswerCheckView: View {
    @State private var report = "…"
    var body: some View {
        ScrollView { Text(report).padding() }.task { report = await AnswerCheck.run() }
    }
}
#endif
#endif

#if DEBUG && os(iOS)
import ActivityKit

/// 2026-12-25: the island of an event went when it was touched, and showed a reminder that was done long ago.
@MainActor
enum IslandChecks {
    private typealias Island = Activity<CalendarEventAttributes>
    private static var up: [Island] { Island.activities.filter { [.active, .stale].contains($0.activityState) } }

    static func run() async -> String {
        var out: [String] = []
        func check(_ what: String, _ ok: Bool) {
            out.append((ok ? "ok: " : "WRONG: ") + what + (ok ? "" : " · " + up.map { "\($0.attributes.title)/\($0.content.state.title ?? "-")/\($0.content.state.ring?.title ?? "-")" }.joined(separator: " | ")))
        }
        func settle(_ s: Double = 1.5) async { try? await Task.sleep(for: .seconds(s)) }
        for a in Island.activities { await a.end(nil, dismissalPolicy: .immediate) }
        let model = CalendarStore.shared, reminders = RemindersStore.shared
        _ = await model.create(calendar: "Islands", rgb: [0.2, 0.7, 0.3], in: "dav|local")
        await settle()
        guard let c = model.sources.flatMap(\.calendars).first(where: { $0.title == "Islands" }) else { return "WRONG: no calendar" }
        CalendarIsland.setMaster(true)
        CalendarIsland.set(c.id, on: true)
        CalendarIsland.setLead(c.id, minutes: 0)
        await reminders.reload(network: false)
        // The start of this minute; not so late in it that the next begins meanwhile.
        while Calendar.current.component(.second, from: .now) > 25 { await settle(1) }
        let minute = Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 / 60).rounded(.down) * 60)

        func event(_ title: String, _ start: Date) async {
            var d = EventDraft(start: start, end: start.addingTimeInterval(3600), calendarID: c.id)
            d.title = title
            if let error = await model.saveRemote(d, futures: false) { out.append("WRONG: \(error)") }
            await settle()
            await LiveEvents.syncNow()
            await settle()
        }
        func remind(_ title: String) async {
            var r = Reminder(accountID: "local", listID: "reminders")
            r.title = title
            r.due = minute
            if let error = await reminders.save(r) { out.append("WRONG: \(error)") }
            await LiveEvents.syncNow()
            await settle()
        }
        func done(_ title: String) async {
            if let r = reminders.items.first(where: { $0.title == title }) { await ReminderNotifier.handle(action: ReminderNotifier.completeAction, reminderID: r.id) }
            await LiveEvents.syncNow()
            await settle()
        }

        await event("Concert", minute.addingTimeInterval(-600))
        check("the event has its island", up.map(\.attributes.title) == ["Concert"])
        if let id = up.first?.attributes.eventID {
            LiveEvents.entered(id)
            LiveEvents.seen()
            await settle(3)
            await LiveEvents.syncNow()
            await settle()
            check("touched and opened, it is still there", up.map(\.attributes.eventID) == [id])
        }
        await remind("Call Anna")
        check("what rings meanwhile is on the event's island", up.map(\.attributes.title) == ["Concert"] && up.first?.content.state.ring?.title == "Call Anna")
        await done("Call Anna")
        check("done: the event alone", up.map(\.attributes.title) == ["Concert"] && up.first?.content.state.ring == nil)

        // Both begin in one minute.
        await remind("Call Ben")
        for a in up { SkippedEvents.set(a.attributes.eventID, end: a.attributes.end, skipped: true); await a.end(nil, dismissalPolicy: .immediate) }
        await event("Opera", minute)
        check("the event keeps its own name beside the reminder", up.count == 1 && up.first.map { ($0.content.state.title ?? $0.attributes.title) == "Opera" } == true)
        await done("Call Ben")
        check("the reminder done: only the event", up.count == 1 && up.first.map { ($0.content.state.title ?? $0.attributes.title) == "Opera" && $0.content.state.ring == nil } == true)
        LiveEvents.seen()
        await settle(3)
        check("the app opened: the event stays", up.count == 1)
        for a in Island.activities { await a.end(nil, dismissalPolicy: .immediate) }
        return out.joined(separator: "\n")
    }
}
#endif

/// Made-up things of every kind in the app's own space, for `testEverythingIsCopiedBetweenAccounts`; when the test says so
/// they change, and it is looked at what became of the copies.
@MainActor
enum CopyCheck {
    static func begin(_ sign: String) async {
        let calendars = CalendarStore.shared, reminders = RemindersStore.shared, notes = NotesStore.shared
        OwnPart.calendars.show(true)
        OwnPart.apply()
        _ = await calendars.create(calendar: "Boat", rgb: [0.2, 0.5, 0.9], in: "dav|local")
        for _ in 0..<50 where boat == nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard let boat else { return print("UITEST copy: no calendar") }
        let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: .now)!
        var draft = EventDraft(start: noon, end: noon.addingTimeInterval(3600), calendarID: boat)
        draft.title = "Regatta"
        if let error = await calendars.saveRemote(draft, futures: false) { print("UITEST copy event:", error) }
        var r = Reminder(accountID: "local", listID: "reminders")
        r.title = "Buy varnish"
        if let error = await reminders.save(r) { print("UITEST copy reminder:", error) }
        await notes.load()
        notes.setOwn(true)
        // Left behind by a run that was broken off.
        notes.deleteForGood(notes.alive.filter { $0.isCopy || ["Knots", "Better knots"].contains($0.title) }.map(\.id))
        let before = notes.count(nil)
        var first = Note()
        first.lines = [NoteLine(.title, "Knots")]
        notes.add(first)
        let id = first.id
        Task {
            while !FileManager.default.fileExists(atPath: sign) { try? await Task.sleep(for: .milliseconds(300)) }
            let shown = calendars.days.values.joined().filter { $0.title == "Regatta" }
            if let e = shown.first {
                var d = EventDraft(remote: e)
                d.title = "Regatta moved"
                _ = await calendars.saveRemote(d, futures: false)
            }
            if var r = reminders.allItems.first(where: { $0.title == "Buy varnish" && $0.accountID == "local" }) { r.title = "Buy blue varnish"; _ = await reminders.save(r) }
            notes.change([id]) { $0.lines = [NoteLine(.title, "Better knots")] }
            try? await Task.sleep(for: .seconds(12))
            let copies = notes.notes.values.filter { $0.isCopy && !$0.gone && $0.deleted == nil }
            var wrong: [String] = []
            if shown.count != 1 { wrong.append("the event is shown \(shown.count) times") }
            if copies.count(where: { $0.title == "Better knots" }) != 1 || copies.contains(where: { $0.title == "Knots" }) { wrong.append("the copy of the note did not follow: \(copies.count) copies, all \(notes.notes.values.count { $0.isCopy }), \(copies.map(\.title).filter { $0.contains("nots") }), \(AccountCopy.notes.problem), \(NotesMail.shared.problem)") }
            if notes.count(nil) != before + 1 { wrong.append("all notes: \(notes.count(nil)), before \(before)") }
            if reminders.items.count(where: { $0.title.contains("varnish") }) != 1 { wrong.append("the reminder is not shown once") }
            // The notes of the simulator are not a test's own.
            notes.deleteForGood([id] + copies.map(\.id))
            try? (wrong.isEmpty ? "ok" : wrong.joined(separator: "\n")).write(toFile: sign, atomically: true, encoding: .utf8)
        }
    }

    private static var boat: String? { CalendarStore.shared.sources.flatMap(\.calendars).first { $0.title == "Boat" }?.id }
}
