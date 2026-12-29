import CryptoKit
import Foundation
import LocalAuthentication
import Observation

/// Everything the app puts into iCloud is encrypted here first: AES-256-GCM, with a key iCloud never
/// sees. A device gets the key from another one it was connected to by QR code (`InstantLink`, agreed with X-Wing:
/// ML-KEM-768 and X25519), or from the spare key the person wrote down. In the open stay: the list of the devices, which
/// has to be read before there is a key, the names of the files, their sizes and times.
///
/// Which key is the one for all stands in iCloud too, by its name only. Two devices that each made one agree by
/// themselves: the higher turn, then the older. Whatever is found unencrypted, or with a key that is not the one, is
/// written anew (`NotesCloudDisk.sealOpen`, `migrate`).
@MainActor @Observable
final class CloudSeal {
    static let shared: CloudSeal = {
        #if DEBUG
        if let name = UserDefaults.standard.string(forKey: "gmSeal") {
            let one = CloudSeal(store: .memory(), keep: { _ in true }, keys: [])
            one.add([Key(Data(SHA256.hash(data: Data(name.utf8))), made: .distantPast)])
            one.look(signedOut: false)
            return one
        }
        #endif
        return CloudSeal(store: .iCloud, keep: SealKeychain.save, keys: SealKeychain.all())
    }()

    struct Key: Codable, Equatable, Sendable {
        let id: String
        let data: Data
        let made: Date
        /// Raised when somebody began anew because no device had the key any more.
        let turn: Int

        init(_ data: Data, made: Date = .now, turn: Int = 0) {
            self.data = data
            // Whole seconds: it goes through iCloud and back.
            self.made = Date(timeIntervalSince1970: made.timeIntervalSince1970.rounded())
            self.turn = turn
            id = Self.name(of: data)
        }
        static func name(of data: Data) -> String { SHA256.hash(data: Data("gryonixmail seal".utf8) + data).prefix(4).map { String(format: "%02x", $0) }.joined() }
        var isSound: Bool { data.count == 32 && id == Self.name(of: data) }
        func beats(_ o: Key) -> Bool { Self.beats((turn, made, id), (o.turn, o.made, o.id)) }
        static func beats(_ a: (Int, Date, String), _ b: (Int, Date, String)) -> Bool {
            a.0 != b.0 ? a.0 > b.0 : a.1 != b.1 ? a.1 < b.1 : a.2 < b.2
        }
    }

    /// iCloud's key-value store, or one for the tests.
    struct Store {
        var get: (String) -> Any?
        var set: (String, Any?) -> Void
        var names: () -> [String]

        static let iCloud = Store(get: { NSUbiquitousKeyValueStore.default.object(forKey: $0) },
                                  set: { k, v in if let v { NSUbiquitousKeyValueStore.default.set(v, forKey: k) } else { NSUbiquitousKeyValueStore.default.removeObject(forKey: k) } },
                                  names: { Array(NSUbiquitousKeyValueStore.default.dictionaryRepresentation.keys) })
        #if DEBUG
        static func memory() -> Store {
            final class Box { var all: [String: Any] = [:] }
            let box = Box()
            return Store(get: { box.all[$0] }, set: { box.all[$0] = $1 }, names: { Array(box.all.keys) })
        }
        #endif
    }

    nonisolated static let markKey = "sealKey", prefix = "s."
    private static let anewKey = "iCloudSealAnew", savedKey = "iCloudSealSaved"

    @ObservationIgnored private let store: Store
    @ObservationIgnored private let keep: (Key) -> Bool
    @ObservationIgnored private(set) var keys: [Key]
    /// What everything is encrypted with. Nil: nothing goes to iCloud and nothing is read there.
    private(set) var main: Key?
    /// iCloud is encrypted with a key this device does not have.
    private(set) var waiting = false
    /// The keychain did not take the key: then nothing is encrypted with it, for it would be lost with the app.
    private(set) var failed = false

    var ready: Bool { main != nil }
    /// The person has seen the spare key.
    private(set) var saved: Bool

