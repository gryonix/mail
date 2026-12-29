import Foundation

/// The person's own dictionary for translation: a surname, a company, a product,
/// a place — written once in the language it was entered in, and as it should
/// be written in each other language. Translation then uses those forms
/// instead of guessing (a model turns "Скаймер" into whatever it likes).
struct GlossaryEntry: Codable, Identifiable, Hashable {
    var id = UUID()
    /// The word as the person typed it.
    var term = ""
    /// The language code the term was typed in; empty when not said.
    var language = ""
    /// Language code → how the term is written there.
    var forms: [String: String] = [:]
}

enum Glossary {
    static let key = "translationGlossary"

    /// The languages the app has texts for: what the dictionary can hold forms for.
    static let languages = [
        "bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "ga", "hr", "hu", "it", "ja", "lt", "lv", "mt",
        "nl", "pl", "pt-PT", "ro", "ru", "sk", "sl", "sv", "uk", "zh-Hans",
    ]

    static var entries: [GlossaryEntry] {
        get {
            UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([GlossaryEntry].self, from: $0) } ?? []
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key)
        }
    }

    private static func name(_ code: String) -> String {
        Locale(identifier: "en").localizedString(forIdentifier: code) ?? code
    }

    /// The entries that say how to write something in `code`: every other form
    /// of the term and the form wanted.
    private static func rules(for code: String) -> [(others: [String], wanted: String)] {
        entries.compactMap { entry in
            guard let wanted = entry.forms[code]?.trimmingCharacters(in: .whitespacesAndNewlines), !wanted.isEmpty else { return nil }
            let others = Set(entry.forms.filter { $0.key != code }.map(\.value) + [entry.term])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.count >= 2 && $0 != wanted }
            return others.isEmpty ? nil : (others.sorted(), wanted)
        }
    }

    /// A paragraph for a model's instructions; empty when there is nothing to say.
    static func hint(for code: String) -> String {
        let rules = rules(for: code).prefix(60)
        guard !rules.isEmpty else { return "" }
        let lines = rules.map { "- " + $0.others.map { "“\($0)”" }.joined(separator: " / ") + " → “\($0.wanted)”" }
        return """

        The reader keeps a glossary of their own names and terms. Whenever the left-hand form appears in the \
        email, in any case or spelling, write exactly the right-hand form in the \(name(code)) translation \
        (inflect it naturally if the language requires; never translate or alter its letters otherwise):
        \(lines.joined(separator: "\n"))
        """
    }

    /// The same, applied to a finished translation: a form of the term that is
    /// still there as it was (a model that ignored the glossary, or one that
    /// cannot be told it) becomes the wanted one.
    static func apply(to text: String, code: String) -> String {
        var out = text
        for rule in rules(for: code) {
            for other in rule.others {
                let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: other) + "(?![\\p{L}\\p{N}])"
                guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
                out = regex.stringByReplacingMatches(
                    in: out, range: NSRange(out.startIndex..., in: out),
                    withTemplate: NSRegularExpression.escapedTemplate(for: rule.wanted))
            }
        }
        // And the words the person put right before.
        return TranslationMemory.apply(to: out, code: code)
    }

    // MARK: Asking the model

    /// How `term` is written in every language: one short answer from the model
    /// the person chose for translation.
    @MainActor
    static func suggest(term: String, language: String, store: MailStore) async throws -> [String: String] {
        let system = """
        You help a person keep their own names and terms consistent when emails are translated. The user message \
        gives one name or term (a surname, a given name, a company, a product, a place) and, when known, the \
        language it is written in. For each language code below, write how that term is correctly written in that \
        language: for a person's name use the standard transliteration or official spelling of that language and \
        script (Cyrillic, Latin, Greek, Japanese katakana, Chinese characters as usually transliterated); for a \
        brand or a term that stays the same everywhere keep it unchanged. Output only one JSON object mapping each \
        code to a string, with no commentary. Codes: \(languages.joined(separator: ", ")).
        """
        let said = language.isEmpty ? "" : "\nWritten in: \(name(language))"
        let raw = try await AIAssistant.complete(system: system, user: "Term: “\(term)”\(said)", store: store, maxTokens: 1400)
        guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start < end,
              let data = String(raw[start...end]).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GlossaryError()
        }
        var forms: [String: String] = [:]
        for (code, value) in object {
            guard languages.contains(code), let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { continue }
            forms[code] = text
        }
        guard !forms.isEmpty else { throw GlossaryError() }
        return forms
    }
}

struct GlossaryError: LocalizedError {
    var errorDescription: String? { String(localized: "Модель ответила не так, как нужно. Попробуйте ещё раз или впишите формы сами.") }
}
