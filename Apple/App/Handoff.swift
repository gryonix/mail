import AppIntents
import SwiftUI

/// Handoff: what is open here (a letter, a letter being written, a day, an event, a note, a list of reminders, a
/// person) can be picked up on another of the person's devices: the Mac's Dock, the iPhone's App Switcher.
/// The payload names things by what is the same on every device: the address of the mailbox (its id differs per
/// device) and the letter's Message-ID (its UID does too), an event by its title and its start.
enum Handoff {
    static let message = "com.skaymer.gryonixmail.message"
    static let compose = "com.skaymer.gryonixmail.compose"
    static let calendar = "com.skaymer.gryonixmail.calendar"
    /// A section, with a note, a list or a person in it.
    static let place = "com.skaymer.gryonixmail.place"
    static let types = [message, compose, calendar, place]

    /// Handoff carries about 4 KB; a long draft is cut to what fits.
    static let bodyLimit = 2_500

    /// Set in the iOS Settings app ("Handoff"); on unless switched off.
    static var isOn: Bool { UserDefaults.standard.object(forKey: "handoffOn") as? Bool ?? true }

    static func messageInfo(_ m: MessageHeader, accountEmail: String) -> [String: Any] {
        ["accountEmail": accountEmail, "account": m.accountId, "mailbox": m.mailbox, "uid": NSNumber(value: m.uid),
         "mid": m.messageId, "subj": String(m.subject.prefix(200))]
    }

    static func composeInfo(to: String, cc: String, subject: String, body: String) -> [String: Any] {
        ["to": String(to.prefix(600)), "cc": String(cc.prefix(600)), "subject": String(subject.prefix(300)), "body": String(body.prefix(bodyLimit))]
    }
}

// MARK: - What is open here

/// Says which of the open pages is offered: the last one that came up, and the one under it once that is closed.
/// Left to SwiftUI, a tab that stays alive behind the others went on offering its own page.
@MainActor
final class HandoffDesk {
    static let shared = HandoffDesk()
    private var pages: [(id: UUID, activity: NSUserActivity)] = []

    private init() {
        #if os(macOS)
        let front = NSApplication.didBecomeActiveNotification
        #else
        let front = UIApplication.didBecomeActiveNotification
        #endif
        // Another app was in front and offered its own page: ours is offered again.
        NotificationCenter.default.addObserver(forName: front, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { HandoffDesk.shared.pages.last?.activity.becomeCurrent() }
        }
    }

    func show(_ id: UUID, type: String, title: String, info: [String: Any], entity: EntityIdentifier?) {
        guard Handoff.isOn else { return hide(id) }
        let known = pages.firstIndex { $0.id == id }
        let activity = known.map { pages[$0].activity } ?? NSUserActivity(activityType: type)
        activity.title = title
        activity.isEligibleForHandoff = true
        activity.isEligibleForSearch = false
        activity.userInfo = info
        activity.requiredUserInfoKeys = Set(info.keys)
        if #available(iOS 18.2, *) { activity.appEntityIdentifier = entity }
        activity.needsSave = true
        if known == nil {
            pages.append((id, activity))
            activity.becomeCurrent()
        }
    }

    #if DEBUG
    /// What another device would be given: only the values named as required are sure to arrive.
    var offered: [String: Any]? {
        guard let a = pages.last?.activity, let keys = a.requiredUserInfoKeys else { return nil }
        return ["type": a.activityType, "info": (a.userInfo ?? [:]).filter { ($0.key as? String).map(keys.contains) == true }]
    }
    #endif

    func hide(_ id: UUID) {
        guard let at = pages.firstIndex(where: { $0.id == id }) else { return }
        let was = pages.remove(at: at), onTop = at == pages.count
        was.activity.invalidate()
        if onTop { pages.last?.activity.becomeCurrent() }
    }
}

private struct HandoffPage: ViewModifier {
    let type: String, title: String
    /// Changes with what is offered.
    let key: String
    let info: () -> [String: Any]
    /// The same thing as Siri knows it.
    let entity: () -> EntityIdentifier?
    @State private var id = UUID()
    @AppStorage("handoffOn") private var on = true
    #if os(macOS)
    /// The sections behind the shown one stay built.
    @Environment(\.sectionShown) private var shown
    #else
    private let shown = true
    #endif

