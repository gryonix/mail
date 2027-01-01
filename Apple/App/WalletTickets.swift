import Compression
import Foundation
import PassKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Tickets for Apple Wallet: `.pkpass` (one) and `.pkpasses` (several in one archive), in a letter or
/// kept in an event of the calendar.
struct WalletTicket: Identifiable {
    let id: String
    /// The `.pkpass` file itself.
    let data: Data
    let title: String
    let organization: String
    /// "Boarding Pass", "Ticket": the system's own word for it.
    let kind: String
    let icon: Image?
    let place: String
    let start: Date?
    let end: Date?
    /// The code for the door, and what else the ticket says: row, seat, price.
    let code: Code?
    let fields: [Field]
    /// Nil only in a test: a pass whose signature the system does not accept is not shown at all.
    let pass: PKPass?

    static func isTicket(name: String, mime: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ext == "pkpass" || ext == "pkpasses" || mime.lowercased().hasPrefix("application/vnd.apple.pkpass")
    }

    /// Every ticket in a file. The file comes from a letter, so sizes and counts are bounded.
    static func read(_ data: Data) -> [WalletTicket] {
        guard data.count <= 20_000_000, let zip = ZipFile(data) else { return [] }
        if zip.names.contains("pass.json") { return one(data, zip).map { [$0] } ?? [] }
        return zip.names.filter { $0.lowercased().hasSuffix(".pkpass") && !$0.hasPrefix("__MACOSX") }.prefix(20).compactMap { name in
            guard let inner = zip.contents(of: name), let file = ZipFile(inner) else { return nil }
            return one(inner, file)
        }
    }

    private static func one(_ data: Data, _ zip: ZipFile) -> WalletTicket? {
        let pass = try? PKPass(data: data)
        #if DEBUG
        let unsignedAllowed = UserDefaults.standard.bool(forKey: "debugTicketUnsigned")
        #else
        let unsignedAllowed = false
        #endif
        guard pass != nil || unsignedAllowed, let raw = zip.contents(of: "pass.json"),
              let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return nil }

        let boarding = json["boardingPass"] as? [String: Any]
        let event = json["eventTicket"] as? [String: Any]
        let style = boarding ?? event ?? ["generic", "coupon", "storeCard"].lazy.compactMap { json[$0] as? [String: Any] }.first ?? [:]
        let words = translations(zip)
        // What a field says, in the person's language when the pass brings translations.
        func value(_ field: [String: Any]) -> String {
            if let key = field["key"] as? String, let v = pass?.localizedValue(forFieldKey: key) { return "\(v)" }
            let raw = field["value"].map { "\($0)" } ?? ""
            if field["dateStyle"] != nil || field["timeStyle"] != nil, let d = Self.date(raw) {
                return d.formatted(date: field["dateStyle"] as? String == "PKDateStyleNone" ? .omitted : .abbreviated, time: ["PKDateStyleNone", nil].contains(field["timeStyle"] as? String) ? .omitted : .shortened)
            }
            return words[raw] ?? raw
        }
        func fields(_ group: String) -> [[String: Any]] { style[group] as? [[String: Any]] ?? [] }

        // The facts for machines: at the top, or beside the field they explain.
        var facts = json["semantics"] as? [String: Any] ?? [:]
        for group in ["headerFields", "primaryFields", "secondaryFields", "auxiliaryFields", "backFields"] {
            for f in fields(group) {
                facts.merge(f["semantics"] as? [String: Any] ?? [:]) { have, _ in have }
            }
        }
        func text(_ keys: String...) -> String { keys.lazy.compactMap { facts[$0] as? String }.first { !$0.isEmpty } ?? "" }
        func date(_ keys: String...) -> Date? { keys.lazy.compactMap { (facts[$0] as? String).flatMap(Self.date) }.first }

        let primary = fields("primaryFields").map(value).filter { !$0.isEmpty }
        let description = pass?.localizedDescription ?? json["description"] as? String ?? ""
        var title = text("eventName")
        if title.isEmpty { title = boarding != nil && primary.count > 1 ? primary.prefix(2).joined(separator: " → ") : primary.first ?? "" }
        if title.isEmpty { title = description }

