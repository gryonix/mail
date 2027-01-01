import Foundation
import Network

/// A small JMAP server inside the test itself: made-up mailboxes and letters, nothing leaves the
/// computer. It knows just what the core asks for (`Core/gryonixmailcore/src/jmap.rs`), so a test goes the
/// whole way, from a tap on the screen to what the server was told.
final class FakeMailServer: @unchecked Sendable {
    struct Letter {
        var id: String, subject: String, from: (name: String, address: String), to: [String]
        var date: Date, text: String, boxes: Set<String>, keywords: Set<String> = ["$seen"]
        var inReplyTo: String?
        var raw: Data?
        /// The letter as a page, in place of the plain words.
        var html: String?
        /// Older than what the app fetches: only a search finds it.
        var isOld = false
        var files: [(name: String, type: String, data: Data)] = []
    }
    struct Submission { var id: String, letter: String, to: [String], hold: Int?, canceled = false }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake mail server")
    private let lock = NSRecursiveLock()
    /// By user.
    private var letters: [String: [Letter]] = [:]
    private var blobs: [String: Data] = [:]
    private var submissions: [Submission] = []
    private var asked: [String] = []
    /// The words the server was asked to look for.
    var searches: [String] { lock.withLock { asked } }
    /// The address book, the same for every user: by path, with the version.
    private var cards: [String: (Int, String)] = [:]
    func addCard(_ name: String, _ vcard: String) { lock.withLock { next += 1; cards["/card/me/book/\(name).vcf"] = (next, vcard) } }
    /// Changes with every writing of a card.
    var cardVersions: Set<Int> { lock.withLock { Set(cards.values.map(\.0)) } }
    var contacts: [String] { lock.withLock { cards.values.map(\.1) } }
    /// Seconds before a change to a letter is answered.
    var slowness = 0.0
    private var state = 1
    private var next = 100

    static let boxes = ["inbox": "INBOX", "sent": "Sent", "drafts": "Drafts", "trash": "Trash", "junk": "Junk", "archive": "Archive"]

