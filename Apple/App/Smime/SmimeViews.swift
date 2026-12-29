import SwiftUI
import UniformTypeIdentifiers

/// Under the sender: signed, encrypted, or what is wrong with it. A tap shows the certificate.
struct SealLine: View {
    let message: MessageHeader
    @State private var shown: MailCertificate?
    @State private var file: CertificateFile?
    @State private var picking = false

    private var seal: LetterSeal? { Certificates.shared.seals[message.key] }

    private func words(_ s: LetterSeal.Signature) -> (text: String, symbol: String, tint: Color) {
        switch s {
        case .good: (String(localized: "Подписано"), "checkmark.seal.fill", .blue)
        case .untrusted: (String(localized: "Подписано, сертификат не проверен"), "seal", .orange)
        case .another(let c): (String(localized: "Подписал не отправитель, а \(c.addresses.first ?? c.name)"), "exclamationmark.triangle.fill", .red)
        case .broken: (String(localized: "Письмо изменили после подписи"), "xmark.seal.fill", .red)
        case .unchecked: (String(localized: "Подпись не удалось проверить"), "questionmark.circle", .secondary)
        }
    }

    private func words(_ l: LetterSeal.Lock) -> (text: String, symbol: String, tint: Color) {
        switch l {
        case .open: (String(localized: "Зашифровано"), "lock.fill", .blue)
        case .noCertificate: (String(localized: "Зашифровано, сертификата к письму здесь нет"), "lock.fill", .orange)
        case .damaged: (String(localized: "Зашифрованное письмо повреждено"), "lock.trianglebadge.exclamationmark", .red)
        }
    }

    var body: some View {
        if let seal {
            WrapLayout(spacing: 14) {
                if let s = seal.signature {
                    Button { shown = seal.certificate } label: { line(words(s), more: seal.certificate != nil) }
                        .buttonStyle(.plain)
                        .disabled(seal.certificate == nil)
                }
                if let l = seal.lock { line(words(l)) }
                if seal.lock == .noCertificate { Button("Добавить сертификат…") { picking = true }.font(.footnote.weight(.medium)).buttonStyle(.borderless) }
            }
            .sheet(item: $shown) { CertificateSheet(certificate: $0) }
            .modifier(AddsCertificate(picking: $picking, file: $file))
            .transition(.opacity)
        }
    }

    private func line(_ w: (text: String, symbol: String, tint: Color), more: Bool = false) -> some View {
        HStack(spacing: 5) {
            Image(systemName: w.symbol).foregroundStyle(w.tint)
            Text(w.text).foregroundStyle(w.tint == .red ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).multilineTextAlignment(.leading)
            if more { Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary) }
        }
        .font(.footnote)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Who a certificate belongs to, who gave it, and until when it holds.
struct CertificateSheet: View {
    let certificate: MailCertificate
    @Environment(\.dismiss) private var dismiss
    @State private var removing = false

    private var all: Certificates { .shared }
    private var isOwn: Bool { all.own.contains { $0.id == certificate.id } }
    private var isVouched: Bool { Certificates.isVouched(certificate.certificate, chain: [], at: .now) }
    private var print: String { stride(from: 0, to: certificate.id.count, by: 4).map { i in String(certificate.id.dropFirst(i).prefix(4)).uppercased() }.joined(separator: " ") }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Имя", value: certificate.name)
                    ForEach(certificate.addresses, id: \.self) { LabeledContent("Адрес", value: $0) }
                    if !certificate.issuer.isEmpty { LabeledContent("Кем выдан", value: certificate.issuer) }
                    if let d = certificate.until {
                        LabeledContent("Действует до") { Text(d.formatted(date: .long, time: .omitted)).foregroundStyle(certificate.isValid() ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red)) }
                    }
                }
                Section("Отпечаток SHA-256") { Text(print).font(.footnote.monospaced()).textSelection(.enabled) }
                if isOwn {
                    Section {
                        Button("Удалить сертификат", role: .destructive) { removing = true }
                    } footer: {
                        Text("Без него письма, зашифрованные для вас, на этом устройстве больше не откроются.")
                    }
                } else if all.trusted.contains(certificate.id) {
                    Section { Button("Больше не доверять", role: .destructive) { all.distrust(certificate); dismiss() } }
                } else if !isVouched {
                    Section {
                        Button("Доверять этому сертификату") { all.trust(certificate); Haptics.play(.success); dismiss() }
                    } footer: {
                        Text("Система не знает, кто выдал этот сертификат. Сверьте отпечаток с отправителем, например по телефону, и только тогда доверяйте.")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Сертификат")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
            .confirmationDialog("Удалить сертификат", isPresented: $removing, titleVisibility: .visible) {
                Button("Удалить", role: .destructive) { all.remove(certificate.id); dismiss() }
                Button("Отмена", role: .cancel) {}
            }
        }
        #if os(macOS)
        .frame(width: 440, height: 420)
        #endif
    }
}

