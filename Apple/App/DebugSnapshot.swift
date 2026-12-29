#if DEBUG && os(macOS)
import PDFKit
import AppKit
import Contacts
import EventKit
import SQLite3
import SwiftUI
import UserNotifications

/// `-gmSnapshot` on the launch line: every few seconds each window of the app is written as a
/// picture to the app's own tmp folder, so the Mac layout can be looked at without any
/// permission to watch the screen. `-gmShow settings` opens the settings window first.
enum DebugSnapshot {
    nonisolated(unsafe) private static var shotWindow: NSWindow?
    static func runIfAsked() {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("-gmSnapshot") else { return }
        if let i = args.firstIndex(of: "-gmShow"), i + 1 < args.count, args[i + 1] == "settings" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                // The app menu's own item (key ","): whatever it is called in this language.
                if let menu = NSApp.mainMenu?.items.first?.submenu,
                   let item = menu.items.first(where: { $0.keyEquivalent == "," }) {
                    menu.performActionForItem(at: menu.index(of: item))
                }
            }
        }
        if let i = args.firstIndex(of: "-gmShow"), i + 1 < args.count, args[i + 1] == "add" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { MailStore.shared.isAddingAccount = true }
        }
        // `-gmShow languages`: the translation strip and the one-letter summary, off the screen.
        if let i = args.firstIndex(of: "-gmShow"), i + 1 < args.count, args[i + 1] == "languages" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                let window = NSWindow(contentViewController: NSHostingController(rootView: LanguagesTestView().environment(MailStore.shared)))
                window.setContentSize(NSSize(width: 700, height: 760))
                window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
                // macOS may put it back on the screen: nobody must see it or click in it.
                window.alphaValue = 0.01
                window.ignoresMouseEvents = true
                window.orderFrontRegardless()
                shotWindow = window
            }
        }
        // `-gmShow compose`: an answer being written (GM_COMPOSE_TEST says to what), off the screen.
        if let i = args.firstIndex(of: "-gmShow"), i + 1 < args.count, args[i + 1] == "compose" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                let window = NSWindow(contentViewController: NSHostingController(rootView: ComposeSheet(draft: ComposeTestView.draft).environment(MailStore.shared)))
                window.setContentSize(NSSize(width: 720, height: 680))
                window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
                window.alphaValue = 0.01
                window.ignoresMouseEvents = true
                window.orderFrontRegardless()
                shotWindow = window
            }
        }
        // `-debugGist <JSON file of [[subject, text]]>`, as on the iPhone: the gist of each to the debug log.
        if let path = UserDefaults.standard.string(forKey: "debugGist"), let data = FileManager.default.contents(atPath: path),
           let letters = try? JSONDecoder().decode([[String]].self, from: data) {
            Task { @MainActor in
                AIAssistant.trace = true
                for l in letters where l.count == 2 {
                    let line = await AIAssistant.summary(of: l[1], subject: l[0], in: SummaryTarget.englishName, store: MailStore.shared, tries: 8)
                    DebugLog.write("gist: \(l[0]) → \(line ?? "nil")")
                }
                DebugLog.write("gist: done")
            }
        }
        // `-gmPress x,y|rx,y>Item`: clicks these points in turn, 3 s apart (from the window's top left corner;
        // "r" is a right click), in the window or its sheet. A menu that opens is printed, and the item
        // named after ">" is chosen.
        if let i = args.firstIndex(of: "-gmPress"), i + 1 < args.count {
            var wanted: String?
            // The app's own window, as a click on the Dock icon makes it, when no test window was asked for.
            if !args.contains("-gmShow") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    if NSApp.windows.contains(where: { $0.isVisible && $0.frame.width > 200 }) { return }
                    _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
                    _ = NSApp.delegate?.applicationOpenUntitledFile?(NSApp)
                }
            }
            // Nobody at this Mac must see the windows or click in them.
            Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
                // The made-up mailboxes have no password: that alert would swallow every click.
                Task { @MainActor in if MailStore.shared.lastError != nil { MailStore.shared.dismissError() } }
                for w in NSApp.windows where w.isVisible && w.frame.width > 200 && w.alphaValue == 1 && w.level == .normal { w.alphaValue = 0.01; w.ignoresMouseEvents = true }
            }
            NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
                guard let menu = note.object as? NSMenu, menu.supermenu == nil else { return }
                let timer = Timer(timeInterval: 0.4, repeats: false) { _ in
                    print("MENU", menu.items.map { $0.isSeparatorItem ? "—" : $0.title })
                    if let n = menu.items.firstIndex(where: { $0.title == wanted }) { menu.performActionForItem(at: n) }
                    // ">hold": left open, to see whether the app closes it by itself.
                    if wanted != "hold" { menu.cancelTracking() }
                    fflush(stdout)
                }
                RunLoop.main.add(timer, forMode: .common)
            }
            NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { _ in
                print("CLOSED", String(format: "%.1f", ProcessInfo.processInfo.systemUptime.truncatingRemainder(dividingBy: 1000)), "active", NSApp.isActive, "event", NSApp.currentEvent?.type.rawValue ?? 0)
                print("BY", Thread.callStackSymbols.dropFirst(3).prefix(26).map { $0.split(separator: " ", omittingEmptySubsequences: true).dropFirst(3).prefix(4).joined(separator: " ").prefix(110) }.joined(separator: "\n   ")); fflush(stdout)
            }
            for (n, step) in args[i + 1].split(separator: "|").map(String.init).enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 5 + 3 * Double(n)) {
                    let parts = step.split(separator: ">").map(String.init)
                    wanted = parts.count > 1 ? parts[1] : nil
                    let right = parts[0].hasPrefix("r")
                    let at = (right ? String(parts[0].dropFirst()) : parts[0]).split(separator: ",").compactMap { Double($0) }
                    guard at.count == 2, let shown = NSApp.windows.filter({ $0.isVisible && $0.sheetParent == nil }).max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else { return }
                    let w = args.contains("-gmShow") ? shown.attachedSheet ?? shown : shown
                    let p = NSPoint(x: at[0], y: w.frame.height - at[1])
                    print("CLICK", step, w.frame, String(format: "%.1f", ProcessInfo.processInfo.systemUptime.truncatingRemainder(dividingBy: 1000))); fflush(stdout)
                    func event(_ type: NSEvent.EventType) -> NSEvent? {
                        NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                    }
                    let deaf = w.ignoresMouseEvents
                    w.ignoresMouseEvents = false
                    defer { w.ignoresMouseEvents = deaf }
                    if right { event(.rightMouseDown).map(w.sendEvent); return }
                    if let up = event(.leftMouseUp) { NSApp.postEvent(up, atStart: false) }
                    event(.leftMouseDown).map(w.sendEvent)
                }
            }
        }
        // `-gmCalendarShot`: the calendar alone in a window of its own, placed off the screen,
        // so it can be pictured even when no window of the app is open (a locked screen).
        if args.contains("-gmCalendarShot") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                let host = NSHostingController(rootView: MacCalendarRoot(query: .constant("")).environment(MailStore.shared))
                host.sceneBridgingOptions = [.toolbars, .title]
                let window = NSWindow(contentViewController: host)
                window.styleMask = [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView]
                window.toolbarStyle = .unified
                window.setContentSize(NSSize(width: 1440, height: 900))
                window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
                if args.contains("-gmLight") { window.appearance = NSAppearance(named: .aqua) }
                // macOS may put it back on the screen: nobody must see it or click in it.
                window.alphaValue = 0.01
                window.ignoresMouseEvents = true
                window.orderFrontRegardless()
                shotWindow = window
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 7) {
                for e in CalendarStore.shared.days.values.flatMap({ $0 }).filter(\.isBirthday).sorted(by: { $0.start < $1.start }) {
                    print("BIRTHDAY", e.start.formatted(.iso8601.year().month().day().timeZone(separator: .omitted)), e.end.timeIntervalSince(e.start), e.title)
                }
                print("SOURCES", CalendarStore.shared.sources.map { "\($0.title): \($0.calendars.map(\.title))" })
                fflush(stdout)
            }
            // A picked event, to see how it is drawn: -gmPick <title>.
            if let i = args.firstIndex(of: "-gmPick"), i + 1 < args.count {
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                    let all = CalendarStore.shared.days.values.flatMap { $0 }
                    MacCalState.shared.picked = all.first { $0.title == args[i + 1] }?.id
                }
            }
        }
        Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { _ in
            let dir = FileManager.default.temporaryDirectory
            for (n, window) in NSApp.windows.enumerated() where window.isVisible && window.frame.width > 200 {
                // What can be pressed there: a picture does not always show it.
                func controls(_ v: NSView) -> [String] {
                    let at = v.convert(v.bounds, to: nil)
                    var own: [String] = []
                    if v is NSControl {
                        own = ["\(String(describing: type(of: v)).prefix(30)) \(v.toolTip ?? "") \((v as? NSButton)?.title ?? "") @\(Int(at.minX)),\(Int(window.frame.height - at.maxY))\(v.isHiddenOrHasHiddenAncestor ? " hidden" : "")"]
                    }
                    return own + v.subviews.flatMap(controls)
                }
                if args.contains("-gmControls") {
                    print("CONTROLS", n, type(of: window), window.toolbar?.items.map { "\($0.itemIdentifier.rawValue.suffix(14)):\($0.label):\($0.isVisible)" } ?? [], window.contentView?.superview.map(controls) ?? [])
                }
                guard let view = window.contentView?.superview ?? window.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("gm-snap-\(n).png"))
                // The sidebar's material does not render in a window picture: its list is drawn alone.
                func tables(_ v: NSView) -> [NSTableView] { (v as? NSTableView).map { [$0] } ?? v.subviews.flatMap(tables) }
                if let table = tables(view).first, let r = table.bitmapImageRepForCachingDisplay(in: table.bounds) {
                    table.cacheDisplay(in: table.bounds, to: r)
                    try? r.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("gm-table-\(n).png"))
                }
            }
        }
    }
}

