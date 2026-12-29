// Moving everything to another device by a QR code. The conversation is the one gryonixNexus uses
// ("GXT1") under its own mark, GMT1: the code holds a session, a
// one-time key and this device's addresses; every frame is sealed with that key.
import CryptoKit
import Darwin
import Foundation
import Security

/// What the transfer QR code carries: session, key, addresses
struct QuickTransferTicket: Equatable, Sendable {
    static let prefix = "GMT1"
    /// The same, shown by the device that wants to receive.
    static let receivingPrefix = "GMT2"
    static let sessionLength = 16
    static let keyLength = 32

    var session: Data
    var key: Data
    var port: UInt16
    var addresses: [String]
    /// The device that shows the code receives; whoever reads it sends.
    var receives = false

    init(session: Data, key: Data, port: UInt16, addresses: [String], receives: Bool = false) {
        self.receives = receives
        self.session = session
        self.key = key
        self.port = port
        self.addresses = addresses
    }

    /// A new ticket with random session and key
    static func fresh(port: UInt16, addresses: [String], receives: Bool) -> QuickTransferTicket {
        QuickTransferTicket(session: TransferSeal.randomBytes(sessionLength),
                            key: TransferSeal.randomBytes(keyLength),
                            port: port, addresses: addresses, receives: receives)
    }

    /// The text put into the QR code
    var text: String {
        [receives ? Self.receivingPrefix : Self.prefix, Base64URL.encode(session), Base64URL.encode(key), String(port),
         addresses.joined(separator: ",")].joined(separator: ";")
    }

    init?(text: String) {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 5, [Self.prefix, Self.receivingPrefix].contains(parts[0]),
              let session = Base64URL.decode(parts[1]), session.count == Self.sessionLength,
              let key = Base64URL.decode(parts[2]), key.count == Self.keyLength,
              let port = UInt16(parts[3]) else { return nil }
        let addresses = parts[4].split(separator: ",").map(String.init).filter(Self.isAddress)
        self.init(session: session, key: key, port: port, addresses: addresses, receives: parts[0] == Self.receivingPrefix)
    }

    /// Bluetooth service the sender advertises for this session
    var bluetoothService: UUID {
        let b = [UInt8](session)
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    static func isAddress(_ text: String) -> Bool {
        let octets = text.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.allSatisfy { UInt8($0) != nil }
    }
}

/// Base64 without padding, URL-safe alphabet
enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> Data? {
        var standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        standard += String(repeating: "=", count: (4 - standard.count % 4) % 4)
        return Data(base64Encoded: standard)
    }
}

/// One message of the transfer conversation
struct QuickTransferMessage: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case hello, accept, decline, bundle, done
    }

    var kind: Kind
    var device: String?
    var nonce: String?
    /// `CarriedBundle` as JSON.
    var bundle: Data?

    init(kind: Kind, device: String? = nil, nonce: String? = nil,
                bundle: Data? = nil) {
        self.kind = kind
        self.device = device
        self.nonce = nonce
        self.bundle = bundle
    }
}

/// A byte pipe carrying one payload at a time
protocol QuickTransferLink: AnyObject, Sendable {
    func send(_ payload: Data) async throws
    func receive() async throws -> Data
    func close()
}

/// Length-prefixed payloads over a byte stream
struct QuickTransferFrames: Sendable {
    static let maximum = 64 << 20

    private var buffer = Data()

    init() {}

    static func frame(_ payload: Data) -> Data {
        var data = Data()
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { data.append(contentsOf: $0) }
        return data + payload
    }

    /// Adds received bytes, returns every payload now complete
    mutating func append(_ bytes: Data) throws -> [Data] {
        buffer.append(bytes)
        var payloads: [Data] = []
        while buffer.count >= 4 {
            let length = Self.length(buffer.prefix(4))
            guard length <= Self.maximum else { throw QuickTransferError.tooLarge }
            guard buffer.count >= 4 + length else { break }
            payloads.append(Data(buffer.dropFirst(4).prefix(length)))
            buffer = Data(buffer.dropFirst(4 + length))
        }
        return payloads
    }

