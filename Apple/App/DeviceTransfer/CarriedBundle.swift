import Foundation
#if os(iOS)
import WidgetKit
#endif

/// What came with a transfer, for the last page: "Mailboxes: 3".
struct CarriedLine: Identifiable, Equatable {
    var id: String { text }
    let symbol: String
    let text: String
    var problem = false
}

/// Everything another device needs to be like this one: the mailboxes with their passwords, the calendars
/// lists, notes and people of the app's own, and all settings. The letters themselves come from the servers again.
struct CarriedBundle: Codable {
    struct Account: Codable {
        struct Alias: Codable { var email, name: String; var enabled: Bool }
        var id, email, displayName, imapHost, smtpHost, login, proto, jmapUrl: String
        var imapPort, smtpPort: UInt16
        var imapSecurity, smtpSecurity: String
        var smtpLogin, trustedCert, calendarServer, calendarLogin: String
        var useCalendar, useReminders, useMail: Bool
        var aliases: [Alias]
        var label: String?
        /// As the Keychain holds them: a password, or a sign-in's tokens.
        var secret: String?
        var calendarSecret: String?
        var contactsSecret: String?
    }

    var version = 1
    var accounts: [Account]
    /// The app's settings as a property list.
    var settings: Data
    /// When it was packed; only in a backup.
    var made: Date?
    /// Its mailboxes, id and address, for what the settings say about one; only in a backup.
    var mailboxes: [String: String]?
    /// Icons, sections and templates of the reminder lists.
    var reminderExtras: Data?
    /// The device's own calendars, lists and subscriptions (`MailEngine.localCarry`).
    var own: String
    /// The S/MIME certificates with their keys; nil from an older version.
    var certificates: [CertificateVault.Item]?
    /// The app's own notes, folders and keys by the name of their file, and what lies in the notes; nil from an older version.
    var notes: [String: Data]?
    var noteFiles: [String: Data]?
    /// Files that were too large for one transfer.
    var notesLeft: Int?
    /// The app's own people and their lists.
    var people: [String: String]?
    var peopleLists: [String: ContactsMail.Group]?
}

@MainActor
enum DeviceTransfer {
    // MARK: Packing

