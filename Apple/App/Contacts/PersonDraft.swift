import Contacts
import Foundation

/// Which card is written on: a new one, or this one.
struct PersonForm: Identifiable {
    let id = UUID()
    var card: CNContact?
    /// The id the card is known by; one from a mailbox has another than the system would give it.
    var person: String?
    /// The list and the account a new card goes into.
    var list: String?
    var account: String?
    /// What is known of a new person already.
    var name = "", address = "", phone = ""

    init(card: CNContact, person: String) { (self.card, self.person) = (card, person) }
    @MainActor init(in place: PeoplePlace) {
        list = place.group
        if case .account(let id) = place { account = id }
    }
    init(list: String? = nil, name: String = "", address: String = "", phone: String = "") {
        (self.list, self.name, self.address, self.phone) = (list, name, address, phone)
    }
}

/// The names a card can have, in the order Apple's page has them.
enum PersonName: String, CaseIterable, Identifiable {
    case prefix, given, phoneticGiven, middle, phoneticMiddle, family, phoneticFamily, maiden, suffix, nick, job, department, company, phoneticCompany
    var id: String { rawValue }
    static let always: Set<PersonName> = [.given, .family, .company]

    var title: String {
        switch self {
        case .prefix: String(localized: "Префикс")
        case .given: String(localized: "contact.given", defaultValue: "Имя")
        case .phoneticGiven: String(localized: "Фонетическое имя")
        case .middle: String(localized: "contact.middle", defaultValue: "Отчество")
        case .phoneticMiddle: String(localized: "Фонетическое отчество")
        case .family: String(localized: "Фамилия")
        case .phoneticFamily: String(localized: "Фонетическая фамилия")
        case .maiden: String(localized: "Девичья фамилия")
        case .suffix: String(localized: "Суффикс")
        case .nick: String(localized: "Псевдоним")
        case .job: String(localized: "Должность")
        case .department: String(localized: "Отдел")
        case .company: String(localized: "Компания")
        case .phoneticCompany: String(localized: "Фонетическое название компании")
        }
    }

    var path: ReferenceWritableKeyPath<CNMutableContact, String> {
        switch self {
        case .prefix: \.namePrefix
        case .given: \.givenName
        case .phoneticGiven: \.phoneticGivenName
        case .middle: \.middleName
        case .phoneticMiddle: \.phoneticMiddleName
        case .family: \.familyName
        case .phoneticFamily: \.phoneticFamilyName
        case .maiden: \.previousFamilyName
        case .suffix: \.nameSuffix
        case .nick: \.nickname
        case .job: \.jobTitle
        case .department: \.departmentName
        case .company: \.organizationName
        case .phoneticCompany: \.phoneticOrganizationName
        }
    }
}

/// A card while it is written on: plain values the fields can hold, put back into the system's card at the end.
struct PersonDraft: Equatable {
    struct Row: Identifiable, Equatable {
        var id = UUID().uuidString
        var label: String?
        var text = ""
    }
    struct Place: Identifiable, Equatable {
        var id = UUID().uuidString
        var label: String? = CNLabelHome
        var street = "", city = "", state = "", zip = "", country = "", code = ""
        var isEmpty: Bool { (street + city + state + zip).trimmed.isEmpty }
    }
    struct Day: Identifiable, Equatable {
        var id = UUID().uuidString
        var label: String? = CNLabelDateAnniversary
        var date = DateComponents()
    }
    enum Photo: Equatable { case same, none, new(Data) }

    var names: [PersonName: String] = [:]
    var phones: [Row] = [], emails: [Row] = [], sites: [Row] = [], relations: [Row] = []
    /// The label is the service.
    var profiles: [Row] = [], messengers: [Row] = []
    var places: [Place] = [], days: [Day] = []
    var birthday: DateComponents?
    var photo = Photo.same
    var lists: Set<String> = []

    init(_ c: CNContact?, form: PersonForm, lists: Set<String>) {
        self.lists = lists
        guard let c else {
            let name = form.name.trimmed.split(separator: " ", maxSplits: 1).map(String.init)
            names[.given] = name.first ?? ""
            names[.family] = name.count > 1 ? name[1] : ""
            if !form.address.isEmpty { emails = [Row(label: CNLabelHome, text: form.address)] }
            if !form.phone.isEmpty { phones = [Row(label: CNLabelPhoneNumberMobile, text: form.phone)] }
            return
        }
        if let m = c.mutableCopy() as? CNMutableContact { for n in PersonName.allCases { names[n] = m[keyPath: n.path] } }
        phones = c.phoneNumbers.map { Row(id: $0.identifier, label: $0.label, text: $0.value.stringValue) }
        emails = c.emailAddresses.map { Row(id: $0.identifier, label: $0.label, text: $0.value as String) }
        sites = c.urlAddresses.map { Row(id: $0.identifier, label: $0.label, text: $0.value as String) }
        relations = c.contactRelations.map { Row(id: $0.identifier, label: $0.label, text: $0.value.name) }
        profiles = c.socialProfiles.map { Row(id: $0.identifier, label: $0.value.service, text: $0.value.username.nonEmpty ?? $0.value.urlString) }
        messengers = c.instantMessageAddresses.map { Row(id: $0.identifier, label: $0.value.service, text: $0.value.username) }
        places = c.postalAddresses.map {
            let a = $0.value
            return Place(id: $0.identifier, label: $0.label, street: a.street, city: a.city, state: a.state, zip: a.postalCode, country: a.country, code: a.isoCountryCode)
        }
        days = c.dates.map { Day(id: $0.identifier, label: $0.label, date: Self.plain($0.value as DateComponents)) }
        birthday = c.birthday.map(Self.plain)
        // What a letter brings, unless the card has it.
        if !form.address.isEmpty, !emails.contains(where: { $0.text.caseInsensitiveCompare(form.address) == .orderedSame }) { emails.append(Row(label: CNLabelOther, text: form.address)) }
        if !form.phone.isEmpty, !phones.contains(where: { KnownPeople.tail($0.text) == KnownPeople.tail(form.phone) }) { phones.append(Row(label: CNLabelPhoneNumberMobile, text: form.phone)) }
    }

