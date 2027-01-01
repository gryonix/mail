import SwiftUI

/// The one-time code of a letter, and whether a link in it is one that is used once (signing in, confirming an address).
enum LetterCode {
    /// Looked for in fresh letters only: an old code opens nothing any more.
    static let codeAge: TimeInterval = 86_400, linkAge: TimeInterval = 7 * 86_400

    private static func has(_ s: String, _ pattern: String) -> Bool { s.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }

    /// "Code" in the languages of the app, not as the end of another word (Gutscheincode, промокод).
    private static let word = #"(?<!\p{L})(?:codes?|pin|otp|passcode|einmalcode|bestätigungscode|sicherheitscode|anmeldecode|zugangscode|prüfcode|c[oó]digo|codice|kod(?:u|en|as|s)?|k[oó]d(?:ot|ja)?|koodi|kood|kode|koda|cod(?:ul)?|cód|kodiċi|код(?:а|ом)?|пароль|κωδικ[όο]ς|engangskode|engångskod|verificatiecode|beveiligingscode|inlogcode)(?!\p{L})|コード|验证码|驗證碼|認証番号|校验码"#
    /// What a number is besides a code to sign in with.
    private static let other = #"promo|discount|coupon|voucher|gift|gutschein|rabatt|aktions|postal|zip|postleit|plz|area code|booking|reservation|buchung|tracking|sendung|order|bestell|invoice|rechnung|customer|kunden|скидк|промо|купон|почтов|индекс|заказ|брон|трек|réduction|réservation|commande|descuento|reserva|pedido|sconto|prenotazione|ordine|rabat|zamówien|qr"#
    private static let token = #"(?<![\p{L}\d.,:/+#€$£-])(?:[A-Z]{1,3}-)?(\d{3}[ \u00A0-]\d{3}|\d{4,8}|(?=[A-Z0-9]*\d)(?=[A-Z0-9]*[A-Z])[A-Z0-9]{5,8})(?![\p{L}\d/€$£%-]|[.,:]\d)"#
    private static let codeSearch = try? NSRegularExpression(pattern: token)

    /// The code itself, as it is to be typed.
    static func find(subject: String, text: String) -> String? {
        let all = subject + "\n" + text.prefix(6000)
        guard has(all, word), let search = codeSearch else { return nil }
        for m in search.matches(in: all, range: NSRange(all.startIndex..., in: all)) {
            guard let whole = Range(m.range, in: all), let digits = Range(m.range(at: 1), in: all) else { continue }
            let before = String(all[..<whole.lowerBound].suffix(110)), after = String(all[whole.upperBound...].prefix(50))
            // The nearest words decide: a letter can have a code and an order number.
            guard has(before, word) || has(after, word), !has(String(before.suffix(50)), other) else { continue }
            let said = String(all[digits])
            if said.count == 4, let year = Int(said), (1990...2100).contains(year) { continue }
            // "G-123456" is typed without the letter in front of it.
            return said.filter { $0.isNumber || $0.isLetter }
        }
        return nil
    }

    private static let confirm = #"verif|confirm|bestätig|подтверд|підтверд|потвърд|potwierd|potvr|ověř|overen|overte|preveri|bekræft|bekräft|vahvist|kinnita|apstiprin|patvirtin|megerősít|erősíts|επιβεβ|επαλήθ|ikkonferma|deimhnigh|bevestig|activat|aktivier|aktiv|актив|vérifi|確認|認証|验证|確认|确认|激活"#
    private static let account = #"e-?mail|(?<!\p{L})mail|account|konto|compte|cuenta|(?<!\p{L})conta(?!\p{L})|аккаунт|акаунт|уч[её]тн|обліков|почт|пошт|имейл|адрес|address|adres|registr|регистрац|реєстрац|sign[- ]?(?:up|in)|log[- ]?in|účet|račun|λογαριασμ|профил|профіл|profil|tili|paskyr|fiók|メール|アカウント|邮箱|邮件|账户|账号|帐户|电子"#
    private static let whole = #"magic link|(?:sign|log)[- ]?in link|link to (?:sign|log) in|anmelde-?link|login-?link|ссылк\p{L}* для входа|вход по ссылке|посиланн\p{L}* для входу|lien de connexion|enlace de (?:inicio|acceso)|link (?:di|per l.)accesso|link do logowania|inloglink|(?:reset|forgot|change)\p{L}* .{0,20}password|password reset|passwor[dt].{0,20}zurück|сброс\p{L}* .{0,20}парол|восстановлени\p{L}* .{0,20}(?:парол|доступ)|скидання .{0,20}парол|mot de passe.{0,20}(?:réinit|oubli)|réinitialis.{0,30}mot de passe|(?:restablec|recuper).{0,20}contraseña|reimposta.{0,20}password"#
    private static let business = #"order|booking|appointment|payment|invoice|statement|transfer|receipt|bestellung|termin|buchung|zahlung|überweis|rechnung|auszug|заказ|брон|оплат|плат[её]ж|перевод|сч[её]т|выписк|встреч|commande|paiement|rendez|réservation|pago|pedido|cita|reserva|ordine|pagamento|prenotazione|zamówien|płatnoś"#
    private static let aside = #"unsubscribe|abmeld|abbestell|отпис|відпис|désabonn|desinscri|baja|disiscri|privacy|datenschutz|конфиденциальн|terms|impressum|imprint|support|help|hilfe|помощ|facebook\.|instagram\.|twitter\.|/x\.com|linkedin\.|youtube\.|apps\.apple\.|play\.google\."#