    func body(content: Content) -> some View {
        content
            .onScreen(shown ? entity() : nil)
            .onAppear { if shown { tell() } }
            .onChange(of: key) { if shown { tell() } }
            .onChange(of: on) { if shown { tell() } }
            .onChange(of: shown) { if shown { tell() } else { HandoffDesk.shared.hide(id) } }
            .onDisappear { HandoffDesk.shared.hide(id) }
    }

    private func tell() { HandoffDesk.shared.show(id, type: type, title: title, info: info(), entity: entity()) }
}

extension View {
    /// The letter on screen can be continued on another device.
    func handoff(message m: MessageHeader) -> some View {
        modifier(HandoffPage(type: Handoff.message, title: m.subject, key: m.key) {
            Handoff.messageInfo(m, accountEmail: MailStore.shared.accounts.first { $0.id == m.accountId }?.email ?? "")
        } entity: { SiriScreen.letter(m) })
    }

    /// The letter being written can be continued on another device.
    func handoffCompose(to: String, cc: String, subject: String, text: String) -> some View {
        modifier(HandoffPage(type: Handoff.compose, title: subject.isEmpty ? String(localized: "Новое письмо") : subject, key: [to, cc, subject, String(text.prefix(Handoff.bodyLimit))].joined(separator: "\n")) {
            Handoff.composeInfo(to: to, cc: cc, subject: subject, body: text)
        } entity: { nil })
    }

    /// The day on screen in the calendar can be continued on another device.
    func handoff(day: Date) -> some View {
        modifier(HandoffPage(type: Handoff.calendar, title: String(localized: "Календарь"), key: "\(day.timeIntervalSince1970)") {
            ["day": day.timeIntervalSince1970]
        } entity: { nil })
    }

    /// The event whose page is open.
    func handoff(event e: CalEvent) -> some View {
        modifier(HandoffPage(type: Handoff.calendar, title: e.title, key: "\(e.title)|\(e.start.timeIntervalSince1970)") {
            ["day": e.start.timeIntervalSince1970, "event": String(e.title.prefix(300))]
        } entity: { SiriScreen.event(e) })
    }

    /// A section, or a note, a list or a person in it. `name` finds it where it has another id; it is not shown.
    func handoff(section: String, title: String, id: String = "", name: String = "") -> some View {
        modifier(HandoffPage(type: Handoff.place, title: title, key: "\(section)|\(id)|\(name)") {
            ["section": section, "id": id, "name": String(name.prefix(200))]
        } entity: {
            switch section {
            case "notes": SiriScreen.note(id)
            case "contacts": SiriScreen.person(id)
            // A smart list is none of the person's own.
            case "reminders": SmartList(rawValue: id) == nil ? SiriScreen.reminders(id) : nil
            default: nil
            }
        })
    }
}

// MARK: - What another device handed over

@MainActor
enum HandoffArrival {
    /// On the Mac the system tells both the window and the app.
    private static var last: (key: String, at: Date)?

