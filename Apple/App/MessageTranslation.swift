import SwiftUI

/// The translation of one open letter: whether it seems to need one, asking the
/// model, and what to show. The model's answer is only ever displayed — nothing
/// in it is acted on.
@MainActor @Observable
final class MessageTranslation {
    enum Phase: Equatable {
        case idle
        case loading
        case done
        case failed(String)
    }

    private(set) var phase = Phase.idle
    /// While an open model is being downloaded for the first time: 0…1.
    /// While translating: how much of the letter is done, 0…1.
    private(set) var progress: Double = 0
    /// The translation is on screen rather than the original.
    var showing = false
    /// The letter's language, when it is confidently another one than the target.
    private(set) var foreignLanguage: String?
    /// There is something to translate: the button is there on every letter, whatever its language seems to be.
    private(set) var hasWords = false
    /// The language this letter is put into: the one from the settings, until another is picked for it.
    private(set) var language = TranslateTarget.code

    /// A page letter: each piece of its text, as `HTMLText.split` gives it, and
    /// that piece in the other language. The page on screen swaps its words
    /// for these where it stands (`HTMLBodyView`), without loading again, so
    /// the translation grows on the page batch by batch, top first, while the
    /// rest is still being done.
    private(set) var pairs: [String: String] = [:]
    /// A text letter in the other language (part of it while translating).
    private(set) var text: String?
    /// A text letter cut into paragraphs, and each paragraph's translation as it
    /// comes in: the letter is drawn paragraph by paragraph, so only the one
    /// that changes changes on screen.
    private(set) var blocks: [LetterTextBlocks.Block] = []
    private(set) var textPairs: [String: String] = [:]
    /// The text letter is drawn in paragraphs (it is in another language, or has a translation).
    var showsBlocks: Bool { !isPage && !blocks.isEmpty && (foreignLanguage != nil || !textPairs.isEmpty) }

    /// The letter's own HTML, when it has one: it is the page that gets translated.
    private var bodyHTML: String?
    /// The letter's text, for a letter without a page.
    private var bodyText = ""
    /// Which letter the state belongs to: a translation still running for the
    /// letter before does not write into this one.
    private var generation = 0
    /// The translation that is running, so that "Stop" can end it.
    private var job: Task<Void, Never>?


    /// One sentence of the letter and its translation, as the page to correct it shows them.
    struct Piece: Identifiable { let key: String, source: String, now: String; var id: String { key } }

    var pieces: [Piece] {
        func piece(_ key: String, _ source: String, _ map: [String: String]) -> Piece? {
            guard let now = map[key], HTMLText.hasWords(source), !now.allSatisfy(\.isWhitespace) else { return nil }
            return Piece(key: key, source: source.trimmingCharacters(in: .whitespacesAndNewlines), now: now)
        }
        guard let html = bodyHTML else {
            var seen = Set<String>()
            return blocks.compactMap(\.text).filter { seen.insert($0).inserted }.compactMap { piece($0, $0, textPairs) }
        }
        let (texts, phrases) = Self.pieces(of: html)
        var seen = Set<String>()
        return texts.flatMap { t in phrases[t].map { p in zip(p.keys, p.nodes).map { ($0, $1.text) } } ?? [(t, t)] }
            .filter { seen.insert($0.0).inserted }.compactMap { piece($0.0, $0.1, pairs) }
    }

    /// The person's own words, on the page and in what is kept.
    func put(right: [String: String], store: MailStore, message: MessageHeader) {
        if isPage { pairs.merge(right) { $1 } } else {
            textPairs.merge(right) { $1 }
            text = LetterTextBlocks.join(blocks, texts: blocks.compactMap(\.text).map { textPairs[$0] ?? $0 })
        }
        keep(store: store, message: message)
    }

    private func keep(store: MailStore, message: MessageHeader) {
        let what = isPage ? (try? JSONEncoder().encode(pairs)).flatMap { String(data: $0, encoding: .utf8) } : text
        guard let what else { return }
        try? store.engine.saveTranslation(accountId: message.accountId, mailbox: message.mailbox, uid: message.uid,
                                          lang: language + AIGeneration.tag + LetterTranslator.tag + (isPage ? Self.pairsSuffix : Self.textSuffix), model: LetterTranslator.first.rawValue, text: what)
    }

    /// What the person has put right before and stands here again: not translated anew.
    private func remembered(_ texts: [String], _ phrases: [String: HTMLText.Phrase] = [:]) -> [String: String] {
        let fixes = TranslationMemory.all
        guard !fixes.isEmpty else { return [:] }
        var out: [String: String] = [:]
        for t in texts {
            if let p = phrases[t] {
                let all = p.nodes.map { TranslationMemory.known($0.text, code: language, in: fixes) }
                if all.allSatisfy({ $0 != nil }) { for (k, w) in zip(p.keys, all) { out[k] = w } }
            } else if let w = TranslationMemory.known(t, code: language, in: fixes) { out[t] = w }
        }
        return out
    }

