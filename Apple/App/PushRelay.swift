import Foundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The optional instant-delivery mode, chosen per mailbox. Off by default:
/// mail then arrives by fetching on a schedule, like Apple's Mail does for most
/// providers.
///
/// Who says that something came is decided by `PushRoute`. Here is the person's own
/// push relay: it logs in to the mailbox and tells the phone when mail arrives. For
/// that the relay is given the mailbox's password, which is why nothing here runs
/// until the person has read exactly that and confirmed it. There is no relay to
/// fall back on: without an address of the person's own this way does not exist.
@MainActor
enum PushRelay {
    static let urlKey = "pushRelayURL"
    /// What stood here before there was a choice: nobody's own server.
    private static let former = "https://push.gryonix.com/mail"

    private static let tokenKey = "pushDeviceToken"
    private static let registeredKey = "pushRegistered"   // [accountID: "server|detail"]
    private static let consentKey = "pushConsentedServers"
    private static let manageService = "com.skaymer.gryonixmail.push"

    static var serverURL: String {
        let raw = (UserDefaults.standard.string(forKey: urlKey) ?? "").trimmingCharacters(in: .whitespaces)
        return raw == former ? "" : raw
    }
    /// The person has a push server of their own.
    static var hasServer: Bool { !serverURL.isEmpty }
    /// Which Apple push service this build's tokens belong to. It follows how the app is signed, not
    /// whether it is a debug build: a release build put on the phone with a development profile gets
    /// development ("sandbox") tokens, and one from TestFlight or the App Store gets production ones.
    static let sandbox: Bool = {
        #if os(iOS)
        #if targetEnvironment(simulator)
        return true
        #else
        if let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
           let data = FileManager.default.contents(atPath: path) {
            // The profile is a signed plist; its text is readable as it is.
            let text = String(decoding: data, as: UTF8.self)
            if let key = text.range(of: "<key>aps-environment</key>") {
                let rest = text[key.upperBound...].prefix(80)
                return rest.contains("development")
            }
            return false
        }
        // No profile in the bundle: TestFlight or the App Store.
        return false
        #endif
        #else
        #if DEBUG
        return true
        #else
        return false
        #endif
        #endif
    }()

    /// This device's push token, for telling the relay what it wants of new mail: only while some mailbox
    /// is pushed at all, or a relay nobody asked for would hear of this device.
    static var wishToken: String? { registered.isEmpty ? nil : deviceToken }

