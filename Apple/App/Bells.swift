import CryptoKit
import Foundation

/// Who tells this device that something came to a mailbox set to push.
@MainActor
enum PushRoute: Equatable {
    /// The person's own push server, which signs in to the mailbox.
    case server
    /// The mail provider itself, through the bell (`Bell.swift`): nobody is given a password.
    case graph, jmap
    /// The person's Mac, through their own iCloud (`MacBell`).
    case mac
    /// Nobody: the mailbox is looked into on a schedule.
    case none

    static func of(_ account: AccountConfig, _ store: MailStore? = nil) -> PushRoute {
        let store = store ?? .shared
        if PushRelay.hasServer, store.serverCanPush(account) { return .server }
        if !Bells.address.isEmpty, !Bells.refused(account) {
            if account.protocol == .jmap { return .jmap }
            if store.isMicrosoft(account.id), OAuthProvider.microsoftGraph.isConfigured { return .graph }
        }
        #if os(iOS)
        return .mac
        #else
        return .none
        #endif
    }

    /// In a few words: how this mailbox's letters are told of.
    var words: String {
        switch self {
        case .server: String(localized: "Через ваш push-сервер")
        case .graph: String(localized: "Microsoft сообщает сама")
        case .jmap: String(localized: "Почтовый сервер сообщает сам")
        case .mac: String(localized: "Через ваш Mac")
        case .none: String(localized: "Проверка по расписанию")
        }
    }

    var explanation: String {
        switch self {
        case .server: String(localized: "Ваш push-сервер сам входит в ящик и сообщает о письме.")
        case .graph, .jmap: String(localized: "Почтовый сервис сам сообщает, что пришло письмо. Сигнал идёт через маленький сервер gryonix: он знает только push-адрес этого устройства и не получает ни пароля, ни адреса почты, ни писем. Отправителя и тему устройство забирает из ящика само.")
        case .mac: String(localized: "О письме сообщает ваш Mac, когда он включён и приложение на нём открыто: через ваш iCloud, в зашифрованном виде. На Mac включите «Сообщать iPhone о новых письмах», на обоих устройствах включите iCloud в настройках приложения. Когда Mac спит, почта проверяется по расписанию.")
        case .none: String(localized: "Устройство само заглядывает в ящик по расписанию.")
        }
    }
}

/// Opens the bells of the mailboxes that need one, keeps them and their subscriptions alive, and takes them off.
@MainActor
enum Bells {
    /// Where the bell stands. In Info.plist: who builds the app under another name has a bell of their own, or none.
    static let address: String = ((Bundle.main.object(forInfoDictionaryKey: "GMBellURL") as? String) ?? "")
        .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    private static let listKey = "bellAccounts", refusedKey = "bellRefused"
    /// Microsoft keeps a subscription for less than seven days, a bell lives thirty.
    private static let life: TimeInterval = 6.9 * 86_400, renewBefore: TimeInterval = 5 * 86_400

    private static var list: [String] {
        get { UserDefaults.standard.stringArray(forKey: listKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: listKey) }
    }

    // MARK: A server that cannot do it

    /// The mailboxes whose server knows no such subscriptions, and its address then.
    static func refused(_ a: AccountConfig) -> Bool {
        (UserDefaults.standard.dictionary(forKey: refusedKey) as? [String: String])?[a.id] == a.jmapUrl && a.protocol == .jmap
    }
    private static func refuse(_ a: AccountConfig) {
        var all = UserDefaults.standard.dictionary(forKey: refusedKey) as? [String: String] ?? [:]
        all[a.id] = a.jmapUrl
        UserDefaults.standard.set(all, forKey: refusedKey)
    }

    // MARK: Consent to Microsoft

    /// A mailbox signed in for IMAP has no right to ask Microsoft to tell of letters: that is allowed apart, once.
    static func signInKey(_ account: String) -> String { "bell:" + account }

    static func needsSignIn(_ a: AccountConfig) -> Bool {
        guard PushRoute.of(a) == .graph, OAuthTokens.load(for: a.id)?.provider != .microsoftGraph else { return false }
        return OAuthTokens.load(for: signInKey(a.id)) == nil
    }

    static func signIn(_ a: AccountConfig) async throws {
        let signed = try await OAuthClient.signIn(with: .microsoftNotices, hint: a.email)
        guard signed.email.caseInsensitiveCompare(a.email) == .orderedSame || a.login.caseInsensitiveCompare(signed.email) == .orderedSame else {
            throw OAuthError(message: String(localized: "Вход сделан в другой ящик: \(signed.email). Нужен \(a.email)."))
        }
        try Keychain.save(password: signed.tokens.keychainValue, for: signInKey(a.id))
    }

