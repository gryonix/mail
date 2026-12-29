import Contacts
import Foundation

/// People from the Contacts app whose name or address begins like what is being typed, as the system
/// apps offer them under a "To:" field. The whole address book is read once (names and addresses
/// only) and searched in memory, so that every letter typed answers at once.
actor ContactSuggestions {
    struct Item: Identifiable, Hashable {
        var id: String { address.lowercased() }
        let name: String
        let address: String
    }

    static let shared = ContactSuggestions()
    private var all: [Item]?
    /// People written to before, the one written to last first.
    private var written: [Item] = []

    /// The address book was changed: read again when next asked.
    func forget() { all = nil }

    func know(written: [Item]) { self.written = written }

    private func load() -> [Item] {
        if let all { return all }
        let store = CNContactStore()
        let keys: [CNKeyDescriptor] = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                                       CNContactNicknameKey as CNKeyDescriptor, CNContactEmailAddressesKey as CNKeyDescriptor]
        var items: [Item] = []
        func take(_ contact: CNContact) {
            let name = CNContactFormatter.string(from: contact, style: .fullName) ?? contact.nickname
            for email in contact.emailAddresses {
                let address = (email.value as String).trimmingCharacters(in: .whitespaces)
                if !address.isEmpty { items.append(Item(name: name, address: address)) }
            }
        }
        if isOpen {
            let request = CNContactFetchRequest(keysToFetch: keys)
            request.unifyResults = true
            try? store.enumerateContacts(with: request) { contact, _ in take(contact) }
        }
        let own = items.count, known = Set(items.map(\.id))
        for p in MailPeople.shared.all { take(p.card) }
        // The same address in both is one person.
        items = items.enumerated().filter { $0.offset < own || !known.contains($0.element.id) }.map(\.element)
        all = items
        return items
    }

    private var isOpen: Bool { PeopleStore.readsSystem }

    /// Names of these addresses (lowercased) in the address book; nobody is asked for it.
    func names(of addresses: Set<String>) -> [String: String] {
        var out: [String: String] = [:]
        for item in load() where !item.name.isEmpty && addresses.contains(item.id) { out[item.id] = item.name }
        return out
    }

    /// Names for the speech recogniser to expect: people with an address, who could be invited.
    func knownNames() -> [String] {
        var seen = Set<String>()
        return load().map(\.name).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// People a spoken name may mean: every word of it is a word of theirs, in any alphabet and case.
    func named(_ said: String) async -> [Item] {
        func words(_ s: String) -> [String] { s.split { !$0.isLetter }.map(String.init) }
        let asked = words(said)
        guard !asked.isEmpty else { return [] }
        let book = load()
        return await MainActor.run {
            Array(book.filter { item in
                let own = words(item.name)
                return asked.allSatisfy { a in own.contains { SpokenEvent.alike(a, $0) } }
            }.prefix(12))
        }
    }

    /// The best matches first: a word of the name that begins with the text, then an address that
    /// does, then the text anywhere in either.
    func find(_ text: String, limit: Int = 6) async -> [Item] {
        let query = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return [] }
        let book = load()
        let known = Set(book.map(\.id))
        let recent = Dictionary(written.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        let scored: [(Int, Item)] = (book + written.filter { !known.contains($0.id) }).compactMap { item in
            let name = item.name.lowercased(), address = item.address.lowercased()
            let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            if name.hasPrefix(query) { return (0, item) }
            if words.contains(where: { $0.hasPrefix(query) }) { return (1, item) }
            if address.hasPrefix(query) { return (2, item) }
            if name.contains(query) || address.contains(query) { return (3, item) }
            return nil
        }
        var seen = Set<String>()
        // Among equals the one written to last.
        return scored.sorted { ($0.0, recent[$0.1.id] ?? .max, $0.1.name) < ($1.0, recent[$1.1.id] ?? .max, $1.1.name) }
            .map(\.1).filter { seen.insert($0.id).inserted }.prefix(limit).map { $0 }
    }
}
