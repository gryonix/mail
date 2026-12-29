import SwiftUI
import Contacts
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Contact photos, from the person's own Contacts and only when they allow it.
/// A lookup that finds nothing (or is not allowed) leaves the initials.
///
/// What was found is also kept in Caches (`BadgeCache`), so after a launch the
/// photo is on the badge at once; the Contacts app is still asked again once per
/// launch, and a photo that was changed or removed there (or access that was
/// taken back) changes the badge and the file too.
@MainActor @Observable
final class ContactPhotos {
    static let shared = ContactPhotos()

    // The tables are not observed: they are read and written while rows are being
    // drawn, and a write that SwiftUI sees from inside a draw invalidates every
    // row again — with a few hundred rows that was a ten-second freeze at launch.
    // Of `ticks` each row watches the one of its own address; it moves only when that answer arrives.
    @ObservationIgnored private var cache: [String: Image?] = [:]
    @ObservationIgnored private var asking = Set<String>()
    @ObservationIgnored private var arrived = Set<String>()
    @ObservationIgnored private let ticks = AnswerTicks()
    @ObservationIgnored private lazy var onDisk: [String: Date] = BadgeCache.listing(of: Self.folder)

    nonisolated static let folder = BadgeCache.folder("ContactPhotos")

    init() { BadgeCache.prune(Self.folder, olderThanDays: 60) }

    /// The photo for an address, if the Contacts app has one. Known this launch
    /// or kept on disk: at once. Otherwise nil, and the badge repaints when the
    /// answer comes.
    func photo(for address: String) -> Image? {
        let key = address.lowercased()
        ticks.watch(key)
        if let known = cache[key] { return known }
        let name = BadgeCache.hashed(key)
        if onDisk["\(name).img"] != nil, let data = try? Data(contentsOf: Self.folder.appendingPathComponent("\(name).img")) {
            cache[key] = .some(BadgeCache.image(data))
        } else if onDisk["\(name).none"] != nil {
            cache[key] = .some(nil)
        }
        if !asking.contains(key) {
            asking.insert(key)
            Task { await lookup(key) }
        }
        return cache[key] ?? nil
    }

    private func lookup(_ key: String) async {
        let allowed = PeopleStore.readsSystem
        let changed = await Task.detached(priority: .utility) { () -> (Bool, Data?) in
            var found: Data?
            if allowed {
                let keys = [CNContactThumbnailImageDataKey as CNKeyDescriptor, CNContactImageDataAvailableKey as CNKeyDescriptor]
                let contacts = try? CNContactStore().unifiedContacts(
                    matching: CNContact.predicateForContacts(matchingEmailAddress: key), keysToFetch: keys)
                found = contacts?.first(where: { $0.imageDataAvailable })?.thumbnailImageData
            }
            if found == nil { found = MailPeople.shared.owner(of: key)?.card.imageData.flatMap { PersonPhotos.small($0) } }
            return (Self.store(found, for: key), found)
        }.value
        // Same answer as the file the badge already shows: nothing to repaint.
        guard changed.0 || cache[key] == nil else { return }
        cache[key] = .some(changed.1.flatMap(BadgeCache.image))
        // One repaint for a burst of answers, not one per address.
        if arrived.isEmpty {
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                let keys = arrived
                arrived = []
                keys.forEach(ticks.changed)
            }
        }
        arrived.insert(key)
    }

    /// Writes the answer; `true` if it differs from what was on disk.
    nonisolated private static func store(_ photo: Data?, for key: String) -> Bool {
        let name = BadgeCache.hashed(key)
        let image = folder.appendingPathComponent("\(name).img")
        let none = folder.appendingPathComponent("\(name).none")
        let fm = FileManager.default
        if let photo {
            let same = (try? Data(contentsOf: image)) == photo
            try? fm.removeItem(at: none)
            // Rewritten even when the same, so the file stays young and is not pruned.
            try? photo.write(to: image, options: .atomic)
            return !same
        }
        let same = fm.fileExists(atPath: none.path)
        try? fm.removeItem(at: image)
        try? Data().write(to: none)
        return !same
    }
}

/// One person: their photo, or initials on a colour that is theirs every time.
struct AvatarCircle: View {
    let address: String
    var name: String = ""
    let diameter: CGFloat
    /// A person on an event, never a firm: initials even when the address has a logo.
    var person = false
    @State private var photos = ContactPhotos.shared
    @State private var brands = BrandLogos.shared

