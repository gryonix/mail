import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// Which devices of the person are kept alike.
/// Every device writes a line about itself into iCloud's key-value store and may change the switch in another's line.
/// What a device then does stands in its own setting `iCloudSync`: the general switch and its own one, both on.
///
/// As long as nobody has switched it on anywhere, nothing at all is written there.
@MainActor @Observable
final class DeviceSync {
    static let shared = DeviceSync()

    struct Device: Identifiable, Equatable {
        let id: String
        var name: String
        var system: String
        var on: Bool
        var seen: Date
        /// Its public key for the direct link (`InstantLink`).
        var key: Data?
    }

    /// A device that was connected by QR code: it is spoken to directly, with iCloud or without.
    struct Paired: Codable { var id, name, system: String; var key: Data; var on = true }
    static let pairedKey = "linkPaired"
    static var paired: [Paired] {
        get { UserDefaults.standard.data(forKey: pairedKey).flatMap { try? JSONDecoder().decode([Paired].self, from: $0) } ?? [] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: pairedKey) }
    }

    static func byCode(_ id: String) -> Bool { paired.contains { $0.id == id && $0.on } }

    /// This device's own name among them; it stays here in a transfer (`TransferSettings`).
    static let idKey = "syncDeviceID"
    private static let allKey = "syncAll", prefix = "syncDevice."
    /// What it writes itself: read before there is a key (`CloudSeal`), so it is not encrypted.
    static func owns(_ name: String) -> Bool { name == allKey || name.hasPrefix(prefix) }

    /// The switch over all devices.
    private(set) var all = false
    private(set) var devices: [Device] = []
    /// What this device does.
    private(set) var enabled = ICloudSync.enabled
    /// Some device is connected by QR code.
    private(set) var linked = ICloudSync.linked

    let mine: String
    @ObservationIgnored private let kvs = NSUbiquitousKeyValueStore.default
    @ObservationIgnored private var started = false

    private init() {
        let d = UserDefaults.standard
        mine = d.string(forKey: Self.idKey) ?? UUID().uuidString
        if d.string(forKey: Self.idKey) == nil { d.set(mine, forKey: Self.idKey) }
    }

    /// Nobody is signed in to iCloud on this device: the switches would do nothing.
    var signedOut: Bool { FileManager.default.ubiquityIdentityToken == nil }

    // MARK: Listening

    /// Called at launch, whether anything is on or not: another device may switch this one on.
    func start() {
        guard !started else { return look() }
        started = true
        NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: kvs, queue: .main) { note in
            let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
            MainActor.assumeIsolated {
                if keys.isEmpty || keys.contains(where: { Self.owns($0) || $0 == CloudSeal.markKey }) { DeviceSync.shared.look() }
            }
        }
        kvs.synchronize()
        look()
    }

    /// Reads what stands there, and does as it says.
    private func look() {
        #if DEBUG
        // Said for one start only: nothing of it is kept.
        if UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[ICloudSync.enabledKey] != nil { return read() }
        #endif
        // It was on before there was a list of devices.
        if kvs.object(forKey: Self.allKey) == nil, ICloudSync.enabled {
            kvs.set(true, forKey: Self.allKey)
            write(on: true)
        }
        guard kvs.object(forKey: Self.allKey) != nil else { return read() }
        // A device that was not there yet says that it is: off, until somebody switches it on.
        let line = kvs.dictionary(forKey: Self.prefix + mine)
        let seen = line?["seen"] as? Date ?? .distantPast
        if line == nil || Date.now.timeIntervalSince(seen) > 6 * 3600 || line?["name"] as? String != Self.name || line?["system"] as? String != Self.system || line?["key"] as? Data != LinkKey.shown { write(on: line?["on"] as? Bool ?? false) }
        read()
        follow()
    }

    private func read() {
        var found: [Device] = kvs.dictionaryRepresentation.compactMap { key, value in
            guard key.hasPrefix(Self.prefix), let v = value as? [String: Any], let name = v["name"] as? String else { return nil }
            return Device(id: String(key.dropFirst(Self.prefix.count)), name: name, system: v["system"] as? String ?? "",
                          on: v["on"] as? Bool ?? false, seen: v["seen"] as? Date ?? .distantPast, key: v["key"] as? Data)
        }
        for p in Self.paired {
            if let i = found.firstIndex(where: { $0.id == p.id }) { found[i].key = p.key; found[i].on = p.on } else {
                found.append(Device(id: p.id, name: p.name, system: p.system, on: p.on, seen: .distantPast, key: p.key))
            }
        }
        if let i = found.firstIndex(where: { $0.id == mine }) { (found[i].name, found[i].system) = (Self.name, Self.system) } else {
            found.append(Device(id: mine, name: Self.name, system: Self.system, on: ICloudSync.enabled, seen: .now))
        }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "gmDevices") {
            found += [Device(id: "x1", name: "iPhone", system: "iOS 27.3", on: true, seen: .now.addingTimeInterval(-600)),
                      Device(id: "x2", name: "iPad", system: "iPadOS 27.3", on: false, seen: .now.addingTimeInterval(-90_000))]
        }
        #endif
        // This one first, the others by their names.
        devices = found.sorted { a, b in
            if (a.id == mine) != (b.id == mine) { return a.id == mine }
            return a.name == b.name ? a.id < b.id : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        all = kvs.object(forKey: Self.allKey) as? Bool ?? ICloudSync.enabled
        if enabled != ICloudSync.enabled { enabled = ICloudSync.enabled }
        if linked != ICloudSync.linked { linked = ICloudSync.linked }
    }

    private func follow() {
        turn(all && devices.contains { $0.id == mine && $0.on })
        if enabled { CloudSeal.shared.look() }
        InstantLink.shared.look()
    }

    /// The other devices that are kept alike, with their keys: only these are spoken to directly.
    var trusted: [String: Data] {
        #if DEBUG
        if #available(iOS 26.0, *), let peer = LinkTest.peer { return [peer: LinkTest.key(peer).publicKey.rawRepresentation] }
        #endif
        var out: [String: Data] = [:]
        if all { for d in devices where d.id != mine && d.on { out[d.id] = d.key } }
        for p in Self.paired { out[p.id] = p.on ? p.key : nil }
        return out
    }

    private func turn(_ on: Bool) {
        guard on != ICloudSync.enabled else { return }
        UserDefaults.standard.set(on, forKey: ICloudSync.enabledKey)
        enabled = on
        DebugLog.write("devices: this one is \(on ? "on" : "off")")
        SettingsPages.applied(ICloudSync.enabledKey)
    }

    // MARK: The switches

    func setAll(_ on: Bool) {
        kvs.set(on, forKey: Self.allKey)
        // Whoever switches it on here means this device.
        if on { write(on: true) }
        kvs.synchronize()
        read()
        all = on
        if on, let i = devices.firstIndex(where: { $0.id == mine }) { devices[i].on = true }
        follow()
    }

    func set(_ id: String, _ on: Bool) {
        var known = Self.paired
        if let i = known.firstIndex(where: { $0.id == id }) { known[i].on = on; Self.paired = known }
        if id == mine { write(on: on) } else if var line = kvs.dictionary(forKey: Self.prefix + id) {
            line["on"] = on
            kvs.set(line, forKey: Self.prefix + id)
        }
        kvs.synchronize()
        if let i = devices.firstIndex(where: { $0.id == id }) { devices[i].on = on }
        if kvs.object(forKey: Self.allKey) != nil { follow() }
        pairsChanged()
    }

    /// A device that is not used any more. It comes back by itself when the app is opened there.
    func forget(_ id: String) {
        guard id != mine else { return }
        kvs.removeObject(forKey: Self.prefix + id)
        kvs.synchronize()
        Self.paired.removeAll { $0.id == id }
        devices.removeAll { $0.id == id }
        pairsChanged()
    }

    /// Both have read each other's keys by the QR code.
    func pair(_ p: Paired) {
        Self.paired.removeAll { $0.id == p.id }
        Self.paired.append(p)
        pairsChanged()
    }

    /// A device near says what it is called and what it runs now: known by the QR code alone, it had stayed as on that day.
    func told(_ id: String, name: String, system: String) {
        guard let d = devices.first(where: { $0.id == id }), d.name != name || d.system != system else { return }
        var known = Self.paired
        if let i = known.firstIndex(where: { $0.id == id }) { (known[i].name, known[i].system) = (name, system); Self.paired = known }
        if var line = kvs.dictionary(forKey: Self.prefix + id) {
            (line["name"], line["system"]) = (name, system)
            kvs.set(line, forKey: Self.prefix + id)
        }
        read()
    }

    private func pairsChanged() {
        read()
        InstantLink.shared.look()
        ICloudSync.settingsChanged()
        OwnCloud.shared.returned()
        NotesCloud.shared.returned()
    }

    private func write(on: Bool) {
        kvs.set(["name": Self.name, "system": Self.system, "on": on, "seen": Date.now, "key": LinkKey.shown], forKey: Self.prefix + mine)
    }

    // MARK: What it says of itself

    static var name: String {
        #if os(macOS)
        Host.current().localizedName ?? "Mac"
        #else
        UIDevice.current.name
        #endif
    }

    static var system: String {
        #if os(macOS)
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion)"
        #else
        return "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        #endif
    }
}

