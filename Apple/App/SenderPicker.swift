import SwiftUI

/// Who a letter goes out as: a mailbox, and one of the addresses it may send from.
struct SenderChoice: Codable, Equatable {
    var accountID: String
    /// Empty: the mailbox's own address.
    var address = ""
    var name = ""
    /// Typed for a letter or a recipient; it is not in the mailbox's list.
    var once = false
}

/// "Always for": which address the letters to a person, or to everyone at a domain, go out as. Kept under
/// the person's address, or "@domain".
enum SenderRules {
    private static let key = "senderRules"
    /// Everyone has an address there: a rule for all of them says nothing.
    private static let shared: Set = ["gmail.com", "googlemail.com", "icloud.com", "me.com", "outlook.com", "hotmail.com", "live.com",
                                      "yahoo.com", "gmx.de", "gmx.net", "web.de", "t-online.de", "mail.ru", "yandex.ru", "proton.me"]

    private static var all: [String: SenderChoice] {
        get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([String: SenderChoice].self, from: $0) } ?? [:] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }

    static func set(_ choice: SenderChoice?, for key: String) { all[key.lowercased()] = choice }

    /// What a rule may be made for when writing to this address: the address, then its domain.
    static func keys(for address: String) -> [String] {
        let address = address.lowercased(), domain = SenderPicker.domain(of: address)
        return shared.contains(domain) ? [address] : [address, "@" + domain]
    }

    /// The rule for these recipients: a person's own goes before a domain's.
    static func match(_ recipients: [String]) -> (key: String, choice: SenderChoice)? {
        let all = all
        let keys = recipients.map(keys(for:))
        for key in keys.compactMap(\.first) + keys.compactMap({ $0.dropFirst().first }) {
            if let choice = all[key] { return (key, choice) }
        }
        return nil
    }
}

/// "From" of a letter being written, a reply too: the person's domains, a tap on one shows the mailboxes
/// there, and the arrow at the right of a mailbox leads to its aliases, where a new one is added for good
/// or for this letter alone.
struct SenderPicker: View {
    let current: SenderChoice
    let recipients: [String]
    let choose: (SenderChoice) -> Void

    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var open: Set<String> = []
    @State private var path: [String] = []

    private struct Domain: Identifiable {
        let id: String
        var accounts: [AccountConfig]
    }

    /// In the order the mailboxes stand in everywhere else.
    private var domains: [Domain] {
        var out: [Domain] = []
        for account in store.accounts {
            let name = Self.domain(of: account.email)
            if let i = out.firstIndex(where: { $0.id == name }) { out[i].accounts.append(account) }
            else { out.append(Domain(id: name, accounts: [account])) }
        }
        return out
    }

    static func domain(of address: String) -> String {
        address.split(separator: "@").last.map { $0.lowercased() } ?? address
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(domains) { domain in
                    if domain.accounts.count == 1 {
                        // The address says its domain itself: nothing to open first.
                        row(domain.accounts[0])
                    } else {
                        DisclosureGroup(isExpanded: isOpen(domain.id)) {
                            ForEach(domain.accounts, id: \.id) { row($0) }
                        } label: {
                            Text(domain.id)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .onTapGesture { withAnimation { isOpen(domain.id).wrappedValue.toggle() } }
                        }
                    }
                }
            }
            .navigationTitle("От")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
            }
            .navigationDestination(for: String.self) { id in
                SenderAliases(accountID: id, current: current, recipients: recipients, choose: pick)
            }
        }
        .onAppear {
            guard open.isEmpty, let mine = store.accounts.first(where: { $0.id == current.accountID }) else { return }
            open = [Self.domain(of: mine.email)]
        }
        #if os(macOS)
        .frame(width: 440, height: 460)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }

    private func isOpen(_ id: String) -> Binding<Bool> {
        Binding(get: { open.contains(id) }, set: { if $0 { open.insert(id) } else { open.remove(id) } })
    }

    private func pick(_ choice: SenderChoice) {
        choose(choice)
        dismiss()
    }

    /// The address chooses, the arrow opens its aliases: two buttons in one row.
    private func row(_ account: AccountConfig) -> some View {
        let mine = account.id == current.accountID
        return HStack(spacing: 8) {
            Button { pick(SenderChoice(accountID: account.id)) } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.email).lineLimit(1).truncationMode(.middle)
                        // Chosen now is one of its aliases.
                        if mine, !current.address.isEmpty {
                            Text(current.address).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    if mine { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint) }
                }
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(mine ? .isSelected : [])
            Button { path.append(account.id) } label: {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 32)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Алиасы: \(account.email)"))
        }
        .buttonStyle(.plain)
    }
}

/// "Use": for this letter only, always for the person written to, or for everyone at their domain.
private struct SenderScope: View {
    @Binding var scope: String
    let recipients: [String]

