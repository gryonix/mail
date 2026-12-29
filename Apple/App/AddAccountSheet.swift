import SwiftUI

/// Two fields and a button in the common case: the address decides the
/// servers, and the advanced section only opens when the guess is wrong.
struct AddAccountSheet: View {
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    /// One screen per step, the way the system's own "Add Account" goes: first the
    /// kind of mailbox, then only what that kind needs.
    enum Step: Hashable {
        case password(Kind)
        case jmap
        case exchange
        case exchangePassword
        case exchangeManual
        case microsoftSetup
    }

    /// Mailboxes that are an address, a password and servers the address gives away.
    enum Kind: String, Hashable {
        case icloud, google, yahoo, aol, outlook, other

        var title: String {
            switch self {
            case .icloud: "iCloud"
            case .google: "Google"
            case .yahoo: "Yahoo"
            case .aol: "AOL"
            case .outlook: "Outlook.com"
            case .other: String(localized: "Другой ящик")
            }
        }
    }

    @State private var path: [Step] = []
    @State private var askMicrosoft = false
    @State private var askOutlook = false
    /// The sign-in that was waiting for a Client ID.
    @State private var pendingProvider: OAuthProvider?
    @State private var email = ""
    @State private var password = ""
    @State private var displayName = MyCard.name
    @State private var suggestion: Suggestion?
    @State private var imapHost = ""
    @State private var imapPort = "993"
    /// Empty: the address is the login. Servers that sign in by a short user name (a university's Exchange) need it.
    @State private var imapLogin = ""
    @State private var smtpLogin = ""
    @State private var imapSecurity = ConnectionSecurity.auto
    @State private var smtpSecurity = ConnectionSecurity.auto
    /// SHA-256 of the one certificate the person chose to trust; empty: only public authorities.
    @State private var trustedCert = ""
    @State private var smtpHost = ""
    @State private var smtpPort = "465"
    @State private var protocolChoice: MailProtocol = .imap
    @State private var jmapUrl = ""
    @State private var jmapLogin = ""
    @State private var ewsServer = ""
    @State private var ewsDomain = ""
    @State private var ewsLogin = ""
    @State private var jmapUrlIsSuggested = false
    @State private var lastSuggestedLogin = ""
    @State private var showAdvanced = false
    /// The look on the network for an unknown domain's servers (`discoverSettings`).
    @State private var discovering: Task<Void, Never>?
    @State private var isChecking = false
    @State private var error: String?

