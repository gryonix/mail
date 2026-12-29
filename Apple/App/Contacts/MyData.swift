import Contacts
import SwiftUI

/// The person's own card. What the app knows about the person comes from it: the name under new
/// letters, the own addresses, Home and Work for reminders. It is one of the contacts, by default in the app's own book.
@MainActor
enum MyCard {
    /// A card of the app's own book is the same on every device, and so is its id: this one goes to iCloud.
    static let ownKey = "myCardOwn"
    /// A card of a mailbox or of Apple's Contacts: the id means something on this device only.
    private static let idKey = "myCardContactID"
    nonisolated static let nameKey = "myCardName", mailsKey = "myCardMails"
    /// The address of the card that was last taken, so that a place set elsewhere is not undone.
    private static func takenKey(_ p: SavedPlace) -> String { "myCardTaken." + p.rawValue }

    static var chosenID: String? { UserDefaults.standard.string(forKey: idKey) ?? UserDefaults.standard.string(forKey: ownKey) }
    static func choose(_ id: String?) {
        let d = UserDefaults.standard, own = id.flatMap(MailPeople.parts)?.account == ContactsMail.own
        d.set(own ? nil : id, forKey: idKey)
        if own || id == nil { d.set(id, forKey: ownKey) }
    }
    static var name: String { UserDefaults.standard.string(forKey: nameKey) ?? "" }
    nonisolated static var mails: [String] { UserDefaults.standard.stringArray(forKey: mailsKey) ?? [] }

    private static let labels = [(CNLabelHome, SavedPlace.home), (CNLabelWork, SavedPlace.work)]

    /// Takes over what the card says now. Called whenever the contacts were read.
    static func follow() async {
        let d = UserDefaults.standard
        guard let id = PeopleStore.shared.myID, let card = await PeopleStore.shared.full(id) else { return }
        func keep(_ value: Any, _ key: String) { if (d.object(forKey: key) as? NSObject)?.isEqual(value) != true { d.set(value, forKey: key) } }
        keep(CNContactFormatter.string(from: card, style: .fullName) ?? "", nameKey)
        keep(card.emailAddresses.map { ($0.value as String).lowercased() }, mailsKey)
        for (label, place) in labels {
            guard let value = card.postalAddresses.first(where: { $0.label == label })?.value else { continue }
            let text = CNPostalAddressFormatter.string(from: value, style: .mailingAddress).split(separator: "\n").joined(separator: ", ")
            guard !text.isEmpty, text != d.string(forKey: takenKey(place)) else { continue }
            d.set(text, forKey: takenKey(place))
            if text != place.address { place.takeAddress(text) }
        }
    }

    /// Home or Work was set on the map: the card has it too.
    static func put(_ place: SavedPlace, _ address: String) async {
        guard let label = labels.first(where: { $0.1 == place })?.0, let id = PeopleStore.shared.myID, ContactsMail.shared.canChange(id),
              let card = await PeopleStore.shared.full(id)?.mutableCopy() as? CNMutableContact else { return }
        let postal = CNMutablePostalAddress()
        postal.street = address
        card.postalAddresses = card.postalAddresses.filter { $0.label != label } + [CNLabeledValue(label: label, value: postal)]
        UserDefaults.standard.set(address, forKey: takenKey(place))
        _ = await PeopleStore.shared.save(card, id: id, photo: .same, lists: ([], []), account: MailPeople.parts(id)?.account)
    }
}

/// "My Data": simply the person's own card. Without one it is made or chosen here.
struct MyDataPage: View {
    @Environment(MailStore.self) private var mail
    @State private var store = PeopleStore.shared
    @State private var form: PersonForm?
    @State private var choosing = false

    var body: some View {
        Group {
            if let id = store.myID, store.person(id) != nil {
                PersonCard(id: id, close: {}, other: { mail.requestedTab = "contacts"; store.pendingOpen = $0 })
            } else if !store.loaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("Моя карточка", systemImage: "person.text.rectangle")
                } description: {
                    Text("Из неё берутся ваше имя для новых ящиков, свои адреса, «Дом» и «Работа» для напоминаний.")
                } actions: {
                    Button("Создать мою карточку") { form = new }.buttonStyle(.glassProminent).accessibilityIdentifier("myData.new")
                    if !store.people.isEmpty { Button("Выбрать из контактов") { choosing = true } }
                }
            }
        }
        .task { await store.load() }
        .sheet(item: $form) { f in
            PersonEditor(form: f) { id in
                // The card goes into the app's own book: without it there would be nothing to show.
                if MailPeople.parts(id)?.account == ContactsMail.own { store.setDevice(true) }
                store.myID = id
                store.again()
            }
        }
        .sheet(isPresented: $choosing) { MyCardChoice { store.myID = $0; store.again() } }
    }

    /// What the mailboxes know already.
    private var new: PersonForm {
        var f = PersonForm(name: mail.allAccounts.lazy.map(\.displayName).first { !$0.isEmpty } ?? "", address: mail.allAccounts.first?.email ?? "")
        f.account = ContactsMail.own
        return f
    }
}

private struct MyCardChoice: View {
    let chosen: (String) -> Void
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let store = PeopleStore.shared
        NavigationStack {
            List(query.isEmpty ? store.people : store.found(store.people, query).flatMap(\.people)) { p in
                Button { Haptics.play(.success); chosen(p.id); dismiss() } label: {
                    HStack(spacing: 12) { PersonAvatar(person: p, size: 36); Text(p.title); Spacer(minLength: 0) }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .searchable(text: $query)
            .navigationTitle("Моя карточка")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() }.accessibilityLabel("Отмена") } }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 480)
        #endif
    }
}

/// Its line, at the top of the settings.
struct MyDataLine: View {
    @State private var store = PeopleStore.shared

    var body: some View {
        let me = store.myID.flatMap(store.person)
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text("Мои данные").lineLimit(1)
                Text(me?.title ?? String(localized: "Моя карточка")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        } icon: {
            if let me { PersonAvatar(person: me, size: Self.side) } else { PictureTile(symbol: "person.text.rectangle", tint: .gray) }
        }
        .task { await store.load() }
    }

    #if os(macOS)
    private static let side: CGFloat = 22
    #else
    private static let side: CGFloat = 29
    #endif
}