    static func pack() async throws -> Data {
        let store = MailStore.shared
        await NotesStore.shared.load()
        await ContactsMail.shared.load()
        let notes = await NotesStore.shared.carried(files: 24 << 20)
        let accounts = store.allAccounts.map { a in
            CarriedBundle.Account(
                id: a.id, email: a.email, displayName: a.displayName, imapHost: a.imapHost, smtpHost: a.smtpHost, login: a.login,
                proto: name(of: a.protocol), jmapUrl: a.jmapUrl, imapPort: a.imapPort, smtpPort: a.smtpPort,
                imapSecurity: name(of: a.imapSecurity), smtpSecurity: name(of: a.smtpSecurity),
                smtpLogin: a.smtpLogin, trustedCert: a.trustedCert, calendarServer: a.calendarServer, calendarLogin: a.calendarLogin,
                useCalendar: a.useCalendar, useReminders: a.useReminders, useMail: a.useMail,
                aliases: a.aliases.map { .init(email: $0.email, name: $0.name, enabled: $0.enabled) },
                label: store.accountLabels[a.id], secret: Keychain.password(for: a.id), calendarSecret: Keychain.password(for: "cal:\(a.id)"),
                contactsSecret: Keychain.password(for: ContactsMail.tokens(a.id)))
        }
        let all = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) } ?? [:]
        let settings = all.filter { TransferSettings.travels($0.key) }
        return try JSONEncoder().encode(CarriedBundle(
            accounts: accounts, settings: PropertyListSerialization.data(fromPropertyList: settings, format: .binary, options: 0),
            reminderExtras: ReminderExtras.shared.carried(), own: store.engine.localCarry(), certificates: CertificateVault.all(),
            notes: notes.texts, noteFiles: notes.files, notesLeft: notes.left,
            people: ContactsMail.shared.ownCards, peopleLists: ContactsMail.shared.ownLists))
    }

    // MARK: A backup in a file

    /// Notes, reminders, calendars, people and settings. No mailbox goes along: neither passwords and sign-ins nor the keys of
    /// certificates; the letters are on the servers.
    static func backup() async throws -> Data {
        let store = MailStore.shared
        await NotesStore.shared.load()
        await ContactsMail.shared.load()
        let notes = await NotesStore.shared.carried(files: 200 << 20)
        let all = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) } ?? [:]
        let settings = all.filter { TransferSettings.travels($0.key) }
        var bundle = try CarriedBundle(
            accounts: [], settings: PropertyListSerialization.data(fromPropertyList: settings, format: .binary, options: 0),
            reminderExtras: ReminderExtras.shared.carried(), own: store.engine.localCarry(),
            notes: notes.texts, noteFiles: notes.files, notesLeft: notes.left,
            people: ContactsMail.shared.ownCards, peopleLists: ContactsMail.shared.ownLists)
        bundle.made = .now
        bundle.mailboxes = Dictionary(store.allAccounts.map { ($0.id, $0.email) }) { a, _ in a }
        // The pictures as they are: as JSON they would be a third larger.
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(bundle)
    }

    static func read(backup data: Data) throws -> CarriedBundle { try PropertyListDecoder().decode(CarriedBundle.self, from: data) }

    /// Brings back what is missing here. What is still here stays as it is, also where the backup has something older.
    static func restore(_ bundle: CarriedBundle, settings wanted: Bool) async throws -> [CarriedLine] {
        let engine = MailStore.shared.engine
        // The lists that are here keep their names and colours.
        let lists = try engine.ownLists()
        let own = try engine.localRestore(carried: bundle.own)
        for l in lists { try? engine.ownPutList(list: l) }
        var done: [CarriedLine] = []
        if own.events > 0 { done.append(.init(symbol: "calendar", text: String(localized: "Событий: \(Int(own.events))"))) }
        if own.reminders > 0 { done.append(.init(symbol: "checklist", text: String(localized: "Напоминаний: \(Int(own.reminders))"))) }
        if let texts = bundle.notes {
            let count = await NotesStore.shared.bringBack(texts, files: bundle.noteFiles ?? [:])
            if count > 0 { done.append(.init(symbol: "note.text", text: String(localized: "Заметок: \(count)"))) }
        }
        if let people = bundle.people, !people.isEmpty {
            await ContactsMail.shared.load()
            let here = ContactsMail.shared.ownCards, mine = ContactsMail.shared.ownLists
            let missing = people.filter { here[$0.key] == nil }
            // A list that is here gets back only those who come back now.
            let groups = (bundle.peopleLists ?? [:]).reduce(into: [String: ContactsMail.Group?]()) { out, l in
                if let have = mine[l.key] {
                    let back = l.value.members.filter { missing[$0] != nil }
                    if !back.isEmpty { out[l.key] = ContactsMail.Group(name: have.name, members: have.members.union(back)) }
                } else { out[l.key] = l.value }
            }
            await ContactsMail.shared.adopt(cards: missing.mapValues { Optional($0) }, lists: groups)
            if !missing.isEmpty { done.append(.init(symbol: "person.crop.circle", text: String(localized: "Контактов: \(missing.count)"))) }
        }
        if wanted {
            // A mailbox that was set up anew has another id here.
            let here = MailStore.shared.allAccounts
            let ids = (bundle.mailboxes ?? [:]).compactMapValues { email in here.first { $0.email.lowercased() == email.lowercased() }?.id }
                .filter { old, _ in !here.contains { $0.id == old } }
            if let came = try PropertyListSerialization.propertyList(from: bundle.settings, format: nil) as? [String: Any] {
                let d = UserDefaults.standard
                for (key, value) in came where TransferSettings.travels(key) {
                    let key = TransferSettings.renamed(key, ids)
                    d.set(TransferSettings.joined(d.object(forKey: key), TransferSettings.renamed(value, ids)), forKey: key)
                }
            }
            if let extras = bundle.reminderExtras, let renamed = TransferSettings.renamed(extras, ids) as? Data { ReminderExtras.shared.adopt(renamed) }
            CalendarStore.shared.adoptSettings()
            RemindersStore.shared.adoptSettings()
            LetterTemplates.shared.adopt()
            OwnPart.apply()
            done.append(.init(symbol: "gearshape", text: String(localized: "Настройки")))
        }
        OwnCloud.shared.changed()
        await CalendarStore.shared.reload(network: false)
        await RemindersStore.shared.reload(network: false)
        return done
    }

    // MARK: Unpacking

    /// Puts in what came. Nothing on this device is removed: a mailbox that is here already stays as it is,
    /// lists are joined, and a setting both have takes the value that came.
    static func unpack(_ data: Data) async throws -> [CarriedLine] {
        let bundle = try JSONDecoder().decode(CarriedBundle.self, from: data)
        let store = MailStore.shared
        // A mailbox has another id on every device; what the settings say about one follows it.
        var ids: [String: String] = [:]
        var fresh: [CarriedBundle.Account] = []
        for a in bundle.accounts {
            if let here = store.allAccounts.first(where: { $0.email.lowercased() == a.email.lowercased() && name(of: $0.protocol) == a.proto }) {
                ids[a.id] = here.id
            } else {
                ids[a.id] = UUID().uuidString
                fresh.append(a)
            }
        }

        // First of all the settings: a sign-in may need them (the Microsoft client id).
        if let came = try PropertyListSerialization.propertyList(from: bundle.settings, format: nil) as? [String: Any] {
            let d = UserDefaults.standard
            for (key, value) in came where TransferSettings.travels(key) {
                let key = TransferSettings.renamed(key, ids)
                d.set(TransferSettings.joined(d.object(forKey: key), TransferSettings.renamed(value, ids)), forKey: key)
            }
        }
        let own = try store.engine.localRestore(carried: bundle.own)
        if let extras = bundle.reminderExtras, let renamed = TransferSettings.renamed(extras, ids) as? Data { ReminderExtras.shared.adopt(renamed) }

        for c in bundle.certificates ?? [] { _ = try? Certificates.shared.add(c.file, password: c.password) }

        var signedIn = 0
        var lines: [CarriedLine] = []
        for a in fresh {
            if let problem = await add(a, id: ids[a.id] ?? a.id) {
                lines.append(.init(symbol: "exclamationmark.triangle", text: "\(a.email): \(problem)", problem: true))
            } else { signedIn += 1 }
        }
        let here = bundle.accounts.count - fresh.count + signedIn
        var done: [CarriedLine] = []
        if here > 0 { done.append(.init(symbol: "tray.2", text: String(localized: "Ящиков: \(here)"))) }
        if own.events > 0 { done.append(.init(symbol: "calendar", text: String(localized: "Событий: \(Int(own.events))"))) }
        if own.reminders > 0 { done.append(.init(symbol: "checklist", text: String(localized: "Напоминаний: \(Int(own.reminders))"))) }
        if let texts = bundle.notes {
            let count = await NotesStore.shared.adopt(texts, files: bundle.noteFiles ?? [:])
            if count > 0 { done.append(.init(symbol: "note.text", text: String(localized: "Заметок: \(count)"))) }
            if let left = bundle.notesLeft, left > 0 { lines.append(.init(symbol: "paperclip", text: String(localized: "Вложений заметок не поместилось: \(left)"), problem: true)) }
        }
        if let people = bundle.people, !people.isEmpty {
            await ContactsMail.shared.load()
            // A list both devices have keeps the people of both.
            let mine = ContactsMail.shared.ownLists
            let lists = (bundle.peopleLists ?? [:]).reduce(into: [String: ContactsMail.Group?]()) { out, l in
                out[l.key] = ContactsMail.Group(name: l.value.name, members: l.value.members.union(mine[l.key]?.members ?? []))
            }
            await ContactsMail.shared.adopt(cards: people.mapValues { Optional($0) }, lists: lists)
            done.append(.init(symbol: "person.crop.circle", text: String(localized: "Контактов: \(people.count)")))
        }
        done.append(.init(symbol: "gearshape", text: String(localized: "Настройки")))

        CalendarStore.shared.adoptSettings()
        RemindersStore.shared.adoptSettings()
        LetterTemplates.shared.adopt()
        OwnPart.apply()
        // The mail is fetched behind the page that says what arrived.
        Task {
            await store.adoptTransfer()
            await CalendarStore.shared.reload()
            await RemindersStore.shared.reload()
        }
        DebugLog.write("transfer: \(signedIn) new mailboxes, \(lines.count) refused, \(own.calendars) calendars, \(own.events) events, \(own.reminders) reminders")
        return done + lines
    }

    /// Signs the mailbox in here; nil when it worked, else the words for why not.
    private static func add(_ a: CarriedBundle.Account, id: String) async -> String? {
        let engine = MailStore.shared.engine
        guard let proto = proto(a.proto), var secret = a.secret else { return String(localized: "нет пароля") }
        let config = AccountConfig(
            id: id, email: a.email, displayName: a.displayName, imapHost: a.imapHost, imapPort: a.imapPort,
            smtpHost: a.smtpHost, smtpPort: a.smtpPort, login: a.login, protocol: proto, jmapUrl: a.jmapUrl,
            imapSecurity: security(a.imapSecurity), smtpSecurity: security(a.smtpSecurity), smtpLogin: a.smtpLogin,
            trustedCert: a.trustedCert, useCalendar: a.useCalendar, calendarServer: a.calendarServer, calendarLogin: a.calendarLogin,
            aliases: a.aliases.map { SenderAlias(email: $0.email, name: $0.name, enabled: $0.enabled) },
            useReminders: a.useReminders, useMail: a.useMail)
        do {
            var password = secret
            if var tokens = OAuthTokens.parse(secret) {
                if !tokens.isValid(for: 300) { tokens = try await OAuthClient.refresh(tokens) }
                secret = tokens.keychainValue
                password = oauthSecret(accessToken: tokens.access)
            }
            try await engine.addAccount(config: config, password: password)
            try Keychain.save(password: secret, for: id)
            if let calendar = a.calendarSecret { try Keychain.save(password: calendar, for: "cal:\(id)") }
            if let contacts = a.contactsSecret { try Keychain.save(password: contacts, for: ContactsMail.tokens(id)) }
            if let label = a.label { try engine.setAccountLabel(accountId: id, label: label) }
            return nil
        } catch {
            return MailStore.text(for: error)
        }
    }

    // MARK: Names that travel

    private static func name(of p: MailProtocol) -> String {
        switch p { case .imap: "imap"; case .jmap: "jmap"; case .graph: "graph"; case .ews: "ews" }
    }
    private static func proto(_ s: String) -> MailProtocol? {
        switch s { case "imap": .imap; case "jmap": .jmap; case "graph": .graph; case "ews": .ews; default: nil }
    }
    private static func name(of s: ConnectionSecurity) -> String {
        switch s { case .auto: "auto"; case .tls: "tls"; case .startTls: "starttls"; case .plain: "none" }
    }
    private static func security(_ s: String) -> ConnectionSecurity {
        switch s { case "tls": .tls; case "starttls": .startTls; case "none": .plain; default: .auto }
    }
}