    static func length(_ header: Data) -> Int {
        Int(header.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
    }
}

/// Encrypted, compressed messages over a link
final class QuickTransferChannel: @unchecked Sendable {
    enum Role: Sendable { case sender, receiver }

    let link: any QuickTransferLink
    let cipher: QuickTransferCipher
    let role: Role
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    init(link: any QuickTransferLink, key: Data, role: Role) {
        self.link = link
        self.cipher = QuickTransferCipher(key: key)
        self.role = role
    }

    func send(_ message: QuickTransferMessage) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plain = try QuickTransferDeflate.compress(encoder.encode(message))
        let direction: QuickTransferCipher.Direction = role == .sender ? .toReceiver : .toSender
        let sealed = try cipher.seal(plain, direction: direction, sequence: sent)
        sent += 1
        try await link.send(sealed)
    }

    func receive() async throws -> QuickTransferMessage {
        let sealed = try await link.receive()
        let direction: QuickTransferCipher.Direction = role == .sender ? .toSender : .toReceiver
        let plain = try cipher.open(sealed, direction: direction, sequence: received)
        received += 1
        guard let message = try? JSONDecoder().decode(QuickTransferMessage.self,
                                                      from: QuickTransferDeflate.decompress(plain)) else {
            throw QuickTransferError.unexpected
        }
        return message
    }

    func code(for nonce: Data) -> String { cipher.code(for: nonce) }

    func close() { link.close() }
}

/// Raw DEFLATE, the same bytes zlib writes without a header
enum QuickTransferDeflate {
    static func compress(_ data: Data) throws -> Data {
        try (data as NSData).compressed(using: .zlib) as Data
    }

    static func decompress(_ data: Data) throws -> Data {
        try (data as NSData).decompressed(using: .zlib) as Data
    }
}

/// The two sides of a transfer conversation
enum QuickTransferFlow {
    struct Hello: Equatable, Sendable {
        var device: String
        var code: String
    }

    // MARK: - Sender

    /// Reads the first message; anything but our hello is refused
    static func greet(_ channel: QuickTransferChannel) async throws -> Hello {
        let message = try await channel.receive()
        guard message.kind == .hello, let raw = message.nonce,
              let nonce = Base64URL.decode(raw), nonce.count == 16 else { throw QuickTransferError.unexpected }
        let device = String((message.device ?? "").prefix(64))
        return Hello(device: device, code: channel.code(for: nonce))
    }

    static func accept(_ channel: QuickTransferChannel) async throws {
        try await channel.send(QuickTransferMessage(kind: .accept))
    }

    static func decline(_ channel: QuickTransferChannel) async {
        try? await channel.send(QuickTransferMessage(kind: .decline))
        channel.close()
    }

    /// Sends everything and waits until it has arrived
    static func deliver(_ channel: QuickTransferChannel, bundle: Data) async throws {
        try await channel.send(QuickTransferMessage(kind: .bundle, bundle: bundle))
        guard try await channel.receive().kind == .done else { throw QuickTransferError.unexpected }
    }

    // MARK: - Receiver

    /// Says hello; returns the code to show
    static func knock(_ channel: QuickTransferChannel, device: String,
                             nonce: Data = TransferSeal.randomBytes(16)) async throws -> String {
        try await channel.send(QuickTransferMessage(kind: .hello, device: device,
                                                    nonce: Base64URL.encode(nonce)))
        return channel.code(for: nonce)
    }

    /// Waits for the sender's answer
    static func awaitAnswer(_ channel: QuickTransferChannel) async throws {
        switch try await channel.receive().kind {
        case .accept: return
        case .decline: throw QuickTransferError.declined
        default: throw QuickTransferError.unexpected
        }
    }

