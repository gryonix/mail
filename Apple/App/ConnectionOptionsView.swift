import SwiftUI

/// The usual port for a kind of encryption, so that choosing one moves the port
/// along with it — when the port was still the usual one for the old choice.
extension ConnectionSecurity {
    var usualImapPort: Int {
        switch self {
        case .auto, .tls: 993
        case .startTls, .plain: 143
        }
    }

    var usualSmtpPort: Int {
        switch self {
        case .auto, .tls: 465
        case .startTls: 587
        case .plain: 25
        }
    }
}

/// "Шифрование": how the IMAP and the SMTP connection are protected. Nothing but
/// a plain choice here; "no encryption" says in words what it costs.
struct SecurityPickers: View {
    @Binding var imap: ConnectionSecurity
    @Binding var smtp: ConnectionSecurity
    /// IMAP-only accounts have both; JMAP and Exchange are HTTPS and have neither.
    var body: some View {
        Section {
            Picker("IMAP", selection: $imap) { options }
            Picker("SMTP", selection: $smtp) { options }
        } header: {
            Text("Шифрование")
        } footer: {
            if imap == .plain || smtp == .plain {
                Text("Без шифрования пароль и письма пойдут по сети открытым текстом. Включайте только для сервера в вашей собственной сети.")
                    .foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder
    private var options: some View {
        Text("Автоматически").tag(ConnectionSecurity.auto)
        Text(verbatim: "TLS").tag(ConnectionSecurity.tls)
        Text(verbatim: "STARTTLS").tag(ConnectionSecurity.startTls)
        Text("Без шифрования").tag(ConnectionSecurity.plain)
    }
}

/// "Сертификат сервера": look at the certificate the server shows and, if it
/// is the person's own server, trust that one certificate (and only it).
struct CertificateTrustSection: View {
    @Environment(MailStore.self) private var store
    @Binding var trusted: String
    /// The account as the screen has it now: the server being asked is the one typed.
    let config: () -> AccountConfig
    let service: CertificateService

    @State private var shown: CertificateInfo?
    @State private var looking = false
    @State private var failure: String?

    var body: some View {
        Section {
            if !trusted.isEmpty {
                Label("Доверенный сертификат", systemImage: "checkmark.seal")
                Button("Не доверять", role: .destructive) { trusted = "" }
            }
            Button {
                Task { await look() }
            } label: {
                HStack {
                    Text("Посмотреть сертификат…")
                    if looking { Spacer(); ProgressView() }
                }
            }
            .disabled(looking)
            if let failure {
                Text(failure).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("Сертификат сервера")
        } footer: {
            Text("Нужен для своего сервера с самоподписанным сертификатом. Принимается только этот сертификат, любой другой по-прежнему отклоняется.")
        }
        .alert("Сертификат сервера", isPresented: Binding(get: { shown != nil }, set: { if !$0 { shown = nil } })) {
            if let shown, !shown.trustedBySystem {
                Button("Доверять") {
                    trusted = shown.sha256.replacingOccurrences(of: ":", with: "").lowercased()
                    self.shown = nil
                }
            }
            Button("Отмена", role: .cancel) { shown = nil }
        } message: {
            if let shown {
                if shown.trustedBySystem {
                    Text("Этот сертификат подтверждён публичным центром сертификации: доверять вручную не нужно.")
                } else {
                    Text("Отпечаток SHA-256:\n\(shown.sha256)\n\nДоверяйте, только если это ваш сервер и отпечаток совпадает с настоящим.")
                }
            }
        }
    }

    private func look() async {
        looking = true
        failure = nil
        defer { looking = false }
        let (info, error) = await store.serverCertificate(config: config(), service: service)
        if let info { shown = info } else { failure = error }
    }
}
