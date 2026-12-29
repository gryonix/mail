import Contacts
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// A telephone number or a mail address a letter names.
struct LetterContact: Equatable, Hashable, Sendable {
    enum Kind: Sendable { case phone, mail }
    let kind: Kind
    /// As the letter writes it.
    let said: String
    let value: String
    /// The name in front of an address: "Anna Berg <anna@…>".
    var name = ""

    /// What the app can do with it.
    enum Act: Sendable { case use, message, open(String), create, update(String), add, copy }

    init(_ kind: Kind, said: String, value: String, name: String = "") { (self.kind, self.said, self.value, self.name) = (kind, said, value, name) }

    /// Of a link the sender made: "tel:…" and "mailto:…".
    init?(_ url: URL) {
        let text = url.absoluteString, rest = text.drop { $0 != ":" }.dropFirst().prefix { $0 != "?" }
        guard let value = String(rest).removingPercentEncoding?.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")), !value.isEmpty else { return nil }
        switch url.scheme?.lowercased() {
        case "tel": self.init(.phone, said: value, value: value)
        case "mailto" where value.contains("@") && !value.contains(","): self.init(.mail, said: value, value: value)
        default: return nil
        }
    }

    // MARK: Finding them

    /// The numbers and addresses in a letter's words, each once.
    static func find(in text: String) -> [LetterContact] {
        let text = String(text.prefix(40_000))
        let types: NSTextCheckingResult.CheckingType = [.link, .phoneNumber]
        guard let find = try? NSDataDetector(types: types.rawValue) else { return [] }
        var out: [LetterContact] = [], known: Set<String> = []
        for m in find.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let r = Range(m.range, in: text) else { continue }
            let said = String(text[r]), line = text[text.lineRange(for: r)], before = String(line[..<r.lowerBound])
            guard !said.contains(where: \.isNewline) else { continue }
            var one: LetterContact?
            if m.resultType == .phoneNumber, let number = m.phoneNumber, isPhone(said, before: before) {
                one = LetterContact(.phone, said: said, value: number)
            } else if let url = m.url, url.scheme?.lowercased() == "mailto", let c = LetterContact(url), c.kind == .mail {
                one = LetterContact(.mail, said: said, value: c.value, name: name(before))
            }
            guard let one, known.insert(one.kind == .phone ? KnownPeople.tail(one.value) : one.value.lowercased()).inserted else { continue }
            out.append(one)
            if out.count == 30 { break }
        }
        return out
    }

    /// The system takes order numbers and accounts for telephones too.
    private static func isPhone(_ said: String, before: String) -> Bool {
        let digits = said.filter(\.isNumber).count, first = said.first
        guard (6...15).contains(digits), said.range(of: #"^\s*\d{1,4}[./-]\d{1,2}[./-]\d{1,4}\s*$"#, options: .regularExpression) == nil else { return false }
        if before.range(of: #"(iban|konto|account|order|bestell|rechnung|invoice|kunden|customer|tracking|sendung|ref|nummer der|заказ|счет|счёт|рахун|замовл|commande|facture|pedido|factura|ordine|fattura|zamówien|faktur)\p{L}*[^\p{L}]{0,6}(nr|no|number|nummer|№|id)?[.:#\s]*$"#, options: [.regularExpression, .caseInsensitive]) != nil { return false }
        return first == "+" || first == "0" || first == "(" || before.range(of: #"(tel|phone|mobil|handy|cell|fon|тел|моб|call|звон|дзвон|whatsapp|viber|telegram|appel)[^\d]{0,20}$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func name(_ before: String) -> String {
        guard let r = before.range(of: #"(\p{Lu}[\p{L}'’-]+)( \p{Lu}[\p{L}'’.-]+){1,2}"?\s*[<(]\s*(mailto:)?$"#, options: .regularExpression) else { return "" }
        return before[r].components(separatedBy: CharacterSet(charactersIn: "\"<(")).first?.trimmingCharacters(in: .whitespaces) ?? ""
    }

    /// The sender's own number: the first one of the signature. That begins with the sender's name; without the name only
    /// the last lines are taken for it, since a number in the letter itself may be anybody's. Not a fax.
    static func ownNumber(in words: String, name: String) -> String {
        let lines = words.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.hasPrefix(">") && !$0.allSatisfy(\.isWhitespace) }.suffix(10)
        let names = name.split(whereSeparator: \.isWhitespace).map(String.init).filter { $0.count > 2 }
        let signed = lines.lastIndex { line in !names.isEmpty && line.count < 80 && names.contains { line.localizedCaseInsensitiveContains($0) } && !line.contains("@") }
        let end = (signed.map { lines[$0...] } ?? lines.suffix(3)).filter { $0.range(of: #"\bfax\b|факс"#, options: [.regularExpression, .caseInsensitive]) == nil }
        return find(in: end.joined(separator: "\n")).first { $0.kind == .phone }?.value ?? ""
    }

    // MARK: Doing something with them

    @MainActor func use() { if kind == .phone { PersonDo.call(value) } else { MailStore.shared.compose(to: [value]) } }
}

/// A piece of the letter's words that can be touched, and the link put on it.
struct LetterMark: Equatable {
    let said: String, link: String
}

enum LetterContactLinks {
    static let scheme = "gm-who"
    static func index(_ url: URL) -> Int? { url.scheme == scheme ? Int(url.absoluteString.dropFirst(scheme.count + 1)) : nil }
}

/// Who among the contacts has a number or an address.
@MainActor
enum KnownPeople {
    struct One: Sendable { let id: String, name: String }

    nonisolated static func tail(_ number: String) -> String { String(number.filter(\.isNumber).suffix(9)) }

    /// Whether the contacts can be looked into at all: without that everybody would be a stranger.
    static var canLook: Bool { PeopleStore.shared.open }

    static func find(_ kind: LetterContact.Kind, _ value: String) async -> One? {
        #if DEBUG
        if PeopleBook.madeUp != nil { await PeopleStore.shared.load() }
        #endif
        if PeopleStore.shared.loaded, let p = PeopleStore.shared.people.first(where: { p in
            kind == .mail ? p.emails.contains { $0.text.caseInsensitiveCompare(value) == .orderedSame } : p.phones.contains { tail($0.text) == tail(value) }
        }) { return One(id: p.id, name: p.title) }
        let allowed = PeopleStore.shared.allowed
        return await Task.detached(priority: .userInitiated) { () -> One? in
            func named(_ id: String, _ c: CNContact) -> One {
                One(id: id, name: CNContactFormatter.string(from: c, style: .fullName) ?? (c.isKeyAvailable(CNContactOrganizationNameKey) ? c.organizationName : ""))
            }
            if allowed {
                let keys = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName), CNContactOrganizationNameKey as CNKeyDescriptor]
                let who = kind == .mail ? CNContact.predicateForContacts(matchingEmailAddress: value) : CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: value))
                if let c = try? CNContactStore().unifiedContacts(matching: who, keysToFetch: keys).first { return named(c.identifier, c) }
            }
            let owner = kind == .mail ? MailPeople.shared.owner(of: value)
                : MailPeople.shared.all.filter { $0.card.phoneNumbers.contains { tail($0.value.stringValue) == tail(value) } }.min { $0.id < $1.id }
            return owner.map { named($0.id, $0.card) }
        }.value
    }

    /// The card in the section "Contacts".
    static func open(_ id: String) {
        PeopleStore.shared.again()
        PeopleStore.shared.pendingOpen = id
        MailStore.shared.requestedTab = "contacts"
    }
}

