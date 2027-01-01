import CloudKit
import CryptoKit
import Foundation
#if os(iOS)
import UIKit
#endif

/// Push without any server: the person's Mac, which stays connected to the mailboxes while the app runs there, puts a word
/// about every new letter into the person's own iCloud, and Apple itself pushes it to their iPhone.
///
/// The word is encrypted with a key made from the one that protects everything the app keeps in iCloud (`CloudSeal`), so
/// neither Apple nor anybody else reads who wrote. Both devices need iCloud turned on in the app.
@MainActor
enum MacBell {
    static let onKey = "macBell"
    private static let wantedKey = "macBellWanted"
    private static let zone = CKRecordZone.ID(zoneName: "MailBell", ownerName: CKCurrentUserDefaultName)
    private static let type = "Word"

    private static var database: CKDatabase { CKContainer(identifier: ICloudSync.containerID).privateCloudDatabase }

    /// Whether this build may use iCloud's database: without the entitlement CloudKit stops the app.
    static let possible: Bool = {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return (SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) as? [String])?.contains("CloudKit") == true
        #elseif targetEnvironment(simulator)
        return false
        #else
        return true
        #endif
    }()

    private static var key: SymmetricKey? {
        guard ICloudSync.cloud, let main = CloudSeal.shared.main else { return nil }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: main.data), info: Data("gryonixmail mac bell".utf8), outputByteCount: 32)
    }

    /// The addresses each phone wants to hear of, by the phone. Encrypted in iCloud like every setting.
    private static var wanted: [String: [String]] { CloudSeal.shared.value(wantedKey) as? [String: [String]] ?? [:] }

    // MARK: The phone

    #if os(iOS)
    private static let subscribedKey = "macBellSubscribed"

    static func sync(_ store: MailStore) async {
        let mine = store.accounts.filter { Delivery.get($0.id).push && PushRoute.of($0, store) == .mac }
        let me = DeviceSync.shared.mine
        guard possible, let key, !mine.isEmpty else {
            MacBook.remove()
            if ICloudSync.cloud, wanted[me] != nil { CloudSeal.shared.put(wantedKey, wanted.filter { $0.key != me }) }
            if UserDefaults.standard.bool(forKey: subscribedKey), possible {
                if (try? await database.deleteSubscription(withID: subscriptionID)) != nil { UserDefaults.standard.removeObject(forKey: subscribedKey) }
            }
            return
        }
        let boxes = mine.reduce(into: [String: MacBook.Box]()) {
            $0[MacWord.mark($1.email, key).base64EncodedString()] = .init(id: $1.id, email: $1.email, detail: Delivery.get($1.id).detail.rawValue)
        }
        let book = MacBook(key: key.withUnsafeBytes { Data($0) }, boxes: boxes)
        if MacBook.load() != book { book.save() }
        let addresses = mine.map { $0.email.lowercased() }.sorted()
        if wanted[me] != addresses {
            var all = wanted
            all[me] = addresses
            CloudSeal.shared.put(wantedKey, all)
        }
        UIApplication.shared.registerForRemoteNotifications()
        guard !UserDefaults.standard.bool(forKey: subscribedKey) else { return }
        do {
            _ = try await database.save(CKRecordZone(zoneID: zone))
            let s = CKQuerySubscription(recordType: type, predicate: NSPredicate(value: true), subscriptionID: subscriptionID, options: .firesOnRecordCreation)
            s.zoneID = zone
            let info = CKSubscription.NotificationInfo()
            info.titleLocalizationKey = "Новая почта"
            info.alertLocalizationKey = "Новая почта"
            info.soundName = "default"
            info.shouldSendMutableContent = true
            info.desiredKeys = MacWord.fields
            s.notificationInfo = info
            _ = try await database.save(s)
            UserDefaults.standard.set(true, forKey: subscribedKey)
        } catch {
            // No network, or nobody signed in: tried again the next time the app comes up.
            DebugLog.write("mac bell: not subscribed: \((error as? CKError)?.code.rawValue ?? -1)")
        }
    }
    private static var subscriptionID: String { "mail-" + DeviceSync.shared.mine }
    #endif

    // MARK: The Mac

    #if os(macOS)
    static var on: Bool { UserDefaults.standard.bool(forKey: onKey) }
    private static var watchers: [String: Task<Void, Never>] = [:]
    private static var awake: NSObjectProtocol?
    private static var told: Set<String> = []
    /// Letters from before the Mac began to look are no news.
    private static var since = Date.now
    private static let sentKey = "macBellSent"

    /// Starts and stops the watching: at launch, when the switch is turned, and as mailboxes come and go.
    static func refresh(_ store: MailStore) {
        let active = on && possible
        let ids = active ? Set(store.accounts.map(\.id)) : []
        for (id, task) in watchers where !ids.contains(id) { task.cancel(); watchers[id] = nil }
        if active, awake == nil {
            since = .now
            // The Mac may sleep as it likes; only the app is not to be put to rest while the Mac is awake.
            awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "New mail for the iPhone")
        } else if !active, let held = awake {
            ProcessInfo.processInfo.endActivity(held)
            awake = nil
        }
        for id in ids where watchers[id] == nil {
            watchers[id] = Task { await watch(id, store) }
        }
    }

    private static func watch(_ id: String, _ store: MailStore) async {
        while !Task.isCancelled {
            guard let account = store.accounts.first(where: { $0.id == id }), wants(account) else {
                try? await Task.sleep(for: .seconds(60))
                continue
            }
            _ = await store.fetchInBackground(only: [id], quiet: false)
            await look(account, store)
            // One mailbox can be waited on once: while the window waits on it, it is only looked into every minute.
            if store.isWatched(id) {
                try? await Task.sleep(for: .seconds(60))
                continue
            }
            let started = Date.now
            let inbox = store.knownMailbox("INBOX", of: id)
            let changed = (try? await store.engine.watchMailbox(accountId: id, mailbox: inbox, timeoutSecs: 600)) ?? false
            // Refused, no such thing as waiting on this server, or the window took it over.
            if !changed, Date.now.timeIntervalSince(started) < 60 { try? await Task.sleep(for: .seconds(60)) }
        }
    }

    private static func wants(_ a: AccountConfig) -> Bool {
        key != nil && wanted.values.contains { $0.contains(a.email.lowercased()) }
    }

    /// The window saw something come: said at once, not at the next look.
    static func changed(_ id: String, _ store: MailStore) async {
        guard on, possible, let account = store.accounts.first(where: { $0.id == id }), wants(account) else { return }
        await look(account, store)
    }

    /// The new letters of the Inbox, whoever brought them: the window, the schedule or the watching.
    private static func look(_ account: AccountConfig, _ store: MailStore) async {
        guard let key else { return }
        let inbox = store.knownMailbox("INBOX", of: account.id)
        let rows = (try? store.engine.cachedMessages(accountId: account.id, mailbox: inbox, limit: 20, offset: 0, sort: .dateNewest)) ?? []
        let from = max(since, Date(timeIntervalSinceNow: -30 * 60)).timeIntervalSince1970 - 60
        let new = rows.filter { !$0.seen && Double($0.dateUnix) > from && !$0.messageId.isEmpty && !Blocklist.contains($0.fromAddr) && !told.contains($0.messageId) }
        for h in new.prefix(5).reversed() {
            let vip = VIP.contains(h.fromAddr)
            let word = MacWord(mailbox: MacWord.mark(account.email, key), letter: MacWord.mark(h.messageId, key), vip: vip,
                               quiet: !vip && VIP.quietNewsletters && NewsletterLook.looks(address: h.fromAddr, subject: h.subject),
                               from: h.fromName.isEmpty ? h.fromAddr : h.fromName, subject: h.subject)
            if await say(word, key) { told.insert(h.messageId) }
        }
    }

    private static func say(_ word: MacWord, _ key: SymmetricKey) async -> Bool {
        guard let parts = word.pack(key) else { return true }
        // Named after the letter: a second Mac that saw it too makes no second push.
        let name = (word.mailbox + word.letter).map { String(format: "%02x", $0) }.joined()
        let record = CKRecord(recordType: type, recordID: .init(recordName: name, zoneID: zone))
        for (k, v) in parts { record[k] = v }
        do {
            _ = try await database.save(record)
        } catch let e as CKError where e.code == .serverRecordChanged {
            return true
        } catch let e as CKError where e.code == .zoneNotFound || e.code == .userDeletedZone {
            // No phone has ever asked.
            return true
        } catch {
            DebugLog.write("mac bell: not said: \((error as? CKError)?.code.rawValue ?? -1)")
            return false
        }
        await tidy(adding: name)
        return true
    }

    /// Nothing of it stays in iCloud for more than a day.
    private static func tidy(adding name: String) async {
        var sent = UserDefaults.standard.dictionary(forKey: sentKey) as? [String: Date] ?? [:]
        let old = sent.filter { $0.value.timeIntervalSinceNow < -86_400 }.map(\.key)
        sent[name] = .now
        if !old.isEmpty, (try? await database.modifyRecords(saving: [], deleting: old.map { .init(recordName: $0, zoneID: zone) })) != nil {
            for n in old { sent[n] = nil }
        }
        UserDefaults.standard.set(sent, forKey: sentKey)
    }
    #endif
}
