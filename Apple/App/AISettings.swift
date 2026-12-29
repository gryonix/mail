import Foundation
import NaturalLanguage

/// The only language model the app uses: Apple's, on the device itself (part of
/// Apple Intelligence). Nothing leaves the phone, so there is no provider, no key
/// and nothing to agree to.
enum AIChoice {
    /// The letter always stays on the phone.
    static var isLocal: Bool { true }

    /// Whether the model can be used right now (a device with Apple Intelligence on).
    static var isConfigured: Bool { LocalTranslator.isAvailable }

    /// Who writes the translation: shown in the translation's footer.
    static var providerName: String { String(localized: "на устройстве") }

    /// Nothing is sent anywhere, so there is nothing to agree to.
    static var hasConsented: Bool { true }
}

/// Which language a translation is into, and which one a letter seems to be in.
enum TranslateTarget {
    static let key = "translateTo"
    static let autoKey = "translateAuto"
    /// The languages that stand first in the menu beside "Translate": codes, comma by comma.
    static let favouritesKey = "translateFavourites"

    static func favourites(_ stored: String) -> [String] { stored.split(separator: ",").map(String.init) }

    /// The language's own name, as on a button; the system's name for one that is not offered.
    static func ownName(of code: String) -> String {
        AISettingsView.languages.first { $0.code == code }?.name ?? name(of: code)
    }

    static func englishName(of code: String) -> String {
        Locale(identifier: "en").localizedString(forIdentifier: code) ?? code
    }

    static func same(_ a: String, _ b: String) -> Bool { base(a) == base(b) }

    /// "system" or a language code from Settings.
    static var code: String {
        let stored = UserDefaults.standard.string(forKey: key) ?? "system"
        if stored != "system" { return stored }
        let lang = Locale.current.language
        if lang.languageCode?.identifier == "zh" { return "zh-Hans" }
        if lang.languageCode?.identifier == "pt" { return "pt-PT" }
        return lang.languageCode?.identifier ?? "en"
    }

    /// What the model is told: an English name it cannot misread.
    static var englishName: String {
        Locale(identifier: "en").localizedString(forIdentifier: code) ?? code
    }

    static var auto: Bool { UserDefaults.standard.bool(forKey: autoKey) }

    private static func base(_ code: String) -> String { String(code.split(separator: "-").first ?? "") }

    /// The languages a letter is likely to be in. Judging among these only keeps rare
    /// look-alikes (Polish for a German letter full of names, Latin, Scots) from winning.
    private static let candidates: [NLLanguage] = [
        .english, .german, .french, .spanish, .italian, .portuguese, .dutch, .swedish, .danish, .norwegian, .finnish,
        .polish, .czech, .slovak, NLLanguage(rawValue: "sl"), .croatian, .hungarian, .romanian, .bulgarian, .greek, .turkish,
        .russian, .ukrainian, .japanese, .simplifiedChinese, .traditionalChinese, .korean, .arabic, .hebrew,
        NLLanguage(rawValue: "lt"), NLLanguage(rawValue: "lv"), NLLanguage(rawValue: "et"), NLLanguage(rawValue: "ga"), NLLanguage(rawValue: "mt"), NLLanguage(rawValue: "sr"), .catalan,
    ]

    /// What carries the language in a letter: the words. Addresses, links, numbers, quoted
    /// lines and signatures' line noise are taken out first.
    static func words(of text: String) -> String {
        var lines: [Substring] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix(">") || t.hasPrefix("--") { continue }
            lines.append(Substring(t))
        }
        var out = lines.joined(separator: "\n")
        for pattern in ["https?://\\S+", "www\\.\\S+", "\\S+@\\S+", "[0-9][0-9.,:/\\-]*", "[\\p{P}\\p{S}]{3,}"] {
            out = out.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return out.replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .regularExpression)
    }

    /// The language of `text` when the guess is a confident one. The letter is judged in several
    /// stretches and the verdicts are added up, so one foreign name, a quoted line or a line of
    /// small print does not decide it.
    static func detect(_ text: String) -> String? {
        let clean = words(of: text)
        guard clean.trimmingCharacters(in: .whitespacesAndNewlines).count >= 20 else { return nil }
        let body = Array(clean.prefix(4000))
        let size = 400
        var score: [NLLanguage: Double] = [:]
        var stretches = 0
        var start = 0
        while start < body.count, stretches < 8 {
            let piece = String(body[start..<min(start + size, body.count)])
            start += size
            guard piece.trimmingCharacters(in: .whitespacesAndNewlines).count >= 20 else { continue }
            let recognizer = NLLanguageRecognizer()
            recognizer.languageConstraints = candidates
            recognizer.processString(piece)
            stretches += 1
            for (lang, p) in recognizer.languageHypotheses(withMaximum: 3) { score[lang, default: 0] += p }
        }
        guard stretches > 0, let best = score.max(by: { $0.value < $1.value }) else { return nil }
        // At least half of what was heard, and clearly ahead of the runner-up.
        let share = best.value / Double(stretches)
        let second = score.filter { $0.key != best.key }.values.max() ?? 0
        guard share > 0.5, best.value - second > 0.15 * Double(stretches) else { return nil }
        return best.key.rawValue
    }

    static func differs(_ detected: String) -> Bool { base(detected) != base(code) }

    static func name(of code: String) -> String {
        Locale.current.localizedString(forIdentifier: code) ?? code
    }
}

/// The language of the one-line summaries under a letter in the list (and of Siri's
/// summaries). Its own choice, "same as translation" until the person picks one, so a
/// letter in English still gets a Russian summary if that is what they read.
enum SummaryTarget {
    static let key = "summaryLanguage"

    /// "same" (the translation language) or a language code.
    static var code: String {
        let stored = UserDefaults.standard.string(forKey: key) ?? "same"
        return stored == "same" ? TranslateTarget.code : stored
    }

    /// What the model is told: an English name it cannot misread.
    static var englishName: String {
        Locale(identifier: "en").localizedString(forIdentifier: code) ?? code
    }
}

/// "Redo with Apple Intelligence": a number that is part of every cache key of the model's
/// work (gists, translations, categories). Bumping it makes all of it be made again, in the
/// language and the way chosen now, without touching what was kept before.
enum AIGeneration {
    static let key = "aiGeneration"
    static var n: Int { UserDefaults.standard.integer(forKey: key) }
    /// Appended to a cache key; nothing for the first generation, so what was kept stays valid.
    static var tag: String { n == 0 ? "" : "~\(n)" }
    static func bump() { UserDefaults.standard.set(n + 1, forKey: key) }
}