    private static func tokens(_ a: AccountConfig) -> OAuthTokens? {
        if let own = OAuthTokens.load(for: a.id), own.provider == .microsoftGraph { return own }
        return OAuthTokens.load(for: signInKey(a.id))
    }

    // MARK: In step with what is chosen

    private static var running = false, again = false

    static func sync(_ store: MailStore, token: String?, sandbox: Bool) async {
        // Two at once would open two bells for one mailbox.
        guard !running else { again = true; return }
        running = true
        defer { running = false }
        repeat {
            again = false
            let wanted = store.accounts.filter { a in
                guard Delivery.get(a.id).push else { return false }
                let route = PushRoute.of(a, store)
                return route == .graph || route == .jmap
            }
            for id in list where !wanted.contains(where: { $0.id == id }) { await close(id) }
            guard let token else { return }
            for a in wanted where !needsSignIn(a) {
                do { try await keep(a, token: token, sandbox: sandbox) } catch {
                    // Without a network it is simply tried again the next time.
                    guard !(error is URLError) else { continue }
                    DebugLog.write("bell: \((error as? BellError).map { "\($0.status) \($0.text)" } ?? "\(type(of: error))")")
                    if let e = error as? BellError, a.protocol == .jmap, ["unknownMethod", "forbidden"].contains(e.text) {
                        refuse(a)
                        await close(a.id)
                        again = true
                    } else {
                        store.reportPush(BellProblem(account: a.email, reason: (error as? BellError)?.text ?? error.localizedDescription))
                    }
                }
            }
        } while again
    }

    /// The subscription is there and has not run out: the mailbox needs no looking into on a schedule.
    static func alive(_ id: String) -> Bool { BellBox.load(id).map { !$0.subscription.isEmpty && $0.until > .now } ?? false }

    /// Looked after at the next `sync`, however long it still had.
    static func mend(_ id: String) {
        guard var box = BellBox.load(id) else { return }
        box.until = .distantPast
        box.save(id)
    }

    /// The mailbox is gone, or goes another way now.
    static func close(_ id: String) async {
        if var box = BellBox.load(id) {
            await unsubscribe(&box)
            _ = try? await BellLook.request("\(address)/bell/v1/bells/\(box.bell)", method: "DELETE", authorization: "Bearer " + box.manage)
        }
        BellBox.remove(id)
        list.removeAll { $0 == id }
    }

    private static func unsubscribe(_ box: inout BellBox) async {
        guard !box.subscription.isEmpty else { return }
        switch box.kind {
        case .graph:
            guard let token = try? await BellLook.token(&box) else { return }
            _ = try? await BellLook.request("\(BellLook.graph)/subscriptions/\(box.subscription)", method: "DELETE", authorization: token)
        case .jmap:
            _ = try? await BellLook.call(box, [["PushSubscription/set", ["destroy": [box.subscription]], "0"]])
        }
        box.subscription = ""
    }

    private static func keep(_ a: AccountConfig, token: String, sandbox: Bool) async throws {
        let detail = Delivery.get(a.id).detail
        let kind: BellBox.Kind = a.protocol == .jmap ? .jmap : .graph
        let before = BellBox.load(a.id)
        var box = before ?? BellBox(kind: kind, email: a.email, detail: detail.rawValue)
        if box.kind != kind { await close(a.id); box = BellBox(kind: kind, email: a.email, detail: detail.rawValue) }
        // Opened for another push address of this device (it changes with a restore): a bell that rings elsewhere.
        let phone = UserDefaults.standard.dictionary(forKey: phonesKey) as? [String: String] ?? [:]
        if !box.bell.isEmpty, phone[a.id] != token {
            await close(a.id)
            (box.bell, box.manage, box.subscription, box.until) = ("", "", "", .distantPast)
        }
        let wasSilent = box.detail == DeliveryDetail.wake.rawValue
        (box.email, box.detail) = (a.email, detail.rawValue)
        (box.vip, box.quietNewsletters) = (VIP.all.map { $0.lowercased() }, VIP.quietNewsletters)
        switch kind {
        case .graph:
            guard let t = tokens(a) else { return }
            if box.refresh != t.refresh { (box.refresh, box.access, box.accessUntil) = (t.refresh, "", .distantPast) }
            box.clientID = t.provider.clientID
        case .jmap: try await session(a, &box)
        }

        if box.bell.isEmpty {
            let made = try await BellLook.request("\(address)/bell/v1/bells", method: "POST", authorization: "",
                                                 json: ["device_token": token, "sandbox": sandbox, "acct": a.id, "kind": kind.rawValue,
                                                        "silent": detail == .wake] as [String: Any])
            guard let id = made["id"] as? String, let manage = made["manage_token"] as? String else { throw BellError(status: 0, text: "no bell") }
            (box.bell, box.manage) = (id, manage)
            var phones = UserDefaults.standard.dictionary(forKey: phonesKey) as? [String: String] ?? [:]
            phones[a.id] = token
            UserDefaults.standard.set(phones, forKey: phonesKey)
            // Known before the subscription is made: if that fails, the bell can still be taken off.
            if !list.contains(a.id) { list.append(a.id) }
            box.save(a.id)
        }
        if box.subscription.isEmpty || box.until.timeIntervalSinceNow < renewBefore || wasSilent != (detail == .wake) {
            do {
                _ = try await BellLook.request("\(address)/bell/v1/bells/\(box.bell)", method: "PUT", authorization: "Bearer " + box.manage,
                                               json: ["silent": detail == .wake])
            } catch let e as BellError where e.status == 404 {
                // It ran out, or Apple took the phone for gone: a new one, and a new subscription to it.
                await unsubscribe(&box)
                BellBox.remove(a.id)
                return try await keep(a, token: token, sandbox: sandbox)
            }
            switch kind {
            case .graph: try await subscribeGraph(&box)
            case .jmap: try await subscribeJMAP(&box, a.id)
            }
        }
        if box != before { box.save(a.id) }
    }
    private static let phonesKey = "bellPhones"