/// The certificates of a mailbox, on its page in the settings.
struct CertificatesSection: View {
    let account: AccountConfig
    @State private var shown: MailCertificate?
    @State private var file: CertificateFile?
    @State private var picking = false

    /// Its own, and those that belong to none of the mailboxes: they still open old letters.
    private var list: [MailCertificate] {
        let here = [account.email] + account.aliases.map(\.email)
        let all = MailStore.shared.allAccounts.flatMap { [$0.email] + $0.aliases.map(\.email) }
        return Certificates.shared.own.map(\.face).filter { c in here.contains(where: c.belongs(to:)) || !all.contains(where: c.belongs(to:)) }
    }

    var body: some View {
        Section {
            ForEach(list) { c in
                Button { shown = c } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.addresses.first ?? c.name)
                            if let d = c.until {
                                (Text("Действует до") + Text(verbatim: " " + d.formatted(date: .long, time: .omitted))).font(.caption).foregroundStyle(c.isValid() ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                            }
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Button("Добавить сертификат…") { picking = true }
        } header: {
            Text("Подпись и шифрование (S/MIME)")
        } footer: {
            Text("Файл сертификата (.p12) выдаёт организация или удостоверяющий центр. С ним письма уходят подписанными, а зашифрованные для вас открываются. Чтобы зашифровать письмо другому человеку, нужно сначала получить от него подписанное.")
        }
        .sheet(item: $shown) { CertificateSheet(certificate: $0) }
        .modifier(AddsCertificate(picking: $picking, file: $file))
    }
}

/// A certificate file that waits for its password.
struct CertificateFile: Identifiable, Equatable {
    let id = UUID()
    let data: Data

    static func isOne(name: String, mime: String) -> Bool {
        mime.lowercased().contains("pkcs12") || ["p12", "pfx"].contains((name as NSString).pathExtension.lowercased())
    }
}

/// Picks a certificate file, asks for its password and puts it into the keychain.
struct AddsCertificate: ViewModifier {
    @Binding var picking: Bool
    @Binding var file: CertificateFile?
    @State private var password = ""
    @State private var problem: String?

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $picking, allowedContentTypes: [.pkcs12]) { result in
                guard case .success(let url) = result else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url) { file = CertificateFile(data: data) }
            }
            // Closed by its buttons alone: a late "it is gone" of one alert took the next one away with it.
            .alert("Пароль сертификата", isPresented: Binding(get: { file != nil && problem == nil }, set: { _ in }), presenting: file) { f in
                SecureField("Пароль", text: $password)
                    // Not one of the saved passwords, and not to be saved among them.
                    .textContentType(.oneTimeCode)
                Button("Добавить") { add(f) }
                Button("Отмена", role: .cancel) { password = ""; file = nil }
            } message: { _ in
                Text("Его задали, когда создавали файл. Сертификат останется в связке ключей этого устройства.")
            }
            .alert("Сертификат не добавлен", isPresented: Binding(get: { problem != nil }, set: { _ in })) {
                Button("Понятно", role: .cancel) { problem = nil }
            } message: { Text(problem ?? "") }
    }

    private func add(_ f: CertificateFile) {
        defer { password = "" }
        do {
            try Certificates.shared.add(f.data, password: password)
            file = nil
            Haptics.play(.success)
        } catch {
            Haptics.play(.failure)
            problem = switch error as? Certificates.ImportProblem {
            case .password: String(localized: "Пароль не подходит к этому файлу.")
            case .noMail: String(localized: "В сертификате нет адреса почты: он не для писем.")
            case .unreadable: String(localized: "В файле нет сертификата с ключом.")
            case nil: error.localizedDescription
            }
            file = nil
        }
    }
}