        // Only a journey or an event has a time worth a place in the calendar: a shop card has none.
        var start: Date?, end: Date?
        if boarding != nil || event != nil {
            start = date("eventStartDate", "currentDepartureDate", "originalDepartureDate", "currentBoardingDate", "originalBoardingDate")
            end = date("eventEndDate", "currentArrivalDate", "originalArrivalDate")
            if start == nil {
                let ranges = json["relevantDates"] as? [[String: Any]] ?? []
                start = ranges.lazy.compactMap { ($0["startDate"] as? String ?? $0["date"] as? String).flatMap(Self.date) }.first
                    ?? (json["relevantDate"] as? String).flatMap(Self.date)
            }
        }
        if let s = start, end.map({ $0 <= s }) ?? true { end = s.addingTimeInterval(boarding != nil ? 3600 : 7200) }

        var icon: Image?
        #if os(iOS)
        if let i = pass?.icon ?? (zip.contents(of: "icon@2x.png") ?? zip.contents(of: "icon.png")).flatMap(UIImage.init(data:)) { icon = Image(uiImage: i) }
        #else
        if let i = (zip.contents(of: "icon@2x.png") ?? zip.contents(of: "icon.png")).flatMap(NSImage.init(data:)) { icon = Image(nsImage: i) }
        #endif
        let serial = pass?.serialNumber ?? json["serialNumber"] as? String ?? ""
        let type = pass?.passTypeIdentifier ?? json["passTypeIdentifier"] as? String ?? ""
        return WalletTicket(
            id: "\(type)|\(serial)", data: data, title: title,
            organization: pass?.organizationName ?? json["organizationName"] as? String ?? "",
            kind: pass?.localizedName ?? "", icon: icon,
            place: text("venueName", "departureLocationDescription", "departureStationName", "departureAirportName"),
            start: start, end: end, code: Code.read(json),
            fields: ["headerFields", "primaryFields", "secondaryFields", "auxiliaryFields", "backFields"].flatMap(fields).compactMap { f in
                let label = f["label"] as? String ?? "", v = value(f).trimmingCharacters(in: .whitespacesAndNewlines)
                return v.isEmpty ? nil : Field(label: words[label] ?? label, value: MailEvents.plain(html: v))
            }.reduce(into: [Field]()) { if !$0.contains($1) { $0.append($1) } }, pass: pass)
    }

    /// The labels of a pass in the person's language, when it brings them (`de.lproj/pass.strings`).
    private static func translations(_ zip: ZipFile) -> [String: String] {
        let files = Dictionary(zip.names.filter { $0.hasSuffix(".lproj/pass.strings") }.map { (String($0.dropLast(".lproj/pass.strings".count)), $0) }, uniquingKeysWith: { a, _ in a })
        guard let best = Bundle.preferredLocalizations(from: Array(files.keys), forPreferences: Locale.preferredLanguages).first, let name = files[best],
              let data = zip.contents(of: name) else { return [:] }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: String] ?? [:]
    }

    /// The dates of a pass: ISO 8601, with or without seconds and their fractions.
    static func date(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd'T'HH:mm:ssXXXXX", "yyyy-MM-dd'T'HH:mmXXXXX", "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX", "yyyy-MM-dd'T'HH:mm:ssXX"] {
            f.dateFormat = format
            if let d = f.date(from: s) { return d }
        }
        return nil
    }

    /// The events these tickets are for: several tickets for one evening are one event.
    static func events(_ tickets: [WalletTicket]) -> [DetectedEvent] {
        var out: [DetectedEvent] = []
        for t in tickets {
            guard let start = t.start, let end = t.end, !out.contains(where: { $0.title == t.title && $0.start == start }) else { continue }
            out.append(DetectedEvent(
                source: .ticket, title: t.title, start: start, end: end, allDay: false, location: t.place, notes: "",
                organizer: t.organization == t.place ? "" : t.organization, cancelled: false, repeatFrequency: nil, repeatInterval: 1, evidence: ""))
        }
        return out
    }

    /// The files to keep in the event, so the tickets are at hand there too.
    static func files(_ tickets: [WalletTicket], for e: DetectedEvent) -> [DraftFile] {
        var room = 5_000_000
        return tickets.filter { $0.title == e.title && $0.start == e.start }.enumerated().compactMap { i, t in
            guard t.data.count <= room else { return nil }
            room -= t.data.count
            let base = t.title.components(separatedBy: CharacterSet(charactersIn: "/\\:")).joined(separator: " ").prefix(60)
            return DraftFile(name: (base.isEmpty ? "Ticket" : String(base)) + (i == 0 ? "" : " \(i + 1)") + ".pkpass",
                             mime: "application/vnd.apple.pkpass", data: t.data)
        }
    }
}

// MARK: - The card

