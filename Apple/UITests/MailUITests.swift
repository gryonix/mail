import PDFKit
import CoreImage
import XCTest

/// The screens a person uses every day, tapped through in the simulator with made-up mail. Each test is
/// something that has once been broken, or that would hurt most if it were. Run: `Tools/test-app.sh`.
@MainActor
final class MailUITests: XCTestCase {
    private var app: XCUIApplication!
    private var server: FakeMailServer!
    private let me = "anna@demo.test", school = "anna@school.test"

    override func setUp() async throws {
        continueAfterFailure = false
        server = try FakeMailServer()
        server.add(to: me, subject: "Game night", from: ("Tom Berger", "tom@friends.test"), text: "Hi Anna, game night is on Friday at seven. Will you come?", minutesAgo: 60)
        server.add(to: me, subject: "Exam results", from: ("Prof. Weber", "weber@uni.test"), text: "Dear Anna, the results are out.", minutesAgo: 30, unread: true)
        server.add(to: me, subject: "Winter sale", from: ("Shop", "newsletter@shop.test"), text: "Everything must go.", minutesAgo: 10, unread: true)
        server.add(to: me, box: "sent", subject: "Old answer", from: ("Anna", me), text: "Yes.", minutesAgo: 90)
        server.add(to: school, subject: "Timetable", from: ("School office", "office@school.test"), text: "The new timetable.", minutesAgo: 50)
        server.add(to: school, box: "sent", subject: "Homework from school", from: ("Anna", school), text: "Here it is.", minutesAgo: 4000)
        server.add(to: school, box: "trash", subject: "Thrown away at school", from: ("Tom Berger", "tom@friends.test"), text: "Old.", minutesAgo: 5000)
        let asked = server.add(to: school, subject: "Class trip", from: ("Lena Koch", "lena@parents.test"), text: "Can Anna bring the tent?", minutesAgo: 300)
        let answered = server.add(to: school, box: "sent", subject: "Re: Class trip", from: ("Anna", school),
                                  text: "Yes, the big one.\n\nOn Monday Lena Koch <lena@parents.test> wrote:\n> Can Anna bring the tent?", minutesAgo: 200, inReplyTo: asked)
        server.add(to: school, subject: "Re: Class trip", from: ("Lena Koch", "lena@parents.test"),
                   text: "Wonderful, thank you!\n\nOn Monday Anna <\(school)> wrote:\n> Yes, the big one.", minutesAgo: 5, unread: true, inReplyTo: answered)
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_GB", "-undoSendDelay", "0",
                               "-smartReplies", "NO", "-summarizePreviews", "NO"]
        app.launchEnvironment = ["GM_UITEST": server.url, "GM_UITEST_USERS": "\(me),\(school)"]
        app.launch()
    }

    override func tearDown() async throws {
        app.terminate()
        XCUIDevice.shared.orientation = .portrait
        server.stop()
    }

    /// A failure comes with a picture of the screen, in the report and in /tmp/gryonixmail-uitest.
    override func record(_ issue: XCTIssue) {
        let shot = XCUIScreen.main.screenshot()
        let picture = XCTAttachment(screenshot: shot)
        picture.lifetime = .keepAlways
        add(picture)
        let dir = URL(filePath: "/tmp/gryonixmail-uitest")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let test = name.components(separatedBy: " ").last?.trimmingCharacters(in: CharacterSet(charactersIn: "]")) ?? "test"
        try? shot.pngRepresentation.write(to: dir.appending(path: test + (UIDevice.current.userInterfaceIdiom == .pad ? "-ipad" : "") + ".png"))
        super.record(issue)
    }

    private func text(_ part: String) -> XCUIElement {
        app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", part)).firstMatch
    }
    private func button(_ part: String) -> XCUIElement {
        app.buttons.containing(NSPredicate(format: "label CONTAINS[c] %@", part)).firstMatch
    }
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    /// Written for the tabs at the bottom; the iPad has a side column in their place.
    private func onlyOnThePhone() throws { try XCTSkipIf(isPad, "the tabs of the phone") }
    /// A mailbox: a button on the phone, a row of the side column on the iPad.
    private func mailbox(_ name: String) -> XCUIElement { isPad ? app.staticTexts[name].firstMatch : button(name) }
    /// A field takes the typing only when it has the keyboard; on a busy computer that is not at once.
    private func focus(_ field: XCUIElement) {
        let has = { (field.value(forKey: "hasKeyboardFocus") as? Bool) == true }
        for _ in 0..<4 where !has() { field.tap(); RunLoop.current.run(until: .now.addingTimeInterval(1)) }
    }
    private func see(_ e: XCUIElement, _ what: String, _ seconds: TimeInterval = 10, line: UInt = #line) {
        if e.waitForExistence(timeout: seconds) { return }
        picture("failed-line-\(line)")
        XCTFail("not on screen: \(what)", line: line)
    }
    private func until(_ what: String, _ seconds: TimeInterval = 10, line: UInt = #line, _ test: () -> Bool) {
        let end = Date.now.addingTimeInterval(seconds)
        while Date.now < end { if test() { return }; RunLoop.current.run(until: .now.addingTimeInterval(0.2)) }
        picture("failed-line-\(line)")
        XCTFail("did not happen: \(what)", line: line)
    }
    private func tab(_ name: String) {
        // On its side the iPad shows every column.
        if isPad { XCUIDevice.shared.orientation = .landscapeLeft }
        // The mailboxes are the first page of Mail, on the iPad its first column.
        let name = isPad && name == "Mailboxes" ? "Mail" : name
        // A folder has buttons of its own where the tabs were.
        if !isPad { for _ in 0..<3 where !app.tabBars.firstMatch.isHittable { app.navigationBars.buttons.firstMatch.tap(); RunLoop.current.run(until: .now.addingTimeInterval(1)) } }
        let inBar = app.tabBars.buttons[name].firstMatch
        if inBar.waitForExistence(timeout: 5) {
            // The strip is scrolled to what stands beyond its ends.
            if !isPad, name != "Search", app.tabBars.buttons["Search"].exists {
                let strip = app.tabBars.buttons[app.tabBars.buttons["Calendar"].isSelected ? "Mailboxes" : "Calendar"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)), end = app.tabBars.buttons["Search"].frame.minX - 8
                func drag(_ by: CGFloat) { strip.press(forDuration: 0.02, thenDragTo: strip.withOffset(CGVector(dx: by, dy: 0))); RunLoop.current.run(until: .now.addingTimeInterval(1)) }
                if inBar.frame.midX > end - 20 { drag(-100) } else if inBar.frame.midX < 40 { drag(180) }
            }
            inBar.tap()
            return
        }
        see(app.buttons[name].firstMatch, "the tab \(name)")
        app.buttons[name].firstMatch.tap()
    }

    private func isOn(_ s: XCUIElement) -> Bool { (s.value as? String) == "1" }

    /// The page of a mailbox, in the section of the settings.
    private func openSchoolSettings() {
        tab("Settings")
        see(button(school), "the mailbox in the settings")
        button(school).tap()
        see(app.switches["mailbox.use.mail"].firstMatch, "what the mailbox is used for")
    }

    /// 2026-12-25: "My Day" is the first tab, and Mail is the page of the mailboxes, at any depth of which a notice opens its list.
    func testTheTabsOfTheDayAndOfMail() throws {
        server.add(to: school, subject: "Winter concert", from: ("Clara Vogt", "vogt@school.test"), text: "Dear parents,\n\nwill you come to the concert? Please let me know by Friday.", minutesAgo: 2, unread: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "de_DE")
        f.dateFormat = "dd.MM.yyyy"
        let tomorrow = f.string(from: Calendar.current.date(byAdding: .day, value: 1, to: .now)!)
        server.add(to: me, subject: "Your appointment is confirmed", from: ("Dr. Beispiel", "praxis@arzt.test"), text: "Your appointment is on \(tomorrow) at 10:30.\nPlease bring your card.", minutesAgo: 1)
        app.terminate()
        app.launch()
        see(text("Exam results"), "the inbox", 20)
        if !isPad {
            let names = app.tabBars.buttons.allElementsBoundByIndex.sorted { $0.frame.minX < $1.frame.minX }.map(\.label)
            print("UITEST tabs:", names)
            XCTAssertEqual(names, ["My Day", "Mail", "Mailboxes", "Calendar", "Reminders", "Search"])
            picture("tabs-mail")
        }
        if !isPad {
            tab("Reminders")
            RunLoop.current.run(until: .now.addingTimeInterval(1))
            picture("tabs-scrolled")
            XCTAssertLessThan(app.tabBars.buttons["Reminders"].frame.maxX, app.tabBars.buttons["Search"].frame.minX, "the last section is in sight")
            XCTAssertLessThan(app.tabBars.buttons["My Day"].frame.minX, 0, "the first one has gone out at the left")
        }
        tab("Mailboxes")
        if !isPad { see(mailbox("All Inboxes"), "the mailboxes") }
        picture("tabs-boxes")
        tab("My Day")
        see(text("Waiting for Your Answer"), "the day", 25)
        see(text("Today’s Mail"), "today's letters", 10)
        // What is tomorrow stands under tomorrow, not under today.
        see(text("Appointment: Dr. Beispiel"), "tomorrow's appointment", 25)
        let shown = text("Appointment: Dr. Beispiel").frame.minY
        XCTAssertGreaterThan(shown, text("Tomorrow").frame.minY)
        XCTAssertLessThan(shown, text("Waiting for Your Answer").frame.minY)
        // A confirmed appointment asks nothing; its letter is among today's.
        XCTAssertFalse(app.staticTexts["Your appointment is confirmed"].firstMatch.exists && app.staticTexts["Your appointment is confirmed"].firstMatch.frame.minY < text("Today’s Mail").frame.minY, "a confirmation waits for no answer")
        // By a teacher to every family, with a question in it: it asks everybody.
        XCTAssertFalse(app.buttons.containing(NSPredicate(format: "label CONTAINS 'Winter concert'")).allElementsBoundByIndex.contains { $0.frame.minY < text("Today’s Mail").frame.minY })
        picture("tabs-day")
        let marks = app.buttons.matching(NSPredicate(format: "label == 'No Answer Needed'")), before = marks.count
        XCTAssertGreaterThan(before, 0)
        marks.firstMatch.tap()
        until("it does not wait any more") { marks.count == before - 1 }
        picture("tabs-day-settled")
        // As the notice of a letter, from another tab: it opens over the letters.
        XCUIDevice.shared.system.open(URL(string: "gryonixmail://message?acct=uitest-1&mailbox=INBOX&uid=0&subj=Timetable&from=office@school.test")!)
        until("a letter is open", 20) { app.webViews.firstMatch.exists }
        if !isPad {
            app.navigationBars.buttons.firstMatch.tap()
            see(text("Exam results"), "the letters under it", 10)
            until("the tabs are back", 5) { app.tabBars.firstMatch.isHittable }
            // The chosen one's glass is pulled to the end, and the strip comes along.
            let search = app.tabBars.buttons["Search"].coordinate(withNormalizedOffset: CGVector(dx: -0.6, dy: 0.4))
            app.tabBars.buttons["Mail"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).press(forDuration: 0.05, thenDragTo: search, withVelocity: .slow, thenHoldForDuration: 0.1)
            RunLoop.current.run(until: .now.addingTimeInterval(1))
            picture("tabs-reminders")
            XCTAssertTrue(app.tabBars.buttons["Reminders"].isSelected, "pulled as far as the last section")
            XCTAssertLessThan(app.tabBars.buttons["Reminders"].frame.maxX, app.tabBars.buttons["Search"].frame.minX, "and the strip has come along")
            app.tabBars.buttons["Search"].firstMatch.tap()
            see(app.searchFields.firstMatch, "the search field", 5)
            RunLoop.current.run(until: .now.addingTimeInterval(1))
            print("UITEST search field:", app.searchFields.firstMatch.frame, app.frame)
            picture("tabs-search")
        }
    }

    /// 2026-12-25: the cards above a letter slid in at every opening, and closed ones came back. And any section can be
    /// turned off but the last.
    func testCardsStandStillAndSectionsGo() throws {
        try onlyOnThePhone()
        let f = DateFormatter()
        f.locale = Locale(identifier: "de_DE")
        f.dateFormat = "dd.MM.yyyy"
        let day = f.string(from: .now.addingTimeInterval(20 * 86_400))
        server.add(to: school, subject: "Ihre Bestellung 4711882", from: ("Kartenhaus", "service@karten.test"), text: "", minutesAgo: 3, html:
            "<p>Vielen Dank für Ihre Bestellung!</p><p>Veranstaltung: Lachabend</p><p>Termin: \(day)</p><p>Beginn: 20:00 Uhr</p><p>Ort: Kleines Haus</p><p><a href=\"https://pay.google.com/gp/v/save/abc\">Google Wallet</a></p>")
        app.terminate()
        app.launch()
        let found = text("Found in"), wallet = button("Add to Google Wallet")
        for time in 1...2 {
            see(text("Kartenhaus"), "the letter in the list", 20)
            text("Kartenhaus").tap()
            see(found, "the event", 15)
            var tops: [CGFloat] = []
            for _ in 0..<8 { tops.append(found.frame.minY.rounded()); RunLoop.current.run(until: .now.addingTimeInterval(0.1)) }
            print("UITEST card tops, opening \(time):", tops)
            // The page itself is still sliding in from the side, never up or down.
            XCTAssertLessThanOrEqual(tops.max()! - tops.min()!, 1, "the card stands still")
            XCTAssertTrue(wallet.exists)
            if time == 1 { picture("cards-open"); app.navigationBars.buttons.firstMatch.tap() }
        }
        button("Close").tap()
        until("the first card is gone") { app.buttons.matching(NSPredicate(format: "label == 'Close'")).count == 1 }
        button("Close").tap()
        until("both are gone") { !found.exists && !wallet.exists }
        app.navigationBars.buttons.firstMatch.tap()
        text("Kartenhaus").tap()
        until("the letter again", 15) { app.webViews.firstMatch.exists }
        RunLoop.current.run(until: .now.addingTimeInterval(1.5))
        XCTAssertFalse(found.exists || wallet.exists, "closed for good")
        picture("cards-closed")

        tab("Mail")
        app.tabBars.buttons["Mail"].firstMatch.press(forDuration: 0.8)
        see(button("Section Order"), "the way to the sections")
        button("Section Order").tap()
        for name in ["My Day", "Mailboxes", "Calendar", "Reminders"] {
            let one = app.switches[name].firstMatch
            see(one, name)
            (one.switches.firstMatch.exists ? one.switches.firstMatch : one).tap()
        }
        until("the last one stays") { !app.switches["Mail"].firstMatch.isEnabled }
        picture("sections-one")
        button("Done").tap()
        until("one tab and the search") { !app.tabBars.buttons["Calendar"].exists && app.tabBars.buttons["Mail"].exists }
        // A link still finds its way into a section that is off.
        XCUIDevice.shared.system.open(URL(string: "gryonixmail://day")!)
        see(text("Waiting for Your Answer"), "the day", 15)
        picture("sections-visit")
    }

    /// The arrow under the letter, then "Reply" in its menu.
    private func reply() {
        see(app.buttons["Reply"].firstMatch, "the reply button")
        app.buttons["Reply"].firstMatch.tap()
        let item = app.collectionViews.buttons["Reply"].firstMatch
        if item.waitForExistence(timeout: 2) { item.tap() }
    }

    /// The keyboard may still be coming up: on the iPad a sheet or an alert moves then, and a touch lands beside the button.
    private func tapStill(_ b: XCUIElement, _ what: String, line: UInt = #line) {
        see(b, what, line: line)
        var at = b.frame, still = 0
        for _ in 0..<20 where still < 3 {
            RunLoop.current.run(until: .now.addingTimeInterval(0.15))
            let now = b.frame
            if now == at { still += 1 } else { print("MOVED \(what)", at, now); still = 0 }
            at = now
        }
        b.tap()
    }
    private func send(line: UInt = #line) { tapStill(app.navigationBars.buttons["Send"], "the send button", line: line) }

    private func openLetter(_ subject: String) {
        see(text(subject), subject, 20)
        text(subject).tap()
    }

    func testTheInboxShowsLettersOfEveryMailboxAndOpensOne() {
        see(text("Timetable"), "the letter of the second mailbox", 20)
        openLetter("Game night")
        see(app.webViews.staticTexts.containing(NSPredicate(format: "label CONTAINS 'on Friday at seven'")).firstMatch, "the text of the letter")
    }

    /// 2026-12-25: the iPad had no way from the mail to the calendar, and other buttons than the iPhone.
    func testTheIPadHasTheTabsOfThePhone() throws {
        try XCTSkipUnless(isPad, "the tabs along the top")
        see(text("Timetable"), "the inbox", 20)
        for name in ["Mail", "Calendar", "Reminders", "Search"] { see(app.buttons[name].firstMatch, "the tab \(name)") }
        for name in ["Select", "More", "New Message"] { see(app.buttons[name].firstMatch, "the button \(name)") }
        text("Game night").tap()
        see(app.buttons["Delete"].firstMatch, "the letter's buttons")
        XCTAssertTrue(app.buttons["Calendar"].firstMatch.isHittable, "the tabs stay beside an open letter")
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("tabs-mail-tall")
        app.buttons["Calendar"].firstMatch.tap()
        see(app.buttons["Today"].firstMatch, "the calendar")
        app.buttons["Mail"].firstMatch.tap()
        see(app.webViews.staticTexts.containing(NSPredicate(format: "label CONTAINS 'on Friday at seven'")).firstMatch, "the letter is still open")
        app.buttons["Reminders"].firstMatch.tap()
        see(app.buttons["New Reminder"].firstMatch, "the reminders")
        app.buttons["Search"].firstMatch.tap()
        see(app.searchFields.firstMatch, "the search")
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("tabs-search")
        XCTAssertTrue(app.buttons["Mail"].firstMatch.isHittable, "the search has a way out")
        XCUIDevice.shared.orientation = .landscapeLeft
        for name in ["Reminders", "Calendar", "Mail"] {
            app.buttons[name].firstMatch.tap()
            RunLoop.current.run(until: .now.addingTimeInterval(1.5))
            picture("tabs-\(name.lowercased())")
        }
        see(text("Timetable"), "the letters again")
        let bar = app.buttons["Calendar"].firstMatch.frame
        for name in ["Select", "More"] { XCTAssertGreaterThanOrEqual(app.navigationBars.buttons[name].firstMatch.frame.minY, bar.maxY - 2, "\(name) stands under the tabs, not behind them") }
        for name in ["Sorting", "New Message"] { XCTAssertTrue(app.buttons[name].firstMatch.isHittable, "\(name) under the letters") }
    }

    /// 2026-12-23: the cursor stood at the end of the quoted letter, and nothing could be typed.
    func testAReplyIsTypedAboveTheQuoteAndGoesToTheRightPerson() {
        openLetter("Game night")
        reply()
        see(app.keyboards.firstMatch, "the keyboard")
        app.typeText("Yes, I will come.")
        send()
        until("the reply is with the server") { server.sent.count == 1 }
        let sent = server.sent[0]
        XCTAssertEqual(sent.to, ["tom@friends.test"])
        XCTAssertNil(sent.hold)
        let body = server.text(of: sent)
        XCTAssertTrue(body.contains("Yes, I will come."), body)
        if let answer = body.range(of: "Yes, I will come."), let quote = body.range(of: "on Friday at seven") { XCTAssertLessThan(answer.lowerBound, quote.lowerBound) }
        XCTAssertEqual(server.letters(of: me, in: "sent").count, 2, "the answer is among the sent letters")
    }

    /// Hold the send button, choose a time; the server holds the letter; deleted, it never goes out.
    func testALetterIsPlannedShownAndTakenBack() throws {
        try onlyOnThePhone()
        openLetter("Exam results")
        reply()
        see(app.keyboards.firstMatch, "the keyboard")
        app.typeText("Thank you.")
        app.navigationBars.buttons["Send"].press(forDuration: 1.2)
        see(button("tomorrow"), "tomorrow morning in the menu")
        button("tomorrow").tap()
        until("the server holds the letter") { server.sent.first?.hold ?? 0 > 3600 }
        if app.navigationBars.buttons.firstMatch.exists, !app.tabBars.firstMatch.isHittable { app.navigationBars.buttons.firstMatch.tap() }
        tab("Mailboxes")
        see(button("Send Later"), "the Send Later mailbox")
        button("Send Later").tap()
        see(text("weber@uni.test"), "the planned letter")
        text("weber@uni.test").tap()
        see(button("Delete"), "the menu of the letter")
        button("Delete").tap()
        until("the server was told to stop it") { server.sent.isEmpty }
    }

    func testAVIPGetsAStarAndAMailboxOfTheirOwn() throws {
        try onlyOnThePhone()
        see(text("Exam results"), "the letter", 20)
        text("Exam results").press(forDuration: 1.2)
        see(button("Add to VIP"), "the menu of the letter")
        button("Add to VIP").tap()
        see(app.images["VIP"].firstMatch, "the star")
        tab("Mailboxes")
        see(button("VIP"), "the VIP mailbox")
        button("VIP").tap()
        see(text("Exam results"), "the letter of the VIP")
        XCTAssertFalse(text("Winter sale").isHittable)
    }

    /// 2026-12-23: sent and deleted letters of the second mailbox were nowhere to be seen.
    func testAllSentAndAllTrashShowEveryMailbox() {
        see(text("Timetable"), "the inbox", 20)
        tab("Mailboxes")
        see(mailbox("All Sent"), "All Sent")
        mailbox("All Sent").tap()
        see(text("Homework from school"), "a sent letter of the second mailbox", 15)
        if !isPad { app.navigationBars.buttons.firstMatch.tap() }
        see(mailbox("All Trash"), "the bin")
        mailbox("All Trash").tap()
        see(text("Thrown away at school"), "a deleted letter of the second mailbox", 15)
    }

    func testADeletedLetterGoesToTheBin() {
        see(text("Winter sale"), "the letter", 20)
        text("Winter sale").press(forDuration: 1.2)
        see(button("Delete"), "the menu")
        button("Delete").tap()
        if app.alerts.buttons["Delete"].waitForExistence(timeout: 1) { app.alerts.buttons["Delete"].tap() }
        until("it is in the bin") { server.letters(of: me, in: "trash").contains { $0.subject == "Winter sale" } }
        until("it left the list") { !text("Winter sale").exists }
    }

    /// 2026-12-23: the app closed itself when the calendar was opened right after a letter was sent.
    func testEveryTabOpensRightAfterSending() {
        openLetter("Game night")
        reply()
        see(app.keyboards.firstMatch, "the keyboard")
        app.typeText("Yes.")
        send()
        until("it is sent") { server.sent.count == 1 }
        if !app.tabBars.firstMatch.isHittable { app.navigationBars.buttons.firstMatch.tap() }
        for name in ["Calendar", "Reminders", "Mailboxes", "Mail"] {
            tab(name)
            RunLoop.current.run(until: .now.addingTimeInterval(1))
            XCTAssertEqual(app.state, .runningForeground, "the app is gone after \(name)")
        }
    }

    /// 2026-12-24: question and answer were rows and letters of their own. One row; its page has all of
    /// them, the own answer from Sent too, the newest on top, none repeating the one it answers.
    func testAConversationIsOnePageWithTheNewestOnTop() {
        see(text("Class trip"), "the conversation", 20)
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Class trip'")).count, 1, "one row for the conversation")
        openLetter("Class trip")
        see(text("Messages in thread: 3"), "how many letters there are")
        let cards = app.descendants(matching: .any).matching(identifier: "letter-card")
        until("all three letters are there") { cards.count == 3 }
        func words(_ part: String) -> XCUIElement { cards.descendants(matching: .staticText).matching(NSPredicate(format: "label CONTAINS %@", part)).firstMatch }
        see(words("Wonderful, thank you!"), "the newest letter")
        see(words("Yes, the big one."), "the own answer")
        see(words("Can Anna bring the tent?"), "the question")
        picture("conversation")
        XCTAssertLessThan(words("Wonderful, thank you!").frame.minY, words("Yes, the big one.").frame.minY)
        XCTAssertLessThan(words("Yes, the big one.").frame.minY, words("Can Anna bring the tent?").frame.minY)
        XCTAssertFalse(words("Lena Koch <lena@parents.test> wrote").exists, "the quote is hidden")
        button("See More").tap()
        see(words("wrote:"), "the quote, asked for")
        // At first only the newest letter is whole; any of them opens and folds.
        let fold = cards.buttons.matching(NSPredicate(format: "label == 'Collapse'"))
        XCTAssertEqual(fold.count, 1, "only the newest letter is whole")
        words("Can Anna bring the tent?").tap()
        until("the older letter is open") { fold.count == 2 }
        picture("conversation-older-open")
        fold.element(boundBy: 1).tap()
        until("it is folded again") { fold.count == 1 }
        fold.firstMatch.tap()
        until("the newest one folds too") { fold.count == 0 }
        words("Wonderful, thank you!").tap()
        until("and opens again") { fold.count == 1 }
    }

    /// A screen of the system's own, in a process of its own: its buttons come and go for the test, their place does not.
    private func closeSystemScreen(phone: CGVector, pad: CGVector, line: UInt = #line, closed: () -> Bool) {
        let at = UIDevice.current.userInterfaceIdiom == .pad ? pad : phone
        for _ in 0..<5 where !closed() {
            app.coordinate(withNormalizedOffset: at).tap()
            RunLoop.current.run(until: .now.addingTimeInterval(1.5))
        }
        XCTAssertTrue(closed(), "still open", line: line)
    }
    private func picture(_ name: String) {
        let dir = URL(filePath: "/tmp/gryonixmail-uitest")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Both devices may run at the same time.
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "-ipad" : ""
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: dir.appending(path: name + device + ".png"))
    }

    /// 2026-12-28: the app keeps people of its own, without Apple's Contacts, and iCloud (here a folder) carries them both ways.
    func testTheDevicesOwnPeopleGoToICloudAndBack() throws {
        try onlyOnThePhone()
        // What the app keeps itself stays from one run to the next, so the names are new each time.
        let run = String(Int.random(in: 1000...9999)), nora = "Nora" + run, greta = "Greta" + run
        let there = URL(filePath: "/tmp/gryonixmail-uitest/own-cloud")
        try? FileManager.default.removeItem(at: there)
        app.terminate()
        app.launchArguments += ["-iCloudSync", "YES", "-contactsInICloud", "YES", "-calendarsInICloud", "YES", "-remindersInICloud", "YES", "-notesInICloud", "NO", "-gmOwnCloud", there.path]
        app.launch()
        tab("Contacts")
        see(app.buttons["contact.new"].firstMatch, "the button for a new person")
        app.buttons["contact.new"].firstMatch.tap()
        let first = app.textFields["First name"].firstMatch
        see(first, "the form"); focus(first); first.typeText(nora)
        app.buttons["contact.save"].firstMatch.tap()
        see(text(nora), "the new person"); picture("own-1")
        func person() -> (URL, [String: Any])? {
            for f in (try? FileManager.default.contentsOfDirectory(at: there, includingPropertiesForKeys: nil)) ?? [] where f.pathExtension == "json" {
                if let d = try? Data(contentsOf: f), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], o["kind"] as? String == "person", (o["text"] as? String)?.contains(nora) == true { return (f, o) }
            }
            return nil
        }
        until("the person is in the folder", 15) { person() != nil }
        var (file, card) = person()!
        card["text"] = (card["text"] as! String).replacingOccurrences(of: nora, with: greta)
        card["changed"] = Date.now.timeIntervalSinceReferenceDate
        try JSONSerialization.data(withJSONObject: card).write(to: file)
        func people() {
            again(); tab("Contacts")
            if text("All Contacts").waitForExistence(timeout: 3) { text("All Contacts").tap() }
        }
        people()
        see(text(greta), "changed on the other device", 15); picture("own-2")
        card["gone"] = true; card["text"] = ""; card["changed"] = Date.now.timeIntervalSinceReferenceDate
        try JSONSerialization.data(withJSONObject: card).write(to: file)
        people()
        until("deleted on the other device", 15) { !text(greta).exists && app.buttons["contact.new"].exists }
        XCTAssertFalse(text(greta).exists, "deleted on the other device"); picture("own-3")
        tab("Settings"); picture("own-4")
        let page = text("Импорт и экспорт").exists ? text("Импорт и экспорт") : text("Import and Export")
        for _ in 0..<5 where !page.isHittable { app.swipeUp(velocity: .slow) }
        page.tap(); RunLoop.current.run(until: .now.addingTimeInterval(1)); picture("own-5")
        app.swipeUp(); picture("own-6"); app.swipeUp(); picture("own-7")
    }

    /// 2026-12-28: two signatures of a mailbox, one for new letters and one for answers, changed in the letter itself.
    func testTwoSignaturesOfAMailbox() throws {
        try onlyOnThePhone()
        see(text("Timetable"), "the inbox", 20)
        openSchoolSettings()
        for _ in 0..<4 where !button("Signatures").isHittable { app.swipeUp(velocity: .slow) }
        button("Signatures").tap()
        for (name, words) in [("Formal", "Regards"), ("Friendly", "Cheers")] {
            see(button("Add Signature"), "the button for a new one")
            button("Add Signature").tap()
            see(app.buttons[name].firstMatch, "the names offered")
            app.buttons[name].firstMatch.tap()
            let field = app.textViews["signature.text"].firstMatch
            see(field, "the page of the signature")
            focus(field)
            field.typeText(words)
            picture("signature-page")
            app.navigationBars.buttons.firstMatch.tap()
            see(button("Add Signature"), "the list again")
        }
        button("For Replies").tap()
        app.buttons["Friendly"].firstMatch.tap()
        picture("signatures")
        again()
        see(text("Timetable"), "the inbox", 20)
        text("Timetable").tap()
        reply()
        see(app.buttons["Signature"].firstMatch, "the button of the signature")
        let letter = app.textViews.firstMatch
        until("the friendly one in the answer") { (letter.value as? String)?.contains("Cheers") == true }
        app.buttons["Signature"].firstMatch.tap()
        see(app.buttons["Formal"].firstMatch, "the signatures")
        picture("signature-menu")
        app.buttons["Formal"].firstMatch.tap()
        until("the formal one in its place") { let v = letter.value as? String ?? ""; return v.contains("Regards") && !v.contains("Cheers") }
        picture("signature-letter")
    }

    /// 2026-12-26: the contacts of a mailbox beside the system's, and what a mailbox is used for in one place, with pictures.
    func testTheContactsOfAMailbox() throws {
        try onlyOnThePhone()
        server.addCard("mia", "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:mia\r\nN:Sommer;Mia;;;\r\nFN:Mia Sommer\r\nEMAIL;TYPE=HOME:mia@friends.test\r\nTEL;TYPE=CELL:+43 660 1234567\r\nNOTE:likes tea\r\nEND:VCARD\r\n")
        see(text("Timetable"), "the inbox", 20)
        openSchoolSettings()
        let uses = app.switches["mailbox.use.contacts"].firstMatch
        for _ in 0..<6 where !(uses.exists && uses.isHittable) { app.swipeUp(velocity: .slow) }
        see(uses, "the switch for contacts")
        for s in ["contacts", "notes"] {
            let one = app.switches["mailbox.use.\(s)"].firstMatch
            (one.switches.firstMatch.exists ? one.switches.firstMatch : one).tap()
            until("\(s) switched on", 20) { isOn(one) && one.isEnabled }
        }
        picture("mailbox-uses")
        again()
        see(text("Timetable"), "the inbox", 20)
        tab("Contacts")
        see(text("Mia Sommer"), "the contact of the mailbox")
        picture("mailbox-contacts")
        text("Mia Sommer").tap()
        app.buttons["contact.edit"].tap()
        let family = app.textFields["Last name"].firstMatch
        see(family, "the form")
        focus(family)
        family.typeText("berg")
        app.buttons["contact.save"].tap()
        until("the server has it, with what the app does not know", 15) { server.contacts.contains { $0.contains("berg") && $0.contains("NOTE:likes tea") && $0.contains("UID:mia") } }
        picture("mailbox-contact-changed")
    }

    /// A letter of somebody new: a number in it is held and goes to a contact, its sender becomes one.
    func testPeopleOfALetterGoToTheContacts() throws {
        try onlyOnThePhone()
        server.addCard("mia", "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:mia\r\nN:Sommer;Mia;;;\r\nFN:Mia Sommer\r\nEMAIL;TYPE=HOME:mia@friends.test\r\nTEL;TYPE=CELL:+43 660 1234567\r\nEND:VCARD\r\n")
        server.add(to: school, subject: "Boat trip", from: ("Nora Winter", "nora@friends.test"),
                   text: "Hi!\n\nMia has a new number: +43 699 1112223, or write to mia@friends.test.\nThe order number is 1234567890.\n\nNora Winter\nTel. +43 660 7654321", minutesAgo: 1)
        see(text("Timetable"), "the inbox", 20)
        openSchoolSettings()
        let uses = app.switches["mailbox.use.contacts"].firstMatch
        for _ in 0..<6 where !(uses.exists && uses.isHittable) { app.swipeUp(velocity: .slow) }
        (uses.switches.firstMatch.exists ? uses.switches.firstMatch : uses).tap()
        until("switched on", 20) { isOn(uses) }
        again()
        openLetter("Boat trip")
        let add = app.buttons["letter.newPerson"].firstMatch
        see(add, "that Nora is new")
        let number = app.links["+43 699 1112223"].firstMatch
        see(number, "the number is a link")
        XCTAssertFalse(app.links["1234567890"].exists)
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("letter-people")
        number.press(forDuration: 1)
        see(button("Add to Contact"), "the menu of the number")
        picture("letter-people-menu")
        button("Add to Contact").tap()
        see(text("Mia Sommer"), "the people to choose from")
        text("Mia Sommer").tap()
        let save = app.buttons["contact.save"].firstMatch
        see(save, "Mia's card with the number")
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("letter-people-update")
        save.tap()
        until("Mia has both numbers", 15) { server.contacts.contains { $0.contains("UID:mia") && $0.contains("1112223") && $0.contains("1234567") } }
        until("the form is gone") { !save.exists }
        app.links["mia@friends.test"].firstMatch.press(forDuration: 1)
        see(button("Open Contact"), "Mia is known")
        picture("letter-people-known")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap()
        until("the menu is gone") { !button("Open Contact").exists }
        see(add, "Nora is still new")
        add.tap()
        button("Create Contact").tap()
        see(save, "Nora's card")
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("letter-people-new")
        if app.buttons.containing(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Account", "iPhone")).firstMatch.exists { button("Account").tap(); button(school).tap() }
        save.tap()
        until("Nora is a contact, with the number of her signature", 15) { server.contacts.contains { $0.contains("Winter") && $0.contains("nora@friends.test") && $0.contains("7654321") } }
        until("nothing more is offered") { !add.exists }
        XCTAssertFalse(server.contacts.contains { $0.contains("Winter") && $0.contains("1112223") }, "Mia's number is not Nora's")
        picture("letter-people-done")
    }

    /// The contacts of a mailbox whose people lie on an Exchange server.
    func testTheContactsOfAnExchangeMailbox() throws {
        try onlyOnThePhone()
        see(text("Timetable"), "the inbox", 20)
        openSchoolSettings()
        let way = button("Server and Sign-In")
        for _ in 0..<6 where !(way.exists && way.isHittable) { app.swipeUp(velocity: .slow) }
        way.tap()
        let address = app.textFields["Optional"].firstMatch
        for _ in 0..<6 where !(address.exists && address.isHittable) { app.swipeUp(velocity: .slow) }
        see(address, "the field for the address")
        focus(address)
        address.typeText("\(server.url)/EWS/Exchange.asmx")
        app.navigationBars.buttons["Save"].tap()
        until("saved", 20) { !address.exists }
        let uses = app.switches["mailbox.use.contacts"].firstMatch
        for _ in 0..<6 where !(uses.exists && uses.isHittable) { app.swipeDown(velocity: .slow) }
        see(uses, "the switch for contacts")
        (uses.switches.firstMatch.exists ? uses.switches.firstMatch : uses).tap()
        until("switched on", 20) { isOn(uses) }
        // Started again, the test's mailboxes would have no address any more.
        let search = app.tabBars.buttons["Search"].firstMatch
        for _ in 0..<4 where !(search.exists && search.isHittable) { app.navigationBars.buttons.firstMatch.tap() }
        tab("Contacts")
        see(text("Nora Winter"), "the contact of the mailbox")
        text("Nora Winter").tap()
        see(text("Harbour Clinic"), "the card")
        picture("exchange-contact")
        app.buttons["contact.edit"].tap()
        let family = app.textFields["Last name"].firstMatch
        see(family, "the form")
        focus(family)
        family.typeText("berg")
        app.buttons["contact.save"].tap()
        until("Exchange was told the new name and nothing else", 15) {
            server.exchangeChanges.contains { $0.contains("<t:Surname>Winterberg</t:Surname>") && !$0.contains("PhoneNumber") && !$0.contains("CompanyName") }
        }
        see(text("Nora Winterberg"), "the changed card")
        picture("exchange-contact-changed")
    }

    /// 2026-12-26: the day knows whose birthday it is and which note is used on such days.
    func testMyDayKnowsPeopleAndNotes() throws {
        try onlyOnThePhone()
        let words = { (part: String) in self.app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", part)).firstMatch }
        app.terminate()
        app.launchArguments += ["-gmFakePeople"]
        app.launchEnvironment["GM_UITEST_NOTE_HABIT"] = "Shopping"
        app.launch()
        see(text("Timetable"), "the inbox", 20)
        tab("My Day")
        see(words("Kate Bell"), "whose birthday it is", 15)
        see(words("Shopping"), "the usual note")
        picture("my-day")
        app.buttons["birthday.mark"].firstMatch.tap()
        button("By Phone").tap()
        see(words("Congratulated by phone"), "the mark")
        XCTAssertFalse(button("Call").exists)
        picture("my-day-marked")
        for _ in 0..<4 where !words("Daniel Higgins").isHittable { app.swipeUp(velocity: .slow) }
        see(words("Daniel Higgins"), "the next birthday")
        picture("my-day-soon")
        button("Gift Ideas").tap()
        until("the note for the present is open", 10) { (self.app.textViews["note.text"].firstMatch.value as? String)?.contains("Daniel Higgins") == true }
        picture("my-day-present")
    }

    /// 2026-12-26: the people of iCloud go into a mailbox by themselves, once each, and a file of cards is read.
    func testContactsAreCopiedAndRead() throws {
        try onlyOnThePhone()
        server.addCard("anna", "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:anna\r\nN:Haro;Anna;;;\r\nFN:Anna Haro\r\nEMAIL;TYPE=HOME:anna-haro@example.com\r\nNOTE:was here before\r\nEND:VCARD\r\n")
        app.terminate()
        app.launchArguments += ["-gmFakePeople"]
        let sign = "/tmp/gryonixmail-uitest/people-changed"
        try? FileManager.default.removeItem(atPath: sign)
        app.launchEnvironment["GM_UITEST_PEOPLE"] = sign
        app.launch()
        see(text("Timetable"), "the inbox", 20)
        tab("Contacts")
        see(text("Kate"), "the people")
        app.buttons["contacts.more"].firstMatch.tap()
        see(button("Automatic Copy"), "the menu")
        picture("contacts-menu")
        button("Automatic Copy").tap()
        let to = app.switches["contacts.copy.\(school)"].firstMatch
        see(to, "the mailbox to copy into")
        (to.switches.firstMatch.exists ? to.switches.firstMatch : to).tap()
        until("everybody is there, and Anna once", 30) { server.contacts.count == 7 }
        XCTAssertTrue(server.contacts.contains { $0.contains("NOTE:was here before") && $0.contains("UID:anna") })
        see(text("7 of 7"), "it says so")
        picture("contacts-copy")
        // Meanwhile somebody is added in Apple's Contacts, and John gets a second number.
        try "".write(toFile: sign, atomically: true, encoding: .utf8)
        until("the new one and the new number are there by themselves", 20) { server.contacts.contains { $0.contains("Winter") } && server.contacts.contains { $0.contains("Appleseed") && $0.contains("555-000-7777") } }
        XCTAssertEqual(server.contacts.count, 8, "John is changed and not written a second time")
        see(text("8 of 8"), "it says so")
        try? FileManager.default.removeItem(atPath: sign)
        let written = server.cardVersions
        let file = "/tmp/gryonixmail-uitest/new.vcf"
        try "BEGIN:VCARD\r\nVERSION:3.0\r\nN:Lind;Eva;;;\r\nFN:Eva Lind\r\nTEL;TYPE=CELL:+43 660 7654321\r\nNOTE:from a file\r\nEND:VCARD\r\nBEGIN:VCARD\r\nVERSION:3.0\r\nN:Bell;Kate;;;\r\nFN:Kate Bell\r\nEMAIL:kate-bell@example.com\r\nEND:VCARD\r\n"
            .write(toFile: file, atomically: true, encoding: .utf8)
        again(["GM_UITEST_VCF": file])
        see(text("Eva Lind"), "the people of the file", 25)
        XCTAssertEqual(server.cardVersions, written, "nobody is written twice")
        let home = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "To")).firstMatch
        home.tap()
        picture("contacts-import-where")
        button(school).tap()
        see(text("Already There"), "Kate has been copied")
        picture("contacts-import")
        app.buttons["contacts.import"].firstMatch.tap()
        until("the new one is on the server", 15) { server.contacts.contains { $0.contains("Eva") } }
        XCTAssertEqual(server.contacts.count, 9)
        see(text("Eva Lind"), "she stands in the list")
        picture("contacts-imported")
    }

    /// 2026-12-26: on its side the bar's buttons lay on each other at the left, and turned back the strip stood beside its glass.
    func testTheBarTurnsWithThePhone() throws {
        try onlyOnThePhone()
        see(text("Timetable"), "the inbox", 20)
        tab("Contacts")
        let names = ["My Day", "Mail", "Mailboxes", "Calendar", "Reminders", "Notes", "Contacts"]
        let search = app.tabBars.buttons["Search"].firstMatch
        var wrong: [String] = []
        func look(_ when: String) {
            RunLoop.current.run(until: .now.addingTimeInterval(1.5))
            picture("bar-" + when)
            let window = app.windows.firstMatch.frame, round = search.frame
            // Those scrolled out of sight are cut off at the strip's end.
            let all = names.map { app.tabBars.buttons[$0].firstMatch.frame }.filter { $0.width > 1 && $0.maxX > 0 && $0.minX < window.maxX }
            let fine = zip(all, all.dropFirst()).allSatisfy { $0.midX + 40 < $1.midX } && all.count > 2 && window.contains(round) && round.maxX > window.maxX - 140
                && all.last!.maxX <= round.minX && all.last!.maxX > round.minX - 90 && abs(all.last!.midY - round.midY) < 6
            if !fine { wrong.append("\(when): \(all.map { "\(Int($0.minX))–\(Int($0.maxX)) y\(Int($0.midY))" }) round \(round)") }
        }
        look("upright")
        let notes = app.tabBars.buttons["Notes"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        notes.press(forDuration: 0.02, thenDragTo: notes.withOffset(CGVector(dx: -150, dy: 0)), withVelocity: .slow, thenHoldForDuration: 1.5)
        let contacts = app.tabBars.buttons["Contacts"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        contacts.press(forDuration: 0.5, thenDragTo: contacts.withOffset(CGVector(dx: 60, dy: 0)), withVelocity: .slow, thenHoldForDuration: 1.5)
        XCUIDevice.shared.orientation = .landscapeLeft
        look("on-its-side")
        XCUIDevice.shared.orientation = .portrait
        look("turned-back")
        XCTAssertEqual(wrong, [])
    }

    /// 2026-12-26: the bar under a note shrank to the button of a table that was gone.
    func testTheBarOfANoteStaysWhole() throws {
        try onlyOnThePhone()
        see(text("Timetable"), "the inbox", 20)
        tab("Notes")
        app.buttons["note.new"].firstMatch.tap()
        let page = app.textViews["note.text"].firstMatch
        see(page, "the page")
        page.typeText("Plan\n")
        func whole(_ when: String, line: UInt = #line) {
            for b in ["note.textformat", "note.checklist", "note.tablecells", "note.paperclip", "note.pencil.tip.crop.circle"] {
                until("\(b) \(when)", 5, line: line) { app.buttons[b].firstMatch.isHittable }
            }
        }
        whole("while writing")
        app.buttons["note.tablecells"].firstMatch.tap()
        see(app.descendants(matching: .any)["note.cell.0.0"].firstMatch, "the table")
        whole("in a table")
        picture("note-bar-table")
        app.buttons["note.tablecells"].firstMatch.tap()
        button("Delete Table").tap()
        whole("after the table is gone")
        page.typeText("on")
        whole("writing on")
        picture("note-bar-after")
    }

    /// 2026-12-28: the padlock on top of the list closes all locked notes, and the settings say when they close.
    func testThePadlockOfTheNotes() throws {
        try onlyOnThePhone()
        see(text("Timetable"), "the inbox", 20)
        func item(_ name: String) -> XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", name)).firstMatch }
        tab("Notes")
        app.buttons["note.new"].firstMatch.tap()
        let page = app.textViews["note.text"].firstMatch
        see(page, "the page")
        page.typeText("Padlock\nSecret words")
        app.buttons["note.done"].firstMatch.tap()
        app.buttons["note.more"].firstMatch.tap(); item("Lock").tap()
        see(item("Create a Separate Password"), "with what to lock"); item("Create a Separate Password").tap()
        for name in ["New Password", "Verify Password"] {
            let field = app.secureTextFields[name].firstMatch
            see(field, name); field.tap(); field.typeText("Tree-4711")
        }
        picture("lock-form")
        app.navigationBars.buttons.matching(NSPredicate(format: "label IN {'Done', 'Confirm'}")).firstMatch.tap()
        see(app.buttons["notes.lock"].firstMatch, "the padlock of the note", 15); picture("lock-note")
        app.navigationBars.buttons.firstMatch.tap()
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        see(app.buttons["notes.lock"].firstMatch, "the padlock of the list"); picture("lock-list")
        app.buttons["notes.lock"].firstMatch.tap()
        XCTAssertTrue(app.buttons["notes.lock"].firstMatch.waitForNonExistence(timeout: 5)); picture("lock-closed")
        tab("Settings"); app.swipeUp(); text("Notes").tap()
        see(app.buttons["notes.password.reset"].firstMatch, "the settings of the lock"); picture("lock-settings")
    }

    /// 2026-12-28: chosen words of a note offer what Apple's Notes offers.
    func testTheMenuOverChosenWords() throws {
        try onlyOnThePhone()
        see(text("Timetable"), "the inbox", 20)
        tab("Settings"); picture("menu-settings"); text("On My Devices").tap()
        see(app.buttons["sync.pair"].firstMatch, "the way by QR code"); picture("menu-sync")
        app.buttons["sync.pair"].firstMatch.tap(); app.buttons["Show Code"].firstMatch.tap(); picture("menu-pair"); app.buttons["pair.close"].firstMatch.tap()
        tab("Notes")
        app.buttons["note.new"].firstMatch.tap()
        let page = app.textViews["note.text"].firstMatch
        see(page, "the page")
        // With something to paste the arrow of the menu is always at the same place.
        UIPasteboard.general.string = "Wonderful"
        page.typeText("Plan" + String(repeating: "\nWonderful", count: 8))
        app.windows.firstMatch.coordinate(withNormalizedOffset: .init(dx: 0.12, dy: 0.3)).doubleTap()
        func item(_ name: String) -> XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", name)).firstMatch }
        see(item("Cut"), "the menu"); picture("menu-1")
        app.windows.firstMatch.coordinate(withNormalizedOffset: .init(dx: 0.776, dy: 0.349)).tap()
        // The bar has a link of its own; the divider is in the menu alone.
        if !item("Insert Divider Line").waitForExistence(timeout: 2) { app.windows.firstMatch.coordinate(withNormalizedOffset: .init(dx: 0.776, dy: 0.349)).tap() }
        see(item("Insert Divider Line"), "our part of it"); RunLoop.current.run(until: .now.addingTimeInterval(1)); picture("menu-2")
        app.windows.firstMatch.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)).press(forDuration: 0.05, thenDragTo: app.windows.firstMatch.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.15)))
        RunLoop.current.run(until: .now.addingTimeInterval(1)); picture("menu-3")
        see(item("Format"), "the format"); item("Format").tap()
        RunLoop.current.run(until: .now.addingTimeInterval(1)); picture("menu-4")
        app.windows.firstMatch.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.05)).tap()
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        // The bar has gone to the looks of the chosen words; on to the lines.
        app.buttons["note.bold"].firstMatch.tap(); picture("menu-bar-look")
        app.buttons["note.strikethrough"].firstMatch.swipeLeft()
        RunLoop.current.run(until: .now.addingTimeInterval(1)); picture("menu-bar-lines")
        app.buttons["note.arrow.up.to.line"].firstMatch.tap(); app.buttons["note.quote"].firstMatch.tap()
        RunLoop.current.run(until: .now.addingTimeInterval(1)); picture("menu-bar-done")
        app.buttons["note.done"].firstMatch.tap()
        see(app.buttons["note.new"].firstMatch, "the bar without the keyboard")
        RunLoop.current.run(until: .now.addingTimeInterval(1)); picture("menu-bar-rest")
    }

    /// Notes come from a folder of files, each once, with their lists and pictures; without iCloud they are on this device.
    func testNotesAreImported() throws {
        try onlyOnThePhone()
        let folder = URL(filePath: "/tmp/gryonixmail-uitest/notes"), pictures = folder.appending(path: "Attachments")
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        try UIGraphicsImageRenderer(size: CGSize(width: 300, height: 160)).pngData { c in UIColor.systemTeal.setFill(); c.fill(CGRect(x: 0, y: 0, width: 300, height: 160)) }
            .write(to: pictures.appending(path: "a b.png"))
        try "Trip to Graz\n\n- [x] Tickets\n- [ ] Hotel\n\n![](Attachments/a%20b.png)\n\n**Bring** a coat".write(to: folder.appending(path: "Trip.md"), atomically: true, encoding: .utf8)
        try "<html><body><div><h1>Soup</h1></div><ul><li>Leek</li><li>Salt &amp; pepper</li></ul></body></html>".write(to: folder.appending(path: "Soup.html"), atomically: true, encoding: .utf8)
        app.terminate()
        app.launchEnvironment["GM_UITEST_NOTES"] = folder.path
        app.launch()
        see(text("Timetable"), "the inbox", 20)
        tab("Notes")
        XCTAssertFalse(text("iCloud").exists, "iCloud is off")
        func bring(_ said: String) {
            app.buttons["More"].firstMatch.tap()
            app.buttons["notes.import"].firstMatch.tap()
            let done = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'notes.import.done' AND label CONTAINS %@", said)).firstMatch
            for _ in 0..<3 where !done.waitForExistence(timeout: 4) { app.swipeUp() }
            see(done, said)
        }
        text("Notes").firstMatch.tap()
        bring("Notes imported: 2")
        picture("notes-import")
        app.buttons["Close"].firstMatch.tap()
        bring("2")
        picture("notes-import-again")
        app.buttons["Close"].firstMatch.tap()
        app.navigationBars.buttons.firstMatch.tap()
        see(text("Imported Notes"), "their folder")
        picture("notes-import-folder")
        text("Imported Notes").tap()
        see(text("Soup"), "the second note")
        text("Trip to Graz").tap()
        see(app.textViews["note.text"].firstMatch, "the note")
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("notes-import-note")
        // The notes of the simulator are not a test's own: what came goes again, or the next run finds it there.
        for _ in 0..<2 { app.navigationBars.buttons.firstMatch.tap() }
        text("Imported Notes").press(forDuration: 1)
        button("Delete").tap()
        button("Delete Folder").tap()
        until("the folder is gone") { !text("Imported Notes").exists }
    }

    /// 2026-12-24: a list could only be deleted, not switched off.
    func testAReminderListIsSwitchedOffAndOnAgain() {
        see(text("Timetable"), "the inbox", 20)
        tab("Reminders")
        see(app.buttons["Edit"].firstMatch, "Edit")
        let list = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reminders'"))
        let before = list.count
        app.buttons["Edit"].firstMatch.tap()
        see(app.switches["On This Device"].firstMatch, "the switch of the device's lists")
        picture("reminders-edit")
        let row = app.collectionViews.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reminders'")).firstMatch
        see(row, "the list")
        XCTAssertTrue(row.isSelected)
        row.tap()
        until("the list is off") { !row.isSelected }
        app.buttons["Done"].firstMatch.tap()
        until("the list left the first screen") { list.count == before - 1 }
        picture("reminders-off")
        app.buttons["Edit"].firstMatch.tap()
        see(row, "the list, still there to be switched on")
        row.tap()
        until("the list is on") { row.isSelected }
        app.buttons["Done"].firstMatch.tap()
        until("the list is back") { list.count == before }
    }

    /// 2026-12-24: the sections of a list could not be moved.
    func testSectionsOfAListAreMoved() {
        see(text("Timetable"), "the inbox", 20)
        tab("Reminders")
        let list = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reminders'"))
        see(app.buttons["Edit"].firstMatch, "the first screen")
        list.element(boundBy: list.count - 1).tap()
        see(app.navigationBars.buttons["More"].firstMatch, "the menu of the list")
        app.navigationBars.buttons["More"].firstMatch.tap()
        see(button("Manage Sections"), "Manage Sections")
        button("Manage Sections").tap()
        let new = app.textFields["New Section"].firstMatch
        see(new, "the field for a new section")
        new.tap()
        new.typeText("Alpha\n")
        new.typeText("Beta\n")
        func field(_ name: String) -> XCUIElement { app.textFields.matching(NSPredicate(format: "value == %@", name)).firstMatch }
        see(field("Beta"), "the second section")
        picture("sections")
        XCTAssertLessThan(field("Alpha").frame.minY, field("Beta").frame.minY)
        let handles = app.collectionViews.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reorder'"))
        // The first touch closes the keyboard, and the sheet moves with it.
        handles.element(boundBy: 1).press(forDuration: 0.6, thenDragTo: handles.element(boundBy: 0))
        RunLoop.current.run(until: .now.addingTimeInterval(1.5))
        if field("Beta").frame.minY > field("Alpha").frame.minY { handles.element(boundBy: 1).press(forDuration: 0.6, thenDragTo: handles.element(boundBy: 0)) }
        until("Beta stands above Alpha") { field("Beta").frame.minY < field("Alpha").frame.minY }
        app.buttons["Done"].firstMatch.tap()
        see(text("Beta"), "the sections in the list")
        until("the list has the new order") { text("Beta").frame.minY < text("Alpha").frame.minY }
        picture("sections-moved")
    }

    /// Started once more, with what the app remembers.
    private func again(_ environment: [String: String] = [:]) {
        app.terminate()
        app.launchEnvironment["GM_UITEST_KEEP"] = "1"
        app.launchEnvironment.merge(environment) { $1 }
        app.launch()
    }

    /// 2026-12-24: the link to the letter an event was made from asked to install Apple's Mail.
    func testAnEventOpensItsLetterHere() {
        let old = server.add(to: school, box: "archive", subject: "Your appointment", from: ("Dr. Hahn", "praxis@hahn.test"),
                             text: "We are looking forward to seeing you.", minutesAgo: 90_000, isOld: true)
        see(text("Timetable"), "the inbox", 20)
        app.terminate()
        app.launchEnvironment["GM_UITEST_EVENT"] = "message:%3C\(old)@demo.test%3E"
        app.launchArguments += ["-calendarPlace", "{ level = day; }"]
        app.launch()
        see(text("Timetable"), "the inbox", 20)
        tab("Calendar")
        let event = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Dentist'")).firstMatch
        see(event, "the event", 15)
        event.tap()
        let link = button("Open message")
        see(link, "the way to the letter")
        if !link.isHittable { app.swipeUp() }
        picture("event-with-letter")
        link.tap()
        see(app.webViews.staticTexts.containing(NSPredicate(format: "label CONTAINS 'looking forward'")).firstMatch, "the letter in this app", 15)
        XCTAssertEqual(app.state, .runningForeground)
        picture("event-letter")
    }

    /// 2026-12-25: another app knows an event by the system's id and the start; the link opens the event itself, also
    /// when it starts this app, and goes to the day when there is no such event.
    func testALinkFromAnotherAppOpensTheEvent() {
        app.terminate()
        app.launchEnvironment["GM_UITEST_EVENT"] = "message:%3Cnone@demo.test%3E"
        app.launchEnvironment["GM_UITEST_LINK"] = "event"
        app.launch()
        let open = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Open"]
        if open.waitForExistence(timeout: 6) { open.tap() }
        see(button("Edit"), "the page of the event", 25)
        see(text("Dentist"), "its name")
        picture("link-event")
        app.terminate()
        app.launchEnvironment["GM_UITEST_LINK"] = "gone"
        app.launch()
        if open.waitForExistence(timeout: 6) { open.tap() }
        let day = Calendar.current.date(byAdding: .day, value: 40, to: .now)!
        see(text(day.formatted(.dateTime.month(.wide).locale(Locale(identifier: "en_GB")))), "the month of that day", 25)
        XCTAssertFalse(button("Edit").exists)
        picture("link-gone")
    }

    /// Letters that ask something and have no answer: a mailbox of their own, until they are answered or put aside.
    func testLettersThatWaitForMyAnswer() {
        app.terminate()
        server.add(to: me, subject: "Tent for Sunday", from: ("Tom Berger", "tom@friends.test"), text: "Hi Ben,\nCan you bring the tent on Sunday?\nTom", minutesAgo: 30)
        server.add(to: school, subject: "Elternabend", from: ("Lena Koch", "lena@parents.test"), text: "Liebe Eltern,\nbitte geben Sie mir bis Mittwoch Bescheid, ob Sie kommen.", minutesAgo: 60)
        server.add(to: me, subject: "Lovely evening", from: ("Eva Wolf", "eva@friends.test"), text: "Thanks a lot, see you soon!", minutesAgo: 20)
        server.add(to: me, subject: "Your order", from: ("Shop", "noreply@shop.test"), text: "Do you like your order? Please rate it.", minutesAgo: 10)
        app.launch()
        see(text("Tent for Sunday"), "the inbox", 20)
        tab("Mailboxes")
        see(mailbox("Waiting for Your Answer"), "the mailbox")
        picture("needs-answer-mailboxes")
        mailbox("Waiting for Your Answer").tap()
        see(text("Tent for Sunday"), "a question", 25)
        see(text("Elternabend"), "a request in German", 15)
        for other in ["Lovely evening", "Your order", "Class trip"] { XCTAssertFalse(text(other).exists, other) }
        picture("needs-answer")
        text("Elternabend").press(forDuration: 1.2)
        see(button("No Answer Needed"), "the menu")
        picture("needs-answer-menu")
        button("No Answer Needed").tap()
        until("it is not listed any more") { !text("Elternabend").exists }
        text("Tent for Sunday").tap()
        reply()
        see(app.keyboards.firstMatch, "the keyboard")
        app.typeText("Yes, the big one.")
        until("the words are in the letter") { app.textViews.containing(NSPredicate(format: "value CONTAINS 'the big one'")).firstMatch.exists }
        picture("needs-answer-reply")
        send()
        RunLoop.current.run(until: .now.addingTimeInterval(2))
        picture("needs-answer-sent")
        until("it is with the server", 20) { server.sent.count == 1 }
        if !isPad, !text("Waiting for Your Answer").waitForExistence(timeout: 3) { app.navigationBars.buttons.firstMatch.tap() }
        RunLoop.current.run(until: .now.addingTimeInterval(3))
        XCTAssertFalse(app.collectionViews.staticTexts["Tent for Sunday"].isHittable, "answered")
        picture("needs-answer-done")
    }

    /// Tickets and bookings are found without opening their letters, one line for each, and go into the calendar from the list.
    func testBookingsStandInUpcoming() {
        let cal = Calendar.current, f = DateFormatter()
        f.locale = Locale(identifier: "de_DE")
        f.dateFormat = "dd.MM.yyyy"
        func day(_ n: Int) -> String { f.string(from: cal.date(byAdding: .day, value: n, to: .now)!) }
        app.terminate()
        server.add(to: school, subject: "Ihre Bestellung 4711", from: ("Kartenhaus", "service@karten.test"), text: "Vielen Dank für Ihre Bestellung!\nVeranstaltung: Der Nussknacker\nDatum: \(day(20))\nBeginn: 19:30 Uhr\nOrt: Stadthalle\nBestellnummer: AB-471100", minutesAgo: 30)
        server.add(to: school, subject: "Erinnerung: Ihre Eintrittskarten", from: ("Kartenhaus", "service@karten.test"), text: "Bald ist es so weit!\nVeranstaltung: Der Nussknacker\nDatum: \(day(20))\nBeginn: 19:30 Uhr\nOrt: Stadthalle", minutesAgo: 5)
        server.add(to: me, subject: "Your appointment is confirmed", from: ("Dr. Beispiel", "praxis@arzt.test"), text: "Your appointment is on \(day(9)) at 10:30.\nPlease bring your card.", minutesAgo: 20)
        server.add(to: me, subject: "Tickets on sale now", from: ("Big Stage", "news@stage.test"), text: "Get your tickets!\nWinter Gala\n\(day(30)) 20:00", minutesAgo: 10)
        app.launch()
        see(text("Exam results"), "the inbox", 20)
        tab("Mailboxes")
        see(mailbox("Upcoming"), "the mailbox")
        mailbox("Upcoming").tap()
        see(text("Der Nussknacker"), "the show", 25)
        XCTAssertEqual(app.staticTexts.matching(identifier: "Der Nussknacker").count, 1, "two letters, one evening")
        XCTAssertFalse(text("Winter Gala").exists, "an advertisement")
        see(text("Appointment: Dr. Beispiel"), "the doctor by name")
        until("the doctor and the show") { app.buttons.matching(NSPredicate(format: "label == 'Add to calendar'")).count == 2 }
        picture("upcoming")
        app.buttons.matching(NSPredicate(format: "label == 'Add to calendar'")).element(boundBy: 1).tap()
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("upcoming-calendars")
        app.collectionViews.buttons.matching(NSPredicate(format: "label CONTAINS 'Home' OR label CONTAINS 'Calendar'")).firstMatch.tap()
        see(button("Already in calendar"), "it is in the calendar", 15)
        picture("upcoming-added")
        text("Der Nussknacker").tap()
        see(app.staticTexts["Already in calendar"].firstMatch, "the letter with its card", 15)
        picture("upcoming-letter")
    }

    /// 2026-12-25: today's events, reminders and letters on one page, and the notice of the morning made of them.
    func testMyDayHoldsTheDay() throws {
        let file = "/tmp/gryonixmail-uitest/day-\(isPad ? "ipad" : "iphone").txt"
        try? FileManager.default.removeItem(atPath: file)
        app.terminate()
        server.add(to: me, subject: "Dinner on Friday", from: ("Mia Sommer", "mia@friends.test"), text: "Hi!\nCould you tell me whether you are coming on Friday?\nMia", minutesAgo: 12)
        app.launchEnvironment["GM_UITEST_EVENT"] = "message:%3Cnone@demo.test%3E"
        app.launchEnvironment["GM_UITEST_DAY"] = file
        app.launch()
        until("the notice is planned", 40) { FileManager.default.fileExists(atPath: file) }
        let said = try String(contentsOfFile: file, encoding: .utf8)
        XCTAssertTrue(said.contains("8:0 ") || said.contains("not allowed"), said)
        XCTAssertTrue(said.contains("alarm ok"), said)
        XCTAssertTrue(said.contains("Dentist") && said.contains("Reminders: Water the plants, Call the bank") && said.contains("Waiting for Your Answer: 2"), said)
        see(text("Exam results"), "the inbox", 20)
        tab("My Day")
        see(text("Dentist"), "the event", 15)
        see(text("Water the plants"), "the reminder")
        picture("day")
        let box = app.buttons.matching(NSPredicate(format: "label == 'Not Completed'"))
        let before = box.count
        box.firstMatch.tap()
        until("the reminder is ticked and leaves", 10) { box.count == before - 1 }
        for _ in 0..<4 where !text("Dinner on Friday").isHittable { app.swipeUp() }
        see(text("Dinner on Friday"), "the letter that waits", 25)
        picture("day-letters")
        text("Dinner on Friday").tap()
        see(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'whether you are coming'")).firstMatch, "the letter", 15)
        app.open(URL(string: "gryonixmail://day")!)
        see(text("Dentist"), "the page from the widget", 15)
        picture("day-link")
    }

    /// 2026-12-25: the island of an event has to be there until the event is over.
    func testTheIslandOfAnEventStays() throws {
        let file = "/tmp/gryonixmail-uitest/islands-\(isPad ? "ipad" : "iphone").txt"
        try? FileManager.default.removeItem(atPath: file)
        app.terminate()
        app.launchEnvironment["GM_UITEST_ISLANDS"] = file
        app.launch()
        until("the checks have run", 100) { FileManager.default.fileExists(atPath: file) }
        let said = try String(contentsOfFile: file, encoding: .utf8)
        XCTAssertFalse(said.contains("WRONG"), said)
        XCTAssertEqual(said.components(separatedBy: "ok: ").count - 1, 7, said)
    }

    /// 2026-12-25: parcels from the letters in one list, one line each; what has come leaves, and forgers get in nowhere.
    func testParcelsStandInOneList() {
        app.terminate()
        let dhl = "00340434161094021501"
        server.add(to: me, subject: "Ihr Paket ist unterwegs", from: ("Lampenladen", "service@lampen.test"), text: "Ihre Sendung wurde an DHL übergeben.\nSendungsnummer: \(dhl)\nVoraussichtliche Lieferung: \(germanDay(0))", minutesAgo: 900)
        server.add(to: me, subject: "Ihre DHL Sendung kommt heute", from: ("DHL Paket", "noreply@dhl.test"), text: "Ihre Sendung von Lampenladen wird heute zwischen 13:45 – 17:45 Uhr zugestellt.\nSendungsnummer \(dhl)", minutesAgo: 60)
        server.add(to: school, subject: "Your order has shipped", from: ("Blue Kettle", "hello@kettle.test"), text: "", minutesAgo: 70,
                   html: "<p>Your parcel is on its way.</p><p>Item: Copper Kettle</p><p>Tracking number: 1Z999AA10123456784</p><p>Estimated delivery: \(germanDay(4))</p><p><a href=\"https://kettle.test/t\">Track your parcel</a></p>")
        server.add(to: school, subject: "Your parcel is ready to collect", from: ("DPD", "no-reply@dpd.test"), text: "Your parcel is ready for collection at Corner Store.\nParcel number: 15501234567890", minutesAgo: 80)
        server.add(to: school, subject: "Delivered: “Garden Hose”", from: ("Big Shop", "post@shop.test"), text: "Your parcel was delivered.\nOrder number: 7712004512", minutesAgo: 20)
        server.add(to: school, subject: "Dispatched: “Garden Hose”", from: ("Big Shop", "post@shop.test"), text: "Your parcel is on its way.\nOrder number: 7712004512", minutesAgo: 2000)
        server.add(to: school, subject: "Your parcel is waiting", from: ("Post Service", "x@y.test"), text: "Your parcel could not be delivered. Pay the customs fee of 1.99 to release it.\nTracking number: 4471234567", minutesAgo: 10)
        app.launch()
        see(text("Exam results"), "the inbox", 20)
        tab("Mailboxes")
        see(mailbox("Parcels"), "the mailbox")
        mailbox("Parcels").tap()
        see(text("Copper Kettle"), "the kettle", 25)
        see(text("Parcel from Lampenladen"), "the parcel by its shop, not its carrier", 15)
        see(text("Arriving Today, 13:45"), "its hours")
        see(text("Ready to Collect"), "the one in the shop")
        XCTAssertFalse(text("Garden Hose").exists, "it has come")
        XCTAssertFalse(text("Post Service").exists, "a forger")
        XCTAssertGreaterThanOrEqual(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Track'")).count, 3)
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("parcels")
        text("Copper Kettle").swipeLeft()
        see(button("Received"), "the way out of the list")
        button("Received").tap()
        until("it is gone") { !text("Copper Kettle").exists }
        text("Parcel from Lampenladen").tap()
        see(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'wird heute zwischen'")).firstMatch, "the newest letter about it", 15)
        app.open(URL(string: "gryonixmail://day")!)
        see(text("Parcel from Lampenladen"), "it stands in My Day too", 20)
        picture("parcels-day")
    }

    /// 2026-12-25: S/MIME. Signed letters are checked, encrypted ones open with the person's certificate, answers go encrypted.
    func testSignedAndEncryptedLetters() throws {
        app.terminate()
        server.add(to: me, subject: "Budget", from: ("Ben Muster", "ben@demo.test"), text: "", minutesAgo: 0.6, raw: SmimeLetters.letter(SmimeLetters.signed, subject: "Budget", to: me))
        server.add(to: me, subject: "Other budget", from: ("Ben Muster", "ben@demo.test"), text: "", minutesAgo: 0.5, raw: SmimeLetters.letter(SmimeLetters.broken, subject: "Other budget", to: me))
        server.add(to: me, subject: "Door", from: ("Ben Muster", "ben@demo.test"), text: "", minutesAgo: 0.4, raw: SmimeLetters.letter(SmimeLetters.encrypted, subject: "Door", to: me))
        server.add(to: me, subject: "Your certificate", from: ("Office", "office@demo.test"), text: "It is in the file.", minutesAgo: 0.3, files: [("anna.p12", "application/x-pkcs12", SmimeLetters.certificate)])
        app.launch()
        func open(_ subject: String) {
            let row = app.staticTexts.matching(NSPredicate(format: "label == %@", subject)).firstMatch
            see(row, subject, 20)
            row.tap()
        }
        func back() { if !isPad { app.navigationBars.buttons.firstMatch.tap() } }
        open("Other budget")
        see(text("changed after it was signed"), "a changed letter", 15)
        back()
        open("Budget")
        see(text("certificate not verified"), "nobody vouches for it", 15)
        see(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'The budget is approved'")).firstMatch, "its words")
        picture("smime-signed")
        text("certificate not verified").tap()
        see(button("Trust This Certificate"), "the certificate")
        picture("smime-certificate")
        button("Trust This Certificate").tap()
        see(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Signed'")).firstMatch, "trusted now", 15)
        back()
        open("Door")
        see(text("no certificate for it here"), "it stays shut", 15)
        XCTAssertFalse(text("4711").exists)
        picture("smime-shut")
        back()
        open("Your certificate")
        see(text("anna.p12"), "the file", 15)
        text("anna.p12").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let field = app.secureTextFields.firstMatch
        see(field, "its password", 15)
        field.tap()
        field.typeText("wrong")
        tapStill(app.alerts.buttons["Add"].firstMatch, "the button")
        see(text("does not match this file"), "a wrong password")
        app.alerts.buttons["Got It"].tap()
        until("the alert is away") { !app.alerts.firstMatch.exists }
        text("anna.p12").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        see(field, "asked again", 15)
        field.tap()
        field.typeText("test")
        tapStill(app.alerts.buttons["Add"].firstMatch, "the button")
        until("it is taken") { !field.exists }
        back()
        open("Door")
        see(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'The door code is 4711'")).firstMatch, "it opens", 15)
        see(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Encrypted'")).firstMatch, "and says so")
        picture("smime-open")
        // The answer goes encrypted and signed.
        button("Reply").tap()
        let lock = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Encryption'")).firstMatch
        see(lock, "the lock", 20)
        XCTAssertEqual(lock.value as? String, "1")
        app.typeText("Understood, thanks")
        picture("smime-answer")
        button("Send").tap()
        until("it is with the server", 25) { !self.server.sent.isEmpty }
        let raw = server.raw(of: server.sent[0])
        let words = String(decoding: raw, as: UTF8.self)
        XCTAssertTrue(words.contains("application/pkcs7-mime"))
        XCTAssertFalse(server.text(of: server.sent[0]).contains("Understood"))
        try raw.write(to: URL(fileURLWithPath: isPad ? "/tmp/gryonixmail-uitest/smime-sent-ipad.eml" : "/tmp/gryonixmail-uitest/smime-sent.eml"))
    }

    private func germanDay(_ n: Int) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "de_DE")
        f.dateFormat = "dd.MM.yyyy"
        return f.string(from: Calendar.current.date(byAdding: .day, value: n, to: .now)!)
    }

    /// 2026-12-25: a day named in any letter makes an event, and the sender's next letter has its event found by itself.
    func testADayInALetterMakesAnEvent() {
        app.terminate()
        func news(_ day: String, _ hour: String, _ topic: String, _ gate: String) -> String {
            "<html><body><p>Hello all,</p><p>the compost has <b>arrived</b>.</p><p>Next working day: \(day), \(hour)</p><p>Topic: \(topic)</p><p>Meeting point: \(gate)</p><p>Best wishes</p></body></html>"
        }
        server.add(to: me, subject: "News from the garden", from: ("Green Club", "club@garden.test"), text: "", minutesAgo: 3, html: news(germanDay(12), "10:00", "Cutting the hedge", "North Gate"))
        server.add(to: me, subject: "About the boat", from: ("Paul Winter", "paul@friends.test"), text: "Hi,\nthe boat is yours from \(germanDay(33)) if you like.\nPaul", minutesAgo: 4)
        app.launch()
        openLetter("News from the garden")
        let day = app.webViews.links.firstMatch
        see(day, "the day to be touched", 15)
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("date-letter")
        day.tap()
        see(app.navigationBars["New Event"], "the editor")
        until("the name from the letter") { app.textFields.allElementsBoundByIndex.contains { ($0.value as? String) == "Cutting the hedge" } }
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("date-editor")
        app.navigationBars["New Event"].buttons.allElementsBoundByIndex.last?.tap()
        until("the editor is gone") { !app.navigationBars["New Event"].exists }
        // How the sender writes is learnt as soon as the calendar has the event.
        RunLoop.current.run(until: .now.addingTimeInterval(7))
        app.terminate()
        server.add(to: me, subject: "More from the garden", from: ("Green Club", "club@garden.test"), text: "", minutesAgo: 1, unread: true, html: news(germanDay(40), "14:00", "Snow shovels", "South Gate"))
        app.launchEnvironment["GM_UITEST_KEEP"] = "1"
        app.launch()
        openLetter("More from the garden")
        see(app.staticTexts["Snow shovels"].firstMatch, "the event of the next letter", 15)
        see(button("Add to calendar"), "the way to the calendar")
        picture("date-learnt")
        if !isPad { app.navigationBars.buttons.firstMatch.tap() }
        openLetter("About the boat")
        let link = app.links.firstMatch
        see(link, "the day in a plain letter", 15)
        picture("date-plain")
        link.tap()
        see(app.navigationBars["New Event"], "the editor for the plain letter")
    }

    /// 2026-12-25: a letter nobody has opened says that it moves an event of the calendar, or calls it off, and its button does it.
    func testAMovedEventIsToldOf() throws {
        let file = "/tmp/gryonixmail-uitest/notices-\(isPad ? "ipad" : "iphone").txt"
        try? FileManager.default.removeItem(atPath: file)
        func said() -> String { (try? String(contentsOfFile: file, encoding: .utf8)) ?? "" }
        func ticket(_ start: String, _ name: String, _ day: String, _ hour: String, _ order: String) -> String {
            "\(start)\nVeranstaltung: \(name)\nTermin: \(day)\nBeginn: \(hour) Uhr\nOrt: Stadthalle\nBestellnummer: \(order)"
        }
        let cal = Calendar.current
        let show = cal.date(bySettingHour: 19, minute: 0, second: 0, of: cal.date(byAdding: .day, value: 20, to: .now)!)!
        app.terminate()
        server.add(to: school, subject: "Ihre Bestellung", from: ("Kartenhaus", "service@karten.test"), text: ticket("Vielen Dank für Ihre Bestellung!", "Der Nussknacker", germanDay(20), "19:30", "AB-471100"), minutesAgo: 30)
        server.add(to: school, subject: "Ihre Bestellung", from: ("Bühne", "service@buehne.test"), text: "", minutesAgo: 31,
                   html: "<p>Vielen Dank für Ihre Bestellung!</p><p>Veranstaltung: Lachabend</p><p>Termin: \(germanDay(25))</p><p>Beginn: 20:00 Uhr</p><p>Ort: Kleines Haus</p><p>Bestellnummer: CD-881200</p><p><a href=\"\(server.url)/ticket\">Apple Wallet</a></p>")
        // One was put in the calendar by hand, with the hour of the doors; the other one from its letter.
        app.launchEnvironment["GM_UITEST_HELD"] = "Nussknacker mit Oma|\(Int(show.timeIntervalSince1970))"
        app.launchEnvironment["GM_UITEST_NOTICES"] = file
        app.launch()
        see(text("Exam results"), "the inbox", 20)
        tab("Mailboxes")
        mailbox("Upcoming").tap()
        see(text("Lachabend"), "the evening", 25)
        see(button("Already in calendar"), "that the calendar has the ballet", 15)
        button("Add to calendar").tap()
        app.collectionViews.buttons.matching(NSPredicate(format: "label CONTAINS 'Home' OR label CONTAINS 'Calendar'")).firstMatch.tap()
        until("both are in the calendar", 15) { app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Already in calendar'")).count >= 2 && !button("Add to calendar").exists }
        if !isPad { until("the ticket at hand is planned, two hours before", 10) { said().contains("planned: Lachabend | Today, 20:00 | Kleines Haus | 18:0") } }
        app.terminate()
        server.add(to: school, subject: "Verschoben: Der Nussknacker", from: ("Kartenhaus", "service@karten.test"), text: ticket("Ihre Vorstellung wurde leider verschoben.", "Der Nussknacker", germanDay(27), "18:00", "AB-471100"), minutesAgo: 2, unread: true)
        server.add(to: school, subject: "Lachabend abgesagt", from: ("Bühne", "service@buehne.test"), text: "Guten Tag,\nleider wurde die Veranstaltung abgesagt.\nBestellnummer: CD-881200\nIhr Geld bekommen Sie zurück.", minutesAgo: 1, unread: true)
        app.launchEnvironment["GM_UITEST_HELD"] = nil
        app.launchEnvironment["GM_UITEST_KEEP"] = "1"
        app.launchEnvironment["GM_UITEST_KEEP_MAIL"] = "1"
        app.launch()
        until("both are told of and done", 45) { said().components(separatedBy: "done\n").count >= 3 }
        let all = said()
        XCTAssertTrue(all.contains("gm-moved: Nussknacker mit Oma"), all)
        XCTAssertTrue(all.contains("gm-called-off: Lachabend"), all)
        XCTAssertFalse(all.contains("failed"), all)
        // It opens where it was left.
        tab("Mailboxes")
        see(mailbox("Upcoming"), "the mailbox", 20)
        mailbox("Upcoming").tap()
        see(text("Nussknacker mit Oma"), "the ballet under the name the calendar has", 20)
        see(text("18:00–20:30"), "its new hour, as long as before")
        see(button("Already in calendar"), "moved in the calendar too", 15)
        XCTAssertFalse(text("Lachabend").exists, "called off")
        picture("moved-upcoming")
        text("Nussknacker mit Oma").tap()
        see(app.staticTexts["Already in calendar"].firstMatch, "the letter with its card", 15)
        picture("moved-letter")
    }

    /// The link starts the app: nothing is read yet when it comes.
    func testALinkOpensTheEventInAClosedApp() throws {
        let file = "/tmp/gryonixmail-uitest/link-\(isPad ? "ipad" : "iphone").txt"
        try? FileManager.default.removeItem(atPath: file)
        app.terminate()
        app.launchEnvironment["GM_UITEST_EVENT"] = "message:%3Cnone@demo.test%3E"
        app.launchEnvironment["GM_UITEST_LINK_TO"] = file
        app.launch()
        until("the event has a link", 30) { FileManager.default.fileExists(atPath: file) }
        let link = try XCTUnwrap(URL(string: String(contentsOfFile: file, encoding: .utf8)))
        app.terminate()
        app.launchEnvironment["GM_UITEST_EVENT"] = nil
        app.launchEnvironment["GM_UITEST_LINK_TO"] = nil
        app.launchEnvironment["GM_UITEST_KEEP"] = "1"
        app.launchEnvironment["GM_UITEST_KEEP_MAIL"] = "1"
        app.open(link)
        see(button("Edit"), "the page of the event", 25)
        see(text("Dentist"), "its name")
        picture("link-cold")
    }

    /// 2026-12-25: a German letter with tickets paid long ago offered an event "Payment due", did not see that the
    /// calendar had it, and its links to Apple Wallet and Google Wallet were only words on the page.
    func testTicketsInALetter() {
        let cal = Calendar.current
        let show = cal.date(bySettingHour: 19, minute: 30, second: 0, of: cal.date(byAdding: .day, value: 20, to: .now)!)!
        let f = DateFormatter()
        f.locale = Locale(identifier: "de_DE")
        f.dateFormat = "dd.MM.yyyy"
        func tickets(_ name: String, _ kind: String) -> String {
            """
            <html><body><p>Guten Tag Max Muster,</p><p>vielen Dank für Ihre Bestellung. Ihre Zahlung ist eingegangen, die Karten sind bezahlt.</p>
            <table><tr><td><b>\(name)</b></td></tr><tr><td>\(kind)</td></tr><tr><td>\(f.string(from: show)), 19:30 Uhr</td></tr><tr><td>Stadthalle Musterstadt</td></tr></table>
            <p>Ihre Tickets für das Smartphone:<br><a href="\(server.url)/ticket">Apple Wallet</a><br><a href="https://pay.google.com/gp/v/save/abc">Google Wallet</a></p>
            <p>Bitte bringen Sie Ihre Karten zur Veranstaltung mit. Wir wünschen Ihnen einen schönen Abend.</p></body></html>
            """
        }
        server.add(to: school, subject: "Ihre Bestellung 4711881", from: ("Kartenhaus", "service@karten.test"), text: "", minutesAgo: 3, html: tickets("Der Nussknacker", "Ballett in zwei Akten"))
        app.terminate()
        app.launchEnvironment["GM_UITEST_HELD"] = "Nussknacker mit Oma|\(Int(show.timeIntervalSince1970))"
        app.launchArguments += ["-debugTicketUnsigned", "YES"]
        app.launch()
        see(text("Kartenhaus"), "the letter with tickets", 20)
        text("Kartenhaus").tap()
        // In the calendar already, under another name.
        let held = button("Already in calendar")
        see(held, "that the calendar has it", 15)
        see(text("Nussknacker mit Oma"), "the name it has there")
        see(button("Add to Google Wallet"), "the way to Google Wallet")
        picture("tickets-held")
        // Shown in Wallet itself where there is one; these are not signed, which Wallet refuses, so the app shows them.
        let wallet = button("View in Wallet")
        print("UITEST wallet here:", wallet.exists)
        (wallet.exists ? wallet : button("Open Ticket")).tap()
        see(text("TEST-TICKET-0001"), "the ticket with its code", 15)
        see(text("Seat"), "what the ticket says")
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("ticket-open")
        XCTAssertEqual(codeOnScreen(), "TEST-TICKET-0001", "a reader at the door takes the code")
        app.swipeLeft()
        see(text("TEST-TICKET-0002"), "the second ticket")
        until("its code is read") { codeOnScreen() == "TEST-TICKET-0002" }
        button("Close").tap()
        see(button("Open Ticket"), "the card of the tickets themselves, which Wallet does not take")
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("tickets-wallet")
        held.tap()
        see(app.staticTexts["Event Details"].firstMatch.exists ? app.staticTexts["Event Details"].firstMatch : text("Nussknacker mit Oma"), "the event itself")
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("tickets-event")
    }

    /// 2026-12-25: tickets of every kind, not of one shop: a journey there and back, a hotel, and a letter whose tickets
    /// are only in its PDF. (How many ways of writing them are read is checked in `LetterSamples`.)
    func testBookingsOfEveryKind() {
        let cal = Calendar.current, f = DateFormatter()
        f.locale = Locale(identifier: "de_DE")
        f.dateFormat = "dd.MM.yyyy"
        func day(_ n: Int) -> String { f.string(from: cal.date(byAdding: .day, value: n, to: .now)!) }
        let paper = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 595, height: 842)).pdfData { page in
            page.beginPage()
            for (i, line) in ["Eintrittskarte", "Lachabend", day(23) + ", 19:30 Uhr", "Kleines Haus", "Reihe 4, Platz 12"].enumerated() {
                line.draw(at: CGPoint(x: 60, y: 60 + 40 * i), withAttributes: [.font: UIFont.systemFont(ofSize: 20)])
            }
        }
        server.add(to: school, subject: "Buchungsbestätigung", from: ("Nordbahn", "service@bahn.test"), text: "", minutesAgo: 2, html: """
            <table><tr><td>Ihre Fahrkarten</td></tr><tr><td>Hinfahrt:</td><td>\(day(20))</td></tr><tr><td>Köln Hbf → Hamburg Hbf</td></tr><tr><td>Abfahrt: 08:10</td><td>Ankunft: 12:14</td></tr>
            <tr><td>Rückfahrt:</td><td>\(day(22))</td></tr><tr><td>Hamburg Hbf → Köln Hbf</td></tr><tr><td>Abfahrt: 17:46</td><td>Ankunft: 21:50</td></tr></table>
            """)
        server.add(to: school, subject: "Ihre Buchung im Hotel Alpenblick", from: ("Alpenblick", "hotel@alpen.test"), text: "Anreise\n\(day(20)) ab 15:00 Uhr\nAbreise\n\(day(22)) bis 10:00 Uhr\nZimmer: Doppelzimmer", minutesAgo: 3)
        server.add(to: school, subject: "Ihre Tickets", from: ("Kleinkunst", "karten@haus.test"), text: "Guten Tag,\nim Anhang finden Sie Ihre Tickets.\nViel Spaß!", minutesAgo: 4,
                   files: [(name: "Tickets.pdf", type: "application/pdf", data: paper)])
        app.terminate()
        app.launch()
        func open(_ sender: String, _ titles: [String], _ name: String) {
            see(text(sender), "the letter of \(sender)", 20)
            text(sender).tap()
            for t in titles { see(app.staticTexts[t].firstMatch, t, 15) }
            RunLoop.current.run(until: .now.addingTimeInterval(1))
            picture(name)
            if sender == "Nordbahn" {
                // The way there goes into the calendar; the way back is still offered.
                button("Add to calendar").tap()
                app.buttons.matching(NSPredicate(format: "label == 'Calendar'")).allElementsBoundByIndex.last { $0.isHittable }?.tap()
                see(button("Already in calendar"), "that the calendar has the way there", 15)
                RunLoop.current.run(until: .now.addingTimeInterval(2))
                XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Already in calendar'")).count, 1, "only the way there")
                see(button("Add to calendar"), "the way back can be added too")
                picture("kinds-train-added")
            }
            if !isPad { app.navigationBars.buttons.firstMatch.tap() }
        }
        open("Nordbahn", ["Köln Hbf → Hamburg Hbf", "Hamburg Hbf → Köln Hbf"], "kinds-train")
        open("Alpenblick", ["Hotel Alpenblick"], "kinds-hotel")
        open("Kleinkunst", ["Lachabend"], "kinds-pdf")
    }

    /// The other letter of that evening: its show is not in the calendar and is offered under the name the letter gives it.
    func testAShowIsNamedByItsLetter() {
        let cal = Calendar.current
        let show = cal.date(bySettingHour: 19, minute: 30, second: 0, of: cal.date(byAdding: .day, value: 20, to: .now)!)!
        let f = DateFormatter()
        f.locale = Locale(identifier: "de_DE")
        f.dateFormat = "dd.MM.yyyy"
        server.add(to: school, subject: "Ihre Bestellung 4711990", from: ("Theaterkasse", "service@kasse.test"),
                   text: "Guten Tag Max Muster,\n\nvielen Dank für Ihre Bestellung. Ihre Zahlung ist eingegangen, die Karten sind bezahlt.\n\nDie Zauberflöte\nOper in zwei Aufzügen\n\(f.string(from: show)), 19:30 Uhr\nStadthalle Musterstadt\n\nWir wünschen Ihnen einen schönen Abend.", minutesAgo: 2)
        app.terminate()
        app.launch()
        see(text("Theaterkasse"), "the letter with tickets", 20)
        text("Theaterkasse").tap()
        let add = button("Add to calendar")
        see(add, "the way to the calendar", 15)
        // The model has its say too: the name must still be the one of the letter.
        RunLoop.current.run(until: .now.addingTimeInterval(8))
        see(app.staticTexts["Die Zauberflöte"].firstMatch, "the name of the show")
        XCTAssertFalse(app.staticTexts["Payment due"].exists)
        picture("tickets-new")
        let language = button("Title Language")
        if language.exists {
            let named = app.staticTexts.matching(NSPredicate(format: "label == %@", "Die Zauberflöte")), before = named.count
            language.tap()
            see(button("English"), "the other language")
            picture("tickets-language")
            app.buttons.matching(NSPredicate(format: "label == 'English'")).firstMatch.tap()
            until("the title is in English", 20) { named.count < before }
            picture("tickets-english")
        }
        add.tap()
        let calendar = app.buttons.matching(NSPredicate(format: "label == 'Calendar'")).allElementsBoundByIndex.last { $0.isHittable }
        XCTAssertNotNil(calendar)
        calendar?.tap()
        see(button("Already in calendar"), "that the calendar has it now", 15)
        picture("tickets-added")
    }

    /// 2026-12-25: a Mac's camera did not read the code on the phone. The device that receives shows the code now,
    /// and a phone that sends opens the camera; either can be turned round.
    func testTheReceiverShowsTheCode() throws {
        try onlyOnThePhone()
        app.terminate()
        // Without the question for the passcode, which the system draws.
        app.launchArguments += ["-debugTransferNoAsk"]
        app.launch()
        see(text("Timetable"), "the inbox", 20)
        tab("Settings")
        button("Transfer to Another Device").tap()
        let receive = button("Receive by QR code")
        for _ in 0..<4 where !receive.isHittable { app.swipeUp() }
        receive.tap()
        see(text("Scan this code"), "the code of the receiver", 15)
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("transfer-receive")
        XCTAssertEqual(codeOnScreen()?.hasPrefix("GMT2;"), true, "a camera reads the code")
        button("Cancel").tap()
        let send = button("Send by QR code")
        see(send, "the way to send")
        send.tap()
        // The simulator may ask about the camera, and has none.
        let ask = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if ask.waitForExistence(timeout: 5) { ask.tap() }
        see(text("Point the camera"), "the camera of the sender", 15)
        picture("transfer-send")
        button("Show Code").tap()
        see(text("Scan this code"), "the code of the sender", 15)
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        XCTAssertEqual(codeOnScreen()?.hasPrefix("GMT1;"), true, "a camera reads the other code")
    }

    private func codeOnScreen() -> String? {
        // Vision reads nothing in the simulator.
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        guard let shot = XCUIScreen.main.screenshot().image.cgImage else { return nil }
        return detector?.features(in: CIImage(cgImage: shot)).compactMap { ($0 as? CIQRCodeFeature)?.messageString }.first
    }

    /// 2026-12-25: a holiday followed in the app had no star. Apple's Calendar has a sign before every all-day event.
    func testAllDayEventsHaveTheirSigns() {
        app.terminate()
        app.launchEnvironment["GM_UITEST_FEEDS"] = server.url
        app.launchArguments += ["-gmFakeBirthdays", "-calendarPlace", "{ level = day; }"]
        app.launch()
        see(text("Timetable"), "the inbox", 20)
        tab("Calendar")
        let event = { (name: String) in self.app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch }
        see(event("Christmas Day"), "the holiday", 20)
        see(event("Match day"), "the event of another calendar")
        see(event("Day off"), "an own event")
        RunLoop.current.run(until: .now.addingTimeInterval(1.5))
        picture("signs-day")
        app.terminate()
        app.launchEnvironment["GM_UITEST_FEEDS"] = nil
        app.launchEnvironment["GM_UITEST_KEEP"] = "1"
        app.launchEnvironment["GM_UITEST_KEEP_MAIL"] = "1"
        app.launchArguments += ["-calendarPlace", "{ level = month; }", "-calendarMode", "details"]
        app.launch()
        RunLoop.current.run(until: .now.addingTimeInterval(6))
        picture("signs-month")
    }

    /// 2026-12-24: a calendar widget opened the mail, and the calendar always began at the month of today.
    func testACalendarWidgetOpensTheCalendarWhereItWasLeft() throws {
        try onlyOnThePhone()
        see(text("Timetable"), "the inbox", 20)
        tab("Calendar")
        let today = app.buttons["Today"].firstMatch
        see(today, "the calendar")
        picture("calendar-start")
        for _ in 0..<3 { app.swipeUp(velocity: .fast) }
        RunLoop.current.run(until: .now.addingTimeInterval(2.5))
        let month = months()
        XCTAssertFalse(month.isEmpty, "a month is named on the screen")
        XCTAssertFalse(month.contains(Date.now.formatted(.dateTime.month(.wide).year().locale(Locale(identifier: "en_GB")))), "another month than this one: \(month)")
        picture("calendar-left")
        XCUIDevice.shared.press(.home)
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        again()
        see(app.tabBars.firstMatch, "the app", 20)
        tab("Mail")
        see(text("Timetable"), "the inbox", 20)
        app.open(URL(string: "gryonixmail://calendar")!)
        see(today, "the calendar, asked for by the widget", 15)
        RunLoop.current.run(until: .now.addingTimeInterval(2))
        picture("calendar-back")
        XCTAssertEqual(months(), month, "the calendar stands where it was left")
    }

    /// The month and year in the title.
    private func months() -> [String] {
        app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "[A-Z][a-z]+ 20[0-9][0-9]")).allElementsBoundByIndex.map(\.label)
    }

    /// 2026-12-24: the search knew only the letters on the device, and of most only the first words.
    func testASearchFindsLettersOnlyTheServerHas() throws {
        try onlyOnThePhone()
        server.add(to: school, box: "archive", subject: "Museum", from: ("Lena Koch", "lena@parents.test"),
                   text: "The platypus is on the second floor.", minutesAgo: 900_000, isOld: true)
        see(text("Timetable"), "the inbox", 20)
        XCTAssertFalse(text("Museum").exists)
        tab("Search")
        let field = app.searchFields.firstMatch
        see(field, "the search field")
        if !app.keyboards.firstMatch.exists { field.tap() }
        field.typeText("platypus")
        see(text("Museum"), "the letter from the server", 20)
        XCTAssertTrue(server.searches.contains("platypus"))
        until("the servers have all answered") { !app.descendants(matching: .any)["server-search"].exists }
        picture("search-server")
        text("Museum").tap()
        see(app.webViews.staticTexts.containing(NSPredicate(format: "label CONTAINS 'platypus'")).firstMatch, "its text", 15)
    }

    /// Put off, a letter leaves the inbox and has a list of its own; at its time it is back, on top and unread.
    func testALetterPutOffLeavesAndComesBackOnTop() throws {
        try onlyOnThePhone()
        see(text("Game night"), "the letter", 20)
        text("Game night").press(forDuration: 1.2)
        see(button("Snooze"), "the menu of the letter")
        picture("snooze-menu")
        button("Snooze").tap()
        see(button("In an hour"), "when to bring it back")
        button("In an hour").tap()
        until("it left the inbox") { !text("Game night").exists }
        tab("Mailboxes")
        see(button("Snoozed"), "the list of letters put off")
        button("Snoozed").tap()
        see(text("Game night"), "the letter among those put off")
        picture("snoozed")
        until("its time has come", 40) { !text("Game night").exists }
        see(text("Empty"), "nothing is put off any more")
        app.navigationBars.buttons.firstMatch.tap()
        see(button("All Inboxes"), "the way back to the inbox")
        if isPad { tab("Mail") } else { button("All Inboxes").tap() }
        see(text("Game night"), "the letter is back")
        picture("snooze-back")
        XCTAssertLessThan(text("Game night").frame.minY, text("Winter sale").frame.minY, "on top of the newer ones")
        until("it is unread again") { server.letters(of: me, in: "inbox").first { $0.subject == "Game night" }?.keywords.contains("$seen") == false }
    }

    /// A new letter to Tom, waited for an answer three days (seconds here).
    private func sendAndWait(_ subject: String) {
        see(text("Timetable"), "the inbox", 20)
        button("New Message").tap()
        see(app.keyboards.firstMatch, "the keyboard")
        app.typeText("tom@friends.test\n")
        text("Subject:").coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 160, dy: 0)).tap()
        app.typeText(subject)
        // The bar follows the keyboard, which has just changed for the subject.
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        app.buttons["Wait for a Reply"].firstMatch.tap()
        see(button("3 days"), "the days to choose from")
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("wait-menu")
        button("3 days").tap()
        see(button("if nobody replies"), "what was chosen, in the head of the letter")
        picture("wait-chosen")
        send()
        until("the letter is with the server") { server.sent.count == 1 }
    }

    func testALetterNobodyAnsweredComesBack() throws {
        try onlyOnThePhone()
        sendAndWait("Tent for Friday")
        see(text("Unanswered"), "it is back in the inbox, and says why", 40)
        XCTAssertTrue(text("Tent for Friday").exists)
        XCTAssertTrue(text("tom@friends.test").exists || text("Tom Berger").exists, "for whom it was")
        XCTAssertLessThan(text("Tent for Friday").frame.minY, text("Winter sale").frame.minY, "on top")
        XCTAssertEqual(server.letters(of: school, in: "inbox").filter { $0.subject == "Tent for Friday" }.count, 0, "nothing was moved on the server")
        picture("wait-back")
        // The answer comes after all.
        server.add(to: school, subject: "Re: Tent for Friday", from: ("Tom Berger", "tom@friends.test"), text: "I have one.", minutesAgo: 0, unread: true, inReplyTo: server.sent[0].letter)
        again()
        see(text("Timetable"), "the inbox", 20)
        until("nothing is waited for any more", 30) { !text("Unanswered").exists && text("Tent for Friday").exists }
        picture("wait-answered")
    }

    func testAnAnswerInTimeEndsTheWaiting() throws {
        try onlyOnThePhone()
        sendAndWait("Tent for Sunday")
        server.add(to: school, box: "archive", subject: "Re: Tent for Sunday", from: ("Tom Berger", "tom@friends.test"), text: "I have one.", minutesAgo: 0, inReplyTo: server.sent[0].letter)
        RunLoop.current.run(until: .now.addingTimeInterval(20))
        XCTAssertFalse(text("Unanswered").exists, "an answer the server's rules put elsewhere counts too")
    }

    func testALetterBecomesAReminderThatLeadsBack() {
        see(text("Game night"), "the letter", 20)
        text("Game night").press(forDuration: 1.2)
        see(button("Create Reminder"), "the menu of the letter")
        button("Create Reminder").tap()
        see(button("Open message"), "the way back, in the new reminder", 15)
        picture("letter-reminder")
        app.navigationBars["Details"].buttons.element(boundBy: 1).tap()
        until("it is saved") { !app.navigationBars["Details"].exists }
        // On the iPad the app starts anew in that section.
        app.launchEnvironment["GM_UITEST_KEEP"] = "1"
        app.launchEnvironment["GM_UITEST_KEEP_MAIL"] = "1"
        tab("Reminders")
        see(button("Scheduled"), "the lists")
        button("Scheduled").tap()
        see(text("Game night"), "the reminder", 15)
        picture("letter-reminder-list")
        let link = button("Open message")
        see(link, "the way back, in the list", 15)
        link.tap()
        see(app.webViews.staticTexts.containing(NSPredicate(format: "label CONTAINS 'on Friday at seven'")).firstMatch, "the letter", 15)
    }

    func testFreeTimeGoesIntoALetter() {
        openLetter("Game night")
        reply()
        see(app.keyboards.firstMatch, "the keyboard")
        app.typeText("When?")
        app.buttons["Free Time"].firstMatch.tap()
        see(app.navigationBars["Free Time"], "the free hours")
        until("there are some") { app.navigationBars["Free Time"].buttons["Add"].isEnabled }
        picture("free-time")
        app.navigationBars["Free Time"].buttons["Add"].tap()
        until("they are in the letter") { app.textViews.containing(NSPredicate(format: "value CONTAINS 'These times suit me'")).firstMatch.exists }
        picture("free-time-letter")
        send()
        until("it is with the server") { server.sent.count == 1 }
        XCTAssertTrue(server.text(of: server.sent[0]).contains("These times suit me"))
    }

    func testAFocusLeavesOnlySomeMailboxes() {
        see(text("Timetable"), "the inbox", 20)
        app.terminate()
        app.launchEnvironment["GM_UITEST_FOCUS"] = "uitest-1"
        app.launch()
        see(text("Filtered by Focus"), "that something is out of sight", 20)
        see(text("Timetable"), "the letter of the mailbox chosen for the Focus")
        until("the other mailbox is out of sight") { !text("Game night").exists }
        picture("focus")
        button("Filtered by Focus").tap()
        see(text("Game night"), "everything")
        see(text("Showing everything"), "the way back")
        picture("focus-all")
    }

    func testSomethingNewInOneTap() {
        see(text("Timetable"), "the inbox", 20)
        app.launchEnvironment["GM_UITEST_NEW"] = "event"
        app.terminate(); app.launch()
        see(app.textFields["Name"].firstMatch, "a new event", 20)
        picture("new-event")
        app.launchEnvironment["GM_UITEST_NEW"] = "reminder"
        app.terminate(); app.launch()
        see(app.navigationBars.firstMatch, "a new reminder", 20)
        until("its page") { app.navigationBars["Details"].exists }
        picture("new-reminder")
        app.launchEnvironment["GM_UITEST_NEW"] = "letter"
        app.terminate(); app.launch()
        see(app.navigationBars.buttons["Send"], "a new letter", 20)
        picture("new-letter")
    }

    func testAForgedSenderIsNamed() {
        server.add(to: me, subject: "Your account is limited", from: ("PayPal", "help@secure-pay.test"), text: "Please sign in now.", minutesAgo: 1)
        see(text("Timetable"), "the inbox", 20)
        again()
        openLetter("Your account is limited")
        see(text("The sender may be forged"), "the warning", 15)
        XCTAssertTrue(text("help@secure-pay.test").exists)
        picture("forgery")
        button("Trust sender").tap()
        until("the warning is gone") { !text("The sender may be forged").exists }
        // The iPad shows the list beside the letter.
        if app.tabBars.firstMatch.exists || !text("Exam results").exists { app.navigationBars.buttons.firstMatch.tap() }
        openLetter("Exam results")
        see(app.webViews.staticTexts.containing(NSPredicate(format: "label CONTAINS 'results are out'")).firstMatch, "an honest letter", 15)
        XCTAssertFalse(text("The sender may be forged").exists)
    }

    /// The day is changed on the way: the summary tells how it stands at the end.
    func testAConversationIsSummedUp() {
        let a = server.add(to: me, subject: "Dinner at our place", from: ("Tom Berger", "tom@friends.test"),
                           text: "Hi Anna, would you like to come to dinner on Friday at seven? We are making pizza.", minutesAgo: 500)
        let b = server.add(to: me, box: "sent", subject: "Re: Dinner at our place", from: ("Anna", me),
                           text: "Hi Tom, I would love to, but Friday does not work for me. Is Saturday possible?", minutesAgo: 400, inReplyTo: a)
        let c = server.add(to: me, subject: "Re: Dinner at our place", from: ("Tom Berger", "tom@friends.test"),
                           text: "Saturday is fine, then at half past six. Can you bring a salad? And does Max eat meat?", minutesAgo: 300, inReplyTo: b)
        server.add(to: me, box: "sent", subject: "Re: Dinner at our place", from: ("Anna", me),
                   text: "Great, Saturday at half past six. I will bring the salad.", minutesAgo: 200, inReplyTo: c)
        see(text("Timetable"), "the inbox", 20)
        app.launchArguments += (ProcessInfo.processInfo.environment["GM_LANGUAGE"] ?? "").isEmpty ? [] : ["-AppleLanguages", "(\(ProcessInfo.processInfo.environment["GM_LANGUAGE"]!))"]
        again()
        openLetter("Dinner at our place")
        let sum = app.buttons.matching(NSPredicate(format: "label IN {'Summarise conversation', 'Кратко о переписке'}")).firstMatch
        guard sum.waitForExistence(timeout: 10) else { return }   // no model on this computer
        sum.tap()
        let summary = app.descendants(matching: .any)["summary"].firstMatch
        see(summary, "the summary", 60)
        RunLoop.current.run(until: .now.addingTimeInterval(3))
        print("SUMMARY", summary.label)
        picture("conversation-summary")
        XCTAssertTrue(summary.label.range(of: "Saturday|суббот", options: .regularExpression) != nil, summary.label)
    }

    /// 2026-12-24: a reminder ticked in the calendar was gone from it.
    func testADoneReminderStaysInTheCalendar() {
        see(text("Timetable"), "the inbox", 20)
        app.terminate()
        app.launchEnvironment["GM_UITEST_EVENT"] = "https://example.test"
        app.launchArguments += ["-calendarPlace", "{ level = day; }"]
        app.launch()
        see(text("Timetable"), "the inbox", 20)
        tab("Calendar")
        for title in ["Water the plants", "Call the bank"] {
            let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", title))
            see(row.firstMatch, title, 15)
            // Early in the day it stands under the buttons at the bottom.
            for _ in 0..<3 where row.firstMatch.frame.maxY > app.frame.height * 0.8 {
                let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)), to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
                from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.2)
                RunLoop.current.run(until: .now.addingTimeInterval(1))
            }
            picture("reminder-before-\(title.prefix(4))")
            row.firstMatch.press(forDuration: 1.0)
            let done = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Completed'")).firstMatch
            see(done, "the menu of the reminder")
            done.tap()
            RunLoop.current.run(until: .now.addingTimeInterval(3))
            XCTAssertTrue(row.firstMatch.exists, "\(title) is still there")
        }
        picture("reminders-done")
    }

    /// the settings are pulled and their search opens; no marks beside the mailboxes.
    func testThePulledSettingsOpenTheirSearch() {
        tab("Mailboxes"); picture("mailboxes-plain")
        XCTAssertFalse(app.descendants(matching: .any)["mailbox.health"].exists, "no mark in the mailboxes")
        tab("Settings"); picture("settings-rest")
        func pull(_ from: CGFloat, _ to: CGFloat) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to)), withVelocity: .default, thenHoldForDuration: 0.2)
            RunLoop.current.run(until: .now.addingTimeInterval(1.5))
        }
        pull(0.45, 0.4)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "scrolling a little opens nothing")
        app.swipeDown(); app.swipeDown()
        if app.keyboards.firstMatch.exists { app.buttons["Close"].firstMatch.tap() }
        pull(0.3, 0.75); picture("settings-pulled-down")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "pulled down at the top")
        app.typeText("sign"); RunLoop.current.run(until: .now.addingTimeInterval(1)); picture("settings-found")
        app.terminate(); app.launch(); tab("Settings")
        for _ in 0..<4 where !app.keyboards.firstMatch.exists { pull(0.7, 0.2) }
        picture("settings-pulled-up")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "pulled up at the end")
    }

    /// import and export as one way in steps.
    func testTheWayInIsOneWay() {
        app.terminate(); app.launchArguments += ["-gmFakeFiles", "YES"]; app.launch()
        tab("Settings")
        let row = app.descendants(matching: .any)["Import and Export"].firstMatch
        for _ in 0..<6 where !row.isHittable { app.swipeUp() }
        row.tap(); RunLoop.current.run(until: .now.addingTimeInterval(1)); picture("way-page")
        app.buttons["exchange.calendars"].firstMatch.tap(); RunLoop.current.run(until: .now.addingTimeInterval(1.5)); picture("way-from")
        XCTAssertTrue(app.buttons["import.file"].firstMatch.exists)
        func wait(_ t: Double = 1) { RunLoop.current.run(until: .now.addingTimeInterval(t)) }
        app.buttons["import.file"].firstMatch.tap(); wait(1.5); picture("way-pick")
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'place.Home'")).firstMatch.tap(); wait(); picture("way-places")
        let field = app.textFields["place.name"].firstMatch
        field.tap(); field.typeText(" and garden"); picture("way-name")
        app.buttons["place.create"].firstMatch.tap(); wait(); picture("way-picked")
        app.buttons["import.start"].firstMatch.tap()
        XCTAssertTrue(app.buttons["import.done"].firstMatch.waitForExistence(timeout: 20)); wait(); picture("way-done")
        XCTAssertTrue(app.staticTexts["Lost one"].firstMatch.exists && app.buttons["import.again"].firstMatch.exists, "what did not arrive is named")
        app.buttons["import.done"].firstMatch.tap(); wait()
        XCTAssertTrue(app.buttons["exchange.calendars"].firstMatch.isHittable, "back where it began")
    }

    /// a reminder is held and carried to another hour like an event.
    func testAReminderIsCarriedToAnotherHour() {
        app.terminate()
        app.launchEnvironment["GM_UITEST_EVENT"] = "https://example.test"
        app.launchArguments += ["-calendarPlace", "{ level = day; }"]
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 20))
        tab("Calendar")
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Call the bank'")).firstMatch
        see(row, "the reminder", 15)
        for _ in 0..<4 where row.frame.maxY > app.frame.height * 0.6 {
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)), to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.2)
            RunLoop.current.run(until: .now.addingTimeInterval(1))
        }
        let before = row.frame.minY, at = row.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5))
        at.press(forDuration: 0.8, thenDragTo: at.withOffset(CGVector(dx: 0, dy: 90)), withVelocity: .slow, thenHoldForDuration: 0.3)
        RunLoop.current.run(until: .now.addingTimeInterval(3))
        picture("reminder-carried")
        XCTAssertGreaterThan(row.frame.minY, before + 50, "it lies lower")
    }

    /// 2026-12-24: "Done" was pressed while the server could not be reached, was forgotten, and the reminder rang
    /// again. It stays done, also when the app is closed right after, and is told again until it is taken.
    func testDoneIsNotForgottenWithoutANetwork() {
        see(text("Timetable"), "the inbox", 20)
        app.terminate()
        app.launchEnvironment["GM_UITEST_EVENT"] = "https://example.test"
        app.launchEnvironment["GM_UITEST_TICKS_LOST"] = "1000"
        app.launchArguments += ["-calendarPlace", "{ level = day; }"]
        app.launch()
        see(text("Timetable"), "the inbox", 20)
        tab("Calendar")
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Call the bank'")).firstMatch
        let item = { (name: String) in self.app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", name)).firstMatch }
        see(row, "the reminder", 15)
        // It may stand under the bar at the bottom.
        let hold = {
            if row.frame.maxY > self.app.frame.maxY - 130 { self.app.swipeUp(velocity: .slow); RunLoop.current.run(until: .now.addingTimeInterval(1.5)) }
            row.press(forDuration: 1.0)
        }
        hold()
        see(item("Completed"), "the menu of the reminder")
        item("Completed").tap()
        RunLoop.current.run(until: .now.addingTimeInterval(4))
        picture("tick-lost")
        app.terminate()
        // Still no network, then a network: done both times.
        app.launchEnvironment["GM_UITEST_EVENT"] = nil
        app.launchEnvironment["GM_UITEST_KEEP"] = "1"
        app.launchEnvironment["GM_UITEST_KEEP_MAIL"] = "1"
        for lost in ["1000", "0"] {
            app.launchEnvironment["GM_UITEST_TICKS_LOST"] = lost
            app.launch()
            // It opens where it was left: in the calendar.
            see(row, "the reminder after a new start", 20)
            RunLoop.current.run(until: .now.addingTimeInterval(4))
            hold()
            RunLoop.current.run(until: .now.addingTimeInterval(1))
            picture("tick-kept-\(lost)")
            see(item("Not Completed"), "it is still done (lost \(lost))")
            app.terminate()
        }
    }

    /// Every other button, too: put off on the island or the notice, skipped, with no server to take it
    /// (`AnswerCheck`). Nothing rings but what was asked for.
    /// The notice of a letter goes once it is read; a reminder about the same letter stays.
    func testNoticesOfReadLettersGo() throws {
        let file = "/tmp/gryonixmail-uitest/read\(isPad ? "-ipad" : "").txt"
        try? FileManager.default.removeItem(atPath: file)
        see(text("Timetable"), "the inbox", 20)
        app.terminate()
        app.launchEnvironment["GM_UITEST_READ"] = file
        app.launch()
        until("the check has ended", 40) { FileManager.default.fileExists(atPath: file) }
        let said = try String(contentsOfFile: file, encoding: .utf8)
        try XCTSkipIf(said == "notices are not allowed here", "the rules hold; this device shows no notices of the app")
        XCTAssertTrue(said.hasPrefix("OK"), said)
    }

    func testAnAnswerIsNotRungAgain() {
        see(text("Timetable"), "the inbox", 20)
        app.terminate()
        app.launchEnvironment["GM_UITEST_ANSWERS"] = "1"
        app.launch()
        until("the check has ended", 90) { text("ANSWERS OK").exists || text("WRONG").exists }
        picture("answers")
        XCTAssertTrue(text("ANSWERS OK").exists, text("WRONG").exists ? text("WRONG").label : "no report")
    }

    // MARK: Files, ready texts, PDF, the system's search (2026-12-24)

    func testALetterThatForgotItsFileAsksFirst() {
        openLetter("Game night")
        reply()
        see(app.keyboards.firstMatch, "the keyboard")
        app.typeText("I've attached the map.")
        picture("send-button")
        until("the words are in the letter") { app.textViews.containing(NSPredicate(format: "value CONTAINS 'attached the map'")).firstMatch.exists }
        send()
        let question = app.alerts["Did You Forget the Attachment?"]
        see(question, "the question")
        picture("forgotten-file")
        XCTAssertTrue(server.sent.isEmpty, "nothing goes before the answer")
        question.buttons["Cancel"].tap()
        send()
        see(question, "the question again")
        question.buttons["Attach file"].tap()
        see(app.navigationBars.buttons["Cancel"].firstMatch, "the choice of a file")
        until("the system's files are there", 20) { app.buttons["Recents"].exists || app.staticTexts["Recents"].exists || app.cells["Recents"].exists }
        RunLoop.current.run(until: .now.addingTimeInterval(1.5))
        picture("forgotten-file-choice")
        closeSystemScreen(phone: CGVector(dx: 0.9, dy: 0.127), pad: CGVector(dx: 0.064, dy: 0.29)) { app.navigationBars.buttons["Send"].isHittable }
        send()
        see(question, "the question a third time")
        question.buttons["Send Without It"].tap()
        until("it is sent") { server.sent.count == 1 }
    }

    func testAllFilesStandOnOneScreen() {
        let pdf = PDFDocument()
        let page = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 500)).image { c in
            UIColor.white.setFill(); c.fill(CGRect(x: 0, y: 0, width: 400, height: 500))
            ("Contract" as NSString).draw(at: CGPoint(x: 40, y: 60), withAttributes: [.font: UIFont.systemFont(ofSize: 40)])
        }
        pdf.insert(PDFPage(image: page)!, at: 0)
        server.add(to: me, subject: "Our contract", from: ("Prof. Weber", "weber@uni.test"), text: "Please sign.", minutesAgo: 40, files: [("contract.pdf", "application/pdf", pdf.dataRepresentation()!)])
        server.add(to: school, subject: "Pictures", from: ("Lena Koch", "lena@parents.test"), text: "From Sunday.", minutesAgo: 45, files: [("beach.jpg", "image/jpeg", page.jpegData(compressionQuality: 0.9)!)])
        app.terminate(); app.launch()
        see(text("Our contract"), "the letter", 20)
        tab("Mailboxes")
        // A button on the phone, a row of the side column on the iPad.
        until("the way in, among the Favourites") { button("Files").exists || app.staticTexts["Files"].exists }
        picture("files-way")
        (button("Files").exists ? button("Files") : app.staticTexts["Files"].firstMatch).tap()
        see(text("contract.pdf"), "a file of the first mailbox", 20)
        see(text("beach.jpg"), "a file of the second")
        picture("files")
        app.buttons["Filter"].firstMatch.tap()
        see(button("PDF"), "the kinds")
        button("PDF").tap()
        until("only PDFs") { !text("beach.jpg").exists && text("contract.pdf").exists }
        app.buttons["Filter"].firstMatch.tap()
        button("All Files").tap()
        see(text("beach.jpg"), "everything again")
        let field = app.searchFields.firstMatch
        see(field, "the search")
        field.tap()
        app.typeText("lena")
        until("the files of one person") { !text("contract.pdf").exists && text("beach.jpg").exists }
        picture("files-search")
        text("beach.jpg").tap()
        until("the file, open", 15) { !app.buttons["Show Letter"].firstMatch.isHittable && app.buttons["Share"].firstMatch.exists }
        RunLoop.current.run(until: .now.addingTimeInterval(3))
        picture("files-open")
        // Quick Look puts its buttons away by itself, and a tap brings them back.
        closeSystemScreen(phone: CGVector(dx: 0.09, dy: 0.096), pad: CGVector(dx: 0.019, dy: 0.052)) { app.buttons["Show Letter"].firstMatch.isHittable }
        see(app.buttons["Show Letter"].firstMatch, "the way to the letter")
        app.buttons["Show Letter"].firstMatch.tap()
        see(app.webViews.staticTexts.containing(NSPredicate(format: "label CONTAINS 'From Sunday'")).firstMatch.exists ? app.webViews.firstMatch : text("From Sunday"), "the letter it came with")
        picture("files-letter")
    }

    func testAReadyTextGreetsByName() {
        openLetter("Game night")
        reply()
        see(app.keyboards.firstMatch, "the keyboard")
        app.buttons["Ready Texts"].firstMatch.tap()
        see(button("New Ready Text"), "the menu")
        button("New Ready Text").tap()
        see(app.textFields["Name"].firstMatch.exists ? app.textFields["Name"].firstMatch : app.textFields.firstMatch, "the new text")
        app.typeText("Greeting")
        let words = app.textViews["Text"].firstMatch.exists ? app.textViews["Text"].firstMatch : app.textViews.element(boundBy: app.textViews.count - 1)
        focus(words)
        words.typeText("Hello ")
        button("Insert Recipient").tap()
        words.typeText(", thanks for asking.")
        picture("ready-text")
        app.navigationBars.buttons["Save"].tap()
        until("the letter is there again") { app.buttons["Ready Texts"].firstMatch.isHittable }
        app.buttons["Ready Texts"].firstMatch.tap()
        see(button("Greeting"), "the ready text in the menu")
        picture("ready-text-menu")
        button("Greeting").tap()
        until("it is in the letter") { app.textViews.containing(NSPredicate(format: "value CONTAINS 'Hello Tom, thanks for asking.'")).firstMatch.exists }
        send()
        until("it is sent") { server.sent.count == 1 }
        XCTAssertTrue(server.text(of: server.sent[0]).contains("Hello Tom, thanks for asking."))
    }

    func testALetterBecomesAPDF() {
        let path = "/tmp/gryonixmail-uitest/letter.pdf"
        try? FileManager.default.removeItem(atPath: path)
        app.terminate()
        app.launchEnvironment["GM_UITEST_PDF"] = path
        app.launch()
        openLetter("Game night")
        see(app.buttons["Reply"].firstMatch, "the reply button")
        app.buttons["Reply"].firstMatch.press(forDuration: 1.2)
        see(button("Share as PDF"), "the menu")
        picture("pdf-menu")
        button("Share as PDF").tap()
        until("the PDF is there", 20) { FileManager.default.fileExists(atPath: path) }
        guard let pdf = PDFDocument(url: URL(filePath: path)) else { return XCTFail("no PDF") }
        let words = pdf.string ?? ""
        for part in ["Game night", "Tom Berger", "tom@friends.test", me, "on Friday at seven"] { XCTAssertTrue(words.contains(part), "\(part) is missing in: \(words)") }
        XCTAssertEqual(pdf.pageCount, 1)
        until("the share sheet") { app.otherElements["ActivityListView"].exists || app.navigationBars["UIActivityContentView"].exists || app.collectionViews.count > 0 }
        picture("pdf-share")
    }

    /// What needs no finger: the words of a forgotten file in every language, names, and whose letters may
    /// stand on the island during a Focus.
    func testTheAppsOwnChecks() {
        let path = "/tmp/gryonixmail-uitest/checks.txt"
        try? FileManager.default.removeItem(atPath: path)
        app.terminate()
        app.launchEnvironment["GM_UITEST_CHECKS"] = path
        app.launch()
        until("the checks are done", 30) { FileManager.default.fileExists(atPath: path) }
        XCTAssertEqual(try? String(contentsOfFile: path, encoding: .utf8), "")
    }

    /// 2026-12-25: a letter that had just come opened far too large or too small now and then.
    func testALetterOpensInItsRightSize() {
        let path = "/tmp/gryonixmail-uitest/sizes\(isPad ? "-ipad" : "").txt"
        try? FileManager.default.removeItem(atPath: path)
        app.terminate()
        app.launchEnvironment["GM_UITEST_SIZES"] = path
        app.launch()
        until("the letters are looked at", 90) { FileManager.default.fileExists(atPath: path) }
        let said = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        print("SIZES\n" + said)
        XCTAssertEqual(said.split(separator: "\n").filter { $0.contains(", not ") }, [])
    }

    func testTheSystemsSearchFindsALetter() throws {
        app.terminate()
        app.launchEnvironment["GM_UITEST_SPOTLIGHT"] = "1"
        app.launch()
        see(text("Timetable"), "the inbox", 20)
        RunLoop.current.run(until: .now.addingTimeInterval(8))
        XCUIDevice.shared.press(.home)
        let home = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).press(forDuration: 0.05, thenDragTo: home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)))
        let search = XCUIApplication(bundleIdentifier: "com.apple.Spotlight")
        let field = search.textFields.firstMatch
        see(field, "the system's search", 10)
        field.tap()
        field.typeText("Timetable")
        let found = search.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'The new timetable'")).firstMatch
        let there = found.waitForExistence(timeout: 20)
        picture("spotlight")
        try XCTSkipUnless(there, "the simulator's search shows nothing of the app")
        found.tap()
        until("the app is back") { app.state == .runningForeground }
        see(app.webViews.staticTexts.containing(NSPredicate(format: "label CONTAINS 'The new timetable'")).firstMatch, "the letter", 15)
        picture("spotlight-letter")
    }

    /// 2026-12-24: the calendar moved in jerks. The numbers are in the log (`FrameMonitor`), the way in a film.
    func testTheCalendarMoves() {
        see(text("Timetable"), "the inbox", 20)
        app.terminate()
        app.launchArguments += ["-gmFakeEvents", "-gmStressEvents", "-calendarPlace", "{ level = month; }", "-calendarMode", "details"]
        app.launch()
        see(text("Timetable"), "the inbox", 20)
        tab("Calendar")
        let today = app.buttons["Today"].firstMatch
        see(today, "the calendar")
        RunLoop.current.run(until: .now.addingTimeInterval(3))
        app.pinch(withScale: 1.7, velocity: 0.8)
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        picture("calendar-tall")
        today.tap()
        RunLoop.current.run(until: .now.addingTimeInterval(1.5))
        picture("calendar-tall-today")
        app.pinch(withScale: 0.5, velocity: -0.8)
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        app.pinch(withScale: 2, velocity: 1)
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        today.tap()
        RunLoop.current.run(until: .now.addingTimeInterval(1.5))
        // Yesterday's week is on the screen with today's. A tap on a day opens that day and no other.
        let words = DateFormatter()
        words.locale = Locale(identifier: "en_GB")
        let other = Calendar.current.date(byAdding: .day, value: Calendar.current.component(.weekday, from: .now) == 2 ? 1 : -1, to: .now)!
        words.dateFormat = "EEEE"
        let weekday = words.string(from: other)
        words.dateFormat = "d"
        let number = words.string(from: other)
        let day = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label MATCHES %@", weekday, ".*\\b\(number)\\b.*")).firstMatch
        see(day, "\(weekday) \(number) in the month")
        day.tap()
        RunLoop.current.run(until: .now.addingTimeInterval(1.5))
        picture("calendar-day")
        let title = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ AND label MATCHES %@", weekday, ".*\\b\(number)\\b.*20[0-9][0-9].*"))
        XCTAssertTrue(title.allElementsBoundByIndex.contains { $0.isHittable && abs($0.frame.midX - app.frame.midX) < 60 }, "the day that was tapped is open")
        for _ in 0..<4 { app.swipeLeft(); RunLoop.current.run(until: .now.addingTimeInterval(1)) }
        picture("calendar-day-later")
        for _ in 0..<2 { app.swipeRight(); RunLoop.current.run(until: .now.addingTimeInterval(1)) }
    }

    /// A finger held on an empty hour: the block of a new event comes up under it and follows it, its sheet
    /// opens with the time it was let go at, and once saved the event stands there.
    func testAnEventIsMadeByHoldingAnHour() {
        see(text("Timetable"), "the inbox", 20)
        app.terminate()
        app.launchArguments += ["-calendarPlace", "{ level = day; }"]
        app.launch()
        see(text("Timetable"), "the inbox", 20)
        tab("Calendar")
        let today = app.buttons["Today"].firstMatch
        see(today, "the calendar")
        today.tap()
        RunLoop.current.run(until: .now.addingTimeInterval(1.5))
        // Tomorrow: nothing is on it.
        app.swipeLeft()
        RunLoop.current.run(until: .now.addingTimeInterval(1.5))
        func hold() {
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.7)), to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5))
            from.press(forDuration: 0.9, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.5)
        }
        let name = app.textFields["Name"].firstMatch
        let hour = app.staticTexts["15:00"].firstMatch, stood = hour.frame.minY
        hold()
        see(name, "the sheet of a new event")
        picture("new-event-sheet")
        let time = app.descendants(matching: .any).matching(NSPredicate(format: "label MATCHES %@", "[0-9]{1,2}:(00|15|30|45)[–-][0-9]{1,2}:(00|15|30|45)")).firstMatch
        see(time, "a time on a quarter of an hour")
        app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "Close"])).firstMatch.tap()
        until("the sheet closes") { !name.exists }
        until("the block goes with it") { !app.staticTexts["New Event"].exists }
        XCTAssertEqual(hour.frame.minY, stood, accuracy: 1, "the hours stay where they were")
        hold()
        see(name, "the sheet again")
        name.tap()
        name.typeText("Swimming")
        app.buttons.matching(NSPredicate(format: "label IN %@", ["Done", "Add", "Save"])).firstMatch.tap()
        until("the sheet closes") { !name.exists }
        see(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Swimming'")).firstMatch, "the new event on the hours")
        RunLoop.current.run(until: .now.addingTimeInterval(0.6))
        XCTAssertFalse(app.staticTexts["New Event"].exists, "the block is gone")
        picture("new-event-made")
    }
}
