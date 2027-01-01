import Foundation
#if os(iOS)
import ActivityKit
import UIKit
import UserNotifications
#endif

/// Which calendars put their events on the Dynamic Island, and how long before an event it begins.
/// The master switch is in the iOS Settings app (Calendar ▸ Dynamic Island); this is the choice per
/// calendar, made on the calendar's own page.
enum CalendarIsland {
    static let masterKey = "liveIslandEnabled"
    private static let onKey = "calendarIslandOn"
    private static let leadKey = "calendarIslandLead"
    private static let duringOffKey = "calendarIslandDuringOff"
    /// Minutes before the start the island may begin at.
    static let leads = [5, 10, 15, 30, 60, 120]
    static let defaultLead = 10

    static var master: Bool { UserDefaults.standard.object(forKey: masterKey) as? Bool ?? true }

    static func isOn(_ id: String) -> Bool { (UserDefaults.standard.stringArray(forKey: onKey) ?? []).contains(id) }

    static func set(_ id: String, on: Bool) {
        var now = Set(UserDefaults.standard.stringArray(forKey: onKey) ?? [])
        if on { now.insert(id) } else { now.remove(id) }
        UserDefaults.standard.set(Array(now).sorted(), forKey: onKey)
    }

    /// Whether the island stays while the event itself goes on (on unless the person turned it off).
    static func during(_ id: String) -> Bool { !(UserDefaults.standard.stringArray(forKey: duringOffKey) ?? []).contains(id) }

    static func setDuring(_ id: String, on: Bool) {
        var now = Set(UserDefaults.standard.stringArray(forKey: duringOffKey) ?? [])
        if on { now.remove(id) } else { now.insert(id) }
        UserDefaults.standard.set(Array(now).sorted(), forKey: duringOffKey)
    }

    static func lead(_ id: String) -> Int {
        let saved = (UserDefaults.standard.dictionary(forKey: leadKey) as? [String: Int])?[id]
        return saved.flatMap { leads.contains($0) ? $0 : nil } ?? defaultLead
    }

    static func setLead(_ id: String, minutes: Int) {
        var all = (UserDefaults.standard.dictionary(forKey: leadKey) as? [String: Int]) ?? [:]
        all[id] = minutes
        UserDefaults.standard.set(all, forKey: leadKey)
    }

    /// The master switch, from here (the calendars' list, the island's own page, Shortcuts); the iOS
    /// Settings app has the same one, which the app reads when it comes back.
    static func setMaster(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: masterKey)
        #if os(iOS)
        Task { @MainActor in
            if on {
                await CalendarStore.shared.start()
                LiveEvents.scheduleSync(after: .seconds(1))
            } else {
                await LiveEvents.forgetAll()
            }
        }
        #endif
    }

    /// Whether any calendar asks for the island at all.
    static var anyOn: Bool { master && !(UserDefaults.standard.stringArray(forKey: onKey) ?? []).isEmpty }
}

#if os(iOS)
/// The Dynamic Island for the events of the calendars that asked for it.
///
/// Two ways in. While the app runs it starts the activity itself when an event comes within its
/// lead time. When it does not run, the push relay starts it (Apple's push-to-start): the app keeps
/// the relay told which events are coming (`sync`), and the relay's start and end pushes do the
/// rest. Between start and end the island counts by itself, no pushes needed.
@MainActor
enum LiveEvents {
    private static let installKey = "liveInstallID"
    private static let startTokenKey = "liveStartToken"
    private static let sentKey = "liveSentDigest"
    private static var listening = false
    private static var task: Task<Void, Never>?

    /// A random id for this install: the relay's name for the phone. (Not the push token of the phone:
    /// the relay starts activities with the push-to-start token, and needs no other.)
    static var installID: String {
        if let id = UserDefaults.standard.string(forKey: installKey) { return id }
        let id = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        UserDefaults.standard.set(id, forKey: installKey)
        return id
    }

    private static var startToken: String { UserDefaults.standard.string(forKey: startTokenKey) ?? "" }

    private static let mailStartTokenKey = "liveMailStartToken"
    private static var mailStartToken: String { UserDefaults.standard.string(forKey: mailStartTokenKey) ?? "" }