/// Tickets with an "Add to Wallet" button, drawn like "To calendar" on the card below; once they are in Wallet, a button that opens them there.
struct WalletTicketsCard<Close: View>: View {
    let tickets: [WalletTicket]
    @ViewBuilder let close: () -> Close
    /// The ticket shown here, where there is no Wallet to show it in.
    @State private var opened: WalletTicket?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(tickets) { t in
                Button { show(t) } label: {
                HStack(alignment: .top, spacing: 12) {
                    Group {
                        if let icon = t.icon { icon.resizable().scaledToFit() } else { Image(systemName: "ticket").font(.title2) }
                    }
                    .frame(width: 38, height: 38)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(t.kind.isEmpty ? String(localized: "Билет") : t.kind)
                            .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                        Text(t.title).font(.headline).lineLimit(2)
                        if let start = t.start {
                            Text(start, format: .dateTime.weekday(.wide).day().month(.wide).hour().minute()).font(.callout)
                        }
                        if !t.organization.isEmpty {
                            Text(t.organization).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).padding(.top, 4)
                }
                .contentShape(Rectangle())
                .grows("ticket|\(t.id)")
                }
                .buttonStyle(.plain)
            }
            HStack {
                button
                Spacer(minLength: 8)
                close()
            }
        }
        .letterCard()
        .sheet(item: $opened) { TicketPage(tickets: tickets, shown: $0.id).grown("ticket|\($0.id)") }
    }

    private var button: some View {
        Button { if let first = tickets.first { show(first) } } label: {
            if WalletPresenter.takes(tickets) {
                Label("Открыть в Wallet", systemImage: "wallet.pass").fixedSize()
            } else {
                Label("Открыть билет", systemImage: "qrcode").fixedSize()
            }
        }
        .walletCapsule()
    }

    private func show(_ ticket: WalletTicket) {
        if !WalletPresenter.show(ticket, of: tickets) { opened = ticket }
    }
}

extension View {
    /// The ground of a card above a letter.
    func letterCard() -> some View {
        padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 22))
    }

    /// The soft capsule of the letter's cards.
    func walletCapsule() -> some View {
        font(.callout.weight(.medium))
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(.blue.opacity(0.18))
            .foregroundStyle(.blue)
    }
}

/// Shows tickets in Wallet itself.
@MainActor
enum WalletPresenter {
    /// Whether this device has a Wallet to show tickets in (an iPad has none; the Mac has the system's pass viewer).
    static var isHere: Bool {
        #if os(iOS)
        PKPassLibrary.isPassLibraryAvailable() && PKAddPassesViewController.canAddPasses()
        #else
        true
        #endif
    }

    /// Whether the system accepts these: a ticket without a signature is shown by the app alone.
    static func takes(_ tickets: [WalletTicket]) -> Bool { isHere && tickets.contains { $0.pass != nil } }

    #if os(iOS)
    private static let watcher = Watcher()

    /// Opens Wallet on this ticket. One that is not in it yet is added first, with the others of the letter: the system
    /// asks for that in its own sheet, and Wallet opens after it. False when Wallet cannot have it.
    static func show(_ ticket: WalletTicket, of tickets: [WalletTicket]) -> Bool {
        guard isHere, let wanted = ticket.pass ?? tickets.lazy.compactMap(\.pass).first else { return false }
        let library = PKPassLibrary()
        if library.containsPass(wanted) { open(wanted); return true }
        let missing = tickets.compactMap(\.pass).filter { !library.containsPass($0) }
        guard let sheet = PKAddPassesViewController(passes: missing) else { return false }
        watcher.wanted = wanted
        sheet.delegate = watcher
        AttachmentPresenter.present(sheet)
        return true
    }

    private static func open(_ pass: PKPass) {
        // Asked of the library: its own copy knows the address of the ticket in Wallet.
        let held = PKPassLibrary().pass(withPassTypeIdentifier: pass.passTypeIdentifier, serialNumber: pass.serialNumber)
        guard let url = held?.passURL ?? pass.passURL else { Haptics.play(.failure); return }
        UIApplication.shared.open(url)
    }

    @MainActor
    private final class Watcher: NSObject, @MainActor PKAddPassesViewControllerDelegate {
        var wanted: PKPass?