    init(store: Store, keep: @escaping (Key) -> Bool, keys: [Key]) {
        (self.store, self.keep, self.keys) = (store, keep, keys)
        saved = UserDefaults.standard.string(forKey: Self.savedKey) != nil
    }

    /// Changes with every key that comes: the folders are then opened anew.
    var stamp: String { (main?.id ?? "") + keys.map(\.id).sorted().joined() }

    var box: CloudBox? {
        main.map { CloudBox(keys: Dictionary(keys.map { ($0.id, SymmetricKey(data: $0.data)) }) { a, _ in a }, main: $0.id, dropsLocked: UserDefaults.standard.string(forKey: Self.anewKey) == $0.id) }
    }

    // MARK: Which key

    /// Called whenever iCloud is on and something may have changed.
    func look(signedOut: Bool? = nil) {
        guard !(signedOut ?? DeviceSync.shared.signedOut) else { return become(nil, waiting: false) }
        let best = keys.reduce(nil as Key?) { a, k in a.map { k.beats($0) ? k : $0 } ?? k }
        guard let mark = store.get(Self.markKey) as? [String: Any], let id = mark["id"] as? String else {
            guard let key = best ?? create(turn: 0) else { return become(nil, waiting: false) }
            tell(key)
            return become(key, waiting: false)
        }
        let made = Date(timeIntervalSince1970: mark["made"] as? Double ?? 0), turn = mark["turn"] as? Int ?? 0
        if let best, best.id != id, Key.beats((best.turn, best.made, best.id), (turn, made, id)) {
            tell(best)
            return become(best, waiting: false)
        }
        let theirs = keys.first { $0.id == id }
        become(theirs, waiting: theirs == nil)
    }

