import Foundation
import CryptoKit
import Security
import UserNotifications

/// What the app and its notification extension both need, and nothing else
/// (the extension is small and short-lived, and must not link the mail engine).
///
/// The relay seals what a notification says with a key the phone made; Apple
/// carries only the ciphertext. The key lives in a Keychain group both
/// processes belong to, and nowhere else.
enum PushKeyStore {
    private static let service = "com.skaymer.gryonixmail.pushkey"

    /// `<TeamID>.com.skaymer.gryonixmail.shared`, put into each Info.plist by
    /// the build. Unsigned and simulator builds may not honour it; then the
    /// process's own default group is used, which is fine for one process.
    private static var group: String? {
        guard let g = Bundle.main.object(forInfoDictionaryKey: "GMKeychainGroup") as? String,
              !g.isEmpty, !g.hasPrefix("$(") else { return nil }
        return g
    }

    /// Where to look: the shared group, then the process's own. On the Mac only the group: "its own"
    /// is the login keychain there, common to every build, and macOS asks the person for the password
    /// for an entry that a build with another signature made.
    static var places: [Bool] {
        #if os(macOS)
        group == nil ? [] : [true]
        #else
        [true, false]
        #endif
    }

    private static func query(_ account: String, grouped: Bool) -> [CFString: Any] {
        var q: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
        ]
        if grouped, let g = group {
            q[kSecAttrAccessGroup] = g
            #if os(macOS)
            // On the Mac a shared access group exists only in the data-protection keychain.
            q[kSecUseDataProtectionKeychain] = true
            #endif
        }
        return q
    }

    static func load(account: String) -> Data? {
        for grouped in places {
            var q = query(account, grouped: grouped)
            q[kSecReturnData] = true
            q[kSecMatchLimit] = kSecMatchLimitOne
            var item: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data {
                return data
            }
        }
        return nil
    }

    /// The account's key, made on first use: 32 random bytes.
    static func key(for account: String) -> Data? {
        if let existing = load(account: account), existing.count == 32 { return existing }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else { return nil }
        let data = Data(bytes)
        remove(account: account)
        for grouped in places {
            var q = query(account, grouped: grouped)
            q[kSecValueData] = data
            q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
            if SecItemAdd(q as CFDictionary, nil) == errSecSuccess { return data }
        }
        return nil
    }

    /// Keeps `data` under `account`, in place of what was there (the notification extension reads it too).
    static func save(_ data: Data, account: String) {
        remove(account: account)
        for grouped in places {
            var q = query(account, grouped: grouped)
            q[kSecValueData] = data
            q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
            if SecItemAdd(q as CFDictionary, nil) == errSecSuccess { return }
        }
    }

    static func remove(account: String) {
        for grouped in places { SecItemDelete(query(account, grouped: grouped) as CFDictionary) }
    }
}

/// One notification's readable content, as the relay composed it.
struct PushNotice: Decodable {
    /// "fact", "summary", "sender" or "full".
    var k: String
    /// The mailbox's address, to say which one.
    var acct: String
    var n: Int
    var from: String?
    var subj: String?
    var body: String?
    var mailbox: String?
    var uid: Int?
    /// The letter's Message-ID header (newer relays only).
    var mid: String?
    /// From one of the person's VIPs; a newsletter that is to come silently (newer relays only).
    var vip: Bool?
    var quiet: Bool?

    /// `base64(nonce ‖ ciphertext ‖ tag)`, the account id as associated data.
    static func open(sealed: String, account: String, key: Data) -> PushNotice? {
        guard let raw = Data(base64Encoded: sealed),
              let box = try? ChaChaPoly.SealedBox(combined: raw),
              let plain = try? ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: Data(account.utf8))
        else { return nil }
        return try? JSONDecoder().decode(PushNotice.self, from: plain)
    }
}


/// The sound a mailbox's new mail makes. The choice is kept in the shared Keychain group, so the
/// notification extension (which makes the notification) and the app (which makes the local ones) read
/// the same thing; a mailbox without its own choice uses the one for all.
enum MailSound: String, CaseIterable, Identifiable {
    case system = "default"
    case none
    case bell = "gm-bell", chime = "gm-chime", drop = "gm-drop", harp = "gm-harp"
    case marimba = "gm-marimba", double = "gm-double", rise = "gm-rise", tick = "gm-tick"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: String(localized: "Стандартный")
        case .none: String(localized: "Без звука")
        case .bell: String(localized: "Колокольчик")
        case .chime: String(localized: "Перезвон")
        case .drop: String(localized: "Капля")
        case .harp: String(localized: "Арфа")
        case .marimba: String(localized: "Маримба")
        case .double: String(localized: "Двойной")
        case .rise: String(localized: "Восхождение")
        case .tick: String(localized: "Щелчок")
        }
    }

    var notificationSound: UNNotificationSound? {
        switch self {
        case .system: .default
        case .none: nil
        default: UNNotificationSound(named: UNNotificationSoundName(rawValue + ".caf"))
        }
    }
}

