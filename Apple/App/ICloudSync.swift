import Foundation

/// iCloud for the app, turned on in Settings ▸ Synchronisation, for each device (`DeviceSync`):
///
/// - the settings and the signatures go through iCloud's key-value store, so every device of
///   the same Apple Account has them (a signature is kept under its mailbox's address, as the
///   mailbox has another id on every device);
/// - what lies on the device itself has a switch for each section: `OwnCloud` carries the calendars, lists
///   and contacts, `NotesCloud` the notes.
///
/// Everything is encrypted before it goes there (`CloudSeal`); without the key iCloud is left alone.
/// Passwords are never put there: they stay in the device's keychain.
@MainActor
enum ICloudSync {
    /// What this device does; `DeviceSync` decides it.
    static let enabledKey = "iCloudSync"
    static let containerID = "iCloud.com.skaymer.gryonixmail"
    private static let kvs = NSUbiquitousKeyValueStore.default
    private static let snapshotKey = "iCloudSyncSnapshot"
    private static let signaturesKey = "signaturesByAddress"
    /// All signatures of a mailbox; the key above goes on carrying the usual one for copies of the app that know only it.
    private static let signatureSetsKey = "signatureSetsByAddress"

    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    /// A device is connected by QR code: the same goes to it directly (`InstantLink`), and nothing to iCloud.
    static var linked: Bool { DeviceSync.paired.contains(where: \.on) }
    static var active: Bool { enabled || linked }
    /// iCloud is on, and this device has the key to it.
    static var cloud: Bool { enabled && CloudSeal.shared.ready }
    /// Where the files lie now, and what they are encrypted with.
    static var place: String { cloud ? "cloud " + CloudSeal.shared.stamp : "alone" }
    /// Settings can go somewhere.
    private static var carrying: Bool { cloud || linked }

