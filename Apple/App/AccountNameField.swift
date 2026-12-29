import SwiftUI

/// The name a person gives one of their mailboxes ("Work", "Family"). It is
/// only for them: it is not the sender's name on outgoing mail and it never
/// leaves the device. Empty means "show the address".
struct AccountNameField: View {
    @Environment(MailStore.self) private var store
    let account: AccountConfig
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Название", text: $text, prompt: Text(account.email))
            .focused($focused)
            .submitLabel(.done)
            .onSubmit(commit)
            .onChange(of: focused) { _, now in if !now { commit() } }
            .onAppear { text = store.accountLabels[account.id] ?? "" }
            .onDisappear(perform: commit)
    }

    private func commit() {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean != (store.accountLabels[account.id] ?? "") else { return }
        store.renameAccount(account.id, to: clean)
    }
}

extension AccountConfig: Identifiable {}