    var url: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)" }

    init() throws {
        let options = NWParameters.tcp
        options.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: options)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            c.start(queue: self.queue)
            self.read(c, Data())
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
    }

    func stop() { listener.cancel() }

    // MARK: What the tests put in and look at

    @discardableResult
    func add(to user: String, box: String = "inbox", subject: String, from: (name: String, address: String), text: String,
             minutesAgo: Double, unread: Bool = false, inReplyTo: String? = nil, isOld: Bool = false,
             files: [(name: String, type: String, data: Data)] = [], html: String? = nil, raw: Data? = nil) -> String {
        lock.withLock {
            next += 1
            let id = "e\(next)"
            letters[user, default: []].append(Letter(id: id, subject: subject, from: from, to: [user], date: .now.addingTimeInterval(-minutesAgo * 60),
                                                     text: text, boxes: [box], keywords: unread ? [] : ["$seen"], inReplyTo: inReplyTo, html: html, isOld: isOld, files: files))
            letters[user]![letters[user]!.count - 1].raw = raw
            state += 1
            return id
        }
    }

    func letters(of user: String, in box: String) -> [Letter] { lock.withLock { (letters[user] ?? []).filter { $0.boxes.contains(box) } } }
    var sent: [Submission] { lock.withLock { submissions.filter { !$0.canceled } } }
    /// The letter as it was handed over, decoded enough to look for words in it.
    func text(of s: Submission) -> String {
        lock.withLock { letters.values.joined().first { $0.id == s.letter }?.raw.map { Self.readable($0) } ?? "" }
    }

    /// The letter as it was handed over, byte for byte.
    func raw(of s: Submission) -> Data { lock.withLock { letters.values.joined().first { $0.id == s.letter }?.raw ?? Data() } }

    /// Base64 and quoted-printable parts opened, the rest as it is.
    private static func readable(_ raw: Data) -> String {
        let text = String(decoding: raw, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        var out = text
        for part in text.components(separatedBy: "\n\n") {
            let joined = part.replacingOccurrences(of: "\n", with: "")
            if let d = Data(base64Encoded: joined), d.count > 3 { out += "\n" + String(decoding: d, as: UTF8.self) }
        }
        let soft = text.replacingOccurrences(of: "=\n", with: "")
        if let quoted = soft.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "=", with: "%").removingPercentEncoding { out += "\n" + quoted }
        return out
    }

    // MARK: HTTP

    private func read(_ c: NWConnection, _ have: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            var all = have
            if let data { all.append(data) }
            if let head = all.range(of: Data("\r\n\r\n".utf8)) {
                let lines = String(decoding: all[..<head.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                func header(_ name: String) -> String? {
                    lines.first { $0.lowercased().hasPrefix(name + ":") }.map { $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces) }
                }
                let length = Int(header("content-length") ?? "") ?? 0
                if all.count - head.upperBound >= length {
                    let body = Data(all[head.upperBound..<(head.upperBound + length)])
                    let line = lines[0].components(separatedBy: " ")
                    let user = header("authorization").flatMap { Data(base64Encoded: String($0.dropFirst(6))) }
                        .map { String(decoding: $0, as: UTF8.self).components(separatedBy: ":")[0] } ?? ""
                    let (status, answer) = self.lock.withLock { self.answer(line[0], line.count > 1 ? line[1] : "/", user, body) }
                    var out = Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(answer.count)\r\nConnection: keep-alive\r\n\r\n".utf8)
                    out.append(answer)
                    c.send(content: out, completion: .contentProcessed { _ in })
                    return self.read(c, Data(all[(head.upperBound + length)...]))
                }
            }
            if done || error != nil { c.cancel() } else { self.read(c, all) }
        }
    }

    private func json(_ value: Any) -> Data { (try? JSONSerialization.data(withJSONObject: value)) ?? Data() }

    private var collections: [String: (name: String, todos: Bool)] = ["/cal/me/work/": ("Work", false)]
    private var entries: [String: (Int, String)] = [:]
    /// The calendars and lists by name, with the files in each.
    var calendars: [String: [String]] {
        lock.withLock { Dictionary(uniqueKeysWithValues: collections.map { c in (c.value.name, entries.filter { $0.key.hasPrefix(c.key) }.map(\.value.1)) }) }
    }

    /// Calendars and lists (CalDAV), as much of it as `caldav.rs` asks for.
    private func caldav(_ method: String, _ path: String, _ body: String) -> (String, Data) {
        func many(_ all: [(String, String)]) -> (String, Data) {
            ("207 Multi-Status", Data(("<d:multistatus xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\" xmlns:cs=\"http://calendarserver.org/ns/\">" + all.map {
                "<d:response><d:href>\($0.0)</d:href><d:propstat><d:prop>\($0.1)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
            }.joined() + "</d:multistatus>").utf8))
        }
        switch (method, path) {
        case ("PROPFIND", "/.well-known/caldav"): return many([("/cal/me/", "<d:current-user-principal><d:href>/cal/me/</d:href></d:current-user-principal><c:calendar-home-set><d:href>/cal/me/</d:href></c:calendar-home-set>")])
        case ("PROPFIND", "/cal/me/"):
            return many([("/cal/me/", "<d:resourcetype><d:collection/></d:resourcetype><c:calendar-home-set><d:href>/cal/me/</d:href></c:calendar-home-set>")] + collections.map { p, c in
                (p, "<d:resourcetype><d:collection/><c:calendar/></d:resourcetype><d:displayname>\(c.name)</d:displayname><c:supported-calendar-component-set><c:comp name=\"\(c.todos ? "VTODO" : "VEVENT")\"/></c:supported-calendar-component-set><d:current-user-privilege-set><d:privilege><d:all/></d:privilege></d:current-user-privilege-set><cs:getctag>c\(next)</cs:getctag>")
            })
        case ("REPORT", _): return many(entries.filter { $0.key.hasPrefix(path) }.map { ($0.key, "<d:getetag>\"\($0.value.0)\"</d:getetag><c:calendar-data>\($0.value.1.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;"))</c:calendar-data>") })
        case ("PROPFIND", _): return entries[path].map { many([(path, "<d:getetag>\"\($0.0)\"</d:getetag>")]) } ?? ("404 Not Found", Data())
        case ("GET", _): return entries[path].map { ("200 OK", Data($0.1.utf8)) } ?? ("404 Not Found", Data())
        case ("MKCALENDAR", _):
            next += 1
            let name = body.components(separatedBy: "<d:displayname>").last?.components(separatedBy: "<").first ?? ""
            collections[path.hasSuffix("/") ? path : path + "/"] = (name, body.contains("VTODO"))
            return ("201 Created", Data())
        case ("PUT", _): next += 1; entries[path] = (next, body); return ("201 Created", Data())
        case ("DELETE", _): next += 1; entries[path] = nil; return ("204 No Content", Data())
        case ("OPTIONS", _): return ("200 OK", Data())
        default: return ("404 Not Found", Data())
        }
    }

    /// Contacts (CardDAV), as much of it as `carddav.rs` asks for.
    private func carddav(_ method: String, _ path: String, _ body: String) -> (String, Data) {
        func many(_ all: [(String, String)]) -> (String, Data) {
            ("207 Multi-Status", Data(("<d:multistatus xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:carddav\">" + all.map {
                "<d:response><d:href>\($0.0)</d:href><d:propstat><d:prop>\($0.1)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
            }.joined() + "</d:multistatus>").utf8))
        }
        let book = "/card/me/book/"
        switch (method, path) {
        case ("PROPFIND", "/.well-known/carddav"): return many([("/card/me/", "<c:addressbook-home-set><d:href>/card/me/</d:href></c:addressbook-home-set>")])
        case ("PROPFIND", "/card/me/"): return many([(book, "<d:resourcetype><d:collection/><c:addressbook/></d:resourcetype><d:displayname>Contacts</d:displayname>")])
        case ("PROPFIND", book): return many(cards.map { ($0.key, "<d:getetag>\"\($0.value.0)\"</d:getetag>") })
        case ("REPORT", book): return many(cards.filter { body.contains($0.key) }.map { ($0.key, "<d:getetag>\"\($0.value.0)\"</d:getetag><c:address-data>\($0.value.1)</c:address-data>") })
        case ("PROPFIND", _): return cards[path].map { many([(path, "<d:getetag>\"\($0.0)\"</d:getetag>")]) } ?? ("404 Not Found", Data())
        case ("PUT", _): next += 1; cards[path] = (next, body); return ("201 Created", Data())
        case ("DELETE", _): cards[path] = nil; return ("204 No Content", Data())
        default: return ("404 Not Found", Data())
        }
    }

    /// What the Exchange of this server was changed to change.
    private var changed: [String] = []
    var exchangeChanges: [String] { lock.withLock { changed } }

    /// Exchange with one contact, as much of it as `ews/people.rs` asks for.
    private func exchange(_ body: String) -> (String, Data) {
        func ok(_ name: String, _ inner: String) -> (String, Data) {
            ("200 OK", Data(("<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" xmlns:t=\"t\" xmlns:m=\"m\"><s:Body><m:\(name)Response><m:ResponseMessages>"
                + "<m:\(name)ResponseMessage ResponseClass=\"Success\"><m:ResponseCode>NoError</m:ResponseCode>\(inner)</m:\(name)ResponseMessage>"
                + "</m:ResponseMessages></m:\(name)Response></s:Body></s:Envelope>").utf8))
        }
        let id = "<t:ItemId Id=\"NORA\" ChangeKey=\"k\(changed.count)\"/>"
        if body.contains("<m:GetFolder>") { return ok("GetFolder", "<m:Folders><t:Folder><t:FolderId Id=\"INBOX\"/></t:Folder></m:Folders>") }
        if body.contains("<m:FindFolder") { return ok("FindFolder", "<m:RootFolder><t:Folders/></m:RootFolder>") }
        if body.contains("<m:FindItem") { return ok("FindItem", "<m:RootFolder IncludesLastItemInRange=\"true\"><t:Items><t:Contact>\(id)</t:Contact></t:Items></m:RootFolder>") }
        if body.contains("<m:UpdateItem") { changed.append(body); return ok("UpdateItem", "<m:Items><t:Contact>\(id)</t:Contact></m:Items>") }
        if body.contains("<m:GetItem") {
            return ok("GetItem", "<m:Items><t:Contact>\(id)<t:GivenName>Nora</t:GivenName><t:CompanyName>Harbour Clinic</t:CompanyName>"
                + "<t:PhoneNumbers><t:Entry Key=\"MobilePhone\">+43 660 7654321</t:Entry></t:PhoneNumbers><t:Surname>\(changed.isEmpty ? "Winter" : "Winterberg")</t:Surname></t:Contact></m:Items>")
        }
        return ("500 No", Data())
    }

    private func answer(_ method: String, _ path: String, _ user: String, _ body: Data) -> (String, Data) {
        if path.lowercased() == "/ews/exchange.asmx" { return exchange(String(decoding: body, as: UTF8.self)) }
        if path.hasPrefix("/.well-known/jmap") {
            let mail = "urn:ietf:params:jmap:mail", submission = "urn:ietf:params:jmap:submission"
            return ("200 OK", json([
                "capabilities": [mail: [:], submission: [:]] as [String: Any],
                "accounts": [user: ["name": user, "accountCapabilities": [mail: [:], submission: [
                    "maxDelayedSend": 2_592_000, "submissionExtensions": ["FUTURERELEASE": []],
                ]] as [String: Any]] as [String: Any]],
                "primaryAccounts": [mail: user, submission: user],
                "apiUrl": "/api", "downloadUrl": "/blob/{blobId}", "uploadUrl": "/upload", "state": "s",
            ] as [String: Any]))
        }
        if path.hasPrefix("/card/") || path == "/.well-known/carddav" { return carddav(method, path, String(decoding: body, as: UTF8.self)) }
        if path.hasPrefix("/cal/") || path == "/.well-known/caldav" { return caldav(method, path, String(decoding: body, as: UTF8.self)) }
        // Calendars to follow, each with one event today for the whole day.
        if path.hasSuffix(".ics") {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyyMMdd"
            let title = path.contains("holidays") ? "Christmas Day" : "Match day"
            let text = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//test//EN", "BEGIN:VEVENT", "UID:\(title)@test", "DTSTAMP:20260101T000000Z",
                        "DTSTART;VALUE=DATE:" + f.string(from: .now), "DTEND;VALUE=DATE:" + f.string(from: .now.addingTimeInterval(86400)),
                        "SUMMARY:" + title, "TRANSP:TRANSPARENT", "END:VEVENT", "END:VCALENDAR", ""].joined(separator: "\r\n")
            return ("200 OK", Data(text.utf8))
        }
        // A ticket for Wallet behind a link (not signed: only the app's own card can show it).
        if path == "/ticket" { return ("200 OK", Data(base64Encoded: "UEsDBBQAAAAIAGl1mV1IDw7jxQEAACsCAAAIAAAAMS5wa3Bhc3ML8GZmEWFgYOBgyCydGSvQNO+aAiMDgxATAwMnULQgsbhYL6s4Py93wsG8QwYCLvWqn2YqrAiZWpTDLeTUeyvpa1DhDRXuCIuyLa8vBE2pX/+WZYnSOuP8Y5vtOnuXct1RF9LOPmIiyS8UyLzZ5toOjYsWWwM97nW8uqC4W/H9m+0fZJQ1L0QGP5U15FvkvOIfe+oE3dyDK+IL/s3k0eI5dsrxZdkCU7X1vNb7FTka9SZyB219bca5ssvWTZlda0353l+lQqJGh83KTt70Wlb0cc+ckyUmUkc17+YerI22Kz1YOeWefdPd5enHpE/lMC+/sWzyyb/JUp8XzD0iX755X2w1A/+/c3V3TCw7Z4WwlszRvpJqX9h/fEJ/yosrExbznfopzL9gdsVB7qBJpmeqmfdN2CUuwZ196vbcK6IxUi9XfXDc0vzEyfjQ1YY4i8+Pd5fd3VYfgBKMMbzX5ikCeYZALArEqXl6OQVF+Vn64PAsLinKzEsvDtY6d0I/PGhDaAAXm+GanVO6FvxR4NhuYbqRRYk/KaKYkSHAm5FJhBl35MBAAyMDclSha0N3DEKbOyMOpwV4s7KBlDABYRWQng22AQBQSwMEFAAAAAgAaXWZXR7WNSXFAQAALAIAAAgAAAAyLnBrcGFzcwvwZmYRYWBg4GDILJ0Zm584aa0iIwODEBMDAydQtCCxuFgvqzg/L3fCwbxDBgIu9aqfZipkhE4typFWaem6lfQ1qDBiEquOjPWt0gzNU/uvlzEJdbw+M/vjmv6k3JUs31uPnJIy9Gvb6xJyQIdf1I/bxG+t6CTzRbfKT6w7H/1b2ea4B9eXPXrhuoXiLu0BcWypE3RzD6ywL/g303KKRE9r86Fcx2yfe1lldc4CTLEKz5doXc8TCnpq3XOMS2P7va+vvgdOOcEz+4bq5lafp19Sp50sMZA4ovk292DtfNvtBz2n2Nk1311q/Jg31awxOOfyxRcPNWXZGLZM/vE675q5N/+De/dv9kqruwdO1GrkE27d9ULt3QeBTxN55kqFrWgu+nXE9oVV3IeuKWeyn81ljPd4y92z0/ToW78s7nO9JaE/NGbFFS2TfJjloD7nx8PazTmz6gNQwjGG99o8RSDPEIhFgTg1Ty+noCg/Sx8coMUlRZl56cXBWudO6IcHbQgN4GIzXLNzSteCPwoc2y1MN7Io8SdFFDMyBHgzMokw444dGGhgZECOK3Rt6I5BaPNgxOG0AG9WNpASJiCsAtJzwDYAAFBLAQIUAxQAAAAIAGl1mV1IDw7jxQEAACsCAAAIAAAAAAAAAAAAAACAAQAAAAAxLnBrcGFzc1BLAQIUAxQAAAAIAGl1mV0e1jUlxQEAACwCAAAIAAAAAAAAAAAAAACAAesBAAAyLnBrcGFzc1BLBQYAAAAAAgACAGwAAADWAwAAAAA=")!) }
        if path.hasPrefix("/upload") {
            next += 1
            blobs["b\(next)"] = body
            return ("200 OK", json(["blobId": "b\(next)", "size": body.count] as [String: Any]))
        }
        if path.hasPrefix("/blob/") {
            let id = String(path.dropFirst(6))
            if let raw = blobs[id] { return ("200 OK", raw) }
            guard let l = letters[user]?.first(where: { $0.id == id }) else { return ("404 Not Found", Data()) }
            return ("200 OK", mime(l))
        }
        guard path.hasPrefix("/api"), let doc = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let calls = doc["methodCalls"] as? [[Any]] else { return ("404 Not Found", Data()) }
        var made: [String: String] = [:], last: [String] = []
        let out = calls.map { call -> [Any] in
            let name = call[0] as? String ?? "", args = call[1] as? [String: Any] ?? [:]
            guard let result = run(name, args, user, &made, &last) else { return ["error", ["type": "unknownMethod"], call[2]] }
            return [name, result, call[2]]
        }
        return ("200 OK", json(["methodResponses": out, "sessionState": "s"] as [String: Any]))
    }

    private func mime(_ l: Letter) -> Data {
        if let raw = l.raw { return raw }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let reply = l.inReplyTo.map { "In-Reply-To: <\($0)@demo.test>\r\nReferences: <\($0)@demo.test>\r\n" } ?? ""
        if !l.files.isEmpty {
            let head = "From: \(l.from.name) <\(l.from.address)>\r\nTo: \(l.to.joined(separator: ", "))\r\nSubject: \(l.subject)\r\nDate: \(f.string(from: l.date))\r\nMessage-ID: <\(l.id)@demo.test>\r\nMIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=parts\r\n\r\n"
            let parts = l.files.map { "--parts\r\nContent-Type: \($0.type); name=\"\($0.name)\"\r\nContent-Disposition: attachment; filename=\"\($0.name)\"\r\nContent-Transfer-Encoding: base64\r\n\r\n\($0.data.base64EncodedString(options: .lineLength76Characters))\r\n" }
            return Data((head + "--parts\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n\(l.text)\r\n" + parts.joined() + "--parts--\r\n").utf8)
        }
        return Data("From: \(l.from.name) <\(l.from.address)>\r\nTo: \(l.to.joined(separator: ", "))\r\nSubject: \(l.subject)\r\nDate: \(f.string(from: l.date))\r\nMessage-ID: <\(l.id)@demo.test>\r\n\(reply)MIME-Version: 1.0\r\nContent-Type: text/\(l.html == nil ? "plain" : "html"); charset=utf-8\r\n\r\n\(l.html ?? l.text)\r\n".utf8)
    }

    // MARK: JMAP

    private func run(_ name: String, _ args: [String: Any], _ user: String, _ made: inout [String: String], _ last: inout [String]) -> [String: Any]? {
        let mine = letters[user] ?? []
        func change(_ id: String, _ how: (inout Letter) -> Void) {
            guard let i = letters[user]?.firstIndex(where: { $0.id == id }) else { return }
            how(&letters[user]![i])
            state += 1
        }
        func patch(_ l: inout Letter, _ p: [String: Any]) {
            for (key, value) in p {
                let parts = key.split(separator: "/").map(String.init), on = value as? Bool == true
                if parts.count == 2, parts[0] == "keywords" { if on { l.keywords.insert(parts[1]) } else { l.keywords.remove(parts[1]) } }
                if parts.count == 2, parts[0] == "mailboxIds" { if on { l.boxes.insert(parts[1]) } else { l.boxes.remove(parts[1]) } }
            }
        }
        switch name {
        case "Mailbox/get":
            return ["list": Self.boxes.map { id, title in
                let inside = mine.filter { $0.boxes.contains(id) }
                return ["id": id, "name": title, "role": id, "parentId": NSNull(), "totalEmails": inside.count,
                        "unreadEmails": inside.filter { !$0.keywords.contains("$seen") }.count] as [String: Any]
            }, "state": "\(state)"]
        case "Email/query":
            let filter = args["filter"] as? [String: Any] ?? [:]
            let box = filter["inMailbox"] as? String, words = (filter["text"] as? String)?.lowercased()
            let messageID = (filter["header"] as? [String])?.last
            if let words { asked.append(words) }
            let from = args["position"] as? Int ?? 0
            last = Array(mine.filter { l in
                if let words { return (box == nil || l.boxes.contains(box!)) && "\(l.subject) \(l.from.name) \(l.text)".lowercased().contains(words) }
                if let messageID { return messageID.contains("\(l.id)@demo.test") }
                return !l.isOld && (box == nil || l.boxes.contains(box!))
            }.sorted { $0.date > $1.date }.dropFirst(from).prefix(args["limit"] as? Int ?? 200)).map(\.id)
            return ["ids": last, "queryState": "\(state)", "position": from]
        case "Email/get":
            let ids = args["ids"] as? [String] ?? last
            let f = ISO8601DateFormatter()
            return ["state": "\(state)", "list": ids.compactMap { id in mine.first { $0.id == id } }.map { l in
                ["id": l.id, "blobId": l.id, "mailboxIds": Dictionary(uniqueKeysWithValues: l.boxes.map { ($0, true) }),
                 "keywords": Dictionary(uniqueKeysWithValues: l.keywords.map { ($0, true) }), "receivedAt": f.string(from: l.date), "size": l.text.utf8.count + 300,
                 "subject": l.subject, "from": [["name": l.from.name, "email": l.from.address]], "to": l.to.map { ["name": "", "email": $0] },
                 "messageId": ["\(l.id)@demo.test"], "inReplyTo": l.inReplyTo.map { ["\($0)@demo.test"] } ?? [], "references": l.inReplyTo.map { ["\($0)@demo.test"] } ?? [],
                 "attachments": l.files.map { ["name": $0.name, "type": $0.type, "size": $0.data.count] as [String: Any] },
                 "hasAttachment": !l.files.isEmpty, "preview": String(l.text.prefix(200))] as [String: Any]
            }]
        case "Email/changes":
            let since = args["sinceState"] as? String ?? ""
            // What changed is not kept: "read it anew" unless nothing did.
            return since == "\(state)" ? ["newState": since, "created": [], "updated": [], "destroyed": [], "hasMoreChanges": false] as [String: Any] : nil
        case "Email/set":
            if slowness > 0 { Thread.sleep(forTimeInterval: slowness) }
            for (id, p) in args["update"] as? [String: [String: Any]] ?? [:] { change(id) { patch(&$0, p) } }
            for id in args["destroy"] as? [String] ?? [] { letters[user]?.removeAll { $0.id == id }; state += 1 }
            return ["updated": [:], "destroyed": args["destroy"] ?? [], "newState": "\(state)"]
        case "Email/import":
            var created: [String: Any] = [:]
            for (key, e) in args["emails"] as? [String: [String: Any]] ?? [:] {
                next += 1
                let id = "e\(next)", raw = blobs[e["blobId"] as? String ?? ""] ?? Data()
                let head = String(decoding: raw, as: UTF8.self).components(separatedBy: "\r\n\r\n")[0]
                func field(_ n: String) -> String { head.components(separatedBy: "\r\n").first { $0.hasPrefix(n + ": ") }.map { String($0.dropFirst(n.count + 2)) } ?? "" }
                letters[user, default: []].append(Letter(id: id, subject: field("Subject"), from: ("", user), to: [field("To").trimmingCharacters(in: CharacterSet(charactersIn: "<>"))], date: .now, text: "",
                    boxes: Set((e["mailboxIds"] as? [String: Bool] ?? [:]).keys), keywords: Set((e["keywords"] as? [String: Bool] ?? [:]).keys), raw: raw))
                made["#" + key] = id
                created[key] = ["id": id]
                state += 1
            }
            return ["created": created]
        case "Identity/get":
            return ["list": [["id": "i1", "email": user, "name": "", "textSignature": ""]]]
        case "Identity/set":
            return ["updated": ["i1": NSNull()]]
        case "EmailSubmission/set":
            var created: [String: Any] = [:], updated: [String: Any] = [:]
            for (key, s) in args["create"] as? [String: [String: Any]] ?? [:] {
                next += 1
                let letter = made[s["emailId"] as? String ?? ""] ?? ""
                let envelope = s["envelope"] as? [String: Any] ?? [:]
                let hold = ((envelope["mailFrom"] as? [String: Any])?["parameters"] as? [String: String])?["HOLDFOR"].flatMap(Int.init)
                let to = (envelope["rcptTo"] as? [[String: Any]] ?? []).compactMap { $0["email"] as? String }
                submissions.append(Submission(id: "s\(next)", letter: letter, to: to, hold: hold))
                created[key] = ["id": "s\(next)"]
                if let p = (args["onSuccessUpdateEmail"] as? [String: [String: Any]])?["#" + key] { change(letter) { patch(&$0, p) } }
            }
            for id in (args["update"] as? [String: Any] ?? [:]).keys {
                if let i = submissions.firstIndex(where: { $0.id == id }) { submissions[i].canceled = true; updated[id] = NSNull() }
            }
            return ["created": created, "updated": updated]
        case "Mailbox/set":
            return ["created": [:]]
        default:
            return nil
        }
    }
}
