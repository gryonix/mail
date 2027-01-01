import Contacts
import EventKit
import SwiftUI
import WidgetKit
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// One event on one day, copied out of EventKit so it can cross threads and be
/// compared. The colour is the calendar's own.
struct CalEvent: Identifiable, Hashable, Sendable {
    enum Reply: Sendable { case none, pending, accepted, tentative, declined }

    let id: String
    let eventID: String
    var title: String
    let start: Date
    let end: Date
    let allDay: Bool
    let location: String
    let notes: String
    let organizer: String
    let calendarID: String
    let rgb: [Double]
    let reply: Reply
    /// The calendar is a subscription, holidays or birthdays.
    let isSpecial: Bool
    /// The calendar accepts changes, so the event can be moved on the page.
    let editable: Bool
    /// Where the event lives when it is on a calendar server (CalDAV) and not in
    /// the system calendar.
    var remote: RemoteRef?
    /// The people asked to it, the organiser's address, whether it leaves the
    /// time free, and whether it was called off (events the app reads itself).
    var attendees: [EventAttendee] = []
    var organizerEmail = ""
    var showsFree = false
    var cancelled = false
    /// The event is somebody's birthday (the system's birthdays calendar): drawn with a gift.
    var isBirthday = false
    /// The calendar holds the holidays of a country: drawn with a star.
    var isHoliday = false
    /// A reminder drawn among the events: whether it is done; nil for an event.
    var reminderDone: Bool?

    /// The same event at another time, as the page shows it right after a move.
    func moved(start: Date, end: Date) -> CalEvent {
        var e = CalEvent(id: isReminder ? id : "\(eventID)|\(Int(start.timeIntervalSince1970))", eventID: eventID, title: title,
                 start: start, end: end, allDay: allDay, location: location, notes: notes,
                 organizer: organizer, calendarID: calendarID, rgb: rgb, reply: reply,
                 isSpecial: isSpecial, editable: editable, remote: remote)
        e.attendees = attendees
        e.organizerEmail = organizerEmail
        e.showsFree = showsFree
        e.cancelled = cancelled
        e.isBirthday = isBirthday
        e.isHoliday = isHoliday
        e.reminderDone = reminderDone
        return e
    }

    /// An invitation the person has not answered yet.
    var awaitsReply: Bool { reply == .pending && !cancelled }

    var color: Color {
        EventColors.color(rgb)
    }
}

/// What a calendar server needs to be told to change or remove one of its events.
struct RemoteRef: Hashable, Sendable {
    let accountID: String
    /// The server's own id of the calendar.
    let calendarID: String
    let uid: String
    let href: String
    var etag: String
    /// For an occurrence of a repeating event: where it stood in its series.
    let recurrenceID: Int64?
    let hasRepeat: Bool
    let rrule: String
    let url: String
    let readOnly: Bool
    /// Minutes before the start the alert goes off; nil for none.
    var alarmMinutes: Int? = nil
    /// The second alert.
    var alarm2Minutes: Int? = nil
    /// Marked private: others who see the calendar see only that the time is taken.
    var isPrivate = false
    /// What the person wrote to the organiser with their answer.
    var myComment = ""
    var travelMinutes = 0
    var attachments: [EventAttachment] = []
    /// The zone the event is written in; empty for none.
    var timeZone = ""
    /// It came as an invitation by mail: the answer goes back by mail.
    var replyByMail = false
}

struct CalInfo: Identifiable, Hashable {
    let id: String
    let title: String
    let rgb: [Double]
    /// False for a calendar the person may only read.
    var writable = true
    /// The name may be changed and the calendar deleted (a subscription or the
    /// birthdays cannot be; a server calendar keeps a name of its own here only).
    var renamable = false
    var deletable = false
    /// A calendar of a server the app reads itself (CalDAV), not of the system.
    var remote = false
    /// A subscribed calendar or the birthdays: it has a symbol instead of an owner.
    var special = false
    /// It has a gift before its name, as in Apple's list of calendars.
    var birthday = false
    /// One of the system's that is shared; only the open edition can tell.
    var shared = false
    var color: Color {
        EventColors.color(rgb)
    }
}

/// Names and colours the person gave to calendars of servers the app reads
/// itself. The server is not asked to change: the calendar looks different
/// on this device only.
enum CalendarOverrides {
    private static let key = "calendarOverrides"
    static func all() -> [String: [String: Any]] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Any]] ?? [:]
    }
    static func title(_ id: String) -> String? { all()[id]?["title"] as? String }
    static func rgb(_ id: String) -> [Double]? { all()[id]?["rgb"] as? [Double] }
    /// The server took the name and colour itself: the device's own copy no longer says otherwise.
    static func clear(_ id: String) {
        var map = all()
        map[id] = nil
        UserDefaults.standard.set(map, forKey: key)
    }
    static func set(_ id: String, title: String?, rgb: [Double]?) {
        var map = all()
        var entry = map[id] ?? [:]
        if let title { entry["title"] = title }
        if let rgb { entry["rgb"] = rgb }
        map[id] = entry
        UserDefaults.standard.set(map, forKey: key)
    }
}

struct CalSource: Identifiable {
    let id: String
    let title: String
    let calendars: [CalInfo]
}

/// The calendar tab's data: what the system calendar holds, for a window of
/// months around today. EventKit is read on a worker; the main actor only holds
/// the result.
@Observable @MainActor
final class CalendarStore {
    enum Access { case unknown, granted, denied }

    private(set) var access: Access = .unknown
    private(set) var sources: [CalSource] = []
    /// Counts the changes of `days`: cheaper to compare than all the events of a week.
    private(set) var daysVersion = 0
    private(set) var days: [Date: [CalEvent]] = [:] {
        didSet {
            daysVersion += 1
            EventClock.shared.follow(eventsOfToday)
            DayBrief.changed()
            #if os(iOS)
            if CalendarIsland.anyOn { LiveEvents.scheduleSync() }
            #endif
        }
    }

    var eventsOfToday: [CalEvent] { days[Calendar.current.startOfDay(for: .now)] ?? [] }

    /// Calendars switched off in the "Calendars" sheet.
    var hidden: Set<String> {
        didSet {
            shareWithOthers()
            UserDefaults.standard.set(hidden.sorted(), forKey: "calendarHidden")
            #if os(iOS)
            tellWidgets()
            #endif
            reloadSoon()
        }
    }
    /// Out of sight while a Focus is on: every calendar that was not chosen for it.
    var focusOff: Set<String> {
        let focus = FocusView.shared
        guard let on = focus.calendars, !focus.ignored else { return [] }
        return Set(sources.flatMap(\.calendars).map(\.id)).subtracting(on)
    }
    var hiddenNow: Set<String> { hidden.union(focusOff) }

    func focusChanged() {
        #if os(iOS)
        tellWidgets()
        #endif
        guard loadedYears != nil else { return }
        reloadSoon()
    }

    /// What keeps the person busy, also in the calendars a Focus has put out of sight.
    func busyEvents(from: Date, to: Date) async -> [CalEvent] {
        let off = hidden
        let own = systemOn ? await Task.detached(priority: .userInitiated) { Self.fetch(from: from, to: to, hidden: off, declined: false) }.value : []
        return own + remoteCache.filter { $0.end > from && $0.start < to }
    }

    /// What the menu of the calendar's tab asked for.
    enum Wish { case today, calendars, invitations }
    var wish: Wish?
    var showDeclined: Bool {
        didSet {
            UserDefaults.standard.set(showDeclined, forKey: "calendarShowDeclined")
            reloadSoon()
        }
    }
    /// Apple's own Calendar is an add-on: the app's calendar works without it,
    /// and the system is asked for access only when this is switched on.
    var useSystem: Bool {
        didSet {
            guard useSystem != oldValue else { return }
            UserDefaults.standard.set(useSystem, forKey: "calendarUseSystem")
            #if os(iOS)
            tellWidgets()
            #endif
            if useSystem { Task { await turnOnSystem() } } else { reloadSoon() }
        }
    }
    #if os(iOS)
    /// The widgets that mirror the app show what is switched on here, and nothing else.
    private func tellWidgets() {
        SharedCalendarPrefs.set(hidden: hiddenNow, system: useSystem)
        WidgetCenter.shared.reloadAllTimelines()
    }
    #endif
    /// The system refused access when it was asked for: the screen offers Settings.
    var needsSettings = false
    /// Whether the system's calendars are being read at all.
    var systemOn: Bool { useSystem && access == .granted }

    /// One store for the whole app: the calendar tab and the search both read it.
    static let shared = CalendarStore()

    /// An event the Dynamic Island asked to be shown (its id as the island knows it); the calendar
    /// screen opens it once it has the events and clears this.
    var pendingEventID: String?

    /// The event with this id as the island names it: the event's own id and its start.
    func event(islandID id: String) -> CalEvent? {
        for list in days.values {
            if let e = list.first(where: { $0.id == id || "\($0.eventID)|\(Int($0.start.timeIntervalSince1970))" == id }) { return e }
        }
        #if os(iOS)
        if let alert = AlertIsland.parse(id) {
            return remoteCache.first { $0.start == alert.start && ShortIsland.digest($0.eventID) == alert.digest }
        }
        #endif
        return nil
    }

    /// A link to an event: the id the app gives it, or the id the system gives it and its start, as another app knows
    /// them. The calendar goes to the day at once and opens the event as soon as it has it.
    func open(link url: URL) {
        let id = CalendarLink.eventID(in: url), start = CalendarLink.start(in: url)
        pendingEventID = id.map { id in start.map { "\(id)|\(Int($0.timeIntervalSince1970))" } ?? id }
        guard let start else { return }
        requestedDay = start
        Task { await ensure(around: Calendar.current.component(.year, from: start)) }
    }

    /// The calendars the app keeps itself, as files for other apps, when the person wants that.
    func shareWithOthers() {
        #if os(macOS)
        // Not before the events are there: the files would be emptied at every start.
        guard CalendarShare.shared.folder != nil, remoteRead, !sources.isEmpty else { return }
        let (calendars, events) = forOthers()
        CalendarShare.shared.write(calendars, events)
        #endif
    }

    #if os(macOS)
    func forOthers() -> (calendars: [CalInfo], events: [CalEvent]) {
        let cal = Calendar.current, today = cal.startOfDay(for: .now)
        let from = cal.date(byAdding: .day, value: -60, to: today)!, to = cal.date(byAdding: .day, value: 400, to: today)!
        let own = sources.flatMap { source in source.calendars.filter { (source.id.hasPrefix("dav|") || $0.id == ContactBirthday.calendarID) && !hidden.contains($0.id) } }
        let events = (remoteCache + birthdayEvents(cal.component(.year, from: from)...cal.component(.year, from: to)))
            .filter { $0.end >= from && $0.start < to && $0.reply != .declined && !$0.cancelled }
        return (own, events)
    }
    #endif

    /// The years whose events are loaded. The calendar scrolls over three
    /// centuries; only the years near the one on screen are read, and more are
    /// read as the person scrolls toward them.
    private(set) var loadedYears: ClosedRange<Int>?
    @ObservationIgnored private var loading = false

    /// A day Siri or a link asked to see; the calendar screen goes there and clears it.
    var requestedDay: Date?

    /// What went wrong with a calendar on a server (a change refused, an event
    /// changed meanwhile); the screens show it once and clear it.
    var notice: String?
    /// The event cut or copied on the page. A cut one stays where it is, pale, until it is pasted.
    struct Clip: Equatable { let event: CalEvent; let cut: Bool }
    var clip: Clip?
    /// The events read from calendar servers (CalDAV), for the years held.
    @ObservationIgnored private var remoteCache: [CalEvent] = []
    @ObservationIgnored private var incoming: [(event: InstantLink.Event, drawn: CalEvent, at: Date)] = []
    @ObservationIgnored private var remoteRead = false
    /// What this device wrote itself, and the events as those writes left them.
    @ObservationIgnored private let versions = OwnVersions()
    @ObservationIgnored private var ownEvents: [String: CalEvent] = [:]
    /// While this person's own change is on its way to the server and back, what changes is not news.
    @ObservationIgnored private var quietUntil = Date.distantPast
    func quiet() { quietUntil = Date.now.addingTimeInterval(90) }
    @ObservationIgnored private var remoteBusy = false
    /// Years asked for from the servers while a read was already on its way: read next.
    @ObservationIgnored private var remoteAgain: ClosedRange<Int>?

    @ObservationIgnored let store = EKEventStore()
    @ObservationIgnored private var listening = false
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var drawingReminders: Task<Void, Never>?
    @ObservationIgnored private var systemReading: Task<Void, Never>?
    /// Who Apple's calendars are shared with, asked once for each until the system says that something changed.
    @ObservationIgnored private var sharingKnown: [String: CalendarSharing?] = [:]
    #if DEBUG
    /// For the check: how often the events were read, and how often a server was asked.
    @ObservationIgnored var readings = (events: 0, servers: 0)
    #endif