    var body: some View {
        let photo = photos.photo(for: address)
        // A person's own photo first; else the company's logo; else initials.
        let logo = photo == nil && !person ? brands.logo(forAddress: address) : nil
        // A company with neither: Apple Mail's building on a pale blue square.
        let company = photo == nil && logo == nil && !person && Self.isCompany(name: name, address: address)
        ZStack {
            if let photo {
                photo.resizable().scaledToFill()
            } else if let logo {
                if logo.transparent {
                    Color.white
                    logo.image.resizable().scaledToFit().padding(diameter * 0.12)
                } else {
                    logo.image.resizable().scaledToFill()
                }
            } else if company {
                // Measured from Apple Mail (3×), against the same reading of our own screen.
                Color(red: 0.702, green: 0.780, blue: 0.895)
                CompanyGlyph().fill(.white, style: FillStyle(eoFill: true))
            } else {
                LinearGradient(colors: Self.colors(for: address), startPoint: .top, endPoint: .bottom)
                Text(Self.initials(name: name, address: address))
                    .font(.system(size: diameter * 0.40, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .minimumScaleFactor(0.5)
            }
        }
        .frame(width: diameter, height: diameter)
        .clipShape(company
                   ? AnyShape(RoundedRectangle(cornerRadius: diameter * 0.22, style: .continuous))
                   : logo != nil && photo == nil
                   ? AnyShape(RoundedRectangle(cornerRadius: diameter * 0.24, style: .continuous))
                   : AnyShape(Circle()))
        .overlay {
            if logo != nil && photo == nil {
                RoundedRectangle(cornerRadius: diameter * 0.24, style: .continuous)
                    .stroke(Color.primary.opacity(0.10), lineWidth: 0.5)
            }
        }
    }

    /// A sender that is a company, not a person: an address no one writes from
    /// by hand (noreply, info, support …) or a name with a company's ending.
    static func isCompany(name: String, address: String) -> Bool {
        let local = (address.split(separator: "@").first.map(String.init) ?? "").lowercased()
        let machine = #"^(no-?reply|do-?not-?reply|donotreply|noreply[\w.-]*|info|support|service|services|hello|hi|team|news|newsletter|"#
            + #"notifications?|notify|alerts?|mailer|mail|updates?|marketing|billing|invoices?|orders?|shop|store|sales|"#
            + #"accounts?|security|help|contact|customer[\w.-]*|kundenservice|bestellung|versand[\w.-]*|shipment[\w.-]*|"#
            + #"order-?update|digitalorder[\w.-]*|bestellbestaetigung|versandbestaetigung|auto-?confirm|confirm|verify|welcome)$"#
        if local.range(of: machine, options: .regularExpression) != nil { return true }
        return name.range(of: #"\b(gmbh|ag|inc\.?|ltd\.?|llc|plc|s\.?a\.?r\.?l|bank|sparkasse|versicherung|corp\.?|co\.)$"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func initials(name: String, address: String) -> String {
        let source = name.trimmingCharacters(in: .whitespaces).isEmpty
            ? String(address.split(separator: "@").first ?? "")
            : name
        let words = source.split(whereSeparator: { " .-_".contains($0) }).filter { !$0.isEmpty }
        let letters = words.prefix(2).compactMap { $0.first }
        return letters.isEmpty ? "?" : String(letters).uppercased()
    }

    /// Soft, distinct pairs; which one is picked depends only on the address.
    static func colors(for address: String) -> [Color] {
        let palette: [(Color, Color)] = [
            (Color(red: 0.99, green: 0.55, blue: 0.45), Color(red: 0.93, green: 0.35, blue: 0.40)),
            (Color(red: 0.99, green: 0.73, blue: 0.33), Color(red: 0.96, green: 0.55, blue: 0.20)),
            (Color(red: 0.45, green: 0.80, blue: 0.50), Color(red: 0.22, green: 0.65, blue: 0.45)),
            (Color(red: 0.40, green: 0.80, blue: 0.85), Color(red: 0.20, green: 0.60, blue: 0.80)),
            (Color(red: 0.45, green: 0.62, blue: 0.99), Color(red: 0.30, green: 0.40, blue: 0.92)),
            (Color(red: 0.72, green: 0.52, blue: 0.95), Color(red: 0.55, green: 0.33, blue: 0.85)),
            (Color(red: 0.95, green: 0.53, blue: 0.78), Color(red: 0.86, green: 0.33, blue: 0.62)),
        ]
        var h: UInt32 = 5381
        for u in address.lowercased().utf8 { h = h &* 33 &+ UInt32(u) }
        let pair = palette[Int(h % UInt32(palette.count))]
        return [pair.0, pair.1]
    }
}

/// The contact badge of a message or conversation.
///
/// * Only one other person (a message just received, or just sent): one circle.
/// * Two: the sender top left, the other one bottom right.
/// * Three or more: the sender top left, then recipients — right, in the middle,
///   and bottom left.
struct AvatarCluster: View {
    struct Person: Hashable {
        let address: String
        let name: String
    }

    let people: [Person]
    var size: CGFloat = 44
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let ring = scheme == .dark ? Color.black : Color.white
        ZStack(alignment: .topLeading) {
            switch min(people.count, 3) {
            case 0:
                AvatarCircle(address: "?", diameter: size)
            case 1:
                circle(people[0], size, ring: ring, ringed: false)
            case 2:
                // Small enough that each badge's logo or letters stay in view,
                // not hidden under the one on top.
                let d = size * 0.62
                // The other one first, so the sender sits on top.
                circle(people[1], d, ring: ring)
                    .offset(x: size - d, y: size - d)
                circle(people[0], d, ring: ring)
            default:
                let d = size * 0.54
                circle(people[2], d, ring: ring)
                    .offset(x: 0, y: size - d)
                circle(people[1], d, ring: ring)
                    .offset(x: size - d, y: (size - d) / 2)
                circle(people[0], d, ring: ring)
            }
        }
        .frame(width: size, height: size, alignment: .topLeading)
        .accessibilityHidden(true)
    }

    private func circle(_ p: Person, _ d: CGFloat, ring: Color, ringed: Bool = true) -> some View {
        AvatarCircle(address: p.address, name: p.name, diameter: d)
            .overlay(Circle().stroke(ring, lineWidth: ringed ? max(1.5, size * 0.04) : 0))
    }

    /// Who to show for a message: everyone but the person using the app, the
    /// sender first. For mail the person sent themselves, the recipients.
    static func people(for message: MessageHeader, myAddress: String) -> [Person] {
        func list(_ csv: String) -> [Person] {
            csv.split(separator: ",").map { Person(address: $0.trimmingCharacters(in: .whitespaces), name: "") }
                .filter { !$0.address.isEmpty }
        }
        let from = Person(address: message.fromAddr, name: message.fromName)
        var ordered = [from] + list(message.toAddrs) + list(message.ccAddrs)
        var seen = Set<String>()
        ordered = ordered.filter { seen.insert($0.address.lowercased()).inserted }
        let others = ordered.filter { !OwnAddresses.isMine($0.address, mailbox: myAddress) }
        return others.isEmpty ? [from] : others
    }

    /// A conversation: the newest message's sender first, then everyone else who
    /// took part, in the order they appear.
    static func people(for thread: MessageThread, myAddress: String) -> [Person] {
        var out: [Person] = []
        var seen = Set<String>()
        for message in thread.messages {
            for p in people(for: message, myAddress: myAddress) where seen.insert(p.address.lowercased()).inserted {
                out.append(p)
            }
        }
        return out
    }
}

/// The three buildings Apple Mail draws for a company that has no picture. Not an
/// SF Symbol: traced from Apple's 44 pt avatar at 3× (132 px), in those pixels.
struct CompanyGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let k = rect.width / 132
        func r(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) -> CGRect {
            CGRect(x: rect.minX + x0 * k, y: rect.minY + y0 * k, width: (x1 - x0) * k, height: (y1 - y0) * k)
        }
        var p = Path()
        // Left: a sign on two legs over a low house with two windows and a door.
        p.addRect(r(34, 52, 53, 60))
        p.addRect(r(37, 60, 40, 65)); p.addRect(r(46, 60, 49, 65))
        p.addRect(r(33, 65, 53, 90))
        p.addRect(r(37, 68, 41, 74)); p.addRect(r(45, 68, 49, 74))
        p.addRect(r(37, 80, 49, 90))
        // Middle: the tower, a step on top, four rows of windows and an arched door.
        p.addRect(r(59, 32, 73, 36))
        p.addRect(r(56, 36, 76, 90))
        for y in [(42.0, 46.0), (50, 56), (60, 64), (68, 74)] {
            p.addRect(r(60, y.0, 64, y.1)); p.addRect(r(68, y.0, 72, y.1))
        }
        var door = Path()
        door.move(to: CGPoint(x: rect.minX + 61 * k, y: rect.minY + 90 * k))
        door.addLine(to: CGPoint(x: rect.minX + 61 * k, y: rect.minY + 84 * k))
        door.addArc(center: CGPoint(x: rect.minX + 66 * k, y: rect.minY + 84 * k), radius: 5 * k,
                    startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        door.addLine(to: CGPoint(x: rect.minX + 71 * k, y: rect.minY + 90 * k))
        door.closeSubpath()
        p.addPath(door)
        // Right: an antenna on a block over a house with two windows and a door.
        p.addRect(r(87.5, 36, 89.5, 48))
        p.addRect(r(84, 48, 94, 56))
        p.addRect(r(79, 56, 99, 90))
        p.addRect(r(83, 60, 86, 64)); p.addRect(r(91, 60, 94, 64))
        p.addRect(r(83, 68, 86, 74)); p.addRect(r(91, 68, 94, 74))
        p.addRect(r(83, 80, 94, 90))
        // The ground.
        p.addRect(r(29, 90, 103, 93))
        return p
    }
}
