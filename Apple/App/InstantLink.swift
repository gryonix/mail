import CryptoKit
import Foundation
import Network
import Security

/// The person's iPhone, iPad and Mac talk to each other directly while the app is open on them and they are near
/// (the same network, or Wi-Fi from device to device): a change is there at once, long before iCloud or the mail
/// server passes it on. It carries the very same files as iCloud, by the same names, and they
/// are put in by the same rules, so nothing can come twice; without it everything goes the usual way.
///
/// Who may speak here stands in the person's own iCloud: every device writes its public key into its line there
/// (`DeviceSync`) and talks only to devices whose key it finds there and that are switched on. The keys of a
/// conversation are agreed anew each time (X-Wing: ML-KEM-768 with X25519) and signed (ML-DSA-65); everything is
/// sealed with AES-256-GCM. No server of anybody's is needed or used.
@MainActor @Observable
final class InstantLink {
    static let shared = InstantLink()

    enum Message: Codable {
        /// Files of `OwnCloud` and of `NotesCloud`.
        case own([String: Data])
        case notes([String: Data])
        case noteFile(name: String, data: Data)
        /// Settings that changed, as a property list.
        case settings(Data)
        case letter(Letter)
        /// Folders of a mailbox (by its address) the server has something new in.
        case folders(String, [String])
        case event(Event)
        case eventGone(EventGone)
        /// The calendars, or the reminders, of a mailbox changed on the server.
        case calendars(String)
        case reminders(String)
        /// Said when two devices meet: what each has, and when it was changed. The other asks for what is newer.
        case index(own: [String: Date], notes: [String: Date])
        case want(own: [String], notes: [String])
        /// Settings with the times of their changes, without iCloud.
        case dated(Data)
        /// The keys of what lies in iCloud; only between devices connected by QR code.
        case keys([CloudSeal.Key])
        /// Whether the one who says it has iCloud: what it has not, the others pass on to it.
        case cloudy(Bool)
        /// What it is called and which system it runs now. An older version of the app does not know this one and leaves it.
        case about(name: String, system: String)
    }

    /// What the QR code says: who shows it, the print of its key, and a secret for this one time.
    private struct Ticket: Codable { var id, name: String; var print, secret: Data }
    private struct Pairing { var secret: Data; var expected: Ticket? }
    private static let mark = "gryonixmail-link:1:"
    @ObservationIgnored private var pairing: Pairing?
    /// The device that was just connected by QR code.
    private(set) var joined: String?

    /// A letter that was read, flagged or put away. A mailbox has another id on every device, an Exchange letter another number.
    struct Letter: Codable {
        var account, mailbox: String
        var uid: UInt32
        var messageID: String
        var seen: Bool?
        var flagged: Bool?
        var gone: Bool?
    }

    /// An event as it was just written here; the server has not answered yet.
    struct Event: Codable {
        var id: UUID
        var account, calendar: String
        /// The event it takes the place of, and the version that was changed.
        var href, etag: String
        var title, location: String
        var start, end: Date
        var allDay: Bool
        /// The server refused it.
        var failed = false
    }

    struct EventGone: Codable {
        var account: String
        var item: PendingDeletes.Item
    }

    /// The devices it is connected to now.
    private(set) var near: Set<String> = []

    @ObservationIgnored private var peers: [String: Peer] = [:]
    @ObservationIgnored private var trying: Set<String> = []
    @ObservationIgnored private var found: [String: NWEndpoint] = [:]
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var active = false
    /// The letters that were read or put away in the last minutes, for a device whose app is opened just after. Nothing
    /// else is said twice: old versions of a note or an event, told again, became copies. What is
    /// missing is found by comparing (`index`).
    @ObservationIgnored private var recent: [(at: Date, data: Data)] = []
    /// Since when a device has heard nothing.
    @ObservationIgnored private var heard: [String: Date] = [:]
    private static let service = "_gryonixmail._tcp"

    private init() {}

    // MARK: On and off