    init() {
        let saved = Set(UserDefaults.standard.stringArray(forKey: "calendarHidden") ?? [])
        hidden = saved
        showDeclined = UserDefaults.standard.bool(forKey: "calendarShowDeclined")
        chosenDefaultCalendar = UserDefaults.standard.string(forKey: "defaultEventCalendar") ?? ""
        // Off until somebody switches the lasting access on: the leave given for an import is no such wish.
        useSystem = UserDefaults.standard.bool(forKey: "calendarUseSystem")
        #if os(iOS)
        // An older version told the widgets less: once told, they are drawn again.
        let before = SharedCalendarPrefs.system
        SharedCalendarPrefs.set(hidden: saved, system: useSystem)
        if before != useSystem { WidgetCenter.shared.reloadAllTimelines() }
        #endif
    }

    /// The settings came from another device: what was read at launch is read again.
    func adoptSettings() {
        let d = UserDefaults.standard
        hidden = Set(d.stringArray(forKey: "calendarHidden") ?? [])
        showDeclined = d.bool(forKey: "calendarShowDeclined")
        chosenDefaultCalendar = d.string(forKey: "defaultEventCalendar") ?? ""
        settingsChanged()
    }

    /// The years to hold around a year on screen: that year, one before, two after.
    static func window(around year: Int) -> ClosedRange<Int> {
        max(MonthIndex.firstYear, year - 1)...min(MonthIndex.lastYear, year + 2)
    }

    // MARK: Access