    var isPage: Bool { bodyHTML != nil }
    /// Something translated is there to show (all of it, or the part done so far).
    var hasTranslation: Bool { !pairs.isEmpty || text != nil }

    /// Look at the letter (on this device only) and, if the person has turned on
    /// automatic translation, translate it.
    ///
    /// A translation always looks like the letter it is of: a page is the same
    /// page with its words in the other language, a text letter keeps its
    /// paragraphs, blank lines and `>` quotes. A plain-text rendering of a page
    /// is never shown in its place — which is why the whole-text translations
    /// kept from before (under the bare language code) are no longer read.
    func prepare(store: MailStore, message: MessageHeader, body: MessageBody?, text plain: String? = nil) async {
        generation += 1
        phase = .idle
        progress = 0
        showing = false
        foreignLanguage = nil
        hasWords = false
        language = TranslateTarget.code
        pairs = [:]
        text = nil
        blocks = []
        textPairs = [:]
        bodyHTML = body?.html.flatMap { $0.isEmpty ? nil : $0 }
        bodyText = plain ?? body?.text ?? ""
        if bodyHTML == nil { blocks = LetterTextBlocks.split(bodyText) }
        // A page's words, not its markup; a letter with no text part has no other words to judge by.
        var sample = bodyText
        if sample.trimmingCharacters(in: .whitespacesAndNewlines).count < 20, let html = bodyHTML {
            sample = HTMLText.split(html).texts.joined(separator: " ")
        }
        if sample.trimmingCharacters(in: .whitespacesAndNewlines).count < 20 { sample = message.preview }
        // Up to eight stretches are judged: not in the moment the letter slides in.
        let opened = generation, said = sample
        let heard = await Task.detached(priority: .userInitiated) { TranslateTarget.detect(said) }.value
        guard generation == opened, !Task.isCancelled else { return }
        let whole = heard.flatMap { TranslateTarget.differs($0) ? $0 : nil }
        // A forwarded letter: a few words of one's own, and below them the letter in another language.
        foreignLanguage = whole
        hasWords = HTMLText.hasWords(sample)
        if whole == nil, hasWords {
            let run = generation, page = bodyHTML, words = blocks.compactMap(\.text)
            // Beside the letter, not before it: a long one takes a moment.
            Task {
                let part = await Task.detached(priority: .utility) { Self.foreignPart(of: page.map { HTMLText.split($0).texts } ?? words) }.value
                if generation == run, foreignLanguage == nil { foreignLanguage = part }
            }
        }

        takeKept(store: store, message: message)
        if hasTranslation {
            phase = .done
            showing = whole != nil && TranslateTarget.auto
            return
        }
        // The model is made ready while the letter is being read, so a tap on
        // "Translate" does not wait for it to load first.
        if foreignLanguage != nil {
            LocalTranslator.prewarm(into: TranslateTarget.englishName(of: language), code: language)
        }
        if TranslateTarget.auto, whole != nil, LocalTranslator.canTranslate {
            await start(store: store, message: message)
        }
    }

    /// The other language most of a letter's foreign pieces are in, when there is more of it than a line.
    nonisolated static func foreignPart(of texts: [String]) -> String? {
        var size: [String: Int] = [:]
        for t in texts.lazy.filter({ $0.count >= 30 }).prefix(150) {
            if let code = TranslateTarget.detect(t), TranslateTarget.differs(code) { size[code, default: 0] += t.count }
        }
        return size.max { $0.value < $1.value }.flatMap { $0.value >= 60 ? $0.key : nil }
    }

    /// A translation into `language` made before: there at once, without asking the model.
    private func takeKept(store: MailStore, message: MessageHeader) {
        func kept(_ suffix: String) -> String? {
            (try? store.engine.cachedTranslation(
                accountId: message.accountId, mailbox: message.mailbox, uid: message.uid,
                lang: language + AIGeneration.tag + LetterTranslator.tag + suffix)).flatMap { $0.isEmpty ? nil : $0 }
        }
        if isPage {
            if let json = kept(Self.pairsSuffix), let data = json.data(using: .utf8),
               let found = try? JSONDecoder().decode([String: String].self, from: data), !found.isEmpty {
                pairs = found
            }
        } else if let done = kept(Self.textSuffix) {
            text = done
            // The paragraphs of the kept translation, when they line up with the letter's.
            let words = blocks.compactMap(\.text)
            let translated = LetterTextBlocks.split(done).compactMap(\.text)
            if words.count == translated.count { textPairs = Dictionary(zip(words, translated)) { a, _ in a } }
        }
    }