    // MARK: Microsoft

    private static func subscribeGraph(_ box: inout BellBox) async throws {
        let token = try await BellLook.token(&box)
        let until = Date(timeIntervalSinceNow: life), stamp = until.formatted(.iso8601)
        if !box.subscription.isEmpty {
            do {
                _ = try await BellLook.request("\(BellLook.graph)/subscriptions/\(box.subscription)", method: "PATCH", authorization: token,
                                               json: ["expirationDateTime": stamp])
                box.until = until
                return
            } catch let e as BellError where e.status == 404 { box.subscription = "" }
        }
        let ring = "\(address)/bell/v1/ring/\(box.bell)"
        let made = try await BellLook.request("\(BellLook.graph)/subscriptions", method: "POST", authorization: token, json: [
            "changeType": "created", "notificationUrl": ring, "lifecycleNotificationUrl": ring,
            "resource": "me/mailFolders('inbox')/messages", "expirationDateTime": stamp,
        ])
        guard let id = made["id"] as? String else { throw BellError(status: 0, text: "no subscription") }
        (box.subscription, box.until) = (id, until)
    }

    // MARK: JMAP

    /// The same addresses the engine finds (`jmap.rs`): a bare host goes through the well-known path.
    static func sessionURL(_ typed: String) -> URL? {
        let text = typed.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let url = URL(string: text.contains("://") ? text : "https://" + text) else { return nil }
        return url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty ? url.appending(path: ".well-known/jmap") : url
    }

    private static func session(_ a: AccountConfig, _ box: inout BellBox) async throws {
        guard let password = Keychain.password(for: a.id), let url = sessionURL(a.jmapUrl) else { return }
        let authorization = a.login.isEmpty ? "Bearer " + password : "Basic " + Data("\(a.login):\(password)".utf8).base64EncodedString()
        if box.authorization == authorization, !box.inbox.isEmpty, box.until.timeIntervalSinceNow > renewBefore { return }
        let doc = try await BellLook.request(url.absoluteString, authorization: authorization)
        guard let api = doc["apiUrl"] as? String, let account = (doc["primaryAccounts"] as? [String: Any])?["urn:ietf:params:jmap:mail"] as? String,
              let full = URL(string: api, relativeTo: url)?.absoluteString else { throw BellError(status: 0, text: "no JMAP mail") }
        (box.api, box.account, box.authorization) = (full, account, authorization)
        let answers = try await BellLook.call(box, [["Mailbox/query", ["accountId": account, "filter": ["role": "inbox"]] as [String: Any], "0"]])
        guard let inbox = ((answers.first?.dropFirst().first as? [String: Any])?["ids"] as? [String])?.first else { throw BellError(status: 0, text: "no Inbox") }
        box.inbox = inbox
    }