    /// Finds out whether the system calendar may be read. Never asks: the app's
    /// own calendar does not need it.
    func prepare() async {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: access = .granted
        case .notDetermined: access = .unknown
        default: access = .denied
        }
    }

    /// The person switched Apple Calendar on: ask now, and switch it back off
    /// (with a way to Settings) when the system says no.
    private func turnOnSystem() async {
        if EKEventStore.authorizationStatus(for: .event) == .notDetermined {
            _ = try? await store.requestFullAccessToEvents()
        }
        await prepare()
        if access == .granted {
            await reload()
        } else {
            useSystem = false
            needsSettings = true
        }
    }

    func start() async {
        // Once: the calendar tab opening again must not read everything again.
        guard !listening else { return }
        // Claimed before the first await: the Calendar tab and the root view both ask
        // at launch, and two starts read everything twice and overwrote each other.
        listening = true
        await prepare()
        #if DEBUG
        if systemOn, ProcessInfo.processInfo.arguments.contains("-gmSeedCalendar") { seedDemo() }
        #endif
        birthdays = await ContactBirthday.read()
        refreshCalendars()
        await ensure(around: Calendar.current.component(.year, from: .now))
        // A card was changed in Contacts, or access to them was just given.
        Task {
            for await _ in NotificationCenter.default.notifications(named: .CNContactStoreDidChange) { await ContactSuggestions.shared.forget(); reloadSoon() }
        }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-gmFakeEvents") { injectFakeEvents() }
        #endif
        Task { await RemindersStore.shared.reload() }
        // Anything changed in the system calendar (a sync, another app).
        Task { await RemindersStore.shared.watchSettings() }
        for await _ in NotificationCenter.default.notifications(named: .EKEventStoreChanged) {
            systemChanged()
            RemindersStore.shared.reloadSoon()
        }
        listening = false
    }

    /// Waits for the calendars to be read, also where no window has asked for them yet (the app woken in the background).
    /// `start` itself goes on watching for changes and does not come back.
    func ready() async {
        if !listening { Task { await start() } }
        for _ in 0..<80 where loadedYears == nil { try? await Task.sleep(for: .milliseconds(100)) }
    }

    // MARK: Loading

    /// Something was changed through the store; read again soon.
    func noteChanged() { reloadSoon() }

    /// Reminders changed, no event did: only they are drawn again. Neither the events are read nor any server asked.
    func remindersChanged() {
        // Also what was changed here, with no server to be asked for it.
        AccountCopy.reminders.soon()
        // Nothing read yet (the app woken in the background): the widgets and alerts wait for the events too.
        guard loadedYears != nil else { return reloadSoon() }
        OwnCloud.shared.changed()
        drawingReminders?.cancel()
        drawingReminders = Task {
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            let drawn = sources.first { $0.id == "reminders" }?.calendars ?? []
            let lists = RemindersStore.shared.lists
            if drawn.map(\.id) != lists.map({ "rem|" + $0.id }) || zip(drawn, lists).contains(where: { $0.title != $1.title || $0.rgb != $1.rgb || $0.writable != $1.writable }) { refreshCalendars() }
            rebuildRemote()
            shareWithWidgets()
            SpotlightIndex.changed()
        }
    }

    /// The system's calendars changed (also after every reminder written there): the servers' events are not concerned.
    private func systemChanged() {
        sharingKnown = [:]
        systemReading?.cancel()
        systemReading = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await reload(network: false)
        }
    }

    /// Another device brought something for the calendars of the app's own: what is here is drawn again, no server is asked.
    func ownCame() {
        ownPending?.cancel()
        ownPending = Task {
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
            refreshCalendars()
            guard let years = loadedYears else { return }
            let all = await loadRemote(years, network: false)
            if !Task.isCancelled { applyRemote(all, years: years) }
        }
    }
    @ObservationIgnored private var ownPending: Task<Void, Never>?

    /// A copy from another account wrote into the app's own calendars.
    func ownCopied() {
        OwnCloud.shared.changed()
        ownCame()
    }

    private func reloadSoon() {
        OwnCloud.shared.changed()
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await reload()
        }
    }

    /// Reads everything again, for the years already held (a sync, another app,
    /// a calendar switched on or off).
    /// The app came back to the front: what other people changed on the servers meanwhile is read now
    /// (and, for shared calendars, told), if the calendar was opened at all.
    func refreshOnReturn() async {
        guard loadedYears != nil else { return }
        await reload()
    }

    func reload(network: Bool = true) async {
        #if DEBUG
        readings.events += 1
        #endif
        birthdays = await ContactBirthday.read()
        refreshCalendars()
        var years = loadedYears ?? Self.window(around: Calendar.current.component(.year, from: .now))
        while true {
            let grouped = await Self.group(await fetchYears(years))
            // Another year was loaded while this was reading: what was read is too
            // narrow now, and writing it would drop that year's events. Read again.
            if let now = loadedYears, now != years { years = now; continue }
            days = grouped
            loadedYears = years
            break
        }
        rebuildRemote()
        if network { refreshRemote(years) }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-gmFakeEvents") { injectFakeEvents() }
        #endif
    }

    /// Makes sure the years around one are loaded; called as the screens move.
    func ensure(around year: Int) async {
        wanted = year
        guard !loading else { return }
        loading = true
        defer { loading = false }
        while let y = wanted {
            wanted = nil
            await extend(to: Self.window(around: y))
        }
    }
    @ObservationIgnored private var wanted: Int?

    private func extend(to want: ClosedRange<Int>) async {
        if let have = loadedYears, have.contains(want.lowerBound), have.contains(want.upperBound) { return }
        if let have = loadedYears, want.overlaps(have), have.count + want.count < 14 {
            var before: [CalEvent] = [], after: [CalEvent] = []
            if want.lowerBound < have.lowerBound {
                before = await fetchYears(want.lowerBound...(have.lowerBound - 1))
            }
            if want.upperBound > have.upperBound {
                after = await fetchYears((have.upperBound + 1)...want.upperBound)
            }
            // Merged into what is there NOW (a reload may have finished meanwhile), with
            // no await between reading `days` and writing it.
            var next = days
            Self.merge(into: &next, before)
            Self.merge(into: &next, after)
            days = next
            let now = loadedYears ?? have
            loadedYears = min(now.lowerBound, want.lowerBound)...max(now.upperBound, want.upperBound)
            refreshRemote(loadedYears ?? want)
        } else if loadedYears != want {
            days = await Self.group(await fetchYears(want))
            loadedYears = want
            rebuildRemote()
            refreshRemote(want)
        }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-gmFakeEvents") { injectFakeEvents() }
        #endif
    }

    private func fetchYears(_ years: ClosedRange<Int>) async -> [CalEvent] {
        guard systemOn else { return [] }
        let cal = Calendar.current
        let from = cal.date(from: DateComponents(year: years.lowerBound, month: 1, day: 1)) ?? .now
        let to = cal.date(from: DateComponents(year: years.upperBound + 1, month: 1, day: 1)) ?? .now
        let off = hiddenNow, declined = showDeclined
        let found = await Task.detached(priority: .userInitiated) {
            Self.fetch(from: from, to: to, hidden: off, declined: declined)
        }.value
        DebugLog.write("cal fetch \(years): \(found.count) system events, hidden=\(off.count)")
        return found
    }


    func refreshCalendars() {
        // Every calendar the system lists, by account, as the system calendar
        // does: the phone's own, each account, and "Other" for subscriptions
        // and birthdays.
        if systemOn { store.refreshSourcesIfNecessary() }
        let all = systemOn ? store.calendars(for: .event) : []
        var local: [CalInfo] = [], other: [CalInfo] = []
        var accountsByID: [String: (title: String, list: [CalInfo])] = [:]
        for c in all {
            let type = c.type
            let special = type == .subscription || type == .birthday
            var info = CalInfo(id: c.calendarIdentifier, title: c.title, rgb: Self.rgb(c.cgColor))
            info.writable = c.allowsContentModifications
            info.special = special
            info.birthday = type == .birthday
            info.shared = !special && appleSharing(c) != nil
            info.renamable = c.allowsContentModifications && !special
            info.deletable = c.allowsContentModifications && !special && !c.isImmutable
            if special || c.source.sourceType == .subscribed || c.source.sourceType == .birthdays {
                other.append(info)
            } else if c.source.sourceType == .local {
                local.append(info)
            } else {
                accountsByID[c.source.sourceIdentifier, default: (c.source.title, [])].list.append(info)
            }
        }
        let byName: (CalInfo, CalInfo) -> Bool = { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        var out: [CalSource] = []
        if !local.isEmpty {
            out.append(CalSource(id: "local", title: AppleOwn.calendars, calendars: local.sorted(by: byName)))
        }
        out += accountsByID
            .map { CalSource(id: $0.key, title: $0.value.title, calendars: $0.value.list.sorted(by: byName)) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        out += remoteSources()
        // The lists of reminders, to show or hide among the events.
        let reminderLists = RemindersStore.shared.lists
        if !reminderLists.isEmpty {
            out.append(CalSource(id: "reminders", title: String(localized: "Напоминания"), calendars: reminderLists.map {
                var info = CalInfo(id: "rem|" + $0.id, title: $0.title, rgb: $0.rgb)
                info.writable = $0.writable
                info.renamable = true
                return info
            }))
        }
        if showsOwnBirthdays {
            var info = CalInfo(id: ContactBirthday.calendarID,
                               title: CalendarOverrides.title(ContactBirthday.calendarID) ?? String(localized: "Дни рождения"), rgb: birthdayColor)
            info.writable = false
            info.special = true
            info.birthday = true
            other.append(info)
        }
        if !other.isEmpty {
            out.append(CalSource(id: "other", title: String(localized: "Другие"), calendars: other.sorted(by: byName)))
        }
        sources = out
        // The system asks which notices a Focus silences when none of this is loaded.
        UserDefaults.standard.set(out.flatMap(\.calendars).map(\.id), forKey: FocusView.knownCalendars)
        shareWithOthers()
    }

    /// The calendars of the device's accounts, for whoever chooses which of them show here.
    var appleSources: [CalSource] {
        guard systemOn else { return [] }
        let known = Set(store.calendars(for: .event).map(\.calendarIdentifier))
        return sources.compactMap { s in
            let list = s.calendars.filter { known.contains($0.id) }
            return list.isEmpty ? nil : CalSource(id: s.id, title: s.title, calendars: list)
        }
    }

    /// Who one of the system's calendars is shared with; nil when it is not, or this edition cannot tell.
    func appleSharing(of id: String) -> CalendarSharing? {
        systemOn ? store.calendar(withIdentifier: id).flatMap(appleSharing) : nil
    }

    private func appleSharing(_ c: EKCalendar) -> CalendarSharing? {
        #if GM_OPEN
        if let known = sharingKnown[c.calendarIdentifier] { return known }
        let now = GMAppleExtras.sharing(of: c).flatMap(CalendarSharing.init(apple:))
        sharingKnown.updateValue(now, forKey: c.calendarIdentifier)
        return now
        #else
        nil
        #endif
    }

    // MARK: Birthdays

    private(set) var birthdays: [ContactBirthday] = []

    /// Their calendar is switched off, the app's own or the system's.
    var birthdaysHidden: Bool {
        let off = hiddenNow
        return off.contains(ContactBirthday.calendarID) || systemOn && store.calendars(for: .event).contains { $0.type == .birthday && off.contains($0.calendarIdentifier) }
    }

    /// The system's calendar has the birthdays of the same contacts: shown once, not twice.
    private var showsOwnBirthdays: Bool {
        !birthdays.isEmpty && !(systemOn && store.calendars(for: .event).contains { $0.type == .birthday })
    }

    private var birthdayColor: [Double] { CalendarOverrides.rgb(ContactBirthday.calendarID) ?? [0.55, 0.60, 0.70] }

    private func birthdayEvents(_ years: ClosedRange<Int>) -> [CalEvent] {
        guard showsOwnBirthdays, !hiddenNow.contains(ContactBirthday.calendarID) else { return [] }
        let color = birthdayColor
        return years.flatMap { year in birthdays.compactMap { $0.event(in: year, rgb: color) } }
    }

    // MARK: Calendars themselves

    /// The accounts a new calendar can be put in: the app's own, each mailbox whose server has a
    /// calendar (`dav|<account>`), and the accounts of the system calendar when it is on.
    var accountsForNewCalendar: [(id: String, title: String)] {
        var out: [(id: String, title: String)] = [("dav|local", OwnPart.calendars.name)]
        out += MailStore.shared.allAccounts.filter(\.useCalendar).map { ("dav|" + $0.id, MailStore.shared.name(of: $0)) }
        guard systemOn else { return out }
        for source in store.sources {
            guard source.sourceType != .birthdays, source.sourceType != .subscribed else { continue }
            let has = !source.calendars(for: .event).isEmpty
            guard has || source.sourceType == .local else { continue }
            let title = source.sourceType == .local ? AppleOwn.calendars : source.title
            out.append((source.sourceIdentifier, title))
        }
        return out
    }

    var defaultAccountForNewCalendar: String? {
        systemOn ? store.defaultCalendarForNewEvents?.source.sourceIdentifier : "dav|local"
    }

    private static func hex(_ rgb: [Double]) -> String {
        String(format: "#%02X%02X%02X", Int((rgb[0] * 255).rounded()), Int((rgb[1] * 255).rounded()), Int((rgb[2] * 255).rounded()))
    }

    private static func explainCalendar(_ error: Error) -> String {
        if case MailError.Protocol(let message) = error { return message.prefix(1).uppercased() + message.dropFirst() }
        return String(localized: "Не получилось. Проверьте сеть и права на календарь.")
    }

    /// A new calendar in the app's own, a server's or the system's account. Nil when it worked,
    /// else what to tell the person.
    func create(calendar title: String, rgb: [Double], in accountID: String?) async -> String? {
        guard let accountID, accountID.hasPrefix("dav|") || !systemOn else {
            return addCalendar(title: title, rgb: rgb, in: accountID) ? nil : String(localized: "Не получилось сохранить")
        }
        let account = accountID.hasPrefix("dav|") ? String(accountID.dropFirst(4)) : "local"
        do {
            _ = try await MailStore.shared.engine.calendarCreate(accountId: account, name: title, colorHex: Self.hex(rgb))
            refreshCalendars()
            reloadSoon()
            return nil
        } catch {
            return Self.explainCalendar(error)
        }
    }

    /// Name and colour of a calendar of the app or of a server. A server that refuses the change
    /// leaves the calendar as it is there and looking as the person chose on this device only.
    func update(calendar id: String, title: String?, rgb: [Double]) async -> Bool {
        guard let p = Self.parts(of: id) else { return edit(calendar: id, title: title, rgb: rgb) }
        let name = title ?? (sources.flatMap(\.calendars).first { $0.id == id }?.title ?? "")
        do {
            try await MailStore.shared.engine.calendarUpdate(accountId: p.account, calendarId: p.calendar, name: name, colorHex: Self.hex(rgb))
            CalendarOverrides.clear(id)
        } catch {
            CalendarOverrides.set(id, title: title, rgb: rgb)
        }
        refreshCalendars()
        reloadSoon()
        return true
    }

    /// Delete a calendar of any kind with its events. Nil when it worked, else what to tell the person.
    func remove(calendar id: String) async -> String? {
        guard let p = Self.parts(of: id) else {
            return delete(calendar: id) ? nil : String(localized: "Не получилось удалить календарь")
        }
        do {
            try await MailStore.shared.engine.calendarDelete(accountId: p.account, calendarId: p.calendar)
            hidden.remove(id)
            remoteCache.removeAll { $0.calendarID == id }
            CalendarOverrides.clear(id)
            refreshCalendars()
            reloadSoon()
            return nil
        } catch {
            return Self.explainCalendar(error)
        }
    }

    /// The alerts again, after a calendar's alerts were switched on or off.
    /// The events the app itself rings for.
    var alertEvents: [CalEvent] { remoteCache }
    func refreshAlerts() { EventNotifier.reschedule(remoteCache) }

    /// What the server says about a calendar's sharing (nil when it could not be asked).
    func sharing(of id: String) async -> CalendarSharing? {
        guard let p = Self.parts(of: id) else { return nil }
        let info = try? await MailStore.shared.engine.calendarSharing(accountId: p.account, calendarId: p.calendar)
        if let info { CalendarChanges.note(id, shared: info.sharedWithMe || !info.people.isEmpty) }
        return info
    }

    /// Make the calendar public at a link or private again. The link (empty when private) and, on a
    /// failure, what to tell the person.
    func publish(calendar id: String, on: Bool) async -> (link: String, problem: String?) {
        guard let p = Self.parts(of: id) else { return ("", nil) }
        do {
            let link = try await MailStore.shared.engine.calendarPublish(accountId: p.account, calendarId: p.calendar, on: on)
            return (link, nil)
        } catch {
            return ("", Self.explainCalendar(error))
        }
    }

    func share(calendar id: String, with address: String, readOnly: Bool) async -> String? {
        guard let p = Self.parts(of: id) else { return nil }
        do {
            try await MailStore.shared.engine.calendarShare(accountId: p.account, calendarId: p.calendar, address: address, readOnly: readOnly)
            return nil
        } catch {
            return Self.explainCalendar(error)
        }
    }

    func unshare(calendar id: String, with address: String) async -> String? {
        guard let p = Self.parts(of: id) else { return nil }
        do {
            try await MailStore.shared.engine.calendarUnshare(accountId: p.account, calendarId: p.calendar, address: address)
            return nil
        } catch {
            return Self.explainCalendar(error)
        }
    }

    /// The calendar as an `.ics` file in the temporary folder, to send or keep.
    func exportFile(calendar id: String, name: String) -> URL? {
        guard let p = Self.parts(of: id),
              let ics = try? MailStore.shared.engine.calendarExport(accountId: p.account, calendarId: p.calendar) else { return nil }
        let safe = name.replacingOccurrences(of: "/", with: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safe).ics")
        do { try ics.write(to: url, atomically: true, encoding: .utf8) } catch { return nil }
        return url
    }

    /// Name and colour of a calendar; false if the system refused.
    @discardableResult
    func edit(calendar id: String, title: String?, rgb: [Double]) -> Bool {
        if id.hasPrefix("rem|") {
            if let list = RemindersStore.shared.list(String(id.dropFirst(4))) {
                RemindersStore.shared.edit(list, title: title ?? list.title, rgb: rgb)
            }
            return true
        }
        if Self.isRemote(id) || id == ContactBirthday.calendarID {
            CalendarOverrides.set(id, title: title, rgb: rgb)
            refreshCalendars()
            reloadSoon()
            return true
        }
        guard let cal = store.calendar(withIdentifier: id) else { return false }
        if let title, cal.allowsContentModifications, !title.isEmpty, cal.title != title { cal.title = title }
        if zip(Self.rgb(cal.cgColor), rgb).contains(where: { abs($0 - $1) > 0.01 }) { cal.cgColor = CGColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1) }
        do {
            try store.saveCalendar(cal, commit: true)
        } catch {
            return false
        }
        refreshCalendars()
        reloadSoon()
        return true
    }

    /// Follows a calendar by its address. Nil when it worked, else what to tell the person.
    func subscribe(url: String, name: String) async -> String? {
        do {
            _ = try await MailStore.shared.engine.calendarSubscribe(url: url, name: name, colorHex: "")
            refreshCalendars()
            reloadSoon()
            return nil
        } catch {
            return String(localized: "Не удалось загрузить календарь. Проверьте адрес и сеть.")
        }
    }

    /// The names of the calendars followed by address (a country's holidays is one).
    func subscriptionNames() -> Set<String> {
        Set(((try? MailStore.shared.engine.calendarCachedCalendars(accountId: "subs")) ?? []).map(\.name))
    }

    @discardableResult
    func delete(calendar id: String) -> Bool {
        if let p = Self.parts(of: id), p.account == "subs" {
            do { try MailStore.shared.engine.calendarUnsubscribe(calendarId: p.calendar) } catch { return false }
            hidden.remove(id)
            remoteCache.removeAll { $0.calendarID == id }
            refreshCalendars()
            reloadSoon()
            return true
        }
        guard let cal = store.calendar(withIdentifier: id) else { return false }
        do { try store.removeCalendar(cal, commit: true) } catch { return false }
        hidden.remove(id)
        refreshCalendars()
        reloadSoon()
        return true
    }

    @discardableResult
    func addCalendar(title: String, rgb: [Double], in sourceID: String?) -> Bool {
        let source = store.sources.first { $0.sourceIdentifier == sourceID } ?? store.defaultCalendarForNewEvents?.source
        guard let source else { return false }
        let cal = EKCalendar(for: .event, eventStore: store)
        cal.title = title
        cal.cgColor = CGColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        cal.source = source
        do { try store.saveCalendar(cal, commit: true) } catch { return false }
        refreshCalendars()
        reloadSoon()
        return true
    }

    nonisolated private static func group(_ events: [CalEvent]) -> [Date: [CalEvent]] {
        var map: [Date: [CalEvent]] = [:]
        merge(into: &map, events)
        return map
    }

    /// Puts each event on every day it covers, once.
    nonisolated private static func merge(into map: inout [Date: [CalEvent]], _ events: [CalEvent]) {
        let cal = Calendar.current
        var touched = Set<Date>()
        for event in events {
            var day = cal.startOfDay(for: event.start)
            // An all-day event ends at 23:59:59 of its last day; one second less
            // keeps a 00:00 end from spilling onto the next day.
            let last = cal.startOfDay(for: event.end > event.start ? event.end.addingTimeInterval(-1) : event.start)
            var guardCount = 0
            while day <= last, guardCount < 400 {
                if map[day]?.contains(where: { $0.id == event.id }) != true {
                    map[day, default: []].append(event)
                    touched.insert(day)
                }
                guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
                day = next
                guardCount += 1
            }
        }
        for key in touched {
            map[key]?.sort {
                if $0.allDay != $1.allDay { return $0.allDay }
                return $0.start < $1.start
            }
        }
    }

    /// Runs off the main actor with its own store: EventKit's lookups block.
    nonisolated private static func fetch(from: Date, to: Date, hidden: Set<String>, declined: Bool) -> [CalEvent] {
        let s = EKEventStore()
        // Right after launch the system may not have listed its calendars yet: an empty
        // answer then would be drawn as "no events" and stay so. Ask a few times.
        var calendars = s.calendars(for: .event).filter { !hidden.contains($0.calendarIdentifier) }
        var tries = 0
        while calendars.isEmpty, tries < 6 {
            Thread.sleep(forTimeInterval: 0.4)
            s.reset()
            calendars = s.calendars(for: .event).filter { !hidden.contains($0.calendarIdentifier) }
            tries += 1
        }
        guard !calendars.isEmpty else { return [] }
        // EventKit answers for at most four years at a time, and slowly for long
        // ranges: ask a year at a time. An event across a seam is met twice.
        var seen = Set<String>()
        var out: [CalEvent] = []
        var from0 = from
        let cal = Calendar.current
        while from0 < to {
            let next = min(cal.date(byAdding: .year, value: 1, to: from0) ?? to, to)
            let predicate = s.predicateForEvents(withStart: from0, end: next, calendars: calendars)
            for event in s.events(matching: predicate) {
                let item = make(event)
                if item.reply == .declined && !declined { continue }
                if seen.insert(item.id).inserted { out.append(item) }
            }
            from0 = next
        }
        return out
    }

    nonisolated private static func make(_ event: EKEvent) -> CalEvent {
        let me = event.attendees?.first { $0.isCurrentUser }
        let reply: CalEvent.Reply
        switch me?.participantStatus {
        case .none: reply = .none
        case .some(.pending): reply = .pending
        case .some(.accepted): reply = .accepted
        case .some(.tentative): reply = .tentative
        case .some(.declined): reply = .declined
        default: reply = .none
        }
        let kind = event.calendar.type
        let id = event.eventIdentifier ?? UUID().uuidString
        var made = CalEvent(
            id: "\(id)|\(Int(event.startDate.timeIntervalSince1970))",
            eventID: id,
            title: event.title ?? "",
            start: event.startDate,
            end: event.endDate ?? event.startDate,
            allDay: event.isAllDay,
            location: event.location ?? "",
            notes: event.notes ?? "",
            organizer: event.organizer?.name ?? "",
            calendarID: event.calendar.calendarIdentifier,
            rgb: rgb(event.calendar.cgColor),
            reply: reply,
            isSpecial: kind == .subscription || kind == .birthday,
            editable: event.calendar.allowsContentModifications && kind != .subscription && kind != .birthday
                && !event.isAllDay && Calendar.current.isDate(event.startDate, inSameDayAs: (event.endDate ?? event.startDate).addingTimeInterval(-1)))
        made.isBirthday = kind == .birthday
        made.isHoliday = event.isAllDay && !event.calendar.allowsContentModifications && kind != .birthday && AllDaySign.holdsHolidays(event.calendar.title)
        return made
    }

    nonisolated static func rgb(_ color: CGColor?) -> [Double] {
        guard let color else { return [0.5, 0.5, 0.5] }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        #if os(iOS)
        UIColor(cgColor: color).getRed(&r, green: &g, blue: &b, alpha: &a)
        #else
        (NSColor(cgColor: color)?.usingColorSpace(.sRGB))?.getRed(&r, green: &g, blue: &b, alpha: &a)
        #endif
        return [Double(r), Double(g), Double(b)]
    }

    #if DEBUG
    /// For checking the screen in the simulator, which has an empty calendar:
    #if DEBUG
    /// `-gmFakeEvents`: events drawn straight into the day lists, to look at the screens
    /// without a calendar account (nothing is written anywhere).
    private func injectFakeEvents() {
        let cal = Calendar.current
        let base = cal.date(from: DateComponents(year: 2026, month: 12, day: 1)) ?? .now
        func ev(_ d: Int, _ h: Int, _ title: String, _ rgb: [Double], allDay: Bool = false, days: Int = 1, special: Bool = false, minutes: Double = 60) -> (Date, CalEvent) {
            let day = cal.date(byAdding: .day, value: d - 1, to: base)!
            let start = allDay ? day : cal.date(bySettingHour: h, minute: 0, second: 0, of: day)!
            let end = allDay ? cal.date(byAdding: .day, value: days, to: day)! : start.addingTimeInterval(minutes * 60)
            var e = CalEvent(id: "fake\(d)\(title)\(h)", eventID: "fake\(title)\(d)", title: title, start: start, end: end, allDay: allDay,
                                  location: "", notes: "", organizer: "", calendarID: "fake", rgb: rgb, reply: .none,
                                  isSpecial: special, editable: false, remote: nil)
            e.isHoliday = special && title != "Clara's Birthday"
            e.isBirthday = special && !e.isHoliday
            return (day, e)
        }
        let blue = [0.04, 0.52, 1.0], orange = [1.0, 0.58, 0.0], green = [0.2, 0.8, 0.35], red = [0.85, 0.2, 0.2], purple = [0.7, 0.3, 0.9]
        var list: [(Date, CalEvent)] = [
            ev(1, 10, "Baukonstruktion", orange), ev(1, 11, "Material und Form…", green), ev(1, 15, "Café", blue),
            ev(3, 15, "Café", blue), ev(3, 16, "Kunstgeschichte", orange), ev(3, 17, "Web und IoT", orange),
            ev(8, 0, "Clara's Birthday", purple, allDay: true, special: true), ev(8, 10, "Material und Form…", green),
            ev(14, 0, "Familientreffen", blue, allDay: true, special: true), ev(14, 10, "Baukonstruktion", orange),
            ev(16, 15, "Café", blue), ev(21, 0, "Projekttage", red, allDay: true, days: 3),
            ev(21, 10, "Baukonstruktion", orange), ev(24, 0, "Heiligabend", [0.5, 0.5, 0.5], allDay: true, special: true),
            ev(25, 0, "Різдво Христове", orange, allDay: true, special: true),
        ]
        for (i, rgb) in [red, orange, [1.0, 0.8, 0.0], green, blue, purple, [0.635, 0.518, 0.369]].enumerated() { list.append(ev(22, 9 + 2 * i, "Colour \(i)", rgb, minutes: 90)) }
        list.append(ev(24, 15, "Baukonstruktion", orange, minutes: 90)); list.append(ev(24, 15, "Web", green, minutes: 90))
        // Two at once, one an answered invitation with an address: for the menu of a picked event.
        for (title, rgb, asked) in [("AT  Anna Muster", purple, true), ("Café", blue, false)] {
            let s = cal.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 15))!
            var e = CalEvent(id: "fakepair\(title)", eventID: "fakepair\(title)", title: title, start: s, end: s.addingTimeInterval(5400), allDay: false,
                             location: asked ? "Office, Musterstr. 8a, 10115 Berlin" : "", notes: asked ? "https://teams.microsoft.com/l/meetup-join/x" : "Schicht mit Anna tauschen", organizer: "",
                             calendarID: "fake", rgb: rgb, reply: asked ? .accepted : .none, isSpecial: false, editable: true, remote: nil)
            if asked { e.remote = RemoteRef(accountID: "fake", calendarID: "fake", uid: "fake", href: "fake", etag: "", recurrenceID: nil,
                                                      hasRepeat: false, rrule: "", url: "", readOnly: false) }
            list.append((cal.startOfDay(for: s), e))
        }
        if ProcessInfo.processInfo.arguments.contains("-gmFakeRepeating") {
            let day = cal.startOfDay(for: .now), s = cal.date(bySettingHour: min(max(cal.component(.hour, from: .now), 8), 20), minute: 0, second: 0, of: day)!
            list.append((day, CalEvent(id: "fakeweekly", eventID: "fakeweekly", title: "Made up weekly", start: s, end: s.addingTimeInterval(5400), allDay: false, location: "", notes: "", organizer: "",
                                       calendarID: "fake", rgb: orange, reply: .none, isSpecial: false, editable: true,
                                       remote: RemoteRef(accountID: "fake", calendarID: "fake", uid: "fakeweekly", href: "fakeweekly", etag: "", recurrenceID: nil, hasRepeat: true, rrule: "FREQ=WEEKLY", url: "", readOnly: false))))
        }
        // Today and tomorrow, whatever day it is.
        let today = (cal.dateComponents([.day], from: base, to: cal.startOfDay(for: .now)).day ?? 0) + 1
        list += [ev(today, 0, "Mia's visit", green, allDay: true), ev(today, 9, "Baukonstruktion", orange, minutes: 90), ev(today, 14, "Dentist", red), ev(today, 19, "Game night", purple, minutes: 150),
                 ev(today + 1, 10, "Kunstgeschichte", orange), ev(today + 1, 18, "Dinner with Tom", blue)]
        for h in 8...16 { list.append(ev(18, h, "Event \(h)", h % 2 == 0 ? blue : orange)) }
        var next = days.mapValues { $0.filter { !$0.id.hasPrefix("fake") && !$0.id.hasPrefix("stress") } }
        for (day, e) in list {
            if e.allDay {
                var d = day
                while d < e.end {
                    next[d, default: []].append(e)
                    d = cal.date(byAdding: .day, value: 1, to: d)!
                }
            } else {
                next[day, default: []].append(e)
            }
        }
        // `-gmStressEvents`: a calendar as full as a real one (3 to 6 events on every day of two years),
        // to measure the month list under a load like a person's own.
        if ProcessInfo.processInfo.arguments.contains("-gmStressEvents") {
            let colors = [blue, orange, green, red, purple]
            let titles = ["Baukonstruktion", "Material und Formgebung", "Quarterly Planning", "Büro Hamburg", "Mittagessen", "Teamgespräch", "Kunstgeschichte", "Zahnarzt Termin"]
            let first = cal.date(from: DateComponents(year: 2026, month: 1, day: 1))!
            for offset in 0..<730 {
                let day = cal.date(byAdding: .day, value: offset, to: first)!
                // Every third day something runs all day, now one and now three of them.
                if offset % 3 == 0 {
                    for k in 0...(offset / 3 % 3) {
                        let id = "stress\(offset)-all\(k)"
                        next[day, default: []].append(CalEvent(
                            id: id, eventID: id, title: "All day \(k + 1)", start: day, end: cal.date(byAdding: .day, value: 1, to: day)!, allDay: true, location: "", notes: "",
                            organizer: "", calendarID: "fake", rgb: colors[k], reply: .none, isSpecial: false, editable: false, remote: nil))
                    }
                }
                for k in 0..<(3 + offset % 4) {
                    let start = cal.date(bySettingHour: 8 + k * 2, minute: 0, second: 0, of: day)!
                    let id = "stress\(offset)-\(k)"
                    let e = CalEvent(id: id, eventID: id, title: "\(titles[(offset + k) % titles.count]) \(offset * 7 + k)", start: start, end: start.addingTimeInterval(3600),
                                     allDay: false, location: "", notes: "", organizer: "", calendarID: "fake", rgb: colors[(offset + k) % colors.count],
                                     reply: .none, isSpecial: false, editable: false, remote: nil)
                    next[day, default: []].append(e)
                }
            }
        }
        // `-gmFakeOverlaps`: the events Apple's Calendar was looked at with (`HourPlace`), today and tomorrow, and nothing else.
        if ProcessInfo.processInfo.arguments.contains("-gmFakeOverlaps") {
            let sets: [[(Int, Int, String)]] = [
                [(360, 420, "a00"), (375, 435, "a15"), (480, 540, "b00"), (510, 570, "b30"), (600, 660, "c00"), (645, 705, "c45"), (780, 1020, "d Long"), (810, 870, "d30"), (900, 960, "d120"), (910, 960, "d130")],
                [(360, 600, "e Long"), (420, 540, "e60"), (480, 540, "e120"), (600, 660, "Kunstgeschichte Probe"), (600, 660, "Kunstgeschichte Zwei"), (660, 780, "f Long"), (660, 720, "f Short"), (720, 780, "f Late"),
                 (840, 1020, "g Long"), (900, 960, "g60 one"), (900, 960, "g60 two"), (1080, 1140, "Drei Eins"), (1080, 1140, "Drei Zwei lang"), (1080, 1140, "Drei Drei lang")]]
            for (n, set) in sets.enumerated() {
                let day = cal.date(byAdding: .day, value: n, to: cal.startOfDay(for: .now))!
                next[day] = set.enumerated().map { k, e in
                    CalEvent(id: "fakeover\(n)-\(k)", eventID: "fakeover\(n)-\(k)", title: e.2, start: day.addingTimeInterval(Double(e.0) * 60), end: day.addingTimeInterval(Double(e.1) * 60),
                             allDay: false, location: "", notes: "", organizer: "", calendarID: "fake", rgb: green, reply: .none, isSpecial: false, editable: true, remote: nil)
                }
            }
        }
        for k in next.keys { next[k]?.sort { ($0.allDay != $1.allDay) ? $0.allDay : $0.start < $1.start } }
        days = next
    }
    #endif

    /// `-gmSeedCalendar` on the launch line adds a few events once.
    private func seedDemo() {
        guard let calendar = store.defaultCalendarForNewEvents,
              !store.events(matching: store.predicateForEvents(
                withStart: .now.addingTimeInterval(-86400 * 40), end: .now.addingTimeInterval(86400 * 40),
                calendars: [calendar])).contains(where: { $0.notes == "gm-demo" }) else { return }
        let cal = Calendar.current
        let today = cal.startOfDay(for: .now)
        let plan: [(Int, Int, Int, String, Bool)] = [
            (0, 9, 1, "Standup", false), (0, 15, 1, "Café", false), (0, 0, 0, "Birthday party", true),
            (1, 11, 2, "Dentist", false), (1, 14, 1, "Call with Anna", false), (1, 18, 1, "Gym", false), (1, 20, 1, "Dinner", false),
            (3, 10, 1, "Review", false), (5, 9, 3, "Workshop", false), (5, 13, 1, "Lunch", false),
            (-2, 10, 1, "Planning", false), (-7, 16, 1, "Mail release", false), (12, 12, 1, "Flight", false),
        ]
        for (offset, hour, length, title, allDay) in plan {
            guard let day = cal.date(byAdding: .day, value: offset, to: today) else { continue }
            let event = EKEvent(eventStore: store)
            event.calendar = calendar
            event.title = title
            event.notes = "gm-demo"
            event.isAllDay = allDay
            event.startDate = allDay ? day : (cal.date(bySettingHour: hour, minute: 0, second: 0, of: day) ?? day)
            event.endDate = allDay ? day : event.startDate.addingTimeInterval(Double(length) * 3600)
            try? store.save(event, span: .thisEvent, commit: false)
        }
        try? store.commit()
    }
    #endif


    // MARK: Calendars on servers (CalDAV)

    /// An id of a server's calendar among the ids of the system's calendars.
    nonisolated static func remoteID(_ account: String, _ calendar: String) -> String { "dav|\(account)|\(calendar)" }
    nonisolated static func isRemote(_ id: String) -> Bool { id.hasPrefix("dav|") }
    nonisolated static func parts(of id: String) -> (account: String, calendar: String)? {
        let p = id.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        return p.count == 3 && p[0] == "dav" ? (p[1], p[2]) : nil
    }

    private struct RemoteAccount {
        let id: String
        let title: String
    }

    /// What a calendar is called in a menu: its name, with its account added when another calendar has the same name
    /// (every account has a "Calendar", and three of them in a row cannot be told apart).
    func menuTitle(_ c: CalInfo, in source: CalSource) -> String {
        let same = writableSources.flatMap(\.calendars).filter { $0.title == c.title }.count
        return same > 1 ? "\(c.title) · \(source.title)" : c.title
    }

    /// The app's own calendar, then the accounts whose server calendars are on.
    /// The app's own calendars, switched off in the Settings app by whoever uses only their accounts' calendars.
    static var ownOn: Bool { UserDefaults.standard.object(forKey: "ownCalendarsOn") as? Bool ?? true }

    /// The Settings app changed what is shown: the system calendar, the app's own calendars.
    func settingsChanged() {
        if let wanted = UserDefaults.standard.object(forKey: "calendarUseSystem") as? Bool, wanted != useSystem { useSystem = wanted }
        let declined = UserDefaults.standard.bool(forKey: "calendarShowDeclined")
        if declined != showDeclined { showDeclined = declined }
        refreshCalendars()
        reloadSoon()
    }

    private var remoteAccounts: [RemoteAccount] {
        (Self.ownOn ? [RemoteAccount(id: "local", title: OwnPart.calendars.name)] : []) + [RemoteAccount(id: "subs", title: String(localized: "Подписки"))]
            + MailStore.shared.allAccounts.filter(\.useCalendar).map { RemoteAccount(id: $0.id, title: MailStore.shared.name(of: $0)) }
    }

    /// The server calendars last seen, by account (no network).
    private func remoteSources() -> [CalSource] {
        let engine = MailStore.shared.engine
        return remoteAccounts.compactMap { account in
            let list = ((try? engine.calendarCachedCalendars(accountId: account.id)) ?? []).filter(\.events)
            guard !list.isEmpty else { return nil }
            return CalSource(
                id: "dav|\(account.id)", title: account.title,
                calendars: list.map {
                    let id = Self.remoteID(account.id, $0.id)
                    let own = account.id == "local" && $0.id == "main" && $0.name == "Календарь" ? String(localized: "Календарь") : $0.name
                    var info = CalInfo(id: id, title: CalendarOverrides.title(id) ?? own,
                                       rgb: CalendarOverrides.rgb(id) ?? Self.rgb(hex: $0.colorHex))
                    info.writable = !$0.readOnly
                    info.remote = true
                    info.renamable = true
                    info.deletable = !(account.id == "local" && $0.id == "main")
                    return info
                })
        }
    }

    nonisolated static func rgb(hex: String) -> [Double] {
        let h = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard h.count >= 6, let v = UInt32(h.prefix(6), radix: 16) else { return [0.2, 0.5, 0.9] }
        return [Double((v >> 16) & 255) / 255, Double((v >> 8) & 255) / 255, Double(v & 255) / 255]
    }

    /// The calendars of a country's holidays among these.
    nonisolated private static func holidays(_ calendars: [CalendarSource]) -> Set<String> {
        Set(calendars.filter { $0.readOnly && AllDaySign.holdsHolidays($0.name) }.map(\.id))
    }

    nonisolated private static func event(_ r: CalendarEventRecord, color: [Double], me: Set<String> = [], holidays: Set<String> = []) -> CalEvent {
        let start = Date(timeIntervalSince1970: TimeInterval(r.startUnix))
        // A whole-day event ends one second before the next day starts.
        let end = r.allDay ? Date(timeIntervalSince1970: TimeInterval(r.endUnix) - 1) : Date(timeIntervalSince1970: TimeInterval(r.endUnix))
        var e = CalEvent(
            id: r.id, eventID: "dav|" + r.uid, title: r.title, start: start, end: max(end, start),
            allDay: r.allDay, location: r.location, notes: r.notes, organizer: r.organizer,
            calendarID: remoteID(r.accountId, r.calendarId), rgb: color, reply: reply(of: r, me: me), isSpecial: false,
            editable: !r.readOnly && !r.allDay && Calendar.current.isDate(start, inSameDayAs: max(end, start).addingTimeInterval(-1)),
            remote: RemoteRef(accountID: r.accountId, calendarID: r.calendarId, uid: r.uid, href: r.href, etag: r.etag,
                              recurrenceID: r.recurrenceIdUnix, hasRepeat: r.hasRepeat, rrule: r.rrule, url: r.url, readOnly: r.readOnly,
                              alarmMinutes: r.alarmMinutes >= 0 ? Int(r.alarmMinutes) : nil,
                              alarm2Minutes: r.alarm2Minutes >= 0 ? Int(r.alarm2Minutes) : nil, isPrivate: r.isPrivate, myComment: r.myComment,
                              travelMinutes: Int(r.travelMinutes),
                              attachments: r.attachments, timeZone: r.timeZone, replyByMail: r.replyByMail))
        e.attendees = r.attendees
        e.organizerEmail = r.organizerEmail
        e.showsFree = r.showsFree
        e.cancelled = r.status.uppercased() == "CANCELLED"
        e.isHoliday = holidays.contains(r.calendarId)
        return e
    }

    /// The person's own answer, read from the list of who is asked: none when
    /// they organise it or are not on it.
    nonisolated static func reply(of r: CalendarEventRecord, me: Set<String>) -> CalEvent.Reply {
        guard !r.attendees.isEmpty, !me.contains(r.organizerEmail.lowercased()),
              let mine = r.attendees.first(where: { me.contains($0.email.lowercased()) }) else { return .none }
        switch mine.status.uppercased() {
        case "ACCEPTED": return .accepted
        case "TENTATIVE": return .tentative
        case "DECLINED": return .declined
        default: return .pending
        }
    }

    /// Every address the person's mailboxes send from, in lower case.
    static var myAddresses: Set<String> {
        Set(MailStore.shared.allAccounts.map { $0.email.lowercased() }.filter { !$0.isEmpty })
    }

    /// Draws the server events again from what is held (after a local reload
    /// that started from the system's events alone).
    private func rebuildRemote() {
        guard let years = loadedYears else { return }
        var next = days
        let cal = Calendar.current
        func drawnApart(_ e: CalEvent) -> Bool { (e.remote != nil && !e.id.hasPrefix("fake")) || e.eventID.hasPrefix("incoming|") || e.eventID.hasPrefix("reminder|") || e.eventID.hasPrefix(ContactBirthday.eventPrefix) }
        for key in next.keys where next[key]?.contains(where: drawnApart) == true {
            next[key]?.removeAll(where: drawnApart)
        }
        let off = focusOff
        Self.merge(into: &next, withIncoming(remoteCache).filter { years.contains(cal.component(.year, from: $0.start)) && !off.contains($0.calendarID) })
        Self.merge(into: &next, RemindersStore.shared.calendarEvents(years: years, hidden: hidden))
        Self.merge(into: &next, birthdayEvents(years))
        days = next
    }

    private func applyRemote(_ events: [CalEvent], years: ClosedRange<Int>, fresh: Bool = false) {
        DebugLog.write("cal remote \(years): \(events.count) server events")
        // Deleted here, and this was read before the server took it off.
        let events = events.filter { !PendingDeletes.shared.hides($0) }
        let cal = Calendar.current
        if fresh, Date.now > quietUntil {
            CalendarChanges.announce(old: remoteCache.filter { years.contains(cal.component(.year, from: $0.start)) }, new: events,
                                     titles: Dictionary(uniqueKeysWithValues: sources.flatMap(\.calendars).map { ($0.id, $0.title) }))
        }
        remoteCache.removeAll { years.contains(cal.component(.year, from: $0.start)) }
        remoteCache += events
        remoteRead = true
        EventNotifier.reschedule(remoteCache)
        rebuildRemote()
        shareWithWidgets()
        SpotlightIndex.changed()
        AccountCopy.calendars.soon()
    }

    /// The coming weeks of the calendars the app keeps itself, for the widgets.
    private func shareWithWidgets() {
        let cal = Calendar.current
        let from = cal.startOfDay(for: .now).addingTimeInterval(-86_400)
        let to = from.addingTimeInterval(45 * 86_400)
        let thisYear = cal.component(.year, from: .now)
        // The app's own birthdays, when it shows them (none while the system's calendar has them).
        // Reminders of every list, done ones too: the hidden lists are known to the widget by themselves.
        let due = RemindersStore.shared.calendarEvents(years: thisYear...(thisYear + 1), hidden: [])
        let events = (remoteCache + birthdayEvents(thisYear...(thisYear + 1)) + due)
            .filter { $0.end >= from && $0.start < to && $0.reply != .declined && !$0.cancelled }
            .sorted { $0.start < $1.start }
            .prefix(600)
            .map { e in
                // The widget wants a whole-day event's end as the start of the day after.
                SharedCalendarEvents.Event(id: e.id, title: e.title, start: e.start, end: e.allDay ? e.end.addingTimeInterval(1) : e.end,
                                           allDay: e.allDay, rgb: e.rgb, calendarID: e.calendarID,
                                           special: e.isSpecial || e.calendarID.hasPrefix("dav|subs|"), pending: e.awaitsReply, reminder: e.isReminder ? true : nil, done: e.reminderDone == true ? true : nil,
                                           sign: e.allDay && !e.isReminder ? e.glyph : nil)
            }
        let names = sources.flatMap { source in
            source.calendars.filter { source.id.hasPrefix("dav|") || $0.id == ContactBirthday.calendarID }.map { SharedCalendarEvents.CalendarName(id: $0.id, title: $0.title, account: source.title) }
        }
        let lists = RemindersStore.shared.showInCalendar ? RemindersStore.shared.lists.map {
            SharedCalendarEvents.CalendarName(id: "rem|" + $0.id, title: $0.title, account: String(localized: "Напоминания"))
        } : []
        if SharedCalendarEvents.save(SharedCalendarEvents.Snapshot(events: Array(events), calendars: names + lists)) {
            WidgetCenter.shared.reloadAllTimelines()
        }
        shareWithOthers()
    }

    /// Reads the servers' events for some years: what is cached first, drawn at
    /// once, then what the server says now. Never waits on the network for the
    /// screen, and a server that cannot be reached leaves the cache on screen.
    private func refreshRemote(_ years: ClosedRange<Int>) {
        guard !remoteAccounts.isEmpty || !remoteCache.isEmpty else { return }
        Task {
            let cached = await loadRemote(years, network: false)
            applyRemote(cached, years: years)
            // A read already on its way would drop this one, and what the server has now
            // would never come: it is read right after instead.
            guard !remoteBusy else { remoteAgain = years; return }
            remoteBusy = true
            var next: ClosedRange<Int>? = years
            while let want = next {
                remoteAgain = nil
                let fresh = await loadRemote(want, network: true)
                applyRemote(fresh, years: want, fresh: true)
                next = remoteAgain
            }
            remoteBusy = false
            refreshCalendars()
            learnSharing()
        }
    }

    /// Which server calendars are shared, asked of the servers now and then (every few hours): "Show
    /// Changes" only watches those.
    private func learnSharing() {
        let key = "calendarSharedChecked"
        guard Date.now.timeIntervalSince1970 - UserDefaults.standard.double(forKey: key) > 6 * 3600 else { return }
        let ids = sources.filter { $0.id.hasPrefix("dav|") && $0.id != "dav|local" && $0.id != "dav|subs" }.flatMap(\.calendars).map(\.id)
        guard !ids.isEmpty else { return }
        UserDefaults.standard.set(Date.now.timeIntervalSince1970, forKey: key)
        Task { for id in ids { _ = await sharing(of: id) } }
    }

    private func loadRemote(_ years: ClosedRange<Int>, network: Bool) async -> [CalEvent] {
        let accounts = remoteAccounts
        guard !accounts.isEmpty else { return [] }
        #if DEBUG
        if network { readings.servers += accounts.count }
        #endif
        let cal = Calendar.current
        let from = Int64((cal.date(from: DateComponents(year: years.lowerBound, month: 1, day: 1)) ?? .now).timeIntervalSince1970)
        let to = Int64((cal.date(from: DateComponents(year: years.upperBound + 1, month: 1, day: 1)) ?? .now).timeIntervalSince1970)
        let off = hidden, declined = showDeclined, me = Self.myAddresses
        let engine = MailStore.shared.engine
        return await Task.detached(priority: .userInitiated) { () -> [CalEvent] in
            var out: [CalEvent] = []
            for account in accounts {
                var calendars = (try? engine.calendarCachedCalendars(accountId: account.id)) ?? []
                if network, let fresh = try? await engine.calendarSyncCalendars(accountId: account.id) { calendars = fresh }
                let colors = Dictionary(uniqueKeysWithValues: calendars.map {
                    ($0.id, CalendarOverrides.rgb(Self.remoteID(account.id, $0.id)) ?? Self.rgb(hex: $0.colorHex))
                })
                let ids = calendars.map(\.id).filter { !off.contains(Self.remoteID(account.id, $0)) }, holidays = Self.holidays(calendars)
                guard !ids.isEmpty else { continue }
                var records: [CalendarEventRecord] = []
                if network {
                    records = (try? await engine.calendarSyncEvents(accountId: account.id, calendarIds: ids, fromUnix: from, toUnix: to)) ?? []
                }
                if records.isEmpty {
                    records = (try? engine.calendarCachedEvents(accountId: account.id, calendarIds: ids, fromUnix: from, toUnix: to)) ?? []
                }
                // A declined invitation stays off the calendar, as in the system's, unless asked for.
                out += records.map { Self.event($0, color: colors[$0.calendarId] ?? [0.2, 0.5, 0.9], me: me, holidays: holidays) }
                    .filter { declined || $0.reply != .declined }
            }
            return out
        }.value
    }

    /// The server events that match a word, from what is cached.
    private func searchRemote(_ needle: String) async -> [CalEvent] {
        let accounts = remoteAccounts
        guard !accounts.isEmpty else { return [] }
        let cal = Calendar.current
        let from = Int64((cal.date(byAdding: .year, value: -1, to: .now) ?? .now).timeIntervalSince1970)
        let to = Int64((cal.date(byAdding: .year, value: 2, to: .now) ?? .now).timeIntervalSince1970)
        let off = hiddenNow, me = Self.myAddresses
        let engine = MailStore.shared.engine
        return await Task.detached(priority: .userInitiated) { () -> [CalEvent] in
            var out: [CalEvent] = []
            for account in accounts {
                let calendars = (try? engine.calendarCachedCalendars(accountId: account.id)) ?? []
                let colors = Dictionary(uniqueKeysWithValues: calendars.map {
                    ($0.id, CalendarOverrides.rgb(Self.remoteID(account.id, $0.id)) ?? Self.rgb(hex: $0.colorHex))
                })
                let ids = calendars.map(\.id).filter { !off.contains(Self.remoteID(account.id, $0)) }, holidays = Self.holidays(calendars)
                let records = (try? engine.calendarCachedEvents(accountId: account.id, calendarIds: ids, fromUnix: from, toUnix: to)) ?? []
                out += records.map { Self.event($0, color: colors[$0.calendarId] ?? [0.2, 0.5, 0.9], me: me, holidays: holidays) }
            }
            return out.filter {
                $0.title.localizedCaseInsensitiveContains(needle) || $0.location.localizedCaseInsensitiveContains(needle)
                    || $0.notes.localizedCaseInsensitiveContains(needle)
            }
        }.value
    }

    /// An alert as the core takes it: nil leaves it, -1 is none. "Time to leave" goes off a travel time before the start.
    private static func minutes(_ a: AlertChoice, travel: Int) -> Int32? {
        switch a {
        case .other: nil
        case .none: -1
        case .leave: travel > 0 ? Int32(travel) : -1
        default: Int32(a.rawValue)
        }
    }

    private func input(of d: EventDraft, scope futures: Bool) -> (CalendarEventInput, CalendarScope)? {
        guard let target = Self.parts(of: d.calendarID) else { return nil }
        let cal = Calendar.current
        let zone = d.zone
        let start = d.allDay ? cal.startOfDay(for: d.start) : EventDraft.instant(d.start, in: zone)
        let end: Date
        if d.allDay {
            // The editor holds the last day; the server wants the day after it.
            let last = cal.startOfDay(for: max(d.end, d.start))
            end = cal.date(byAdding: .day, value: 1, to: last) ?? last.addingTimeInterval(86400)
        } else {
            end = EventDraft.instant(max(d.end, d.start), in: zone)
        }
        let ref = d.remote
        let repeating = ref?.hasRepeat == true
        let rule: String?
        if repeating && !futures {
            // Only this turn is changed: the series keeps its rule.
            rule = nil
        } else {
            switch d.repeatChoice {
            case .other: rule = nil
            case .never: rule = repeating ? "" : nil
            default: rule = d.repeatChoice.rruleText
            }
        }
        let input = CalendarEventInput(
            calendarId: target.calendar, href: ref?.href ?? "", etag: ref?.etag ?? "", uid: ref?.uid ?? "",
            title: d.title, location: d.location, notes: d.notes,
            url: d.url.trimmingCharacters(in: .whitespaces),
            startUnix: Int64(start.timeIntervalSince1970), endUnix: Int64(end.timeIntervalSince1970),
            allDay: d.allDay, timeZone: zone.identifier, rrule: rule,
            recurrenceIdUnix: ref?.recurrenceID,
            alarmMinutes: Self.minutes(d.alert, travel: d.travelMinutes),
            travelMinutes: Int32(d.travelMinutes),
            attachmentsAdd: d.files.map { EventAttachmentUpload(name: $0.name, mime: $0.mime, data: $0.data) },
            attachmentsRemove: d.removedFiles,
            showsFree: d.showsFree,
            alarm2Minutes: d.alert2.flatMap { Self.minutes($0, travel: d.travelMinutes) },
            isPrivate: d.isPrivate)
        return (input, repeating ? (futures ? .thisAndFuture : .thisOne) : .allEvents)
    }

    /// Saves an event on a calendar server. Nil when it worked, else what to tell the person.
    func saveRemote(_ d: EventDraft, futures: Bool) async -> String? {
        quiet()
        guard let r = d.remote else { return await write(d, futures: futures).map(Self.explain) }
        let key = Self.versionKey(r)
        return await versions.turn(key) {
            var d = d
            d.remote?.etag = self.versions.latest(key, r.etag)
            return await self.write(d, futures: futures).map(Self.explain)
        }
    }

    private func write(_ d: EventDraft, futures: Bool) async -> (any Error)? {
        guard let (input, scope) = input(of: d, scope: futures), let account = Self.parts(of: d.calendarID)?.account else {
            return CocoaError(.featureUnsupported)
        }
        let engine = MailStore.shared.engine
        // The devices near draw it at once. One that repeats is read there when the server has it.
        var said: InstantLink.Event?
        if let address = address(of: account), let calendar = Self.parts(of: d.calendarID)?.calendar, (input.rrule ?? "").isEmpty, d.remote?.hasRepeat != true {
            said = .init(id: UUID(), account: address, calendar: calendar, href: d.remote?.href ?? "", etag: d.remote?.etag ?? "",
                         title: d.title, location: d.location, start: Date(timeIntervalSince1970: TimeInterval(input.startUnix)), end: Date(timeIntervalSince1970: TimeInterval(input.endUnix)), allDay: d.allDay)
            InstantLink.shared.say(.event(said!))
        }
        do {
            let saved = try await engine.calendarSaveEvent(accountId: account, input: input, scope: scope)
            if let r = d.remote, saved.href == r.href, !r.etag.isEmpty, !saved.etag.isEmpty {
                let key = Self.versionKey(r)
                versions.wrote(key, over: r.etag, now: saved.etag)
                let color = sources.flatMap(\.calendars).first { $0.id == d.calendarID }?.rgb
                    ?? remoteCache.first { $0.calendarID == d.calendarID }?.rgb ?? [0.2, 0.5, 0.9]
                ownEvents[key] = Self.event(saved, color: color, me: Self.myAddresses)
            }
            if d.alert != .none { ReminderNotifier.askIfNeeded() }
            if let address = address(of: account) { InstantLink.shared.say(.calendars(address)) }
            reloadSoon()
            return nil
        } catch {
            DebugLog.write("calendar save failed: \(error)")
            if var e = said { e.failed = true; InstantLink.shared.say(.event(e)) }
            reloadSoon()
            return error
        }
    }

    // MARK: One device, several changes in a row

    private static func versionKey(_ r: RemoteRef) -> String { OwnVersions.key(r.accountID, r.calendarID, r.href) }

    /// The event as this device's last change left it, for a page opened before that change. The event
    /// itself when it was not changed here since, or when somebody else changed it.
    func current(_ e: CalEvent) -> CalEvent {
        guard let r = e.remote else { return e }
        let key = Self.versionKey(r)
        let now = versions.latest(key, r.etag)
        guard now != r.etag else { return e }
        if let own = ownEvents[key], own.remote?.etag == now, own.remote?.recurrenceID == r.recurrenceID { return own }
        var same = e
        same.remote?.etag = now
        return same
    }

    /// The version to name when an event seen as `etag` is taken off the server, once the changes of it
    /// that are still on their way have arrived.
    func settledVersion(account: String, calendar: String, href: String, etag: String) async -> String {
        let key = OwnVersions.key(account, calendar, href)
        return await versions.turn(key) { self.versions.latest(key, etag) }
    }

    /// One thing changed on an event's page. It is put on the event as it is now; if the event was
    /// really changed somewhere else meanwhile, it is read again and the one thing is put on that.
    /// Nil when it worked.
    func change(_ event: CalEvent, _ apply: @escaping (inout EventDraft) -> Void) async -> String? {
        guard let r = event.remote else { return String(localized: "Событие не найдено") }
        quiet()
        return await versions.turn(Self.versionKey(r)) {
            var d = EventDraft(remote: self.current(event))
            apply(&d)
            guard let error = await self.write(d, futures: false) else { return nil }
            guard Self.isConflict(error), let fresh = await self.reread(event) else { return Self.explain(error) }
            DebugLog.write("calendar: changed elsewhere, the change is put on the new version")
            var again = EventDraft(remote: fresh)
            apply(&again)
            return await self.write(again, futures: false).map(Self.explain)
        }
    }

    #if DEBUG
    func debugRead(_ year: Int) async -> [CalEvent] { await loadRemote(year...year, network: true) }
    /// A save as it was before the versions were kept.
    func debugWrite(_ d: EventDraft) async -> String? { await write(d, futures: false).map(Self.explain) }
    #endif

    private func reread(_ e: CalEvent) async -> CalEvent? {
        guard let r = e.remote else { return nil }
        let year = Calendar.current.component(.year, from: e.start)
        return await loadRemote(year...year, network: true).first {
            $0.remote?.accountID == r.accountID && $0.remote?.calendarID == r.calendarID && $0.remote?.href == r.href
                && $0.remote?.recurrenceID == r.recurrenceID
        }
    }

    /// Moves an existing event to a calendar of another kind or server (the system's, a server's, the
    /// app's own). It is written on the new calendar first and taken from the old one only when that
    /// worked, so a refusal never loses it. The whole series moves, not one turn. Nil when it worked.
    func move(_ d: EventDraft) async -> String? {
        quiet()
        var copy = d
        copy.remote = nil; copy.eventID = nil; copy.occurrence = nil
        copy.existingFiles = []; copy.removedFiles = []
        if Self.isRemote(copy.calendarID) {
            if let message = await saveRemote(copy, futures: false) { return message }
        } else if !save(copy, futures: false) {
            return String(localized: "Календарь не принял изменения. Проверьте, что в нём можно писать.")
        }
        let leftover = String(localized: "Событие скопировано в новый календарь, но не убрано из прежнего. Удалите его там вручную.")
        if let r = d.remote {
            do {
                try await MailStore.shared.engine.calendarDeleteEvent(
                    accountId: r.accountID, calendarId: r.calendarID, href: r.href,
                    etag: await settledVersion(account: r.accountID, calendar: r.calendarID, href: r.href, etag: r.etag),
                    recurrenceIdUnix: nil, scope: .allEvents)
            } catch { reloadSoon(); return leftover }
        } else if let id = d.eventID {
            let at = d.occurrence ?? d.start
            let predicate = store.predicateForEvents(withStart: at.addingTimeInterval(-1), end: at.addingTimeInterval(86400 * 400), calendars: nil)
            guard let old = store.events(matching: predicate).first(where: { $0.eventIdentifier == id && abs($0.startDate.timeIntervalSince(at)) < 1 })
                    ?? store.event(withIdentifier: id) else { return leftover }
            do { try store.remove(old, span: .futureEvents) } catch { reloadSoon(); return leftover }
        }
        reloadSoon()
        return nil
    }

    /// Removes an event of a calendar server: gone from the screen at once, the server is told behind
    /// it (`PendingDeletes`). If the server refuses, the event comes back with a notice.
    func deleteRemote(_ event: CalEvent, futures: Bool) {
        guard event.remote != nil else { return }
        quiet()
        PendingDeletes.shared.add(event, futures: futures)
        hideDeleted()
    }

    /// Takes off the screen what is being deleted, here or on a device near.
    func hideDeleted() {
        remoteCache.removeAll { PendingDeletes.shared.hides($0) }
        takeOff { PendingDeletes.shared.hides($0) }
        EventNotifier.reschedule(remoteCache)
        shareWithWidgets()
        Task { await countInvitations() }
    }

    // MARK: From a device near

    /// An event just written on another device, before the server has it: drawn at once, and gone as soon as the
    /// server's own is read. Never written anywhere, so it cannot become a second one.
    func came(_ e: InstantLink.Event, _ account: String) {
        incoming.removeAll { $0.event.id == e.id }
        if !e.failed {
            let calendar = Self.remoteID(account, e.calendar)
            let color = sources.flatMap(\.calendars).first { $0.id == calendar }?.rgb ?? [0.2, 0.5, 0.9]
            incoming.append((e, CalEvent(id: "incoming|\(e.id)", eventID: "incoming|\(e.id)", title: e.title, start: e.start, end: e.end, allDay: e.allDay,
                                         location: e.location, notes: "", organizer: "", calendarID: calendar, rgb: color, reply: .none, isSpecial: false, editable: false), .now))
        }
        Motion.run(Motion.snappy) { rebuildRemote() }
        Task {
            try? await Task.sleep(for: .seconds(45))
            incoming.removeAll { $0.event.id == e.id }
            rebuildRemote()
        }
    }

    /// The one it takes the place of is not drawn beside it; once the server's version is here, it is not drawn itself.
    private func withIncoming(_ events: [CalEvent]) -> [CalEvent] {
        guard !incoming.isEmpty else { return events }
        incoming.removeAll { i in
            events.contains { e in
                guard e.calendarID == i.drawn.calendarID, let r = e.remote else { return false }
                return i.event.href.isEmpty ? e.title == i.drawn.title && e.start == i.drawn.start : r.href == i.event.href && r.etag != i.event.etag
            }
        }
        return events.filter { e in !incoming.contains { !$0.event.href.isEmpty && $0.event.href == e.remote?.href && $0.drawn.calendarID == e.calendarID } }
            + incoming.map(\.drawn).filter { !hidden.contains($0.calendarID) }
    }

    private func address(of account: String) -> String? { MailStore.shared.allAccounts.first { $0.id == account }?.email }

    /// Takes events off every day they are drawn on, in one movement.
    private func takeOff(_ gone: (CalEvent) -> Bool) {
        var next = days
        for (day, list) in days where list.contains(where: gone) { next[day] = list.filter { !gone($0) } }
        Motion.run(Motion.snappy) { days = next }
    }

    /// The reminders changed: only they are drawn again, nothing is read.
    func redrawReminders() {
        Motion.run(Motion.snappy) { rebuildRemote() }
        shareWithWidgets()
    }

    static func isConflict(_ error: Error) -> Bool {
        if case MailError.Protocol(let message) = error { return calendarIsConflict(message: message) }
        return false
    }

    static func explain(_ error: Error) -> String {
        if isConflict(error) {
            return String(localized: "Событие изменили на другом устройстве. Откройте его заново и повторите.")
        }
        return String(localized: "Календарь не принял изменения. Проверьте, что в нём можно писать.")
    }

    /// A move made on the page: drawn at once, sent to the server, and drawn
    /// back (with a notice) if the server refuses.
    private func rescheduleRemote(_ event: CalEvent, start: Date, end: Date) {
        quiet()
        place(event.moved(start: start, end: end), insteadOf: event)
        // A whole-day event is held by its last day.
        let draft = EventDraft(remote: event, start: start, end: event.allDay ? Calendar.current.startOfDay(for: end) : end)
        Task {
            if let message = await saveRemote(draft, futures: false) { notice = message }
        }
    }

    private func duplicateRemote(_ event: CalEvent, at start: Date?) {
        var draft = EventDraft(remote: event)
        if let start {
            draft = EventDraft(remote: event, start: start, end: start.addingTimeInterval(event.end.timeIntervalSince(event.start)))
            // Pasted once, where the finger was: not the whole series again.
            draft.repeatChoice = .never
        }
        draft.remote = nil
        Task { if let message = await saveRemote(draft, futures: false) { notice = message } }
    }

    // MARK: Queries for the sheets

    /// Search over a year back and two ahead, in the calendars that are shown.
    func search(_ text: String) async -> [CalEvent] {
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        let cal = Calendar.current
        let from = cal.date(byAdding: .year, value: -1, to: .now) ?? .now
        let to = cal.date(byAdding: .year, value: 2, to: .now) ?? .now
        let off = hiddenNow, declined = showDeclined
        let reading = systemOn
        let local = await Task.detached(priority: .userInitiated) { () -> [CalEvent] in
            guard reading else { return [] }
            return
            Self.fetch(from: from, to: to, hidden: off, declined: declined)
                .filter {
                    $0.title.localizedCaseInsensitiveContains(needle)
                        || $0.location.localizedCaseInsensitiveContains(needle)
                        || $0.notes.localizedCaseInsensitiveContains(needle)
                }
        }.value
        let year = cal.component(.year, from: .now)
        let born = birthdayEvents((year - 1)...(year + 2)).filter { $0.start >= from && $0.start < to && $0.title.localizedCaseInsensitiveContains(needle) }
        return (local + born + (await searchRemote(needle))).filter { !PendingDeletes.shared.hides($0) }.sorted { $0.start < $1.start }
    }

    /// Events the user is invited to, from a month ago to a year ahead, in every
    /// calendar (a hidden calendar can still hold an invitation).
    func invitations() async -> [CalEvent] {
        let cal = Calendar.current
        let from = cal.date(byAdding: .month, value: -1, to: .now) ?? .now
        let to = cal.date(byAdding: .year, value: 1, to: .now) ?? .now
        let system = systemOn
        let own = await remoteInvitations(from: from, to: to)
        let theirs = system ? await Task.detached(priority: .userInitiated) {
            Self.fetch(from: from, to: to, hidden: [], declined: true).filter { $0.reply != .none }
        }.value : []
        // A repeating invitation is one invitation, not one per turn.
        var seen = Set<String>()
        return (own + theirs).filter { !PendingDeletes.shared.hides($0) }.sorted { $0.start < $1.start }.filter { seen.insert($0.eventID).inserted }
    }

    /// How many invitations wait for an answer: the number on the inbox button.
    private(set) var pendingInvitations = 0

    func countInvitations() async {
        pendingInvitations = await invitations().filter(\.awaitsReply).count
    }

    /// Invitations in the calendars the app reads itself (its own, servers'),
    /// in every calendar, also a hidden one.
    private func remoteInvitations(from: Date, to: Date) async -> [CalEvent] {
        await remoteEverywhere(from: from, to: to).filter { $0.reply != .none }
    }

    /// Every event of these days in the calendars a person writes to, also those switched off: a letter's event is
    /// in the calendar wherever it was put.
    func eventsEverywhere(from: Date, to: Date) async -> [CalEvent] {
        let theirs = systemOn ? await Task.detached(priority: .userInitiated) { Self.fetch(from: from, to: to, hidden: [], declined: true) }.value : []
        return (await remoteEverywhere(from: from, to: to) + theirs).filter { $0.end > from && $0.start < to && !PendingDeletes.shared.hides($0) }
    }

    private func remoteEverywhere(from: Date, to: Date) async -> [CalEvent] {
        let accounts = remoteAccounts.filter { $0.id != "subs" }
        let me = Self.myAddresses
        let engine = MailStore.shared.engine
        let a = Int64(from.timeIntervalSince1970), b = Int64(to.timeIntervalSince1970)
        return await Task.detached(priority: .userInitiated) { () -> [CalEvent] in
            var out: [CalEvent] = []
            for account in accounts {
                let calendars = (try? engine.calendarCachedCalendars(accountId: account.id)) ?? []
                let colors = Dictionary(uniqueKeysWithValues: calendars.map {
                    ($0.id, CalendarOverrides.rgb(Self.remoteID(account.id, $0.id)) ?? Self.rgb(hex: $0.colorHex))
                })
                let records = (try? engine.calendarCachedEvents(accountId: account.id, calendarIds: calendars.map(\.id), fromUnix: a, toUnix: b)) ?? []
                out += records.map { Self.event($0, color: colors[$0.calendarId] ?? [0.2, 0.5, 0.9], me: me) }
            }
            return out
        }.value
    }

    /// How an answer went: kept or not, and what to tell the person (also when
    /// it was kept but the letter to the organiser did not go).
    struct ReplyOutcome {
        var saved: Bool
        var problem: String?
    }

    /// Answers an invitation the app keeps itself: the event changes at once, and
    /// when it came by mail the organiser gets the answer by mail.
    func respond(_ event: CalEvent, _ answer: CalEvent.Reply, comment: String? = nil) async -> ReplyOutcome {
        quiet()
        guard let r = event.remote else { return ReplyOutcome(saved: false, problem: String(localized: "Это приглашение отвечается в Календаре Apple.")) }
        let status: String
        switch answer {
        case .accepted: status = "ACCEPTED"
        case .tentative: status = "TENTATIVE"
        case .declined: status = "DECLINED"
        default: return ReplyOutcome(saved: false)
        }
        do {
            let result = try await MailStore.shared.engine.calendarRespond(
                accountId: r.accountID, calendarId: r.calendarID, href: r.href,
                myEmails: Array(Self.myAddresses), status: status, comment: comment ?? r.myComment)
            let kept = result.record
            if !r.etag.isEmpty, kept.href == r.href, !kept.etag.isEmpty {
                let key = Self.versionKey(r)
                versions.wrote(key, over: versions.latest(key, r.etag), now: kept.etag)
                ownEvents[key] = Self.event(kept, color: event.rgb, me: Self.myAddresses)
            }
            if !result.replyIcs.isEmpty {
                let sent = await MailStore.shared.sendInvitationReply(
                    from: result.myEmail, to: result.organizerEmail, title: event.title, answer: answer, ics: result.replyIcs,
                    comment: comment ?? r.myComment)
                if !sent {
                    reloadSoon()
                    await countInvitations()
                    return ReplyOutcome(saved: true, problem: String(localized: "Ответ сохранён, но письмо организатору не ушло. Проверьте подключение."))
                }
            }
            if answer == .declined, Self.isExchange(event) { PendingDeletes.shared.drop(uid: r.uid) }
            reloadSoon()
            await countInvitations()
            Haptics.play(.success)
            return ReplyOutcome(saved: true)
        } catch {
            Haptics.play(.failure)
            return ReplyOutcome(saved: false, problem: Self.explain(error))
        }
    }

    /// Puts another time to the organiser of an invitation, by mail. Nil when it went.
    func propose(_ event: CalEvent, start: Date, end: Date) async -> String? {
        guard let r = event.remote else { return String(localized: "Это приглашение отвечается в Календаре Apple.") }
        do {
            let p = try MailStore.shared.engine.calendarProposeTime(
                accountId: r.accountID, calendarId: r.calendarID, href: r.href, myEmails: Array(Self.myAddresses),
                startUnix: Int64(start.timeIntervalSince1970), endUnix: Int64(end.timeIntervalSince1970), comment: "")
            guard !p.organizerEmail.isEmpty,
                  await MailStore.shared.sendInvitationReply(from: p.myEmail, to: p.organizerEmail, title: event.title,
                                                             answer: .none, ics: p.replyIcs, proposed: (start, end)) else {
                Haptics.play(.failure)
                return String(localized: "Письмо организатору не ушло. Проверьте подключение.")
            }
            Haptics.play(.success)
            return nil
        } catch {
            Haptics.play(.failure)
            return Self.explain(error)
        }
    }

    /// Whether the event's calendar is on an Exchange server, which takes one alert and no private mark.
    static func isExchange(_ event: CalEvent) -> Bool {
        guard let r = event.remote else { return false }
        return isExchange(account: r.accountID, calendar: r.calendarID)
    }
    static func isExchange(account: String, calendar: String) -> Bool {
        // A CalDAV calendar is named by its path; Exchange gives an id of its own making.
        guard account != "local", account != "subs" else { return false }
        return !calendar.hasPrefix("/") && !calendar.contains("://")
    }

    /// Puts an invitation from a letter into a calendar the app keeps, as it is
    /// (organiser, the people asked), not answered yet.
    func importInvitation(_ ics: String, into calendarID: String) async -> CalEvent? {
        // No notice: letters are looked through behind the scenes, and a message over the calendar about
        // something nobody asked for is only a riddle. Who asked says it where asked.
        do { return try await keep(ics, into: calendarID) } catch {
            DebugLog.write("invitation import failed: \(error)")
            return nil
        }
    }

    /// The same, and it says what went wrong.
    func keep(_ ics: String, into calendarID: String) async throws -> CalEvent {
        quiet()
        guard let target = Self.parts(of: calendarID) else { throw MailError.NotFound(what: "calendar") }
        let r = try await MailStore.shared.engine.calendarImportInvitation(accountId: target.account, calendarId: target.calendar, ics: ics)
        // An invitation kept where it cannot be seen looks lost (2026-12-21: the app's own calendar
        // was switched off): the calendar it went to is shown again.
        if hidden.contains(calendarID) {
            hidden.remove(calendarID)
            DebugLog.write("invitation went to a hidden calendar: shown again")
        }
        DebugLog.write("invitation imported")
        let color = CalendarOverrides.rgb(calendarID) ?? sources.flatMap(\.calendars).first { $0.id == calendarID }?.rgb ?? [0.2, 0.5, 0.9]
        reloadSoon()
        await countInvitations()
        let event = Self.event(r, color: color, me: Self.myAddresses)
        PendingDeletes.shared.forget(event)
        return event
    }

    /// Where an invitation goes, best first: the calendar of the mailbox its letter came
    /// to; with none added there, the calendar chosen for new events; and the app's own, which always takes it.
    /// Apple's own calendars are left out: they take no invitation from an app.
    func invitationCalendars(account: String?) -> [String] {
        let chosen = defaultCalendarID
        let mine = account.flatMap { a in writableSources.first { $0.id == "dav|\(a)" } }?.calendars.map(\.id) ?? []
        var seen = Set<String>()
        return [mine.contains(chosen) ? chosen : mine.first, chosen, Self.remoteID("local", "main")]
            .compactMap { $0 }.filter { Self.isRemote($0) && seen.insert($0).inserted }
    }

    /// Where imported events go when nothing else is said.
    var invitationCalendarID: String { invitationCalendars(account: nil)[0] }

    /// A foreign UID as it stands inside Microsoft's own.
    nonisolated static func exchangeWrapped(_ uid: String) -> String { uid.utf8.map { String(format: "%02X", $0) }.joined() }

    /// Microsoft puts an invitation into the mailbox's calendar by itself: that one is looked for, with a
    /// fresh read of the server. Its UID may be the sender's wrapped into Microsoft's own.
    func exchangeInvitation(account: String, uid: String, title: String, start: Date) async -> CalEvent? {
        let wrapped = Self.exchangeWrapped(uid)
        func held() async -> CalEvent? {
            let there = await events(from: start.addingTimeInterval(-60), to: start.addingTimeInterval(86_400))
            return (await invitations() + there).first { e in
                guard let r = e.remote, r.accountID == account else { return false }
                return r.uid.hasPrefix(uid) || r.uid.uppercased().contains(wrapped)
                    || e.title == title && abs(e.start.timeIntervalSince(start)) < 60
            }
        }
        if let e = await held() { return e }
        let year = Calendar.current.component(.year, from: start)
        for wait in [0, 5] {
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            _ = await loadRemote(year...year, network: true)
            if let e = await held() { reloadSoon(); return e }
        }
        return nil
    }

    /// The system's own object for an event, which the system's view and editor
    /// need. A repeating event is matched by its start, to get the right turn.
    func ekEvent(for event: CalEvent) -> EKEvent? {
        let predicate = store.predicateForEvents(
            withStart: event.start.addingTimeInterval(-1),
            end: max(event.end, event.start).addingTimeInterval(1), calendars: nil)
        if let found = store.events(matching: predicate).first(where: {
            $0.eventIdentifier == event.eventID && abs($0.startDate.timeIntervalSince(event.start)) < 1
        }) { return found }
        return store.event(withIdentifier: event.eventID)
    }


    // MARK: Writing

    /// The calendars an event can be put in.
    var writableCalendars: [CalInfo] {
        guard systemOn else { return [] }
        return store.calendars(for: .event)
            .filter { $0.allowsContentModifications && $0.type != .subscription && $0.type != .birthday }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            .map { CalInfo(id: $0.calendarIdentifier, title: $0.title, rgb: Self.rgb($0.cgColor)) }
    }

    /// The calendars a new event can go to, grouped by where each lives (the app itself,
    /// each server account, the system calendar), as the calendar chooser lists them.
    var writableSources: [CalSource] {
        var out = remoteSources().compactMap { s -> CalSource? in
            let w = s.calendars.filter(\.writable)
            return w.isEmpty ? nil : CalSource(id: s.id, title: s.title, calendars: w)
        }
        if systemOn {
            let ok = Set(writableCalendars.map(\.id))
            for s in sources {
                let w = s.calendars.filter { ok.contains($0.id) }
                if !w.isEmpty { out.append(CalSource(id: s.id, title: s.title, calendars: w)) }
            }
        }
        return out
    }

    /// The calendar the person chose for new events (Calendars on the iPhone, Settings → Calendar on
    /// the Mac). Empty: the first one that can be written to, as before.
    var chosenDefaultCalendar: String {
        didSet { UserDefaults.standard.set(chosenDefaultCalendar, forKey: "defaultEventCalendar") }
    }

    /// Every calendar a new event may go to: a calendar server's, then the system's.
    var newEventCalendars: [CalInfo] {
        var seen = Set<String>()
        return (writableRemoteCalendars + writableCalendars).filter { seen.insert($0.id).inserted }
    }

    /// Where a new event goes: the chosen calendar while it can still be written to, else the app's own
    /// calendar, which is always there.
    var defaultCalendarID: String {
        if !chosenDefaultCalendar.isEmpty, newEventCalendars.contains(where: { $0.id == chosenDefaultCalendar }) {
            return chosenDefaultCalendar
        }
        return writableRemoteCalendars.first.map(\.id)
            ?? (systemOn ? store.defaultCalendarForNewEvents?.calendarIdentifier : nil)
            ?? writableCalendars.first?.id ?? ""
    }

    /// The calendars of a calendar server that can be written to.
    var writableRemoteCalendars: [CalInfo] {
        remoteSources().flatMap(\.calendars).filter(\.writable)
    }

    /// Saves what the editor holds: a new event, or a change to one that exists
    /// (for a repeating event, to this turn or to it and the ones after).
    @discardableResult
    func save(_ d: EventDraft, futures: Bool) -> Bool {
        let ev: EKEvent
        // Of an event that exists only what was changed in the editor is written: a place on the map, the end of a repeat
        // and what another person of a shared calendar changed meanwhile stay.
        var was: EventDraft?
        if let id = d.eventID {
            let at = d.occurrence ?? d.start
            let predicate = store.predicateForEvents(withStart: at.addingTimeInterval(-1), end: at.addingTimeInterval(86400 * 400), calendars: nil)
            guard let found = store.events(matching: predicate).first(where: {
                $0.eventIdentifier == id && abs($0.startDate.timeIntervalSince(at)) < 1
            }) ?? store.event(withIdentifier: id) else { return false }
            ev = found
            was = d.opened.first ?? EventDraft(found, occurrence: at)
        } else {
            ev = EKEvent(eventStore: store)
        }
        let cal = Calendar.current
        func changed<T: Equatable>(_ field: KeyPath<EventDraft, T>) -> Bool { was.map { $0[keyPath: field] != d[keyPath: field] } ?? true }
        if changed(\.title) { ev.title = d.title }
        if changed(\.location) { ev.location = d.location.isEmpty ? nil : d.location }
        if changed(\.notes) { ev.notes = d.notes.isEmpty ? nil : d.notes }
        if changed(\.url) { ev.url = d.url.trimmingCharacters(in: .whitespaces).isEmpty ? nil : URL(string: d.url.trimmingCharacters(in: .whitespaces)) }
        if changed(\.allDay) || changed(\.timeZoneID) || changed(\.start) || changed(\.end) {
            ev.isAllDay = d.allDay
            ev.timeZone = d.allDay ? nil : (d.zone == .current ? nil : d.zone)
            ev.startDate = d.allDay ? cal.startOfDay(for: d.start) : EventDraft.instant(d.start, in: d.zone)
            ev.endDate = d.allDay ? cal.startOfDay(for: max(d.end, d.start)) : EventDraft.instant(d.end, in: d.zone)
        }
        if let target = store.calendar(withIdentifier: d.calendarID), ev.calendar?.calendarIdentifier != d.calendarID {
            ev.calendar = target
        } else if ev.calendar == nil {
            ev.calendar = store.defaultCalendarForNewEvents
        }
        if d.repeatChoice != .other, changed(\.repeatChoice) {
            ev.recurrenceRules = d.repeatChoice.rule.map { [$0] }
        }
        if d.alert != .other, changed(\.alert) {
            ev.alarms = d.alert == .none ? nil : [EKAlarm(relativeOffset: -Double(d.alert.rawValue) * 60)]
        }
        if let free = d.showsFree { ev.availability = free ? .free : .busy }
        do { try store.save(ev, span: futures ? .futureEvents : .thisEvent) } catch { return false }
        reloadSoon()
        return true
    }

    // MARK: Changes made on the page

    /// Moves or stretches an event, as dragged on the hours. The page is updated
    /// at once, the system calendar confirms a moment later. False when the
    /// system refused (a calendar that cannot be written, a server error).
    @discardableResult
    func reschedule(_ event: CalEvent, start: Date, end: Date) -> Bool {
        if var r = RemindersStore.shared.reminder(forEventID: event.eventID) {
            guard event.editable else { return false }
            // A reminder has one moment: it is due where it was put down.
            r.due = start
            place(event.moved(start: start, end: end), insteadOf: event)
            Task {
                guard let message = await RemindersStore.shared.save(r) else { return }
                notice = message
                redrawReminders()
            }
            return true
        }
        if event.remote != nil {
            guard event.remote?.readOnly == false else { return false }
            rescheduleRemote(event, start: start, end: end)
            return true
        }
        guard let real = ekEvent(for: event) else { return false }
        real.startDate = start
        real.endDate = end
        do { try store.save(real, span: .thisEvent) } catch { return false }
        place(event.moved(start: start, end: end), insteadOf: event)
        return true
    }

    /// Whether it may be moved to another time or day.
    func canMove(_ e: CalEvent) -> Bool {
        if let r = e.remote { return !r.readOnly && e.reply == .none && !e.cancelled }
        return e.editable && !e.isSpecial
    }

    /// Drawn at its new place at once, on every day it lies on.
    private func place(_ moved: CalEvent, insteadOf old: CalEvent) {
        let cal = Calendar.current
        var next = days
        for (day, list) in days where list.contains(where: { $0.id == old.id }) { next[day] = list.filter { $0.id != old.id } }
        var day = cal.startOfDay(for: moved.start)
        repeat {
            next[day, default: []].append(moved)
            next[day]?.sort { ($0.allDay != $1.allDay) ? $0.allDay : $0.start < $1.start }
            day = cal.date(byAdding: .day, value: 1, to: day) ?? .distantFuture
        } while day < moved.end
        days = next
    }

    /// A copy of the event at the same time, in the same calendar.
    @discardableResult
    func duplicate(_ event: CalEvent, at start: Date? = nil) -> Bool {
        if event.remote != nil {
            guard event.remote?.readOnly == false else { return false }
            duplicateRemote(event, at: start)
            return true
        }
        guard let real = ekEvent(for: event) else { return false }
        let copy = EKEvent(eventStore: store)
        copy.calendar = real.calendar
        copy.title = real.title
        copy.location = real.location
        copy.notes = real.notes
        copy.url = real.url
        copy.isAllDay = real.isAllDay
        copy.startDate = real.startDate
        copy.endDate = real.endDate
        if let start {
            copy.startDate = start
            copy.endDate = start.addingTimeInterval(event.end.timeIntervalSince(event.start))
        }
        copy.availability = real.availability
        copy.alarms = real.alarms?.map { EKAlarm(relativeOffset: $0.relativeOffset) }
        do { try store.save(copy, span: .thisEvent) } catch { return false }
        reloadSoon()
        return true
    }

    /// Puts the cut or copied event down at another time. A cut one is moved, so nothing is lost
    /// when the calendar refuses; a copied one can be pasted again.
    func paste(at start: Date) -> Bool {
        guard let clip else { return false }
        guard clip.cut else { return duplicate(clip.event, at: start) }
        self.clip = nil
        return reschedule(clip.event, start: start, end: start.addingTimeInterval(clip.event.end.timeIntervalSince(clip.event.start)))
    }

    func isRecurring(_ event: CalEvent) -> Bool {
        if let r = event.remote { return r.hasRepeat }
        return ekEvent(for: event)?.hasRecurrenceRules ?? false
    }

    @discardableResult
    func delete(_ event: CalEvent, futures: Bool) -> Bool {
        if event.remote != nil {
            guard event.remote?.readOnly == false else { return false }
            deleteRemote(event, futures: futures)
            return true
        }
        guard let real = ekEvent(for: event) else { return false }
        do { try store.remove(real, span: futures ? .futureEvents : .thisEvent) } catch { return false }
        takeOff { $0.id == event.id || futures && $0.eventID == event.eventID && $0.start >= event.start }
        reloadSoon()
        return true
    }

    /// A new event starting at the given moment, one hour long.
    func newEvent(starting start: Date) -> EKEvent {
        let event = EKEvent(eventStore: store)
        event.calendar = store.defaultCalendarForNewEvents
        event.startDate = start
        event.endDate = start.addingTimeInterval(3600)
        return event
    }

    /// A new event on the given day: the next full hour for today, 09:00 for
    /// another day, one hour long, in the calendar the system suggests.
    func newEvent(on day: Date) -> EKEvent {
        let cal = Calendar.current
        let event = EKEvent(eventStore: store)
        event.calendar = store.defaultCalendarForNewEvents
        var start: Date
        if cal.isDateInToday(day) {
            let hour = cal.component(.hour, from: .now)
            start = cal.date(bySettingHour: min(hour + 1, 23), minute: 0, second: 0, of: day) ?? day
        } else {
            start = cal.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
        }
        event.startDate = start
        event.endDate = start.addingTimeInterval(3600)
        return event
    }
}