    /// Translate in a task of its own, so that `stop()` can end it; returns when it is over.
    /// Another language than the one before starts from the original.
    func start(store: MailStore, message: MessageHeader, into wanted: String? = nil) async {
        if let wanted, wanted != language {
            stop()
            language = wanted
        }
        if !hasTranslation {
            takeKept(store: store, message: message)
            if hasTranslation { phase = .done }
        }
        let people = [message.fromName, message.toAddrs, message.ccAddrs, store.composingAccount?.displayName ?? ""]
        let task = Task { @MainActor in await Personal.$people.withValue(people) { await self.translate(store: store, message: message) } }
        job = task
        await task.value
    }

    /// "Stop translation": the work ends, what was translated so far is thrown away
    /// and the original is on screen again, with "Translate" offered as before.
    func stop() {
        generation += 1
        job?.cancel()
        job = nil
        phase = .idle
        progress = 0
        showing = false
        pairs = [:]
        text = nil
        textPairs = [:]
        language = TranslateTarget.code
    }

    fileprivate static let pairsSuffix = "-pairs2"
    fileprivate static let textSuffix = "-text2"

    func translate(store: MailStore, message: MessageHeader) async {
        switch phase {
        case .done, .loading:
            showing = true
            return
        default: break
        }
        let run = generation
        phase = .loading
        progress = 0
        // A page shows the line at its top at once, and it floats down from there.
        if isPage { showing = true }
        do {
            if let html = bodyHTML {
                let (texts, phrases) = Self.pieces(of: html)
                let result = try await translatePieces(texts, phrases: phrases, known: pairs.merging(remembered(texts, phrases)) { $1 }, store: store) { [weak self] partial, fraction in
                    guard let self, self.generation == run else { return }
                    self.pairs = partial
                    self.progress = fraction
                    self.showing = true
                }
                guard generation == run else { return }
                guard !result.isEmpty else { throw Empty() }
                pairs = result
                if let data = try? JSONEncoder().encode(result), let json = String(data: data, encoding: .utf8) {
                    try? store.engine.saveTranslation(
                        accountId: message.accountId, mailbox: message.mailbox, uid: message.uid,
                        lang: language + AIGeneration.tag + LetterTranslator.tag + Self.pairsSuffix, model: LetterTranslator.first.rawValue, text: json)
                }
            } else {
                let blocks = LetterTextBlocks.split(bodyText)
                let words = blocks.compactMap(\.text)
                func letter(_ map: [String: String]) -> String {
                    LetterTextBlocks.join(blocks, texts: words.map { map[$0] ?? $0 })
                }
                let result = try await translatePieces(words, known: remembered(words), store: store) { [weak self] partial, fraction in
                    guard let self, self.generation == run else { return }
                    self.text = letter(partial)
                    self.textPairs = partial
                    self.progress = fraction
                    self.showing = true
                }
                guard generation == run else { return }
                guard !result.isEmpty else { throw Empty() }
                let done = letter(result)
                textPairs = result
                text = done
                try? store.engine.saveTranslation(
                    accountId: message.accountId, mailbox: message.mailbox, uid: message.uid,
                    lang: language + AIGeneration.tag + LetterTranslator.tag + Self.textSuffix, model: LetterTranslator.first.rawValue, text: done)
            }
            phase = .done
            showing = true
        } catch is Empty {
            guard generation == run else { return }
            phase = .failed(String(localized: "В письме нет текста для перевода."))
        } catch {
            guard generation == run else { return }
            // What was done stays on the page; "Retry" goes on from there.
            phase = .failed(store.message(for: error))
        }
    }

    private struct Empty: Error {}
}

extension MessageTranslation {
    #if DEBUG
    /// Developer check of the text letter (GM_TEXT_TEST): a pretend translation
    /// (capitals) coming in paragraph by paragraph, the way the real one does.
    func simulateText(_ letter: String) async {
        blocks = LetterTextBlocks.split(letter)
        foreignLanguage = "de"
        showing = false
        try? await Task.sleep(for: .seconds(2))
        phase = .loading
        showing = true
        let words = blocks.compactMap(\.text)
        var done: [String: String] = [:]
        for (k, w) in words.enumerated() {
            try? await Task.sleep(for: .seconds(0.9))
            done[w] = w.uppercased()
            textPairs = done
            text = LetterTextBlocks.join(blocks, texts: words.map { done[$0] ?? $0 })
            progress = Double(k + 1) / Double(words.count)
        }
        try? await Task.sleep(for: .seconds(0.4))
        phase = .done
    }

