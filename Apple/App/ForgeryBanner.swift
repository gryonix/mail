import SwiftUI

/// "The sender may be forged", over a letter that only pretends to come from who it says (the core's
/// `sender_check.rs`). It says what was seen and what to do; the letter itself is not touched.
struct ForgeryBanner: View {
    let warning: SenderWarning
    @AppStorage("trustedSenders") private var trusted = ""

    /// Trusted for this one sign only: the address may be forged another way tomorrow.
    private static func mark(_ w: SenderWarning) -> String { "\(w.sign)|\(w.address.lowercased())" }

    static func warning(for message: MessageHeader, store: MailStore) async -> SenderWarning? {
        guard let box = store.folders(of: message.accountId).first(where: { $0.name == message.mailbox }), box.role != .drafts, box.role != .sent,
              let found = (try? await store.engine.senderWarning(accountId: message.accountId, mailbox: message.mailbox, uid: message.uid)) ?? nil else { return nil }
        let trusted = UserDefaults.standard.string(forKey: "trustedSenders") ?? ""
        return trusted.components(separatedBy: "\n").contains(mark(found)) ? nil : found
    }

    private var reason: String {
        switch warning.sign {
        case .nameIsAnotherAddress: String(localized: "В имени отправителя стоит \(warning.claimed), но письмо пришло с адреса \(warning.address).")
        case .nameIsACompany: String(localized: "Письмо подписано «\(warning.claimed)», но адрес \(warning.address) этой компании не принадлежит.")
        case .serverDoubts: String(localized: "Почтовый сервер не подтвердил, что письмо отправил владелец \(warning.claimed).")
        }
    }

    var body: some View {
        if !trusted.components(separatedBy: "\n").contains(Self.mark(warning)) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.shield.fill").font(.title2).foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Отправитель может быть подделан").font(.callout.weight(.semibold))
                    Text(reason).font(.footnote).textSelection(.enabled)
                    Text("Не открывайте ссылки и вложения и не вводите пароли, пока не проверите.").font(.footnote).foregroundStyle(.secondary)
                    Button("Доверять отправителю") {
                        Motion.run(Motion.smooth) { trusted = (trusted.split(separator: "\n").suffix(300).map(String.init) + [Self.mark(warning)]).joined(separator: "\n") }
                    }
                    .font(.footnote.weight(.medium))
                    .buttonStyle(.borderless)
                    .padding(.top, 2)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.red.opacity(0.35), lineWidth: 0.5) }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("forgery-warning")
        }
    }
}