    private static func subscribeJMAP(_ box: inout BellBox, _ id: String) async throws {
        let until = Date(timeIntervalSinceNow: life)
        if !box.subscription.isEmpty {
            let answer = try await BellLook.call(box, [["PushSubscription/set", ["update": [box.subscription: ["expires": until.formatted(.iso8601)]]], "0"]])
            if let changed = (answer.first?.dropFirst().first as? [String: Any])?["updated"] as? [String: Any], let own = changed[box.subscription] {
                box.until = date((own as? [String: Any])?["expires"]) ?? until
                return
            }
            box.subscription = ""
        }
        // What lies in the Inbox now is no news.
        _ = BellLook.fresh(try await BellLook.newest(box), &box)
        let answer = try await BellLook.call(box, [["PushSubscription/set", ["create": ["bell": [
            "deviceClientId": id, "url": "\(address)/bell/v1/ring/\(box.bell)", "types": ["EmailDelivery"], "expires": until.formatted(.iso8601),
        ] as [String: Any]]], "0"]])
        let set = answer.first?.dropFirst().first as? [String: Any]
        guard let made = (set?["created"] as? [String: Any])?["bell"] as? [String: Any], let subscription = made["id"] as? String else {
            throw BellError(status: 0, text: ((set?["notCreated"] as? [String: Any])?["bell"] as? [String: Any])?["type"] as? String ?? "no subscription")
        }
        box.subscription = subscription
        box.until = date(made["expires"]) ?? until
        // The server sends a word to the address; only when it gets it back does it believe that the address is ours.
        for _ in 0..<12 {
            try await Task.sleep(for: .seconds(1.5))
            let bell = try await BellLook.request("\(address)/bell/v1/bells/\(box.bell)", authorization: "Bearer " + box.manage)
            guard let code = bell["code"] as? String, !code.isEmpty else { continue }
            let proof = try await BellLook.call(box, [["PushSubscription/set", ["update": [subscription: ["verificationCode": code]]], "0"]])
            if ((proof.first?.dropFirst().first as? [String: Any])?["updated"] as? [String: Any])?[subscription] != nil { return }
            break
        }
        await unsubscribe(&box)
        throw BellError(status: 0, text: String(localized: "почтовый сервер не подтвердил адрес"))
    }

    private static func date(_ v: Any?) -> Date? { (v as? String).flatMap { try? Date($0, strategy: .iso8601) } }

    // MARK: The bell of an own server

    /// An own push server has no key to Apple for the App Store edition: it rings this bell instead, with what it would
    /// have sent, encrypted for this device. Empty: the open edition, whose server holds the key of who built it.
    static func forServer(_ a: AccountConfig, token: String, sandbox: Bool) async throws -> String {
        #if GM_OPEN
        return ""
        #else
        guard !address.isEmpty else { return "" }
        let made = try await BellLook.request("\(address)/bell/v1/bells", method: "POST", authorization: "",
                                             json: ["device_token": token, "sandbox": sandbox, "acct": a.id, "kind": "server"] as [String: Any])
        guard let id = made["id"] as? String, let manage = made["manage_token"] as? String else { throw BellError(status: 0, text: "no bell") }
        KeychainToken.save("\(id) \(manage)", account: a.id, service: serverService)
        UserDefaults.standard.set(Date.now, forKey: "bellServerAt." + a.id)
        return "\(address)/bell/v1/send/\(id)"
        #endif
    }
    private static let serverService = "com.skaymer.gryonixmail.bell"

    /// Keeps it alive. false: it is gone, and the mailbox has to be registered anew.
    static func renewForServer(_ id: String) async -> Bool {
        guard let kept = KeychainToken.load(account: id, service: serverService)?.split(separator: " "), kept.count == 2 else { return true }
        let key = "bellServerAt." + id
        if let at = UserDefaults.standard.object(forKey: key) as? Date, at.timeIntervalSinceNow > -7 * 86_400 { return true }
        do {
            _ = try await BellLook.request("\(address)/bell/v1/bells/\(kept[0])", method: "PUT", authorization: "Bearer \(kept[1])", json: [String: Any]())
            UserDefaults.standard.set(Date.now, forKey: key)
        } catch let e as BellError where e.status == 404 { return false } catch {}
        return true
    }

    static func closeForServer(_ id: String) async {
        guard let kept = KeychainToken.load(account: id, service: serverService)?.split(separator: " "), kept.count == 2 else { return }
        _ = try? await BellLook.request("\(address)/bell/v1/bells/\(kept[0])", method: "DELETE", authorization: "Bearer \(kept[1])")
        KeychainToken.delete(account: id, service: serverService)
        UserDefaults.standard.removeObject(forKey: "bellServerAt." + id)
    }
}

struct BellProblem: LocalizedError {
    let account: String, reason: String
    var errorDescription: String? { String(localized: "Мгновенные уведомления для \(account) не включились: \(reason)") }
}