    /// Developer check of the page translation (GM_PAGE_TEST in the Mac app).
    /// The page, and when each batch of it came back (seconds from the start).
    func translatePageForTest(_ html: String, store: MailStore) async throws -> String {
        let started = Date()
        var log: [String] = []
        let split = HTMLText.split(html)
        let (texts, phrases) = Self.pieces(of: html)
        let map = try await translatePieces(texts, phrases: phrases, known: [:], store: store) { done, fraction in
            log.append(String(format: "%.1f s: %d%% (%d pieces)", Date().timeIntervalSince(started), Int(fraction * 100), done.count))
        }
        let page = HTMLText.join(split.parts, texts: split.texts.map { map[$0] ?? $0 })
        return page + "\n<!-- batches:\n" + log.joined(separator: "\n") + "\n-->"
    }
    #endif

    /// One piece of text through whichever model is chosen. `stream` gets the
    /// answer so far while it is written (the models on this device write it
    /// token by token; a hosted one answers whole).
    fileprivate func translateText(_ text: String, store: MailStore,
                                   stream: (@Sendable (String) -> Void)? = nil) async throws -> String {
        let code = language
        // Every model's answer goes through the person's glossary once more.
        func glossed(_ answer: String) -> String { Glossary.apply(to: answer, code: code) }
        return glossed(try await LocalTranslator.translate(text, into: TranslateTarget.englishName(of: code), code: code, stream: stream))
    }

    /// Each distinct piece and its translation; `known` ones are not asked
    /// again. Pieces go in batches, each line numbered so the answer can be put
    /// back where it came from; a batch whose answer does not come back whole
    /// is redone piece by piece. `update` gets everything done so far, and the
    /// piece being written right now as far as it has got, so the letter
    /// shows the translation flowing down the page line by line.
    ///
    /// Batches are small and of one size all the way (the first a little
    /// smaller): a long one is minutes of silence and then a jump, a short
    /// one is a steady trickle, and a refusal costs one short batch to redo. A
    /// model on this device does one batch at a time — asking it for several
    /// at once was measured and is no faster — but a hosted one is asked for
    /// several at once.
    fileprivate func translatePieces(
        _ pieces: [String], phrases: [String: HTMLText.Phrase] = [:], known: [String: String], store: MailStore,
        update: @escaping ([String: String], Double) -> Void
    ) async throws -> [String: String] {
        var unique: [String] = []
        var seen = Set<String>()
        for t in pieces where known[phrases[t]?.keys.first ?? t] == nil && seen.insert(t).inserted { unique.append(t) }
        var done = known
        var live: [String: String] = [:]

        var batches: [[String]] = []
        var current: [String] = []
        var size = 0
        var budget = 24_000     // a newsletter's footer is not worth minutes of a phone's time
        let steady = 520
        for t in unique {
            if budget <= 0 { break }
            let count = phrases[t]?.count ?? t.count
            budget -= count
            let limit = batches.isEmpty ? 240 : steady
            if size + count > limit, !current.isEmpty { batches.append(current); current = []; size = 0 }
            current.append(t)
            size += count + 8
        }
        if !current.isEmpty { batches.append(current) }
        guard !batches.isEmpty else { return done }

        var firstError: Error?
        var lastPush = Date.distantPast
        // Progress counts pieces, not batches, so the bar moves with every line
        // that arrives; the line being written counts as half.
        let planned = max(batches.joined().reduce(0) { $0 + (phrases[$1]?.nodes.count ?? 1) }, 1)
        func fraction() -> Double {
            min((Double(done.count - known.count) + 0.5 * Double(live.count)) / Double(planned), 1)
        }
        func push(force: Bool) {
            // The line being written changes with every word; the page is told
            // a few times a second, not a few dozen.
            guard force || Date().timeIntervalSince(lastPush) > 0.12 else { return }
            lastPush = Date()
            update(done.merging(live) { a, _ in a }, fraction())
        }
        func take(_ result: (map: [String: String], error: Error?)) {
            done.merge(result.map) { _, new in new }
            for k in result.map.keys { live[k] = nil }
            if let error = result.error { firstError = firstError ?? error }
            push(force: true)
        }
        let live1: (String, String) -> Void = { key, value in
            // A piece already finished is not drawn back as half-written.
            guard done[key] == nil else { return }
            live[key] = value
            push(force: false)
        }
        // The on-device model writes one batch at a time.
        for batch in batches {
            try Task.checkCancellation()
            take(try await translateBatch(batch, phrases: phrases, store: store, live: live1))
        }
        if done.count == known.count, let firstError { throw firstError }
        return done
    }

