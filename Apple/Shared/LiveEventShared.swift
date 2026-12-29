#if os(iOS)
import ActivityKit
import AppIntents
import CryptoKit
import Foundation
import Security

/// What the Dynamic Island and the Lock Screen show for one calendar event. The app starts it itself
/// while it runs; the push relay starts it when the app is not running (push-to-start), with exactly
/// these names in its payload (`Server/gryonixmailpushd`, `apns.rs`).
struct CalendarEventAttributes: ActivityAttributes, Equatable {
    struct ContentState: Codable, Hashable {
        /// "soon" before the event, "now" while it goes on, "over" after it.
        var phase: String
        /// The event's name, where it is another than the one the island was started with.
        var title: String?
        /// A reminder or an alert that rings while the event's island is up. It has the island for its few
        /// minutes; the activity turns stale when they are over, and the event is there again, app or no app.
        var ring: Ring?

        init(phase: String, title: String? = nil, ring: Ring? = nil) { self.phase = phase; self.title = title; self.ring = ring }
    }

    /// What rings on another event's island: an activity of its own in all but the frame.
    struct Ring: Codable, Hashable {
        var id: String
        var title: String
        var place: String
        var calendar: String
        var notes: String?
        var rgb: Int
        var start: Date
        var until: Date
    }

    init(eventID: String, title: String, place: String, calendar: String, notes: String?, style: IslandStyle?, rgb: Int, start: Date, end: Date, until: Date?) {
        self.eventID = eventID; self.title = title; self.place = place; self.calendar = calendar; self.notes = notes
        self.style = style; self.rgb = rgb; self.start = start; self.end = end; self.until = until
    }

    init(_ r: Ring, style: IslandStyle?) {
        self.init(eventID: r.id, title: r.title, place: r.place, calendar: r.calendar, notes: r.notes, style: style, rgb: r.rgb,
                  start: r.start, end: r.until, until: r.until)
    }

    var asRing: Ring { Ring(id: eventID, title: title, place: place, calendar: calendar, notes: notes, rgb: rgb, start: start, until: islandEnd) }

    /// The app's own id for this occurrence of the event (the relay knows it by the same one).
    var eventID: String
    var title: String
    var place: String
    var calendar: String
    /// What the event's notes say (a teacher, a room), cut short. Empty for activities of an older version.
    var notes: String?
    /// How the person wants the island laid out. Nil for activities of an older version.
    var style: IslandStyle?
    /// The calendar's colour as 0xRRGGBB.
    var rgb: Int
    var start: Date
    var end: Date
    /// When the island goes away: `end`, or `start` when it is wanted only before the event.
    /// Empty for activities started by an older version.
    var until: Date?

    var islandEnd: Date { until ?? end }
}

/// What the person chose for the look of the island: which lines it shows and in which order, how many
/// lines of text each may take, the colour, and what the small island carries. One choice for every
/// calendar. It travels with each activity (the island cannot ask the app), so a change applies to the
/// next activity and the app restarts the ones that are running.
struct IslandStyle: Codable, Hashable {
    enum Field: String, Codable, CaseIterable, Hashable { case title, time, place, notes, calendar }
    enum Tint: String, Codable, CaseIterable, Hashable { case calendar, blue, green, teal, purple, pink, orange, red, white }
    enum Leading: String, Codable, CaseIterable, Hashable { case icon, dot, letters }
    enum Trailing: String, Codable, CaseIterable, Hashable { case countdown, startTime, nothing }

    /// Every line there is, in the order the person put them.
    var order: [Field] = [.title, .time, .place, .notes, .calendar]
    /// The lines that are switched off.
    var hidden: Set<Field> = [.calendar]
    var tint: Tint = .calendar
    var leading: Leading = .icon
    var trailing: Trailing = .countdown
    var titleLines = 2
    var placeLines = 2
    var notesLines = 3
    /// The bar that fills while the event goes on.
    var progress = true
    /// The words above the counting number ("Starts in", "Ends in").
    var captions = true
    /// Seconds in the counting number of the small island (the wide one always has them).
    var compactSeconds = true

    static let standard = IslandStyle()
    static let defaultsKey = "islandStyle"

