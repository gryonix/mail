import SwiftUI

/// The small coloured picture of a mailbox: how it is connected.
struct MailboxIcon: View {
    let account: AccountConfig

    var body: some View { PictureTile(symbol: symbol, tint: tint) }

    private var symbol: String {
        switch account.protocol {
        case .ews, .graph: "building.2.fill"
        case .jmap: "bolt.fill"
        case .imap: "at"
        }
    }

    private var tint: Color {
        switch account.protocol {
        case .ews, .graph: .blue
        case .jmap: .purple
        case .imap: .accentColor
        }
    }
}

extension AccountConfig {
    var serverLine: String {
        switch self.protocol {
        case .jmap: "JMAP · \(jmapUrl)"
        case .graph: "Microsoft 365"
        case .ews: jmapUrl.isEmpty ? "Exchange" : "Exchange · \(jmapUrl)"
        case .imap: "IMAP · \(imapHost)"
        }
    }
}

/// The settings of one mailbox: what it is called, what it is used for, how its letters make themselves known; then what
/// is its own in letters, and at the end how it is connected.
struct MailboxPage: View {
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let accountID: String
    @State private var removing = false

    var body: some View {
        // It may have been removed while this page is still on its way out.
        if let account = store.allAccounts.first(where: { $0.id == accountID }) { page(account) } else { Color.clear }
    }

    private func page(_ account: AccountConfig) -> some View {
        Form {
            Section {
                AccountNameField(account: account)
                LabeledContent("Адрес") { Text(account.email).textSelection(.enabled) }
                if account.useMail {
                    LabeledContent("Состояние") {
                        HStack(spacing: 6) { Text(AccountHealth.shared.state(of: accountID).words).multilineTextAlignment(.trailing); HealthDot(account: account) }
                    }
                }
            } header: {
                InfoHeader(String(localized: "Название ящика"), note: String(localized: "Своё имя для этого ящика: оно показывается в списках и меню вместо адреса. Видно только вам, получатели его не увидят."))
            }

            MailboxUsesSection(account: account)
            if store.isMicrosoft(accountID) { MicrosoftCalendarSection(accountID: accountID) }
            if account.useMail { MailboxDeliverySection(account: account) }

            Section {
                RemoteContentPicker(accountID: accountID)
                NavigationLink { AccountSignatureEditor(accountID: accountID) } label: { row("Подписи", "signature", detail: signatures) }
                NavigationLink { ReplyExamplePage(address: account.email) } label: { row("Пример ответа", "square.and.pencil", detail: ReplyExample.shown(account.email)) }
                NavigationLink { AliasesPage(accountID: accountID) } label: {
                    row("Отправлять также с адресов", "at", detail: account.aliases.filter(\.enabled).map(\.email).joined(separator: ", "))
                }
                link("Подпись и шифрование (S/MIME)", "checkmark.seal") { CertificatesSection(account: account) }
            } header: {
                InfoHeader(String(localized: "Письма"), note: String(localized: "Картинки и другое содержимое из интернета сообщают отправителю, что письмо открыли. Здесь можно показывать его всегда или всегда блокировать только для этого ящика. Общая настройка — в «Настройки» → «Письма»."))
            }

            Section {
                NavigationLink { AccountServerView(accountID: accountID) } label: { row("Сервер и вход", "server.rack", detail: account.serverLine) }
                link("Папки на сервере", "folder") { folders }
                if store.accounts.count > 1 {
                    NavigationLink { MigrationView(source: account) } label: { row("Перенести почту в другой ящик", "arrow.right.arrow.left") }
                }
            } header: {
                InfoHeader(String(localized: "Подключение"), note: String(localized: "Сервер, вход и пароль ящика, его папки, а также перенос писем в ящик другого поставщика: например, из Gmail в iCloud."))
            }

            Section {
                Button(role: .destructive) { removing = true } label: { Text("Удалить ящик").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderless)
                    .tint(.red)
            }
            .confirmationDialog("Удалить ящик \(account.email)?", isPresented: $removing, titleVisibility: .visible) {
                Button("Удалить", role: .destructive) { store.removeAccount(accountID); dismiss() }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Письма этого ящика на устройстве будут удалены. На сервере они останутся.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle(store.name(of: account))
        .inlineNavigationTitle()
    }

    private var signatures: String {
        let all = AccountSignatures.set(of: accountID).list
        return all.isEmpty ? String(localized: "Общая") : all.map(\.shownName).joined(separator: ", ")
    }

    private func row(_ title: LocalizedStringKey, _ symbol: String, detail: String = "") -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
        } icon: { Image(systemName: symbol) }
    }

