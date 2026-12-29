#if os(iOS)
import ActivityKit
import Foundation

/// What the Dynamic Island and the Lock Screen show for a letter that has just come. The push relay
/// starts it (Apple's push-to-start) with exactly these names in its payload (`Server/gryonixmailpushd`,
/// `live.rs`), shows it for a few seconds and ends it. The app only reads the phone's start token for it
/// and tells the relay which mailboxes may use it.
struct MailIslandAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// "new" while it is shown.
        var phase: String
        /// The gist the phone's own model wrote, when the person asked for it (the relay never sends it).
        var summary: String? = nil
    }

    var eventID: String
    var sender: String
    var subject: String
    /// The start of the text: only when the mailbox's push shows the text. Empty otherwise.
    var preview: String
    /// The mailbox it came to (its address).
    var account: String
    /// How many letters came at once (the one shown is the newest). Nil for one.
    var count: Int?
    /// The mailbox's id, the folder and the number of the letter: what a tap opens.
    var acct: String
    var mailbox: String
    var uid: Int
    var rgb: Int
    var received: Date
}

/// The choice of mailboxes whose new mail comes to the island, made on each mailbox's page.
enum MailIsland {
    private static let key = "mailIslandAccounts"

    static var accounts: Set<String> { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
    static func isOn(_ id: String) -> Bool { accounts.contains(id) }

    static func set(_ id: String, on: Bool) {
        var now = accounts
        if on { now.insert(id) } else { now.remove(id) }
        UserDefaults.standard.set(Array(now).sorted(), forKey: key)
    }

    static var anyOn: Bool { !accounts.isEmpty }

    /// How long a letter stays on the island, as chosen in iOS Settings.
    static let secondsKey = "islandStaysMail"
    static var seconds: TimeInterval { IslandTime.read(secondsKey, usual: 20) }

    private static let aiKey = "mailIslandSummary"
    /// A one-line gist from Apple Intelligence under the sender and the subject.
    static var summaryOn: Bool {
        get { UserDefaults.standard.bool(forKey: aiKey) }
        set { UserDefaults.standard.set(newValue, forKey: aiKey) }
    }

    private static let onlyKey = "mailIslandOnly"
    /// The mailboxes whose new mail shows on the island and nowhere else: no ordinary notification.
    static var onlyIsland: Set<String> { Set(UserDefaults.standard.stringArray(forKey: onlyKey) ?? []) }

    static func setOnly(_ id: String, on: Bool) {
        var now = onlyIsland
        if on { now.insert(id) } else { now.remove(id) }
        UserDefaults.standard.set(Array(now).sorted(), forKey: onlyKey)
    }
}
#endif