    /// Without the calendar and zone the system adds: two equal days are equal.
    private static func plain(_ d: DateComponents) -> DateComponents { DateComponents(year: d.year == 1604 ? nil : d.year, month: d.month, day: d.day) }

    var isEmpty: Bool {
        names.values.allSatisfy { $0.trimmed.isEmpty } && (phones + emails + sites + relations + profiles + messengers).allSatisfy { $0.text.trimmed.isEmpty }
            && places.allSatisfy(\.isEmpty) && birthday == nil && days.isEmpty
    }

    var initials: String {
        let g = names[.given]?.trimmed.first, f = names[.family]?.trimmed.first
        let both = [g, f].compactMap { $0 }.map { String($0) }.joined()
        return (both.nonEmpty ?? names[.company]?.trimmed.first.map { String($0) } ?? "").uppercased()
    }

    /// Puts what was written into the card; rows left empty are not kept, and an untouched value stays the very same.
    func write(to m: CNMutableContact) {
        for n in PersonName.allCases {
            let to = names[n, default: ""].trimmed
            if m[keyPath: n.path] != to { m[keyPath: n.path] = to }
        }
        m.phoneNumbers = values(phones, m.phoneNumbers) { old, text in old?.stringValue == text ? old! : CNPhoneNumber(stringValue: text) }
        m.emailAddresses = values(emails, m.emailAddresses) { _, text in text as NSString }
        m.urlAddresses = values(sites, m.urlAddresses) { _, text in text as NSString }
        m.contactRelations = values(relations, m.contactRelations) { old, text in old?.name == text ? old! : CNContactRelation(name: text) }
        m.socialProfiles = values(profiles, m.socialProfiles, label: { _ in nil }) { [profiles] old, text in
            let service = profiles.first { $0.text.trimmed == text }?.label
            if let old, old.service == service, (old.username.nonEmpty ?? old.urlString) == text { return old }
            return CNSocialProfile(urlString: text.contains("://") ? text : nil, username: text.contains("://") ? nil : text, userIdentifier: nil, service: service)
        }
        m.instantMessageAddresses = values(messengers, m.instantMessageAddresses, label: { _ in nil }) { [messengers] old, text in
            let service = messengers.first { $0.text.trimmed == text }?.label ?? ""
            return old?.service == service && old?.username == text ? old! : CNInstantMessageAddress(username: text, service: service)
        }
        m.postalAddresses = places.filter { !$0.isEmpty }.map { p in
            let old = m.postalAddresses.first { $0.identifier == p.id }
            let a = (old?.value.mutableCopy() as? CNMutablePostalAddress) ?? CNMutablePostalAddress()
            (a.street, a.city, a.state, a.postalCode, a.country, a.isoCountryCode) = (p.street.trimmed, p.city.trimmed, p.state.trimmed, p.zip.trimmed, p.country, p.code)
            return old?.settingLabel(p.label, value: a) ?? CNLabeledValue(label: p.label, value: a)
        }
        m.dates = days.filter { $0.date.day != nil }.map { d in
            let value = Self.whole(d.date) as NSDateComponents
            return m.dates.first { $0.identifier == d.id }?.settingLabel(d.label, value: value) ?? CNLabeledValue(label: d.label, value: value)
        }
        if birthday != m.birthday.map(Self.plain) { m.birthday = birthday.map(Self.whole) }
        switch photo {
        case .same: break
        case .none: m.imageData = nil
        case .new(let data): m.imageData = data
        }
        if m.givenName.isEmpty && m.familyName.isEmpty && !m.organizationName.isEmpty { m.contactType = .organization } else if m.contactType == .organization && !(m.givenName + m.familyName).isEmpty { m.contactType = .person }
    }

    private static func whole(_ d: DateComponents) -> DateComponents {
        var out = d
        out.calendar = Calendar(identifier: .gregorian)
        return out
    }

    private func values<V: NSCopying & NSSecureCoding>(_ rows: [Row], _ old: [CNLabeledValue<V>], label: (Row) -> String? = { $0.label }, _ make: (V?, String) -> V) -> [CNLabeledValue<V>] {
        rows.compactMap { r in
            let text = r.text.trimmed
            guard !text.isEmpty else { return nil }
            guard let was = old.first(where: { $0.identifier == r.id }) else { return CNLabeledValue(label: label(r), value: make(nil, text)) }
            return was.settingLabel(label(r) ?? was.label, value: make(was.value, text))
        }
    }
}

/// Beside the button "Message", which writes an SMS, a letter needs a word of its own in most languages.
enum PersonWords {
    static var mail: String { String(localized: "contact.mail", defaultValue: "Письмо", comment: "A button that writes an email to a contact") }
    static var letters: String { String(localized: "contact.letters", defaultValue: "Письма", comment: "Emails exchanged with a contact") }
}