enum MailSounds {
    private static let defaultAccount = "sound|*"

    private static func read(_ key: String) -> MailSound? {
        PushKeyStore.load(account: key).flatMap { String(data: $0, encoding: .utf8) }.flatMap(MailSound.init(rawValue:))
    }

    /// The choice for all mailboxes.
    static var general: MailSound {
        get { read(defaultAccount) ?? .system }
        set { PushKeyStore.save(Data(newValue.rawValue.utf8), account: defaultAccount) }
    }

    /// The mailbox's own choice, or nil when it follows the general one.
    static func own(_ account: String) -> MailSound? { read("sound|" + account) }

    static func setOwn(_ sound: MailSound?, for account: String) {
        if let sound { PushKeyStore.save(Data(sound.rawValue.utf8), account: "sound|" + account) }
        else { PushKeyStore.remove(account: "sound|" + account) }
    }

    static func sound(for account: String) -> MailSound { own(account) ?? general }
}

/// The islands that were on this phone, kept where the app, the island and the notification extension can
/// read it. The relay sends the ordinary notification when it hears nothing of the island, and away from
/// home it never does: the phone, which knows better, then makes that notification a silent one.
enum IslandSeen {
    private struct Letter: Codable, Equatable {
        var acct: String, mailbox: String, uid: Int, count: Int, at: Date
    }
    private static let letters = "islandSeen|*"

    private static func read() -> [Letter] {
        PushKeyStore.load(account: letters).flatMap { try? JSONDecoder().decode([Letter].self, from: $0) } ?? []
    }

    /// `count`: how many letters came at once; the island shows the newest of them.
    static func mark(acct: String, mailbox: String, uid: Int, count: Int) {
        let have = read()
        guard !have.contains(where: { $0.acct == acct && $0.mailbox == mailbox && $0.uid == uid }),
              let data = try? JSONEncoder().encode(Array((have + [Letter(acct: acct, mailbox: mailbox, uid: uid, count: count, at: .now)]).suffix(40))) else { return }
        PushKeyStore.save(data, account: letters)
    }

    /// Whether an island stood for this letter: its own, or that of a newer one it came together with.
    /// Without a letter (a notice that only counts several): whether one stood for several just now.
    static func has(acct: String, mailbox: String?, uid: Int?) -> Bool {
        read().contains { l in
            guard l.acct == acct else { return false }
            let together = l.count > 1 && l.at > .now.addingTimeInterval(-120)
            guard let mailbox, let uid else { return together }
            return l.mailbox == mailbox && (l.uid == uid || together && uid < l.uid)
        }
    }
}

/// The number on the app's icon, kept where the notification extension can read it too: a push raises it
/// at once, before the app itself gets to run. The app writes the true number whenever it counts.
struct IconBadge: Codable {
    /// Unread letters in all inboxes.
    var count: Int
    /// Message-IDs of the newest letters that are in `count` already, so that none is counted twice.
    var counted: [String] = []
    /// When the app itself last looked at each mailbox for new mail.
    var looked: [String: Date] = [:]
    /// Reminders and events whose island went by untouched, by the island's name, and since when they
    /// count: one more each on the icon until the app is opened. (Optional: a number kept by an older version has none.)
    var missed: [String: Date]? = nil

    /// What the icon shows at that moment.
    func total(at: Date = .now) -> Int { count + (missed ?? [:]).values.filter { $0 <= at }.count }

    private static let key = "badge|*"

    static func load() -> IconBadge? {
        PushKeyStore.load(account: key).flatMap { try? JSONDecoder().decode(IconBadge.self, from: $0) }
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { PushKeyStore.save(data, account: Self.key) }
    }

    /// The person does not want a number on the icon.
    static func off() { PushKeyStore.remove(account: key) }

    mutating func add(ids: [String]) {
        counted = Array((counted + ids.filter { !$0.isEmpty && !counted.contains($0) }).suffix(200))
    }

    /// A push says `n` letters came to `account`, the newest with this Message-ID. The new number, or nil
    /// when the app keeps none.
    static func arrived(_ n: Int, account: String, mid: String?) -> Int? {
        guard var badge = load() else { return nil }
        let mid = (mid ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
        let known = mid.isEmpty
            ? (badge.looked[account] ?? .distantPast) > .now.addingTimeInterval(-60)
            : badge.counted.contains(mid)
        if !known {
            badge.count += max(n, 1)
            badge.add(ids: [mid])
            badge.save()
        }
        return badge.total()
    }
}

/// The quiet notification the app sets after a letter's island. The relay's ordinary one for the same
/// letter (sent when it could not tell whether the island came) takes its place.
enum PushLate {
    static func id(account: String, uid: Int) -> String { "gm-late-mail-\(account)-\(uid)" }
}
