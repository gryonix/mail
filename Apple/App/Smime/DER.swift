import Foundation

/// Just enough ASN.1 for signed and encrypted letters: reads what others wrote (also with unknown lengths, as
/// Outlook and OpenSSL stream it) and writes DER.
enum DER {
    enum Bad: Error { case broken }

    /// One value: its tag, what is in it, and all its bytes.
    struct Node {
        let tag: UInt8
        let body: Data
        let all: Data

        var isConstructed: Bool { tag & 0x20 != 0 }

        /// The values inside a set, a sequence or a tagged one.
        func children() throws -> [Node] {
            var out: [Node] = [], rest = body
            while !rest.isEmpty {
                guard out.count < 4096 else { throw Bad.broken }
                let n = try DER.read(&rest)
                out.append(n)
            }
            return out
        }

        /// The bytes of an octet string, put together when it came in pieces.
        func octets(_ depth: Int = 0) throws -> Data {
            guard isConstructed else { return body }
            guard depth < 8 else { throw Bad.broken }
            return try children().reduce(into: Data()) { $0.append(try $1.octets(depth + 1)) }
        }

        var oid: String? {
            guard tag == 0x06, let first = body.first else { return nil }
            var parts = [Int(min(first / 40, 2))]
            parts.append(Int(first) - parts[0] * 40)
            var n = 0
            for b in body.dropFirst() {
                guard n < 1 << 48 else { return nil }
                n = n << 7 | Int(b & 0x7F)
                if b & 0x80 == 0 { parts.append(n); n = 0 }
            }
            return parts.map(String.init).joined(separator: ".")
        }

        /// A time as certificates and signatures write it.
        var date: Date? {
            guard let s = String(data: body, encoding: .ascii), tag == 0x17 || tag == 0x18 else { return nil }
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = tag == 0x17 ? "yyMMddHHmmss'Z'" : "yyyyMMddHHmmss'Z'"
            if tag == 0x17 { f.twoDigitStartDate = Date(timeIntervalSince1970: -631_152_000) }
            return f.date(from: s)
        }
    }

    static func read(_ data: Data) throws -> Node {
        var rest = data
        return try read(&rest)
    }

    /// Takes the first value off `rest`.
    static func read(_ rest: inout Data, _ depth: Int = 0) throws -> Node {
        guard depth < 32 else { throw Bad.broken }
        let start = rest.startIndex
        var at = start
        func next() throws -> UInt8 {
            guard at < rest.endIndex else { throw Bad.broken }
            defer { at += 1 }
            return rest[at]
        }
        let tag = try next()
        guard tag & 0x1F != 0x1F else { throw Bad.broken }
        let first = try next()
        if first == 0x80 {
            // Of unknown length: values up to two zero bytes.
            guard tag & 0x20 != 0 else { throw Bad.broken }
            var inner = rest[at...]
            let from = at
            while true {
                guard inner.count >= 2 else { throw Bad.broken }
                if inner[inner.startIndex] == 0, inner[inner.startIndex + 1] == 0 { break }
                _ = try read(&inner, depth + 1)
            }
            let node = Node(tag: tag, body: Data(rest[from..<inner.startIndex]), all: Data(rest[start..<inner.startIndex + 2]))
            rest = rest[(inner.startIndex + 2)...]
            return node
        }
        var length = Int(first)
        if first & 0x80 != 0 {
            let count = Int(first & 0x7F)
            guard count <= 4 else { throw Bad.broken }
            length = 0
            for _ in 0..<count { length = length << 8 | Int(try next()) }
        }
        guard length <= rest.endIndex - at else { throw Bad.broken }
        let end = at + length
        let node = Node(tag: tag, body: Data(rest[at..<end]), all: Data(rest[start..<end]))
        rest = rest[end...]
        return node
    }

    // MARK: Writing

    static func put(_ tag: UInt8, _ body: Data) -> Data {
        var out = Data([tag])
        if body.count < 0x80 { out.append(UInt8(body.count)) } else {
            var n = body.count, bytes: [UInt8] = []
            while n > 0 { bytes.insert(UInt8(n & 0xFF), at: 0); n >>= 8 }
            out.append(0x80 | UInt8(bytes.count))
            out.append(contentsOf: bytes)
        }
        out.append(body)
        return out
    }

    static func sequence(_ parts: Data...) -> Data { put(0x30, parts.reduce(Data(), +)) }

    /// Its members in the order DER wants them.
    static func set(_ parts: [Data], tag: UInt8 = 0x31) -> Data {
        put(tag, parts.sorted { $0.lexicographicallyPrecedes($1) }.reduce(Data(), +))
    }

    static func octets(_ d: Data) -> Data { put(0x04, d) }
    static func integer(_ n: UInt8) -> Data { put(0x02, Data([n])) }
    static let null = Data([0x05, 0x00])

    static func oid(_ s: String) -> Data {
        let n = s.split(separator: ".").compactMap { Int($0) }
        var out = Data([UInt8(n[0] * 40 + n[1])])
        for v in n.dropFirst(2) {
            var bytes = [UInt8(v & 0x7F)], v = v >> 7
            while v > 0 { bytes.insert(UInt8(v & 0x7F) | 0x80, at: 0); v >>= 7 }
            out.append(contentsOf: bytes)
        }
        return put(0x06, out)
    }

    static func time(_ d: Date) -> Data {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyMMddHHmmss'Z'"
        return put(0x17, Data(f.string(from: d).utf8))
    }
}