    /// A letter whose link signs in, confirms an address or sets a new password. Told by the subject alone: a "Log in" stands under many letters.
    static func signsIn(subject: String) -> Bool {
        guard !has(subject, business) else { return false }
        return has(subject, whole) || has(subject, confirm) && has(subject, account)
    }

    static func isAside(_ url: URL) -> Bool { has(url.absoluteString, aside) }
}

/// Letters whose code was copied or whose link was opened. With the setting on they go to the bin once they are left.
@MainActor
enum UsedLetters {
    static let key = "usedCodes", listKey = "usedLetters"
    static var isOn: Bool { UserDefaults.standard.string(forKey: key) == "trash" }

    /// Kept over a restart: the letter can still be open then.
    private static var waiting: [LetterRef] = UserDefaults.standard.data(forKey: listKey).flatMap { try? JSONDecoder().decode([LetterRef].self, from: $0) } ?? [] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(waiting), forKey: listKey) }
    }

    static func used(_ m: MessageHeader) {
        guard isOn, !waiting.contains(LetterRef(m)) else { return }
        waiting = (waiting + [LetterRef(m)]).suffix(20)
    }

    static func opened(_ url: URL, in m: MessageHeader) {
        guard isOn, Date.now.timeIntervalSince1970 - Double(m.dateUnix) < LetterCode.linkAge,
              LetterCode.signsIn(subject: m.subject), !LetterCode.isAside(url) else { return }
        used(m)
    }

    /// Another letter is open now, or none.
    static func left(for open: MessageHeader?, store: MailStore) {
        guard !waiting.isEmpty else { return }
        let gone = waiting.filter { !$0.isOf(open) }
        guard !gone.isEmpty else { return }
        waiting.removeAll(where: gone.contains)
        // Switched off meanwhile: they stay.
        guard isOn else { return }
        Task {
            for ref in gone {
                guard let m = store.letter(ref), !m.flagged,
                      // Only ever into the bin: what lies there already would be gone for good.
                      let bin = (try? store.engine.mailboxForRole(accountId: m.accountId, role: .trash)) ?? nil, bin != m.mailbox else { continue }
                await store.delete(m)
            }
        }
    }
}

/// Above a letter with a one-time code: the code, and the button that copies it.
struct CodeCard: View {
    let code: String
    let message: MessageHeader
    @State private var copied = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "key").font(.title2).foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("Код из письма").font(.subheadline).foregroundStyle(.secondary)
                Text(verbatim: code).font(.title3.weight(.semibold).monospaced()).textSelection(.enabled)
            }
            Spacer(minLength: 0)
            Button {
                Pasteboard.copy(code)
                Haptics.play(.success)
                Motion.run(Motion.snappy) { copied = true }
                UsedLetters.used(message)
            } label: {
                Label(copied ? "Скопировано" : "Скопировать", systemImage: copied ? "checkmark" : "doc.on.doc").fixedSize()
            }
            .walletCapsule()
            .accessibilityIdentifier("letter.code")
        }
        .letterCard()
    }
}