    var shown: [Field] { order.filter { !hidden.contains($0) } }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var d = IslandStyle()
        // A line added in a later version is appended; one that is gone is dropped.
        if let saved = try c.decodeIfPresent([Field].self, forKey: .order) {
            d.order = saved + Field.allCases.filter { !saved.contains($0) }
        }
        d.hidden = try c.decodeIfPresent(Set<Field>.self, forKey: .hidden) ?? d.hidden
        d.tint = (try? c.decodeIfPresent(Tint.self, forKey: .tint)) ?? d.tint
        d.leading = (try? c.decodeIfPresent(Leading.self, forKey: .leading)) ?? d.leading
        d.trailing = (try? c.decodeIfPresent(Trailing.self, forKey: .trailing)) ?? d.trailing
        d.titleLines = min(max(try c.decodeIfPresent(Int.self, forKey: .titleLines) ?? d.titleLines, 1), 4)
        d.placeLines = min(max(try c.decodeIfPresent(Int.self, forKey: .placeLines) ?? d.placeLines, 1), 4)
        d.notesLines = min(max(try c.decodeIfPresent(Int.self, forKey: .notesLines) ?? d.notesLines, 1), 8)
        d.progress = try c.decodeIfPresent(Bool.self, forKey: .progress) ?? d.progress
        d.captions = try c.decodeIfPresent(Bool.self, forKey: .captions) ?? d.captions
        d.compactSeconds = try c.decodeIfPresent(Bool.self, forKey: .compactSeconds) ?? d.compactSeconds
        self = d
    }

    static func current(_ defaults: UserDefaults = .standard) -> IslandStyle {
        guard let data = defaults.data(forKey: defaultsKey),
              let style = try? JSONDecoder().decode(IslandStyle.self, from: data) else { return .standard }
        return style
    }

    func save(_ defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    /// As the relay takes it: a plain JSON object.
    var json: [String: Any] {
        guard let data = try? JSONEncoder().encode(self),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }
}

/// Islands that are up for a few minutes at the moment something rings: a reminder, or an event's alert.
/// The same kind of activity as an event, told apart by the id, so the phone's start token and the relay
/// need nothing new. The names inside are shortened to a digest: a server's own ids are often longer
/// than the relay takes.
enum ShortIsland {
    static let secondsKey = "islandStaysRings"
    /// How long it stays when nobody touches it, as chosen in iOS Settings. Read by the app only.
    static var seconds: TimeInterval { IslandTime.read(secondsKey, usual: 120) }
    static func digest(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined() }
    static func matches(_ id: String) -> Bool { id.hasPrefix(ReminderIsland.prefix) || id.hasPrefix(AlertIsland.prefix) }
    /// The times offered on the island itself, in minutes; any other is chosen on the wheel in the app.
    static let choices = [5, 15, 30, 60]
    static func text(minutes: Int) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated))
    }
}

/// A time chosen in iOS Settings, in seconds; nothing sensible there: the usual one.
enum IslandTime {
    static func read(_ key: String, usual: TimeInterval) -> TimeInterval {
        let v = UserDefaults.standard.double(forKey: key)
        return v >= 5 && v <= 3600 ? v : usual
    }
}

/// A reminder: "reminder|<digest of its id>|<when it rings>".
enum ReminderIsland {
    static let prefix = "reminder|"
    /// The app's setting (iOS Settings, Reminders), on unless switched off.
    static let defaultsKey = "remindersIsland"
    static var on: Bool { UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true }
    static func key(_ id: String, at: Date) -> String { "\(prefix)\(ShortIsland.digest(id))|\(Int(at.timeIntervalSince1970))" }
    static func digest(in eventID: String) -> String? {
        let parts = eventID.split(separator: "|")
        return eventID.hasPrefix(prefix) && parts.count == 3 ? String(parts[1]) : nil
    }
}

/// An event's alert: "alert|<digest of the event's id>|<its start>|<its end, 0 for a whole day>|<when it
/// rings>". The activity itself starts at the ring, so the event's own hours travel in the id.
enum AlertIsland {
    static let prefix = "alert|"
    static func key(_ eventID: String, start: Date, end: Date?, at: Date) -> String {
        "\(prefix)\(ShortIsland.digest(eventID))|\(Int(start.timeIntervalSince1970))|\(Int(end?.timeIntervalSince1970 ?? 0))|\(Int(at.timeIntervalSince1970))"
    }
    static func parse(_ id: String) -> (digest: String, start: Date, end: Date?)? {
        let parts = id.split(separator: "|")
        guard id.hasPrefix(prefix), parts.count == 5, let start = Double(parts[2]), let end = Double(parts[3]) else { return nil }
        return (String(parts[1]), Date(timeIntervalSince1970: start), end > 0 ? Date(timeIntervalSince1970: end) : nil)
    }
}

extension Activity where Attributes == CalendarEventAttributes {
    /// The state with the day at which iOS has to draw it anew by itself: the end of what rings, or the start.
    func dated(_ state: CalendarEventAttributes.ContentState) -> ActivityContent<CalendarEventAttributes.ContentState> {
        let start = attributes.start > .now ? attributes.start : nil
        let stale = state.ring.map { r in start.map { min($0, r.until) } ?? r.until } ?? start
        return ActivityContent(state: state, staleDate: stale)
    }

    /// What rang here is answered or seen: the event has its island back.
    func clearRing() async {
        var state = content.state
        guard state.ring != nil else { return }
        state.ring = nil
        if attributes.start <= .now { state.phase = "now" }
        await update(dated(state))
    }
}

