import Contacts
import SwiftUI

/// One contact as the lists need it. The whole card is read when it is opened.
struct PersonItem: Identifiable, Hashable, Sendable {
    let id: String
    var given = "", family = "", middle = "", prefix = "", suffix = "", nick = "", company = ""
    var isCompany = false
    var hasPhoto = false
    var phones: [Value] = []
    var emails: [Value] = []
    /// The words it is found by, folded.
    var words = ""

    struct Value: Hashable, Sendable { let label: String; let text: String }

    init(_ c: CNContact) { self.init(c, id: c.identifier) }

    init(_ c: CNContact, id: String) {
        self.id = id
        (given, family, middle, prefix, suffix, nick, company) = (c.givenName, c.familyName, c.middleName, c.namePrefix, c.nameSuffix, c.nickname, c.organizationName)
        isCompany = c.contactType == .organization
        hasPhoto = c.imageDataAvailable
        phones = c.phoneNumbers.map { Value(label: PersonLabels.name($0.label), text: $0.value.stringValue) }
        emails = c.emailAddresses.map { Value(label: PersonLabels.name($0.label), text: $0.value as String) }
        words = ([given, middle, family, nick, company, c.departmentName, c.jobTitle, c.phoneticGivenName, c.phoneticFamilyName] + emails.map(\.text)
            + phones.flatMap { [$0.text, $0.text.filter { $0.isNumber || $0 == "+" }] }).joined(separator: " ").folded
    }

    /// Two cards are one person's when they have the same name, and an address or a number in common: the way the system
    /// itself joins them. With neither of the two, the name alone says it.
    var sameName: String { [given, family, hasName ? "" : company].joined(separator: " ").folded.trimmed }
    var signs: Set<String> { Set(emails.map { $0.text.lowercased() } + phones.map { String($0.text.filter(\.isNumber).suffix(9)) }.filter { $0.count > 5 }) }
    static func same(_ a: Set<String>, _ b: Set<String>) -> Bool { a.isEmpty && b.isEmpty || !a.isDisjoint(with: b) }

    var hasName: Bool { !(given + family + middle + nick).isEmpty }
    /// Under the name: the firm, when the name is not the firm itself.
    var detail: String { hasName && !isCompany ? company : "" }

    /// The name in pieces; what the list is sorted by is drawn heavier, as in Apple's app.
    @MainActor var title: String {
        if isCompany && !company.isEmpty { return company }
        let first = [prefix, given, middle], last = [family]
        let all = (PeopleSettings.familyFirst ? last + first : first + last) + [suffix]
        let name = all.filter { !$0.isEmpty }.joined(separator: " ")
        return [name, nick, company, emails.first?.text ?? "", phones.first?.text ?? ""].first { !$0.isEmpty } ?? String(localized: "Без имени")
    }

    @MainActor var sortKey: String {
        if isCompany || !hasName { return [company, nick, emails.first?.text ?? "", phones.first?.text ?? ""].first { !$0.isEmpty } ?? "" }
        let parts = PeopleSettings.sortsByFamily ? [family, given, middle] : [given, middle, family]
        return parts.filter { !$0.isEmpty }.joined(separator: " ").nonEmpty ?? nick
    }

    var initials: String {
        if isCompany || !hasName { return company.first.map { String($0).uppercased() } ?? "" }
        return [given.first, family.first].compactMap { $0 }.map { String($0) }.joined().uppercased().nonEmpty ?? String(nick.prefix(1)).uppercased()
    }
}

extension String {
    var folded: String { folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current) }
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// The settings of the section, in the Settings app; without one it is as the system has it.
@MainActor
enum PeopleSettings {
    static let sortKey = "contactsSort", nameKey = "contactsNames", photosKey = "contactsPhotos"

    static var sortsByFamily: Bool {
        switch UserDefaults.standard.string(forKey: sortKey) {
        case "first": false
        case "last": true
        default: CNContactsUserDefaults.shared().sortOrder == .familyName
        }
    }
    static var familyFirst: Bool {
        switch UserDefaults.standard.string(forKey: nameKey) {
        case "first": false
        case "last": true
        default: CNContactFormatter.nameOrder(for: sample) == .familyNameFirst
        }
    }
    static var photos: Bool { UserDefaults.standard.object(forKey: photosKey) as? Bool ?? true }

