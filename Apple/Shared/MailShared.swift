import Foundation

/// The newest letters of the inboxes, for the mail widget, which cannot read the app's own store. Kept in
/// the Keychain group the app and its extensions share, encrypted by the system, as the calendar's events.
struct SharedInbox: Codable, Equatable {
    struct Letter: Codable, Equatable {
        var acct: String, mailbox: String, uid: Int
        var sender: String, subject: String, preview: String
        var date: Date
        var seen: Bool, vip: Bool

        /// Opens the letter in the app; the words settle which one, should the number be another by then.
        var url: URL? {
            var c = URLComponents()
            c.scheme = "gryonixmail"
            c.host = "message"
            c.queryItems = [.init(name: "acct", value: acct), .init(name: "mailbox", value: mailbox), .init(name: "uid", value: "\(uid)"),
                            .init(name: "subj", value: subject), .init(name: "from", value: sender)]
            return c.url
        }
    }

    var unread = 0
    var letters: [Letter] = []
    /// Those that wait for the person's answer.
    var waiting: [Letter]?

    static let widgetKind = "gryonixMailInbox1", dayKind = "gryonixMailDay1"
    /// "My Day" in the app.
    static let day = URL(string: "gryonixmail://day")!
    /// All the inboxes in the app.
    static let link = URL(string: "gryonixmail://inbox")!
    private static let place = "mailwidget|*"

    static func load() -> SharedInbox {
        PushKeyStore.load(account: place).flatMap { try? JSONDecoder().decode(SharedInbox.self, from: $0) } ?? SharedInbox()
    }

    /// False when nothing changed: the widget need not be drawn again.
    func save() -> Bool {
        guard self != Self.load(), let data = try? JSONEncoder().encode(self) else { return false }
        PushKeyStore.save(data, account: Self.place)
        return true
    }
}
