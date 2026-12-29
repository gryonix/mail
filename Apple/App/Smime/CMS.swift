import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Signed and encrypted blocks of letters (RFC 5652), over the system's own cryptography: a key is used where it
/// lies and is never seen here.
enum CMS {
    enum Problem: Error, Equatable {
        case broken
        /// Made by something the app does not know or does not trust any more.
        case unsupported(String)
        /// Encrypted, and none of the certificates here is one it was encrypted for.
        case notForMe
        case wrongKey
    }

    enum OID {
        static let data = "1.2.840.113549.1.7.1", signed = "1.2.840.113549.1.7.2", enveloped = "1.2.840.113549.1.7.3"
        static let authEnveloped = "1.2.840.113549.1.9.16.1.23"
        static let contentType = "1.2.840.113549.1.9.3", messageDigest = "1.2.840.113549.1.9.4", signingTime = "1.2.840.113549.1.9.5"
        static let capabilities = "1.2.840.113549.1.9.15"
        static let sha1 = "1.3.14.3.2.26", sha256 = "2.16.840.1.101.3.4.2.1", sha384 = "2.16.840.1.101.3.4.2.2", sha512 = "2.16.840.1.101.3.4.2.3"
        static let rsa = "1.2.840.113549.1.1.1", oaep = "1.2.840.113549.1.1.7", pss = "1.2.840.113549.1.1.10", mgf1 = "1.2.840.113549.1.1.8"
        static let ecdsa256 = "1.2.840.10045.4.3.2", ecPublic = "1.2.840.10045.2.1"
        static let aes128 = "2.16.840.1.101.3.4.1.2", aes192 = "2.16.840.1.101.3.4.1.22", aes256 = "2.16.840.1.101.3.4.1.42", tripleDES = "1.2.840.113549.3.7"
        static let gcm128 = "2.16.840.1.101.3.4.1.6", gcm192 = "2.16.840.1.101.3.4.1.26", gcm256 = "2.16.840.1.101.3.4.1.46"
        static let wrap128 = "2.16.840.1.101.3.4.1.5", wrap192 = "2.16.840.1.101.3.4.1.25", wrap256 = "2.16.840.1.101.3.4.1.45"
        /// One-pass key agreement, by the hash it uses.
        static let agree: [String: String] = ["1.3.133.16.840.63.0.2": sha1, "1.3.132.1.11.1": sha256, "1.3.132.1.11.2": sha384, "1.3.132.1.11.3": sha512]
    }

    /// The block's kind, from its first words.
    static func kind(_ block: Data) -> String? { (try? open(block))?.0 }

    private static func open(_ block: Data) throws -> (String, DER.Node) {
        let parts = try DER.read(block).children()
        guard parts.count >= 2, let oid = parts[0].oid, let inner = try parts[1].children().first else { throw Problem.broken }
        return (oid, inner)
    }

    static func digest(_ d: Data) -> Data { Data(SHA256.hash(data: d)) }

    /// What a signed block holds, with nothing checked.
    static func content(_ block: Data) -> Data? {
        guard let (oid, body) = try? open(block), oid == OID.signed, let parts = try? body.children(), parts.count > 2, let inside = try? parts[2].children(), inside.count > 1 else { return nil }
        return try? inside[1].children().first?.octets()
    }

    // MARK: Certificates

    /// What a letter calls a certificate by.
    struct Name {
        let issuer: Data, serial: Data
        let keyID: Data?

        init?(_ certificate: SecCertificate) {
            guard let top = try? DER.read(SecCertificateCopyData(certificate) as Data).children().first, var parts = try? top.children() else { return nil }
            if parts.first?.tag == 0xA0 { parts.removeFirst() }
            guard parts.count >= 6, parts[0].tag == 0x02 else { return nil }
            serial = parts[0].body
            issuer = parts[2].all
            var id: Data?
            if let extensions = parts.first(where: { $0.tag == 0xA3 }), let list = try? extensions.children().first?.children() {
                for e in list {
                    guard let c = try? e.children(), c.first?.oid == "2.5.29.14", let value = c.last, value.tag == 0x04 else { continue }
                    id = (try? DER.read(value.body))?.body
                }
            }
            keyID = id
        }