    private static let sample: CNContact = {
        let c = CNMutableContact()
        (c.givenName, c.familyName) = ("A", "B")
        return c
    }()
}

/// What the lists of the section show.
enum PeoplePlace: Hashable, Identifiable, Codable {
    case all, account(String), group(String)
    var id: Self { self }
}

struct PeopleAccount: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    var groups: [PeopleGroup]
    var count: Int
    /// Exchange and the like have no lists.
    var hasGroups: Bool
}

struct PeopleGroup: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let account: String
    var members: Set<String>
}

/// The people of the device's own book and of the mailboxes (`ContactsMail`), and beside them those of Apple's Contacts
/// when somebody switched the lasting access on. What is changed here
/// is changed where it lies.
@MainActor @Observable
final class PeopleStore {
    static let shared = PeopleStore()

    private(set) var people: [PersonItem] = []
    private(set) var accounts: [PeopleAccount] = []
    private(set) var loaded = false
    private(set) var status = CNContactStore.authorizationStatus(for: .contacts)
    /// Rises with every change of the book: an open card is read again.
    private(set) var revision = 0
    private(set) var problem: String?
    /// A form lies over the section and tells of the problem itself.
    var writing = false
    var query = ""
    var wantsNew = false
    /// Asked for from elsewhere.
    var pendingOpen: String?
    /// The page lying over the section.
    var asking: PeopleAsk?

    @ObservationIgnored private var byID: [String: PersonItem] = [:]
    @ObservationIgnored private var inAccount: [String: Set<String>] = [:]
    /// People of a mailbox who stand in the system's book as well: among all of them they are shown once.
    @ObservationIgnored private var twins: Set<String> = []
    @ObservationIgnored private var watch: (any NSObjectProtocol)?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored let book = CNContactStore()

    private init() {}

    /// Whether the people of the device are shown, as those of a mailbox are.
    nonisolated static var deviceWanted: Bool { UserDefaults.standard.object(forKey: "ownContactsOn") as? Bool ?? true }
    private(set) var deviceOn = PeopleStore.deviceWanted
    func setDevice(_ on: Bool) {
        guard on != deviceOn else { return }
        UserDefaults.standard.set(on, forKey: "ownContactsOn")
        deviceOn = on
        loaded = false
        Task {
            await load()
            CalendarStore.shared.settingsChanged()
        }
    }

    static let systemKey = "contactsUseSystem"
    /// The lasting access to Apple's Contacts: off, except for whoever has them copied into a mailbox all the time.
    nonisolated static var systemWanted: Bool {
        #if DEBUG
        if PeopleBook.madeUp != nil { return true }
        #endif
        let d = UserDefaults.standard
        return d.object(forKey: "contactsUseSystem") as? Bool ?? !(d.stringArray(forKey: "contactsCopyTo") ?? []).isEmpty
    }
    private(set) var systemOn = PeopleStore.systemWanted
    /// Asks when nobody has been asked yet. False when the system says no.
    @discardableResult
    func setSystem(_ on: Bool) async -> Bool {
        if on {
            if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined { _ = try? await book.requestAccess(for: .contacts) }
            status = CNContactStore.authorizationStatus(for: .contacts)
        }
        let ok = !on || granted
        UserDefaults.standard.set(on && ok, forKey: Self.systemKey)
        systemOn = on && ok
        loaded = false
        await load()
        CalendarStore.shared.settingsChanged()
        return ok
    }

    /// Apple's people are to be shown and may be read.
    var allowed: Bool { systemOn && granted }
    /// The same for whoever reads away from the screen.
    nonisolated static var readsSystem: Bool {
        guard systemWanted else { return false }
        let status = CNContactStore.authorizationStatus(for: .contacts)
        #if os(iOS)
        return status == .authorized || status == .limited
        #else
        return status == .authorized
        #endif
    }
    /// The system's leave alone.
    var granted: Bool {
        #if DEBUG
        if PeopleBook.madeUp != nil { return true }
        #endif
        #if os(iOS)
        return status == .authorized || status == .limited
        #else
        return status == .authorized
        #endif
    }
    var limited: Bool {
        #if os(iOS)
        allowed && status == .limited
        #else
        false
        #endif
    }