    /// The mailboxes that may put new mail on the island: asked for, pushed to by the relay and at a
    /// level where the relay reads the headers (the island shows who wrote and the subject).
    /// One a Focus has put out of sight is not among them: its letters come as ordinary notices, which that
    /// Focus keeps silent. An island would show them whatever the Focus says.
    static var mailAccounts: [String] {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return [] }
        return MailIsland.accounts.filter {
            guard FocusView.shared.shows(mailbox: $0) else { return false }
            let d = Delivery.get($0)
            // The island's words go through Apple in the open and are written by whoever pushes: only an own server may.
            return PushRelay.hasServer && d.push && (d.detail == .sender || d.detail == .full)
        }.sorted()
    }

    private static let placeKey = "islandAppPlace"
    /// The app was updated since it last ran, and what the update took off is not back yet.
    private static var updated = false

    /// The islands of the version before: none of them counts.
    private static var takenOff: Set<String> = []
    private static var islands: [Activity<CalendarEventAttributes>] {
        Activity<CalendarEventAttributes>.activities.filter { !takenOff.contains($0.id) }
    }

    /// The events whose island is up.
    private static var standing: Set<String> {
        Set(islands
            .filter { [.active, .stale].contains($0.activityState) }.map(\.attributes.eventID))
    }

    /// Listens for the phone's push-to-start token and for activities (also the ones the relay began),
    /// once. Called when the app comes up.
    static func activate() {
        if !listening {
            // Every installation has a place of its own: another one than last time is an update.
            updated = UserDefaults.standard.string(forKey: placeKey) != Bundle.main.bundlePath
            UserDefaults.standard.set(Bundle.main.bundlePath, forKey: placeKey)
            if updated {
                // iOS takes these off, but still lists them for a second or two, as if they were there.
                for a in Activity<CalendarEventAttributes>.activities {
                    takenOff.insert(a.id)
                    Task { await a.end(nil, dismissalPolicy: .immediate) }
                }
            }
        }
        endFinished()
        SnoozeDesk.shared.takePresses()
        guard !listening else { return }
        listening = true
        if #available(iOS 17.2, *) {
            Task {
                for await data in Activity<CalendarEventAttributes>.pushToStartTokenUpdates {
                    let hex = data.map { String(format: "%02x", $0) }.joined()
                    if hex != startToken {
                        UserDefaults.standard.set(hex, forKey: startTokenKey)
                        scheduleSync(after: .seconds(1))
                    }
                }
            }
        }
        for activity in islands { watch(activity) }
        // An update of the app takes off every island that is up and starts the app in the background: the
        // relay is told to begin it again.
        if updated {
            DebugLog.write("island: the app is a new one, the relay is told anew")
            scheduleSync(after: .milliseconds(200))
        }
        Task {
            for await activity in Activity<CalendarEventAttributes>.activityUpdates { watch(activity) }
        }
        // New mail on the island: its own kind of activity, its own start token.
        if #available(iOS 17.2, *) {
            Task {
                for await data in Activity<MailIslandAttributes>.pushToStartTokenUpdates {
                    let hex = data.map { String(format: "%02x", $0) }.joined()
                    if hex != mailStartToken {
                        UserDefaults.standard.set(hex, forKey: mailStartTokenKey)
                        scheduleSync(after: .seconds(1))
                    }
                }
            }
        }
        for activity in Activity<MailIslandAttributes>.activities { watchMail(activity) }
        Task {
            for await activity in Activity<MailIslandAttributes>.activityUpdates { watchMail(activity) }
        }
    }

    /// Tells the relay that this island is up, and the token it ends it with. A locked phone that has just
    /// been woken often has its Wi-Fi asleep: a request sent then hangs until iOS stops the app again. So the
    /// tries are short and many, for as long as iOS lets the app run and the relay waits (30 s).
    private static func confirm(_ id: String, _ token: Data) async {
        let keep = BackgroundTime("island-confirm")
        defer { keep.end() }
        let hex = token.map { String(format: "%02x", $0) }.joined()
        let doc = ["device_token": installID, "event_id": id, "activity_token": hex]
        let began = ContinuousClock.now
        var tries = 0
        while ContinuousClock.now - began < .seconds(24) {
            tries += 1
            if await posted("token", doc, within: .seconds(3)) {
                DebugLog.write("island confirmed: \(id.prefix(8))\(tries > 1 ? " (try \(tries))" : "")")
                return
            }
            try? await Task.sleep(for: .seconds(1))
        }
        DebugLog.write("island not confirmed: \(id.prefix(8)), the relay was not reached in \(tries) tries")
    }

    /// `post`, not waited for longer than `limit`. The core does not hear a cancellation: a request that
    /// hangs is left to itself.
    @MainActor
    private static func posted(_ what: String, _ doc: [String: Any], within limit: Duration) async -> Bool {
        await withCheckedContinuation { (answer: CheckedContinuation<Bool, Never>) in
            var answered = false
            func say(_ done: Bool) {
                guard !answered else { return }
                answered = true
                answer.resume(returning: done)
            }
            Task { @MainActor in say(await post(what, doc)) }
            Task { @MainActor in try? await Task.sleep(for: limit); say(false) }
        }
    }

    /// A letter's activity: its token is told to the relay, which ends it after a few seconds.
    #if DEBUG
    /// Tests: `-debugMailTwice YES` puts one letter on the island twice, `-debugKeepTwins YES` leaves both.
    private static var keepTwins: Bool { UserDefaults.standard.bool(forKey: "debugKeepTwins") }
    static func mailTwice() {
        let a = MailIslandAttributes(eventID: "mail|test|1|\(Int(Date.now.timeIntervalSince1970))", sender: "Anna Test", subject: "Termin am Montag",
                                     preview: "Passt Montag um 9 Uhr?", account: "test", acct: "test", mailbox: "INBOX", uid: 1, rgb: 0x3478F6, received: .now)
        for _ in 0..<2 { _ = try? Activity.request(attributes: a, content: ActivityContent(state: MailIslandAttributes.ContentState(phase: "shown"), staleDate: nil), pushType: nil) }
    }
    /// Tests: `-gmIsland reminder|alert|event|mail` puts one island up, to be looked at.
    static func tryIsland(_ kind: String) -> Bool {
        let now = Date.now
        if kind == "mail" { mailTwice(); return true }
        if kind == "day" {
            Task {
                let ok = await DayIsland.plan("test", title: DayBrief.title(now), lines: ["09:30  Dentist", "14:00  Meeting with Anna", "Reminders: Buy milk", "Waiting for your answer: 2"], count: 3, at: .now.addingTimeInterval(20))
                DebugLog.write("tryIsland day: \(ok)")
            }
            return true
        }
        let rings = kind != "event", start = kind == "alert" ? now.addingTimeInterval(900) : rings ? now : now.addingTimeInterval(600)
        let id = switch kind {
        case "reminder": ReminderIsland.key("try", at: now)
        case "alert": AlertIsland.key("try", start: start, end: start.addingTimeInterval(3600), at: now)
        default: "sample|try"
        }
        let a = CalendarEventAttributes(eventID: id, title: kind == "reminder" ? "Call the bank" : "Dentist", place: kind == "reminder" ? "" : "Main Street 5",
                                        calendar: kind == "reminder" ? "Reminders" : "Home", notes: nil, style: .current(), rgb: kind == "reminder" ? 0x007AFF : 0x33B259,
                                        start: rings ? now : start, end: rings ? now.addingTimeInterval(120) : start.addingTimeInterval(3600),
                                        until: rings ? now.addingTimeInterval(120) : start.addingTimeInterval(3600))
        // `event+ring`: half a minute of a reminder on the island of an event that goes on.
        if kind.hasPrefix("event+ring") {
            let on = kind == "event+ring"
            let e = CalendarEventAttributes(eventID: "sample|try", title: "Nussknacker", place: "Stadthalle", calendar: "Home", notes: nil, style: .current(), rgb: 0x33B259,
                                            start: now.addingTimeInterval(on ? -600 : 600), end: now.addingTimeInterval(5400), until: now.addingTimeInterval(5400))
            let ring = CalendarEventAttributes.Ring(id: ReminderIsland.key("try", at: now), title: "Call Anna", place: "", calendar: "Reminders", notes: nil, rgb: 0x007AFF,
                                                    start: now, until: now.addingTimeInterval(30))
            do {
                _ = try Activity.request(attributes: e, content: ActivityContent(state: .init(phase: on ? "now" : "soon", ring: ring), staleDate: ring.until), pushType: nil)
                return true
            } catch { DebugLog.write("tryIsland: \(error)"); return false }
        }
        do { _ = try Activity.request(attributes: a, content: ActivityContent(state: .init(phase: rings ? "now" : "soon"), staleDate: rings ? nil : start), pushType: nil); return true }
        catch { DebugLog.write("tryIsland: \(error)"); return false }
    }
    private static var trying: Bool { UserDefaults.standard.string(forKey: "gmIsland") != nil }
    #else
    private static let trying = false
    private static let keepTwins = false
    #endif

    private static func watchMail(_ activity: Activity<MailIslandAttributes>) {
        let id = activity.attributes.eventID
        // One at a time: iOS shows a second one in a circle beside the island and as a pile on the Lock Screen.
        // The same letter come twice goes; a newer letter takes the older one's place.
        if !keepTwins {
            let others = Activity<MailIslandAttributes>.activities.filter { $0.id != activity.id }
            if others.contains(where: { $0.attributes.eventID == id ? $0.id < activity.id : $0.attributes.received > activity.attributes.received }) {
                DebugLog.write("mail island: one too many, ended")
                Task { await activity.end(nil, dismissalPolicy: .immediate) }
                return
            }
            for o in others { Task { await o.end(nil, dismissalPolicy: .immediate) } }
        }
        IslandSeen.mark(acct: activity.attributes.acct, mailbox: activity.attributes.mailbox, uid: activity.attributes.uid, count: activity.attributes.count ?? 1)
        Task { for await data in activity.pushTokenUpdates { await confirm(id, data) } }
        // A letter that has just come is opened wide once. The start the relay sends shows only the small
        // island, even with a sound (seen on the iPhone, 2026-12-22); an update with an alert opens it.
        if activity.attributes.received > .now.addingTimeInterval(-40), opened.insert(id).inserted {
            // The letter itself is fetched meanwhile, its text too: a touch opens it at once, and the
            // number on the icon counts it.
            let fetched = Task { @MainActor in
                let store = MailStore.shared
                let ok = await store.fetchInBackground(only: [activity.attributes.acct], quiet: true)
                let letter = store.letter(of: activity.attributes)
                if let letter { _ = try? await store.engine.messageBody(accountId: letter.accountId, mailbox: letter.mailbox, uid: letter.uid) }
                DebugLog.write("mail island: letter fetched, ok=\(ok) found=\(letter != nil)")
            }
            // A letter does not take a ringing reminder's place, nor stand beside it: a silent line is left.
            if ringing {
                if MailIsland.onlyIsland.contains(activity.attributes.acct) { LateNotice.letter(activity.attributes, end: .now) }
                Task { _ = await fetched.value; await activity.end(nil, dismissalPolicy: .immediate) }
                return
            }
            Task { await announce(activity, fetched: fetched) }
        } else if MailIsland.summaryOn, activity.content.state.summary == nil {
            Task { await addSummary(to: activity) }
        }
        // If the relay cannot end it (the phone does not reach it from outside), it goes by itself a
        // little later: a short background time keeps the app awake until then.
        Task {
            let keep = BackgroundTime("island-mail")
            // iOS gives the app about half a minute: a longer stay is ended by the relay, or when the app next runs.
            let left = activity.attributes.received.addingTimeInterval(MailIsland.seconds + 2).timeIntervalSinceNow
            try? await Task.sleep(for: .seconds(min(max(left, 1), 26)))
            if left <= 26 { await activity.end(nil, dismissalPolicy: .immediate) }
            keep.end()
        }
    }

    /// The stale date for an update that rings: none when it has passed or is about to.
    private static func ringable(_ date: Date?) -> Date? { date.flatMap { $0 > .now.addingTimeInterval(3) ? $0 : nil } }

    /// The sound file a Live Activity alert names for a mailbox's sound.
    static func soundFile(_ sound: MailSound) -> String {
        switch sound {
        case .system: "default"
        case .none: "gm-silence.caf"
        case let s: s.rawValue + ".caf"
        }
    }

    /// The letters whose island was opened wide already (an activity can be told of twice).
    private static var opened: Set<String> = []

    /// Opens the island wide for a letter that has just come, at once, with the mailbox's own sound. iOS
    /// drops the alert the relay's start carries (the iPhone's log says "alertConfiguration: nil"), so
    /// the start neither rings nor opens: this update does both. The gist, when it is on, is added as
    /// soon as the phone's model has it.
    @MainActor
    private static func announce(_ activity: Activity<MailIslandAttributes>, fetched: Task<Void, Never>) async {
        let a = activity.attributes
        var state = activity.content.state
        let chosen = MailSounds.sound(for: a.acct)
        let sound: AlertConfiguration.AlertSound = chosen == .system ? .default : .named(soundFile(chosen))
        state.phase = "shown"
        let alert = AlertConfiguration(title: LocalizedStringResource(stringLiteral: a.sender),
                                       body: LocalizedStringResource(stringLiteral: a.subject.isEmpty ? a.preview : a.subject),
                                       sound: sound)
        await activity.update(ActivityContent(state: state, staleDate: ringable(activity.content.staleDate)), alertConfiguration: alert)
        DebugLog.write("mail island: opened \(String(format: "%.1f", Date.now.timeIntervalSince(a.received))) s after the letter, app \(UIApplication.shared.applicationState.rawValue), sound \(chosen.rawValue)")
        // The island is gone in seconds. A mailbox with nothing but the island gets a quiet notification
        // after it, unless the app is opened first: an unread letter stays in sight.
        if MailIsland.onlyIsland.contains(a.acct), await inBackground() { LateNotice.letter(a, end: a.received.addingTimeInterval(MailIsland.seconds + 2)) }
        if MailIsland.summaryOn {
            await fetched.value   // the gist is of this letter, found by what it says, not by its number alone
            await addSummary(to: activity)
        }
    }

    @MainActor
    private static func addSummary(to activity: Activity<MailIslandAttributes>) async {
        guard let line = await summaryLine(for: activity.attributes) else { return }
        var state = activity.content.state
        state.summary = line
        state.phase = "shown"
        await activity.update(ActivityContent(state: state, staleDate: activity.content.staleDate))
    }

    @MainActor
    private static func summaryLine(for a: MailIslandAttributes) async -> String? {
        let store = MailStore.shared
        guard AIAssistant.isReady else { return nil }
        var text = "", earlier: [Gist.Earlier] = []
        if let h = store.letter(of: a) {
            earlier = await AIAssistant.earlier(h, store: store)
            text = (try? store.engine.cachedPlainText(accountId: h.accountId, mailbox: h.mailbox, uid: h.uid, maxChars: 2500)) ?? ""
            if text.isEmpty, let fetched = try? await store.engine.messagePlainText(accountId: h.accountId, mailbox: h.mailbox, uid: h.uid) {
                text = String(fetched.prefix(2500))
            }
        }
        if text.count < 60 { text = [a.subject, a.preview, text].filter { !$0.isEmpty }.joined(separator: "\n") }
        guard text.count >= 40,
              let line = await AIAssistant.summary(of: text, subject: a.subject, in: SummaryTarget.englishName, code: SummaryTarget.code, store: store,
                                                       from: a.sender, earlier: earlier)
        else { return nil }
        return line
    }

    /// One activity: told to the relay (its own token ends it there), and a second one for the same
    /// event, from a start both sides made, is ended.
    private static func watch(_ activity: Activity<CalendarEventAttributes>) {
        guard !takenOff.contains(activity.id) else { return }
        let id = activity.attributes.eventID
        let twins = islands.filter { $0.attributes.eventID == id && $0.id != activity.id }
        if !twins.isEmpty {
            // The one with the look the person has now stays: after a change of look the relay may
            // still start one with the old look (seconds that do not come back when switched on).
            let style = IslandStyle.current()
            let mine = activity.attributes.style == style
            let current = twins.filter { $0.attributes.style == style }
            if mine {
                for t in twins where t.attributes.style != style { endedHere.insert(t.id); Task { await t.end(nil, dismissalPolicy: .immediate) } }
            }
            // Among those with the same look, one fixed rule picks the one to keep.
            let rivals = mine ? current : (current.isEmpty ? twins : [])
            if !mine && !current.isEmpty || rivals.contains(where: { $0.id < activity.id }) {
                Task { await activity.end(nil, dismissalPolicy: .immediate) }
                return
            }
        }
        openOnce(activity)
        // Swept off the Lock Screen: not begun again while the app runs. (A swipe on the island itself only
        // tucks it away; iOS does not tell the app of it.)
        // One that never began, or that an update of the app took off, was not swept off by anyone.
        let begun = [.active, .stale].contains(activity.activityState)
        Task {
            var begun = begun
            for await state in activity.activityStateUpdates {
                if state == .active || state == .stale { begun = true }
                guard state == .dismissed else { continue }
                guard begun else { break }
                if endedHere.remove(activity.id) == nil, !SkippedEvents.contains(id) { markDismissed(id) }
                break
            }
        }
        Task {
            for await data in activity.pushTokenUpdates { await confirm(id, data) }
        }
    }

    nonisolated private static let openedKey = "islandEventsOpened"

    /// An event's island the relay has just started is opened wide once, with a sound: iOS drops the
    /// alert of the start itself (see `announce`). Which ones were is kept, so that a later launch of the
    /// app does not ring again; with the app on screen the island is not seen, and nothing rings.
    private static func openOnce(_ activity: Activity<CalendarEventAttributes>) {
        if trying { return }
        let a = activity.attributes
        // A ring's island is stale a second after the relay began it (its time has come): it is up all the same.
        guard !a.eventID.hasPrefix("sample|"), activity.activityState == .active || activity.activityState == .stale, a.islandEnd > .now else { return }
        if shownInApp.contains(a.eventID) {
            guard !endedHere.contains(activity.id) else { return }
            DebugLog.write("ring: its island came \(lateness(a.start)) s after its time")
            endedHere.insert(activity.id)
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
            return
        }
        // Done, put off or skipped, and the relay did not know: no second ring.
        if (groups[a.eventID] ?? [a.eventID]).allSatisfy(AnsweredRings.contains) {
            DebugLog.write("island: answered already, taken off")
            endedHere.insert(activity.id)
            LateNotice.drop(a.eventID)
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
            return
        }
        guard !wasOpened(a.eventID) else {
            // The same ring once more, as another island: it has been heard.
            if ShortIsland.matches(a.eventID), let first = openedBy[a.eventID], first != activity.id {
                DebugLog.write("ring: came a second time, taken off")
                endedHere.insert(activity.id)
                Task { await activity.end(nil, dismissalPolicy: .immediate) }
            }
            return
        }
        markOpened(a.eventID, by: activity.id)
        openWide(activity)
    }

    /// The island each ring was shown on; empty when it was the app itself, or an event's island.
    private static var openedBy: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "islandRingsOpenedBy") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "islandRingsOpenedBy") }
    }

    private static func markOpened(_ id: String, by activity: String = "") {
        if ShortIsland.matches(id) {
            // The name ends with the time of the ring.
            let old = Date.now.timeIntervalSince1970 - 86_400
            openedBy = openedBy.filter { $0.key.split(separator: "|").last.flatMap { Double($0) }.map { $0 > old } ?? false }.merging([id: activity]) { $1 }
        }
        UserDefaults.standard.set(Array(((UserDefaults.standard.stringArray(forKey: openedKey) ?? []) + [id]).suffix(60)), forKey: openedKey)
    }

    /// Whether nobody is looking at the app. An island that starts it from nothing finds it "inactive" for a
    /// moment, as if it were coming to the screen: asked again until that is over.
    private static func inBackground() async -> Bool {
        for _ in 0..<6 {
            switch UIApplication.shared.applicationState {
            case .background: return true
            case .active: return false
            default: try? await Task.sleep(for: .milliseconds(250))
            }
        }
        return !UIApplication.shared.connectedScenes.contains { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
    }

    private static func openWide(_ activity: Activity<CalendarEventAttributes>) {
        Task { openWide(activity, unseen: await inBackground()) }
    }

    private static func openWide(_ activity: Activity<CalendarEventAttributes>, unseen: Bool) {
        let a = activity.attributes
        guard unseen else {
            // On screen iOS does not show the app's own island: the app draws one itself.
            IslandTrace.sweep(a.eventID)
            let ring = parts(a.eventID)?.ring
            RingBanner.shared.show(ring.map { CalendarEventAttributes($0, style: a.style) } ?? a)
            if let ring { markDismissed(ring.id) }
            if activity.content.state.ring != nil { Task { await activity.clearRing() } }
            // Nor should it be there when the app is left.
            if ShortIsland.matches(a.eventID) { Task { await activity.end(nil, dismissalPolicy: .immediate) } }
            return
        }
        LateNotice.stepBack(a.eventID)
        guard takePlace(activity) else { return }
        let alert = alert(a)
        // The relay knows only one name for what begins in the same minute. Here the event keeps its own, and the
        // reminder beside it has the island for its few minutes.
        if let part = parts(a.eventID) {
            var state = activity.content.state
            state.title = part.title
            state.ring = part.ring
            if a.start <= .now { state.phase = "now" }
            Task {
                await activity.update(activity.dated(state), alertConfiguration: alert)
                scheduleSync(after: .zero)
            }
            return
        }
        // iOS throws away the alert of an update that is stale already ("Alert coordinator is not interested
        // in stale updates"): no sound and a dark screen. A ring's island is stale from its very minute on, and
        // the push takes a second or more: from then on it has no such date.
        var state = activity.content.state
        if a.start <= .now.addingTimeInterval(2) { state.phase = "now" }
        let content = ActivityContent(state: state, staleDate: ringable(activity.content.staleDate))
        Task {
            await activity.update(content, alertConfiguration: alert)
            DebugLog.write("\(a.eventID.prefix(while: { $0 != "|" }).prefix(8)) island: opened \(lateness(a.start)) s after its time")
        }
    }

    private static func alert(_ a: CalendarEventAttributes) -> AlertConfiguration {
        AlertConfiguration(title: LocalizedStringResource(stringLiteral: a.title),
                           body: LocalizedStringResource(stringLiteral: a.place.isEmpty ? a.calendar : a.place), sound: .default)
    }

    private static let dismissedKey = "islandEventsDismissed"
    private static var dismissed: [String] { UserDefaults.standard.stringArray(forKey: dismissedKey) ?? [] }
    /// Nobody can have sent away what has not begun: such marks (left by updates of the app) are taken off.
    private static func forgetEarlyMarks(_ list: [Planned], now: Date) {
        let ahead = Set(list.filter { $0.event.start.addingTimeInterval(-Double($0.lead) * 60) > now.addingTimeInterval(early) }.map(\.id))
        let kept = dismissed.filter { !ahead.contains($0) }
        if kept.count != dismissed.count { UserDefaults.standard.set(kept, forKey: dismissedKey) }
    }
    private static func markDismissed(_ id: String) {
        guard !id.hasPrefix("sample|"), !dismissed.contains(id) else { return }
        UserDefaults.standard.set(Array((dismissed + [id]).suffix(60)), forKey: dismissedKey)
    }
    /// Activities this code ends for its own reasons (a new look, a twin, a changed event): those may
    /// come back; one the person sent away may not.
    private static var endedHere: Set<String> = []

    /// The app is on screen: what rang, and the letter that came, have been seen.
    static func seen() {
        endSeen()
        // Just started, the app is told of its islands a moment later.
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if UIApplication.shared.applicationState == .active { endSeen() }
        }
    }

    private static func endSeen() {
        if trying { return }
        var over = false
        for a in Activity<CalendarEventAttributes>.activities {
            guard let ring = a.content.state.ring else { continue }
            markDismissed(ring.id)
            Task { await a.clearRing() }
        }
        for a in Activity<CalendarEventAttributes>.activities where ShortIsland.matches(a.attributes.eventID) && !a.activityState.isPending {
            markDismissed(a.attributes.eventID)
            over = true
            Task { await a.end(nil, dismissalPolicy: .immediate) }
        }
        for a in Activity<MailIslandAttributes>.activities { Task { await a.end(nil, dismissalPolicy: .immediate) } }
        // The place is free again for an event that goes on.
        if over { scheduleSync(after: .seconds(1)) }
    }

    /// An island was touched. What only rang has been seen and goes; an event's own island stays until the event
    /// is over.
    static func entered(_ id: String) {
        LateNotice.drop(id)
        guard ShortIsland.matches(id) else { return }
        markDismissed(id)
        for a in Activity<CalendarEventAttributes>.activities where a.content.state.ring?.id == id { Task { await a.clearRing() } }
        for a in Activity<CalendarEventAttributes>.activities where a.attributes.eventID == id {
            Task { await a.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// Ends the activities whose event is over. The relay does it at the right second when it can reach
    /// the phone; this is for when it cannot (no relay, phone offline): whenever the app runs.
    static func endFinished() {
        let now = Date.now
        for a in Activity<CalendarEventAttributes>.activities where a.attributes.islandEnd <= now {
            Task { await a.end(nil, dismissalPolicy: .immediate) }
        }
        DayIsland.end(seen: false)
        // A letter whose time is over.
        for a in Activity<MailIslandAttributes>.activities where a.attributes.received < now.addingTimeInterval(-max(MailIsland.seconds, 58) - 2) {
            Task { await a.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// When the waiting sync begins; nil when none waits.
    private static var due: ContinuousClock.Instant?
    private static var syncing = false
    /// How often in a row the relay could not be told.
    private static var untold = 0
    private static var again = false
    /// Keeps the app awake from the moment a sync is wanted until the relay has been told.
    private static var hold: UIBackgroundTaskIdentifier = .invalid

    /// Reads what is coming and tells the relay; also begins and ends the activities here. A later request
    /// never puts off an earlier one: a reminder set for the next minute has to reach the relay even when
    /// the app is left at once.
    static func scheduleSync(after delay: Duration = .seconds(3)) {
        let at = ContinuousClock.now + delay
        if let due, due <= at { return }
        if hold == .invalid {
            hold = UIApplication.shared.beginBackgroundTask(withName: "island-sync") { release() }
        }
        task?.cancel()
        due = at
        task = Task {
            try? await Task.sleep(until: at, clock: .continuous)
            if Task.isCancelled { return }
            due = nil
            await run()
        }
    }

    /// Until the relay knows what was scheduled; not longer than the system gives a Focus filter.
    static func told() async {
        for _ in 0..<80 where due != nil || syncing { try? await Task.sleep(for: .milliseconds(250)) }
    }

    /// The app is being left: what waits is told now.
    static func flush() {
        if due != nil { scheduleSync(after: .zero) }
    }

    /// One sync at a time, in a task of its own that a new request does not cancel; what changed
    /// meanwhile is told right after.
    private static func run() async {
        if syncing { again = true; return }
        syncing = true
        await Task { @MainActor in
            repeat { again = false; await syncNow() } while again
        }.value
        syncing = false
        if due == nil { release() }
    }

    private static func release() {
        guard hold != .invalid else { return }
        UIApplication.shared.endBackgroundTask(hold)
        hold = .invalid
    }

    private struct Planned {
        let id: String
        let event: CalEvent
        let calendar: String
        let lead: Int
        /// When the island goes away.
        let until: Date
        /// On an event's own island: the reminders and alerts of its minute, and all the names for the relay.
        var ring: CalendarEventAttributes.Ring?
        var allNames: String?
    }

    /// An event's own island that others share, kept for the moment the relay starts it: the app is woken then
    /// and has read nothing yet.
    private struct Part: Codable, Equatable {
        var title: String
        var ring: CalendarEventAttributes.Ring
        /// What rings, by island name: one answered meanwhile is not shown.
        var names: [String: String]
    }
    nonisolated private static let partsKey = "islandParts"
    private static var allParts: [String: Part] {
        get { UserDefaults.standard.data(forKey: partsKey).flatMap { try? JSONDecoder().decode([String: Part].self, from: $0) } ?? [:] }
        set { if newValue != allParts { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: partsKey) } }
    }

    /// The event's own name, and what still rings on its island.
    private static func parts(_ id: String) -> (title: String, ring: CalendarEventAttributes.Ring?)? {
        guard let part = allParts[id] else { return nil }
        let left = part.names.filter { !AnsweredRings.contains($0.key) && !dismissed.contains($0.key) }
        guard !left.isEmpty, part.ring.until > .now, !dismissed.contains(part.ring.id) else { return (part.title, nil) }
        var ring = part.ring
        ring.title = left.sorted { $0.key < $1.key }.map(\.value).joined(separator: ", ")
        return (part.title, ring)
    }

    /// The notes as the island shows them: blank lines gone, cut short (an activity may carry only a few KB).
    private static func shortNotes(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return String(lines.joined(separator: "\n").prefix(300))
    }

    /// The reminders that ring in the next two days, each as a short "event" at the moment it rings. Not
    /// those the device's own Reminders app rings, nor the time an alarm rings for (an urgent one).
    private static func plannedReminders(now: Date) -> [Planned] {
        guard ReminderIsland.on, ActivityAuthorizationInfo().areActivitiesEnabled else { return [] }
        let store = RemindersStore.shared
        var out: [Planned] = []
        for r in store.items where !r.completed && r.accountID != SystemReminders.account {
            for ring in ReminderNotifier.rings(r) where ring.at > now.addingTimeInterval(-ShortIsland.seconds) && ring.at < now.addingTimeInterval(48 * 3600) && !UrgentAlarms.rings(r.id, at: ring.at) {
                let list = store.list(r.listKey)
                let end = ring.at.addingTimeInterval(ShortIsland.seconds)
                let e = CalEvent(id: "reminder|" + r.id, eventID: "reminder|" + r.id, title: r.title.isEmpty ? String(localized: "Напоминание") : r.title,
                                 start: ring.at, end: end, allDay: false, location: ReminderNotifier.dueText(r, ringing: ring.at), notes: r.notes, organizer: "",
                                 calendarID: "rem|" + r.listKey, rgb: list?.rgb ?? [0.0, 0.48, 1.0], reply: .none, isSpecial: false, editable: false, remote: nil)
                out.append(Planned(id: ReminderIsland.key(r.id, at: ring.at), event: e, calendar: list?.title ?? "", lead: 0, until: end))
            }
        }
        return Array(out.sorted { $0.event.start < $1.event.start }.prefix(40))
    }

    /// The name of the island that shows this alert: the event's own when it comes up at that very
    /// minute, else one of the alert's own. Nil when alerts do not go to the island.
    static func alertKey(_ e: CalEvent, at: Date) -> String? {
        guard CalendarIsland.master, ActivityAuthorizationInfo().areActivitiesEnabled else { return nil }
        if !e.allDay, CalendarIsland.isOn(e.calendarID),
           abs(e.start.addingTimeInterval(-Double(CalendarIsland.lead(e.calendarID)) * 60).timeIntervalSince(at)) < 60 {
            return "\(e.eventID)|\(Int(e.start.timeIntervalSince1970))"
        }
        return AlertIsland.key(e.eventID, start: e.start, end: e.allDay ? nil : e.end, at: at)
    }

    /// The alerts of events in the next two days, each an island of its own at the moment it rings.
    private static func plannedAlerts(_ model: CalendarStore, now: Date) -> [Planned] {
        let names = Dictionary(model.sources.flatMap(\.calendars).map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
        var out: [Planned] = []
        for e in model.alertEvents {
            for at in EventNotifier.allFireDates(e) where at > now.addingTimeInterval(-ShortIsland.seconds) && at < now.addingTimeInterval(48 * 3600) {
                guard let key = alertKey(e, at: at), key.hasPrefix(AlertIsland.prefix) else { continue }
                // It goes at the event's start, which it counts down to; an alert at the start stays its time.
                let full = at.addingTimeInterval(ShortIsland.seconds)
                let until = e.start > at ? min(full, max(e.start, at.addingTimeInterval(60))) : full
                let shown = CalEvent(id: e.id, eventID: e.eventID, title: e.title.isEmpty ? String(localized: "Событие") : e.title, start: at, end: until,
                                     allDay: false, location: e.location, notes: e.notes, organizer: "", calendarID: e.calendarID, rgb: e.rgb,
                                     reply: .none, isSpecial: false, editable: false, remote: nil)
                out.append(Planned(id: key, event: shown, calendar: names[e.calendarID] ?? "", lead: 0, until: until))
            }
        }
        return Array(out.sorted { $0.event.start < $1.event.start }.prefix(60))
    }

    nonisolated private static let toldKey = "islandRemindersTold"
    /// The island this ring has: its own, or the one it shares with others of its minute.
    nonisolated static func island(of key: String) -> String {
        let all = groups.filter { $0.value.contains(key) }.keys
        return all.first { !ShortIsland.matches($0) } ?? all.first ?? key
    }

    /// How long after its time the ordinary notification of this ring comes; nil: not at all. With an island
    /// there is none, before, beside or after it. One the
    /// relay is to begin may never come (no network, or iOS's limit of ten an hour): its notification waits,
    /// and the island takes it off as soon as it is drawn (`IslandTrace.sweep`).
    nonisolated static func noticeDelay(_ key: String) -> TimeInterval? {
        let id = island(of: key)
        #if DEBUG
        // Tests: a stand-in that comes soon.
        if UserDefaults.standard.bool(forKey: "debugStandIn"), !wasOpened(id) { return 15 }
        #endif
        if wasOpened(id) { return nil }
        return (UserDefaults.standard.stringArray(forKey: toldKey) ?? []).contains(id) ? 40 : 0
    }

    nonisolated private static let groupsKey = "islandTogether"
    /// Rings of one minute share one island: its name, and the names of all it stands for.
    nonisolated static var groups: [String: [String]] { UserDefaults.standard.dictionary(forKey: groupsKey) as? [String: [String]] ?? [:] }

    /// What begins in the same minute becomes one island with all the titles: there is only ever one,
    /// and none of them may be lost.
    private static func together(_ list: [Planned]) -> [Planned] {
        var made: [String: [String]] = [:], split: [String: Part] = [:]
        let minutes = Dictionary(grouping: list) { Int($0.event.start.timeIntervalSince1970 / 60) - $0.lead }
        let out = minutes.values.map { same -> Planned in
            // An event's own island first: it stays the longest.
            let sorted = same.sorted { (ShortIsland.matches($0.id) ? 1 : 0, $0.id) < (ShortIsland.matches($1.id) ? 1 : 0, $1.id) }
            let first = sorted[0]
            guard sorted.count > 1 else { return first }
            made[first.id] = sorted.map(\.id)
            var e = first.event
            let names = sorted.map(\.event.title).joined(separator: ", ")
            // An event's own island bears the names of events only: it is up for hours, a ring for minutes.
            let rings = sorted.filter { ShortIsland.matches($0.id) }
            if !ShortIsland.matches(first.id), let r = rings.first {
                e.title = sorted.filter { !ShortIsland.matches($0.id) }.map(\.event.title).joined(separator: ", ")
                if rings.count > 1 { made[r.id] = rings.map(\.id) }
                var ring = attributes(r).asRing
                ring.title = String(rings.map(\.event.title).joined(separator: ", ").prefix(160))
                split[first.id] = Part(title: String(e.title.prefix(160)), ring: ring, names: Dictionary(rings.map { ($0.id, $0.event.title) }) { a, _ in a })
                return Planned(id: first.id, event: e, calendar: first.calendar, lead: first.lead, until: first.until, ring: ring, allNames: names)
            }
            e.title = names
            return Planned(id: first.id, event: e, calendar: first.calendar, lead: first.lead, until: first.until)
        }
        allParts = split
        if made != groups { UserDefaults.standard.set(made, forKey: groupsKey) }
        return out
    }

    /// Only one card at a time: the one that has just begun takes the place of any
    /// other. False when it is itself the one that gives way.
    private static func takePlace(_ activity: Activity<CalendarEventAttributes>) -> Bool {
        guard !endedHere.contains(activity.id) else { return false }
        let mine = activity.attributes
        let others = Activity<CalendarEventAttributes>.activities.filter { $0.id != activity.id && ($0.activityState == .active || $0.activityState == .stale) }
        // A ring while an event goes on: it is shown on the event's island, which is there again after it. As two
        // islands the event's had to go, and nothing brought it back.
        if ShortIsland.matches(mine.eventID),
           let host = others.first(where: { !ShortIsland.matches($0.attributes.eventID) && !$0.attributes.eventID.hasPrefix("sample|") && $0.attributes.islandEnd > mine.islandEnd }),
           host.content.state.ring.map({ $0.start <= mine.start }) ?? true {
            endedHere.insert(activity.id)
            var state = host.content.state
            state.ring = mine.asRing
            if host.attributes.start <= .now { state.phase = "now" }
            Task {
                await activity.end(nil, dismissalPolicy: .immediate)
                await host.update(host.dated(state), alertConfiguration: alert(mine))
                DebugLog.write("ring: on the island of the event that goes on")
                scheduleSync(after: .zero)
            }
            for m in Activity<MailIslandAttributes>.activities { Task { await m.end(nil, dismissalPolicy: .immediate) } }
            return false
        }
        if ShortIsland.matches(mine.eventID), others.contains(where: { ShortIsland.matches($0.attributes.eventID) && $0.attributes.start > mine.start }) {
            endedHere.insert(activity.id)
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
            return false
        }
        for o in others {
            endedHere.insert(o.id)
            Task { await o.end(nil, dismissalPolicy: .immediate) }
        }
        for m in Activity<MailIslandAttributes>.activities { Task { await m.end(nil, dismissalPolicy: .immediate) } }
        return true
    }

    /// Whether a reminder or an event's alert is ringing on the screen now.
    private static var ringing: Bool {
        Activity<CalendarEventAttributes>.activities.contains {
            guard $0.activityState == .active || $0.activityState == .stale else { return false }
            return ShortIsland.matches($0.attributes.eventID) && $0.attributes.islandEnd > .now || ($0.content.state.ring?.until ?? .distantPast) > .now
        }
    }

    /// An island may be up this long before its minute: the relay's clock may be a little ahead.
    private static let early: TimeInterval = 5
    /// Rings the open app showed itself at their second: the island that comes for one is ended.
    private static var shownInApp: Set<String> = []
    /// Whether this island was up on the phone already.
    nonisolated static func wasOpened(_ key: String) -> Bool { (UserDefaults.standard.stringArray(forKey: openedKey) ?? []).contains(key) }

    private static func planned(_ model: CalendarStore, now: Date) -> [Planned] {
        guard CalendarIsland.master else { return [] }
        let cal = Calendar.current
        let names = Dictionary(model.sources.flatMap(\.calendars).map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
        let first = cal.startOfDay(for: now.addingTimeInterval(-86_400))
        var out: [String: Planned] = [:]
        for d in 0..<4 {
            guard let day = cal.date(byAdding: .day, value: d, to: first) else { continue }
            for e in model.days[day] ?? [] where !e.allDay && !e.cancelled && e.reply != .declined && !EventSkips.isSkipped(e)
                && (CalendarIsland.during(e.calendarID) ? e.end : e.start) > now && e.start < now.addingTimeInterval(48 * 3600) && CalendarIsland.isOn(e.calendarID) {
                let id = "\(e.eventID)|\(Int(e.start.timeIntervalSince1970))"
                out[id] = Planned(id: id, event: e, calendar: names[e.calendarID] ?? "", lead: CalendarIsland.lead(e.calendarID),
                                  until: CalendarIsland.during(e.calendarID) ? e.end : e.start)
            }
        }
        return Array(out.values.sorted { $0.event.start < $1.event.start }.prefix(100))
    }

    /// Put off on the wheel: the island that rang goes away, and so does its notification.
    static func endAlerts(of eventKey: String) async {
        guard let bar = eventKey.lastIndex(of: "|") else { return }
        let digest = ShortIsland.digest(String(eventKey[..<bar]))
        for a in Activity<CalendarEventAttributes>.activities where !a.activityState.isPending && AlertIsland.parse(a.attributes.eventID)?.digest == digest {
            LateNotice.drop(a.attributes.eventID)
            await a.end(nil, dismissalPolicy: .immediate)
        }
        for a in Activity<CalendarEventAttributes>.activities {
            guard let ring = a.content.state.ring, AlertIsland.parse(ring.id)?.digest == digest else { continue }
            LateNotice.drop(ring.id)
            await a.clearRing()
        }
    }

    private static let recalledKey = "islandRecalled"
    /// The app is not on screen and an event's island that was up is gone, though the event goes on (another took
    /// its place, iOS dropped it): only the relay can begin it again. Asked for once in ten minutes.
    private static func lost(_ list: [Planned], up: Set<String>, now: Date) -> String? {
        guard up.isEmpty, UIApplication.shared.applicationState == .background,
              let p = list.filter({ !ShortIsland.matches($0.id) && wasOpened($0.id) && !dismissed.contains($0.id) && $0.until > now.addingTimeInterval(60)
                  && $0.event.start.addingTimeInterval(-Double($0.lead) * 60) <= now }).max(by: { $0.event.start < $1.event.start }) else { return nil }
        var asked = UserDefaults.standard.dictionary(forKey: recalledKey) as? [String: Double] ?? [:]
        guard now.timeIntervalSince1970 - (asked[p.id] ?? 0) > 600 else { return nil }
        asked = asked.filter { now.timeIntervalSince1970 - $0.value < 86_400 }
        asked[p.id] = now.timeIntervalSince1970
        UserDefaults.standard.set(asked, forKey: recalledKey)
        return p.id
    }

    static func syncNow() async {
        let model = CalendarStore.shared
        // Woken in the background with no calendar read yet: an empty list would make the relay forget
        // every event (and end the islands that are up). It is told once the calendar is there.
        if CalendarIsland.master, model.loadedYears == nil {
            Task { await model.start() }
            for _ in 0..<20 where model.loadedYears == nil { try? await Task.sleep(for: .milliseconds(500)) }
            guard model.loadedYears != nil, !Task.isCancelled else { return }
        }
        if ReminderIsland.on, !RemindersStore.shared.loaded {
            await RemindersStore.shared.reload(network: false)
            guard !Task.isCancelled else { return }
        }
        let now = Date.now
        let reminders = plannedReminders(now: now)
        let list = together(planned(model, now: now) + plannedAlerts(model, now: now) + reminders).sorted { $0.event.start < $1.event.start }
        forgetEarlyMarks(list, now: now)
        reconcile(list, now: now)
        // The island an update of the app took off while it was up (one at a time, the latest to begin).
        // On screen the app has just begun it itself; in the background only the relay can.
        let up = standing
        let begins = { (p: Planned) in p.event.start.addingTimeInterval(-Double(p.lead) * 60) }
        let back = !updated || UIApplication.shared.applicationState == .active ? lost(list, up: up, now: now)
            : list.filter { begins($0) <= now && $0.until > now && !dismissed.contains($0.id) }
                .max { begins($0) < begins($1) }.flatMap { up.contains($0.id) ? nil : $0.id }
        // A ring that was up here and is gone (shown by the open app, sent away) would come a second time: the relay
        // is not told of it any more.
        let shown = Set(islands.map(\.attributes.eventID))
        let mine = Set(list.map(\.id).filter { ShortIsland.matches($0) && $0 != back && !shown.contains($0) && (wasOpened($0) || dismissed.contains($0)) })
        wakeAtNextBoundary(list, now: now)

        // The relay: told only when something changed, and only if it ever has been asked.
        let style = IslandStyle.current().json
        let events: [[String: Any]] = list.filter { !mine.contains($0.id) }.map { p -> [String: Any] in
            let start = p.event.start
            return ["id": p.id, "title": String((p.allNames ?? p.event.title).prefix(160)), "place": String(p.event.location.prefix(200)),
             "notes": shortNotes(p.event.notes), "style": style, "calendar": p.calendar,
             "rgb": pack(p.event.rgb), "start": Int(start.timeIntervalSince1970),
             "end": Int(max(p.event.end, start.addingTimeInterval(1)).timeIntervalSince1970), "until": Int(p.until.timeIntervalSince1970), "lead": p.lead * 60]
        }
        let styleDigest = (try? JSONSerialization.data(withJSONObject: style, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let mail = mailAccounts
        let sounds = mail.map { Self.soundFile(MailSounds.sound(for: $0)) }.joined(separator: ",")
        // Letters this phone sends itself: the relay wakes it at their time, with a push that says nothing.
        let token = PushRelay.wishToken ?? ""
        let wakes = token.isEmpty ? [] : (LaterWakes.times + turns(now)).sorted()
        let vip = VIP.all, quiet = VIP.quietNewsletters
        // The relay does not know which mailbox a Focus hides: while one does, a VIP's letter is an ordinary notice too.
        let activities = ActivityAuthorizationInfo().areActivitiesEnabled && !FocusView.shared.hidesMailboxes
        let digest = "\(wakes)\(token)\(vip)\(quiet)\(activities)|\(Int(MailIsland.seconds))|\(sounds)|\(MailIsland.onlyIsland.sorted().joined(separator: ","))|\(PushRelay.sandbox)|\(startToken)|\(mailStartToken)|\(mail.joined(separator: ","))|\(PushRelay.serverURL)|\(styleDigest)|" + events.map { "\($0["id"] ?? "")\($0["start"] ?? "")\($0["title"] ?? "")\($0["lead"] ?? "")\($0["place"] ?? "")\($0["notes"] ?? "")\($0["until"] ?? "")" }.joined(separator: ";")
        let sent = UserDefaults.standard.string(forKey: sentKey)
        if digest == sent, back == nil { updated = false; return }
        if events.isEmpty && mail.isEmpty && token.isEmpty && sent == nil { return }
        var doc: [String: Any] = ["device_token": installID, "sandbox": PushRelay.sandbox, "start_token": startToken, "events": events]
        // Always told, even empty: an empty list switches the island for mail off at the relay.
        doc["mail_accounts"] = mail
        doc["mail_only"] = mail.filter { MailIsland.onlyIsland.contains($0) }
        // The relay starts the island wide, ringing with the mailbox's own sound.
        doc["mail_sounds"] = Dictionary(uniqueKeysWithValues: mail.map { ($0, Self.soundFile(MailSounds.sound(for: $0))) })
        doc["mail_start_token"] = mailStartToken
        doc["wakes"] = wakes
        doc["push_token"] = token
        doc["vip"] = token.isEmpty ? [] : vip
        doc["vip_island"] = activities
        doc["quiet_newsletters"] = quiet
        doc["mail_seconds"] = Int(MailIsland.seconds)
        if let back {
            openedBy[back] = nil
            // The relay began it once and would not again: forgotten first, it is a new one to it.
            doc["events"] = events.filter { $0["id"] as? String != back }
            let forgotten = await post("sync", doc)
            DebugLog.write("island: \(back.prefix(8)) was up when the app was updated, begun again, ok=\(forgotten)")
            doc["events"] = events
        }
        let told = await post("sync", doc)
        DebugLog.write("island sync: \(events.count) told, ok=\(told), next in \(list.first.map { Int($0.event.start.timeIntervalSinceNow) } ?? -1) s")
        if !told, untold < 5 {
            // What was ticked off meanwhile would ring all the same.
            untold += 1
            scheduleSync(after: .seconds(5 * untold))
        }
        if told {
            untold = 0
            updated = false
            UserDefaults.standard.set(digest, forKey: sentKey)
            // Now it is known which reminders the relay will show: their own notifications step back.
            UserDefaults.standard.set(startToken.isEmpty ? [] : list.map(\.id).filter { !mine.contains($0) }, forKey: toldKey)
            // Woken by a push the reminders may not be read yet: an empty list would take every alert away.
            if RemindersStore.shared.loaded { ReminderNotifier.reschedule(RemindersStore.shared.items, sync: false) }
            if model.loadedYears != nil { model.refreshAlerts() }
        }
    }

    /// When an island with a ring on it has to be drawn anew. iOS does it by itself only once, at the ring's end, and
    /// looks for that every two minutes only (its log, 2026-12-25): woken, the app is there in time, and also turns
    /// the count at the event's start.
    private static func turns(_ now: Date) -> [Int] {
        islands.flatMap { a -> [Int] in
            guard let ring = a.content.state.ring else { return [] }
            return [ring.until, a.attributes.start].filter { $0 > now }.map { Int($0.timeIntervalSince1970) + 1 }
        }
    }

    private static var boundary: Task<Void, Never>?

    /// While the app runs, the island has to begin and end at the right second, not at the next
    /// refresh: wake at the nearest moment an activity should begin or end.
    private static func wakeAtNextBoundary(_ list: [Planned], now: Date) {
        boundary?.cancel()
        var next: Date?
        for p in list {
            // The event's own start too: that is when "Starts in" has to become "Ends in".
            for t in [p.event.start.addingTimeInterval(-Double(p.lead) * 60), p.event.start, p.until] where t > now {
                if next == nil || t < next! { next = t }
            }
        }
        guard let next else { return }
        boundary = Task {
            try? await Task.sleep(for: .seconds(min(max(next.timeIntervalSinceNow, 0.05), 900)), tolerance: .milliseconds(20))
            if Task.isCancelled { return }
            ringInApp(list, at: next)
            await syncNow()
        }
    }

    /// With the app on screen a ring is the app's own card, at its very second: neither iOS nor the relay
    /// is waited for.
    private static func ringInApp(_ list: [Planned], at: Date) {
        guard UIApplication.shared.applicationState == .active, abs(at.timeIntervalSinceNow) < 2,
              let p = list.first(where: { ShortIsland.matches($0.id) && $0.event.start == at && !wasOpened($0.id) && !dismissed.contains($0.id) }) else { return }
        shownInApp.insert(p.id)
        markOpened(p.id)
        IslandTrace.sweep(p.id)
        RingBanner.shared.show(attributes(p))
        DebugLog.write("ring: shown in the app \(lateness(at)) s after its time")
        for a in islands where a.attributes.eventID == p.id && !a.activityState.isPending {
            endedHere.insert(a.id)
            Task { await a.end(nil, dismissalPolicy: .immediate) }
        }
    }

    private static func lateness(_ time: Date) -> String { String(format: "%.1f", Date.now.timeIntervalSince(time)) }

    /// Begins the activities whose time has come and ends the ones that no longer apply.
    private static func reconcile(_ list: [Planned], now: Date) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let have = islands
        for a in have {
            // Nothing is handed to iOS ahead of its minute (versions up to build 100 did): after an update of
            // the app iOS kept showing such an island, empty and with a circle beside it, and the app could not
            // take it off any more.
            if a.activityState.isPending {
                endedHere.insert(a.id)
                Task { await a.end(nil, dismissalPolicy: .immediate) }
                continue
            }
            // The example the settings page shows is nobody's event: it ends by itself.
            let still = list.contains { $0.id == a.attributes.eventID } || a.attributes.eventID.hasPrefix("sample|") || trying
            if a.attributes.islandEnd <= now || !still {
                endedHere.insert(a.id)
                // Deleted, ticked off or skipped meanwhile: nothing was missed.
                if a.attributes.islandEnd > now { LateNotice.drop(a.attributes.eventID) }
                Task { await a.end(nil, dismissalPolicy: .immediate) }
            }
        }
        // The name it has now ("Nussknacker, Call Anna" once Anna was called), and no ring that is over or answered.
        for a in have where !endedHere.contains(a.id) && !a.attributes.eventID.hasPrefix("sample|") {
            guard let p = list.first(where: { $0.id == a.attributes.eventID }) else { continue }
            var state = a.content.state
            let name = String(p.event.title.prefix(160))
            if (state.title ?? a.attributes.title) != name { state.title = name }
            if let ring = state.ring {
                let rings = [ring.id] + (groups[ring.id] ?? [])
                if ring.until <= now || rings.allSatisfy({ AnsweredRings.contains($0) || dismissed.contains($0) }) { state.ring = nil }
            }
            guard state != a.content.state else { continue }
            if a.attributes.start <= now { state.phase = "now" }
            Task { await a.update(a.dated(state)) }
        }
        // An island that counted down to the start would stop at 0:00 (the system does not redraw it by
        // itself at the stale date): from the start on it counts the time left.
        for a in have where a.content.state.phase == "soon" && now >= a.attributes.start && a.attributes.islandEnd > now {
            var state = a.content.state
            state.phase = "now"
            if let ring = state.ring, ring.until <= now { state.ring = nil }
            Task { await a.update(a.dated(state)) }
        }
        let open = list.filter {
            now >= $0.event.start.addingTimeInterval(-Double($0.lead) * 60) && now < $0.until
                // It was up and the person sent it away, or answered it: not again.
                && !(ShortIsland.matches($0.id) && wasOpened($0.id)) && !dismissed.contains($0.id)
        }
        // One at a time: the latest to begin; while one rings, none is begun beside it.
        if !ringing, let p = open.max(by: { $0.event.start.addingTimeInterval(-Double($0.lead) * 60) < $1.event.start.addingTimeInterval(-Double($1.lead) * 60) }),
           !have.contains(where: { $0.attributes.eventID == p.id }) {
            // It rings while an event has the island: there, not in its place.
            if ShortIsland.matches(p.id), let host = have.first(where: { [.active, .stale].contains($0.activityState) && !endedHere.contains($0.id)
                && !ShortIsland.matches($0.attributes.eventID) && !$0.attributes.eventID.hasPrefix("sample|") && $0.attributes.islandEnd > p.until }) {
                markOpened(p.id)
                var state = host.content.state
                state.ring = attributes(p).asRing
                if host.attributes.start <= now { state.phase = "now" }
                Task { await host.update(host.dated(state)) }
                return
            }
            for o in have where !o.activityState.isPending && !o.attributes.eventID.hasPrefix("sample|") {
                endedHere.insert(o.id)
                Task { await o.end(nil, dismissalPolicy: .immediate) }
            }
            var first = content(p, at: now)
            if let ring = p.ring, ring.until > now, !AnsweredRings.contains(ring.id), !dismissed.contains(ring.id), !wasOpened(p.id) {
                var state = first.state
                state.ring = ring
                first = ActivityContent(state: state, staleDate: p.event.start > now ? min(ring.until, p.event.start) : ring.until)
            }
            if let a = try? Activity.request(attributes: attributes(p), content: first, pushType: .token) { watch(a) }
        }
    }

    private static func attributes(_ p: Planned) -> CalendarEventAttributes {
        let notes = shortNotes(p.event.notes)
        return CalendarEventAttributes(
            eventID: p.id, title: String(p.event.title.prefix(160)), place: String(p.event.location.prefix(200)),
            calendar: p.calendar, notes: notes.isEmpty ? nil : notes, style: IslandStyle.current(),
            rgb: pack(p.event.rgb), start: p.event.start, end: p.event.end, until: p.until)
    }

    /// The island as it is when it begins at `at`.
    private static func content(_ p: Planned, at: Date) -> ActivityContent<CalendarEventAttributes.ContentState> {
        ActivityContent(state: .init(phase: at >= p.event.start ? "now" : "soon"), staleDate: p.event.start > at ? p.event.start : nil)
    }

    private static func pack(_ rgb: [Double]) -> Int {
        guard rgb.count >= 3 else { return 0x3478F6 }
        let rgb = EventColors.display(rgb)
        func c(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return c(rgb[0]) << 16 | c(rgb[1]) << 8 | c(rgb[2])
    }

    private static var restyling: Task<Void, Never>?

    /// The person changed how the island looks: the activities that are up were made with the old
    /// look, so they are ended and begun again with the new one (the relay is told with the next sync).
    static func restyle() {
        restyling?.cancel()
        restyling = Task {
            try? await Task.sleep(for: .seconds(1))
            if Task.isCancelled { return }
            for a in Activity<CalendarEventAttributes>.activities {
                endedHere.insert(a.id)
                await a.end(nil, dismissalPolicy: .immediate)
            }
            await syncNow()
        }
    }

    /// An example on the island for a minute, with the look the person chose, to see it for real.
    /// Gives the reason when it cannot (Live Activities off for this app).
    static func showSample(style: IslandStyle) async -> String? {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            return String(localized: "Live Activities выключены для этого приложения: включите их в Настройках iPhone.")
        }
        for a in Activity<CalendarEventAttributes>.activities where a.attributes.eventID.hasPrefix("sample|") {
            await a.end(nil, dismissalPolicy: .immediate)
        }
        let start = Date.now.addingTimeInterval(30)
        let attributes = CalendarEventAttributes(
            eventID: "sample|\(Int(start.timeIntervalSince1970))", title: String(localized: "Статистика и теория вероятностей"),
            place: String(localized: "Главное здание, аудитория А 2.14"), calendar: String(localized: "Университет"),
            notes: String(localized: "Проф. Мейер, аудитория А 2.14"), style: style,
            rgb: 0x3478F6, start: start, end: start.addingTimeInterval(90 * 60), until: start.addingTimeInterval(90 * 60))
        let content = ActivityContent(state: CalendarEventAttributes.ContentState(phase: "soon"), staleDate: start)
        do {
            let a = try Activity.request(attributes: attributes, content: content, pushType: nil)
            Task { @MainActor in
                // The person leaves the app to look at the island, and a suspended app would not wake
                // for the start: a little background time keeps it going until then.
                let keep = BackgroundTime("island-sample")
                try? await Task.sleep(for: .seconds(30))
                await a.update(ActivityContent(state: CalendarEventAttributes.ContentState(phase: "now"), staleDate: nil))
                keep.end()
                try? await Task.sleep(for: .seconds(30))
                await a.end(nil, dismissalPolicy: .immediate)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Whether the relay has anything to know of this phone, with the island for events off.
    static var wanted: Bool { MailIsland.anyOn || ReminderIsland.on || PushRelay.wishToken != nil }

    /// Everything the relay knows of this phone is forgotten (the master switch went off).
    static func forgetAll() async {
        for a in Activity<CalendarEventAttributes>.activities { await a.end(nil, dismissalPolicy: .immediate) }
        if UserDefaults.standard.string(forKey: sentKey) != nil, await post("clear", ["device_token": installID]) {
            UserDefaults.standard.removeObject(forKey: sentKey)
        }
        // "Clear" took the mail island's registration with it: say it again if it is wanted.
        if wanted { scheduleSync(after: .seconds(1)) }
    }

    @discardableResult
    private static func post(_ what: String, _ doc: [String: Any]) async -> Bool {
        guard PushRelay.hasServer, let json = try? JSONSerialization.data(withJSONObject: doc), let text = String(data: json, encoding: .utf8) else { return false }
        do {
            try await MailStore.shared.engine.livePost(serverUrl: PushRelay.serverURL, what: what, payloadJson: text)
            return true
        } catch {
            return false
        }
    }
}
#endif
