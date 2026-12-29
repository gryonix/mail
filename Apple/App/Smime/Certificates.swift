import Foundation
import Security

/// A certificate as the app talks of it.
struct MailCertificate: Identifiable, Hashable, @unchecked Sendable {
    let certificate: SecCertificate
    /// SHA-256 over all of it: what tells it from any other.
    let id: String
    let name: String
    let addresses: [String]
    let issuer: String
    let from: Date?
    let until: Date?
    private let usage: UInt8?

    init(_ c: SecCertificate) {
        certificate = c
        let der = SecCertificateCopyData(c) as Data
        id = Hashing.sha256(der)
        var list: CFArray?
        SecCertificateCopyEmailAddresses(c, &list)
        var seen: Set<String> = []
        addresses = (list as? [String] ?? []).map { $0.lowercased() }.filter { seen.insert($0).inserted }
        let summary = SecCertificateCopySubjectSummary(c) as String? ?? ""
        let facts = Self.facts(der)
        name = summary.isEmpty ? addresses.first ?? "" : summary
        issuer = facts.issuer
        (from, until, usage) = (facts.from, facts.until, facts.usage)
    }

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }

    func isValid(at date: Date = .now) -> Bool { (from ?? .distantPast) <= date && date <= (until ?? .distantFuture) }
    /// Some people have one certificate to sign with and another to be written to.
    var canSign: Bool { usage.map { $0 & 0xC0 != 0 } ?? true }
    var canReceive: Bool { usage.map { $0 & 0x28 != 0 } ?? true }
    func belongs(to address: String) -> Bool { addresses.contains(address.lowercased()) }

    private static func facts(_ der: Data) -> (issuer: String, from: Date?, until: Date?, usage: UInt8?) {
        guard let top = try? DER.read(der).children().first, var parts = try? top.children() else { return ("", nil, nil, nil) }
        if parts.first?.tag == 0xA0 { parts.removeFirst() }
        guard parts.count >= 6 else { return ("", nil, nil, nil) }
        // The common name, or else the organisation.
        var names: [String: String] = [:]
        for set in (try? parts[2].children()) ?? [] {
            for pair in (try? set.children()) ?? [] {
                guard let c = try? pair.children(), c.count == 2, let oid = c[0].oid else { continue }
                names[oid] = String(data: c[1].body, encoding: c[1].tag == 0x1E ? .utf16BigEndian : .utf8)
            }
        }
        let times = (try? parts[3].children()) ?? []
        var usage: UInt8?
        if let list = try? parts.first(where: { $0.tag == 0xA3 })?.children().first?.children() {
            for e in list {
                guard let c = try? e.children(), c.first?.oid == "2.5.29.15", let value = c.last, let bits = try? DER.read(value.body), bits.body.count > 1 else { continue }
                usage = bits.body[bits.body.startIndex + 1]
            }
        }
        return (names["2.5.4.3"] ?? names["2.5.4.10"] ?? "", times.first?.date, times.last?.date, usage)
    }
}

/// One of the person's own: with it letters are signed, and what is encrypted for it is opened.
struct OwnCertificate: Identifiable, @unchecked Sendable {
    let face: MailCertificate
    let key: SecKey
    let chain: [SecCertificate]
    var id: String { face.id }
}

enum Hashing {
    static func sha256(_ d: Data) -> String { CMS.digest(d).map { String(format: "%02x", $0) }.joined() }
}

/// The certificates: the person's own, in the keychain, and those of the people who sent signed letters.
@MainActor @Observable
final class Certificates {
    static let shared = Certificates()

    private(set) var own: [OwnCertificate] = []
    /// Of others, by address: the newest that was seen on a letter of theirs.
    private(set) var people: [String: MailCertificate] = [:]
    /// Trusted by the person, where no authority the system knows vouches.
    private(set) var trusted: Set<String> = []
    /// What the opened letters turned out to be, by `MessageHeader.key`.
    var seals: [String: LetterSeal] = [:]
    /// Goes up when a letter that was shut may open now, or what was in doubt is trusted.
    private(set) var changes = 0

    private struct Saved: Codable { var people: [String: Data] = [:]; var trusted: [String] = [] }
    private static var file: URL { SharedEngine.folder.appending(path: "certificates.json") }

    private init() {
        for bundle in CertificateVault.all() { if let c = try? Self.open(bundle.file, password: bundle.password) { own.append(c) } }
        guard let data = try? Data(contentsOf: Self.file), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        trusted = Set(saved.trusted)
        people = saved.people.compactMapValues { SecCertificateCreateWithData(nil, $0 as CFData).map(MailCertificate.init) }
    }

    private func save() {
        let saved = Saved(people: people.mapValues { SecCertificateCopyData($0.certificate) as Data }, trusted: trusted.sorted())
        try? JSONEncoder().encode(saved).write(to: Self.file, options: .atomic)
    }

    // MARK: Mine

    enum ImportProblem: Error { case password, unreadable, noMail }