        var identifier: Data { DER.sequence(issuer, DER.put(0x02, serial)) }

        /// Whether `node` (issuer and serial number, or a key's name) means this certificate.
        func isMeant(by node: DER.Node) -> Bool {
            if node.tag == 0x30, let c = try? node.children(), c.count == 2 { return c[0].all == issuer && c[1].body == serial }
            guard let keyID else { return false }
            // A key's name: bare, or in a sequence with a date.
            if node.tag & 0x20 != 0, let c = try? node.children() { return c.first?.body == keyID }
            return node.body == keyID
        }
    }

    // MARK: Reading a signature

    struct Signature {
        let signer: SecCertificate
        /// Every certificate that came along, for the way up to one that is trusted.
        let chain: [SecCertificate]
        let time: Date?
        /// What was signed, when it is inside the block.
        let content: Data?
    }

    /// Checks that `content` (or what the block holds itself) is what the certificate's owner signed. Whether that
    /// certificate is to be trusted is another question.
    static func verify(_ block: Data, content outside: Data?) throws -> Signature {
        let (oid, body) = try open(block)
        guard oid == OID.signed else { throw Problem.broken }
        let parts = try body.children()
        guard parts.count >= 4 else { throw Problem.broken }
        let inside = try parts[2].children()
        let type = inside.first?.oid
        let held = try inside.count > 1 ? inside[1].children().first?.octets() : nil
        guard let content = outside ?? held else { throw Problem.broken }
        let certificates = try parts.first { $0.tag == 0xA0 }?.children().compactMap { SecCertificateCreateWithData(nil, $0.all as CFData) } ?? []
        guard let signers = parts.last, signers.tag == 0x31, let first = try signers.children().first else { throw Problem.broken }

        var info = try first.children()
        guard info.count >= 5 else { throw Problem.broken }
        let named = info[1]
        guard let digest = try info[2].children().first?.oid else { throw Problem.broken }
        var attributes: DER.Node?
        if info[3].tag == 0xA0 { attributes = info.remove(at: 3) }
        guard info.count >= 5 else { throw Problem.broken }
        let how = try info[3].children(), signature = try info[4].octets()
        guard let signer = certificates.first(where: { Name($0)?.isMeant(by: named) == true }) else { throw Problem.unsupported("no certificate") }

        var signed = content, time: Date?
        if let attributes {
            var said: Data?, saidType: String?
            for a in try attributes.children() {
                let c = try a.children()
                guard c.count == 2, let value = try c[1].children().first else { continue }
                switch c[0].oid {
                case OID.messageDigest: said = value.body
                case OID.contentType: saidType = value.oid
                case OID.signingTime: time = value.date
                default: break
                }
            }
            guard let said, saidType == type, let own = hash(content, digest) else { throw Problem.unsupported(digest) }
            guard said == own else { throw Problem.wrongKey }
            // Signed as a set, whatever they are tagged as here.
            signed = DER.put(0x31, attributes.body)
        } else if type != OID.data {
            throw Problem.broken
        }
        guard let key = SecCertificateCopyKey(signer), let algorithm = try algorithm(how, digest: digest, key: key) else { throw Problem.unsupported(how.first?.oid ?? "") }
        guard SecKeyVerifySignature(key, algorithm, signed as CFData, signature as CFData, nil) else { throw Problem.wrongKey }
        return Signature(signer: signer, chain: certificates, time: time, content: held)
    }

    /// SHA-1 and MD5 are not here on purpose: a signature over them can be forged.
    private static func hash(_ d: Data, _ oid: String) -> Data? {
        switch oid {
        case OID.sha256: Data(SHA256.hash(data: d))
        case OID.sha384: Data(SHA384.hash(data: d))
        case OID.sha512: Data(SHA512.hash(data: d))
        default: nil
        }
    }

    private static func isEC(_ key: SecKey) -> Bool {
        ((SecKeyCopyAttributes(key) as? [String: Any])?[kSecAttrKeyType as String] as? String) == (kSecAttrKeyTypeECSECPrimeRandom as String)
    }