    /// The app is on screen (on the Mac: open), or a switch was touched.
    func look(active now: Bool? = nil) {
        // Its keys withstand a quantum computer, and only iOS 26 has them. Nothing weaker is spoken instead: iCloud is left.
        guard Newer.system else { return }
        if let now { active = now }
        let on = active && (pairing != nil || ICloudSync.active && !DeviceSync.shared.trusted.isEmpty)
        if on { start(); connect() } else { stop() }
        // Switched off, or taken from the list.
        for (id, p) in peers where DeviceSync.shared.trusted[id] == nil { p.link.close(); lost(id, p) }
    }

    private func start() {
        #if DEBUG
        if let port = LinkTest.port {
            guard listener == nil else { return }
            // Two copies on one Mac, by its own address alone: no Bonjour, so nobody is asked for the network.
            let own = NWParameters.tcp
            own.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
            if LinkTest.shows, let l = try? NWListener(using: own) {
                l.newConnectionHandler = { c in Task { @MainActor in await InstantLink.shared.meet(c, calling: nil) } }
                l.start(queue: .main)
                listener = l
            } else if let id = LinkTest.peer ?? pairing?.expected?.id ?? DeviceSync.paired.first?.id { found = [id: .hostPort(host: "127.0.0.1", port: port)] }
            return
        }
        #endif
        if listener == nil, let l = try? NWListener(using: Self.parameters) {
            l.service = NWListener.Service(name: DeviceSync.shared.mine, type: Self.service)
            l.newConnectionHandler = { c in Task { @MainActor in await InstantLink.shared.meet(c, calling: nil) } }
            l.stateUpdateHandler = { s in if case .failed = s { Task { @MainActor in InstantLink.shared.again() } } }
            l.start(queue: .main)
            listener = l
        }
        if browser == nil {
            let b = NWBrowser(for: .bonjour(type: Self.service, domain: nil), using: Self.parameters)
            b.browseResultsChangedHandler = { results, _ in
                let there = results.compactMap { r -> (String, NWEndpoint)? in
                    guard case .service(let name, _, _, _) = r.endpoint else { return nil }
                    return (name, r.endpoint)
                }
                Task { @MainActor in
                    InstantLink.shared.found = Dictionary(there) { a, _ in a }
                    InstantLink.shared.connect()
                }
            }
            b.stateUpdateHandler = { s in if case .failed = s { Task { @MainActor in InstantLink.shared.again() } } }
            b.start(queue: .main)
            browser = b
        }
    }

    private func stop() {
        listener?.cancel(); listener = nil
        browser?.cancel(); browser = nil
        found = [:]
        for (id, p) in peers { p.link.close(); lost(id, p) }
    }

    private func again() {
        listener?.cancel(); listener = nil
        browser?.cancel(); browser = nil
        Task {
            try? await Task.sleep(for: .seconds(5))
            look()
        }
    }