    /// Receives everything and confirms it
    static func collect(_ channel: QuickTransferChannel) async throws -> Data {
        let message = try await channel.receive()
        guard message.kind == .bundle, let bundle = message.bundle else { throw QuickTransferError.unexpected }
        try await channel.send(QuickTransferMessage(kind: .done))
        return bundle
    }
}

/// Seals transfer frames with the key from the QR code
struct QuickTransferCipher: Sendable {
    enum Direction: UInt8, Sendable {
        case toSender = 1
        case toReceiver = 2
    }

    static let nonceLength = 12
    static let tagLength = 16

    let key: SymmetricKey

    init(key: Data) {
        self.key = SymmetricKey(data: key)
    }

    func seal(_ plain: Data, direction: Direction, sequence: UInt64,
                     nonce: Data = TransferSeal.randomBytes(nonceLength)) throws -> Data {
        let box = try AES.GCM.seal(plain, using: key, nonce: AES.GCM.Nonce(data: nonce),
                                   authenticating: Self.header(direction, sequence))
        return nonce + box.ciphertext + box.tag
    }

    func open(_ sealed: Data, direction: Direction, sequence: UInt64) throws -> Data {
        let bytes = Data(sealed)
        guard bytes.count >= Self.nonceLength + Self.tagLength else { throw QuickTransferError.notOurs }
        let body = Data(bytes.dropFirst(Self.nonceLength))
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: bytes.prefix(Self.nonceLength)),
                                            ciphertext: body.dropLast(Self.tagLength),
                                            tag: body.suffix(Self.tagLength))
            return try AES.GCM.open(box, using: key, authenticating: Self.header(direction, sequence))
        } catch {
            throw QuickTransferError.notOurs
        }
    }

    /// Four digits both screens show for the same hello
    func code(for nonce: Data) -> String {
        let mac = Data(HMAC<SHA256>.authenticationCode(for: Data("code".utf8) + nonce, using: key))
        let number = mac.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return String(format: "%04u", number % 10_000)
    }

    static func header(_ direction: Direction, _ sequence: UInt64) -> Data {
        var data = Data(QuickTransferTicket.prefix.utf8)
        data.append(direction.rawValue)
        withUnsafeBytes(of: sequence.bigEndian) { data.append(contentsOf: $0) }
        return data
    }
}

enum QuickTransferError: Error, Equatable, Sendable {
    case notOurs
    case declined
    case unexpected
    case tooLarge
    case closed
    case timedOut
}

/// This device's IPv4 addresses on Wi-Fi, Ethernet or a hotspot
enum QuickTransferAddresses {
    static let interfacePrefixes = ["en", "bridge", "ap"]
    static let limit = 4

    static func current() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var found: [(name: String, address: String)] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            if let pair = ipv4(entry.pointee) { found.append(pair) }
        }
        return ordered(found)
    }

    static func ipv4(_ entry: ifaddrs) -> (name: String, address: String)? {
        let flags = Int32(entry.ifa_flags)
        guard let socket = entry.ifa_addr, socket.pointee.sa_family == UInt8(AF_INET),
              flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { return nil }
        let name = String(cString: entry.ifa_name)
        guard interfacePrefixes.contains(where: name.hasPrefix) else { return nil }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(socket, socklen_t(socket.pointee.sa_len), &host, socklen_t(host.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        let address = String(cString: host)
        return address.hasPrefix("169.254.") ? nil : (name, address)
    }

    /// Wi-Fi first, no repeats, a few at most
    static func ordered(_ found: [(name: String, address: String)]) -> [String] {
        let sorted = found.sorted { lhs, rhs in
            (lhs.name == "en0" ? 0 : 1, lhs.name) < (rhs.name == "en0" ? 0 : 1, rhs.name)
        }
        var seen = Set<String>()
        return sorted.map(\.address).filter { seen.insert($0).inserted }.prefix(limit).map { $0 }
    }
}

/// Random bytes from the system
enum TransferSeal {
    static func randomBytes(_ count: Int) -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        precondition(status == errSecSuccess)
        return bytes
    }
}