    /// Whether there is anything to show at all.
    var open: Bool { allowed || deviceOn || !ContactsMail.shared.accounts.isEmpty }

    /// Nobody is asked for anything here.
    func load() async {
        #if DEBUG
        if PeopleBook.madeUp != nil { if !loaded { await read() }; return }
        #endif
        let now = CNContactStore.authorizationStatus(for: .contacts)
        if now != status { status = now; loaded = false }
        await ContactsMail.shared.load()
        if allowed && watch == nil {
            watch = NotificationCenter.default.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { PeopleStore.shared.again() }
            }
        }
        if !loaded { await read() }
    }

    /// The book changed. A burst of notices is one reading.
    func again() {
        reading?.cancel()
        reading = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await read()
        }
    }

    func returned() {
        let now = CNContactStore.authorizationStatus(for: .contacts)
        if now != status { status = now; loaded = false; Task { await load() } }
    }

    private func read() async {
        #if os(iOS)
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #else
        let device = "Mac"
        #endif
        let allowed = allowed
        let own = deviceOn ? [(ContactsMail.own, OwnPart.contacts.name)] : []
        let boxes = own + ContactsMail.shared.accounts.map { ($0.id, MailStore.shared.name(of: $0)) }
        let lists = ContactsMail.shared.ownGroups
        let found = await Task.detached(priority: .userInitiated) { () -> (PeopleBook.Found, Set<String>)? in
            guard var all = allowed ? PeopleBook.read(device: device) : PeopleBook.Found(people: [], accounts: [], inAccount: [:]) else { return nil }
            let twins = all.add(boxes)
            if let i = all.accounts.firstIndex(where: { $0.id == ContactsMail.own }) { (all.accounts[i].groups, all.accounts[i].hasGroups) = (lists, true) }
            return (all, twins)
        }.value
        guard let (found, twins) = found else { loaded = true; return }
        self.twins = twins
        inAccount = found.inAccount
        byID = Dictionary(found.people.map { ($0.id, $0) }) { a, _ in a }
        let sorted = found.people.map { ($0, $0.sortKey) }.sorted { a, b in
            // Names that begin with no letter come last.
            let x = Self.letter(a.1) == "#", y = Self.letter(b.1) == "#"
            return x != y ? y : a.1.localizedStandardCompare(b.1) == .orderedAscending
        }.map(\.0)
        withAnimation(loaded ? Motion.smooth : nil) {
            people = sorted
            accounts = found.accounts
            loaded = true
            revision += 1
        }
        Task { await ContactSuggestions.shared.forget() }
        Task { await MyCard.follow() }
    }

    /// The settings changed: the same people in another order.
    func resort() { if loaded { again() } }

    // MARK: Asking

    func person(_ id: String) -> PersonItem? { byID[id] }
    func group(_ id: String) -> PeopleGroup? { accounts.lazy.flatMap(\.groups).first { $0.id == id } }
    var groups: [PeopleGroup] { accounts.flatMap(\.groups) }
    func groups(of person: String) -> [PeopleGroup] { groups.filter { $0.members.contains(person) } }

    func title(_ place: PeoplePlace) -> String {
        switch place {
        case .all: String(localized: "Контакты")
        case .account(let id): accounts.first { $0.id == id }?.name ?? ""
        case .group(let id): group(id)?.name ?? ""
        }
    }

    func list(_ place: PeoplePlace, words: String = "") -> [PersonItem] {
        var out = people
        switch place {
        case .all: if !twins.isEmpty { out = out.filter { !twins.contains($0.id) } }
        case .account(let id): let ids = inAccount[id] ?? []; out = out.filter { ids.contains($0.id) }
        case .group(let id): let ids = group(id)?.members ?? []; out = out.filter { ids.contains($0.id) }
        }
        let parts = words.folded.split(separator: " ")
        return parts.isEmpty ? out : out.filter { p in parts.allSatisfy { p.words.contains($0) } }
    }

    func count(_ place: PeoplePlace) -> Int {
        switch place {
        case .all: people.count - twins.count
        case .account(let id): inAccount[id]?.count ?? 0
        case .group(let id): group(id).map { $0.members.count } ?? 0
        }
    }

    struct Letter: Identifiable { let id: String; let people: [PersonItem] }

    static func letter(_ key: String) -> String {
        guard let c = key.folded.uppercased().first, c.isLetter else { return "#" }
        return String(c)
    }

    func letters(_ list: [PersonItem]) -> [Letter] {
        var out: [Letter] = [], now: (String, [PersonItem])?
        for p in list {
            let l = Self.letter(p.sortKey)
            if now?.0 == l { now!.1.append(p) } else {
                if let n = now { out.append(Letter(id: n.0, people: n.1)) }
                now = (l, [p])
            }
        }
        if let n = now { out.append(Letter(id: n.0, people: n.1)) }
        return out
    }

    /// What a search found, as Apple's Contacts shows it: first those whose name begins so, then the rest.
    func found(_ list: [PersonItem], _ words: String) -> [Letter] {
        let parts = words.folded.split(separator: " ")
        func named(_ p: PersonItem) -> Bool {
            let names = p.title.folded.split { !$0.isLetter && !$0.isNumber }
            return parts.allSatisfy { part in names.contains { $0.hasPrefix(part) } }
        }
        let first = list.filter(named), rest = list.filter { !named($0) }
        return [Letter(id: String(localized: "Лучшие совпадения имён"), people: first), Letter(id: String(localized: "Другие результаты"), people: rest)].filter { !$0.people.isEmpty }
    }

    /// The person an address belongs to.
    func owner(of address: String) -> PersonItem? { people.first { $0.emails.contains { $0.text.caseInsensitiveCompare(address) == .orderedSame } } }

    var myID: String? {
        get {
            _ = revision
            #if os(macOS)
            if MyCard.chosenID == nil, allowed, let me = try? book.unifiedMeContactWithKeys(toFetch: []) { return me.identifier }
            #endif
            return MyCard.chosenID
        }
        set {
            MyCard.choose(newValue)
            revision += 1
        }
    }

    func full(_ id: String) async -> CNContact? {
        if MailPeople.owns(id) { return MailPeople.shared.card(id) }
        #if DEBUG
        if let made = PeopleBook.madeUp { return made.first { $0.identifier == id } }
        #endif
        return await Task.detached(priority: .userInitiated) { try? CNContactStore().unifiedContact(withIdentifier: id, keysToFetch: PeopleBook.whole) }.value
    }

    // MARK: Changing

    @discardableResult
    private func run(_ change: (CNSaveRequest) throws -> Void) -> Bool {
        let request = CNSaveRequest()
        do {
            try change(request)
            try book.execute(request)
            again()
            return true
        } catch {
            DebugLog.write("contacts: not saved: \(error)")
            problem = error.localizedDescription
            Haptics.play(.failure)
            return false
        }
    }

    func dropProblem() { problem = nil }

    /// Cards from a file, all of them or none. What went wrong, or nil.
    func add(_ cards: [CNContact], to account: String) -> String? {
        let ok = run { r in for c in cards { r.add(PeopleBook.bare(c), toContainerWithIdentifier: account) } }
        defer { if !ok { problem = nil } }
        return ok ? nil : problem ?? ""
    }

    /// The places a new card can go to.
    var homes: [PeopleAccount] { accounts.filter { a in !isMailbox(a.id) || ContactsMail.shared.takesNew(a.id) } }
    func isMailbox(_ account: String) -> Bool { account == ContactsMail.own || ContactsMail.shared.on.contains(account) }
    /// Where the system puts a new card when nobody says.
    var usualHome: String? {
        let usual = allowed ? book.defaultContainerIdentifier() : nil
        return homes.first { $0.id == usual }?.id ?? homes.first?.id
    }

    /// A new card (`id` nil), or a changed one. The id of the card, or nil when it was refused.
    func save(_ card: CNMutableContact, id: String?, photo: PersonDraft.Photo, lists: (add: Set<String>, drop: Set<String>), account: String?) async -> String? {
        if let box = id.map({ MailPeople.parts($0)?.account }) ?? account.flatMap({ isMailbox($0) ? $0 : nil }) {
            do {
                let done = try await ContactsMail.shared.save(card, id: id, account: box, photo: photo)
                for g in lists.add { add([done], to: g) }
                for g in lists.drop { remove([done], from: g) }
                return done
            } catch {
                problem = error.localizedDescription
                Haptics.play(.failure)
                return nil
            }
        }
        let new = id == nil
        let ok = run { r in
            if new {
                let home = lists.add.first.flatMap(group)?.account ?? account
                r.add(card, toContainerWithIdentifier: home)
            } else { r.update(card) }
            for id in lists.add { if let g = raw(id) { r.addMember(card, to: g) } }
            for id in lists.drop { if let g = raw(id) { r.removeMember(card, from: g) } }
        }
        return ok ? card.identifier : nil
    }

    func delete(_ ids: some Sequence<String>) {
        let boxed = ids.filter(MailPeople.owns)
        if !boxed.isEmpty {
            Haptics.play(.weighty)
            withAnimation(Motion.smooth) { people.removeAll { boxed.contains($0.id) } }
            Task {
                for id in boxed {
                    do { try await ContactsMail.shared.delete(id) } catch { problem = error.localizedDescription; again(); break }
                }
            }
        }
        let cards = ids.filter { !MailPeople.owns($0) }.compactMap { try? book.unifiedContact(withIdentifier: $0, keysToFetch: []).mutableCopy() as? CNMutableContact }
        guard !cards.isEmpty, run({ r in cards.forEach(r.delete) }) else { return }
        Haptics.play(.weighty)
        let gone = Set(cards.map(\.identifier))
        withAnimation(Motion.smooth) { people.removeAll { gone.contains($0.id) } }
    }

    private func raw(_ id: String) -> CNGroup? { try? book.groups(matching: CNGroup.predicateForGroups(withIdentifiers: [id])).first }

    @discardableResult
    func addGroup(_ name: String, account: String?) -> String? {
        if account == ContactsMail.own {
            let id = MailPeople.id(ContactsMail.own, UUID().uuidString)
            ContactsMail.shared.setGroup(id) { _ in .init(name: name, members: []) }
            return id
        }
        let g = CNMutableGroup()
        g.name = name
        return run({ $0.add(g, toContainerWithIdentifier: account) }) ? g.identifier : nil
    }

    func rename(group id: String, _ name: String) {
        if MailPeople.owns(id) { return ContactsMail.shared.setGroup(id) { $0.map { .init(name: name, members: $0.members) } } }
        guard let g = raw(id)?.mutableCopy() as? CNMutableGroup, g.name != name else { return }
        g.name = name
        run { $0.update(g) }
    }

    func delete(group id: String) {
        if MailPeople.owns(id) { Haptics.play(.weighty); return ContactsMail.shared.setGroup(id) { _ in nil } }
        guard let g = raw(id)?.mutableCopy() as? CNMutableGroup else { return }
        if run({ $0.delete(g) }) { Haptics.play(.weighty) }
    }

    /// Into a list of the device's own book, or out of it: only people of that book.
    private func ownMember(_ ids: some Sequence<String>, _ group: String, _ put: Bool) {
        let hrefs = Set(ids.compactMap(MailPeople.parts).filter { $0.account == ContactsMail.own }.map(\.href))
        ContactsMail.shared.setGroup(group) { g in g.map { .init(name: $0.name, members: put ? $0.members.union(hrefs) : $0.members.subtracting(hrefs)) } }
    }

    func add(_ ids: some Sequence<String>, to group: String) { MailPeople.owns(group) ? ownMember(ids, group, true) : member(ids, group) { $0.addMember($1, to: $2) } }
    func remove(_ ids: some Sequence<String>, from group: String) { MailPeople.owns(group) ? ownMember(ids, group, false) : member(ids, group) { $0.removeMember($1, from: $2) } }

    private func member(_ ids: some Sequence<String>, _ group: String, _ change: (CNSaveRequest, CNContact, CNGroup) -> Void) {
        guard let g = raw(group) else { return }
        let cards = ids.compactMap { try? book.unifiedContact(withIdentifier: $0, keysToFetch: []) }
        run { r in cards.forEach { change(r, $0, g) } }
    }
}

