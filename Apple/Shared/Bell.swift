import CryptoKit
import Foundation

/// New mail told of without a server that knows a password.
///
/// Microsoft and JMAP servers can say by themselves that something came. They ring a "bell" on the Internet
/// (gryonixPush, `Worker/relay/src/bell.js`), which wakes this phone through Apple and knows nothing but its push
/// address. What came, the notification extension then asks the mailbox itself, with what is kept here.

/// What the extension needs to look into one mailbox. Kept in the Keychain group it shares with the app.
struct BellBox: Codable, Equatable {
    enum Kind: String, Codable { case graph, jmap }

    var kind: Kind
    /// The mailbox's address, for a notice that says only where something came.
    var email: String
    /// What the notice may say (`DeliveryDetail`).
    var detail: String

    // The bell, and the subscription that rings it.
    var bell = "", manage = ""
    var subscription = ""
    var until = Date.distantPast

    // Microsoft: the refresh token of the sign-in, and the access token it gave last.
    var clientID = "", refresh = "", access = ""
    var accessUntil = Date.distantPast

    // JMAP: where to ask, as whom, and the Inbox there.
    var api = "", authorization = "", account = "", inbox = ""

    /// JMAP says "something came" and not what: the letters told of already.
    var told: [String] = []
    var vip: [String] = []
    var quietNewsletters = false

    private static func place(_ account: String) -> String { "bellbox|" + account }
    static func load(_ account: String) -> BellBox? {
        PushKeyStore.load(account: place(account)).flatMap { try? JSONDecoder().decode(BellBox.self, from: $0) }
    }
    func save(_ account: String) {
        if let data = try? JSONEncoder().encode(self) { PushKeyStore.save(data, account: Self.place(account)) }
    }
    static func remove(_ account: String) { PushKeyStore.remove(account: place(account)) }
}

struct BellError: Error { let status: Int; let text: String }

/// Asks the mailbox what came. Small on purpose: the extension has half a minute and little memory.
enum BellLook {
    struct Letter: Equatable {
        var id: String, from: String, address: String, subject: String, text: String, mid: String
    }