    static func take(_ activity: NSUserActivity) {
        guard Handoff.isOn, Handoff.types.contains(activity.activityType), let info = activity.userInfo else { return }
        let type = activity.activityType
        let key = type + info.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "|")
        if let last, last.key == key, last.at.timeIntervalSinceNow > -3 { return }
        last = (key, .now)
        DebugLog.write("handoff: \(type) keys=\(info.keys.map { "\($0)" }.sorted())")
        nonisolated(unsafe) let said = info
        Task { @MainActor in
            // It may be what the app was started for: the mailboxes are not read yet, and without them no letter is found.
            for _ in 0..<200 where !MailStore.shared.hasStarted { try? await Task.sleep(for: .milliseconds(50)) }
            await open(type, said)
        }
    }

    private static func open(_ type: String, _ info: [AnyHashable: Any]) async {
        let store = MailStore.shared
        func text(_ k: String) -> String { info[k] as? String ?? "" }
        switch type {
        case Handoff.message: await store.openHandoff(info)
        case Handoff.compose:
            func list(_ k: String) -> [String] {
                text(k).split(whereSeparator: { ",;".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
            store.composeHandoff(to: list("to"), cc: list("cc"), subject: text("subject"), body: text("body"))
        case Handoff.calendar:
            guard let t = info["day"] as? Double else { return }
            let calendar = CalendarStore.shared, start = Date(timeIntervalSince1970: t), title = text("event")
            calendar.requestedDay = start
            store.requestedTab = "calendar"
            guard !title.isEmpty else { return }
            await calendar.ensure(around: Calendar.current.component(.year, from: start))
            for _ in 0..<40 {
                if let e = calendar.days[Calendar.current.startOfDay(for: start)]?.first(where: { $0.title.hasPrefix(title) && abs($0.start.timeIntervalSince(start)) < 1 }) {
                    calendar.pendingEventID = "\(e.eventID)|\(Int(e.start.timeIntervalSince1970))"
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        case Handoff.place:
            let id = text("id"), name = text("name")
            switch text("section") {
            case "notes":
                if !id.isEmpty { NotesStore.shared.pendingOpen = id }
                store.requestedTab = "notes"
            case "reminders":
                let model = RemindersStore.shared
                store.requestedTab = "reminders"
                if let smart = SmartList(rawValue: id) { model.wish = .show(smart); return }
                guard !id.isEmpty else { return }
                for _ in 0..<50 where !model.loaded { try? await Task.sleep(for: .milliseconds(100)) }
                if let list = model.list(id) ?? model.lists.first(where: { $0.title == name }) { model.wish = .list(list.id) }
            case "contacts":
                let people = PeopleStore.shared
                store.requestedTab = "contacts"
                guard !id.isEmpty else { return }
                for _ in 0..<50 where !people.loaded { try? await Task.sleep(for: .milliseconds(100)) }
                if let who = people.person(id) ?? people.people.first(where: { !name.isEmpty && $0.handoffName == name }) { people.pendingOpen = who.id }
            default: break
            }
        default: break
        }
    }
}

extension View {
    /// Picks up what another device handed over.
    func continuesHandoff() -> some View {
        self
            .onContinueUserActivity(Handoff.message) { HandoffArrival.take($0) }
            .onContinueUserActivity(Handoff.compose) { HandoffArrival.take($0) }
            .onContinueUserActivity(Handoff.calendar) { HandoffArrival.take($0) }
            .onContinueUserActivity(Handoff.place) { HandoffArrival.take($0) }
    }
}

extension PersonItem {
    /// The same person where the card has another id.
    var handoffName: String { [given, family, company].joined(separator: "|") }
}

extension MailStore {
    /// The letter another device showed: from this device's own store, by its Message-ID, else from the server.
    func openHandoff(_ said: [AnyHashable: Any]) async {
        var info = said
        let email = (info["accountEmail"] as? String)?.lowercased() ?? ""
        // The mailbox is the same one by its address, not by its id on this device.
        guard let mine = accounts.first(where: { $0.email.lowercased() == email }) else {
            DebugLog.write("handoff: this mailbox is not here")
            requestedTab = "mail"
            if let mid = info["mid"] as? String, !mid.isEmpty { await openLetter(messageID: mid) }
            return
        }
        info["account"] = mine.id
        let mid = info["mid"] as? String ?? "", box = knownMailbox(info["mailbox"] as? String ?? "", of: mine.id)
        // The newest letters of that very mailbox first: a letter can lie in several.
        let target = NotificationTarget(account: mine.id, mailbox: box, messageID: mid.isEmpty ? nil : mid)
        if !mid.isEmpty, let here = letterHere(target) { return await place(here, asked: .now) }
        guard !mid.isEmpty else { return NotificationRouter.open(info) }
        requestedTab = "mail"
        await openLetter(messageID: mid)
    }

    /// A letter that was being written on another device.
    func composeHandoff(to: [String], cc: [String], subject: String, body: String) {
        composeAccountID = defaultSendAccountID
        composing = ComposeRequest(message: OutgoingMessage(
            to: to, cc: cc, bcc: [], subject: subject, bodyText: body,
            attachments: [], inReplyTo: "", references: "", quotePlain: "", quotedHtml: "", linkCardsHtml: ""))
    }
}