/// The reading, away from the screen.
enum PeopleBook {
    struct Found: Sendable {
        var people: [PersonItem]; var accounts: [PeopleAccount]; var inAccount: [String: Set<String>]

        /// The people of these mailboxes beside the others. Those who were there already.
        mutating func add(_ boxes: [(id: String, name: String)]) -> Set<String> {
            var known: [String: [Set<String>]] = [:], twins: Set<String> = []
            for p in people { known[p.sameName, default: []].append(p.signs) }
            let all = Dictionary(grouping: MailPeople.shared.all.sorted { $0.id < $1.id }, by: \.account)
            for box in boxes {
                let theirs = (all[box.id] ?? []).map { p in
                    var item = PersonItem(p.card, id: p.id)
                    item.hasPhoto = p.card.imageData != nil
                    return item
                }
                for p in theirs where known[p.sameName]?.contains(where: { PersonItem.same($0, p.signs) }) == true { twins.insert(p.id) }
                for p in theirs { known[p.sameName, default: []].append(p.signs) }
                people += theirs
                inAccount[box.id] = Set(theirs.map(\.id))
                accounts.append(PeopleAccount(id: box.id, name: box.name, groups: [], count: theirs.count, hasGroups: false))
            }
            return twins
        }
    }

    /// The cards of one account, each as it lies there and not joined with others. False when they could not be read.
    static func cards(in account: String, _ each: (CNContact) -> Void) -> Bool {
        #if DEBUG
        if let madeUp { madeUp.dropLast().forEach(each); return true }
        #endif
        let request = CNContactFetchRequest(keysToFetch: whole)
        request.predicate = CNContact.predicateForContactsInContainer(withIdentifier: account)
        request.unifyResults = false
        do { try CNContactStore().enumerateContacts(with: request) { c, _ in each(c) }; return true } catch {
            DebugLog.write("contacts: not read: \(error)")
            return false
        }
    }