/// The Mac's three screens under a stopwatch, in a copy of the app with made-up letters.
/// `-gmSeedMail` fills the copy's own empty cache and quits. `-gmTabTest` then goes round Mail,
/// Calendar and Reminders in a window off the screen and prints, for each change, how long the main
/// thread was held at once and its longest stop in the second after. `-gmTabShot` prints pictures.
enum DebugTabs {
    @MainActor static func runIfAsked() {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("-gmSeedMail") || args.contains("-gmTabTest") || args.contains("-gmDavTest") else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        // AppKit ends the app without saying why: its reason is printed first.
        if let m = class_getClassMethod(NSApplication.self, NSSelectorFromString("_crashOnException:")) {
            let say: @convention(block) (AnyObject, NSException) -> Void = { _, e in
                print("EXCEPTION", e.name.rawValue, e.reason ?? "", e.callStackSymbols.prefix(12).joined(separator: "\n"))
                exit(3)
            }
            method_setImplementation(m, imp_implementationWithBlock(say))
        }
        if args.contains("-gmSeedMail") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { seed(); exit(0) }
        } else if args.contains("-gmDavTest") {
            Task { await DebugDav.run(); exit(0) }
        } else {
            Task { await measure(shots: args.contains("-gmTabShot")) }
        }
    }

    private static func seed() {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              Bundle.main.bundleIdentifier?.hasPrefix("com.example.") == true else { print("not a test copy"); return }
        var db: OpaquePointer?
        guard sqlite3_open(dir.appendingPathComponent("gryonixMail/mail.sqlite").path, &db) == SQLITE_OK else { print("no cache"); return }
        func run(_ q: String) { if sqlite3_exec(db, q, nil, nil, nil) != SQLITE_OK { print(String(cString: sqlite3_errmsg(db)), q.prefix(90)) } }
        run("BEGIN")
        let now = Int(Date.now.timeIntervalSince1970)
        for (a, name) in ["iCloud", "example.com", "Second", "Gmail", "School"].enumerated() {
            run("INSERT OR REPLACE INTO accounts (id,email,display_name,imap_host,imap_port,smtp_host,smtp_port,login,added_at) VALUES ('a\(a)','me\(a)@example.com','\(name)','127.0.0.1',1,'127.0.0.1',1,'me',\(now + a))")
            run("INSERT OR REPLACE INTO account_labels VALUES ('a\(a)','\(name)')")
            for (box, role) in [("INBOX", "inbox"), ("Sent", "sent"), ("Drafts", "drafts"), ("Trash", "trash"), ("Junk", "junk"), ("Archive", "archive"), ("Work", "other")] {
                run("INSERT OR REPLACE INTO mailboxes VALUES ('a\(a)','\(box)','\(box)','\(role)',1,400,0)")
            }
            for i in 0..<400 {
                run("INSERT OR REPLACE INTO messages (account_id,mailbox,uid,subject,from_name,from_addr,to_addrs,message_id,date_unix,seen,preview,size) VALUES ('a\(a)','INBOX',\(i + 1),'Letter \(i) about the project','Person \(i % 40)','p\(i % 40)@example.com','me\(a)@example.com','<\(a).\(i)@example.com>',\(now - i * 5400 - a * 700),1,'A made-up letter with a few words of preview, number \(i).',2000)")
                run("INSERT OR REPLACE INTO bodies (account_id,mailbox,uid,html,text) VALUES ('a\(a)','INBOX',\(i + 1),'<html><body><h2>Letter \(i)</h2><p>\(String(repeating: "Some made-up words of a letter. ", count: 60))</p></body></html>','words')")
            }
        }
        // A conversation, and letters of today that ask for something.
        for (i, words) in ["Can Anna bring the tent on Friday?", "Yes, the big one. Shall I bring the pots as well?", "Please do! And would you drive with us, there is one seat left?", "Wonderful, thank you! See you at seven."].enumerated() {
            let refs = (0..<i).map { "<trip.\($0)@example.com>" }.joined(separator: " ")
            run("INSERT OR REPLACE INTO messages (account_id,mailbox,uid,subject,from_name,from_addr,to_addrs,message_id,in_reply_to,refs,date_unix,seen,preview,size) VALUES ('a0','INBOX',\(900 + i),'\(i == 0 ? "" : "Re: ")Class trip','\(["Lena Koch", "Anna Berger", "Lena Koch", "Tom Weber"][i])','p\(i % 2 == 0 ? 90 : 91 + i)@example.com','me0@example.com','<trip.\(i)@example.com>','\(i == 0 ? "" : "<trip.\(i - 1)@example.com>")','\(refs)',\(now + 30 - (3 - i) * 2400),\(i > 2 ? 0 : 1),'\(words)',2000)")
            run("INSERT OR REPLACE INTO bodies (account_id,mailbox,uid,html,text) VALUES ('a0','INBOX',\(900 + i),NULL,'\(words)')")
        }
        for (i, (who, about, words)) in [("Dr. Weber", "Your report", "Could you send me the report by tomorrow? I need it for the meeting."), ("Clara Vogt", "Winter concert", "Will you come to the concert? Please let me know by Friday.")].enumerated() {
            run("INSERT OR REPLACE INTO messages (account_id,mailbox,uid,subject,from_name,from_addr,to_addrs,message_id,date_unix,seen,preview,size) VALUES ('a0','INBOX',\(950 + i),'\(about)','\(who)','ask\(i)@example.org','me0@example.com','<ask\(i)@example.org>',\(now - 600 * (i + 1)),0,'\(words)',2000)")
            run("INSERT OR REPLACE INTO bodies (account_id,mailbox,uid,html,text) VALUES ('a0','INBOX',\(950 + i),NULL,'\(words)')")
        }
        run("COMMIT")
        sqlite3_close(db)
        print("seeded")
    }

    @MainActor private static func measure(shots: Bool) async {
        // macOS gives a copy started from a script no window, so it makes its own, off the screen.
        try? await Task.sleep(for: .seconds(2))
        await MailStore.shared.start()
        // The app's own window when it can be had: SwiftUI lays the toolbar of a scene out otherwise than
        // that of a window made by hand (the broken toolbar of 2026-12-23 was seen only there).
        func own() -> NSWindow? { NSApp.windows.first { String(describing: type(of: $0)).contains("AppKitWindow") } }
        if let from = UserDefaults.standard.string(forKey: "gmStart") { UserDefaults.standard.set(from, forKey: "desktopSection") }
        if own() == nil {
            // What a click on the Dock icon does.
            let made = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
            try? await Task.sleep(for: .seconds(1.5))
            print("reopen", made as Any, NSApp.delegate.map { "\(type(of: $0))" } ?? "-", NSApp.windows.map { "\(type(of: $0))" })
            if own() == nil { _ = NSApp.delegate?.applicationOpenUntitledFile?(NSApp); try? await Task.sleep(for: .seconds(1.5)); print("untitled", NSApp.windows.map { "\(type(of: $0))" }) }
        }
        let window: NSWindow
        if let real = own() { window = real; print("own window") } else {
            let host = NSHostingController(rootView: RootView().environment(MailStore.shared))
            host.sceneBridgingOptions = [.toolbars, .title]
            window = NSWindow(contentViewController: host)
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView]
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
        }
        window.setFrameOrigin(NSPoint(x: -9000, y: 100))
        window.orderFrontRegardless()
        // `-gmWidth 960`: the window's width; `-gmSidebar 340`: the first section's sidebar dragged to it.
        let wide = UserDefaults.standard.integer(forKey: "gmWidth")
        window.setFrame(NSRect(x: -9000, y: 100, width: wide > 0 ? wide : 1280, height: 820), display: true)
        let store = MailStore.shared
        // With `-gmAccount` the letters are still on their way.
        if ProcessInfo.processInfo.arguments.contains("-gmAccount") {
            for _ in 0..<40 where store.messages.isEmpty && store.threads.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
        }
        if let first = store.messages.first ?? store.threads.first?.messages.first { store.selectedMessage = first }
        // `-gmNew letter|event|reminder`: as a button of Control Center asks for it; `time`: the free hours.
        if let new = UserDefaults.standard.string(forKey: "gmNew") {
            if let what = QuickNew(rawValue: new) { QuickNew.open?(what) }
            if new == "time" {
                let sheet = NSWindow(contentViewController: NSHostingController(rootView: FreeTimeSheet(letter: "When does it suit you?") { print("TIME", $0) }.environment(store)))
                window.beginSheet(sheet) { _ in }
            }
            func sheet(_ view: some View) {
                window.beginSheet(NSWindow(contentViewController: NSHostingController(rootView: view.environment(store)))) { _ in }
            }
            switch new {
            case "files":
                store.selectScope(.files)
                try? await Task.sleep(for: .seconds(4))
                let found = (try? store.engine.letterFiles(accountIds: store.accounts.map(\.id), query: "", kind: .all, limit: 50)) ?? []
                print("CONTROLS files", found.map(\.file.filename))
                if let f = found.first { store.selectedMessage = f.letter; print("CONTROLS file", await store.file(f)?.lastPathComponent ?? "none") }
            case "day":
                store.selectScope(.myDay)
                for _ in 0..<20 where store.askedOfMe.isEmpty { try? await Task.sleep(for: .milliseconds(500)) }
                try? await Task.sleep(for: .seconds(2))
                print("CONTROLS day", store.askedOfMe.count)
            // "My Day", a conversation opened in the list, and the pages of the settings.
            // The keys of every section, on made-up things, sent as the keyboard sends them.
            case "keys":
                // What the pictures (`bars`) and earlier runs left behind.
                for list in (try? store.engine.ownLists()) ?? [] {
                    let old = ((try? store.engine.ownFiles(list: list.id)) ?? []).filter { ["behind", "bars", "keys-"].contains(where: $0.href.hasPrefix) }
                    _ = try? store.engine.ownChange(all: old.map { OwnChange(list: list.id, href: $0.href, was: $0.ics, now: nil) })
                }
                let notes = NotesStore.shared
                await notes.load()
                // The made-up mailboxes have no password, and the app says so in an alert again and again.
                func calm() async { for _ in 0..<10 where window.attachedSheet != nil { store.dismissError(); try? await Task.sleep(for: .milliseconds(300)) } }
                Task { @MainActor in while true { if store.lastError != nil { store.dismissError() }; try? await Task.sleep(for: .milliseconds(50)) } }
                await calm()
                func press(_ key: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) async {
                    await calm()
                    let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
                    NSApp.postEvent(e, atStart: false)
                    try? await Task.sleep(for: .seconds(1))
                }
                func go(_ to: String) async { UserDefaults.standard.set(to, forKey: "desktopSection"); try? await Task.sleep(for: .seconds(2.5)); window.makeFirstResponder(nil) }
                func say(_ what: String, _ ok: Bool) { print("KEYS", ok ? "ok  " : "FAIL", what) }
                say("no sheet, our window", window.attachedSheet == nil && MacKeys.shared.window === window)
                await go("notes")
                let ids = (1...3).map { n in let note = Note(lines: [NoteLine(.title, "Delete me \(n)")]); notes.add(note); return note.id }
                func left() -> Int { notes.alive.filter { ids.contains($0.id) }.count }
                try? await Task.sleep(for: .seconds(1))
                await press("\u{7f}", 51); say("notes: nothing chosen, nothing deleted", left() == 3)
                await press("a", 0, .command); await press("\u{7f}", 51); say("notes: all chosen, Delete", left() == 0 && notes.alive.isEmpty)
                await press("z", 6, .command); say("notes: Command-Z brings them back", left() == 3)
                await press("a", 0, .command); await press("\u{7f}", 51, .command); say("notes: all chosen, Command-Delete", left() == 0)
                notes.deleteForGood(ids)
                let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
                window.contentView?.addSubview(field)
                await go("mail")
                store.selectScope(.allInboxes)
                try? await Task.sleep(for: .seconds(1.5))
                let first = store.messages.first ?? store.threads.first?.messages.first
                store.selectedMessage = first
                field.string = "two words"
                window.makeFirstResponder(field)
                field.setSelectedRange(NSRange(location: 9, length: 0))
                let asked = { store.pendingDelete != nil || store.canUndo }
                await press("\u{7f}", 51); say("text: Delete is left to the text", !asked())
                await press("\u{7f}", 51, .command); say("text: Command-Delete takes the line, not the letter behind", field.string.isEmpty && !asked())
                window.makeFirstResponder(nil)
                await press("a", 0, .command); say("mail: Command-A chooses all", store.macSelection.count > 1)
                store.clearMacSelection(); store.selectedMessage = first
                await press("\u{7f}", 51, .command); say("mail: Command-Delete", asked())
                store.pendingDelete = nil
                await go("contacts"); say("contacts: Command-A is known", MacKeys.shared.sections["contacts"]?.selectAll != nil)
                await go("reminders"); say("reminders: new, all and print are known", MacKeys.shared.sections["reminders"].map { $0.selectAll != nil && $0.print != nil } == true)
                let made = store.engine, noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: .now) ?? .now
                for (todos, what) in [(false, "VEVENT"), (true, "VTODO")] {
                    guard let list = try? made.ownLists().first(where: { $0.todos == todos }) else { print("KEYS none  no list of its own for \(what)"); continue }
                    // The reminder on the next day, the first of its day each.
                    let at = noon.addingTimeInterval(todos ? 86400 : 0).ISO8601Format(.init(dateSeparator: .omitted, timeSeparator: .omitted)), uid = "keys-\(what)"
                    _ = try? made.ownPutFile(file: OwnFile(list: list.id, href: uid + ".ics", ics: "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:\(what)\r\nUID:\(uid)\r\nDTSTAMP:\(at)\r\n\(todos ? "DUE" : "DTSTART"):\(at)\r\nSUMMARY:Keys \(what)\r\nEND:\(what)\r\nEND:VCALENDAR\r\n"))
                }
                CalendarStore.shared.noteChanged()
                await RemindersStore.shared.reload(network: false)
                await go("calendar")
                try? await Task.sleep(for: .seconds(2))
                let cal = MacCalState.shared
                func besides() -> NSWindow? { NSApp.windows.first { $0.isVisible && $0.parent === window && !$0.isSheet } }
                func found(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(found) }
                let days = CalendarStore.shared.days
                let near = days.keys.filter { Calendar.current.isDate($0, equalTo: .now, toGranularity: .month) }.sorted()
                print("KEYS days", near.count, near.flatMap { days[$0] ?? [] }.filter { $0.title.hasPrefix("Keys") }.map(\.title))
                func firstOf(_ reminder: Bool) -> (CalEvent, Date)? {
                    for d in near { for e in (days[d] ?? []).prefix(1) where (RemindersStore.shared.reminder(forEventID: e.eventID) != nil) == reminder { return (e, d) } }
                    return nil
                }
                UserDefaults.standard.set("month", forKey: "macCalendarLevel")
                try? await Task.sleep(for: .seconds(1))
                for (kind, one) in [("event", firstOf(false)), ("reminder", firstOf(true))] {
                    guard let (e, d) = one else { print("KEYS none  calendar: no \(kind) this month"); continue }
                    window.makeFirstResponder(nil)
                    (cal.picked, cal.pickedEvent, cal.pickedPlace) = (e.id, e, "month-\(Int(d.timeIntervalSince1970))")
                    await press(" ", 49)
                    try? await Task.sleep(for: .seconds(1))
                    let pop = besides()
                    say("calendar: Space opens the \(kind) beside it", pop != nil && cal.sheetEvent == nil && window.attachedSheet == nil)
                    say("calendar: nothing is being written in it", pop.map { !($0.firstResponder is NSText) } == true)
                    if let pop {
                        print("KEYS glass \(kind)", pop.isOpaque, found(pop.contentView?.superview ?? NSView()).compactMap { ($0 as? NSVisualEffectView).map { "\($0.material.rawValue)/\($0.blendingMode.rawValue)" } }.prefix(4), String(describing: found(pop.contentView?.superview ?? NSView()).prefix(5).map { type(of: $0) }).prefix(300))
                        draw(pop, "beside-\(kind)")
                        NSApp.activate(); window.makeKey(); pop.makeKey(); try? await Task.sleep(for: .milliseconds(500))
                        print("KEYS front", NSApp.isActive, pop.isKeyWindow, "mask", pop.alphaValue)
                        together([pop, window], "together-\(kind)")
                        if let k = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: pop.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49) { NSApp.postEvent(k, atStart: false) }
                        // Not for one moment either: that is what is seen as a jump.
                        var jumped = 0
                        if UserDefaults.standard.bool(forKey: "gmNoRest") { MacKeys.shared.quiet = nil; window.makeFirstResponder(nil) }
                        for _ in 0..<200 {
                            if let t = window.firstResponder as? NSTextView, MacKeys.inSearch(t) { jumped += 1 }
                            try? await Task.sleep(for: .milliseconds(5))
                        }
                        say("calendar: the search never opens meanwhile (\(jumped) of 200 looks)", jumped == 0)
                        say("calendar: Space closes it", cal.popover == nil && besides() == nil)
                        say("calendar: the search does not take the keys", !(window.firstResponder is NSText))
                        if let t = window.firstResponder as? NSTextView { print("KEYS who", t.isFieldEditor, t.string.count, sequence(first: t as NSView, next: \.superview).prefix(6).map { "\(type(of: $0))" }) }
                        cal.open(e, in: cal.pickedPlace); try? await Task.sleep(for: .seconds(1))
                        cal.open(e, in: cal.pickedPlace); try? await Task.sleep(for: .seconds(1.2))
                        say("calendar: a second double click on it opens it again", besides() != nil)
                        cal.popover = nil; try? await Task.sleep(for: .seconds(0.8))
                        // Carried with the pointer to the next square, through the window like a hand would.
                        window.contentView?.layoutSubtreeIfNeeded()
                        if let at = MacCalState.shared.spots[e.id], let height = window.contentView?.bounds.height {
                            let from = CGPoint(x: at.midX, y: height - at.midY), step = CGFloat(at.width)
                            func mouse(_ t: NSEvent.EventType, _ p: CGPoint) { if let m = NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { NSApp.postEvent(m, atStart: false) } }
                            let way: CGFloat = Calendar.current.component(.weekday, from: d) == (Calendar.current.firstWeekday + 5) % 7 + 1 ? -1 : 1
                            await calm()
                            // SwiftUI follows the pointer in the window in front only.
                            NSApp.activate(); window.makeKey(); try? await Task.sleep(for: .milliseconds(300))
                            mouse(.leftMouseDown, from)
                            for i in 1...10 { try? await Task.sleep(for: .milliseconds(30)); mouse(.leftMouseDragged, CGPoint(x: from.x + way * step * CGFloat(i) / 10, y: from.y)) }
                            try? await Task.sleep(for: .milliseconds(100)); draw(window, "carry-\(kind)")
                            mouse(.leftMouseUp, CGPoint(x: from.x + way * step, y: from.y))
                            try? await Task.sleep(for: .seconds(2))
                            let there = Calendar.current.date(byAdding: .day, value: Int(way), to: d) ?? d
                            func on(_ x: Date) -> [CalEvent] { (CalendarStore.shared.days[Calendar.current.startOfDay(for: x)] ?? []).filter { $0.eventID == e.eventID } }
                            say("calendar: the \(kind) is carried to the next day, its hour stays", on(d).isEmpty && on(there).count == 1 && Calendar.current.component(.hour, from: on(there)[0].start) == Calendar.current.component(.hour, from: e.start))
                            if kind == "reminder" { say("calendar: and is due there", RemindersStore.shared.reminder(forEventID: e.eventID)?.due.map { Calendar.current.isDate($0, inSameDayAs: there) } == true) }
                        } else { print("KEYS none  calendar: the spot was not found") }
                    }
                }
                // The same among the hours of a week: an hour later.
                UserDefaults.standard.set("week", forKey: "macCalendarLevel")
                for what in ["VEVENT", "VTODO"] {
                    guard let e = CalendarStore.shared.days.values.flatMap({ $0 }).first(where: { $0.title == "Keys " + what }) else { continue }
                    cal.go(to: e.start)
                    try? await Task.sleep(for: .seconds(1.5))
                    guard let at = cal.spots["h|" + e.id], let height = window.contentView?.bounds.height, at.midY < height else { print("KEYS none  calendar: \(what) is not in sight in the week"); continue }
                    let from = CGPoint(x: at.midX, y: height - at.midY)
                    func mouse(_ t: NSEvent.EventType, _ down: CGFloat) { if let m = NSEvent.mouseEvent(with: t, location: CGPoint(x: from.x, y: from.y - down), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { NSApp.postEvent(m, atStart: false) } }
                    await calm()
                    NSApp.activate(); window.makeKey(); try? await Task.sleep(for: .milliseconds(300))
                    mouse(.leftMouseDown, 0)
                    for i in 1...10 { try? await Task.sleep(for: .milliseconds(30)); mouse(.leftMouseDragged, CGFloat(i) * 8) }
                    try? await Task.sleep(for: .milliseconds(100)); draw(window, "week-" + what)
                    mouse(.leftMouseUp, 80)
                    try? await Task.sleep(for: .seconds(2))
                    let now = CalendarStore.shared.days.values.flatMap { $0 }.filter { $0.eventID == e.eventID }
                    let by = (now.first?.start.timeIntervalSince(e.start) ?? 0) / 60
                    say("calendar: \(what) is carried down in the week, by \(Int(by)) minutes\(window.isKeyWindow ? "" : " (not in front)")", now.count == 1 && by > 30 && by.truncatingRemainder(dividingBy: 15) == 0)
                }
                await press("f", 3, .command); say("Command-F goes to the search", window.firstResponder is NSTextView && window.firstResponder !== field)
                fflush(stdout)
                exit(0)
            case "look":
                func look(_ name: String, _ wait: Double = 1.2) async { try? await Task.sleep(for: .seconds(wait)); shoot(window, name) }
                store.selectScope(.allInboxes)
                try? await Task.sleep(for: .seconds(1))
                store.dismissError()
                await look("mail")
                if let t = store.threads.first(where: { $0.messages.count > 2 }) { store.toggleExpanded(t); await look("conversation") }
                store.selectScope(.myDay)
                await look("day", 3)
                let letter = NSWindow(contentViewController: NSHostingController(rootView: ComposeSheet(draft: ComposeTestView.draft).environment(store)))
                letter.setContentSize(NSSize(width: 860, height: 700))
                letter.appearance = NSAppearance(named: .aqua)
                letter.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
                letter.alphaValue = 0.01
                letter.orderFrontRegardless()
                try? await Task.sleep(for: .seconds(2))
                draw(letter, "compose")
                letter.close()
                let event = CalendarStore.shared.days.values.flatMap { $0 }.first { $0.title.hasPrefix("AT ") }
                if let event {
                    let page = NSWindow(contentViewController: NSHostingController(rootView: EventDetailView(model: CalendarStore.shared, event: event, done: {}, beside: true).environment(store).frame(width: 340, height: 520)))
                    page.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
                    page.alphaValue = 0.01
                    page.orderFrontRegardless()
                    try? await Task.sleep(for: .seconds(2))
                    draw(page, "event")
                    page.close()
                }
                guard let menu = NSApp.mainMenu?.items.first?.submenu, let i = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) else { exit(0) }
                menu.performActionForItem(at: i)
                try? await Task.sleep(for: .seconds(0.3))
                for w in NSApp.windows where w !== window && w.isVisible { w.setFrameOrigin(NSPoint(x: -9000, y: 0)) }
                for page in [SettingsPlace.mailbox("a0"), .sync, .myData, .delivery, .sections, .intelligence] {
                    store.requestedSettings = page
                    try? await Task.sleep(for: .seconds(1))
                    for w in NSApp.windows where w !== window && w.isVisible && w.frame.width > 400 { shoot(w, "set-" + SettingsView.key(page).replacingOccurrences(of: "|", with: "-")) }
                }
                exit(0)
            case "seal", "sealreply":
                func letter(_ subject: String) async -> MessageHeader? {
                    for _ in 0..<20 {
                        if let m = store.messages.first(where: { $0.subject == subject }) ?? store.threads.flatMap(\.messages).first(where: { $0.subject == subject }) { return m }
                        try? await Task.sleep(for: .milliseconds(500))
                    }
                    return nil
                }
                if let m = await letter("Your certificate"), await store.body(for: m) != nil,
                   let file = try? await store.engine.attachmentData(accountId: m.accountId, mailbox: m.mailbox, uid: m.uid, index: 0),
                   let own = try? Certificates.shared.add(file, password: "test"), let door = await letter("Door") {
                    _ = await store.body(for: door)
                    if let c = Certificates.shared.seals[door.key]?.certificate { Certificates.shared.trust(c) }
                    print("CONTROLS seal", own.face.addresses, Certificates.shared.seals.count)
                    store.selectedMessage = door
                    try? await Task.sleep(for: .seconds(2))
                    if new == "sealreply" { await store.compose(.reply, to: door); try? await Task.sleep(for: .seconds(2)) }
                } else { print("CONTROLS seal FAIL") }
            case "parcels":
                store.selectScope(.parcels)
                for _ in 0..<20 where store.parcels.isEmpty { try? await Task.sleep(for: .milliseconds(500)) }
                try? await Task.sleep(for: .seconds(1))
                print("CONTROLS parcels", store.parcels.count)
            case "upcoming":
                store.selectScope(.upcoming)
                for _ in 0..<20 where store.upcoming.isEmpty { try? await Task.sleep(for: .milliseconds(500)) }
                try? await Task.sleep(for: .seconds(1))
                print("CONTROLS upcoming", store.upcoming.map(\.event.title))
            case "asked":
                for _ in 0..<20 where store.askedOfMe.isEmpty { try? await Task.sleep(for: .milliseconds(500)) }
                store.selectScope(.needsAnswer)
                try? await Task.sleep(for: .seconds(2))
                print("CONTROLS asked", store.askedOfMe.map(\.subject), "listed", store.messages.map(\.subject) + store.threads.map(\.subject))
            // Whole days of every kind, from the test server given with `-gmAccount`.
            case "days", "daysMonth":
                if let at = CommandLine.arguments.firstIndex(of: "-gmAccount") { await UITest.addAllDays(server: CommandLine.arguments[at + 1]) }
                press(window, "calendar")
            // The files for other apps, with invented calendars, in the copy's own folder; then a link opens an event.
            case "share":
                if let at = CommandLine.arguments.firstIndex(of: "-gmAccount") { await UITest.addAllDays(server: CommandLine.arguments[at + 1]) }
                await UITest.addMeetings()
                let model = CalendarStore.shared, to = FileManager.default.temporaryDirectory.appending(path: "share")
                try? FileManager.default.removeItem(at: to)
                try? FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
                let (calendars, events) = model.forOthers()
                CalendarShare.shared.test(in: to)
                CalendarShare.shared.write(calendars, events)
                try? await Task.sleep(for: .seconds(1))
                func stamps() -> [String: Date] { Dictionary(uniqueKeysWithValues: ((try? FileManager.default.contentsOfDirectory(at: to, includingPropertiesForKeys: nil)) ?? []).map {
                    ($0.lastPathComponent, (try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date) ?? .distantPast) }) }
                let first = stamps()
                CalendarShare.shared.write(calendars, events)
                try? await Task.sleep(for: .seconds(1))
                print("CONTROLS share", first.count, "files, written again untouched:", first == stamps())
                CalendarShare.shared.write(calendars.filter { $0.title != "Sport" }, events)
                try? await Task.sleep(for: .seconds(1))
                print("CONTROLS share without one calendar", stamps().count)
                CalendarShare.shared.stop()
                try? "a file of someone else".write(to: to.appending(path: "mine.ics"), atomically: true, encoding: .utf8)
                try? await Task.sleep(for: .seconds(1))
                print("CONTROLS share switched off, left:", stamps().keys.sorted())
                // Once more, to be looked at.
                CalendarShare.shared.test(in: to)
                CalendarShare.shared.write(calendars, events)
                try? await Task.sleep(for: .seconds(1))
                let all = calendars.map(\.id)
                model.hidden.formUnion(all)
                try? await Task.sleep(for: .seconds(1))
                print("CONTROLS share with every calendar hidden", stamps().keys.sorted())
                model.hidden.subtract(all)
                try? await Task.sleep(for: .seconds(1))
                print("CONTROLS share shown again", stamps().count)
                if let e = events.first(where: { $0.title.hasPrefix("Design review") }),
                   let url = URL(string: "gryonixmail://calendar?event=\(e.eventID.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)&start=\(Int(e.start.timeIntervalSince1970))") {
                    model.open(link: url)
                    press(window, "calendar")
                }
            // The test server's tickets, opened (`-debugTicketUnsigned YES`).
            case "ticket":
                if let at = CommandLine.arguments.firstIndex(of: "-gmAccount"), let url = URL(string: CommandLine.arguments[at + 1] + "/ticket"),
                   let (data, _) = try? await URLSession.shared.data(from: url), let first = WalletTicket.read(data).first {
                    sheet(TicketPage(tickets: WalletTicket.read(data), shown: first.id))
                }
            // The notes (from the copy's own folder) and the contacts (`-gmFakePeople`), page by page.
            // Made-up files with calendars, each into a place of its own.
            case "import":
                func say(_ what: String, _ ok: Bool) { print("IMPORT", ok ? "ok  " : "FAIL", what) }
                func ics(_ name: String, _ n: Int, todos: Int = 0) -> String {
                    let e = (0..<n).map { "BEGIN:VEVENT\r\nUID:imp-\(name)-\($0)\r\nDTSTAMP:20261228T100000Z\r\nDTSTART:202612\(10 + $0)T120000Z\r\nDTEND:202612\(10 + $0)T130000Z\r\nSUMMARY:\(name) \($0)\r\nEND:VEVENT\r\n" }
                    let t = (0..<todos).map { "BEGIN:VTODO\r\nUID:imp-\(name)-t\($0)\r\nDTSTAMP:20261228T100000Z\r\nSUMMARY:\(name) to do \($0)\r\nEND:VTODO\r\n" }
                    return "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nX-WR-CALNAME:\(name)\r\n" + (e + t).joined() + "END:VCALENDAR\r\n"
                }
                let engine = store.engine
                for l in (try? engine.ownLists()) ?? [] where l.name.hasPrefix("Imp ") { try? engine.ownDropList(id: l.id) }
                var files: [IcsTransfer.File] = []
                for (name, n, t) in [("Imp work", 3, 2), ("Imp home", 2, 0), ("Imp club", 1, 0)] {
                    let url = URL.temporaryDirectory.appending(path: name + ".ics"); try? ics(name, n, todos: t).write(to: url, atomically: true, encoding: .utf8)
                    if let f = await IcsTransfer.look(url) { files.append(f) }
                }
                say("files are read: name and count", files.map { "\($0.title) \($0.events) \($0.todos)" } == ["Imp work 3 2", "Imp home 2 0", "Imp club 1 0"])
                func bring(_ f: IcsTransfer.File, _ p: ImportPlace, _ todos: Bool) async -> (String, IcsTransfer.Outcome) {
                    guard let i = ImportFlow.items([f]).first(where: { $0.todos == todos }) else { return ("", .init(failed: 1)) }
                    let out = (try? await ImportFlow.bring(i, to: p)) ?? .init(failed: 1)
                    return ((try? await p.resolved(title: i.title, rgb: i.rgb, mark: i.mark, todos: todos)) ?? "", out)
                }
                func held(_ id: String) -> Int { (try? engine.ownFiles(list: id.split(separator: "|").last.map(String.init) ?? "").count) ?? -1 }
                func lists(_ name: String) -> Int { ((try? engine.ownLists()) ?? []).count { $0.name == name } }
                let (a, one) = await bring(files[0], .new("Imp work"), false)
                say("into a new calendar of its name", one.events == 3 && held(a) == 3 && lists("Imp work") == 1)
                let (a2, _) = await bring(files[0], .new("Imp work"), false)
                say("once more: the same calendar, no copies", a2 == a && held(a) == 3 && lists("Imp work") == 1)
                let (b, _) = await bring(files[1], .new("Imp together"), false), (c, _) = await bring(files[2], .new("Imp together"), false)
                say("two into one new with another name", b == c && held(b) == 3 && lists("Imp together") == 1 && lists("Imp home") == 0)
                let (d, _) = await bring(files[1], .into(a), false)
                say("into one that is here", d == a && held(a) == 5)
                let (l, todo) = await bring(files[0], .new("Imp work"), true)
                say("reminders into a new list", todo.reminders == 2 && held(l) == 2 && lists("Imp work") == 2)
                let (_, more) = await bring(files[0], .new("Imp work"), true)
                say("reminders once more: no copies", more.already == 2 && more.reminders == 0 && held(l) == 2)
                CalendarStore.shared.refreshCalendars()
                say("the new ones can be chosen", ImportPlace.offered(todos: false).flatMap(\.places).contains { $0.id == a } && ImportPlace.offered(todos: true).flatMap(\.places).contains { $0.id == l })
                // The kinds of events that are hard to copy: a zone that is only an offset, turns moved and deleted, a turn with no place in its series.
                do {
                    let day = 86_400.0, base = Calendar.current.date(bySettingHour: 10, minute: 0, second: 0, of: .now)!
                    func item(_ title: String, _ d: Double, _ zone: String = "Europe/Berlin", uid: String? = nil, rule: String = "", slot: Double? = nil, changed: Bool = false) -> AppleImport.Item {
                        var i = AppleImport.Item()
                        i.uid = uid ?? title; i.title = title; i.zone = zone; i.rrule = rule; i.detached = changed
                        i.start = base.addingTimeInterval(d * day); i.end = i.start.addingTimeInterval(3600)
                        i.slot = slot.map { base.addingTimeInterval($0 * day) }
                        return i
                    }
                    let to = try await ImportPlace.new("Imp hard").resolved(title: "Imp hard", rgb: [0, 0, 1], mark: ["imp hard"], todos: false)
                    let singles = [item("Offset", 1, "GMT+0200"), item("Half hour", 2, "GMT+0530"), item("", 3)], rule = "FREQ=DAILY;COUNT=6"
                    let first = item("Daily", 0, "GMT+0200", rule: rule, slot: 0)
                    let turns = [first, item("Daily, later", 1.2, uid: "Daily", slot: 1, changed: true), item("Daily", 3, uid: "Daily", rule: rule, slot: 3), item("Daily", 5, uid: "Daily", rule: rule, slot: 5), item("Stray", 40, uid: "Daily", slot: 40, changed: true)]
                    let from = base.addingTimeInterval(-400 * day), until = base.addingTimeInterval(400 * day)
                    let o = await EventCopy.write(singles, [(first, turns)], to: to, from: from, until: until)
                    let p = CalendarStore.parts(of: to)!
                    let there = try engine.calendarCachedEvents(accountId: p.account, calendarIds: [p.calendar], fromUnix: Int64(from.timeIntervalSince1970), toUnix: Int64(until.timeIntervalSince1970))
                    let wanted = (singles + turns).map { "\($0.title) \(Int($0.start.timeIntervalSince1970))" }.sorted(), got = there.map { "\($0.title) \($0.startUnix)" }.sorted()
                    say("hard ones: all arrive, each at its time \(o.failed) \(o.missed.map(\.why))", o.failed == 0 && wanted == got)
                    let twice = await EventCopy.write(singles, [(first, turns)], to: to, from: from, until: until)
                    say("hard ones once more: nothing doubles", twice.events == 0 && twice.already == 4)
                    // The same out of a file, as a calendar without files gets it.
                    let copy = try await ImportPlace.new("Imp read").resolved(title: "Imp read", rgb: [0, 0, 1], mark: ["imp read"], todos: false)
                    let read = await EventCopy.write(ics: try engine.calendarExport(accountId: p.account, calendarId: p.calendar), to: copy)
                    let c = CalendarStore.parts(of: copy)!
                    let again = try engine.calendarCachedEvents(accountId: c.account, calendarIds: [c.calendar], fromUnix: Int64(from.timeIntervalSince1970), toUnix: Int64(until.timeIntervalSince1970)).map { "\($0.title) \($0.startUnix)" }.sorted()
                    say("out of a file, one at a time", read.failed == 0 && again == wanted)
                    let bad = await EventCopy.write([item("Nowhere", 1, "Nowhere/None")], [], to: to, from: from, until: until)
                    say("one that fails is named with its reason: \(bad.missed.map(\.why))", bad.failed == 1 && bad.missed.first?.title == "Nowhere")
                } catch { say("hard ones: \(error)", false) }
                let translated = MessageTranslation()
                store.selectScope(.allInboxes); try? await Task.sleep(for: .seconds(1.5))
                await translated.simulateText("Hello Anna, the meeting is on Friday.\n\nPlease bring the plans.")
                let pages: [(String, AnyView)] = [
                    ("page", AnyView(SettingsPageView(place: .exchange).frame(width: 620, height: 720))), ("from", AnyView(ImportFlow(kind: .calendars))),
                    ("place", AnyView(ImportPlacePage(title: "Work", todos: false, except: "", place: .new("Work")) { _ in })), ("placeall", AnyView(ImportPlacePage(title: nil, todos: false, except: "", place: nil) { _ in })),
                    ("fix", AnyView(TranslationFixPage(message: MessageHeader.placeholder, translation: translated))), ("pick", AnyView(ImportFlow(kind: .calendars, start: .init(title: "Файл", items: ImportFlow.items(files))))), ("people", AnyView(ImportFlow(kind: .contacts)))]
                for (name, page) in pages {
                    sheet(page); try? await Task.sleep(for: .seconds(2.5))
                    if let s = window.attachedSheet { together([s], name); window.endSheet(s) }
                    try? await Task.sleep(for: .seconds(1))
                }
                for l in (try? engine.ownLists()) ?? [] where l.name.hasPrefix("Imp ") { try? engine.ownDropList(id: l.id) }
                fflush(stdout); exit(0)
            // The windows as the screen shows them: the event beside its place, the bars of the sections.
            case "bars":
                Task { @MainActor in while true { if store.lastError != nil { store.dismissError() }; try? await Task.sleep(for: .milliseconds(50)) } }
                func go(_ to: String, _ wait: Double = 2) async { UserDefaults.standard.set(to, forKey: "desktopSection"); try? await Task.sleep(for: .seconds(wait)) }
                let engine = store.engine, noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: .now) ?? .now
                if let list = try? engine.ownLists().first(where: { !$0.todos }) {
                    let at = noon.ISO8601Format(.init(dateSeparator: .omitted, timeSeparator: .omitted))
                    _ = try? engine.ownPutFile(file: OwnFile(list: list.id, href: "bars.ics", ics: "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:bars\r\nDTSTAMP:\(at)\r\nDTSTART:\(at)\r\nSUMMARY:Keys glass\r\nLOCATION:Berlin\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"))
                    // Something behind the window, or nothing can be seen through it.
                    let first = Calendar.current.date(byAdding: .day, value: -24, to: noon) ?? noon
                    for n in 0..<18 {
                        let day = { (x: Int) in (Calendar.current.date(byAdding: .day, value: x, to: first) ?? first).formatted(.iso8601.year().month().day().dateSeparator(.omitted)) }
                        _ = try? engine.ownPutFile(file: OwnFile(list: list.id, href: "behind\(n).ics", ics: "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:behind\(n)\r\nDTSTAMP:\(at)\r\nDTSTART;VALUE=DATE:\(day(n / 3 * 5))\r\nDTEND;VALUE=DATE:\(day(n / 3 * 5 + 5))\r\nSUMMARY:Behind the window \(n)\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"))
                    }
                }
                CalendarStore.shared.ownCame()
                UserDefaults.standard.set("month", forKey: "macCalendarLevel")
                await go("calendar", 3)
                let cal = MacCalState.shared
                if let (d, e) = CalendarStore.shared.days.lazy.compactMap({ d, all in all.first { $0.title == "Keys glass" }.map { (d, $0) } }).first {
                    for look in 0..<1 {
                        cal.open(e, in: "month-\(Int(d.timeIntervalSince1970))"); try? await Task.sleep(for: .seconds(1.2))
                        if let pop = NSApp.windows.first(where: { $0.isVisible && $0.parent === window && !$0.isSheet }) {
                            NSApp.activate(); window.makeKey(); pop.makeKey(); try? await Task.sleep(for: .milliseconds(400))
                            together([pop, window], "glass-\(look)")
                        } else { print("BARS no window") }
                        cal.popover = nil; window.makeKey(); try? await Task.sleep(for: .seconds(1.5))
                    }
                } else { print("BARS no event") }
                await go("notes"); await NotesStore.shared.load()
                NotesStore.shared.add(Note(lines: [NoteLine(.title, "A made-up note"), NoteLine(.body, "Words")]))
                if let n = NotesStore.shared.alive.first { NotesStore.shared.pendingOpen = n.id }
                try? await Task.sleep(for: .seconds(1)); together([window], "bar-notes")
                await go("reminders"); together([window], "bar-reminders")
                await go("contacts"); together([window], "bar-contacts")
                sheet(ImportFlow(kind: .calendars)); try? await Task.sleep(for: .seconds(2))
                if let s = window.attachedSheet { together([s], "move") }
                fflush(stdout); exit(0)
            case "books":
                func look(_ name: String, _ wait: Double = 1.5) async { try? await Task.sleep(for: .seconds(wait)); shoot(window, name) }
                press(window, "notes")
                await NotesStore.shared.load()
                await look("notes")
                for (i, n) in NotesStore.shared.notes.values.sorted(by: { $0.id < $1.id }).prefix(4).enumerated() { NotesStore.shared.pendingOpen = n.id; await look("note\(i)") }
                UserDefaults.standard.set(true, forKey: "notesGallery")
                await look("gallery")
                UserDefaults.standard.removeObject(forKey: "notesGallery")
                press(window, "contacts")
                await look("people", 2)
                let all = PeopleStore.shared.people
                for (i, p) in all.prefix(3).enumerated() { PeopleStore.shared.pendingOpen = p.id; await look("person\(i)") }
                PeopleStore.shared.wantsNew = true
                await look("newperson")
                if let s = window.attachedSheet { shoot(s, "newperson-sheet"); window.endSheet(s) }
                // The real window of the settings: do all its tabs fit?
                UserDefaults.standard.set("delivery", forKey: "settingsTab")
                if let menu = NSApp.mainMenu?.items.first?.submenu, let i = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) { menu.performActionForItem(at: i) }
                try? await Task.sleep(for: .seconds(0.3))
                for w in NSApp.windows where w !== window && w.isVisible { w.setFrameOrigin(NSPoint(x: -9000, y: 0)) }
                try? await Task.sleep(for: .seconds(1.5))
                for w in NSApp.windows where w !== window && w.isVisible {
                    print("SETTINGS", w.frame.size, w.toolbar?.items.count ?? -1, "shown", w.toolbar?.visibleItems?.count ?? -1, w.toolbar?.items.map(\.label) ?? [])
                    shoot(w, "set-window")
                }
                exit(0)
            case "shareSettings": sheet(Form { CalendarShareSection() }.formStyle(.grouped).frame(width: 620, height: 260))
            case "signatures":
                store.dismissError()
                let id = store.accounts.first?.id ?? ""
                AccountSignatures.save(SignatureSet(list: [NamedSignature(id: "a", name: "Formal", text: "Kind regards\nAnna Berger"), NamedSignature(id: "b", name: "Friendly", text: "Hugs, Anna")], answer: "b"), for: id)
                sheet(NavigationStack { AccountSignatureEditor(accountID: id) }.frame(width: 620, height: 460))
                try? await Task.sleep(for: .seconds(2))
                if let s = window.attachedSheet { shoot(s, "signatures") }
                print("CONTROLS sound", SoundPreview.sent())
                exit(0)
            case "receive": sheet(QuickTransferReceiveView(model: QuickTransferReceiveModel()))
            case "general": sheet(SettingsPageView(place: .reading).frame(width: 620, height: 620))
            case "texts":
                LetterTemplates.shared.all = [LetterTemplate(title: "Приветствие", text: "Здравствуйте, {имя}!\nСпасибо за письмо."), LetterTemplate(text: "Добрый день! Высылаю счёт за этот месяц.")]
                sheet(TemplatesSheet(start: nil))
            case "example":
                for (name, view) in [("example", AnyView(NavigationStack { ReplyExampleView() })), ("sync", AnyView(SyncPage().formStyle(.grouped)))] {
                    let w = NSWindow(contentViewController: NSHostingController(rootView: view.environment(store).frame(width: 520, height: 700)))
                    w.appearance = NSAppearance(named: .aqua)
                    w.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
                    w.alphaValue = 0.01
                    w.orderFrontRegardless()
                    try? await Task.sleep(for: .seconds(2))
                    draw(w, name)
                    func texts(_ v: NSView) -> [NSTextView] { ((v as? NSTextView).map { [$0] } ?? []) + v.subviews.flatMap(texts) }
                    for t in texts(w.contentView!) { print("EDITOR", t.textContainerInset, t.textContainer?.lineFragmentPadding ?? -1, t.convert(t.bounds, to: nil).maxY) }
                    w.close()
                }
                exit(0)
            case "text": sheet(TemplatesSheet(start: LetterTemplate(title: "Приветствие", text: "Здравствуйте, {имя}!")))
            case "pdf":
                if let m = store.selectedMessage, let url = await LetterPrinter.pdf(of: m), let pdf = PDFDocument(url: url) {
                    print("CONTROLS pdf", url.lastPathComponent, pdf.pageCount, "pages", pdf.page(at: 0)?.bounds(for: .mediaBox) ?? .zero, (pdf.string ?? "").replacingOccurrences(of: "\n", with: " / "))
                } else { print("CONTROLS no pdf") }
            default: break
            }
            // A second mailbox, and a Focus that leaves only the first.
            if new == "focus", let at = CommandLine.arguments.firstIndex(of: "-gmAccount"), let first = store.allAccounts.first {
                await store.accountTest(jmap: CommandLine.arguments[at + 1], user: "anna@home.test", password: "made-up")
                print("FOCUS before", store.shownAccounts.map(\.email))
                FocusView.apply(mailboxes: [first.id], calendars: nil)
                print("FOCUS after", store.shownAccounts.map(\.email))
            }
        }
        // `-gmStay`: only the open letter, nothing is changed after that.
        if ProcessInfo.processInfo.arguments.contains("-gmStay") { print("stays"); try? await Task.sleep(for: .seconds(600)) }
        try? await Task.sleep(for: .seconds(2))
        let drag = UserDefaults.standard.integer(forKey: "gmSidebar")
        if drag > 0 {
            (window.contentView?.subviews.first { !$0.isHidden && $0.subviews.first?.subviews.first is NSSplitView }?.subviews.first?.subviews.first as? NSSplitView)?
                .setPosition(CGFloat(drag), ofDividerAt: 0)
            try? await Task.sleep(for: .milliseconds(500))
        }
        if let words = UserDefaults.standard.string(forKey: "gmSearchTest") { await search(words, in: window); exit(0) }
        var worst: [String: [Double]] = [:]
        for round in 0..<3 {
            for section in ["calendar", "reminders", "calendar", "mail"] {
                let start = CACurrentMediaTime()
                press(window, section)
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    let once = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 10_000_000) { _, _ in c.resume() }
                    CFRunLoopAddObserver(CFRunLoopGetMain(), once, .commonModes)
                }
                let held = (CACurrentMediaTime() - start) * 1000
                var last = CACurrentMediaTime(), stop = 0.0
                let timer = Timer(timeInterval: 1.0 / 240, repeats: true) { _ in
                    let now = CACurrentMediaTime(); stop = max(stop, (now - last) * 1000); last = now
                }
                RunLoop.main.add(timer, forMode: .common)
                try? await Task.sleep(for: .milliseconds(1000))
                timer.invalidate()
                print(String(format: "round %d -> %@: movement begins %.0f ms, over %.0f ms, quiet after %.0f ms, longest stop after %.0f ms, toolbar %d", round, section, (SectionSlide.lastStart - start) * 1000, (SectionSlide.lastEnd - start) * 1000, held, stop, window.toolbar?.items.count ?? -1))
                worst[section, default: []].append(max(held, stop))
                if round == 1 {
                    // Where each button of the toolbar really stands in the window.
                    func viewers(_ v: NSView) -> [NSView] { String(describing: type(of: v)).contains("ToolbarItemViewer") ? [v] : v.subviews.flatMap(viewers) }
                    let all = (window.contentView?.superview).map(viewers) ?? []
                    print("BAR", section, all.map { "\(Int($0.convert($0.bounds, to: nil).minX))+\(Int($0.bounds.width))" }.joined(separator: " "))
                    for i in window.toolbar?.items ?? [] {
                        if let t = i as? NSTrackingSeparatorToolbarItem {
                            print("SEP", section, t.dividerIndex, "split at", t.splitView.convert(t.splitView.bounds, to: nil).minX, "panes", t.splitView.subviews.count, "shown", i.isVisible)
                        }
                    }
                }
                if shots && round == 1 { shoot(window, section) }
            }
        }
        func texts(_ v: NSView) -> [String] { ((v as? NSTextField).map { [$0.stringValue] } ?? []) + v.subviews.flatMap(texts) }
        // Many changes, also quicker than a movement: the toolbar has to come out the same every time.
        func layout(_ note: String) {
            let tops = window.contentView?.subviews.map { "\(Int($0.frame.minY))/\(Int($0.frame.height))\($0.isHidden ? "h" : "")" } ?? []
            let split = window.contentView?.subviews.first { !$0.isHidden && $0.subviews.first?.subviews.first is NSSplitView }?.subviews.first?.subviews.first as? NSSplitView
            let all = (window.toolbar?.items ?? []).map { i in
                if let t = i as? NSTrackingSeparatorToolbarItem { return "|\(t.dividerIndex)\(t.splitView === split ? "" : "WRONG")" }
                return i.label.isEmpty ? String(i.itemIdentifier.rawValue.suffix(12)) : i.label
            }
            func viewers(_ v: NSView) -> [NSView] { String(describing: type(of: v)).contains("ToolbarItemViewer") ? [v] : v.subviews.flatMap(viewers) }
            let at = ((window.contentView?.superview).map(viewers) ?? []).filter { !$0.isHiddenOrHasHiddenAncestor }.map { Int($0.convert($0.bounds, to: nil).minX) }.sorted()
            print("ORDER", note, all.joined(separator: ","), "AT", at, tops, "columns", split?.arrangedSubviews.map { Int($0.frame.width) } ?? [], "first texts", split.map { texts($0).prefix(3) } ?? [])
        }
        layout("mail")
        for (i, to) in ["reminders", "mail", "calendar", "reminders", "mail", "calendar", "mail", "reminders", "calendar", "mail"].enumerated() {
            press(window, to)
            try? await Task.sleep(for: .milliseconds(i < 5 ? 1000 : [120, 250, 420, 60, 1200][i - 5]))
            if i < 5 || i == 9 { layout("\(i) \(to)") }
            if i == 9, shots { shoot(window, "last") }
        }
        // Folded away in one section, the sidebar is away in all of them.
        MacSidebar.shared.folded = true
        for to in ["calendar", "reminders", "mail"] {
            press(window, to)
            try? await Task.sleep(for: .milliseconds(1000))
            layout("folded \(to)")
            if shots { shoot(window, "folded-\(to)") }
        }
        func tree(_ v: NSView, _ d: Int) {
            guard d < 5 else { return }
            print("VIEW", String(repeating: "  ", count: d), String(describing: type(of: v)).prefix(90), v.frame, "alpha", v.alphaValue, "layer", v.layer?.opacity ?? -1, v.isHidden)
            v.subviews.forEach { tree($0, d + 1) }
        }
        window.contentView?.subviews.forEach { print("TOP", String(describing: type(of: $0)).prefix(90), $0.frame, $0.isHidden, $0.subviews.count) }
        if let c = window.contentView { tree(c, 0) }
        print("menu: displayMode \(window.toolbar?.displayMode.rawValue ?? 99) customization \(window.toolbar?.allowsUserCustomization ?? false) \(window.toolbar?.allowsDisplayModeCustomization ?? false)")
        func words(_ v: NSView) -> [String] { ((v as? NSTextField).map { [$0.stringValue] } ?? (v as? NSButton).map { ["[" + $0.title + "]"] } ?? []) + v.subviews.flatMap(words) }
        for w in NSApp.windows where w !== window { print("window says:", w.contentView.map(words) ?? []) }
        print("own windows:", NSApp.windows.filter { $0 !== window }.map { "\(type(of: $0)) \($0.isVisible) \($0.frame.size) mode \($0.toolbar?.displayMode.rawValue ?? 99) menu \($0.toolbar?.allowsDisplayModeCustomization ?? false)" })
        print("items: \(window.toolbar?.items.map(\.itemIdentifier.rawValue) ?? [])")
        exit(0)
    }

    /// `-gmSearchTest <words>`: the shared search, its keys, the menu bar, and the calendar with past events.
    @MainActor private static func search(_ words: String, in window: NSWindow) async {
        func menu(_ m: NSMenu?, _ path: String) {
            for i in m?.items ?? [] where !i.isSeparatorItem {
                if i.submenu != nil { menu(i.submenu, path + i.title + " > ") } else { print("MENU", path + i.title, i.keyEquivalentModifierMask.rawValue, i.keyEquivalent) }
            }
        }
        menu(NSApp.mainMenu, "")
        for (keys, taken) in [(SearchKeys.standard, false), ("n|45|1048576", true), (",|43|1048576", true), ("k|40|1572864", false), ("q|12|1048576", true)] {
            let k = SearchKeys(keys)
            print(k?.stored == keys && k?.taken == taken ? "ok  " : "FAIL", "keys", k?.shown ?? "nil")
        }
        for (chars, code, flags, want) in [("л", 40, NSEvent.ModifierFlags.command, "⌘K"), ("k", 40, [], "nil"), (" ", 49, [.option], "⌥␣"), ("\u{F708}", 96, [], "F5")] as [(String, UInt16, NSEvent.ModifierFlags, String)] {
            let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                     characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)
            let got = e.flatMap { SearchKeys($0) }?.shown ?? "nil"
            print(got == want ? "ok  " : "FAIL", "pressed", chars, got)
        }
        let settings = NSWindow(contentRect: NSRect(x: -9000, y: 0, width: 620, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        settings.contentView = NSHostingView(rootView: Form { SharedSearchSettings() }.formStyle(.grouped).frame(width: 620, height: 300))
        settings.orderFrontRegardless()
        let panel = SharedSearch.shared.debugPanel(words)
        panel.hidesOnDeactivate = false
        panel.setFrameOrigin(NSPoint(x: -9000, y: 200))
        panel.orderFrontRegardless()
        try? await Task.sleep(for: .seconds(2))
        func out(_ view: NSView?, _ label: String) {
            guard let view, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) { print("PNG \(label) \(png.base64EncodedString())") }
        }
        out(settings.contentView, "s-settings"); out(panel.contentView, "s-panel")
        // The keys go to the panel alone, not to the system: the person's own keyboard stays theirs.
        func key(_ code: UInt16, _ chars: String) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                            context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) { panel.sendEvent(e) }
            }
        }
        func field(_ v: NSView) -> NSTextField? { (v as? NSTextField) ?? v.subviews.lazy.compactMap(field).first }
        print("field takes the keys:", panel.makeFirstResponder(panel.contentView.flatMap(field)), panel.firstResponder.map { "\(type(of: $0))" } ?? "-")
        for (code, chars) in [(125, "\u{F701}"), (125, "\u{F701}"), (126, "\u{F700}"), (53, "\u{1B}")] as [(UInt16, String)] {
            key(code, chars)
            try? await Task.sleep(for: .milliseconds(250))
        }
        let store = MailStore.shared
        for i in 0..<12 {
            store.selectedMessage = nil
            SharedSearch.debugOpen(i)
            try? await Task.sleep(for: .milliseconds(900))
            print("NOW", i, UserDefaults.standard.string(forKey: "desktopSection") ?? "-", "letter", store.selectedMessage?.subject ?? "-", "picked", MacCalState.shared.picked ?? "-", "day", MacCalState.shared.selected, "reminder", RemindersStore.shared.pendingOpen ?? "-", "box", store.selectedMailbox ?? "-")
            if let s = UserDefaults.standard.string(forKey: "desktopSection"), s != "mail" { shoot(window, "s-\(s)") }
        }
        UserDefaults.standard.set("calendar", forKey: "desktopSection")
        for level in ["month", "week"] {
            UserDefaults.standard.set(level, forKey: "macCalendarLevel")
            MacCalState.shared.go(to: .now)
            MacCalState.shared.picked = nil
            try? await Task.sleep(for: .seconds(1.2))
            shoot(window, "s-\(level)")
        }
        UserDefaults.standard.set("reminders", forKey: "desktopSection")
        MacReminderSearch.shared.text = words
        try? await Task.sleep(for: .seconds(1.2))
        shoot(window, "s-found")
        MacReminderSearch.shared.text = ""
    }

    /// Clicks the segment of the switch, as the person does.
    @MainActor private static func press(_ window: NSWindow, _ section: String) {
        func find(_ v: NSView) -> MacStrip.Switch? { (v as? MacStrip.Switch) ?? v.subviews.lazy.compactMap(find).first }
        guard let c = window.contentView?.superview.flatMap(find),
              let i = (0..<c.segmentCount).first(where: { c.label(forSegment: $0) == TabBarLayout.title[section] }) else {
            print("no switch, set instead")
            UserDefaults.standard.set(section, forKey: "desktopSection")
            return
        }
        c.selectedSegment = i
        c.sendAction(c.action, to: c.target)
    }

    /// By its layers: what `cacheDisplay` leaves white stands here, the glass does not.
    /// Windows of this app alone, one over the other, as the screen shows them: glass and all. Nothing of other apps.
    @MainActor static func together(_ windows: [NSWindow], _ name: String) {
        typealias Shot = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?
        guard let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImageFromArray") else { print("KEYS no shot"); return }
        var ids = windows.map { UnsafeRawPointer(bitPattern: UInt($0.windowNumber)) }
        guard let list = CFArrayCreate(nil, &ids, ids.count, nil), let image = unsafeBitCast(f, to: Shot.self)(.null, list, 0)?.takeRetainedValue(),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { print("KEYS no picture"); return }
        print("PNG \(name) \(png.base64EncodedString())")
    }

    @MainActor static func draw(_ window: NSWindow, _ name: String) {
        guard let view = window.contentView, let layer = view.layer else { return }
        let size = view.bounds.size
        guard let c = CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        c.setFillColor(window.effectiveAppearance.name == .aqua ? .white : CGColor(gray: 0.12, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: size.width * 2, height: size.height * 2))
        c.scaleBy(x: 2, y: 2)
        if layer.isGeometryFlipped { c.translateBy(x: 0, y: size.height); c.scaleBy(x: 1, y: -1) }
        layer.render(in: c)
        if let image = c.makeImage(), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { print("PNG \(name) \(png.base64EncodedString())") }
    }

    @MainActor static func shoot(_ window: NSWindow, _ name: String) {
        func out(_ view: NSView, _ label: String) {
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) { print("PNG \(label) \(png.base64EncodedString())") }
        }
        guard let frame = window.contentView?.superview else { return }
        out(frame, name)
        // The sidebar's glass hides what is on it in a picture of the window.
        let columns = window.contentView?.subviews.first { !$0.isHidden && $0.subviews.first?.subviews.first is NSSplitView }?.subviews.first?.subviews.first as? NSSplitView
        func scrolls(_ v: NSView) -> [NSScrollView] { (v as? NSScrollView).map { [$0] } ?? v.subviews.flatMap(scrolls) }
        if let bar = columns?.arrangedSubviews.first, let list = scrolls(bar).first?.documentView { out(list, "\(name)-side") }
        func tables(_ v: NSView) -> [NSTableView] { (v as? NSTableView).map { [$0] } ?? v.subviews.flatMap(tables) }
        for (i, t) in tables(frame).enumerated() where t.visibleRect.width > 0 {
            print("table \(name) \(i): x \(t.convert(t.bounds, to: nil).minX) width \(t.bounds.width) rows \(t.numberOfRows) hidden \(t.isHiddenOrHasHiddenAncestor)")
            if t.bounds.width < 340 { out(t, "\(name)-table\(i)") }
        }
    }
}

