import Foundation
import Security
import SwiftUI
import os

/// What the app has switched off, for the widgets: single calendars, and Apple's calendars as a whole.
/// Kept in the Keychain group the app and its extensions already share (an app
/// group would need a capability the developer account has to grant first).
enum SharedCalendarPrefs {
    private static let service = "com.skaymer.gryonixmail.calendarhidden"
    private static let account = "hidden"
    /// Stands in the list when the app does not show the iPhone's own calendars at all ("Apple Calendar" is off).
    private static let systemOff = "system|off"

    private static var group: String? {
        guard let g = Bundle.main.object(forInfoDictionaryKey: "GMKeychainGroup") as? String,
              !g.isEmpty, !g.hasPrefix("$(") else { return nil }
        return g
    }

    private static func query(grouped: Bool) -> [CFString: Any] {
        var q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
        if grouped, let g = group {
            q[kSecAttrAccessGroup] = g
            #if os(macOS)
            q[kSecUseDataProtectionKeychain] = true
            #endif
        }
        return q
    }

    static func hidden() -> Set<String> {
        for grouped in PushKeyStore.places {
            var q = query(grouped: grouped)
            q[kSecReturnData] = true
            q[kSecMatchLimit] = kSecMatchLimitOne
            var item: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
               let ids = try? JSONDecoder().decode([String].self, from: data) {
                return Set(ids)
            }
        }
        return []
    }

    /// Whether the app shows the iPhone's own calendars. They may be readable for the widget (iOS keeps the
    /// access) and still be switched off in the app: then no widget shows or offers them.
    static var system: Bool { !hidden().contains(systemOff) }

    static func set(hidden ids: Set<String>, system: Bool) {
        guard let data = try? JSONEncoder().encode((system ? ids : ids.union([systemOff])).sorted()) else { return }
        for grouped in PushKeyStore.places {
            let q = query(grouped: grouped)
            let update = [kSecValueData: data] as CFDictionary
            if SecItemUpdate(q as CFDictionary, update) == errSecSuccess { return }
            var add = q
            add[kSecValueData] = data
            add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
            if SecItemAdd(add as CFDictionary, nil) == errSecSuccess { return }
        }
    }
}

/// The sign before an all-day event, as in Apple's Calendar (looked at on 2026-12-25): a star for a holiday, a gift
/// for a birthday, a calendar for any other.
enum AllDaySign {
    static let holiday = "star.circle.fill", birthday = "gift.circle.fill", other = "calendar.circle.fill"

    /// No calendar says that it holds holidays, but every one is called so, in some language.
    private static let words = [
        "праздник", "празник", "свята", "святков", "holiday", "feiertag", "svátk", "sviatk", "helligdag", "αργί", "festivos", "días festiv", "feriado",
        "festività", "giorni festivi", "pühad", "riigipüha", "juhlapyh", "pyhäpäiv", "fériés", "laethanta saoire", "praznic", "praznik", "blagdan",
        "ünnep", "祝日", "švent", "svētk", "festi pubbli", "btajjel", "feestdag", "święt", "sărbător", "helgdag", "röda dagar", "节假日", "假日", "節日", "假期",
    ]
    static func holdsHolidays(_ calendar: String) -> Bool {
        let name = calendar.lowercased()
        return words.contains { name.contains($0) }
    }
}

/// The events of the calendars the app keeps itself (its own, subscriptions,
/// servers), for the widgets, which cannot read the app's store. The app writes
/// the coming weeks each time it reads them; the widgets add the system
/// calendar's events when they may read it.
enum SharedCalendarEvents {
    struct Event: Codable {
        var id: String
        var title: String
        var start: Date
        var end: Date
        var allDay: Bool
        var rgb: [Double]
        var calendarID: String
        var special: Bool
        var pending: Bool
        /// A reminder with a due day, drawn among the events as in the app.
        var reminder: Bool? = nil
        /// Ticked off: it stays on its day, as in the app.
        var done: Bool? = nil
        /// What stands before the title of an all-day event.
        var sign: String? = nil
    }
    struct CalendarName: Codable {
        var id: String
        var title: String
        var account: String
    }
    struct Snapshot: Codable {
        var events: [Event] = []
        var calendars: [CalendarName] = []
    }

    private static let service = "com.skaymer.gryonixmail.calendarevents"
    private static let account = "snapshot"

    private static var group: String? {
        guard let g = Bundle.main.object(forInfoDictionaryKey: "GMKeychainGroup") as? String,
              !g.isEmpty, !g.hasPrefix("$(") else { return nil }
        return g
    }

    private static func query(grouped: Bool) -> [CFString: Any] {
        var q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
        if grouped, let g = group {
            q[kSecAttrAccessGroup] = g
            #if os(macOS)
            q[kSecUseDataProtectionKeychain] = true
            #endif
        }
        return q
    }