    /// Without the note: an app needs Apple's own leave for those, and the page says that they stay behind.
    static func bare(_ c: CNContact) -> CNMutableContact {
        let m = CNMutableContact()
        m.contactType = c.contactType
        (m.namePrefix, m.givenName, m.middleName, m.familyName, m.previousFamilyName, m.nameSuffix, m.nickname) = (c.namePrefix, c.givenName, c.middleName, c.familyName, c.previousFamilyName, c.nameSuffix, c.nickname)
        (m.phoneticGivenName, m.phoneticMiddleName, m.phoneticFamilyName, m.phoneticOrganizationName) = (c.phoneticGivenName, c.phoneticMiddleName, c.phoneticFamilyName, c.phoneticOrganizationName)
        (m.organizationName, m.departmentName, m.jobTitle) = (c.organizationName, c.departmentName, c.jobTitle)
        (m.phoneNumbers, m.emailAddresses, m.postalAddresses, m.urlAddresses) = (c.phoneNumbers, c.emailAddresses, c.postalAddresses, c.urlAddresses)
        (m.contactRelations, m.socialProfiles, m.instantMessageAddresses) = (c.contactRelations, c.socialProfiles, c.instantMessageAddresses)
        (m.birthday, m.nonGregorianBirthday, m.dates, m.imageData) = (c.birthday, c.nonGregorianBirthday, c.dates, c.imageData)
        return m
    }

