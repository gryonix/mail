import XCTest

/// The pictures for the App Store, with invented mail, people and appointments: Tools/store-screenshots.sh.
@MainActor
final class StoreScreenshots: XCTestCase {
    private var app: XCUIApplication!
    private var server: FakeMailServer!
    private var arguments: [String] = []
    private let me = "anna@example.com", work = "anna@studio.example"
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    override func setUp() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["GM_STORE_OUT"] == nil, "only for the pictures")
        server = try FakeMailServer()
        func add(_ to: String, _ subject: String, _ name: String, _ address: String, _ minutes: Double, _ unread: Bool, _ text: String) {
            server.add(to: to, subject: subject, from: (name, address), text: text, minutesAgo: minutes, unread: unread)
        }
        add(me, "Weekend in Hamburg", "Tom Berger", "tom@friends.example", 4, true, "Hi Anna,\n\nthe hotel is booked: two rooms near the harbour, from Saturday to Sunday. The train leaves at 8:12, so let us meet at the station at a quarter to eight.\n\nShall I get tickets for the harbour tour as well? Mia would love the big ships.\n\nSee you on Friday at game night!\nTom")
        add(work, "Design review: notes and next steps", "Clara Vogt", "clara@studio.example", 22, true, "Hello Anna,\n\nthank you for this morning. The new start page is approved. Could you send me the plan by Thursday?\n\nClara")
        add(me, "Your books are ready", "City Library", "desk@library.example", 65, false, "Two books are waiting for you at the desk until Saturday.")
        add(me, "Winter concert", "School Office", "office@school.example", 130, true, "Dear parents, the winter concert is on Friday at five in the school hall. Everybody is welcome.")
        add(work, "Room 4 is free again", "Jonas Lind", "jonas@studio.example", 190, false, "The projector has been repaired.")
        add(me, "Photos from Sunday", "Lena Koch", "lena@parents.example", 320, false, "What a day! The best ones are of Mia and the dog.")
        add(me, "Recipe for the lentil soup", "Grandma", "grandma@family.example", 1500, false, "Do not forget the ginger. And call me!")
        add(work, "Invoice for November", "Print Shop Nord", "office@printshop.example", 1700, false, "Please find the invoice for the posters.")
        add(me, "Yoga: new times", "Studio Nord", "hello@studionord.example", 2900, false, "From January the evening class begins at six.")
        add(me, "Thank you for the flowers", "Nora Winter", "nora@friends.example", 4300, false, "They are still standing on the table.")
        for (box, subject, to) in [("sent", "Re: Design review", work), ("archive", "Travel insurance", me)] {
            server.add(to: to, box: box, subject: subject, from: ("Anna", to), text: "Thank you!", minutesAgo: 6000)
        }
        for (i, p) in [("Berger", "Tom", "Friends of the Game"), ("Koch", "Lena", ""), ("Lind", "Jonas", "Studio"), ("Vogt", "Clara", "Studio"), ("Winter", "Nora", ""), ("Weber", "Paul", "")].enumerated() {
            server.addCard("p\(i)", "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:p\(i)\r\nN:\(p.0);\(p.1);;;\r\nFN:\(p.1) \(p.0)\r\nORG:\(p.2)\r\nEND:VCARD\r\n")
        }
        app = XCUIApplication()
        arguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_GB", "-smartReplies", "NO", "-summarizePreviews", "NO", "-showBrandLogos", "NO"]
        app.launchEnvironment = ["GM_UITEST": server.url, "GM_UITEST_USERS": "\(me),\(work)", "GM_UITEST_STORE": "1"]
        if isPad { XCUIDevice.shared.orientation = .landscapeLeft }
    }

    override func tearDown() async throws { app?.terminate(); server?.stop() }

    private func wait(_ seconds: TimeInterval) { RunLoop.current.run(until: .now.addingTimeInterval(seconds)) }

    private func shoot(_ name: String) {
        wait(2)
        let out = URL(filePath: ProcessInfo.processInfo.environment["GM_STORE_OUT"]!)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try! XCUIScreen.main.screenshot().pngRepresentation.write(to: out.appending(path: name + ".png"))
    }

    /// Started anew in the section: the section bar scrolls, and a button at its edge is not always hit.
    private func open(_ section: String) {
        app.terminate()
        app.launchArguments = arguments + ["-lastTab", section]
        app.launch()
        wait(9)
    }

    private func text(_ part: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@", part, part)).firstMatch
    }

    /// The app stays open with the invented week, to be looked at by hand.
    func testStaysOpen() throws {
        guard let long = ProcessInfo.processInfo.environment["GM_STORE_HOLD"].flatMap(Double.init) else { throw XCTSkip("only by hand") }
        open("mail")
        wait(long)
    }

    func testPictures() throws {
        for (section, name, there) in [("calendar", "3-calendar", "January"), ("reminders", "4-reminders", "Send the plan to Clara"), ("day", "5-my-day", "Team breakfast"), ("mail", "1-mail", "Weekend in Hamburg")] {
            open(section)
            // The section opens with all lists: the picture is of the one.
            if section == "reminders", !text(there).exists {
                let list = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Reminders' AND label CONTAINS '6'")).firstMatch
                if list.waitForExistence(timeout: 5) { list.tap(); wait(2) }
            }
            // Once in a while the invented mailboxes are not added in time: started again.
            for _ in 0..<2 where !text(there).waitForExistence(timeout: 8) { open(section) }
            if !text(there).exists { XCTFail("\(section): \(there) is not there") }
            shoot(name)
        }
        text("Weekend in Hamburg").tap()
        wait(2)
        shoot("2-letter")
    }
}