    private func create(turn: Int) -> Key? {
        let key = Key(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }, turn: turn)
        failed = !keep(key)
        if failed { DebugLog.write("seal: the keychain did not take the key"); return nil }
        keys.append(key)
        return key
    }

    private func tell(_ k: Key) { store.set(Self.markKey, ["id": k.id, "made": k.made.timeIntervalSince1970, "turn": k.turn] as [String: Any]) }

    private func become(_ key: Key?, waiting: Bool) {
        if self.waiting != waiting { self.waiting = waiting }
        guard main != key else { return }
        main = key
        DebugLog.write("seal: \(key == nil ? (waiting ? "waits for the key" : "none") : "has the key")")
        changed()
    }

    private func changed() {
        guard self === Self.held else { return }
        ICloudSync.sealChanged()
        OwnCloud.shared.returned()
        NotesCloud.shared.returned()
        InstantLink.shared.sayCloudy()
        InstantLink.shared.sayKeys()
    }
    /// Only the app's own one moves the app; the tests have others.
    private static weak var held: CloudSeal?
    func begin() { Self.held = self }

    /// Keys of a device connected by QR code, or the spare one.
    @discardableResult func add(_ more: [Key]) -> Bool {
        var new = false
        for k in more where k.isSound && !keys.contains(where: { $0.id == k.id }) {
            guard keep(k) else { failed = true; continue }
            keys.append(k)
            new = true
        }
        return new
    }

    func came(_ more: [Key]) {
        guard add(more) else { return }
        DebugLog.write("seal: a key came, \(keys.count) here")
        let before = main
        if ICloudSync.enabled { look() }
        // The same one is used, but more can be read.
        if main != nil, main == before { changed() }
    }

    /// No device has the key any more: a new one, and what cannot be read in iCloud is replaced by what is here.
    func startAnew() {
        let turn = ((store.get(Self.markKey) as? [String: Any])?["turn"] as? Int ?? 0) + 1
        guard let key = create(turn: turn) else { return }
        UserDefaults.standard.set(key.id, forKey: Self.anewKey)
        for name in store.names() where name.hasPrefix(Self.prefix) && value(String(name.dropFirst(Self.prefix.count))) == nil { store.set(name, nil) }
        tell(key)
        ICloudSync.forgetShared()
        become(key, waiting: false)
    }

    // MARK: Settings

    func value(_ name: String) -> Any? {
        guard let data = store.get(Self.prefix + name) as? Data, let plain = box(reads: data, Self.prefix + name),
              let list = try? PropertyListSerialization.propertyList(from: plain, format: nil) as? [Any] else { return nil }
        return list.first
    }
    private func box(reads data: Data, _ name: String) -> Data? {
        guard case .sealed(let plain, _)? = box?.open(data, name) else { return nil }
        return plain
    }

    func put(_ name: String, _ value: Any?) {
        guard let value else { return store.set(Self.prefix + name, nil) }
        guard let plain = try? PropertyListSerialization.data(fromPropertyList: [value], format: .binary, options: 0),
              let data = box?.seal(plain, Self.prefix + name) else { return }
        store.set(Self.prefix + name, data)
    }

    /// Settings that lie there in the open, from an earlier version, or with a key that is not the one.
    func migrate() {
        guard let box else { return }
        var moved = 0
        for name in store.names() where name != Self.markKey && !DeviceSync.owns(name) {
            if name.hasPrefix(Self.prefix) {
                let bare = String(name.dropFirst(Self.prefix.count))
                if let data = store.get(name) as? Data, case .sealed(_, current: false) = box.open(data, name) { put(bare, value(bare)); moved += 1 }
                continue
            }
            // What is there encrypted already is newer than what an old version left.
            if store.get(Self.prefix + name) == nil { put(name, store.get(name)) }
            if store.get(Self.prefix + name) != nil { store.set(name, nil); moved += 1 }
        }
        if moved > 0 { DebugLog.write("seal: \(moved) settings encrypted") }
    }

    // MARK: The spare key

    /// The key itself, in groups of four; the last byte tells a slip of the pen.
    var spare: String? {
        guard let main else { return nil }
        let text = Base32.write(Self.packed(main))
        return stride(from: 0, to: text.count, by: 4).map { i in String(text.dropFirst(i).prefix(4)) }.joined(separator: " ")
    }
    /// The key, its turn, when it was made: all another device has to know.
    private static func packed(_ k: Key) -> Data {
        var out = k.data + Data([UInt8(clamping: k.turn)])
        withUnsafeBytes(of: UInt32(clamping: Int(k.made.timeIntervalSince1970)).bigEndian) { out.append(contentsOf: $0) }
        return out + SHA256.hash(data: out).prefix(3)
    }
    static func read(_ text: String) -> Key? {
        guard let all = Base32.read(text), all.count == 40, Data(SHA256.hash(data: all.prefix(37)).prefix(3)) == all.suffix(3) else { return nil }
        let bytes = [UInt8](all), made = bytes[33..<37].reduce(0.0) { $0 * 256 + Double($1) }
        return Key(Data(bytes[..<32]), made: Date(timeIntervalSince1970: made), turn: Int(bytes[32]))
    }

    enum Entry { case opened, notAKey, another }
    func enter(_ text: String) -> Entry {
        guard let key = Self.read(text) else { return .notAKey }
        if let mark = store.get(Self.markKey) as? [String: Any], let id = mark["id"] as? String, id != key.id { return .another }
        came([key])
        look()
        return ready ? .opened : .another
    }

    func noteSaved() {
        UserDefaults.standard.set(main?.id, forKey: Self.savedKey)
        saved = true
    }

    /// Face ID, Touch ID or the passcode before the key is shown; a device without any of them shows it.
    static func mayShow() async -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return true }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: String(localized: "Чтобы показать запасной ключ."))) ?? false
    }
}

/// Encrypts and reads files, away from the screen too.
struct CloudBox: Sendable {
    let keys: [String: SymmetricKey]
    let main: String
    /// Begun anew: what no key here opens is replaced.
    var dropsLocked = false

    enum Opened { case plain(Data), sealed(Data, current: Bool), locked }
    static let mark = Data("gms1".utf8), head = 12