/// Changes in a row on one event against a made-up calendar server on this Mac (`-gmDavTest`,
/// `-gmDavURL http://127.0.0.1:port`), in a test copy only: the page keeps the event as it was opened.
@MainActor
enum DebugDav {
    static func run() async {
        let url = UserDefaults.standard.string(forKey: "gmDavURL") ?? ""
        guard Bundle.main.bundleIdentifier?.hasPrefix("com.example.") == true, url.hasPrefix("http://127.0.0.1:"),
              let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { print("not a test copy"); return }
        try? await Task.sleep(for: .seconds(2))
        var db: OpaquePointer?
        sqlite3_open(dir.appendingPathComponent("gryonixMail/mail.sqlite").path, &db)
        let q = "DELETE FROM accounts; INSERT INTO accounts (id,email,display_name,imap_host,imap_port,smtp_host,smtp_port,login,added_at,jmap_url,use_calendar,use_mail) VALUES ('dav','me@example.com','Dav','127.0.0.1',1,'127.0.0.1',1,'me',1,'\(url)',1,0)"
        if sqlite3_exec(db, q, nil, nil, nil) != SQLITE_OK { print(String(cString: sqlite3_errmsg(db))) }
        sqlite3_close(db)
        let mail = MailStore.shared, model = CalendarStore.shared
        await mail.start()
        mail.engine.unlock(accountId: "dav", password: "secret")
        func seen() async -> CalEvent? { await model.debugRead(2026).first { $0.remote?.accountID == "dav" } }
        func server(_ path: String) async -> String {
            guard let u = URL(string: url + path), let (d, _) = try? await URLSession.shared.data(from: u) else { return "?" }
            return String(decoding: d, as: UTF8.self)
        }
        func say(_ what: String, _ ok: Bool, _ more: String = "") { print(ok ? "ok  " : "FAIL", what, more) }
        do { print("calendars", try await mail.engine.calendarSyncCalendars(accountId: "dav").map(\.name)) } catch { print("sync", error) }
        guard let page = await seen() else { print("FAIL the event was not read"); return }

        // The old way: the second change names the version of the opened page.
        var plain = EventDraft(remote: page); plain.alert = .m5
        let first = await model.debugWrite(plain)
        plain.alert = .m15
        let second = await model.debugWrite(plain)
        say("without the fix the second change is refused", first == nil && second != nil, second ?? "")

        guard let opened = await seen() else { print("FAIL read"); return }
        let a = await model.change(opened) { $0.alert = .m15 }
        let b = await model.change(opened) { $0.alert = .m30 }
        say("two alerts one after the other", a == nil && b == nil, "\(a ?? "") \(b ?? "")")
        async let c = model.change(opened) { $0.alert = .h1 }
        async let d = model.change(opened) { $0.showsFree = true }
        async let e = model.change(opened) { $0.travelMinutes = 15 }
        let all = await [c, d, e]
        var file = await server("/file")
        say("three quick changes at once, all kept", all.allSatisfy { $0 == nil } && file.contains("TRIGGER:-PT60M") && file.contains("TRANSPARENT") && file.contains("TRAVEL"), file.split(whereSeparator: \.isNewline).filter { $0.contains("TR") }.joined(separator: " | "))
        let shown = EventDraft(remote: model.current(opened))
        say("the page shows what was chosen", shown.alert == .h1 && shown.travelMinutes == 15)

        _ = await server("/elsewhere")
        let f = await model.change(opened) { $0.alert = .m5 }
        file = await server("/file")
        say("changed elsewhere: the alert is put on the new version", f == nil && file.contains("moved hall") && file.contains("TRIGGER:-PT5M"), f ?? "")

        guard let again = await seen() else { print("FAIL read"); return }
        _ = await server("/elsewhere")
        var whole = EventDraft(remote: again); whole.title = "Overwritten"
        let g = await model.saveRemote(whole, futures: false)
        file = await server("/file")
        say("a whole edit over a foreign change is still refused", g != nil && !file.contains("Overwritten"), g ?? "")

        guard let last = await seen() else { print("FAIL read"); return }
        let h = await model.change(last) { $0.alert = .m15 }
        model.deleteRemote(last, futures: false)
        for _ in 0..<20 where await server("/file") != "gone" { try? await Task.sleep(for: .milliseconds(250)) }
        say("deleted from the page after a change", await server("/file") == "gone" && h == nil, h ?? "")
    }
}