    /// A page of one group.
    private func link<Content: View>(_ title: LocalizedStringKey, _ symbol: String, detail: String = "", @ViewBuilder _ content: @escaping () -> Content) -> some View {
        NavigationLink {
            Form { content() }.formStyle(.grouped).navigationTitle(title).inlineNavigationTitle()
        } label: { row(title, symbol, detail: detail) }
    }

    @ViewBuilder private var folders: some View {
        let all = store.folders(of: accountID)
        Section {
            ForEach([("Входящие", MailboxRole.inbox), ("Черновики", .drafts), ("Отправленные", .sent), ("Корзина", .trash), ("Спам", .junk), ("Архив", .archive)] as [(LocalizedStringKey, MailboxRole)], id: \.1) { title, role in
                LabeledContent(title) { Text(all.first { $0.role == role }?.displayName ?? "—").foregroundStyle(.secondary) }
            }
        } footer: {
            Text("Приложение само находит эти папки у каждого ящика. Письмо, которое вы удаляете, уходит в корзину; корзину чистит сервер.")
        }
    }
}

/// The other addresses a mailbox may send from.
struct AliasesPage: View {
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let accountID: String
    @State private var aliases: [SenderAlias] = []
    @State private var loaded = false
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                ForEach(aliases.indices, id: \.self) { i in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            TextField("", text: $aliases[i].email, prompt: Text("Адрес")).labelsHidden().addressField(email: true)
                            TextField("", text: $aliases[i].name, prompt: Text("Имя (необязательно)")).labelsHidden().font(.callout).foregroundStyle(.secondary)
                        }
                        .opacity(aliases[i].enabled ? 1 : 0.5)
                        Toggle("Включён", isOn: $aliases[i].enabled).labelsHidden()
                    }
                }
                .onDelete { aliases.remove(atOffsets: $0) }
                Button("Добавить адрес") { aliases.append(SenderAlias(email: "", name: "", enabled: true)) }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Алиасы и другие адреса, с которых сервер разрешает отправку через этот ящик. Выбираются в письме в строке «От». Новый ящик для этого не нужен.")
                    Text("Выключенный адрес остаётся в списке, но в письме не предлагается.")
                }
            }
            if let error { Section { Label(error, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.red) } }
        }
        .formStyle(.grouped)
        .navigationTitle("Отправлять также с адресов")
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if saving { ProgressView().controlSize(.small) } else { Button("Сохранить") { Task { await save() } }.disabled(clean == kept) }
            }
        }
        .disabled(saving)
        .onAppear { if !loaded { loaded = true; aliases = kept } }
    }

    private var kept: [SenderAlias] { store.allAccounts.first { $0.id == accountID }?.aliases ?? [] }

    /// Without the lines that are no addresses.
    private var clean: [SenderAlias] {
        aliases.compactMap { a in
            let address = a.email.trimmingCharacters(in: .whitespaces)
            return address.contains("@") ? SenderAlias(email: address, name: a.name.trimmingCharacters(in: .whitespaces), enabled: a.enabled) : nil
        }
    }

    private func save() async {
        guard var config = store.allAccounts.first(where: { $0.id == accountID }) else { return }
        saving = true
        config.aliases = clean
        error = await store.updateAccount(config: config, password: nil)
        saving = false
        if error == nil { dismiss() }
    }
}

/// A white sign on a coloured tile, as the system's settings have them.
struct PictureTile: View {
    let symbol: String, tint: Color
    #if os(macOS)
    private static let side: CGFloat = 22
    #else
    private static let side: CGFloat = 29
    #endif

    var body: some View {
        Image(systemName: symbol).foregroundStyle(.white).font(.system(size: Self.side / 2, weight: .medium))
            .frame(width: Self.side, height: Self.side)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: Self.side / 4, style: .continuous))
            .accessibilityHidden(true)
    }
}