// MARK: The menu

/// What a number or an address of a letter offers when it is held (on the Mac, clicked).
@MainActor
enum LetterContactMenu {
    struct Item { let title: String, detail: String, symbol: String, act: LetterContact.Act }

    /// In groups with a line between them.
    static func items(_ c: LetterContact, sender: String) async -> [[Item]] {
        let known = await KnownPeople.find(c.kind, c.value)
        let writer = known == nil && !sender.isEmpty ? await KnownPeople.find(.mail, sender) : nil
        func item(_ title: String.LocalizationValue, _ symbol: String, _ act: LetterContact.Act, _ detail: String = "") -> Item {
            Item(title: String(localized: title), detail: detail, symbol: symbol, act: act)
        }
        var who: [Item] = []
        if let known { who.append(item("Открыть контакт", "person.crop.circle", .open(known.id), known.name)) } else {
            who.append(item("Создать контакт", "person.crop.circle.badge.plus", .create))
            if let writer, ContactsMail.shared.canChange(writer.id) { who.append(item("Обновить контакт", "person.crop.circle.badge.checkmark", .update(writer.id), writer.name)) }
        }
        who.append(item("Добавить к контакту", "person.crop.circle.badge.checkmark", .add))
        return [c.kind == .phone ? [item("Позвонить", "phone", .use), item("Сообщение", "message", .message)] : [item("Написать", "envelope", .use)],
                who, [item("Скопировать", "doc.on.doc", .copy)]]
    }

