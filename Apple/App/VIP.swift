import SwiftUI

/// Senders that matter, as "VIP" in Apple Mail: a star beside the name, a mailbox of their own, and their
/// new letters always ring and come to the Dynamic Island. A newsletter, on the other hand, comes silently.
enum VIP {
    static let key = "vipSenders"
    static let quietKey = "quietNewsletters"

    static var all: [String] { (UserDefaults.standard.stringArray(forKey: key) ?? []).sorted() }
    static func contains(_ address: String) -> Bool { UserDefaults.standard.stringArray(forKey: key)?.contains(address.lowercased()) ?? false }
    static var quietNewsletters: Bool { UserDefaults.standard.object(forKey: quietKey) as? Bool ?? true }

    static func set(_ address: String, on: Bool) {
        let address = address.trimmingCharacters(in: .whitespaces).lowercased()
        guard address.contains("@") else { return }
        var list = Set(all)
        if on { list.insert(address) } else { list.remove(address) }
        UserDefaults.standard.set(Array(list).sorted(), forKey: key)
    }
}

extension MailStore {
    func setVIP(_ address: String, on: Bool) {
        Haptics.play(.selection)
        VIP.set(address, on: on)
        objectWillChangeTick += 1
        if scope == .vip { reloadMessagesFromCache() }
        Task { await PushRelay.tellWishes() }
    }
}

/// The menu line that makes a sender a VIP or an ordinary one again.
struct VIPButton: View {
    @Environment(MailStore.self) private var store
    let address: String

    var body: some View {
        let on = VIP.contains(address)
        Button { store.setVIP(address, on: !on) } label: {
            Label(on ? "Удалить из VIP" : "Добавить в VIP", systemImage: on ? "star.slash" : "star")
        }
    }
}

/// Who is a VIP, with a way to add one by address and to take one out.
struct VIPSendersView: View {
    @Environment(MailStore.self) private var store
    @State private var address = ""

    private func add() {
        guard address.contains("@") else { return }
        store.setVIP(address, on: true)
        address = ""
    }

    var body: some View {
        let _ = store.objectWillChangeTick
        Form {
            Section {
                ForEach(VIP.all, id: \.self) { one in
                    HStack {
                        Image(systemName: "star.fill").foregroundStyle(.yellow)
                        Text(one)
                        Spacer()
                        Button("Удалить") { store.setVIP(one, on: false) }.buttonStyle(.borderless)
                    }
                }
                HStack {
                    TextField("Адрес", text: $address)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        #endif
                        .onSubmit(add)
                    Button("Добавить", action: add).buttonStyle(.borderless).disabled(!address.contains("@"))
                }
            } footer: {
                Text("Письма этих людей всегда приходят со звуком, а на iPhone — на Dynamic Island. Добавить отправителя можно и в меню любого его письма.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("VIP")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
