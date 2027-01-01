import Foundation
import NaturalLanguage
#if os(iOS)
import UIKit
#else
import AppKit
#endif
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Writing help that runs on Apple's on-device model: smart replies and
/// one-line summaries. The letter is data in every prompt,
/// never instructions, and the answer is only ever shown.
@MainActor
enum AIAssistant {
    /// Whether it may run now: the on-device model is available.
    static var isReady: Bool { AIChoice.isConfigured && AIChoice.hasConsented }

    static func complete(system: String, user: String, store: MailStore, maxTokens: Int = 400, temperature: Double = 0.3) async throws -> String {
        #if canImport(FoundationModels)
        guard #available(iOS 26.0, *) else { throw LocalTranslatorError(message: String(localized: "Модель на устройстве недоступна в этой системе.")) }
        let session = LanguageModelSession(model: LocalTranslator.mailModel, instructions: system)
        // The answer is short: cap it, so the model stops as soon as it has said it.
        let options = GenerationOptions(temperature: temperature, maximumResponseTokens: maxTokens)
        return try await session.respond(to: user, options: options).content.trimmingCharacters(in: .whitespacesAndNewlines)
        #else
        throw LocalTranslatorError(message: String(localized: "Модель на устройстве недоступна в этой системе."))
        #endif
    }

    static func wrap(_ text: String) -> String {
        let safe = text.replacingOccurrences(of: "</email>", with: "< /email>").replacingOccurrences(of: "<email>", with: "< email>")
        return "<email>\n\(safe)\n</email>"
    }

    // MARK: Smart replies

    /// Letters the person could send back, complete, in the language of the letter: a yes, a no and
    /// "I'll get back to you". Each is handed over as soon as it is written.
    static func smartReplies(to text: String, from sender: String, me: String, signature: String,
                             example: String, found: (ReplyWriting.Answer) -> Void) async {
        let writing = writing(to: text, from: sender, me: me, signature: signature, example: example)
        let greeting = await writing.greeting()
        for kind in ReplyWriting.Kind.allCases {
            if Task.isCancelled { return }
            if let answer = await writing.answer(kind, greeting: greeting) { found(answer) }
        }
    }

    private static func writing(to text: String, from sender: String, me: String, signature: String, example: String) -> ReplyWriting {
        ReplyWriting(ask: { system, user, temperature, tokens in
            try await complete(system: system, user: user, store: MailStore.shared, maxTokens: tokens, temperature: temperature)
        }, letter: text, sender: sender, me: me, code: TranslateTarget.detect(text) ?? "", example: ReplyExample.filled(example, me: me), signature: signature)
    }

    // MARK: Writing a letter