    #if os(iOS)
    static func menu(_ c: LetterContact, sender: String, _ run: @escaping (LetterContact.Act) -> Void) async -> UIMenu {
        UIMenu(title: c.value, children: await items(c, sender: sender).map { group in
            UIMenu(options: .displayInline, children: group.map { i in
                UIAction(title: i.title, subtitle: i.detail.isEmpty ? nil : i.detail, image: UIImage(systemName: i.symbol)) { _ in run(i.act) }
            })
        })
    }
    #else
    static func show(_ c: LetterContact, sender: String, in view: NSView, _ run: @escaping (LetterContact.Act) -> Void) {
        let at = view.window.map { view.convert($0.mouseLocationOutsideOfEventStream, from: nil) } ?? .zero
        Task {
            let menu = NSMenu()
            menu.autoenablesItems = false
            for group in await items(c, sender: sender) {
                if !menu.items.isEmpty { menu.addItem(.separator()) }
                for i in group { menu.addItem(ActItem(i, run)) }
            }
            menu.popUp(positioning: nil, at: at, in: view)
        }
    }

    private final class ActItem: NSMenuItem {
        private let run: () -> Void
        init(_ i: Item, _ run: @escaping (LetterContact.Act) -> Void) {
            self.run = { run(i.act) }
            super.init(title: i.title, action: #selector(chosen), keyEquivalent: "")
            target = self
            image = NSImage(systemSymbolName: i.symbol, accessibilityDescription: nil)
            if !i.detail.isEmpty { subtitle = i.detail }
        }
        required init(coder: NSCoder) { fatalError() }
        @objc private func chosen() { run() }
    }
    #endif
}

// MARK: Into the contacts

/// Something of a letter that is to go into the contacts, and where.
struct KeepContact: Identifiable, Equatable {
    enum Way: Equatable { case create, choose, update(String) }
    let id = UUID()
    var name = "", address = "", phone = ""
    var way = Way.create

    init(name: String = "", address: String = "", phone: String = "", way: Way = .create) { (self.name, self.address, self.phone, self.way) = (name, address, phone, way) }
    init(_ c: LetterContact, _ way: Way) { self.init(name: c.name, address: c.kind == .mail ? c.value : "", phone: c.kind == .phone ? c.value : "", way: way) }
}

/// A new card with what is known, or the card of somebody who is there already with the new line on it: either is
/// looked over and saved by the person.
struct KeepsContacts: ViewModifier {
    @Binding var asked: KeepContact?
    var saved: (String) -> Void = { _ in }
    @State private var choosing: KeepContact?
    @State private var chosen: (KeepContact, String)?
    @State private var form: PersonForm?