/// The app's own space: the calendars, lists, notes and people that belong to no mailbox. It is the same everywhere in
/// the app and on every device, and is called so: "On My Devices (iCloud)".
enum OwnPart: String, CaseIterable, Identifiable {
    case calendars, reminders, notes, contacts
    var id: String { rawValue }

    /// Whether it is shown at all.
    var shownKey: String {
        switch self {
        case .calendars: "ownCalendarsOn"
        case .reminders: "ownRemindersOn"
        case .notes: "ownNotesOn"
        case .contacts: "ownContactsOn"
        }
    }
    /// Whether it goes to iCloud.
    var cloudKey: String { rawValue + "InICloud" }

    var shown: Bool { UserDefaults.standard.object(forKey: shownKey) as? Bool ?? true }
    var carried: Bool { UserDefaults.standard.object(forKey: cloudKey) as? Bool ?? true }

    static var name: String { String(localized: "На моих устройствах") }
    /// "iCloud" only while it is true for this section.
    @MainActor var name: String { Self.name + (DeviceSync.shared.enabled && carried ? " (iCloud)" : "") }

    @MainActor func show(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: shownKey)
        SettingsPages.changed(shownKey)
    }
    @MainActor func carry(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: cloudKey)
        SettingsPages.changed(cloudKey)
    }

    /// The sections do as the settings say: they were changed here, or on another device.
    @MainActor static func apply() {
        NotesStore.shared.setOwn(notes.shown)
        PeopleStore.shared.setDevice(contacts.shown)
        CalendarStore.shared.settingsChanged()
        RemindersStore.shared.reloadSoon()
        // The name of the place may be another one.
        PeopleStore.shared.resort()
    }
}

/// What Apple's own apps keep on the device, for whoever switched the lasting access on: never called like our own.
enum AppleOwn {
    static var calendars: String { String(localized: "Календарь Apple") }
    static var reminders: String { String(localized: "Напоминания Apple") }
    static func contacts(_ device: String) -> String { String(localized: "Контакты Apple") + " (\(device))" }
}