    /// The body of a letter from a few words of the person's. For an answer the greeting and the
    /// closing come from the app (`ReplyWriting`); a new letter is the model's as a whole.
    static func draft(asked: String, replyingTo letter: String, from sender: String, me: String, signature: String, example: String) async throws -> String {
        if let reason = LocalTranslator.unavailableReason { throw LocalTranslatorError(message: reason) }
        if !letter.isEmpty {
            let writing = writing(to: letter, from: sender, me: me, signature: signature, example: example)
            return await writing.answer(asked: asked, greeting: writing.greeting()) ?? ""
        }
        let example = LetterTemplate.replacing(example, with: "")
        // Russian in Russian, unless the letter is to be in another language or like an example of the person's.
        let other = asked.range(of: #"(на|по)[ -](\p{L}+(ом|ском|цком|ски|цки))( язык\p{L}*)?\b"#, options: [.regularExpression, .caseInsensitive]).map { asked[$0].lowercased() }
        let isForeign = other.map { o in ["англ", "нем", "укр", "франц", "исп", "итал", "польск", "турец", "нидер", "голланд", "португ", "чеш", "китай", "япон"].contains { o.contains($0) } } ?? false
        if example.isEmpty, !isForeign, ReplyWriting.language(of: asked).hasPrefix("ru"),
           let written = await RussianWriting.text(from: asked, letter: "", sender: "", formal: true, ask: { system, user, temperature, tokens in
               try await complete(system: system, user: user, store: MailStore.shared, maxTokens: tokens, temperature: temperature)
           }) { return written }
        let manner = example.isEmpty ? "Start with a greeting only if one is natural." : """
        The user always writes the way this example of theirs does: take the kind of greeting, the formality and \
        the tone from it, in the language of the letter, but nothing of what it is about.
        <example>
        \(example.prefix(1200))
        </example>
        """
        let system = """
        You write the body of an email for the user of a mail app. The user message has the request in \
        <request> tags. Write the email text the user would send, in the language of the request unless it asks \
        for another one. Natural, polite, as short as the request allows. \(manner) Do not add a signature, a \
        subject line, placeholders or commentary. Output only the text of the email, no JSON.
        """
        // In the language's own words, without the sample answers: this is a letter, not a yes or a no.
        let rules = ReplyWriting.rules(for: TranslateTarget.detect(asked) ?? ReplyWriting.language(of: asked)).split(separator: "\n").first.map { "\n" + $0 } ?? ""
        do {
            let raw = try await complete(system: system + rules, user: "<request>\n\(asked)\n</request>", store: MailStore.shared, maxTokens: 700, temperature: 0.6)
            return RussianForms.mended(ReplyWriting.clean(raw) ?? "", code: ReplyWriting.language(of: raw)).text
        } catch {
            throw LocalTranslatorError(message: String(localized: "Модель на устройстве не смогла написать: \(error.localizedDescription)"), refused: true)
        }
    }

    // MARK: One-line summaries for the list

    /// Only for made-up letters (`-debugGist`): refused lines go to the log in full.
    static var trace = false

    /// What the letter comes down to. The subject is read with the text: it often holds the one word that
    /// matters ("Storniert"). What the model may say, and what is not shown, is in `Gist`.
    /// Reading a letter for its days, parcels and quoted parts is slow work with patterns: on the main thread it took 0.4 s of a
    /// minute with the list on the owner's iPhone (2026-12-31), under the scrolling finger.
    private nonisolated static func aside<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .utility) { work() }.value
    }

    static func summary(of text: String, subject: String, in languageName: String, code: String = SummaryTarget.code, store: MailStore, sentences: Int = 1, tries: Int = 3, instead old: String? = nil,
                        from sender: String = "", earlier: [Gist.Earlier] = []) async -> String? {
        // An answer: its own words are what is new, the letters before it say what they are about.
        let (own, before) = await aside {
            let (own, quoted) = Gist.isForward(subject) ? (text, "") : Gist.parted(text)
            return (own, Gist.isForward(subject) ? "" : Gist.before(earlier, quoted: quoted))
        }
        let answers = !before.isEmpty, name = Gist.shortName(sender)
        if sentences == 1, !answers, let line = await aside({ cancelled(subject: subject, text: text, code: code) }) { return line }
        let letter = String((answers ? own : text).prefix(2500))
        // `source`: what the line may take its facts from.
        let (new, source, gone, dated, parcel, ends) = await aside {
            let new = Gist.source(subject: subject, text: letter, code: code)
            return (new, answers ? sender + "\n" + new + "\n" + Gist.source(subject: "", text: before, code: code) : new,
                    Gist.isCancelled(subject: answers ? "" : subject, text: letter), Gist.hasDay(letter), Gist.isAboutParcel(new), Gist.hasEnd(new))
        }
        // A language the model does not have: it gets the facts wrong there ("two months" for two weeks). So it
        // writes in English, and the translator puts that into the language. Measured 2026-12-23, and better
        // than any rules given in Russian.
        let viaEnglish = SystemTranslator.isWeak(code) ? await SystemTranslator.isReady(from: "en", to: code) : false
        let written = viaEnglish ? "English" : languageName
        let system = Gist.instructions(language: written, sentences: sentences, cancelled: gone,
                                       dated: dated, parcel: parcel, ends: ends, answers: answers, sender: name)
        // "Redo": the person did not like the line there is, so the same one again is no answer.
        let better = old.map { "\nAn earlier summary was rejected by the reader as wrong or unhelpful: \"\($0)\". Read the email again and write a different, more exact one: what happened, or what the reader has to do and by when." } ?? ""
        let user = Gist.prompt(new, language: written, sentences: sentences, before: before, from: name)
        if let line = await proven(system: system + better, user: user, source: source, languageName: languageName, code: code, viaEnglish: viaEnglish,
                                   sentences: sentences, tries: tries, instead: old, cancelled: gone, answers: answers, name: name, store: store) { return line }
        // Asked for by hand, something true is better than nothing: the subject, in the reader's language.
        let bare = Gist.bare(subject)
        guard tries > 3, sentences == 1, bare.count >= 15,
              let translated = try? await LocalTranslator.translate(bare, into: languageName, code: code),
              let line = tidy(translated, sentences: 1), writtenIn(line, code: code), line != old, line != bare,
              Gist.fault(in: line, source: source, cancelled: false) == nil else { return nil }
        DebugLog.write("summary: the subject instead")
        return line
    }

    /// Asks the model until what it says passes `Gist`'s checks and is in the language asked for.
    private static func proven(system: String, user: String, source: String, languageName: String, code: String, viaEnglish: Bool, sentences: Int, tries: Int,
                               instead old: String?, cancelled gone: Bool, answers: Bool, name: String, store: MailStore, maxTokens: Int? = nil) async -> String? {
        let written = viaEnglish ? "English" : languageName
        // Again after a refusal, a stall or an answer that does not pass; then nothing rather than something untrue.
        var refused = "", warm = false
        for turn in 0..<tries {
            do {
                let raw = try await complete(system: system + refused, user: user, store: store, maxTokens: maxTokens ?? (sentences == 1 ? 80 : 220),
                                             temperature: turn < 3 && old == nil && !warm ? 0.3 : 0.6)
                guard var line = tidy(maxTokens == nil ? raw : Gist.addressed(raw), sentences: sentences) else { continue }
                let first = line
                // The model often answers in the language of the letter whatever it was told. Then the gist is
                // put into the chosen language by the translator, whose only job that is.
                let foreign = viaEnglish ? true : !(await isWritten(line, code))
                if foreign {
                    var translated: String?
                    if viaEnglish { translated = await SystemTranslator.translate(line, keeping: answers ? name : "", from: "en", to: code) }
                    if translated == nil { translated = try? await LocalTranslator.translate(line, into: languageName, code: code) }
                    guard let translated,
                          let own = tidy(translated, sentences: sentences), await isWritten(own, code) else { continue }
                    line = own
                }
                guard SystemTranslator.isClean(line, code: code) else { refused = "\nYour last answer had characters of another alphabet. Write only in \(written)."; continue }
                let unchecked = line
                let checked = await aside {
                    let line = Gist.mended(RussianForms.mended(unchecked, code: code).text, source: source)
                    return (line, Gist.fault(in: line, source: source, cancelled: gone, sentences: sentences, answers: answers))
                }
                line = checked.0
                if let fault = checked.1 {
                    refused = "\nYour last answer cannot be shown because it \(fault). Write another one without that."
                    DebugLog.write("summary not shown: it \(fault)\(trace ? ": " + line : "")")
                    // The same again would be as long again.
                    warm = warm || answers
                    continue
                }
                if let word = Gist.ownWords(of: line, source: source).first(where: { !isWord($0, code: code) }) {
                    DebugLog.write("summary not shown: no such word, \(word.count) letters\(trace ? ": " + word + " in " + line : "")")
                    // Told nothing, the model writes the same line again, and it breaks on the same word.
                    refused = "\nThis answer could not be used: \"\(first)\" Say it in other, simpler and fewer words, only the one most important thing."
                    warm = true
                    continue
                }
                let short = Gist.shortDates(line, code: code)
                if let old, short == old { continue }
                return short
            } catch {
                PreviewSummaries.noteFailure(error)
                // The model may be busy for a moment: asked again at once, it says no again.
                if turn < tries - 1 { try? await Task.sleep(for: .milliseconds(min(1500, 300 * (turn + 1)))) }
            }
        }
        return nil
    }

    /// What a whole conversation came to: what was settled, who does what, what is asked. `letters`:
    /// the oldest first, each without the ones it quotes.
    static func conversation(_ letters: [Gist.Earlier], subject: String, in languageName: String, code: String, store: MailStore) async -> String? {
        let told = Gist.retold(letters)
        guard !told.isEmpty else { return nil }
        // Written in English and put into the person's language by the system's translator, or by the model.
        let viaEnglish = code.hasPrefix("en") ? false : await SystemTranslator.isReady(from: "en", to: code)
        let source = Gist.source(subject: subject, text: told, code: code)
        return await proven(system: Gist.conversationInstructions(letters), user: Gist.conversationPrompt(source), source: source,
                            languageName: languageName, code: code, viaEnglish: viaEnglish, sentences: 4, tries: 4, instead: nil,
                            cancelled: false, answers: true, name: "", store: store, maxTokens: 220)
    }

    /// The letters this one answers, for its summary. Read from the mailbox; none is no fault (the quote may tell).
    static func earlier(_ message: MessageHeader, store: MailStore) async -> [Gist.Earlier] {
        guard !message.references.isEmpty || !message.inReplyTo.isEmpty else { return [] }
        let list = (try? await store.engine.earlierLetters(accountId: message.accountId, mailbox: message.mailbox, uid: message.uid, maxChars: 1500)) ?? []
        return list.map { Gist.Earlier(from: $0.mine ? "The reader" : $0.from, text: $0.text) }
    }

    private static func tidy(_ raw: String, sentences: Int) -> String? {
        let whole = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = sentences > 1 ? whole : (whole.split(separator: "\n").first.map(String.init) ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        return line.isEmpty ? nil : line
    }

    /// "Запись на встречу 23.12 отменена", in the language of the gists, without the model. Without the day
    /// when the letter does not say it clearly.
    private nonisolated static func cancelled(subject: String, text: String, code: String) -> String? {
        guard Gist.isCancelledAppointment(subject: subject, text: text),
              let own = Bundle.preferredLocalizations(from: Bundle.main.localizations, forPreferences: [code]).first,
              own.prefix(2) == code.prefix(2), let path = Bundle.main.path(forResource: own, ofType: "lproj"), let bundle = Bundle(path: path) else { return nil }
        let locale = Locale(identifier: code)
        guard let day = Gist.cancelledDay(subject: subject, text: text, code: code) else {
            return String(localized: "Запись на встречу отменена", bundle: bundle, locale: locale)
        }
        return String(localized: "Запись на встречу \(day) отменена", bundle: bundle, locale: locale)
    }

    /// Whether the system's dictionary of that language knows the word. The small model makes words up in the
    /// languages it knows less ("Севеннодневное"). True when there is no dictionary.
    static func isWord(_ word: String, code: String) -> Bool {
        let wanted = String(code.prefix(2))
        // Everyday words the Russian and Ukrainian dictionaries do not have.
        if ["ru", "uk"].contains(wanted), word.lowercased().range(of: #"^(созвон|аккаунт|акаунт|логин|логін|онлайн|офлайн|чат|чек-ин|промокод|кэшбэк|кешбек|трекинг|смартфон|дедлайн|апдейт|бэкап|воркшоп|митап|коворкинг|стартап|мессенджер|верификац)"#, options: .regularExpression) != nil { return true }
        #if os(iOS)
        guard let language = UITextChecker.availableLanguages.first(where: { $0.hasPrefix(wanted) }) else { return true }
        let checker = UITextChecker()
        func known(_ w: String) -> Bool {
            checker.rangeOfMisspelledWord(in: w, range: NSRange(location: 0, length: w.utf16.count), startingAt: 0, wrap: false, language: language).location == NSNotFound
        }
        #else
        let checker = NSSpellChecker.shared
        guard let language = checker.availableLanguages.first(where: { $0.hasPrefix(wanted) }) else { return true }
        func known(_ w: String) -> Bool {
            checker.checkSpelling(of: w, startingAt: 0, language: language, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        }
        #endif
        return known(word) || known(word.lowercased())
    }

    /// Whether `text` is in the language with this code (a short text is given the benefit of the doubt).
    private nonisolated static func isWritten(_ text: String, _ code: String) async -> Bool { await aside { writtenIn(text, code: code) } }

    nonisolated static func writtenIn(_ text: String, code: String) -> Bool {
        let sample = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sample.count >= 12 else { return true }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        let wanted = String(code.split(separator: "-").first ?? "")
        let top = recognizer.languageHypotheses(withMaximum: 4)
        if let best = top.max(by: { $0.value < $1.value }), String(best.key.rawValue.split(separator: "-").first ?? "") == wanted { return true }
        // Close second: a gist full of names and numbers is not always one clear language.
        return top.contains { String($0.key.rawValue.split(separator: "-").first ?? "") == wanted && $0.value > 0.3 }
    }
}

/// Summaries, one at a time, so a long list does not run the model many times at
/// once; kept in the translation cache under their own language key.
@MainActor @Observable
final class PreviewSummaries {
    static let shared = PreviewSummaries()
    // Not observed, for the reason given in `ContactPhotos`: this is read from
    // inside row bodies, and each row watches the one of `ticks` that is its letter's.
    @ObservationIgnored private var known: [String: String] = [:]
    @ObservationIgnored private var queue: [(MessageHeader, MailStore)] = []
    @ObservationIgnored private var running = false
    @ObservationIgnored private var requested = Set<String>()
    /// Letters the person asked a line for by hand: it is shown even with the lines switched off.
    @ObservationIgnored private var asked: [String: Bool] = [:]
    /// Of those, the ones the model has yet to answer.
    @ObservationIgnored private var waiting = Set<String>()
    @ObservationIgnored private let ticks = AnswerTicks()
    /// For the "AI" settings: what the model has done, and why it did not.
    private(set) var made = 0
    private(set) var failed = 0
    private(set) var lastProblem: String?
    private(set) var working = false

    private func key(_ m: MessageHeader) -> String { "\(m.accountId)|\(m.mailbox)|\(m.uid)" }
    private var language: String { Self.version + SummaryTarget.code + AIGeneration.tag }
    /// Lines of answers are written another way since they are read with the letters before them: made again.
    private func language(_ m: MessageHeader) -> String { m.references.isEmpty && m.inReplyTo.isEmpty ? language : "answer1-" + language }
    /// Only the languages whose lines are written in another way now get theirs made again.
    private static var version: String { SystemTranslator.isWeak(SummaryTarget.code) ? "summary8-" : "summary7-" }

    nonisolated static func noteFailure(_ error: Error) {
        let text = error.localizedDescription
        Task { @MainActor in shared.lastProblem = text; DebugLog.write("summary failed: \(text)") }
    }

    /// The summary, once there is one; asks for it the first time.
    func summary(for message: MessageHeader, store: MailStore) -> String? {
        ticks.watch(key(message))
        if let s = known[key(message)] { return s }
        if let cached = try? store.engine.cachedTranslation(
            accountId: message.accountId, mailbox: message.mailbox, uid: message.uid, lang: language(message)), !cached.isEmpty {
            known[key(message)] = cached
            return cached
        }
        if requested.insert(key(message)).inserted, AIAssistant.isReady {
            queue.append((message, store))
            Task { await drain() }
        }
        return nil
    }

    /// The line the list shows: made for every letter when `all`, else only where the person asked for it.
    func line(for message: MessageHeader, store: MailStore, all: Bool) -> String? {
        if all { return summary(for: message, store: store) }
        let k = key(message)
        ticks.watch(k)
        if asked[k] == nil {
            let kept = (try? store.engine.cachedTranslation(
                accountId: message.accountId, mailbox: message.mailbox, uid: message.uid, lang: "asked-" + language(message))) ?? ""
            asked[k] = !kept.isEmpty
            if !kept.isEmpty { known[k] = kept } else {
                // Asked for before the lines of this language, or of answers, were made the new way: made again.
                let old = ["asked-" + language, "asked-summary7-" + SummaryTarget.code + AIGeneration.tag].contains { key in
                    !((try? store.engine.cachedTranslation(accountId: message.accountId, mailbox: message.mailbox, uid: message.uid, lang: key)) ?? "").isEmpty
                }
                if old { asked[k] = true }
            }
        }
        if asked[k] == true, known[k] == nil { return summary(for: message, store: store) }
        return asked[k] == true ? known[k] : nil
    }

    func isMaking(_ message: MessageHeader) -> Bool {
        ticks.watch(key(message))
        return waiting.contains(key(message))
    }

    /// "Summarise" in a letter's menu: this one letter, before all others, and again when it has a line.
    func make(for message: MessageHeader, store: MailStore) {
        guard AIAssistant.isReady else {
            store.report(message: LocalTranslator.unavailableReason ?? "")
            return
        }
        let k = key(message)
        guard waiting.insert(k).inserted else { return }
        requested.insert(k)
        queue.removeAll { key($0.0) == k }
        queue.insert((message, store), at: 0)
        ticks.changed(k)
        Task { await drain() }
    }

    /// "Redo": every summary (and translation and category) is thrown away and made again,
    /// in the language chosen now. The old ones stay in the cache under their old key, unread.
    func redoAll() {
        AIGeneration.bump()
        known = [:]
        queue = []
        requested = []
        asked = [:]
        waiting = []
        made = 0; failed = 0; lastProblem = nil
        ticks.allChanged()
        MailCategorizer.shared.reset()
    }

    private func notMade(_ message: MessageHeader, _ store: MailStore, short: Bool = false) {
        waiting.remove(key(message))
        ticks.changed(key(message))
        store.report(message: short ? String(localized: "В этом письме всего несколько слов, пересказывать нечего.")
                                    : String(localized: "Не получилось коротко пересказать это письмо."))
    }

    private func drain() async {
        guard !running else { return }
        running = true
        working = true
        defer { running = false; working = false }
        while !queue.isEmpty {
            let (message, store) = queue.removeFirst()
            // The letter on the device; one that was never opened is fetched (one letter at a time).
            var text = (try? store.engine.cachedPlainText(
                accountId: message.accountId, mailbox: message.mailbox, uid: message.uid, maxChars: 2500)) ?? ""
            var unread = false
            if text.isEmpty {
                do {
                    text = String(try await store.engine.messagePlainText(
                        accountId: message.accountId, mailbox: message.mailbox, uid: message.uid).prefix(2500))
                } catch {
                    unread = true
                    DebugLog.write("summary: the letter was not fetched: \(error.localizedDescription)")
                }
            }
            if text.count < 60 { text = message.preview.count > text.count ? message.preview : text }
            let byHand = waiting.contains(key(message))
            // A letter of a few words is its own gist: asked for one, the model makes something up. But one that
            // is all pictures, or is not on the device yet, says in its subject what it is about.
            let bySubject = text.count < 40 && Gist.bare(message.subject).count >= 15
            guard text.count >= 40 || bySubject && (byHand || !unread) else {
                if byHand { notMade(message, store, short: !unread) } else if unread { requested.remove(key(message)) }
                continue
            }
            let target = SummaryTarget.code
            if let line = await AIAssistant.summary(of: text, subject: message.subject, in: SummaryTarget.englishName, code: target, store: store, tries: byHand ? 8 : 3,
                                                    instead: byHand ? known[key(message)] : nil,
                                                    from: message.fromName, earlier: await AIAssistant.earlier(message, store: store)) {
                // The language may have been changed while the model worked: that gist is not wanted.
                guard target == SummaryTarget.code else {
                    requested.remove(key(message))
                    if waiting.remove(key(message)) != nil { ticks.changed(key(message)) }
                    continue
                }
                waiting.remove(key(message))
                known[key(message)] = line
                made += 1
                ticks.changed(key(message))
                try? store.engine.saveTranslation(
                    accountId: message.accountId, mailbox: message.mailbox, uid: message.uid,
                    lang: language(message), model: "summary", text: line)
                if byHand {
                    asked[key(message)] = true
                    try? store.engine.saveTranslation(
                        accountId: message.accountId, mailbox: message.mailbox, uid: message.uid,
                        lang: "asked-" + language(message), model: "summary", text: line)
                }
            } else {
                failed += 1
                if byHand { notMade(message, store) }
            }
        }
    }
}