#if DEBUG
extension DeviceTransfer {
    /// The code goes through a file instead of a camera. `-debugTransferTurned YES` on both: the receiver shows it.
    private static var turned: Bool { UserDefaults.standard.bool(forKey: "debugTransferTurned") }

    private static func code(at path: String) async -> String {
        for _ in 0..<60 {
            if let text = try? String(contentsOfFile: path, encoding: .utf8), !text.isEmpty { return text }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return ""
    }

    static func testSend(_ path: String) async {
        let model = QuickTransferSendModel()
        model.skipOwner()
        await model.start()
        for _ in 0..<20 where model.phase == .starting { try? await Task.sleep(for: .milliseconds(100)) }
        let way: QuickTransferWay = turned ? .scan : .show
        if model.way != way { model.choose(way); try? await Task.sleep(for: .seconds(2)) }
        if turned { DebugLog.write("transfer test: code read \(model.scanned(await code(at: path)))") } else { try? model.ticket?.text.write(toFile: path, atomically: true, encoding: .utf8) }
        for _ in 0..<240 {
            if case .asking(let device, let code) = model.phase { DebugLog.write("transfer test: \(device) \(code)"); model.allow() }
            if case .sent = model.phase { break }
            if case .failed = model.phase { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        DebugLog.write("transfer test: sender \(model.phase)")
    }

    static func testReceive(_ path: String) async {
        let model = QuickTransferReceiveModel()
        await model.start()
        let way: QuickTransferWay = turned ? .show : .scan
        if model.way != way { model.choose(way); try? await Task.sleep(for: .seconds(2)) }
        if turned { try? model.ticket?.text.write(toFile: path, atomically: true, encoding: .utf8) } else { DebugLog.write("transfer test: code read \(model.scanned(await code(at: path)))") }
        var told = ""
        for _ in 0..<240 {
            if case .confirming(let code) = model.phase, code != told { told = code; DebugLog.write("transfer test: receiver shows \(code)") }
            if case .received = model.phase { break }
            if case .failed = model.phase { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        DebugLog.write("transfer test: receiver \(model.phase)")
    }
}
#endif

/// Which settings go along, and how two devices' values become one.
enum TransferSettings {
    /// What belongs to one device: its push tokens and registrations, what it has shown already, where it was
    /// left, the ids its own database gave to letters, and what the system keeps among the app's settings.
    private static let staying: Set<String> = [
        "pushDeviceToken", "pushRegistered", "liveInstallID", "liveStartToken", "liveMailStartToken", "liveSentDigest",
        "islandEventsOpened", "islandEventsDismissed", "islandRemindersTold", "islandLocalRings", "islandTogether", "calendarSharedChecked", "calendarSharedIDs",
        "mailInvitationsSeen", "mailInvitationsSeen2", "pendingDeletes", "droppedInvitations", "urgentAlarms", "eventSnoozes",
        "mailSelection", "mailTabSelection", "lastTab", "lastOpenedMessage", "calendarPlace", "settingsTab", KeptPlace.key, MailPlaces.placesKey, "desktopSection", "rowFilter",
        "reminders", "mailEventLinks", "dismissedMailEvents", "eventTitles", "myCardContactID",
        "pendingTicks", "islandRingsAnswered", "islandRecalled", "installedVersion", "notesAgreed", DeviceSync.idKey, DeviceSync.pairedKey, ICloudSync.shelfKey, ICloudSync.shelfDatesKey,
        // Whether Apple's own data may be read, and what is copied from there: every device is asked for itself.
        "calendarUseSystem", "remindersUseSystem", "remindersHiddenSystem", "contactsUseSystem", "contactsCopyFrom", "contactsCopyTo",
        // A folder of this Mac.
        "calendarShareFolder", "calendarShareFiles", "notesTakenFromMac", "lastBackup",
    ]
    private static let stayingPrefixes = ["NS", "Apple", "com.apple", "AK", "PK", "IN", "WebKit", "METAL", "debug", "iCloud", "keychainResigned", "badge|"]

    static func travels(_ key: String) -> Bool {
        !staying.contains(key) && !stayingPrefixes.contains { key.hasPrefix($0) }
    }

    /// The other device's mailbox ids, wherever they stand, become this one's.
    static func renamed(_ s: String, _ ids: [String: String]) -> String {
        ids.reduce(s) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
    }

    static func renamed(_ value: Any, _ ids: [String: String]) -> Any {
        switch value {
        case let s as String: return renamed(s, ids)
        case let list as [Any]: return list.map { renamed($0, ids) }
        case let map as [String: Any]:
            return Dictionary(map.map { (renamed($0.key, ids), renamed($0.value, ids)) }, uniquingKeysWith: { $1 })
        case let data as Data:
            guard let text = String(data: data, encoding: .utf8) else { return data }
            return Data(renamed(text, ids).utf8)
        default: return value
        }
    }

    /// Maps and lists are joined, what came first; anything else takes the value that came.
    static func joined(_ mine: Any?, _ came: Any) -> Any {
        switch (mine, came) {
        case let (mine as [String: Any], came as [String: Any]):
            return mine.merging(came) { joined($0, $1) }
        case let (mine as [Any], came as [Any]):
            // Two numbers are a place or a colour, not a list to add to.
            if came.contains(where: { $0 is NSNumber }) { return came }
            let ids = Set(came.compactMap(identity))
            return came + mine.filter { item in
                if let id = identity(item) { return !ids.contains(id) }
                return !came.contains { ($0 as? NSObject)?.isEqual(item) == true }
            }
        case let (mine as Data, came as Data):
            guard let a = try? JSONSerialization.jsonObject(with: mine), let b = try? JSONSerialization.jsonObject(with: came),
                  JSONSerialization.isValidJSONObject(b), let both = try? JSONSerialization.data(withJSONObject: joined(a, b)) else { return came }
            return both
        default: return came
        }
    }

    private static func identity(_ item: Any) -> String? { (item as? [String: Any])?["id"] as? String }
}
