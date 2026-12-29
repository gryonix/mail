import SwiftUI

/// The person's own addresses beyond the mailbox's main one: aliases on their own
/// domain (`amazon@example.com`, `ebay@example.com`, one per service). Mail sent
/// to one of them is mail to the person, so it must not give the letter a second
/// icon next to the sender's.
enum OwnAddresses {
    static let listKey = "ownAddresses"
    static let sameDomainKey = "ownSameDomain"

    /// Domains and addresses the person typed, lowercased.
    static var entries: [String] {
        (UserDefaults.standard.string(forKey: listKey) ?? "")
            .split(whereSeparator: { ",; \n\t".contains($0) })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")).lowercased() }
            .filter { !$0.isEmpty }
    }

    private static func domain(of address: String) -> String {
        address.split(separator: "@").last.map { String($0).lowercased() } ?? ""
    }

    /// Whether `address` is the person's: the mailbox's own address, one typed in
    /// the settings, one on a typed domain, or (if asked) any on the mailbox's domain.
    static func isMine(_ address: String, mailbox: String) -> Bool {
        let a = address.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")).lowercased()
        guard !a.isEmpty else { return false }
        if a == mailbox.lowercased() || MyCard.mails.contains(a) { return true }
        if UserDefaults.standard.bool(forKey: sameDomainKey), !mailbox.isEmpty, domain(of: a) == domain(of: mailbox) { return true }
        let d = domain(of: a)
        for e in entries {
            if e.contains("@") && !e.hasPrefix("@") { if e == a { return true } }
            else if e.trimmingCharacters(in: CharacterSet(charactersIn: "@")) == d { return true }
        }
        return false
    }
}

/// Settings: which other addresses are the person's own.
struct OwnAddressesSection: View {
    @AppStorage(OwnAddresses.sameDomainKey) private var sameDomain = false
    @AppStorage(OwnAddresses.listKey) private var list = ""

    var body: some View {
        Section {
            Toggle("Все адреса на домене ящика — мои", isOn: $sameDomain)
            TextField("Свои домены и адреса", text: $list, prompt: Text("example.com, me@example.org"))
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.emailAddress)
                #endif
        } header: {
            Text("Свои адреса")
        } footer: {
            Text("Если вы пишете сервисам с разных адресов на своём домене (amazon@example.com, ebay@example.com), письмо показывается с одним значком — отправителя. Включите первый переключатель, если на домене ящика пишете только вы; иначе впишите свои домены и адреса через запятую.")
        }
    }
}