/// A test copy never asks the person for contacts, calendars, reminders or notifications, and reads none of
/// them: every question of the app is answered "denied" before it reaches the system.
/// Called before anything else of the app runs.
enum TestCopy {
    static func keepQuiet() {
        guard isTestCopy else { return }
        // Outside the sandbox the copy reaches for the person's own folders, and macOS asks about each
        // (2026-12-23): such a copy does not run at all.
        #if os(macOS)
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] == nil { print("QUIET no sandbox"); exit(4) }
        #endif
        let missing = SystemQuestions.denyAll()
        // Without all of them the copy could still ask: then it does not run at all.
        if !missing.isEmpty { print("QUIET missing", missing); exit(4) }
        if ProcessInfo.processInfo.arguments.contains("-gmQuietCheck") {
            print("QUIET contacts", CNContactStore.authorizationStatus(for: .contacts).rawValue, "events", EKEventStore.authorizationStatus(for: .event).rawValue,
                  "reminders", EKEventStore.authorizationStatus(for: .reminder).rawValue)
            exit(0)
        }
    }
}

// A test copy (bundle id com.example.*) never touches the keychain: the entries carry the same names
// as the person's own app has, and macOS would ask the person about each. These stand in front of the
// Security framework's functions for the whole app, in debug builds only.
private let isTestCopy = Bundle.main.bundleIdentifier?.hasPrefix("com.example.") == true

func SecItemCopyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    isTestCopy ? errSecItemNotFound : Security.SecItemCopyMatching(query, result)
}
func SecItemAdd(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    isTestCopy ? errSecSuccess : Security.SecItemAdd(attributes, result)
}
func SecItemUpdate(_ query: CFDictionary, _ changes: CFDictionary) -> OSStatus {
    isTestCopy ? errSecSuccess : Security.SecItemUpdate(query, changes)
}
@discardableResult func SecItemDelete(_ query: CFDictionary) -> OSStatus {
    isTestCopy ? errSecSuccess : Security.SecItemDelete(query)
}
#endif