    /// One batch: its pieces and their translations. A piece the model will
    /// not translate (a refusal, a guardrail) is left out — it stays in the
    /// original language — and the refusal is handed back; any other error
    /// (no model, no network) ends the whole translation. `live` is told each
    /// line as the model writes it.
    fileprivate func translateBatch(_ whole: [String], phrases: [String: HTMLText.Phrase], store: MailStore,
                                    live: ((String, String) -> Void)?) async throws -> (map: [String: String], error: Error?) {
        func clean(_ t: String) -> String { t.replacingOccurrences(of: "⟦", with: "[").replacingOccurrences(of: "⟧", with: "]") }
        var map: [String: String] = [:]
        var refusal: Error?
        // Into or out of a language the model does not have: the system's translator, faster and right.
        let source = foreignLanguage ?? TranslateTarget.detect(whole.joined(separator: "\n").replacingOccurrences(of: HTMLText.keyMark, with: " ")) ?? ""
        // A sentence with bold words or links in it goes as a whole, whatever the language; only the system's
        // translator can tell afterwards which words are which. Without it, its pieces go with the rest.
        // Whoever the person chose does it, and the helper what the first did not do well.
        var batch: [String] = []
        let items = whole.map { phrases[$0] ?? LetterTranslator.item($0) }
        // Each piece from its own language: a forwarded letter has two. What is in the wanted one already stays.
        var answers = [[String]?](repeating: nil, count: items.count)
        let own = items.map { TranslateTarget.detect($0.nodes.map(\.text).joined(separator: " ")) ?? source }
        for code in Set(own) {
            let some = items.indices.filter { own[$0] == code }
            if TranslateTarget.same(code, language) {
                for i in some { answers[i] = items[i].nodes.enumerated().map { k, node in (k > 0 && node.spaced ? " " : "") + node.text } }
            } else {
                for (i, words) in zip(some, await LetterTranslator.translate(some.map { items[$0] }, from: code, to: language)) { answers[i] = words }
            }
        }
        for (t, (item, words)) in zip(whole, zip(items, answers)) {
            if let words {
                for (key, w) in zip(item.keys, words) { map[key] = Glossary.apply(to: w, code: language) }
            } else if phrases[t] == nil { batch.append(t) } else {
                batch += item.nodes.map(\.text).filter { HTMLText.hasWords($0) && !batch.contains($0) }
            }
        }
        try Task.checkCancellation()
        // Which way it went, without a word of the letter.
        let weak = SystemTranslator.isNeeded(source, language)
        let ready = await SystemTranslator.isReady(from: source, to: language)
        DebugLog.write("translate \(source)>\(language): \(whole.filter { phrases[$0] != nil }.count) sentences over tags, \(map.count) parts done, \(batch.count) texts left, by \(LetterTranslator.tag), the rest \(weak && ready ? "system" : "model")")
        guard !batch.isEmpty else { return (map, nil) }
        if weak,
           let lines = await SystemTranslator.translate(batch, from: source, to: language) {
            for (t, line) in zip(batch, lines) { map[t] = Glossary.apply(to: line, code: language) }
            return (map, nil)
        }
        let payload = batch.enumerated().map { "⟦\($0.offset + 1)⟧ \(clean($0.element))" }.joined(separator: "\n")
        var answer: String?
        // The answer's lines, as far as they have come: each finished line is
        // shown at once, and the one being written as it stands.
        let sink: (@Sendable (String) -> Void)? = live.map { live in
            { text in
                Task { @MainActor in
                    let (lines, tail) = Self.markedLines(text)
                    for (k, line) in lines.enumerated() where k < batch.count { live(batch[k], line) }
                    if let tail, lines.count < batch.count { live(batch[lines.count], tail) }
                }
            }
        }
        do { answer = try await translateText(payload, store: store, stream: sink) } catch {
            if Self.isFatal(error) { throw error }
            refusal = error
        }
        if let answer, let lines = Self.unmark(answer, expected: batch.count) {
            for (k, t) in batch.enumerated() { map[t] = lines[k] }
            return (map, nil)
        }
        for t in batch {
            do {
                let one = try await translateText(clean(t), store: store, stream: live.map { live in
                    { text in Task { @MainActor in live(t, text.split(whereSeparator: \.isWhitespace).joined(separator: " ")) } }
                })
                let flat = one.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                if !flat.isEmpty { map[t] = flat }
            } catch {
                if Self.isFatal(error) { throw error }
                refusal = refusal ?? error
            }
        }
        return (map, map.isEmpty ? refusal : nil)
    }

    /// The page's texts from the top down, and which of them are sentences of several nodes.
    fileprivate static func pieces(of html: String) -> (texts: [String], phrases: [String: HTMLText.Phrase]) {
        var texts: [String] = [], phrases: [String: HTMLText.Phrase] = [:]
        for unit in HTMLText.units(HTMLText.split(html).nodes) {
            switch unit {
            case .text(let t): texts.append(t)
            case .phrase(let p):
                let name = p.keys.joined(separator: HTMLText.keyMark)
                phrases[name] = p
                texts.append(name)
            }
        }
        return (texts, phrases)
    }

    /// The lines of a numbered answer that have been written so far: the ones
    /// finished (another marker follows them) and, when one is still being
    /// written, its words to the point it has reached.
    /// Compiled once: the streaming answer is read again at every piece that arrives.
    private static let markerPattern = try? NSRegularExpression(pattern: "⟦\\s*(\\d+)\\s*⟧")