    private static var parameters: NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let p = NWParameters(tls: nil, tcp: tcp)
        p.includePeerToPeer = true
        return p
    }

    /// One of the two calls: the one whose name comes first.
    private func connect() {
        for (id, endpoint) in found where peers[id] == nil && !trying.contains(id)
            && (pairing?.expected?.id == id || pairing == nil && id > DeviceSync.shared.mine && DeviceSync.shared.trusted[id] != nil) {
            trying.insert(id)
            Task {
                await meet(NWConnection(to: endpoint, using: Self.parameters), calling: id)
                trying.remove(id)
                guard peers[id] == nil, active else { return }
                try? await Task.sleep(for: .seconds(4))
                connect()
            }
        }
    }

    // MARK: By QR code

    /// This device shows a code; whoever reads it may speak to it from then on.
    func offer() -> String {
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        pairing = Pairing(secret: secret)
        joined = nil
        look()
        let t = Ticket(id: DeviceSync.shared.mine, name: String(DeviceSync.name.prefix(40)), print: Self.print(LinkKey.shown), secret: secret)
        return Self.mark + ((try? JSONEncoder().encode(t)) ?? Data()).base64EncodedString()
    }

    /// False when it is no such code.
    func scanned(_ text: String) -> Bool {
        guard text.hasPrefix(Self.mark), let data = Data(base64Encoded: String(text.dropFirst(Self.mark.count))),
              let t = try? JSONDecoder().decode(Ticket.self, from: data), t.id != DeviceSync.shared.mine, t.secret.count == 32 else { return false }
        joined = nil
        // Known already, through iCloud.
        peers[t.id]?.link.close()
        pairing = Pairing(secret: t.secret, expected: t)
        look()
        return true
    }

    func endPairing() {
        pairing = nil
        joined = nil
        look()
    }

    private static func print(_ key: Data) -> Data { Data(SHA256.hash(data: key)) }

    // MARK: Who is there

    private final class Peer {
        let link: QuickTransferTCPLink
        var seal: HPKE.Sender, open: HPKE.Recipient
        /// One after the other: the seals are numbered.
        var queue: Task<Void, Never>?
        /// It has iCloud. An older version of the app does not say.
        var cloudy = true
        init(_ link: QuickTransferTCPLink, _ seal: HPKE.Sender, _ open: HPKE.Recipient) { (self.link, self.seal, self.open) = (link, seal, open) }
    }

    private struct Hello: Codable { var version = 1; var id: String; var key: Data; var nonce: Data; var pair: Introduction? }
    /// Only while a QR code is shown or was read.
    private struct Introduction: Codable { var key: Data; var name, system: String }
    private struct Proof: Codable { var wrapped: Data; var signature: Data; var secret: Data? }

    @available(iOS 26.0, *)
    private static let suite = HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256

    private func meet(_ connection: NWConnection, calling: String?) async {
        guard #available(iOS 26.0, *) else { return connection.cancel() }
        let link = QuickTransferTCPLink(connection: connection)
        do {
            try await link.start(timeout: 6)
            // Somebody who connects and says nothing is not waited for.
            let late = Task { try await Task.sleep(for: .seconds(8)); link.close() }
            defer { late.cancel() }
            let once = try XWingMLKEM768X25519.PrivateKey()
            let pairing = pairing
            let mine = try JSONEncoder().encode(Hello(id: DeviceSync.shared.mine, key: once.publicKey.rawRepresentation, nonce: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) },
                                                      pair: pairing.map { _ in Introduction(key: LinkKey.shown, name: DeviceSync.name, system: DeviceSync.system) }))
            try await link.send(mine)
            let theirs = try await link.receive()
            let hello = try JSONDecoder().decode(Hello.self, from: theirs)
            guard hello.id != DeviceSync.shared.mine, calling == nil || calling == hello.id else { throw QuickTransferError.closed }
            // New: it has to know the secret of the code, and to be the one that showed it.
            var new: (Pairing, Introduction)?
            if let p = pairing, let who = hello.pair {
                if let e = p.expected { guard e.id == hello.id, e.print == Self.print(who.key) else { throw QuickTransferError.closed } }
                new = (p, who)
            }
            guard let trusted = new?.1.key ?? DeviceSync.shared.trusted[hello.id] else { throw QuickTransferError.closed }
            let info = Data("gryonixmail link 1".utf8)
            let seal = try HPKE.Sender(recipientKey: XWingMLKEM768X25519.PublicKey(rawRepresentation: hello.key), ciphersuite: Self.suite, info: info)
            // Signed: both greetings and the key wrapped for this one conversation, in the order of who speaks.
            func said(_ a: Data, _ b: Data, _ wrapped: Data) -> Data { Data(SHA256.hash(data: a)) + Data(SHA256.hash(data: b)) + wrapped }
            let ours = said(mine, theirs, seal.encapsulatedKey)
            let proof = Proof(wrapped: seal.encapsulatedKey, signature: try LinkKey.mine.signature(for: ours, context: info),
                              secret: new.map { Data(HMAC<SHA256>.authenticationCode(for: ours, using: SymmetricKey(data: $0.0.secret))) })
            try await link.send(JSONEncoder().encode(proof))
            let answer = try JSONDecoder().decode(Proof.self, from: await link.receive())
            guard try MLDSA65.PublicKey(rawRepresentation: trusted).isValidSignature(answer.signature, for: said(theirs, mine, answer.wrapped), context: info) else {
                DebugLog.write("link: a wrong signature")
                throw QuickTransferError.closed
            }
            if let (p, who) = new {
                guard let secret = answer.secret, self.pairing?.secret == p.secret,
                      HMAC<SHA256>.isValidAuthenticationCode(secret, authenticating: said(theirs, mine, answer.wrapped), using: SymmetricKey(data: p.secret)) else {
                    DebugLog.write("link: not the secret of the code")
                    throw QuickTransferError.closed
                }
                self.pairing = nil
                DeviceSync.shared.pair(.init(id: hello.id, name: String(who.name.prefix(60)), system: String(who.system.prefix(40)), key: who.key))
                joined = String(who.name.prefix(60))
            }
            let open = try HPKE.Recipient(privateKey: once, ciphersuite: Self.suite, info: info, encapsulatedKey: answer.wrapped)
            peers[hello.id]?.link.close()
            let peer = Peer(link, seal, open)
            peers[hello.id] = peer
            near = Set(peers.keys)
            DebugLog.write("link: connected, \(near.count) near")
            for old in recent where old.at > max(heard[hello.id] ?? .distantPast, .now.addingTimeInterval(-600)) { put(old.data, to: peer) }
            Task { await listen(hello.id, peer) }
            Task { await greet(hello.id, peer) }
        } catch { link.close() }
    }

    private func listen(_ id: String, _ peer: Peer) async {
        do {
            while true {
                let sealed = try await peer.link.receive()
                let plain = try peer.open.open(sealed)
                // A newer version of the app may say what this one does not know.
                if let m = await Task.detached(priority: .userInitiated, operation: { try? PropertyListDecoder().decode(Message.self, from: plain) }).value { take(m, id, peer) }
            }
        } catch {
            peer.link.close()
            lost(id, peer)
        }
    }

    private func lost(_ id: String, _ peer: Peer) {
        guard peers[id] === peer else { return }
        peers[id] = nil
        heard[id] = .now
        near = Set(peers.keys)
        DebugLog.write("link: gone, \(near.count) near")
        if active, listener != nil { Task { try? await Task.sleep(for: .seconds(2)); connect() } }
    }

    // MARK: Saying

    func say(_ message: Message) {
        guard ICloudSync.active, !DeviceSync.shared.trusted.isEmpty else { return }
        var again = false
        switch message {
        case .letter, .folders: again = true
        default: if peers.isEmpty { return }
        }
        guard let data = try? PropertyListEncoder().encode(message), data.count < QuickTransferFrames.maximum - 1024 else { return }
        if again {
            recent.append((.now, data))
            recent.removeAll { $0.at < .now.addingTimeInterval(-600) }
            if recent.count > 200 { recent.removeFirst(recent.count - 200) }
        }
        for p in peers.values { put(data, to: p) }
    }

    /// Changed here: to everybody.
    func say(own files: [String: Data]) { for p in peers.values { give(files, p) { .own($0) } } }
    func say(notes files: [String: Data]) { for p in peers.values { give(files, p) { .notes($0) } } }

    /// Not changed here, only passed on: `from` a device near, or iCloud. Whoever has iCloud gets it from there, unless
    /// the one it is from has none.
    private func others(than from: String?) -> [Peer] {
        let cloudy = from.map { peers[$0]?.cloudy ?? true } ?? true
        return peers.filter { $0.key != from && !($0.value.cloudy && cloudy) }.map(\.value)
    }
    func say(own files: [String: Data], from: String?) { for p in others(than: from) { give(files, p) { .own($0) } } }
    func say(notes files: [String: Data], from: String?) { for p in others(than: from) { give(files, p) { .notes($0) } } }
    func say(noteFile name: String, _ data: Data, from: String?) { for p in others(than: from) { tell(.noteFile(name: name, data: data), p) } }
    func passOn(settings data: Data) { for p in others(than: nil) { tell(.settings(data), p) } }

    /// Many at once, in parts the line takes.
    private func give(_ files: [String: Data], _ peer: Peer, _ make: ([String: Data]) -> Message) {
        var part: [String: Data] = [:], size = 0
        for (name, data) in files {
            if !part.isEmpty, size + data.count > 1 << 20 || part.count >= 500 { tell(make(part), peer); part = [:]; size = 0 }
            part[name] = data
            size += data.count
        }
        if !part.isEmpty { tell(make(part), peer) }
    }

    func sayCloudy() { for p in peers.values { tell(.cloudy(ICloudSync.cloud), p) } }

    private func tell(_ message: Message, _ peer: Peer) {
        if let data = try? PropertyListEncoder().encode(message), data.count < QuickTransferFrames.maximum - 1024 { put(data, to: peer) }
    }

    /// What was changed while they were apart is made up for.
    private func greet(_ id: String, _ peer: Peer) async {
        tell(.cloudy(ICloudSync.cloud), peer)
        tell(.about(name: DeviceSync.name, system: DeviceSync.system), peer)
        if DeviceSync.byCode(id), !CloudSeal.shared.keys.isEmpty { tell(.keys(CloudSeal.shared.keys), peer) }
        tell(.index(own: await OwnCloud.shared.index(), notes: NotesCloud.shared.index()), peer)
        if let data = ICloudSync.dated() { tell(.dated(data), peer) }
    }

    /// Who stands in the list only because iCloud says so gets none: iCloud is whom the keys are kept from.
    func sayKeys() {
        let keys = CloudSeal.shared.keys
        for (id, p) in peers where DeviceSync.byCode(id) && !keys.isEmpty { tell(.keys(keys), p) }
    }

    private func answer(own: [String], notes: [String], _ peer: Peer) async {
        give(await OwnCloud.shared.files(own), peer) { .own($0) }
        let n = NotesCloud.shared.files(notes)
        give(n.files, peer) { .notes($0) }
        let disk = NotesStore.shared.disk
        for name in n.pictures { if let data = await Task.detached(operation: { try? Data(contentsOf: disk.picture(name)) }).value { tell(.noteFile(name: name, data: data), peer) } }
    }

    private func put(_ data: Data, to peer: Peer) {
        let before = peer.queue
        peer.queue = Task {
            await before?.value
            guard let sealed = try? peer.seal.seal(data) else { return }
            do { try await peer.link.send(sealed) } catch { peer.link.close() }
        }
    }

    // MARK: Hearing

    private func take(_ message: Message, _ id: String, _ peer: Peer) {
        func fine(_ name: String) -> Bool { !name.contains("/") && !name.hasPrefix(".") }
        func account(_ address: String) -> String? { MailStore.shared.allAccounts.first { $0.email.caseInsensitiveCompare(address) == .orderedSame }?.id }
        switch message {
        case .own(let files): OwnCloud.shared.came(files.filter { fine($0.key) }, from: id, cloudy: peer.cloudy)
        case .notes(let files): NotesCloud.shared.came(files.filter { fine($0.key) }, from: id, cloudy: peer.cloudy)
        case .noteFile(let name, let data): if fine(name) { NotesCloud.shared.came(file: name, data, from: id) }
        case .settings(let data): ICloudSync.came(data)
        case .dated(let data): ICloudSync.came(dated: data)
        case .cloudy(let on): peer.cloudy = on
        case .about(let name, let system): DeviceSync.shared.told(id, name: String(name.prefix(60)), system: String(system.prefix(40)))
        case .keys(let keys): if DeviceSync.byCode(id) { CloudSeal.shared.came(keys) }
        case .index(let own, let notes):
            let a = OwnCloud.shared.wanted(own, of: id), b = NotesCloud.shared.wanted(notes)
            if !a.isEmpty || !b.isEmpty { tell(.want(own: a, notes: b), peer) }
        case .want(let own, let notes): Task { await answer(own: own, notes: notes, peer) }
        case .letter(let l): if let id = account(l.account) { MailStore.shared.came(l, id) }
        case .folders(let address, let names): if let id = account(address) { Task { await MailStore.shared.came(folders: names, of: id) } }
        case .event(let e): if let id = account(e.account) { CalendarStore.shared.came(e, id) }
        case .eventGone(let g):
            guard let id = account(g.account) else { return }
            var item = g.item
            item.account = id
            PendingDeletes.shared.came(item)
        case .calendars(let address): if account(address) != nil { CalendarStore.shared.noteChanged() }
        case .reminders(let address): if account(address) != nil { Task { await RemindersStore.shared.reload() } }
        }
    }
}

