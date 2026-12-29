import SwiftUI

/// "Сервер и вход" of one mailbox: the protocol (IMAP, JMAP, Exchange), the
/// address of the server, the login and, when it should change, the password.
/// Nothing is saved until the new settings have been tried against the server.
struct AccountServerView: View {
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let accountID: String

    @State private var loaded = false
    @State private var proto = MailProtocol.imap
    @State private var email = ""
    @State private var login = ""
    @State private var imapHost = ""
    @State private var imapPort = "993"
    @State private var smtpHost = ""
    @State private var smtpPort = "465"
    @State private var serverURL = ""
    @State private var smtpLogin = ""
    @State private var imapSecurity = ConnectionSecurity.auto
    @State private var smtpSecurity = ConnectionSecurity.auto
    @State private var trustedCert = ""
    @State private var password = ""
    @State private var calendarServer = ""
    @State private var calendarLogin = ""
    @State private var calendarPassword = ""
    @State private var checking = false
    @State private var error: String?

    private var account: AccountConfig? { store.allAccounts.first { $0.id == accountID } }

    var body: some View {
        Form {
            if let account {
                if account.protocol == .graph {
                    Section {
                        Text("Microsoft 365: вход идёт через Microsoft, поэтому здесь нечего менять. Если вход перестал работать, удалите ящик и добавьте его заново.")
                            .font(.callout)
                    }
                } else {
                    editor
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Сервер и вход")
        .inlineNavigationTitle()
        .toolbar {
            if account?.protocol != .graph {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") { Task { await save() } }
                        .disabled(!canSave || checking)
                }
            }
        }
        .overlay {
            if checking {
                ProgressView("Проверяем соединение…")
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .disabled(checking)
        .onAppear(perform: load)
    }

    @ViewBuilder
    private var editor: some View {
        Section {
            Picker("Протокол", selection: $proto) {
                Text("IMAP").tag(MailProtocol.imap)
                Text("JMAP").tag(MailProtocol.jmap)
                Text(verbatim: "Exchange").tag(MailProtocol.ews)
            }
            .onChange(of: proto) { _, new in prefill(for: new) }
        } footer: {
            Text("Если сменить протокол или сервер, письма этого ящика загрузятся заново. Название и порядок ящика останутся.")
        }

        Section {
            field("Адрес", "name@example.com", text: $email, email: true)
        }

        switch proto {
        case .imap:
            Section("Серверы") {
                LabeledContent("IMAP") { hostAndPort($imapHost, $imapPort) }
                LabeledContent("SMTP") { hostAndPort($smtpHost, $smtpPort) }
            }
            SecurityPickers(imap: $imapSecurity, smtp: $smtpSecurity)
                .onChange(of: imapSecurity) { old, new in
                    if imapPort == String(old.usualImapPort) { imapPort = String(new.usualImapPort) }
                }
                .onChange(of: smtpSecurity) { old, new in
                    if smtpPort == String(old.usualSmtpPort) { smtpPort = String(new.usualSmtpPort) }
                }
        case .jmap:
            Section {
                field("Сервер", "mail.example.org", text: $serverURL, url: true)
            }
        case .ews, .graph:
            Section {
                field("Сервер", "Необязательно", text: $serverURL, url: true)
            }
        }

        Section {
            field("Логин", proto == .jmap ? "Пусто — пароль это токен" : "Адрес почты", text: $login)
            if proto == .imap {
                field("Логин SMTP", "Как у IMAP", text: $smtpLogin)
            }
            SecureField("Не менять", text: $password)
        } footer: {
            Text("Оставьте пароль пустым, чтобы проверить новые настройки прежним паролем.")
        }

        if !store.isOAuth(accountID) {
            Section {
                field("Адрес календаря", "Необязательно", text: $calendarServer, url: true)
                field("Логин календаря", "Как у почты", text: $calendarLogin)
                SecureField(hasCalendarPassword ? "Не менять" : "Как у почты", text: $calendarPassword)
            } header: {
                InfoHeader(String(localized: "Календарь и контакты"), note: String(localized: "Если у календаря и контактов другой адрес, логин или пароль, чем у почты, впишите их здесь. Пусто – как у почты. Подходят серверы с CalDAV и CardDAV: iCloud, Fastmail, Yahoo, Nextcloud, Stalwart и другие."))
            }
        }

        CertificateTrustSection(trusted: $trustedCert, config: draft, service: proto == .imap ? .imap : .https)

        if let error {
            Section {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        }
    }

    private func field(_ title: LocalizedStringKey, _ prompt: LocalizedStringKey, text: Binding<String>, email: Bool = false, url: Bool = false) -> some View {
        LabeledContent(title) {
            TextField("", text: text, prompt: Text(prompt)).labelsHidden()
                .multilineTextAlignment(.trailing)
                .addressField(email: email, url: url)
        }
    }

    private func hostAndPort(_ host: Binding<String>, _ port: Binding<String>) -> some View {
        HStack {
            TextField("", text: host, prompt: Text("сервер")).labelsHidden()
                .multilineTextAlignment(.trailing)
                .addressField()
            Text(":").foregroundStyle(.secondary)
            TextField("", text: port, prompt: Text("порт")).labelsHidden()
                .numberField()
                .frame(width: 52)
        }
    }

    private func load() {
        guard !loaded, let a = account else { return }
        loaded = true
        proto = a.protocol
        email = a.email
        login = a.login == a.email ? "" : a.login
        imapHost = a.imapHost
        imapPort = a.imapPort == 0 ? "993" : String(a.imapPort)
        smtpHost = a.smtpHost
        smtpPort = a.smtpPort == 0 ? "465" : String(a.smtpPort)
        serverURL = a.jmapUrl
        smtpLogin = a.smtpLogin
        imapSecurity = a.imapSecurity
        smtpSecurity = a.smtpSecurity
        trustedCert = a.trustedCert
        calendarServer = a.calendarServer
        calendarLogin = a.calendarLogin
    }

    private var hasCalendarPassword: Bool {
        Keychain.password(for: "cal:\(accountID)") != nil
    }

    /// The account as the screen has it now, for the certificate lookup.
    private func draft() -> AccountConfig {
        var config = account ?? suggestAccount(email: email, accountId: accountID)
        config.imapHost = imapHost.trimmingCharacters(in: .whitespaces)
        config.imapPort = UInt16(imapPort) ?? 993
        config.smtpHost = smtpHost.trimmingCharacters(in: .whitespaces)
        config.smtpPort = UInt16(smtpPort) ?? 465
        config.jmapUrl = serverURL.trimmingCharacters(in: .whitespaces)
        config.imapSecurity = imapSecurity
        config.smtpSecurity = smtpSecurity
        return config
    }

    /// Another protocol starts from what the address suggests, where the fields are empty.
    private func prefill(for new: MailProtocol) {
        let address = email.trimmingCharacters(in: .whitespaces).lowercased()
        guard address.contains("@") else { return }
        switch new {
        case .imap where imapHost.isEmpty:
            let s = suggestSettings(email: address)
            imapHost = s.imapHost; imapPort = String(s.imapPort)
            smtpHost = s.smtpHost; smtpPort = String(s.smtpPort)
        case .jmap where serverURL.isEmpty || account?.protocol != .jmap:
            serverURL = suggestJmapAccount(email: address, accountId: "").jmapUrl
        case .ews where account?.protocol != .ews:
            serverURL = ""
        default: break
        }
    }

    private var canSave: Bool {
        guard email.contains("@") else { return false }
        switch proto {
        case .imap: return !imapHost.trimmingCharacters(in: .whitespaces).isEmpty && !smtpHost.trimmingCharacters(in: .whitespaces).isEmpty
        case .jmap: return !serverURL.trimmingCharacters(in: .whitespaces).isEmpty
        case .ews, .graph: return true
        }
    }

    private func save() async {
        guard var config = account else { return }
        checking = true
        error = nil
        defer { checking = false }
        let address = email.trimmingCharacters(in: .whitespaces).lowercased()
        let typedLogin = login.trimmingCharacters(in: .whitespaces)
        config.email = address
        config.protocol = proto
        config.imapSecurity = proto == .imap ? imapSecurity : .auto
        config.smtpSecurity = proto == .imap ? smtpSecurity : .auto
        config.smtpLogin = proto == .imap ? smtpLogin.trimmingCharacters(in: .whitespaces) : ""
        config.trustedCert = trustedCert
        config.calendarServer = calendarServer.trimmingCharacters(in: .whitespaces)
        config.calendarLogin = calendarLogin.trimmingCharacters(in: .whitespaces)
        switch proto {
        case .imap:
            config.imapHost = imapHost.trimmingCharacters(in: .whitespaces)
            config.imapPort = UInt16(imapPort) ?? 993
            config.smtpHost = smtpHost.trimmingCharacters(in: .whitespaces)
            config.smtpPort = UInt16(smtpPort) ?? 465
            config.jmapUrl = ""
            config.login = typedLogin.isEmpty ? address : typedLogin
        case .jmap:
            config.imapHost = ""; config.imapPort = 0
            config.smtpHost = ""; config.smtpPort = 0
            config.jmapUrl = serverURL.trimmingCharacters(in: .whitespaces)
            config.login = typedLogin
        case .ews, .graph:
            config.imapHost = ""; config.imapPort = 0
            config.smtpHost = ""; config.smtpPort = 0
            config.jmapUrl = serverURL.trimmingCharacters(in: .whitespaces)
            config.login = typedLogin.isEmpty ? address : typedLogin
        }
        if let failure = await store.updateAccount(config: config, password: password.isEmpty ? nil : password) {
            error = failure
            return
        }
        if store.isOAuth(accountID) { return dismiss() }
        // The calendar's own password, kept apart from the mail one. Taking the
        // login away takes the password with it: the calendar is then as the mail is.
        let calendarKey = "cal:\(config.id)"
        if !calendarPassword.isEmpty {
            try? Keychain.save(password: calendarPassword, for: calendarKey)
            store.engine.calendarUnlock(accountId: config.id, password: calendarPassword)
            calendarPassword = ""
        } else if config.calendarLogin.isEmpty, Keychain.password(for: calendarKey) != nil {
            Keychain.delete(accountID: calendarKey)
            store.engine.calendarUnlock(accountId: config.id, password: "")
        }
        // A server that has no calendar must not stay marked as one.
        if (config.useCalendar || config.useReminders) && !calendarServer.isEmpty {
            do {
                _ = try await store.engine.calendarDiscover(accountId: config.id, server: calendarServer.trimmingCharacters(in: .whitespaces))
            } catch {
                config.useCalendar = false
                config.useReminders = false
                _ = await store.updateAccount(config: config, password: nil)
                self.error = String(localized: "Календарь на сервере не найден. Ящик сохранён без календаря.")
                    + "\n" + String(localized: "Если у календаря другой адрес, логин или пароль, чем у почты, впишите их и включите календарь снова.")
                    + "\n" + store.message(for: error)
                return
            }
        }
        if config.useCalendar || config.useReminders {
            await CalendarStore.shared.reload()
            await RemindersStore.shared.reload()
        }
        dismiss()
    }
}