    fileprivate static func markedLines(_ answer: String) -> (finished: [String], tail: String?) {
        guard let re = markerPattern else { return ([], nil) }
        let ns = answer as NSString
        let found = re.matches(in: answer, range: NSRange(location: 0, length: ns.length))
        var lines: [String] = []
        var expected = 1
        var sections: [(start: Int, end: Int)] = []
        for (k, m) in found.enumerated() {
            guard Int(ns.substring(with: m.range(at: 1))) == expected else { break }
            expected += 1
            let start = m.range.location + m.range.length
            let end = k + 1 < found.count ? found[k + 1].range.location : ns.length
            sections.append((start, end))
        }
        func words(_ r: (start: Int, end: Int)) -> String {
            ns.substring(with: NSRange(location: r.start, length: r.end - r.start))
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        for (k, r) in sections.enumerated() {
            if k + 1 < sections.count { let w = words(r); if !w.isEmpty { lines.append(w) } }
        }
        guard let last = sections.last else { return (lines, nil) }
        let w = words(last)
        // A marker that has just begun to be written is not a word of the line.
        let tail = w.isEmpty || w.hasSuffix("⟦") ? nil : w
        return (lines, tail)
    }

    /// Only a refusal is about one piece of the letter; anything else (no
    /// model, no network, no key) would just repeat for every piece.
    fileprivate static func isFatal(_ error: Error) -> Bool {
        !((error as? LocalTranslatorError)?.refused ?? false)
    }

    /// The answer's lines by marker, or nil unless exactly 1…expected came back in order.
    fileprivate static func unmark(_ answer: String, expected: Int) -> [String]? {
        guard let re = markerPattern else { return nil }
        let ns = answer as NSString
        let found = re.matches(in: answer, range: NSRange(location: 0, length: ns.length))
        guard found.count == expected else { return nil }
        var out: [String] = []
        for (k, m) in found.enumerated() {
            guard Int(ns.substring(with: m.range(at: 1))) == k + 1 else { return nil }
            let start = m.range.location + m.range.length
            let end = k + 1 < found.count ? found[k + 1].range.location : ns.length
            let line = ns.substring(with: NSRange(location: start, length: end - start))
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !line.isEmpty else { return nil }
            out.append(line)
        }
        return out
    }
}

/// A text letter cut into what is translated and what is kept: paragraphs (a
/// hard-wrapped paragraph joined into one line), and around them the blank
/// lines, the `>` of quotes and lines with nothing to translate (`--`, links
/// alone, numbers), which come back exactly as they were.
enum LetterTextBlocks {
    struct Block {
        /// Quote marks and indentation in front of the paragraph.
        var prefix: String
        /// The paragraph's words, or nil for a line kept as it is.
        var text: String?
        /// For a kept line: the line.
        var kept: String = ""
    }

    static func split(_ letter: String) -> [Block] {
        let lines = letter.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [Block] = []
        var open: (prefix: String, words: String, lastLength: Int)?

        func close() {
            if let o = open { blocks.append(Block(prefix: o.prefix, text: o.words)) }
            open = nil
        }
        for line in lines {
            let prefixEnd = line.firstIndex { $0 != ">" && $0 != " " && $0 != "\t" } ?? line.endIndex
            let prefix = String(line[..<prefixEnd])
            let words = line[prefixEnd...].trimmingCharacters(in: .whitespaces)
            let letters = words.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
            let quote = prefix.filter { $0 == ">" }
            guard letters >= 2, !words.hasPrefix("http"), words != "--" else {
                close()
                blocks.append(Block(prefix: "", text: nil, kept: line))
                continue
            }
            // The line before was wrapped by a mail program: long, and not the
            // end of a sentence. Then this line goes on with the same paragraph.
            if let o = open, o.prefix.filter({ $0 == ">" }) == quote, o.lastLength >= 55,
               let end = o.words.last, !".!?:;".contains(end) {
                open = (o.prefix, o.words + " " + words, line.count)
            } else {
                close()
                open = (prefix, words, line.count)
            }
        }
        close()
        return blocks
    }

    static func join(_ blocks: [Block], texts: [String]) -> String {
        var next = 0
        return blocks.map { block -> String in
            guard block.text != nil else { return block.kept }
            defer { next += 1 }
            return block.prefix + (next < texts.count ? texts[next] : "")
        }.joined(separator: "\n")
    }
}

/// The strip above a letter: offer a translation, show progress, switch between
/// the translation and the original, say who made it.
struct TranslationBanner: View {
    @Environment(MailStore.self) private var store
    let message: MessageHeader
    @Bindable var translation: MessageTranslation
    @State private var fixing = false
    private var failed: Bool { if case .failed = translation.phase { true } else { false } }