    var body: some View {
        if let first = recipients.first {
            Picker("Использовать", selection: $scope) {
                Text("Только для этого письма").tag("")
                ForEach(SenderRules.keys(for: first), id: \.self) { key in
                    Text("Всегда для \(key)").lineLimit(1).truncationMode(.middle).tag(key)
                }
            }
            .pickerStyle(.inline)
        }
    }
}

/// A mailbox's addresses to send as, and the place for a new one.
private struct SenderAliases: View {
    let accountID: String
    let current: SenderChoice
    let recipients: [String]
    let choose: (SenderChoice) -> Void

    @Environment(MailStore.self) private var store
    /// Whom the choice is remembered for; empty: this letter only.
    @State private var scope = ""
    @State private var rule: (key: String, choice: SenderChoice)?
    @State private var typed = ""
    @State private var name = ""
    @State private var keeps = true
    @State private var saving = false
    @State private var problem: String?

    private var account: AccountConfig? { store.accounts.first { $0.id == accountID } }
    private var domain: String { SenderPicker.domain(of: account?.email ?? "") }

    /// "shop" is shop@ the mailbox's own domain; a whole address may be on any other.
    private var address: String {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || t.contains("@") ? t : t + "@" + domain
    }

    private var isAddress: Bool {
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty }
            && !address.contains { !$0.isASCII || $0.isWhitespace || "<>,;\"".contains($0) }
    }

    var body: some View {
        Form {
            if let account {
                Section {
                    line(account.email, name: "", choice: SenderChoice(accountID: accountID))
                    ForEach(account.aliases.filter(\.enabled), id: \.email) { alias in
                        line(alias.email, name: alias.name,
                             choice: SenderChoice(accountID: accountID, address: alias.email, name: alias.name))
                    }
                    if current.once, current.accountID == accountID {
                        line(current.address, name: current.name, choice: current)
                    }
                }
                Section {
                    HStack(spacing: 0) {
                        TextField("Адрес", text: $typed, prompt: Text(verbatim: "shop"))
                            .labelsHidden()
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            // Latin letters, also when the keyboard was left in Russian: no other goes into an address.
                            .keyboardType(.asciiCapable)
                            #endif
                        if !typed.contains("@") {
                            Text(verbatim: "@" + domain).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                    TextField("Имя (необязательно)", text: $name, prompt: Text("Имя (необязательно)")).labelsHidden()
                    Toggle("Добавить в список ящика", isOn: $keeps)
                    Button { Task { await add() } } label: {
                        HStack {
                            Text("Выбрать этот адрес")
                            if saving { Spacer(); ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(!isAddress || saving)
                } header: {
                    Text("Новый алиас")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let problem { Text(problem).foregroundStyle(.red) }
                        Text("Почтовый сервер должен разрешать отправку с этого адреса.")
                    }
                }
                SenderScope(scope: $scope, recipients: recipients)
                if let rule {
                    Section {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Всегда для \(rule.key)").lineLimit(1).truncationMode(.middle)
                                Text(address(of: rule.choice)).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Button("Удалить", role: .destructive) {
                                SenderRules.set(nil, for: rule.key)
                                if scope == rule.key { scope = "" }
                                withAnimation { self.rule = SenderRules.match(recipients) }
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
        .onAppear {
            rule = SenderRules.match(recipients)
            // What holds now is what is ticked.
            if let rule, rule.choice == current { scope = rule.key }
        }
        .formStyle(.grouped)
        .navigationTitle("Алиасы")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func address(of choice: SenderChoice) -> String {
        choice.address.isEmpty ? store.accounts.first { $0.id == choice.accountID }?.email ?? "—" : choice.address
    }

    /// Chosen, and remembered for whom it was asked.
    private func pick(_ choice: SenderChoice) {
        if !scope.isEmpty { SenderRules.set(choice, for: scope) }
        choose(choice)
    }

    private func line(_ address: String, name: String, choice: SenderChoice) -> some View {
        let chosen = choice.accountID == current.accountID
            && choice.address.caseInsensitiveCompare(current.address) == .orderedSame
        return Button { pick(choice) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(address).lineLimit(1).truncationMode(.middle)
                    if !name.isEmpty { Text(name).font(.footnote).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 8)
                if chosen { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func add() async {
        guard let account else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let same = { (a: String) in a.caseInsensitiveCompare(address) == .orderedSame }
        if same(account.email) { return pick(SenderChoice(accountID: accountID)) }
        if !keeps, !account.aliases.contains(where: { $0.enabled && same($0.email) }) {
            return pick(SenderChoice(accountID: accountID, address: address, name: name, once: true))
        }
        saving = true
        defer { saving = false }
        problem = await store.addAlias(address, name: name, to: accountID)
        if problem == nil { pick(SenderChoice(accountID: accountID, address: address, name: name)) }
    }
}