/// One press of such a button.
struct IslandPress: Codable {
    var id: String
    var title: String
    /// Nil: done.
    var minutes: Int?
    var at: Date
}

/// Presses that ran where the app's own code is not (the widget extension): kept in the Keychain group
/// both share until the app takes them, so that none is lost without a word.
enum IslandPresses {
    private static func query(grouped: Bool) -> [CFString: Any] {
        var q: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
                                  kSecAttrService: "com.skaymer.gryonixmail.islandpresses", kSecAttrAccount: "presses"]
        if grouped, let g = Bundle.main.object(forInfoDictionaryKey: "GMKeychainGroup") as? String, !g.isEmpty, !g.hasPrefix("$(") {
            q[kSecAttrAccessGroup] = g
            #if os(macOS)
            q[kSecUseDataProtectionKeychain] = true
            #endif
        }
        return q
    }

    private static func waiting() -> [IslandPress] {
        for grouped in PushKeyStore.places {
            var q = query(grouped: grouped)
            q[kSecReturnData] = true
            var item: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data {
                return (try? JSONDecoder().decode([IslandPress].self, from: data)) ?? []
            }
        }
        return []
    }

    static func add(_ press: IslandPress) {
        // The last press on an island is the one that counts.
        guard let data = try? JSONEncoder().encode(waiting().filter { $0.id != press.id } + [press]) else { return }
        for grouped in PushKeyStore.places {
            var q = query(grouped: grouped)
            if SecItemUpdate(q as CFDictionary, [kSecValueData: data] as CFDictionary) == errSecSuccess { return }
            q[kSecValueData] = data
            q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
            if SecItemAdd(q as CFDictionary, nil) == errSecSuccess { return }
        }
    }

    static func take() -> [IslandPress] {
        let all = waiting()
        if !all.isEmpty { for grouped in PushKeyStore.places { SecItemDelete(query(grouped: grouped) as CFDictionary) } }
        return all
    }
}

/// The buttons of a reminder's or an alert's island, run in the app: done (0 minutes), or again in so
/// many minutes. One press does it: the system takes up to two seconds over each (simulator, 2026-12-22),
/// so nothing is chosen in steps. The island takes no scrolling (iOS 27); the wheel is in the app.
struct ShortIslandIntent: LiveActivityIntent {
    static var title: LocalizedStringResource { "Напоминание" }
    static var isDiscoverable: Bool { false }
    /// What the app does: the activity's id and title, and the minutes to wait (nil: it is done).
    /// Returns at once: while a button's work goes on, the system takes no other press.
    @MainActor static var onAct: ((String, String, Int?) -> Void)?

    @Parameter(title: "Напоминание") var eventID: String
    @Parameter(title: "Напоминание") var minutes: Int

    init() {}
    init(eventID: String, minutes: Int) { self.eventID = eventID; self.minutes = minutes }

    @MainActor
    func perform() async throws -> some IntentResult {
        let all = Activity<CalendarEventAttributes>.activities
        let mine = all.filter { $0.attributes.eventID == eventID }, hosts = all.filter { $0.content.state.ring?.id == eventID }
        let title = mine.first?.attributes.title ?? hosts.first?.content.state.ring?.title ?? "", wait = minutes == 0 ? nil : minutes
        if let act = Self.onAct { act(eventID, title, wait) }
        else { IslandPresses.add(IslandPress(id: eventID, title: title, minutes: wait, at: .now)) }
        for a in mine { await a.end(nil, dismissalPolicy: .immediate) }
        for a in hosts { await a.clearRing() }
        return .result()
    }
}

/// "Skip" on the island and its Lock Screen card. The system runs it in the app (woken in the
/// background if need be), not in the widget extension: the event is marked skipped, its island goes
/// away, and the app takes back its alert.
struct SkipEventIntent: LiveActivityIntent {
    static var title: LocalizedStringResource { "Пропустить" }
    static var isDiscoverable: Bool { false }
    /// What the app does besides; set when it starts.
    @MainActor static var onSkip: ((String) -> Void)?

    /// The occurrence, as the activity names it (`SkippedEvents.key`).
    @Parameter(title: "Событие") var eventID: String

    init() {}
    init(eventID: String) { self.eventID = eventID }

    @MainActor
    func perform() async throws -> some IntentResult {
        let mine = Activity<CalendarEventAttributes>.activities.filter { $0.attributes.eventID == eventID }
        // The example of the settings page is nobody's event: it only goes away.
        if !eventID.hasPrefix("sample|") {
            SkippedEvents.set(eventID, end: mine.first?.attributes.end ?? .now.addingTimeInterval(86_400), skipped: true)
            Self.onSkip?(eventID)
        }
        for a in mine { await a.end(nil, dismissalPolicy: .immediate) }
        return .result()
    }
}
#endif