    private static func algorithm(_ how: [DER.Node], digest: String, key: SecKey) throws -> SecKeyAlgorithm? {
        if isEC(key) {
            return switch digest {
            case OID.sha256: .ecdsaSignatureMessageX962SHA256
            case OID.sha384: .ecdsaSignatureMessageX962SHA384
            case OID.sha512: .ecdsaSignatureMessageX962SHA512
            default: nil
            }
        }
        if how.first?.oid == OID.pss {
            return switch digest {
            case OID.sha256: .rsaSignatureMessagePSSSHA256
            case OID.sha384: .rsaSignatureMessagePSSSHA384
            case OID.sha512: .rsaSignatureMessagePSSSHA512
            default: nil
            }
        }
        return switch digest {
        case OID.sha256: .rsaSignatureMessagePKCS1v15SHA256
        case OID.sha384: .rsaSignatureMessagePKCS1v15SHA384
        case OID.sha512: .rsaSignatureMessagePKCS1v15SHA512
        default: nil
        }
    }

    // MARK: Signing

    /// A signature over `content`, to stand beside it.
    static func sign(_ content: Data, by certificate: SecCertificate, key: SecKey, chain: [SecCertificate], at date: Date = .now) throws -> Data {
        guard let name = Name(certificate) else { throw Problem.broken }
        let sha = DER.sequence(DER.oid(OID.sha256))
        func attribute(_ oid: String, _ value: Data) -> Data { DER.sequence(DER.oid(oid), DER.put(0x31, value)) }
        // What it can read itself: whoever answers knows to encrypt with the strongest.
        let can = [OID.aes256, OID.aes192, OID.aes128].map { DER.sequence(DER.oid($0)) }.reduce(Data(), +)
        let attributes = DER.set([
            attribute(OID.contentType, DER.oid(OID.data)), attribute(OID.signingTime, DER.time(date)),
            attribute(OID.messageDigest, DER.octets(Data(SHA256.hash(data: content)))), attribute(OID.capabilities, DER.put(0x30, can)),
        ])
        let ec = isEC(key)
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, ec ? .ecdsaSignatureMessageX962SHA256 : .rsaSignatureMessagePKCS1v15SHA256, attributes as CFData, &error) as Data? else {
            error?.release()
            throw Problem.wrongKey
        }
        let signer = DER.sequence(DER.integer(1), name.identifier, sha, DER.put(0xA0, try DER.read(attributes).body),
                                  ec ? DER.sequence(DER.oid(OID.ecdsa256)) : DER.sequence(DER.oid(OID.rsa), DER.null), DER.octets(signature))
        var seen: Set<Data> = []
        let all = ([certificate] + chain).map { SecCertificateCopyData($0) as Data }.filter { seen.insert($0).inserted }
        let body = DER.sequence(DER.integer(1), DER.put(0x31, sha), DER.sequence(DER.oid(OID.data)), DER.set(all, tag: 0xA0), DER.put(0x31, signer))
        return DER.sequence(DER.oid(OID.signed), DER.put(0xA0, body))
    }

    // MARK: Encrypting

    static func random(_ n: Int) throws -> Data {
        var d = Data(count: n)
        guard d.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }) == errSecSuccess else { throw Problem.broken }
        return d
    }

    /// For everybody in `readers`, with AES-256; nobody else can open it, the sender neither unless among them.
    static func encrypt(_ content: Data, for readers: [SecCertificate]) throws -> Data {
        guard !readers.isEmpty else { throw Problem.broken }
        let key = try random(32), iv = try random(16)
        let recipients = try readers.map { try recipient($0, key: key) }
        let hidden = try cbc(content, key: key, iv: iv, algorithm: CCAlgorithm(kCCAlgorithmAES), encrypt: true)
        let body = DER.sequence(DER.integer(recipients.contains { $0.first == 0xA1 } ? 2 : 0), DER.set(recipients),
                                DER.sequence(DER.oid(OID.data), DER.sequence(DER.oid(OID.aes256), DER.octets(iv)), DER.put(0x80, hidden)))
        return DER.sequence(DER.oid(OID.enveloped), DER.put(0xA0, body))
    }

    /// The letter's key, locked for one reader.
    private static func recipient(_ certificate: SecCertificate, key: Data) throws -> Data {
        guard let name = Name(certificate), let theirs = SecCertificateCopyKey(certificate) else { throw Problem.broken }
        if !isEC(theirs) {
            guard let locked = SecKeyCreateEncryptedData(theirs, .rsaEncryptionPKCS1, key as CFData, nil) as Data? else { throw Problem.wrongKey }
            return DER.sequence(DER.integer(0), name.identifier, DER.sequence(DER.oid(OID.rsa), DER.null), DER.octets(locked))
        }
        // An elliptic key locks nothing itself: a key of the moment and theirs give a common one.
        guard let size = (SecKeyCopyAttributes(theirs) as? [String: Any])?[kSecAttrKeySizeInBits as String] as? Int,
              let mine = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: size] as CFDictionary, nil),
              let point = SecKeyCopyPublicKey(mine).flatMap({ SecKeyCopyExternalRepresentation($0, nil) as Data? }) else { throw Problem.broken }
        let wrap = DER.sequence(DER.oid(OID.wrap256))
        let common = try agreed(mine, theirs, wrap: wrap, extra: nil, bytes: 32, hash: OID.sha256)
        let locked = try AES.KeyWrap.wrap(SymmetricKey(data: key), using: SymmetricKey(data: common))
        let originator = DER.put(0xA0, DER.put(0xA1, DER.sequence(DER.oid(OID.ecPublic)) + DER.put(0x03, Data([0]) + point)))
        return DER.put(0xA1, DER.integer(3) + originator + DER.sequence(DER.oid("1.3.132.1.11.1"), wrap) + DER.sequence(DER.sequence(name.identifier, DER.octets(locked))))
    }

    /// The common key of two elliptic ones (RFC 5753): what each side works out alone.
    private static func agreed(_ mine: SecKey, _ theirs: SecKey, wrap: Data, extra: Data?, bytes: Int, hash: String) throws -> Data {
        let bits = UInt32(bytes * 8).bigEndian
        var info = wrap
        if let extra { info.append(DER.put(0xA0, DER.octets(extra))) }
        info.append(DER.put(0xA2, DER.octets(withUnsafeBytes(of: bits) { Data($0) })))
        let algorithm: SecKeyAlgorithm = switch hash {
        case OID.sha1: .ecdhKeyExchangeStandardX963SHA1
        case OID.sha384: .ecdhKeyExchangeStandardX963SHA384
        case OID.sha512: .ecdhKeyExchangeStandardX963SHA512
        default: .ecdhKeyExchangeStandardX963SHA256
        }
        let parameters = [SecKeyKeyExchangeParameter.requestedSize.rawValue as String: bytes, SecKeyKeyExchangeParameter.sharedInfo.rawValue as String: DER.put(0x30, info)] as [String: Any]
        guard let common = SecKeyCopyKeyExchangeResult(mine, algorithm, theirs, parameters as CFDictionary, nil) as Data? else { throw Problem.wrongKey }
        return common
    }

    // MARK: Decrypting

    /// Opens a block with whichever of my certificates it was made for.
    static func decrypt(_ block: Data, with mine: [(certificate: SecCertificate, key: SecKey)]) throws -> Data {
        let (oid, body) = try open(block)
        guard oid == OID.enveloped || oid == OID.authEnveloped else { throw Problem.broken }
        var parts = try body.children()
        parts.removeAll { $0.tag == 0xA0 }
        guard parts.count >= 3, parts[1].tag == 0x31 else { throw Problem.broken }
        let names = mine.compactMap { m in Name(m.certificate).map { ($0, m.key) } }
        guard let key = try unlock(try parts[1].children(), names) else { throw Problem.notForMe }
        let content = try parts[2].children()
        guard content.count >= 3 else { throw Problem.broken }
        let how = try content[1].children(), hidden = try content[2].octets()
        guard let cipher = how.first?.oid, how.count > 1 else { throw Problem.broken }
        if oid == OID.authEnveloped {
            guard [OID.gcm128, OID.gcm192, OID.gcm256].contains(cipher), let nonce = try how[1].children().first?.body, let tag = parts.last(where: { $0.tag == 0x04 })?.body else { throw Problem.unsupported(cipher) }
            let extra = parts.dropFirst(3).first { $0.tag == 0xA1 }.map { DER.put(0x31, $0.body) } ?? Data()
            do { return try AES.GCM.open(.init(nonce: .init(data: nonce), ciphertext: hidden, tag: tag), using: SymmetricKey(data: key), authenticating: extra) } catch { throw Problem.wrongKey }
        }
        let algorithm: Int
        switch cipher {
        case OID.aes128, OID.aes192, OID.aes256: algorithm = kCCAlgorithmAES
        case OID.tripleDES: algorithm = kCCAlgorithm3DES
        default: throw Problem.unsupported(cipher)
        }
        return try cbc(hidden, key: key, iv: how[1].body, algorithm: CCAlgorithm(algorithm), encrypt: false)
    }

    /// The letter's key, by the first of my certificates that is among its readers.
    private static func unlock(_ recipients: [DER.Node], _ mine: [(CMS.Name, SecKey)]) throws -> Data? {
        for r in recipients {
            let parts = try r.children()
            if r.tag == 0x30, parts.count >= 4 {
                guard let key = mine.first(where: { $0.0.isMeant(by: parts[1]) })?.1 else { continue }
                let how = try parts[2].children()
                guard let clear = SecKeyCreateDecryptedData(key, try padding(how), parts[3].body as CFData, nil) as Data? else { throw Problem.wrongKey }
                return clear
            }
            guard r.tag == 0xA1, let list = parts.last, let how = parts.dropLast().last(where: { $0.tag == 0x30 }), let from = parts.first(where: { $0.tag == 0xA0 }) else { continue }
            for one in try list.children() {
                let c = try one.children()
                guard c.count == 2, let key = mine.first(where: { $0.0.isMeant(by: c[0]) })?.1 else { continue }
                let scheme = try how.children()
                guard let hash = OID.agree[scheme.first?.oid ?? ""], scheme.count > 1, let wrap = try scheme[1].children().first?.oid,
                      let bytes = [OID.wrap128: 16, OID.wrap192: 24, OID.wrap256: 32][wrap] else { throw Problem.unsupported(scheme.first?.oid ?? "") }
                guard let origin = try from.children().first, origin.tag == 0xA1, let point = try origin.children().last(where: { $0.tag == 0x03 })?.body.dropFirst(),
                      let theirs = SecKeyCreateWithData(Data(point) as CFData, [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary, nil) else { throw Problem.unsupported("originator") }
                let extra = try parts.dropFirst().first { $0.tag == 0xA1 }?.children().first?.body
                let common = try agreed(key, theirs, wrap: scheme[1].all, extra: extra, bytes: bytes, hash: hash)
                do { return try AES.KeyWrap.unwrap(c[1].body, using: SymmetricKey(data: common)).withUnsafeBytes { Data($0) } } catch { throw Problem.wrongKey }
            }
        }
        return nil
    }

    private static func padding(_ how: [DER.Node]) throws -> SecKeyAlgorithm {
        guard how.first?.oid == OID.oaep else { return .rsaEncryptionPKCS1 }
        let hash = try how.dropFirst().first?.children().first { $0.tag == 0xA0 }?.children().first?.children().first?.oid ?? OID.sha1
        return switch hash {
        case OID.sha256: .rsaEncryptionOAEPSHA256
        case OID.sha384: .rsaEncryptionOAEPSHA384
        case OID.sha512: .rsaEncryptionOAEPSHA512
        default: .rsaEncryptionOAEPSHA1
        }
    }

    private static func cbc(_ d: Data, key: Data, iv: Data, algorithm: CCAlgorithm, encrypt: Bool) throws -> Data {
        guard iv.count == (algorithm == CCAlgorithm(kCCAlgorithm3DES) ? 8 : 16) else { throw Problem.broken }
        var out = Data(count: d.count + 16), done = 0
        let room = out.count
        let status = out.withUnsafeMutableBytes { o in d.withUnsafeBytes { i in key.withUnsafeBytes { k in iv.withUnsafeBytes { v in
            CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), algorithm, CCOptions(kCCOptionPKCS7Padding), k.baseAddress, key.count, v.baseAddress, i.baseAddress, d.count, o.baseAddress, room, &done)
        } } } }
        guard status == kCCSuccess else { throw Problem.wrongKey }
        return out.prefix(done)
    }
}