    var body: some View {
        Group {
            switch translation.phase {
            case .loading:
                row(glowing: true) {
                    icon("translate")
                        .symbolEffect(.breathe, isActive: !Motion.reduces)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Перевожу…")
                        bar(translation.hasTranslation ? max(translation.progress, 0.04) : 0.04)
                    }
                    Spacer(minLength: 8)
                    Button("Остановить перевод") {
                        Motion.run(Motion.smooth) { translation.stop() }
                    }
                    .glassButton()
                    .controlSize(.small)
                }
            case .done:
                row(settled: translation.showing) {
                    icon(translation.showing ? Intelligence.symbol : "translate")
                    Text(translation.showing
                         ? "\(LetterTranslator.first.name): \(TranslateTarget.ownName(of: translation.language))"
                         : "Есть перевод")
                        .contentTransition(.opacity)
                    Spacer(minLength: 8)
                    if translation.showing {
                        Button { fixing = true } label: { Image(systemName: "pencil").frame(minWidth: 30, minHeight: 30).contentShape(Circle()) }
                            .buttonStyle(.plain)
                            .frosted(.regular.interactive(), in: .circle)
                            .accessibilityLabel("Исправить перевод")
                            .accessibilityIdentifier("translation.fix")
                            .help("Исправить перевод")
                    }
                    toggle
                }
            case .failed(let reason):
                row {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(reason).lineLimit(3)
                    Spacer(minLength: 8)
                    LanguageSplitButton(title: String(localized: "Повторить"), languages: languages) {
                        start(translation.language)
                    } pick: { start($0) }
                }
            case .idle:
                if translation.hasWords {
                    row {
                        icon("translate")
                        if let language = translation.foreignLanguage {
                            Text("Письмо на языке: \(TranslateTarget.name(of: language))")
                        } else { Text("Перевод") }
                        Spacer(minLength: 8)
                        // The language letters are always put into; the arrow has all the others.
                        LanguageSplitButton(title: TranslateTarget.ownName(of: TranslateTarget.code), languages: languages,
                                            hint: String(localized: "Перевести")) {
                            start(TranslateTarget.code)
                        } pick: { start($0) }
                    }
                }
            }
        }
        .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
        .animation(Motion.smooth, value: translation.phase)
        .animation(Motion.smooth, value: translation.showing)
        .offersLanguages(from: translation.foreignLanguage ?? "", to: translation.language, when: translation.showing || failed, always: !LocalTranslator.isAvailable)
        .sheet(isPresented: $fixing) { TranslationFixPage(message: message, translation: translation) }
    }

    /// What the arrow offers: not the letter's own language, nor the one the button is for.
    private var languages: [String] {
        let shown = translation.phase == .idle ? TranslateTarget.code : translation.language
        return AISettingsView.languages.map(\.code).filter { code in
            code != shown && LocalTranslator.supports(code)
                && !(translation.foreignLanguage.map { TranslateTarget.same($0, code) } ?? false)
        }
    }

    private func start(_ language: String) {
        guard LocalTranslator.canTranslate else {
            store.report(message: LocalTranslator.unavailableReason ?? "")
            return
        }
        Task { await translation.start(store: store, message: message, into: language) }
    }

    private func row<Content: View>(glowing: Bool = false, settled: Bool = false,
                                    @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 10) { content() }
            .font(.footnote)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .intelligenceGlow(glowing, cornerRadius: 14, settled: settled)
    }

    /// Apple's symbol in the intelligence colours; it turns into the next one
    /// rather than jumping.
    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.body)
            .foregroundStyle(Intelligence.gradient(angle: .degrees(30)))
            .contentTransition(.symbolEffect(.replace))
    }

    private var toggle: some View {
        LanguageSplitButton(title: translation.showing ? String(localized: "Оригинал") : String(localized: "Показать перевод"),
                            languages: languages) {
            Motion.run(Motion.smooth) { translation.showing.toggle() }
        } pick: { start($0) }
    }

    /// How far the translation is: a thin line in the intelligence colours.
    private func bar(_ fraction: Double) -> some View {
        Capsule()
            .fill(.quaternary)
            .overlay(alignment: .leading) {
                GeometryReader { geo in
                    Capsule()
                        .fill(LinearGradient(colors: Intelligence.colors, startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(geo.size.width * min(fraction, 1), 6))
                        .animation(.smooth(duration: 0.5), value: fraction)
                }
            }
            .frame(width: 120, height: 4)
    }
}

/// A button and, joined to it, an arrow with the languages: the favourite ones first, then the rest.
struct LanguageSplitButton: View {
    @AppStorage(TranslateTarget.favouritesKey) private var stored = ""
    let title: String
    let languages: [String]
    var hint: String?
    let action: () -> Void
    let pick: (String) -> Void