    func body(content: Content) -> some View {
        content
            .onChange(of: asked) { _, now in
                guard let now else { return }
                asked = nil
                switch now.way {
                case .create: form = PersonForm(name: now.name, address: now.address, phone: now.phone)
                case .choose: choosing = now
                case .update(let id): Task { await change(id, now) }
                }
            }
            .sheet(item: $choosing, onDismiss: {
                guard let (what, id) = chosen else { return }
                chosen = nil
                Task { await change(id, what) }
            }) { what in PersonPick(without: nil, fits: { ContactsMail.shared.canChange($0.id) }) { chosen = (what, $0.id) } }
            .sheet(item: $form) { f in PersonEditor(form: f) { saved($0) } }
    }

    private func change(_ id: String, _ what: KeepContact) async {
        guard let card = await PeopleStore.shared.full(id) else { return MailStore.shared.report(message: String(localized: "Изменить контакты не удалось")) }
        var f = PersonForm(card: card, person: id)
        (f.address, f.phone) = (what.address, what.phone)
        form = f
    }
}

// MARK: Somebody new

/// "The sender is not in your contacts", with a way in. Only for letters of people, and until it is closed.
struct NewPersonBanner: View {
    let message: MessageHeader
    /// The letter's words, for the number in its signature.
    let words: String
    @Binding var keep: KeepContact?
    @AppStorage(Self.key) private var closed = ""
    static let key = "dismissedNewPeople"

    /// Whether the sender is a person the contacts do not know.
    static func fits(_ m: MessageHeader, mailbox: String) async -> Bool {
        let address = m.fromAddr.lowercased()
        guard address.contains("@"), KnownPeople.canLook, MailCategorizer.isPerson(m), MailCategorizer.guess(m) == .primary, !OwnAddresses.isMine(address, mailbox: mailbox),
              !MailStore.shared.accounts.contains(where: { $0.email.lowercased() == address }),
              !(UserDefaults.standard.string(forKey: key) ?? "").split(separator: ",").contains(Substring(address)) else { return false }
        return await KnownPeople.find(.mail, address) == nil
    }

    private func ask(_ way: KeepContact.Way) {
        let name = m.fromName.caseInsensitiveCompare(m.fromAddr) == .orderedSame ? "" : m.fromName
        keep = KeepContact(name: name, address: m.fromAddr, phone: way == .create ? LetterContact.ownNumber(in: words, name: name) : "", way: way)
    }
    private var m: MessageHeader { message }

    var body: some View {
        if !closed.split(separator: ",").contains(Substring(m.fromAddr.lowercased())) {
            HStack(spacing: 12) {
                Image(systemName: "person.crop.circle.badge.plus").font(.title2).foregroundStyle(.tint)
                Text("Отправителя нет в контактах.").font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Menu {
                    Button("Создать контакт", systemImage: "person.crop.circle.badge.plus") { ask(.create) }
                    Button("Добавить к контакту", systemImage: "person.crop.circle.badge.checkmark") { ask(.choose) }
                } label: {
                    // The colour is drawn and not a tint: the menu's symbols took a pale tint over and were not
                    // to be seen on black.
                    Text("Добавить").foregroundStyle(.blue).padding(.horizontal, 14).padding(.vertical, 7)
                        .background(.blue.opacity(0.18), in: Capsule()).contentShape(Capsule())
                }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .fixedSize()
                    .accessibilityIdentifier("letter.newPerson")
                Button {
                    Motion.run(Motion.smooth) { closed = (closed.split(separator: ",").suffix(500).map(String.init) + [m.fromAddr.lowercased()]).joined(separator: ",") }
                } label: {
                    Image(systemName: "xmark").font(.footnote.weight(.bold)).frame(width: 30, height: 30).background(.quaternary, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Закрыть")
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 14)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 22))
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}

extension LetterView {
    /// A text letter as a page: its numbers and days are touched and held like those of any other. No looks of its
    /// own, so it takes the app's colours.
    static func page(of text: String) -> String {
        "<gm-text>" + text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;") + "</gm-text>"
    }
}