    static let short: [CNKeyDescriptor] = [
        CNContactIdentifierKey, CNContactTypeKey, CNContactNamePrefixKey, CNContactGivenNameKey, CNContactMiddleNameKey, CNContactFamilyNameKey, CNContactNameSuffixKey,
        CNContactNicknameKey, CNContactOrganizationNameKey, CNContactDepartmentNameKey, CNContactJobTitleKey, CNContactPhoneticGivenNameKey, CNContactPhoneticFamilyNameKey,
        CNContactPhoneNumbersKey, CNContactEmailAddressesKey, CNContactImageDataAvailableKey,
    ].map { $0 as CNKeyDescriptor }

    static let whole: [CNKeyDescriptor] = short + [
        CNContactPreviousFamilyNameKey, CNContactPhoneticMiddleNameKey, CNContactPhoneticOrganizationNameKey, CNContactPostalAddressesKey, CNContactUrlAddressesKey,
        CNContactBirthdayKey, CNContactNonGregorianBirthdayKey, CNContactDatesKey, CNContactRelationsKey, CNContactSocialProfilesKey, CNContactInstantMessageAddressesKey,
        CNContactImageDataKey, CNContactThumbnailImageDataKey,
    ].map { $0 as CNKeyDescriptor } + [CNContactVCardSerialization.descriptorForRequiredKeys()]