    static func load() -> Snapshot {
        for grouped in PushKeyStore.places {
            var q = query(grouped: grouped)
            q[kSecReturnData] = true
            q[kSecMatchLimit] = kSecMatchLimitOne
            var item: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
               let s = try? JSONDecoder().decode(Snapshot.self, from: data) {
                return s
            }
        }
        return Snapshot()
    }

    /// Writes the snapshot; false when it did not change (the widgets need not be told).
    @discardableResult
    static func save(_ s: Snapshot) -> Bool {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        guard let data = try? enc.encode(s) else { return false }
        if let old = try? enc.encode(load()), old == data { return false }
        for grouped in PushKeyStore.places {
            let q = query(grouped: grouped)
            if SecItemUpdate(q as CFDictionary, [kSecValueData: data] as CFDictionary) == errSecSuccess { return true }
            var add = q
            add[kSecValueData] = data
            add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
            if SecItemAdd(add as CFDictionary, nil) == errSecSuccess { return true }
        }
        return false
    }
}

/// The events the person skipped, by occurrence ("<event id>|<start>") with the time each ends; old
/// ones are dropped. The app and the island's "Skip" button (which runs in the app) both write it.
enum SkippedEvents {
    private static let store = "eventSkips"
    private static var all: [String: Double] { UserDefaults.standard.dictionary(forKey: store) as? [String: Double] ?? [:] }

    static var keys: Set<String> { Set(all.keys) }
    static func key(eventID: String, start: Date) -> String { "\(eventID)|\(Int(start.timeIntervalSince1970))" }
    static func contains(_ key: String) -> Bool { all[key] != nil }

    static func set(_ key: String, end: Date, skipped: Bool) {
        var now = all
        if skipped { now[key] = end.timeIntervalSince1970 } else { now.removeValue(forKey: key) }
        let cutoff = Date.now.addingTimeInterval(-60 * 86_400).timeIntervalSince1970
        now = now.filter { $0.value > cutoff }
        UserDefaults.standard.set(now, forKey: store)
    }
}

/// The colours calendars are drawn in, everywhere: the app, the widgets and the islands.
enum EventColors {
    /// Red, orange, yellow, green, blue, purple, brown: iOS's own system colours from iOS 26 on,
    /// chosen out of six palettes. The same as `CalendarPalette.named`.
    private static let standard: [[Double]] = [
        [1.000, 0.220, 0.235], [1.000, 0.553, 0.157], [1.000, 0.800, 0.000], [0.204, 0.780, 0.349],
        [0.000, 0.533, 1.000], [0.796, 0.188, 0.878], [0.675, 0.498, 0.369],
    ]

    /// The same seven in other shades: the system calendar's own (the app's palette up to 2026-12-22),
    /// the app's before 2026-12-21, both still stored on servers and in overrides, then iOS's system
    /// colours (up to iOS 18, its dark ones, and from iOS 26 on), which calendars made on an iPhone may carry.
    private static let alike: [[[Double]]] = [
        [[1.00, 0.161, 0.408], [1.00, 0.584, 0.00], [1.00, 0.80, 0.00], [0.388, 0.855, 0.22], [0.106, 0.678, 0.973], [0.80, 0.451, 0.882], [0.635, 0.518, 0.369]],
        [[1.00, 0.19, 0.19], [1.00, 0.58, 0.00], [1.00, 0.80, 0.00], [0.55, 0.90, 0.45], [0.04, 0.52, 1.00], [0.95, 0.10, 0.95], [0.68, 0.52, 0.38]],
        [[1.00, 0.23, 0.19], [1.00, 0.58, 0.00], [1.00, 0.80, 0.00], [0.20, 0.78, 0.35], [0.00, 0.48, 1.00], [0.69, 0.32, 0.87], [0.64, 0.52, 0.37]],
        [[1.00, 0.27, 0.23], [1.00, 0.62, 0.04], [1.00, 0.84, 0.04], [0.19, 0.82, 0.35], [0.04, 0.52, 1.00], [0.75, 0.35, 0.95], [0.67, 0.56, 0.41]],
        [[1.00, 0.22, 0.24], [1.00, 0.55, 0.16], [1.00, 0.80, 0.00], [0.20, 0.78, 0.35], [0.00, 0.53, 1.00], [0.80, 0.19, 0.88], [0.67, 0.50, 0.37]],
    ]

    /// The colour a calendar is drawn in: one of the standard seven when it is that colour in
    /// another shade or close to one, else the colour itself.
    static func display(_ rgb: [Double]) -> [Double] {
        guard rgb.count >= 3 else { return [0.5, 0.5, 0.5] }
        // Asked for every event of every page; there are only as many colours as calendars.
        if let hit = known.withLock({ $0[rgb] }) { return hit }
        let found = nearest(rgb)
        known.withLock { if $0.count > 500 { $0.removeAll() }; $0[rgb] = found }
        return found
    }

    private static let known = OSAllocatedUnfairLock(initialState: [[Double]: [Double]]())