    var body: some View {
        NavigationStack(path: $path) {
            kindList
                .navigationTitle("Новый ящик")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Отмена") { dismiss() }
                    }
                }
                .navigationDestination(for: Step.self) { step in
                    stepView(step)
                }
        }
        #if DEBUG
        // -gmAddOther <address>: straight to "Other mailbox" with the address typed (window pictures).
        .onAppear {
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-gmAddOther"), i + 1 < args.count {
                begin(.password(.other), .imap)
                let typed = args[i + 1]
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { email = typed }
            }
        }
        #endif
        .confirmationDialog("Как войти в Outlook?", isPresented: $askOutlook, titleVisibility: .visible) {
            Button("Паролем приложения") { begin(.password(.outlook), .imap) }
            Button("Через Microsoft") {
                reset(.imap)
                Task { await signIn(with: .microsoft) }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Через Microsoft: вход на странице Microsoft, нужен Client ID, push доступен. Пароль приложения: Microsoft больше не принимает его для чтения почты, ящик может не подключиться.")
        }
        .alert("Войти через Microsoft?", isPresented: $askMicrosoft) {
            Button("Войти") { Task { await signIn(with: .microsoftGraph) } }
            Button("Настроить вручную") { path.append(.exchangePassword) }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Если ящик на Microsoft 365 (Exchange Online), войдите без пароля: адрес будет передан Microsoft для поиска настроек. Иначе настройте вручную.")
        }
        .overlay {
            if isChecking {
                ProgressView("Проверяем соединение…")
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        #if os(macOS)
        .frame(width: 560, height: 640)
        #endif
    }

    // MARK: - Choosing the kind

    private var kindList: some View {
        List {
            Section {
                kindRow("iCloud", icon: "icloud.fill", color: .cyan) { begin(.password(.icloud), .imap) }
                kindRow("Microsoft Exchange", icon: "building.2.fill", color: .blue) { begin(.exchange, .ews) }
                kindRow("Google", icon: "g.circle.fill", color: .red) { begin(.password(.google), .imap) }
                kindRow("Yahoo", icon: "y.circle.fill", color: .purple) { begin(.password(.yahoo), .imap) }
                kindRow("AOL", icon: "a.circle.fill", color: .indigo) { begin(.password(.aol), .imap) }
                kindRow("Outlook.com", icon: "envelope.fill", color: .blue) { askOutlook = true }
            }
            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
            Section("Другое") {
                kindRow("Другой ящик (IMAP и SMTP)", icon: "envelope", color: .gray) { begin(.password(.other), .imap) }
                kindRow("Свой сервер JMAP", icon: "server.rack", color: .gray) { begin(.jmap, .jmap) }
                kindRow("Client ID для входа через Microsoft", icon: "key.fill", color: .gray) {
                    pendingProvider = nil
                    path.append(.microsoftSetup)
                }
            }
        }
        .disabled(isChecking)
    }

    private func kindRow(_ title: LocalizedStringKey, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(color.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text(title)
                    .font(.title3)
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The icon sat a full default inset away from the card's edge.
        .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 16))
    }

    private func reset(_ protocolChoice: MailProtocol) {
        email = ""; password = ""; displayName = MyCard.name
        suggestion = nil
        imapHost = ""; imapPort = "993"; smtpHost = ""; smtpPort = "465"; imapLogin = ""
        smtpLogin = ""; imapSecurity = .auto; smtpSecurity = .auto; trustedCert = ""
        jmapUrl = ""; jmapLogin = ""; jmapUrlIsSuggested = false; lastSuggestedLogin = ""
        ewsServer = ""; ewsDomain = ""; ewsLogin = ""
        showAdvanced = false
        error = nil
        self.protocolChoice = protocolChoice
    }

    private func begin(_ step: Step, _ protocolChoice: MailProtocol) {
        reset(protocolChoice)
        if case .password(.other) = step { showAdvanced = true }
        path.append(step)
    }

    @ViewBuilder
    private func stepView(_ step: Step) -> some View {
        switch step {
        case .password(let kind): passwordForm(kind)
        case .jmap: jmapForm
        case .exchange: exchangeStart
        case .exchangePassword: exchangePasswordForm
        case .exchangeManual: exchangeManualForm
        case .microsoftSetup:
            MicrosoftSetupView {
                path.removeAll { $0 == .microsoftSetup }
                if let provider = pendingProvider {
                    pendingProvider = nil
                    Task { await signIn(with: provider) }
                }
            }
        }
    }

    // MARK: - Forms

    private func inputRow(_ title: LocalizedStringKey, _ prompt: LocalizedStringKey, text: Binding<String>, kind: FieldKind = .plain) -> some View {
        LabeledContent {
            TextField("", text: text, prompt: Text(prompt))
                .multilineTextAlignment(.leading)
                #if os(iOS)
                .keyboardType(kind == .email ? .emailAddress : kind == .url ? .URL : .default)
                .textInputAutocapitalization(kind == .name ? .words : .never)
                .autocorrectionDisabled(kind != .name)
                #endif
        } label: {
            Text(title).frame(minWidth: 88, alignment: .leading)
        }
    }

    private func secretRow(_ prompt: LocalizedStringKey) -> some View {
        LabeledContent {
            SecureField("", text: $password, prompt: Text(prompt))
        } label: {
            Text("Пароль").frame(minWidth: 88, alignment: .leading)
        }
    }

    private enum FieldKind { case email, url, name, plain }

    private func errorSection() -> some View {
        Group {
            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private func nextButton(_ title: LocalizedStringKey, enabled: Bool, action: @escaping () -> Void) -> some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button(title, action: action)
                .disabled(!enabled || isChecking)
        }
    }

    private func passwordForm(_ kind: Kind) -> some View {
        Form {
            Section {
                inputRow("Адрес", "name@example.com", text: $email, kind: .email)
                    .onChange(of: email) { _, new in applySuggestion(for: new) }
                secretRow("Обязательно")
                inputRow("Имя отправителя", "Необязательно", text: $displayName, kind: .name)
            }

            if let suggestion, suggestion.needsAppPassword {
                appPasswordHint(suggestion)
            }

            #if os(macOS)
            macServerSections
            #else
            Section {
                DisclosureGroup("Серверы", isExpanded: $showAdvanced) {
                    LabeledContent("IMAP") {
                        HStack {
                            TextField("", text: $imapHost, prompt: Text("сервер")).labelsHidden()
                                .multilineTextAlignment(.trailing)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                #endif
                            Text(":").foregroundStyle(.secondary)
                            TextField("", text: $imapPort, prompt: Text("порт")).labelsHidden().frame(width: 52)
                        }
                    }
                    LabeledContent("SMTP") {
                        HStack {
                            TextField("", text: $smtpHost, prompt: Text("сервер")).labelsHidden()
                                .multilineTextAlignment(.trailing)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                #endif
                            Text(":").foregroundStyle(.secondary)
                            TextField("", text: $smtpPort, prompt: Text("порт")).labelsHidden().frame(width: 52)
                        }
                    }
                    LabeledContent("Логин") {
                        TextField("", text: $imapLogin, prompt: Text("Адрес почты")).labelsHidden()
                            .multilineTextAlignment(.trailing)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                    }
                    if suggestion?.guessed == true {
                        Text("Настройки угаданы по домену — если сервер другой, поправьте здесь.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("Серверы определятся по адресу.")
            }

            if showAdvanced {
                SecurityPickers(imap: $imapSecurity, smtp: $smtpSecurity)
                    .onChange(of: imapSecurity) { old, new in
                        if imapPort == String(old.usualImapPort) { imapPort = String(new.usualImapPort) }
                    }
                    .onChange(of: smtpSecurity) { old, new in
                        if smtpPort == String(old.usualSmtpPort) { smtpPort = String(new.usualSmtpPort) }
                    }
                Section {
                    LabeledContent("Логин SMTP") {
                        TextField("", text: $smtpLogin, prompt: Text("Как у IMAP")).labelsHidden()
                            .multilineTextAlignment(.trailing)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                    }
                }
                CertificateTrustSection(trusted: $trustedCert, config: draftImapConfig, service: .imap)
            }

            #endif

            errorSection()
        }
        .formStyle(.grouped)
        .navigationTitle(kind.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { nextButton("Добавить", enabled: canAdd) { Task { await add() } } }
    }

    #if os(macOS)
    /// The Mac shows the servers as plain rows, a label on the left and the field on the right,
    /// as Mail on the Mac does. (In a Mac form a text field's title is drawn as a label beside
    /// it, not as a hint inside: the shared layout turned "port" into a squeezed "por t" and
    /// left the login field no width at all.)
    @ViewBuilder
    private var macServerSections: some View {
        Section {
            macField("Сервер", "imap.example.com", text: $imapHost)
            macField("Порт", "993", text: $imapPort)
            Picker("Шифрование", selection: $imapSecurity) { securityChoices }
                .onChange(of: imapSecurity) { old, new in
                    if imapPort == String(old.usualImapPort) { imapPort = String(new.usualImapPort) }
                }
        } header: {
            Text("Входящая почта (IMAP)")
        }
        Section {
            macField("Сервер", "smtp.example.com", text: $smtpHost)
            macField("Порт", "465", text: $smtpPort)
            Picker("Шифрование", selection: $smtpSecurity) { securityChoices }
                .onChange(of: smtpSecurity) { old, new in
                    if smtpPort == String(old.usualSmtpPort) { smtpPort = String(new.usualSmtpPort) }
                }
        } header: {
            Text("Исходящая почта (SMTP)")
        }
        Section {
            macField("Логин", "Как адрес", text: $imapLogin)
            macField("Логин SMTP", "Как у IMAP", text: $smtpLogin)
        } header: {
            Text("Вход")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Если сервер не принимает адрес как логин, впишите имя пользователя: в университетах и на Exchange это часто короткое имя, а не адрес.")
                if suggestion?.guessed == true {
                    Text("Настройки угаданы по домену — если сервер другой, поправьте здесь.")
                } else {
                    Text("Серверы определятся по адресу.")
                }
                if imapSecurity == .plain || smtpSecurity == .plain {
                    Text("Без шифрования пароль и письма пойдут по сети открытым текстом. Включайте только для сервера в вашей собственной сети.")
                        .foregroundStyle(.red)
                }
            }
        }
        CertificateTrustSection(trusted: $trustedCert, config: draftImapConfig, service: .imap)
    }

    private func macField(_ title: LocalizedStringKey, _ prompt: LocalizedStringKey, text: Binding<String>) -> some View {
        TextField(text: text, prompt: Text(prompt)) { Text(title) }
            .textContentType(.none)
            .autocorrectionDisabled()
    }

    @ViewBuilder
    private var securityChoices: some View {
        Text("Автоматически").tag(ConnectionSecurity.auto)
        Text(verbatim: "TLS").tag(ConnectionSecurity.tls)
        Text(verbatim: "STARTTLS").tag(ConnectionSecurity.startTls)
        Text("Без шифрования").tag(ConnectionSecurity.plain)
    }
    #endif

    private func appPasswordHint(_ suggestion: Suggestion) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label("\(suggestion.provider) не принимает обычный пароль. Нужен пароль приложения.",
                      systemImage: "exclamationmark.shield")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)
                if let note = Self.note(for: suggestion.noteKey) {
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                }
                if let url = URL(string: suggestion.appPasswordUrl), !suggestion.appPasswordUrl.isEmpty {
                    Link("Создать пароль приложения", destination: url)
                        .font(.callout.weight(.medium))
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var jmapForm: some View {
        Form {
            Section {
                inputRow("Адрес", "name@example.com", text: $email, kind: .email)
                    .onChange(of: email) { _, new in applySuggestion(for: new) }
                secretRow("Обязательно")
                inputRow("Имя отправителя", "Необязательно", text: $displayName, kind: .name)
            }
            Section {
                inputRow("Сервер", "mail.example.org", text: $jmapUrl, kind: .url)
                inputRow("Логин", "Пусто — пароль это токен", text: $jmapLogin)
            } footer: {
                Text("Письма уходят через тот же сервер — SMTP не нужен.")
            }
            CertificateTrustSection(trusted: $trustedCert, config: draftHttpsConfig, service: .https)
            errorSection()
        }
        .formStyle(.grouped)
        .navigationTitle("JMAP")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { nextButton("Добавить", enabled: canAdd) { Task { await add() } } }
    }

    // Exchange: the address first, then how to sign in, then the password, and
    // the server fields only when the address did not give the server away.

    private var exchangeStart: some View {
        Form {
            Section {
                inputRow("Адрес", "name@example.com", text: $email, kind: .email)
            } footer: {
                Text("Приложение только читает и отправляет почту: управление устройством администратору не передаётся.")
            }
            errorSection()
        }
        .formStyle(.grouped)
        .navigationTitle("Exchange")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { nextButton("Далее", enabled: email.contains("@")) { askMicrosoft = true } }
    }

    private var exchangePasswordForm: some View {
        Form {
            Section {
                LabeledContent {
                    Text(email)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text("Адрес").frame(minWidth: 88, alignment: .leading)
                }
                secretRow("Обязательно")
            } footer: {
                Text("Приложение только читает и отправляет почту: управление устройством администратору не передаётся.")
            }
            errorSection()
        }
        .formStyle(.grouped)
        .navigationTitle("Exchange")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            nextButton("Далее", enabled: !password.isEmpty) {
                Task { await addExchange(fromPasswordStep: true) }
            }
        }
    }

    private var exchangeManualForm: some View {
        Form {
            Section {
                inputRow("Адрес", "name@example.com", text: $email, kind: .email)
            }
            Section {
                inputRow("Сервер", "Необязательно", text: $ewsServer, kind: .url)
            } footer: {
                Text("Например mail.company.com. Если оставить пустым, сервер будет найден автоматически.")
            }
            Section {
                inputRow("Домен", "Необязательно", text: $ewsDomain)
                inputRow("Логин", "Адрес почты", text: $ewsLogin)
                secretRow("Обязательно")
            } footer: {
                Text("Нужен вход по логину и паролю через HTTPS: Basic или NTLM (для серверов с доменом). Серверы только с Kerberos не поддерживаются.")
            }
            CertificateTrustSection(trusted: $trustedCert, config: draftHttpsConfig, service: .https)
            errorSection()
        }
        .formStyle(.grouped)
        .navigationTitle("Exchange")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            nextButton("Добавить", enabled: email.contains("@") && !password.isEmpty) {
                Task { await addExchange(fromPasswordStep: false) }
            }
        }
    }

    /// What a provider-specific warning says, in the person's language. The
    /// core only names it; the words live here.
    private static func note(for key: String) -> String? {
        switch key {
        case "outlook_oauth":
            String(localized: "Создайте пароль приложения в настройках аккаунта Microsoft (нужна двухэтапная проверка) и вставьте его вместо обычного пароля. Если Microsoft его отклоняет, вернитесь назад и выберите вход через Microsoft.")
        case "gmail_app_password":
            String(localized: "Сначала включите двухэтапную проверку в аккаунте Google: без неё пароли приложений недоступны. Затем создайте пароль приложения и вставьте его (16 букв, без пробелов) вместо обычного пароля.")
        case "gmx_imap":
            String(localized: "В настройках GMX включите доступ по IMAP/POP3.")
        default:
            nil
        }
    }

    private var canAdd: Bool {
        guard email.contains("@"), !password.isEmpty else { return false }
        if protocolChoice == .jmap { return !jmapUrl.trimmingCharacters(in: .whitespaces).isEmpty }
        return !imapHost.isEmpty && !smtpHost.isEmpty
    }

    private func applySuggestion(for address: String) {
        guard address.contains("@") else { return }
        // Most JMAP servers (Stalwart, Fastmail with a password) log in with the
        // full address; an empty login means "the password is a token", which
        // is the rarer case and is chosen by clearing the field on purpose.
        if protocolChoice == .jmap, jmapLogin.isEmpty || jmapLogin == lastSuggestedLogin {
            jmapLogin = address.lowercased()
            lastSuggestedLogin = address.lowercased()
        }
        if protocolChoice == .jmap, jmapUrl.isEmpty || jmapUrlIsSuggested {
            let j = suggestJmapAccount(email: address.lowercased(), accountId: "")
            jmapUrl = j.jmapUrl
            jmapUrlIsSuggested = true
        }
        let s = suggestSettings(email: address.lowercased())
        suggestion = s
        imapHost = s.imapHost
        imapPort = String(s.imapPort)
        smtpHost = s.smtpHost
        smtpPort = String(s.smtpPort)
        // A guess is exactly the case where the user should see the fields.
        showAdvanced = s.guessed
        // A guess is only names: ask the network which of the usual names answer, also on
        // the parent domain (student.uni.example keeps its mail on mail.uni.example). What the
        // person changed by hand is kept.
        discovering?.cancel()
        guard s.guessed else { return }
        let typed = address.lowercased()
        discovering = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            let found = await discoverSettings(email: typed)
            guard !Task.isCancelled, email.lowercased() == typed else { return }
            if imapHost == s.imapHost, imapPort == String(s.imapPort) {
                imapHost = found.imapHost
                imapPort = String(found.imapPort)
            }
            if smtpHost == s.smtpHost, smtpPort == String(s.smtpPort) {
                smtpHost = found.smtpHost
                smtpPort = String(found.smtpPort)
            }
        }
    }

    /// Google or Microsoft: the provider's own page, then the same checks and the
    /// same saving as a mailbox added with a password — only the secret differs.
    private func signIn(with provider: OAuthProvider) async {
        // No Client ID yet: ask for it here, then carry on with this sign-in.
        guard provider.isConfigured else {
            pendingProvider = provider
            if !path.contains(.microsoftSetup) { path.append(.microsoftSetup) }
            return
        }
        isChecking = true
        error = nil
        defer { isChecking = false }
        do {
            let (address, tokens) = try await OAuthClient.signIn(with: provider)
            var config = provider == .microsoftGraph
                ? suggestGraphAccount(email: address, accountId: UUID().uuidString)
                : {
                    let s = suggestSettings(email: address)
                    return AccountConfig(
                        id: UUID().uuidString, email: address, displayName: "",
                        imapHost: s.imapHost, imapPort: s.imapPort, smtpHost: s.smtpHost, smtpPort: s.smtpPort,
                        login: address, protocol: .imap, jmapUrl: "", imapSecurity: .auto, smtpSecurity: .auto)
                }()
            config.displayName = displayName
            let secret = oauthSecret(accessToken: tokens.access)
            if let failure = await store.verify(config: config, password: secret) {
                error = failure
                return
            }
            if await store.addAccount(config: config, password: secret, keychainValue: tokens.keychainValue) {
                dismiss()
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Exchange on the company's own server. The first try leaves the server to
    /// Autodiscover; when that fails the manual page opens with the reason.
    private func addExchange(fromPasswordStep: Bool) async {
        isChecking = true
        error = nil
        defer { isChecking = false }

        var config = suggestEwsAccount(
            email: email.lowercased(), accountId: UUID().uuidString,
            server: ewsServer.trimmingCharacters(in: .whitespaces))
        config.displayName = displayName
        config.trustedCert = trustedCert
        let user = ewsLogin.trimmingCharacters(in: .whitespaces)
        let domain = ewsDomain.trimmingCharacters(in: .whitespaces)
        if !domain.isEmpty {
            let name = user.isEmpty ? String(email.split(separator: "@").first ?? "") : user
            config.login = domain + "\\" + name
        } else if !user.isEmpty {
            config.login = user
        }
        if let failure = await store.verify(config: config, password: password) {
            error = failure
            if fromPasswordStep { path.append(.exchangeManual) }
            return
        }
        if await store.addAccount(config: config, password: password) { dismiss() }
    }

    /// The IMAP account as typed so far: what the certificate lookup asks.
    private func draftImapConfig() -> AccountConfig {
        var config = suggestAccount(email: email.lowercased(), accountId: "draft")
        config.imapHost = imapHost.trimmingCharacters(in: .whitespaces)
        config.imapPort = UInt16(imapPort) ?? 993
        config.smtpHost = smtpHost.trimmingCharacters(in: .whitespaces)
        config.smtpPort = UInt16(smtpPort) ?? 465
        config.imapSecurity = imapSecurity
        config.smtpSecurity = smtpSecurity
        return config
    }

    /// A JMAP or Exchange server as typed so far.
    private func draftHttpsConfig() -> AccountConfig {
        var config = suggestEwsAccount(email: email.lowercased(), accountId: "draft", server: "")
        config.jmapUrl = protocolChoice == .jmap
            ? jmapUrl.trimmingCharacters(in: .whitespaces)
            : ewsServer.trimmingCharacters(in: .whitespaces)
        return config
    }

    private func add() async {
        isChecking = true
        error = nil
        defer { isChecking = false }

        let isJmap = protocolChoice == .jmap
        let config = AccountConfig(
            id: UUID().uuidString,
            email: email.lowercased(),
            displayName: displayName,
            imapHost: isJmap ? "" : imapHost,
            imapPort: isJmap ? 0 : (UInt16(imapPort) ?? 993),
            smtpHost: isJmap ? "" : smtpHost,
            smtpPort: isJmap ? 0 : (UInt16(smtpPort) ?? 465),
            login: isJmap
                ? jmapLogin.trimmingCharacters(in: .whitespaces)
                : (imapLogin.trimmingCharacters(in: .whitespaces).isEmpty ? email.lowercased() : imapLogin.trimmingCharacters(in: .whitespaces)),
            protocol: protocolChoice,
            jmapUrl: isJmap ? jmapUrl.trimmingCharacters(in: .whitespaces) : "",
            imapSecurity: isJmap ? .auto : imapSecurity,
            smtpSecurity: isJmap ? .auto : smtpSecurity,
            smtpLogin: isJmap ? "" : smtpLogin.trimmingCharacters(in: .whitespaces),
            trustedCert: trustedCert
        )

        if let failure = await store.verify(config: config, password: password) {
            error = failure
            showAdvanced = !isJmap
            return
        }
        if await store.addAccount(config: config, password: password) {
            dismiss()
        }
    }
}