    #if DEBUG
    /// `-gmFakePeople`: invented people instead of the address book, for a test copy that may not read it.
    nonisolated(unsafe) static var madeUp: [CNContact]? = ProcessInfo.processInfo.arguments.contains("-gmFakePeople") ? [
        ("Anna", "Haro", "", "555-522-8243", "anna-haro@example.com"), ("Kate", "Bell", "Creative Consulting", "(555) 564-8583", "kate-bell@example.com"),
        ("Daniel", "Higgins", "", "555-478-7672", "d-higgins@example.com"), ("John", "Appleseed", "", "888-555-5512", "john@example.com"),
        ("Hank", "Zakroff", "Financial Services Inc.", "(555) 766-4823", "hank@example.com"), ("Peter", "Klein", "", "", "peter@klein.example"),
        ("Мария", "Орлова", "", "+43 660 1234567", "maria@example.com"), ("", "", "Bäckerei Lang", "+43 1 5550000", ""),
    ].map { given, family, company, phone, mail in
        let c = CNMutableContact()
        (c.givenName, c.familyName, c.organizationName) = (given, family, company)
        if given.isEmpty { c.contactType = .organization }
        if !phone.isEmpty { c.phoneNumbers = [CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: phone))] }
        if !mail.isEmpty { c.emailAddresses = [CNLabeledValue(label: CNLabelHome, value: mail as NSString)] }
        // One has a birthday today and one in three days.
        for (n, name, year) in [(0, "Kate", 1990), (3, "Daniel", 1984)] where given == name {
            let day = Calendar.current.dateComponents([.month, .day], from: .now.addingTimeInterval(86_400 * Double(n)))
            c.birthday = DateComponents(year: year, month: day.month, day: day.day)
        }
        if given == "Anna" {
            c.birthday = DateComponents(year: 1985, month: 8, day: 29)
            c.contactRelations = [CNLabeledValue(label: CNLabelContactRelationSister, value: CNContactRelation(name: "Kate Bell"))]
        }
        return c
    } : nil
    #endif

    #if DEBUG
    /// One more person and a new number for John, as if the book had been changed in Apple's Contacts.
    static func changeMadeUp() {
        let new = CNMutableContact()
        (new.givenName, new.familyName, new.phoneNumbers) = ("Nora", "Winter", [CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+43 660 9999999"))])
        madeUp = [new] + (madeUp ?? []).map { c in
            guard c.givenName == "John", let m = c.mutableCopy() as? CNMutableContact else { return c }
            m.phoneNumbers.append(CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "555-000-7777")))
            return m
        }
        NotificationCenter.default.post(name: .CNContactStoreDidChange, object: nil)
    }
    #endif

    static func read(device: String) -> Found? {
        #if DEBUG
        if let madeUp {
            let ids = madeUp.map(\.identifier)
            let friends = PeopleGroup(id: "g1", name: "Freunde", account: "a1", members: Set(ids.prefix(3))), work = PeopleGroup(id: "g2", name: "Arbeit", account: "a1", members: [ids[4]])
            return Found(people: madeUp.map(PersonItem.init), accounts: [PeopleAccount(id: "a1", name: "iCloud", groups: [work, friends], count: 7, hasGroups: true),
                                                                       PeopleAccount(id: "a2", name: device, groups: [], count: 1, hasGroups: true)],
                         inAccount: ["a1": Set(ids.prefix(7)), "a2": [ids[7]]])
        }
        #endif
        let store = CNContactStore()
        var people: [PersonItem] = []
        let request = CNContactFetchRequest(keysToFetch: short)
        request.unifyResults = true
        do { try store.enumerateContacts(with: request) { c, _ in people.append(PersonItem(c)) } } catch {
            DebugLog.write("contacts: not read: \(error)")
            return nil
        }
        var accounts: [PeopleAccount] = [], inside: [String: Set<String>] = [:]
        for box in (try? store.containers(matching: nil)) ?? [] {
            let ids = Set(((try? store.unifiedContacts(matching: CNContact.predicateForContactsInContainer(withIdentifier: box.identifier), keysToFetch: [])) ?? []).map(\.identifier))
            let groups = ((try? store.groups(matching: CNGroup.predicateForGroupsInContainer(withIdentifier: box.identifier))) ?? []).map { g in
                PeopleGroup(id: g.identifier, name: g.name, account: box.identifier,
                            members: Set(((try? store.unifiedContacts(matching: CNContact.predicateForContactsInGroup(withIdentifier: g.identifier), keysToFetch: [])) ?? []).map(\.identifier)))
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            inside[box.identifier] = ids
            accounts.append(PeopleAccount(id: box.identifier, name: name(box, device), groups: groups, count: ids.count, hasGroups: box.type != .exchange))
        }
        // An empty place on the device itself says nothing once there is an account.
        if accounts.count > 1 { accounts.removeAll { $0.count == 0 && $0.groups.isEmpty } }
        return Found(people: people, accounts: accounts, inAccount: inside)
    }

    private static func name(_ box: CNContainer, _ device: String) -> String {
        switch box.type {
        case .local:
            return AppleOwn.contacts(device)
        case .cardDAV: return ["", "card", "contacts", "address book"].contains(box.name.lowercased()) ? "iCloud" : box.name
        default: return box.name.isEmpty ? "Exchange" : box.name
        }
    }
}