/// This device's own key for signing, in its keychain; its public half stands in the device's line in iCloud.
@MainActor
enum LinkKey {
    /// The public half; empty on a system without such keys, and then no device speaks to this one directly.
    static var shown: Data { if #available(iOS 26.0, *) { mine.publicKey.rawRepresentation } else { Data() } }

    @available(iOS 26.0, *)
    static let mine: MLDSA65.PrivateKey = {
        #if DEBUG
        if LinkTest.port != nil { return LinkTest.key(DeviceSync.shared.mine) }
        #endif
        let place: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.skaymer.gryonixmail.link", kSecAttrAccount: "sign", kSecUseDataProtectionKeychain: true]
        var item: CFTypeRef?
        if SecItemCopyMatching(place.merging([kSecReturnData: true]) { $1 } as CFDictionary, &item) == errSecSuccess, let seed = item as? Data,
           let key = try? MLDSA65.PrivateKey(seedRepresentation: seed, publicKey: nil) { return key }
        // A device without the hardware for it does not run this system.
        let key = try! MLDSA65.PrivateKey()
        SecItemDelete(place as CFDictionary)
        SecItemAdd(place.merging([kSecValueData: key.seedRepresentation, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 } as CFDictionary, nil)
        return key
    }()
}

#if DEBUG
/// `-syncDeviceID a -gmLinkPeer b -gmLinkPort 47811 -iCloudSync YES`, and the same the other way round in a second
/// copy: the two are joined without iCloud, with keys made from their names. `-gmLinkSay YES` writes an event and a note there.
@MainActor
enum LinkTest {
    static var peer: String? { UserDefaults.standard.string(forKey: "gmLinkPeer") }
    static var port: NWEndpoint.Port? { UserDefaults.standard.integer(forKey: "gmLinkPort") > 0 ? NWEndpoint.Port(rawValue: UInt16(UserDefaults.standard.integer(forKey: "gmLinkPort"))) : nil }
    /// `-gmLinkShow YES` shows the code (printed), `-gmLinkTicket <text>` reads it: connected as by hand, without iCloud.
    static var shows: Bool { UserDefaults.standard.bool(forKey: "gmLinkShow") || UserDefaults.standard.bool(forKey: "gmLinkListen") || peer.map { DeviceSync.shared.mine > $0 } ?? false }
    @available(iOS 26.0, *)
    static func key(_ name: String) -> MLDSA65.PrivateKey { try! MLDSA65.PrivateKey(seedRepresentation: Data(SHA256.hash(data: Data(name.utf8))), publicKey: nil) }

    static func here() -> [String] {
        let e = MailStore.shared.engine
        return ((try? e.ownLists().filter { !$0.todos }.flatMap { try e.ownFiles(list: $0.id) }) ?? []).compactMap { $0.ics.components(separatedBy: "SUMMARY:").last.map { String($0.prefix(11)) } }.filter { $0.hasPrefix("Link") }
    }

    static func put(_ id: String, _ title: String) {
        let e = MailStore.shared.engine
        guard let list = try? e.ownLists().first(where: { !$0.todos }) else { return }
        _ = try? e.ownPutFile(file: OwnFile(list: list.id, href: id + ".ics", ics: "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:\(id)\r\nDTSTAMP:20261228T100000Z\r\nDTSTART:20261228T120000Z\r\nDTEND:20261228T130000Z\r\nSUMMARY:\(title)\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"))
        CalendarStore.shared.noteChanged()
    }

    static func run() async {
        guard port != nil else { return }
        InstantLink.shared.look(active: true)
        let many = UserDefaults.standard.integer(forKey: "gmLinkMany")
        if many > 0, let list = try? MailStore.shared.engine.ownLists().first(where: { !$0.todos }) {
            let all = (0..<many).map { n in OwnChange(list: list.id, href: "local/many\(n).ics", was: nil, now: "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:many\(n)\r\nDTSTAMP:20261228T100000Z\r\nDTSTART:202612\(10 + n % 20)T120000Z\r\nDTEND:202612\(10 + n % 20)T130000Z\r\nSUMMARY:Many \(n)\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n") }
            _ = try? MailStore.shared.engine.ownChange(all: all)
        }
        // How long the app stood still, at the most.
        Task { @MainActor in
            var last = ContinuousClock.now, worst = Duration.zero
            for n in 1...6000 {
                try? await Task.sleep(for: .milliseconds(5))
                let now = ContinuousClock.now
                worst = max(worst, now - last - .milliseconds(5)); last = now
                if n % 400 == 0 { DebugLog.write("LINKTEST stood still \(worst.formatted(.units(allowed: [.milliseconds]))), \((try? MailStore.shared.engine.ownLists().filter { !$0.todos }.reduce(0) { try $0 + MailStore.shared.engine.ownFiles(list: $1.id).count }) ?? -1) events"); worst = .zero; last = .now }
            }
        }
        if UserDefaults.standard.bool(forKey: "gmLinkEarly") { try? await Task.sleep(for: .seconds(2)); put("early\(Int(Date.now.timeIntervalSince1970))", "Link early") }
        if UserDefaults.standard.bool(forKey: "gmLinkShow") { print("TICKET \(InstantLink.shared.offer())"); fflush(stdout) }
        if let t = UserDefaults.standard.string(forKey: "gmLinkTicket") { DebugLog.write("LINKTEST read \(InstantLink.shared.scanned(t))") }
        for _ in 0..<100 where InstantLink.shared.near.isEmpty { try? await Task.sleep(for: .milliseconds(200)) }
        DebugLog.write("LINKTEST near \(InstantLink.shared.near.count)")
        DebugLog.write("LINKTEST joined \(InstantLink.shared.joined != nil), iCloud \(ICloudSync.enabled), paired \(DeviceSync.paired.count)")
        if !UserDefaults.standard.bool(forKey: "gmLinkSay") { try? await Task.sleep(for: .seconds(3)); DebugLog.write("LINKTEST has \(here())") }
        guard UserDefaults.standard.bool(forKey: "gmLinkSay") else { return }
        try? await Task.sleep(for: .seconds(4))
        let engine = MailStore.shared.engine, id = UUID().uuidString
        guard let list = try? engine.ownLists().first(where: { !$0.todos }) else { return DebugLog.write("LINKTEST no calendar") }
        let ics = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:\(id)\r\nDTSTAMP:20261228T100000Z\r\nDTSTART:20261228T100000Z\r\nDTEND:20261228T110000Z\r\nSUMMARY:Link test\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        for turn in 1...3 {
            DebugLog.write("LINKTEST say \(turn) \(Int(Date.now.timeIntervalSince1970 * 1000))")
            _ = try? engine.ownPutFile(file: OwnFile(list: list.id, href: id + ".ics", ics: ics.replacingOccurrences(of: "Link test", with: "Link test \(turn)")))
            CalendarStore.shared.noteChanged()
            try? await Task.sleep(for: .seconds(2))
        }
        DebugLog.write("LINKTEST gone \(Int(Date.now.timeIntervalSince1970 * 1000))")
        try? engine.ownDropFile(list: list.id, href: id + ".ics")
        CalendarStore.shared.noteChanged()
    }
}
#endif