    private static func nearest(_ rgb: [Double]) -> [Double] {
        for shades in alike {
            if let i = shades.firstIndex(where: { distance($0, rgb) < 0.03 }) { return standard[i] }
        }
        let best = standard.min { distance($0, rgb) < distance($1, rgb) }!
        if distance(best, rgb) < 0.22 { return best }
        return rgb
    }

    static func color(_ rgb: [Double]) -> Color {
        let c = display(rgb)
        return Color(.sRGB, red: c[0], green: c[1], blue: c[2])
    }

    private static func distance(_ a: [Double], _ b: [Double]) -> Double {
        sqrt(zip(a, b).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) })
    }
}

/// An event's colours as the system calendar draws them. On the dark page: the title in the
/// calendar's colour at full strength on an opaque fill of the same colour at three tenths, worked
/// out in sRGB as the system calendar does (measured on macOS 26: orange #FF9500 gives a fill of
/// (75, 40, 0), blue #1BADF8 one of (0, 53, 87)). On the light page the two systems differ. The Mac:
/// the colour darkened a little for the title, on 22 % of it in white. iPhone (measured in Apple's
/// Calendar on iOS 27): 15 % of the colour in white (25 % in the month), the stick in the pure
/// colour, the title at half its strength, the time at three quarters. That was too pale for the owner: here
/// it is 24 % in the day too, and the time at seven tenths. Not adjustable.
extension Color {
    /// On iPhone it is a see-through layer, as in Apple's Calendar: the hour lines show under an event.
    /// Over plain white or black it gives the same colours as an opaque one.
    func eventFill(dark: Bool, month: Bool = false) -> Color {
        #if os(iOS)
        return opacity(dark ? 0.3 : month ? 0.25 : 0.24)
        #else
        let c = fillParts(dark: dark)
        return Color(.sRGB, red: c.r, green: c.g, blue: c.b)
        #endif
    }
    func eventInk(dark: Bool) -> Color {
        #if os(iOS)
        return dark ? eventVivid : dimmed(0.5)
        #else
        return dark ? eventVivid : mix(with: .black, by: 0.22)
        #endif
    }
    /// The time under a title, and the stripes over an event.
    func eventDetail(dark: Bool) -> Color {
        #if os(iOS)
        return dark ? eventVivid : dimmed(0.7)
        #else
        return eventInk(dark: dark)
        #endif
    }
    /// The stick at an event's left edge.
    func eventStick(dark: Bool) -> Color {
        #if os(iOS)
        return dark ? eventVivid : self
        #else
        return eventInk(dark: dark)
        #endif
    }

    private func dimmed(_ k: Double) -> Color {
        let c = srgb
        return Color(.sRGB, red: c.r * k, green: c.g * k, blue: c.b * k)
    }

    #if os(macOS)
    private func fillParts(dark: Bool) -> (r: Double, g: Double, b: Double) {
        let c = srgb
        if dark { return (c.r * 0.3, c.g * 0.3, c.b * 0.3) }
        let t = 0.22
        return (1 - (1 - c.r) * t, 1 - (1 - c.g) * t, 1 - (1 - c.b) * t)
    }
    #endif

    /// The colour at full brightness, with its hue and saturation kept.
    var eventVivid: Color {
        #if os(iOS)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(self).getHue(&h, saturation: &s, brightness: &b, alpha: &a) else { return self }
        #else
        guard let c = NSColor(self).usingColorSpace(.sRGB) else { return self }
        let h = c.hueComponent, s = c.saturationComponent, b = c.brightnessComponent, a = c.alphaComponent
        #endif
        return Color(hue: Double(h), saturation: Double(s), brightness: Double(max(b, 0.97)), opacity: Double(a))
    }

    /// The colour's sRGB parts.
    private var srgb: (r: Double, g: Double, b: Double) {
        #if os(iOS)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(r), Double(g), Double(b))
        #else
        guard let c = NSColor(self).usingColorSpace(.sRGB) else { return (0.5, 0.5, 0.5) }
        return (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
        #endif
    }
}

/// What a touch on a calendar widget opens: the calendar as it was left, or an event of it.
enum CalendarLink {
    static let host = "calendar"
    static let calendar = URL(string: "gryonixmail://calendar")!

    /// `id`: the event's own id and its start, as the app names it.
    static func event(_ id: String) -> URL? {
        var c = URLComponents(url: calendar, resolvingAgainstBaseURL: false)
        c?.queryItems = [.init(name: "event", value: id)]
        return c?.url
    }

    static func eventID(in url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "event" }?.value
    }

    /// The start that comes with the system's id of an event: every turn of a repeating event has the same id.
    static func start(in url: URL) -> Date? {
        let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "start" }?.value
        return raw.flatMap(Double.init).flatMap { $0.isFinite && abs($0) < 1e10 ? Date(timeIntervalSince1970: $0) : nil }
    }
}