    /// "gms1", the name of the key, and the rest as AES-GCM gives it. The file's own name is sealed in: no file can be
    /// passed off as another.
    func seal(_ data: Data, _ name: String) -> Data? {
        guard let key = keys[main], let box = try? AES.GCM.seal(data, using: key, authenticating: Data(name.utf8)).combined else { return nil }
        return Self.mark + Data(main.utf8) + box
    }

    func open(_ data: Data, _ name: String) -> Opened {
        guard data.starts(with: Self.mark), data.count > Self.head else { return .plain(data) }
        let id = String(decoding: data.dropFirst(Self.mark.count).prefix(8), as: UTF8.self)
        guard let key = keys[id], let box = try? AES.GCM.SealedBox(combined: data.dropFirst(Self.head)),
              let plain = try? AES.GCM.open(box, using: key, authenticating: Data(name.utf8)) else { return .locked }
        return .sealed(plain, current: id == main)
    }

    func isCurrent(_ start: Data) -> Bool { start.prefix(Self.head) == Self.mark + Data(main.utf8) }
}

/// Letters and digits nobody mistakes for one another (Crockford).
enum Base32 {
    private static let signs = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    static func write(_ data: Data) -> String {
        var out = "", bits = 0, held = 0
        for b in data {
            held = held << 8 | Int(b); bits += 8
            while bits >= 5 { bits -= 5; out.append(signs[held >> bits & 31]); held &= (1 << bits) - 1 }
        }
        if bits > 0 { out.append(signs[held << (5 - bits) & 31]) }
        return out
    }

    static func read(_ text: String) -> Data? {
        var out = Data(), bits = 0, held = 0
        for c in text.uppercased() where !c.isWhitespace && c != "-" {
            let c: Character = c == "O" ? "0" : c == "I" || c == "L" ? "1" : c
            guard let v = signs.firstIndex(of: c) else { return nil }
            held = held << 5 | v; bits += 5
            if bits >= 8 { bits -= 8; out.append(UInt8(held >> bits & 255)); held &= (1 << bits) - 1 }
        }
        return out
    }
}

/// The keys, in this device's keychain only: iCloud Keychain does not carry them.
private enum SealKeychain {
    private static let place: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.skaymer.gryonixmail.seal", kSecUseDataProtectionKeychain: true]

    static func all() -> [CloudSeal.Key] {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(place.merging([kSecReturnData: true, kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll]) { $1 } as CFDictionary, &found)
        guard status == errSecSuccess, let items = found as? [[CFString: Any]] else {
            if status != errSecItemNotFound { DebugLog.write("seal: the keychain was not read: \(status)") }
            return []
        }
        return items.compactMap { ($0[kSecValueData] as? Data).flatMap { try? JSONDecoder().decode(CloudSeal.Key.self, from: $0) } }.filter(\.isSound)
    }