    /// What iCloud's store holds, or without iCloud a store of this device's own, with the times of the changes.
    static let shelfKey = "linkSettings", shelfDatesKey = "linkSettingsAt"
    private static var shelfDates: [String: Date] {
        get { UserDefaults.standard.dictionary(forKey: shelfDatesKey) as? [String: Date] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: shelfDatesKey) }
    }
    private static func shelf(_ k: String) -> Any? { cloud ? CloudSeal.shared.value(k) : UserDefaults.standard.dictionary(forKey: shelfKey)?[k] }
    private static func putOnShelf(_ all: [String: Any?]) {
        guard !all.isEmpty else { return }
        if cloud {
            for (k, v) in all { CloudSeal.shared.put(k, v) }
            return
        }
        let d = UserDefaults.standard
        var there = d.dictionary(forKey: shelfKey) ?? [:]
        for (k, v) in all { there[k] = v }
        d.set(there, forKey: shelfKey)
    }

    /// The settings changed since the devices were connected, for one that comes near again.
    static func dated() -> Data? {
        guard linked else { return nil }
        let at = shelfDates.filter { $0.value > .distantPast }
        let values = at.keys.reduce(into: [String: Any]()) { $0[$1] = shelf($1) }
        guard !values.isEmpty else { return nil }
        return try? PropertyListSerialization.data(fromPropertyList: ["values": values, "at": at.filter { values[$0.key] != nil }], format: .binary, options: 0)
    }

    static func came(dated data: Data) {
        guard carrying, let all = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let values = all["values"] as? [String: Any], let at = all["at"] as? [String: Date] else { return }
        var mine = shelfDates
        let newer = at.filter { $0.value > (mine[$0.key] ?? .distantPast) && values[$0.key] != nil }
        guard !newer.isEmpty, let told = try? PropertyListSerialization.data(fromPropertyList: values.filter { newer[$0.key] != nil }, format: .binary, options: 0) else { return }
        came(told)
        mine.merge(newer) { $1 }
        shelfDates = mine
    }

    private static var started = false
    private static var applying = false
    private static var pushTask: Task<Void, Never>?

    // MARK: Start

    /// Called on launch and whenever the settings change; does nothing until iCloud is on.
    static func start() {
        guard carrying, !started else { return }
        started = true
        DebugLog.write("icloud sync: on")
        NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                                               object: kvs, queue: .main) { note in
            let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
            MainActor.assumeIsolated {
                guard cloud else { return }
                // From a device with an older version of the app.
                if keys.contains(where: { !$0.hasPrefix(CloudSeal.prefix) && $0 != CloudSeal.markKey && !DeviceSync.owns($0) }) { CloudSeal.shared.migrate() }
                pull(keys.compactMap { $0.hasPrefix(CloudSeal.prefix) ? String($0.dropFirst(CloudSeal.prefix.count)) : nil })
            }
        }
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { settingsChanged() }
        }
        if cloud { CloudSeal.shared.migrate(); kvs.synchronize() }
        pull(nil)
        push()
    }

    /// The key came, or is another one.
    static func sealChanged() {
        guard carrying else { return }
        if !started { start(); return }
        if cloud { CloudSeal.shared.migrate(); kvs.synchronize() }
        pull(nil)
        push()
    }

    /// Nothing counts as shared any more: all of it is sent again.
    static func forgetShared() { snapshot = [:] }

    /// The person turned iCloud on or off in the Settings app.
    static func settingsChanged() {
        if !carrying { return }
        if !started { start(); return }
        guard !applying else { return }
        pushTask?.cancel()
        pushTask = Task {
            try? await Task.sleep(for: InstantLink.shared.near.isEmpty ? .seconds(1) : .milliseconds(100))
            if !Task.isCancelled { push() }
        }
    }

    /// The app came back to the screen: what other devices wrote meanwhile comes in.
    static func returned() {
        CloudSeal.shared.begin()
        DeviceSync.shared.start()
        OwnCloud.shared.returned()
        guard carrying else { return }
        if !started { start(); return }
        if enabled { kvs.synchronize() }
        pull(nil)
    }

    // MARK: Settings and signatures

    /// Every key of the settings' pages, read from the bundle itself, and the app's own few.
    private static let keys: [String] = {
        var out: Set<String> = ["summaryLanguage", ReplyExample.key, ReplyExample.ownKey, TranslateTarget.favouritesKey, Glossary.key, TranslationMemory.key, VIP.key,
                                "remindersSorts", "notesBar", Snoozed.key, Awaited.key, NeedsAnswer.key, Upcoming.hiddenKey, LetterTemplates.key, NotesLock.restKey, MyPlaces.key, Birthdays.key, MyCard.ownKey,
                                "placeHomeAddress", "placeWorkAddress", "placeHomeAddress.at", "placeHomeAddress.for", "placeHomeAddress.radius",
                                "placeWorkAddress.at", "placeWorkAddress.for", "placeWorkAddress.radius"]
        guard let dir = Bundle.main.url(forResource: "SettingsPages", withExtension: "bundle"),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return Array(out) }
        for f in files where f.pathExtension == "plist" {
            guard let d = NSDictionary(contentsOf: f) as? [String: Any],
                  let specs = d["PreferenceSpecifiers"] as? [[String: Any]] else { continue }
            for s in specs { if let k = s["Key"] as? String { out.insert(k) } }
        }
        out.formUnion(OwnPart.allCases.flatMap { [$0.shownKey, $0.cloudKey] })
        // One device tells of the morning, not all of them.
        out.subtract(["dayBriefTime", WakeTimes.workdays, WakeTimes.weekend])
        // The settings page's own copies of the island's look (`SettingsMirror`).
        out = out.filter { !$0.hasPrefix("island.") }
        return Array(out)
    }()

    /// What was last sent or taken, to tell a change made here from one made elsewhere.
    private static var snapshot: [String: Any] {
        get { UserDefaults.standard.dictionary(forKey: snapshotKey) ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: snapshotKey) }
    }

    private static func same(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case let (x as NSObject, y as NSObject): x.isEqual(y)
        default: false
        }
    }

    private static func push() {
        guard carrying else { return }
        let d = UserDefaults.standard
        var snap = snapshot, told: [String: Any] = [:], put: [String: Any?] = [:]
        for k in keys {
            let mine = d.object(forKey: k)
            guard !same(mine, snap[k]) else { continue }
            put.updateValue(mine, forKey: k)
            snap[k] = mine
            told[k] = mine
        }
        // Signatures under the mailbox's address.
        for (signaturesKey, sigs) in [(signaturesKey, signaturesByAddress()), (signatureSetsKey, signatureSetsByAddress())]
        where !same(sigs as NSDictionary, snap[signaturesKey]) {
            var merged = shelf(signaturesKey) as? [String: String] ?? [:]
            for (k, v) in sigs { merged[k] = v }
            // A signature emptied here is emptied everywhere.
            if let before = snap[signaturesKey] as? [String: String] {
                for k in before.keys where sigs[k] == nil { merged.removeValue(forKey: k) }
            }
            put.updateValue(merged, forKey: signaturesKey)
            snap[signaturesKey] = sigs
            told[signaturesKey] = merged
        }
        snapshot = snap
        putOnShelf(put)
        if cloud { kvs.synchronize() }
        if linked, !put.isEmpty || d.object(forKey: shelfDatesKey) == nil {
            // What stood here before the devices met is not newer than what stood there.
            let first = d.object(forKey: shelfDatesKey) == nil
            shelfDates.merge(put.keys.map { ($0, first ? .distantPast : .now) }) { $1 }
            if first && !cloud { return }
        }
        if !told.isEmpty, let data = try? PropertyListSerialization.data(fromPropertyList: told, format: .binary, options: 0) { InstantLink.shared.say(.settings(data)) }
    }

    /// The same, straight from a device near: taken as if iCloud had brought it.
    static func came(_ data: Data) {
        guard carrying, started, let all = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return }
        let known = all.filter { keys.contains($0.key) || $0.key == signaturesKey || $0.key == signatureSetsKey }
        putOnShelf(known)
        if linked { shelfDates.merge(known.keys.map { ($0, .now) }) { $1 } }
        pull(Array(known.keys))
    }

    private static func pull(_ changed: [String]?) {
        guard carrying else { return }
        applying = true
        defer { applying = false }
        let d = UserDefaults.standard
        var snap = snapshot, fresh: [String: Any] = [:]
        // What iCloud brought goes on to the devices that have none.
        defer {
            if cloud, linked, !fresh.isEmpty {
                shelfDates.merge(fresh.keys.map { ($0, .now) }) { $1 }
                if let data = try? PropertyListSerialization.data(fromPropertyList: fresh, format: .binary, options: 0) { InstantLink.shared.passOn(settings: data) }
            }
        }
        let parts = Set(OwnPart.allCases.flatMap { [$0.shownKey, $0.cloudKey] })
        var partsChanged = false
        defer { if partsChanged { Task { OwnCloud.shared.returned(); NotesCloud.shared.returned(); OwnPart.apply() } } }
        for k in changed ?? keys where keys.contains(k) {
            guard let theirs = shelf(k) else { continue }
            if !same(theirs, d.object(forKey: k)) {
                d.set(theirs, forKey: k)
                fresh[k] = theirs
                if parts.contains(k) { partsChanged = true }
                if k == Snoozed.key { Task { MailStore.shared.snoozedChanged() } }
                if k == LetterTemplates.key { Task { LetterTemplates.shared.adopt() } }
                if k == Upcoming.hiddenKey { Task { await MailStore.shared.refreshUpcoming() } }
                if k == NeedsAnswer.key { Task { MailStore.shared.settledChanged() } }
                if k == Awaited.key { Task { MailStore.shared.awaitedChanged() } }
            }
            snap[k] = theirs
        }
        if changed == nil || changed?.contains(signatureSetsKey) == true,
           let theirs = shelf(signatureSetsKey) as? [String: String] {
            for account in MailStore.shared.allAccounts {
                if let raw = theirs[account.email.lowercased()], let all = try? JSONDecoder().decode(SignatureSet.self, from: Data(raw.utf8)) {
                    AccountSignatures.save(all, for: account.id)
                }
            }
            snap[signatureSetsKey] = signatureSetsByAddress()
        }
        if changed == nil || changed?.contains(signaturesKey) == true,
           let theirs = shelf(signaturesKey) as? [String: String] {
            for account in MailStore.shared.allAccounts {
                let address = account.email.lowercased()
                if let text = theirs[address], text != AccountSignatures.own(account.id) {
                    AccountSignatures.set(text, for: account.id)
                }
            }
            snap[signaturesKey] = signaturesByAddress()
        }
        snapshot = snap
    }

    private static func signatureSetsByAddress() -> [String: String] {
        let write = JSONEncoder()
        // The same words for the same signatures, else they would look changed each time.
        write.outputFormatting = .sortedKeys
        var out: [String: String] = [:]
        for account in MailStore.shared.allAccounts {
            let all = AccountSignatures.set(of: account.id)
            if all != SignatureSet(), let data = try? write.encode(all) { out[account.email.lowercased()] = String(decoding: data, as: UTF8.self) }
        }
        return out
    }

    private static func signaturesByAddress() -> [String: String] {
        var out: [String: String] = [:]
        for account in MailStore.shared.allAccounts {
            let text = AccountSignatures.own(account.id)
            if !text.isEmpty { out[account.email.lowercased()] = text }
        }
        return out
    }
}