    var body: some View {
        let first = TranslateTarget.favourites(stored).filter(languages.contains)
        HStack(spacing: 0) {
            Button(action: action) {
                Text(title).lineLimit(1)
                    .padding(.leading, 12).padding(.trailing, 9)
                    .frame(minHeight: 30)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(hint.map { "\($0): \(title)" } ?? title)
            Divider().frame(height: 16)
            Menu {
                if first.isEmpty {
                    items(languages)
                } else {
                    Section("Избранные языки") { items(first) }
                    Section("Другие языки") { items(languages.filter { !first.contains($0) }) }
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .padding(.leading, 9).padding(.trailing, 12)
                    .frame(minHeight: 30)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .menuOrder(.fixed)
            .accessibilityLabel("Другие языки")
        }
        .buttonStyle(.plain)
        .font(.footnote.weight(.medium))
        .fixedSize()
        .frosted(.regular.interactive(), in: .capsule)
    }

    private func items(_ codes: [String]) -> some View {
        ForEach(codes, id: \.self) { code in
            Button(TranslateTarget.ownName(of: code)) { pick(code) }
        }
    }
}

// MARK: - A text letter, paragraph by paragraph

/// The translation's line in the intelligence colours, for letters drawn by the
/// app itself (a page letter has the same line drawn inside its page). Its top
/// edge is the line; the glow hangs above it.
struct TranslationLine: View {
    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [Intelligence.colors[0].opacity(0), Intelligence.colors[1 % Intelligence.colors.count].opacity(0.10),
                                    Intelligence.colors[2 % Intelligence.colors.count].opacity(0.20)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 90)
                .offset(y: -90)
            TimelineView(.animation(paused: Motion.reduces)) { context in
                let phase = Motion.reduces ? 0 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.2) / 2.2
                GeometryReader { geo in
                    let colors = Intelligence.colors + [Intelligence.colors[0]]
                    HStack(spacing: 0) {
                        LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing).frame(width: geo.size.width)
                        LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing).frame(width: geo.size.width)
                    }
                    .offset(x: -geo.size.width * phase)
                }
                .frame(height: 3)
                .clipShape(Capsule())
                .shadow(color: Intelligence.colors[0].opacity(0.55), radius: 7)
            }
            .offset(y: -1.5)
        }
        .frame(height: 0, alignment: .top)
        .allowsHitTesting(false)
    }
}

/// A text letter in another language: every paragraph is its own view, so when
/// a translation comes in (or the person switches back to the original) only
/// the paragraphs that change fade, and the line floats down behind them.
struct TranslatedLetterText: View {
    let translation: MessageTranslation
    @State private var bottoms: [Int: CGFloat] = [:]

    private struct BottomKey: PreferenceKey {
        static let defaultValue: [Int: CGFloat] = [:]
        static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) { value.merge(nextValue()) { _, new in new } }
    }

    private var translating: Bool { translation.showing && translation.phase == .loading }

    private func shown(_ block: LetterTextBlocks.Block, _ pairs: [String: String]) -> String {
        guard let original = block.text else { return block.kept }
        return block.prefix + (pairs[original] ?? original)
    }

    /// Where the line is: under the last paragraph that has its translation.
    private func lineY(_ blocks: [LetterTextBlocks.Block], _ pairs: [String: String]) -> CGFloat {
        guard translating else { return bottoms.values.max() ?? 0 }
        guard let last = blocks.indices.last(where: { blocks[$0].text.flatMap { pairs[$0] } != nil }) else { return 0 }
        return bottoms[last] ?? 0
    }

    var body: some View {
        let blocks = translation.blocks
        let pairs = translation.showing ? translation.textPairs : [:]
        let y = lineY(blocks, translation.showing ? translation.textPairs : [:])
        VStack(alignment: .leading, spacing: 0) {
            ForEach(blocks.indices, id: \.self) { i in
                let line = shown(blocks[i], pairs)
                Text(line.isEmpty ? " " : line)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentTransition(.opacity)
                    .animation(Motion.smooth, value: line)
                    .background(GeometryReader { geo in
                        Color.clear.preference(key: BottomKey.self, value: [i: geo.frame(in: .named("letter")).maxY])
                    })
            }
        }
        .textSelection(.enabled)
        .coordinateSpace(name: "letter")
        .onPreferenceChange(BottomKey.self) { bottoms = $0 }
        .overlay(alignment: .topLeading) {
            TranslationLine()
                .offset(y: y)
                .opacity(translating ? 1 : 0)
                .animation(Motion.reduces ? nil : .smooth(duration: 0.8), value: y)
                .animation(Motion.reduces ? nil : .easeOut(duration: 0.5), value: translating)
        }
        .padding(16)
        .animation(Motion.smooth, value: translation.showing)
    }
}