    /// Tells the relay who the VIPs are and whether newsletters are silent.
    static func tellWishes() async {
        #if os(iOS)
        LiveEvents.scheduleSync(after: .milliseconds(500))
        #else
        // The phone says it together with its islands; the Mac has none and says only this.
        guard let token = wishToken else { return }
        let told = "macWishesTold", id = "macWishesID"
        let me = UserDefaults.standard.string(forKey: id) ?? (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        UserDefaults.standard.set(me, forKey: id)
        let doc: [String: Any] = ["device_token": me, "sandbox": sandbox, "start_token": "", "events": [Any](), "push_token": token,
                                  "vip": VIP.all, "vip_island": false, "quiet_newsletters": VIP.quietNewsletters, "wakes": [Int]()]
        guard let json = try? JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys]) else { return }
        let text = String(decoding: json, as: UTF8.self)
        guard UserDefaults.standard.string(forKey: told) != serverURL + text else { return }
        if (try? await MailStore.shared.engine.livePost(serverUrl: serverURL, what: "sync", payloadJson: text)) != nil {
            UserDefaults.standard.set(serverURL + text, forKey: told)
        }
        #endif
    }

    private static var deviceToken: String? { UserDefaults.standard.string(forKey: tokenKey) }
    private static var registered: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: registeredKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: registeredKey) }
    }

    // MARK: Consent — given once per server, in the words below

    static func hasConsented(to server: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: consentKey) ?? []).contains(server)
    }

    static func grantConsent(to server: String) {
        var list = UserDefaults.standard.stringArray(forKey: consentKey) ?? []
        if !list.contains(server) { list.append(server) }
        UserDefaults.standard.set(list, forKey: consentKey)
    }

    /// The warning, in the words the person agrees to: the password always,
    /// and what the chosen level of detail adds.
    static func warning(for url: String, detail: DeliveryDetail, microsoft: Bool = false) -> String {
        let base = String(localized: "Чтобы письма приходили мгновенно, сервер сам входит в ящик — то есть получает пароль приложения. Пароль передаётся в зашифрованном виде (в том числе с постквантовой защитой) и хранится на сервере зашифрованным, но пока сервер работает, он его видит. Включайте только для сервера, которому доверяете: \(url).")
        let extra: String
        switch detail {
        case .wake:
            extra = String(localized: "В этом режиме сервер ничего не читает из писем.")
        case .fact:
            extra = String(localized: "Сервер будет знать, когда на ящик пришло письмо.")
        case .sender:
            extra = String(localized: "Сервер будет читать отправителя и тему каждого нового письма.")
        case .full:
            extra = String(localized: "Сервер будет скачивать и читать каждое новое письмо целиком, чтобы показать его начало.")
        }
        let off = String(localized: "Выключить push для ящика можно в любой момент: сервер тут же забудет пароль.")
        // Signed in with Microsoft the server is not given a password but a token for reading mail.
        let token = String(localized: "Для ящика Microsoft сервер получает не пароль, а токен для чтения почты. Он проверяет ящик примерно раз в минуту, поэтому push приходит с задержкой до минуты, и даже в режиме «ничего не читает» сервер видит, что пришло новое письмо.")
        return (microsoft ? [base, token, extra, off] : [base, extra, off]).joined(separator: "\n\n")
    }

    /// What the relay needs to sign in on its own: which Microsoft sign-in, the app's client id and the refresh token.
    private static func oauthJSON(_ t: OAuthTokens) -> String {
        let doc: [String: String] = ["provider": t.provider.rawValue, "client_id": t.provider.clientID, "refresh_token": t.refresh]
        return (try? String(data: JSONSerialization.data(withJSONObject: doc), encoding: .utf8)) ?? ""
    }

    // MARK: Keeping the relay in step

    /// Bring registrations in line with what is chosen for each mailbox. Called
    /// at launch, when the app comes to the front, and after a choice changes.
    static func sync(store: MailStore) async {
        #if os(iOS)
        await MacBell.sync(store)
        #else
        MacBell.refresh(store)
        #endif
        if deviceToken == nil, store.accounts.contains(where: { Delivery.get($0.id).push && [.graph, .jmap].contains(PushRoute.of($0, store)) }) { registerRemote() }
        await Bells.sync(store, token: deviceToken, sandbox: sandbox)
        let server = serverURL
        let wanted = store.accounts.filter { Delivery.get($0.id).push && PushRoute.of($0, store) == .server && hasConsented(to: server) }
        guard !wanted.isEmpty else {
            await unregister(store: store, keeping: [])
            return
        }
        guard let token = deviceToken else {
            registerRemote()
            return
        }
        await unregister(store: store, keeping: Set(wanted.map(\.id)))
        store.unlockAll()
        var done = registered
        for account in wanted {
            let detail = Delivery.get(account.id).detail
            // A Microsoft sign-in is registered with its refresh token and the app's client id; the
            // signature of every other mailbox stays as it was, so nothing already registered is redone.
            let tokens = OAuthTokens.load(for: account.id)
            // "reads": the relay is told that this app takes off the notices of letters read elsewhere.
            let signature = "\(server)|\(detail.rawValue)|reads" + (tokens.map { "|ms:\($0.provider.clientID)" } ?? "")
            if done[account.id] == signature, await Bells.renewForServer(account.id) { continue }
            // Moving to another server: take the mailbox off the old one first.
            if let old = done[account.id], old.split(separator: "|").first.map(String.init) != server {
                await remove(account.id, server: String(old.split(separator: "|")[0]), token: token)
            }
            var keyHex = ""
            if detail.needsKey {
                guard let key = PushKeyStore.key(for: account.id) else {
                    store.reportPush(PushKeyError())
                    continue
                }
                keyHex = key.map { String(format: "%02x", $0) }.joined()
            }
            do {
                let bell = try await Bells.forServer(account, token: token, sandbox: sandbox)
                let manage = try await store.engine.pushRegister(
                    accountId: account.id, serverUrl: server, deviceToken: token, sandbox: sandbox,
                    detail: detail.rawValue, keyHex: keyHex,
                    oauthJson: tokens.map { Self.oauthJSON($0) } ?? "", bellUrl: bell)
                KeychainToken.save(manage, account: account.id, service: manageService)
                done[account.id] = signature
            } catch {
                store.reportPush(error)
            }
        }
        registered = done
        await tellWishes()
    }

    private static func registerRemote() {
        #if os(iOS)
        UIApplication.shared.registerForRemoteNotifications()
        #else
        NSApplication.shared.registerForRemoteNotifications()
        #endif
    }

    static func tokenReceived(_ token: String, store: MailStore) {
        UserDefaults.standard.set(token, forKey: tokenKey)
        Task { await sync(store: store) }
    }

    /// Take every registration off the relay except the mailboxes in `keeping`
    /// (and those of mailboxes that no longer exist).
    private static func unregister(store: MailStore, keeping: Set<String>) async {
        var done = registered
        guard let token = deviceToken else {
            if keeping.isEmpty { registered = [:] }
            return
        }
        for (id, signature) in done where !keeping.contains(id) {
            await remove(id, server: String(signature.split(separator: "|").first ?? ""), token: token)
            done[id] = nil
            if !store.accounts.contains(where: { $0.id == id }) { PushKeyStore.remove(account: id) }
        }
        registered = done
    }

    private static func remove(_ id: String, server: String, token: String) async {
        await Bells.closeForServer(id)
        if let manage = KeychainToken.load(account: id, service: manageService) {
            try? await MailStore.shared.engine.pushUnregister(
                accountId: id, serverUrl: server, deviceToken: token, manageToken: manage)
        }
        KeychainToken.delete(account: id, service: manageService)
    }
}