    static func request(_ url: String, method: String = "GET", authorization: String, json: Any? = nil) async throws -> [String: Any] {
        guard let url = URL(string: url) else { throw BellError(status: 0, text: "bad address") }
        var r = URLRequest(url: url, timeoutInterval: 12)
        r.httpMethod = method
        if !authorization.isEmpty { r.setValue(authorization, forHTTPHeaderField: "Authorization") }
        r.setValue("gryonixMail", forHTTPHeaderField: "User-Agent")
        if let json {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        return try await answer(r)
    }

    private static func answer(_ r: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: r)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let doc = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status) else {
            let error = doc["error"]
            throw BellError(status: status, text: (error as? [String: Any])?["message"] as? String ?? error as? String ?? "HTTP \(status)")
        }
        return doc
    }

    // MARK: Microsoft

    static let graph = "https://graph.microsoft.com/v1.0"

    /// A token for reading, renewed when it runs out. The app keeps the sign-in; this copy only uses it.
    static func token(_ box: inout BellBox) async throws -> String {
        if box.accessUntil.timeIntervalSinceNow > 90, !box.access.isEmpty { return "Bearer " + box.access }
        var r = URLRequest(url: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!, timeoutInterval: 12)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        r.httpBody = ["grant_type": "refresh_token", "refresh_token": box.refresh, "client_id": box.clientID]
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&").data(using: .utf8)
        let doc = try await answer(r)
        guard let access = doc["access_token"] as? String else { throw BellError(status: 0, text: "no token") }
        box.access = access
        if let rotated = doc["refresh_token"] as? String { box.refresh = rotated }
        box.accessUntil = Date(timeIntervalSinceNow: doc["expires_in"] as? Double ?? 3600)
        return "Bearer " + access
    }

    static func letter(graph m: [String: Any]) -> Letter? {
        guard let id = m["id"] as? String else { return nil }
        let who = (m["from"] as? [String: Any])?["emailAddress"] as? [String: Any]
        let address = who?["address"] as? String ?? "", name = who?["name"] as? String ?? ""
        return Letter(id: id, from: name.isEmpty ? address : name, address: address, subject: m["subject"] as? String ?? "",
                      text: m["bodyPreview"] as? String ?? "", mid: m["internetMessageId"] as? String ?? "")
    }

    private static func microsoft(_ box: inout BellBox, ref: String?) async throws -> [Letter] {
        let token = try await token(&box)
        let fields = "$select=id,subject,from,bodyPreview,internetMessageId,isRead"
        if let ref, let id = ref.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            return [letter(graph: try await request("\(graph)/me/messages/\(id)?\(fields)", authorization: token))].compactMap { $0 }
        }
        let doc = try await request("\(graph)/me/mailFolders/inbox/messages?\(fields)&$top=10&$orderby=receivedDateTime%20desc", authorization: token)
        let list = (doc["value"] as? [[String: Any]] ?? []).filter { $0["isRead"] as? Bool != true }
        return fresh(list.compactMap(letter(graph:)), &box)
    }

    /// Microsoft forgets a subscription within a week. The app renews it whenever it runs; on a phone where it is not
    /// opened for days, a letter that comes does.
    static func renew(_ box: inout BellBox) async {
        guard box.kind == .graph, !box.subscription.isEmpty, box.until.timeIntervalSinceNow < 3 * 86_400, let token = try? await token(&box) else { return }
        let until = Date(timeIntervalSinceNow: 6.9 * 86_400)
        if (try? await request("\(graph)/subscriptions/\(box.subscription)", method: "PATCH", authorization: token,
                               json: ["expirationDateTime": until.formatted(.iso8601)])) != nil { box.until = until }
    }

    // MARK: JMAP

    static func call(_ box: BellBox, _ calls: [[Any]]) async throws -> [[Any]] {
        let doc = try await request(box.api, method: "POST", authorization: box.authorization,
                                    json: ["using": ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"], "methodCalls": calls])
        let answers = doc["methodResponses"] as? [[Any]] ?? []
        if let wrong = answers.first(where: { $0.first as? String == "error" }) {
            throw BellError(status: 0, text: (wrong.dropFirst().first as? [String: Any])?["type"] as? String ?? "error")
        }
        return answers
    }

    static func letter(jmap m: [String: Any]) -> Letter? {
        guard let id = m["id"] as? String else { return nil }
        let who = (m["from"] as? [[String: Any]])?.first
        let address = who?["email"] as? String ?? "", name = who?["name"] as? String ?? ""
        return Letter(id: id, from: name.isEmpty ? address : name, address: address, subject: m["subject"] as? String ?? "",
                      text: m["preview"] as? String ?? "", mid: (m["messageId"] as? [String])?.first ?? "")
    }

    /// The newest unread letters of the Inbox.
    static func newest(_ box: BellBox) async throws -> [Letter] {
        let answers = try await call(box, [
            ["Email/query", ["accountId": box.account, "filter": ["inMailbox": box.inbox, "notKeyword": "$seen"],
                             "sort": [["property": "receivedAt", "isAscending": false]], "limit": 10] as [String: Any], "q"],
            ["Email/get", ["accountId": box.account, "#ids": ["resultOf": "q", "name": "Email/query", "path": "/ids"],
                           "properties": ["id", "from", "subject", "preview", "messageId"]] as [String: Any], "g"],
        ])
        let list = (answers.last?.dropFirst().first as? [String: Any])?["list"] as? [[String: Any]] ?? []
        return list.compactMap(letter(jmap:))
    }

    /// Those not told of yet; from now on they are.
    static func fresh(_ letters: [Letter], _ box: inout BellBox) -> [Letter] {
        let new = letters.filter { !box.told.contains($0.id) }
        box.told = Array((box.told + new.map(\.id)).suffix(60))
        return new
    }

    // MARK: The notice

    /// What the notice should say. nil: nothing new was found (the letter was read or told of already).
    static func notice(_ box: inout BellBox, ref: String?) async throws -> PushNotice? {
        if box.detail == "fact" { return PushNotice(k: "fact", acct: box.email, n: 1) }
        let letters: [Letter]
        switch box.kind {
        case .graph: letters = try await microsoft(&box, ref: ref)
        case .jmap: letters = fresh(try await newest(box), &box)
        }
        return compose(letters, box)
    }

    static func compose(_ letters: [Letter], _ box: BellBox) -> PushNotice? {
        guard let first = letters.first else { return nil }
        let vip = letters.contains { box.vip.contains($0.address.lowercased()) }
        let quiet = !vip && box.quietNewsletters && letters.allSatisfy { NewsletterLook.looks(address: $0.address, subject: $0.subject) }
        if letters.count > 1 { return PushNotice(k: "summary", acct: box.email, n: letters.count, vip: vip, quiet: quiet) }
        let full = box.detail == "full"
        return PushNotice(k: full ? "full" : "sender", acct: box.email, n: 1, from: first.from, subj: first.subject,
                          body: full ? String(first.text.prefix(1000)) : "", mailbox: "INBOX", uid: 0, mid: first.mid, vip: vip, quiet: quiet)
    }
}

/// The same careful guess as the push server's (`notice.rs`): a letter wrongly silent is worse than a newsletter that rings.
enum NewsletterLook {
    private static let senders = ["news", "newsletter", "newsletters", "marketing", "offers", "offer", "deals", "promo", "promotions", "digest", "store", "shop", "mailing"]
    private static let business = [
        "order", "receipt", "invoice", "payment", "shipped", "shipping", "delivery", "delivered", "booking", "ticket", "refund", "code", "password",
        "security", "confirm", "bestell", "rechnung", "zahlung", "versand", "sendung", "paket", "buchung", "passwort", "bestätig", "заказ", "чек", "оплат",
        "доставк", "билет", "код", "парол",
    ]

    static func looks(address: String, subject: String) -> Bool {
        let subject = subject.lowercased()
        guard !business.contains(where: subject.contains) else { return false }
        let local = address.lowercased().split(separator: "@").first.map(String.init) ?? ""
        return senders.contains { w in local == w || ["-", ".", "_", "+"].contains { local.hasPrefix(w + $0) } }
    }
}

// MARK: - The person's own Mac

/// What a Mac says about one letter through the person's own iCloud (`MacBell`). Apple carries it in the push itself, in
/// fields it may cut after 100 characters, three at most: so it is packed small, and encrypted.
struct MacWord: Equatable {
    /// The first bytes of a keyed hash of the mailbox's address: both devices have the mailbox, under other ids.
    var mailbox: Data
    /// The same of the letter's Message-ID.
    var letter: Data
    var vip = false
    var quiet = false
    var from: String
    var subject: String

    static let fields = ["a", "b", "c"], fieldLength = 100, mark = 8
    private static let most = fieldLength * fields.count / 4 * 3 - 28, longestName = 60

    static func mark(_ text: String, _ key: SymmetricKey) -> Data {
        let clean = text.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")).lowercased()
        return Data(HMAC<SHA256>.authenticationCode(for: Data(clean.utf8), using: key).prefix(mark))
    }

    /// Cut to so many bytes, never inside a character.
    private static func clip(_ text: String, _ bytes: Int) -> Data {
        var out = Data()
        for c in text {
            let next = Data(String(c).utf8)
            if out.count + next.count > bytes { break }
            out += next
        }
        return out
    }

    func pack(_ key: SymmetricKey) -> [String: String]? {
        let name = Self.clip(from, Self.longestName)
        var plain = mailbox + letter + Data([(vip ? 1 : 0) | (quiet ? 2 : 0), UInt8(name.count)]) + name
        plain += Self.clip(subject, Self.most - plain.count)
        guard let box = try? ChaChaPoly.seal(plain, using: key) else { return nil }
        var rest = Substring(box.combined.base64EncodedString())
        return Self.fields.reduce(into: [:]) { out, f in
            out[f] = String(rest.prefix(Self.fieldLength))
            rest = rest.dropFirst(Self.fieldLength)
        }
    }

    init(mailbox: Data, letter: Data, vip: Bool = false, quiet: Bool = false, from: String, subject: String) {
        (self.mailbox, self.letter, self.vip, self.quiet, self.from, self.subject) = (mailbox, letter, vip, quiet, from, subject)
    }

    init?(_ parts: [String: String], _ key: SymmetricKey) {
        let text = Self.fields.compactMap { parts[$0] }.joined()
        guard let raw = Data(base64Encoded: text), let box = try? ChaChaPoly.SealedBox(combined: raw),
              let opened = try? ChaChaPoly.open(box, using: key) else { return nil }
        let plain = Data(opened), head = Self.mark * 2 + 2
        guard plain.count >= head, plain.count >= head + Int(plain[head - 1]) else { return nil }
        let end = head + Int(plain[head - 1])
        self.init(mailbox: Data(plain[..<Self.mark]), letter: Data(plain[Self.mark..<Self.mark * 2]),
                  vip: plain[head - 2] & 1 != 0, quiet: plain[head - 2] & 2 != 0,
                  from: String(decoding: plain[head..<end], as: UTF8.self), subject: String(decoding: plain[end...], as: UTF8.self))
    }
}

/// What the extension needs to read a Mac's words: the key, and which mailbox each mark is.
struct MacBook: Codable, Equatable {
    struct Box: Codable, Equatable { var id: String, email: String, detail: String }
    var key: Data
    var boxes: [String: Box]

    private static let place = "macbell|*"
    static func load() -> MacBook? { PushKeyStore.load(account: place).flatMap { try? JSONDecoder().decode(MacBook.self, from: $0) } }
    func save() { if let data = try? JSONEncoder().encode(self) { PushKeyStore.save(data, account: Self.place) } }
    static func remove() { PushKeyStore.remove(account: place) }

    func box(_ w: MacWord) -> Box? { boxes[w.mailbox.base64EncodedString()] }
    func notice(_ w: MacWord, _ box: Box) -> PushNotice {
        box.detail == "fact" ? PushNotice(k: "fact", acct: box.email, n: 1)
            : PushNotice(k: "sender", acct: box.email, n: 1, from: w.from, subj: w.subject, body: "", mailbox: "INBOX", uid: 0, vip: w.vip, quiet: w.quiet)
    }
}

/// Letters this device was told of already. A mailbox announced by the Mac is also looked into by the phone itself, in
/// case the Mac sleeps: whoever comes second is silent.
enum NoticeSeen {
    private static let place = "noticeseen|*"

    static func mark(_ mid: String, _ account: String) -> String {
        let clean = mid.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")).lowercased()
        return Data(SHA256.hash(data: Data("\(account)|\(clean)".utf8)).prefix(9)).base64EncodedString()
    }

    static func mark(_ word: MacWord) -> String { "mac:" + word.letter.base64EncodedString() }

    /// Every name the letter can have been told of under.
    static func marks(_ mid: String, _ account: String, _ book: MacBook?) -> [String] {
        [mark(mid, account)] + (book.map { ["mac:" + MacWord.mark(mid, SymmetricKey(data: $0.key)).base64EncodedString()] } ?? [])
    }

    /// Whether it is the first time; from now on it is not.
    static func first(_ marks: [String]) -> Bool {
        var all = PushKeyStore.load(account: place).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        guard !marks.contains(where: all.contains) else { return false }
        all = Array((all + marks).suffix(100))
        if let data = try? JSONEncoder().encode(all) { PushKeyStore.save(data, account: place) }
        return true
    }
}