        func addPassesViewControllerDidFinish(_ controller: PKAddPassesViewController) {
            let pass = wanted
            wanted = nil
            controller.dismiss(animated: true) {
                // Not there: the person closed the sheet without adding it.
                if let pass, PKPassLibrary().containsPass(pass) { WalletPresenter.open(pass) }
            }
        }
    }
    #else
    /// The system's pass viewer, which also adds a ticket to the Wallet of the person's iPhone.
    static func show(_ ticket: WalletTicket, of tickets: [WalletTicket]) -> Bool {
        guard ticket.pass != nil else { return false }
        let file = FileManager.default.temporaryDirectory.appending(path: "ticket-\((tickets.firstIndex { $0.id == ticket.id } ?? 0) + 1).pkpass")
        return (try? ticket.data.write(to: file, options: .atomic)) != nil && NSWorkspace.shared.open(file)
    }
    #endif

    /// Opens a ticket file the same way. False when it is not a ticket the system accepts: it is then a file like any other.
    static func open(_ url: URL, mime: String) -> Bool {
        guard WalletTicket.isTicket(name: url.lastPathComponent, mime: mime) else { return false }
        #if os(iOS)
        guard let data = try? Data(contentsOf: url) else { return false }
        let tickets = WalletTicket.read(data)
        guard let first = tickets.first else { return false }
        return show(first, of: tickets)
        #else
        return NSWorkspace.shared.open(url)
        #endif
    }
}

// MARK: - The archive

/// Just enough of ZIP to read a pass: the list at the end of the file, entries stored or deflated.
struct ZipFile {
    private struct Entry { let method: Int, packed: Int, size: Int, offset: Int }
    private let bytes: [UInt8]
    private var entries: [String: Entry] = [:]
    private(set) var names: [String] = []

    init?(_ data: Data) {
        bytes = [UInt8](data)
        guard bytes.count >= 22 else { return nil }
        // The end record: 22 bytes and a comment of up to 65535.
        var end = bytes.count - 22
        let stop = max(0, end - 65_535)
        while end >= stop, u32(end) != 0x0605_4b50 { end -= 1 }
        guard end >= stop else { return nil }
        let count = u16(end + 10)
        var at = u32(end + 16)
        guard count <= 1000 else { return nil }
        for _ in 0..<count {
            guard at + 46 <= bytes.count, u32(at) == 0x0201_4b50 else { return nil }
            let nameLength = u16(at + 28)
            guard at + 46 + nameLength <= bytes.count else { return nil }
            let name = String(decoding: bytes[(at + 46)..<(at + 46 + nameLength)], as: UTF8.self)
            if entries[name] == nil { names.append(name) }
            entries[name] = Entry(method: u16(at + 10), packed: u32(at + 20), size: u32(at + 24), offset: u32(at + 42))
            at += 46 + nameLength + u16(at + 30) + u16(at + 32)
        }
    }

    func contents(of name: String) -> Data? {
        guard let e = entries[name], e.size <= 10_000_000, e.offset + 30 <= bytes.count, u32(e.offset) == 0x0403_4b50 else { return nil }
        let from = e.offset + 30 + u16(e.offset + 26) + u16(e.offset + 28)
        guard from + e.packed <= bytes.count else { return nil }
        let packed = Array(bytes[from..<(from + e.packed)])
        if e.method == 0 { return Data(packed) }
        guard e.method == 8, e.size > 0 else { return e.size == 0 ? Data() : nil }
        var out = [UInt8](repeating: 0, count: e.size)
        let n = compression_decode_buffer(&out, e.size, packed, packed.count, nil, COMPRESSION_ZLIB)
        return n == e.size ? Data(out) : nil
    }

    private func u16(_ i: Int) -> Int { i >= 0 && i + 2 <= bytes.count ? Int(bytes[i]) | Int(bytes[i + 1]) << 8 : 0 }
    private func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
}

#if DEBUG && os(iOS)
/// Developer check: `-debugTicketTest <file.pkpass> -debugTicketUnsigned YES` shows the cards of a letter
/// that carries that file.
struct TicketTestView: View {
    static var path: String? { UserDefaults.standard.string(forKey: "debugTicketTest") }

    var body: some View {
        ScrollView {
            MailEventCards(
                message: MessageHeader(accountId: "test", mailbox: "INBOX", uid: 1, subject: "Your tickets", fromName: "Test Hall",
                                       fromAddr: "tickets@example.com", toAddrs: "", ccAddrs: "", replyTo: "", messageId: "", inReplyTo: "",
                                       references: "", dateUnix: 0, seen: true, flagged: false, hasAttachments: true, preview: "", size: 0),
                letter: MessageBody(uid: 1, html: nil, text: "Thank you for your order.", attachments: []))
                .padding(24)
        }
        .task { await CalendarStore.shared.start() }
    }
}
#endif