struct PushKeyError: LocalizedError {
    var errorDescription: String? { String(localized: "Не удалось создать ключ шифрования уведомлений.") }
}

/// Small Keychain helper for the relay's removal tokens (not mailbox secrets).
enum KeychainToken {
    static func save(_ value: String, account: String, service: String) {
        delete(account: account, service: service)
        SecItemAdd([
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
            kSecValueData: Data(value.utf8), kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
        ] as CFDictionary, nil)
    }

    static func load(account: String, service: String) -> String? {
        var item: CFTypeRef?
        guard SecItemCopyMatching([
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
            kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne,
        ] as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(account: String, service: String) {
        SecItemDelete([
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
        ] as CFDictionary)
    }
}

#if os(iOS)
/// Receives the device token and the silent pushes.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        Arrival.take(options)
        #if DEBUG
        UITest.tapNotice()
        UITest.handOver()
        #endif
        return UISceneConfiguration(name: nil, sessionRole: session.role)
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in PushRelay.tokenReceived(hex, store: MailStore.shared) }
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        // Microsoft gave up a subscription, or could not reach the bell: made anew.
        if userInfo["mend"] != nil, let acct = userInfo["acct"] as? String {
            Bells.mend(acct)
            await PushRelay.sync(store: MailStore.shared)
        }
        // The push carries nothing about the mail; it says "look now" and which
        // mailbox. Only a mailbox set to push is ever woken this way.
        let only = (userInfo["acct"] as? String).map { Set([$0]) }
        let ok = await MailStore.shared.fetchInBackground(only: only, told: userInfo["read"] != nil)
        // A push without a mailbox is a time this phone asked to be woken at; an island may have to turn then.
        if only == nil { LiveEvents.scheduleSync(after: .zero); await LiveEvents.told() }
        return ok ? .newData : .failed
    }
}

#else
/// Receives the device token and the pushes on the Mac. A silent push ("look now") reaches the
/// app only while it is running; the visible ones are shown by the system whether it runs or not.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Space on a letter or an event: the small preview window / the event's popover.
        Task { @MainActor in
            QuickLookPanel.installKeys()
            MacKeys.shared.install()
            SystemWideKeys.shared.update()
        }
    }

    /// What another device handed over; the window is told too, but not when none is open.
    func application(_ application: NSApplication, continue userActivity: NSUserActivity, restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard Handoff.types.contains(userActivity.activityType) else { return false }
        HandoffArrival.take(userActivity)
        return true
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in PushRelay.tokenReceived(hex, store: MailStore.shared) }
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in MailStore.shared.reportPush(error) }
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        let only = (userInfo["acct"] as? String).map { Set([$0]) }
        Task { @MainActor in _ = await MailStore.shared.fetchInBackground(only: only, told: userInfo["read"] != nil) }
    }
}
#endif