/// The words before a number or an address.
enum PersonLabels {
    static func name(_ label: String?) -> String {
        guard let label, !label.isEmpty else { return "" }
        return CNLabeledValue<NSString>.localizedString(forLabel: label)
    }

    /// The order Apple's menus offer numbers in: the mobile ones first, a fax last.
    static func byUse(_ all: [PersonItem.Value]) -> [PersonItem.Value] {
        let first = [CNLabelPhoneNumberMobile, CNLabelPhoneNumberiPhone].map(name), last = [CNLabelPhoneNumberHomeFax, CNLabelPhoneNumberWorkFax, CNLabelPhoneNumberPager].map(name)
        return all.filter { first.contains($0.label) } + all.filter { !first.contains($0.label) && !last.contains($0.label) } + all.filter { last.contains($0.label) }
    }

    static let phones = [CNLabelPhoneNumberMobile, CNLabelHome, CNLabelWork, CNLabelSchool, CNLabelPhoneNumberiPhone, CNLabelPhoneNumberAppleWatch, CNLabelPhoneNumberMain,
                         CNLabelPhoneNumberHomeFax, CNLabelPhoneNumberWorkFax, CNLabelPhoneNumberPager, CNLabelOther]
    static let emails = [CNLabelHome, CNLabelWork, CNLabelSchool, CNLabelEmailiCloud, CNLabelOther]
    static let sites = [CNLabelURLAddressHomePage, CNLabelHome, CNLabelWork, CNLabelSchool, CNLabelOther]
    static let places = [CNLabelHome, CNLabelWork, CNLabelSchool, CNLabelOther]
    static let dates = [CNLabelDateAnniversary, CNLabelOther]
    static let relations = [
        CNLabelContactRelationMother, CNLabelContactRelationFather, CNLabelContactRelationParent, CNLabelContactRelationBrother, CNLabelContactRelationSister,
        CNLabelContactRelationSon, CNLabelContactRelationDaughter, CNLabelContactRelationChild, CNLabelContactRelationFriend, CNLabelContactRelationSpouse,
        CNLabelContactRelationWife, CNLabelContactRelationHusband, CNLabelContactRelationPartner, CNLabelContactRelationGirlfriend, CNLabelContactRelationBoyfriend,
        CNLabelContactRelationAssistant, CNLabelContactRelationManager, CNLabelContactRelationColleague, CNLabelContactRelationTeacher,
        CNLabelContactRelationGrandmother, CNLabelContactRelationGrandfather, CNLabelContactRelationAunt, CNLabelContactRelationUncle, CNLabelContactRelationCousin,
        CNLabelContactRelationNiece, CNLabelContactRelationNephew, CNLabelContactRelationMotherInLaw, CNLabelContactRelationFatherInLaw, CNLabelOther,
    ]
}