    /// True only when it can be read again.
    static func save(_ key: CloudSeal.Key) -> Bool {
        guard let data = try? JSONEncoder().encode(key) else { return false }
        let status = SecItemAdd(place.merging([kSecAttrAccount: key.id, kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 } as CFDictionary, nil)
        return (status == errSecSuccess || status == errSecDuplicateItem) && all().contains { $0.id == key.id && $0.data == key.data }
    }
}

#if DEBUG
/// `-gmSealTest YES`: two devices that share one made-up iCloud, in memory and in a folder of the test's own.
extension CloudSeal {
    static func test() async {
        guard UserDefaults.standard.bool(forKey: "gmSealTest") else { return }
        func say(_ what: String, _ ok: Bool) { print("SEAL", ok ? "ok  " : "FAIL", what) }
        let cloud = Store.memory()
        func device() -> CloudSeal { CloudSeal(store: cloud, keep: { _ in true }, keys: []) }
        cloud.set("replyExample", "Hello secret")
        cloud.set("syncDevice.x", ["name": "iPhone"])
        let a = device(), b = device()
        a.look(signedOut: false); a.migrate()
        say("the first makes the key, the settings are encrypted", a.ready && cloud.get("replyExample") == nil && a.value("replyExample") as? String == "Hello secret")
        say("nothing in the open but the devices", cloud.get("syncDevice.x") != nil && !cloud.names().contains { n in (cloud.get(n) as? Data)?.range(of: Data("secret".utf8)) != nil })
        b.look(signedOut: false)
        say("the second waits, makes none", b.waiting && !b.ready && b.keys.isEmpty && b.value("replyExample") == nil)
        let spare = a.spare ?? ""
        say("the spare key is read, a slip is seen", read(spare.lowercased())?.data == a.main?.data && read(spare.replacingOccurrences(of: spare.prefix(1), with: spare.hasPrefix("7") ? "8" : "7")) == nil)
        b.add(a.keys); b.look(signedOut: false)
        say("with the key it reads", b.ready && b.value("replyExample") as? String == "Hello secret")

        // Both made one before they saw each other.
        let other = Store.memory(), late = CloudSeal(store: other, keep: { _ in true }, keys: [Key(Data(repeating: 7, count: 32), made: .now + 60)])
        late.look(signedOut: false); late.put("x", "late")
        other.set(markKey, cloud.get(markKey))
        late.look(signedOut: false)
        say("the older key stays, the later device waits", late.waiting && late.keys.count == 1)
        late.add(a.keys); late.look(signedOut: false); late.migrate()
        let only = CloudSeal(store: other, keep: { _ in true }, keys: a.keys); only.look(signedOut: false)
        say("then all is under the one key", only.value("x") as? String == "late")

        // The files.
        let root = FileManager.default.temporaryDirectory.appending(path: "seal-\(UUID().uuidString)")
        let one = NotesCloudDisk(root: root, seal: a.box), stranger = CloudSeal(store: .memory(), keep: { _ in true }, keys: [])
        stranger.look(signedOut: false)
        await one.prepare()
        let old = root.appending(path: "n-old.json"), picture = root.appending(path: "Files/p.jpg")
        try? Data("{\"old\":\"secret\"}".utf8).write(to: old); try? Data("picture secret".utf8).write(to: picture)
        _ = await one.write(["n-new.json": Data("new secret".utf8)])
        let first = await one.look(seen: [:])
        say("old files are read and new ones", first.read.count == 2 && first.read.contains { $0.versions == [Data("new secret".utf8)] })
        _ = await one.sealOpen()
        func open() -> Bool { [old, picture, root.appending(path: "n-new.json")].contains { (try? Data(contentsOf: $0))?.range(of: Data("secret".utf8)) != nil } }
        say("no file is left in the open", !open())
        let again = await NotesCloudDisk(root: root, seal: b.box).look(seen: [:])
        say("the other device reads all", Set(again.read.flatMap(\.versions)) == [Data("{\"old\":\"secret\"}".utf8), Data("new secret".utf8)])
        let foreign = NotesCloudDisk(root: root, seal: stranger.box), sees = await foreign.look(seen: [:])
        let wrote = await foreign.write(["n-new.json": Data("x".utf8)])
        say("a strange key reads nothing and overwrites nothing", sees.read.isEmpty && sees.names.count == 2 && wrote.isEmpty)
        try? FileManager.default.removeItem(at: root.appending(path: "n-new.json")); try? FileManager.default.copyItem(at: old, to: root.appending(path: "n-new.json"))
        let swapped = await NotesCloudDisk(root: root, seal: b.box).look(seen: [:])
        say("a file under another's name is refused", swapped.read.map(\.name) == ["n-old.json"])

        // Every device lost.
        let anew = device(); anew.look(signedOut: false); anew.startAnew()
        say("begun anew: a new key for all", anew.ready && anew.main?.turn == 1 && cloud.get("s.replyExample") == nil)
        let dropped = await NotesCloudDisk(root: root, seal: anew.box).look(seen: [:])
        say("what nobody can read is gone", dropped.names.isEmpty)
        a.look(signedOut: false)
        say("a device with the old key waits", a.waiting && !a.ready)
        UserDefaults.standard.removeObject(forKey: anewKey)
        try? FileManager.default.removeItem(at: root)
        fflush(stdout)
        exit(0)
    }
}
#endif