    /// Opens a certificate file (.p12); its key stays in memory.
    nonisolated static func open(_ file: Data, password: String) throws -> OwnCertificate {
        var options: [String: Any] = [kSecImportExportPassphrase as String: password]
        #if os(macOS)
        // Else the Mac puts it into the login keychain and asks for that one's password.
        options[kSecImportToMemoryOnly as String] = true
        #endif
        var items: CFArray?
        let status = SecPKCS12Import(file as CFData, options as CFDictionary, &items)
        if status == errSecAuthFailed || status == errSecPkcs12VerifyFailure { throw ImportProblem.password }
        guard status == errSecSuccess, let first = (items as? [[String: Any]])?.first, let any = first[kSecImportItemIdentity as String] else { throw ImportProblem.unreadable }
        let identity = any as! SecIdentity
        var certificate: SecCertificate?, key: SecKey?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let certificate, let key else { throw ImportProblem.unreadable }
        let face = MailCertificate(certificate)
        guard !face.addresses.isEmpty else { throw ImportProblem.noMail }
        return OwnCertificate(face: face, key: key, chain: first[kSecImportItemCertChain as String] as? [SecCertificate] ?? [])
    }

    @discardableResult
    func add(_ file: Data, password: String) throws -> OwnCertificate {
        let c = try Self.open(file, password: password)
        try CertificateVault.keep(file, password: password, id: c.id)
        own.removeAll { $0.id == c.id }
        own.append(c)
        lookAgain()
        return c
    }

    func remove(_ id: String) {
        CertificateVault.drop(id)
        own.removeAll { $0.id == id }
        lookAgain()
    }

    /// The one to sign with as `address`: of several the one that lasts longest.
    func mine(for address: String) -> OwnCertificate? {
        own.filter { $0.face.belongs(to: address) && $0.face.isValid() && $0.face.canSign }.max { ($0.face.until ?? .distantPast) < ($1.face.until ?? .distantPast) }
    }

    /// Everything read with the certificates is read anew.
    private func lookAgain() {
        MailStore.shared.engine.closeLetters()
        seals = [:]
        changes += 1
    }

    // MARK: Of others

    /// What to encrypt a letter to `address` with.
    func certificate(of address: String) -> MailCertificate? {
        let address = address.lowercased()
        if let c = people[address], c.isValid(), c.canReceive { return c }
        return own.first { $0.face.belongs(to: address) && $0.face.isValid() && $0.face.canReceive }?.face
    }

    /// Kept from a letter whose signature holds and is trusted. An older letter opened later changes nothing.
    func learn(_ c: MailCertificate, of address: String) {
        let address = address.lowercased()
        guard c.canReceive, people[address] != c, (people[address]?.from ?? .distantPast) <= (c.from ?? .distantPast) else { return }
        people[address] = c
        save()
    }

    func trust(_ c: MailCertificate) {
        trusted.insert(c.id)
        save()
        lookAgain()
    }

    func distrust(_ c: MailCertificate) {
        trusted.remove(c.id)
        people = people.filter { $0.value != c }
        save()
        lookAgain()
    }

    /// Whether an authority the system knows vouches for it. Nobody is asked over the network: the authority
    /// would learn that the letter was opened, and when.
    nonisolated static func isVouched(_ c: SecCertificate, chain: [SecCertificate], at date: Date) -> Bool {
        guard let policy = SecPolicyCreateWithProperties(kSecPolicyAppleSMIME, nil) else { return false }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates([c] + chain.filter { !CFEqual($0, c) } as CFArray, policy, &trust) == errSecSuccess, let trust else { return false }
        SecTrustSetNetworkFetchAllowed(trust, false)
        SecTrustSetVerifyDate(trust, date as CFDate)
        return SecTrustEvaluateWithError(trust, nil)
    }
}

/// The certificate files with their passwords, in the keychain and nowhere else.
enum CertificateVault {
    struct Item: Codable { let file: Data; let password: String }

    private static let service = "com.skaymer.gryonixmail.smime"
    #if DEBUG
    /// Tests and copies made for a look leave the person's keychain alone.
    private static var inMemory: Bool { UITest.server != nil }
    nonisolated(unsafe) private static var memory: [String: Item] = [:]
    #endif

    private static func query(_ id: String?) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        if let id { q[kSecAttrAccount as String] = id }
        return q
    }

    static func all() -> [Item] {
        #if DEBUG
        if inMemory { return Array(memory.values) }
        #endif
        var q = query(nil)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var found: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &found) == errSecSuccess, let list = found as? [[String: Any]] else { return [] }
        return list.compactMap { $0[kSecAttrAccount as String] as? String }.compactMap { id in
            var one = query(id)
            one[kSecReturnData as String] = true
            var data: CFTypeRef?
            guard SecItemCopyMatching(one as CFDictionary, &data) == errSecSuccess, let data = data as? Data else { return nil }
            return try? PropertyListDecoder().decode(Item.self, from: data)
        }
    }

    static func keep(_ file: Data, password: String, id: String) throws {
        let item = Item(file: file, password: password)
        #if DEBUG
        if inMemory { memory[id] = item; return }
        #endif
        var q = query(id)
        SecItemDelete(q as CFDictionary)
        q[kSecValueData as String] = try PropertyListEncoder().encode(item)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        q[kSecAttrLabel as String] = "gryonixMail S/MIME"
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw Keychain.KeychainError.status(status) }
    }

    static func drop(_ id: String) {
        #if DEBUG
        if inMemory { memory[id] = nil; return }
        #endif
        SecItemDelete(query(id) as CFDictionary)
    }
}
