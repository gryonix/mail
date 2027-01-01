import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
import SwiftUI
import Translation

/// The system's own translator (the one of Apple's Translate), on the device. Unlike the language model
/// it knows Russian, Ukrainian and Polish: what the model may not write well goes through it. Only with
/// languages already on the device; nothing is asked or loaded here.
enum SystemTranslator {
    private static func language(_ code: String) -> Locale.Language { .init(identifier: code) }

    static func isReady(from source: String, to target: String) async -> Bool {
        guard !source.isEmpty, source.prefix(2) != target.prefix(2) else { return false }
        return await LanguageAvailability().status(from: language(source), to: language(target)) == .installed
    }

    /// All the texts in their order, or nil when the pair is not on the device or the work failed.
    static func translate(_ texts: [String], from source: String, to target: String) async -> [String]? {
        guard !texts.isEmpty, await isReady(from: source, to: target) else { return nil }
        guard var out = await raw(texts, from: source, to: target) else { return nil }
        // The translator makes words up too ("семеструльную плату"). By way of English it mostly does not.
        for i in out.indices {
            let bad = await faults(in: out[i], source: texts[i], code: target)
            guard bad > 0, source.prefix(2) != "en", let english = try? await plain(texts[i], from: source, to: "en"),
                  let again = try? await plain(english, from: "en", to: target),
                  await faults(in: again, source: texts[i], code: target) < bad else { continue }
            out[i] = again
        }
        // Its endings do not always agree either ("ваш электронный письмо").
        return out.map { RussianForms.mended($0, code: target).text }
    }

    private static func raw(_ texts: [String], from source: String, to target: String) async -> [String]? {
        guard #available(iOS 26.0, *) else {
            #if os(iOS)
            return await OldTranslator.shared.translate(texts, from: source, to: target)
            #else
            return nil
            #endif
        }
        let session = TranslationSession(installedSource: language(source), target: language(target))
        let requests = texts.enumerated().map { TranslationSession.Request(sourceText: $1, clientIdentifier: String($0)) }
        guard let answers = try? await session.translations(from: requests), answers.count == texts.count else { return nil }
        var out = texts
        for a in answers { if let i = a.clientIdentifier.flatMap(Int.init), out.indices.contains(i) { out[i] = a.targetText } }
        return out
    }

    private static func plain(_ text: String, from source: String, to target: String) async throws -> String {
        guard let out = await raw([text], from: source, to: target)?.first else { throw CocoaError(.featureUnsupported) }
        return out
    }

    /// Words no dictionary has, and letters of another alphabet. Names and what stands in the letter do not count.
    /// `endings`: the Russian ones too. Not where the answer is to go by way of English instead: that loses more
    /// ("Decke" became a mat) than a wrong ending, which is put right afterwards.
    static func faults(in text: String, source: String, code: String, endings: Bool = false) async -> Int {
        guard endings || isWeak(code) else { return 0 }
        // Sentence by sentence: the first word of each has a capital and is not a name for that.
        var made: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { s, _, _, _ in made += Gist.ownWords(of: s ?? "", source: source) }
        let unknown = await MainActor.run { made.filter { !AIAssistant.isWord($0, code: code) }.count }
        let wrong = endings ? RussianForms.mended(text, code: code) : nil
        return unknown + (wrong.map { $0.faults + $0.changes.count } ?? 0) + (isClean(text, code: code) ? 0 : 2)
    }

    /// The languages of Apple's translator. It runs on the Neural Engine of every device this app does, so an iPhone without
    /// Apple Intelligence translates letters too.
    @MainActor private(set) static var offered: Set<String> = Set(["ar", "de", "en", "es", "fr", "hi", "id", "it", "ja", "ko", "nl", "pl", "pt", "ru", "th", "tr", "uk", "vi", "zh"])
    @MainActor static func findLanguages() async {
        let all = await LanguageAvailability().supportedLanguages.compactMap { $0.languageCode?.identifier }
        if !all.isEmpty { offered = Set(all) }
    }

    // MARK: Sentences that run through several tags

    /// The translation of each node of the sentence, spaces and all, or nil when it did not work out.
    static func translate(_ phrase: HTMLText.Phrase, from source: String, to target: String) async -> [String]? {
        guard #available(iOS 26.4, macOS 26.4, *), await isReady(from: source, to: target) else { return nil }
        var text = AttributedString()
        for (k, node) in phrase.nodes.enumerated() {
            if k > 0, node.spaced { text += AttributedString(" ") }
            var part = AttributedString(node.text)
            // The one attribute the translator carries over to the right words.
            part.link = URL(string: "gm:\(k)")
            text += part
        }
        func run(_ text: AttributedString, _ from: String, _ to: String) async -> AttributedString? {
            try? await TranslationSession(installedSource: language(from), target: language(to)).translate(text).attributedTargetText
        }
        func placed(_ text: AttributedString) -> [String]? {
            let runs = text.runs.map { (node: $0.link.flatMap { Int($0.absoluteString.dropFirst(3)) }, text: String(text[$0.range].characters)) }
            return spread(runs, over: phrase).map { RussianForms.mended($0, code: target) }
        }
        guard var done = await run(text, source, target) else { return nil }
        let original = String(text.characters)
        let bad = await faults(in: String(done.characters), source: original, code: target)
        if bad > 0, source.prefix(2) != "en", let english = await run(text, source, "en"), let again = await run(english, "en", target),
           await faults(in: String(again.characters), source: original, code: target) < bad { done = again }
        if let words = placed(done) { return words }
        // A link lost its words. By way of English it mostly keeps them; piece by piece each word would be
        // translated without the sentence round it ("eine warme" and "Decke", the ceiling).
        guard source.prefix(2) != "en", let english = await run(text, source, "en"), let again = await run(english, "en", target) else { return nil }
        return placed(again)
    }

    /// The sentence put back into its nodes. The words stay in the order of the translation; where that is not
    /// the order of the tags, the bold or the coloured part may be a word off, but a link keeps its own words.
    static func spread(_ runs: [(node: Int?, text: String)], over phrase: HTMLText.Phrase) -> [String]? {
        let n = phrase.nodes.count
        guard n > 0, runs.contains(where: { $0.node != nil }) else { return nil }
        // The cheapest way to give the runs to nodes that never go back.
        var cost = [Int](repeating: 0, count: n)
        var from: [[Int]] = []
        for run in runs {
            var best = 0
            var next = cost, back = [Int](repeating: 0, count: n)
            for k in 0..<n {
                if cost[k] < cost[best] { best = k }
                let own = run.node.map { min(max($0, 0), n - 1) }
                let isLink = phrase.nodes[k].link != own.flatMap { phrase.nodes[$0].link }
                next[k] = cost[best] + (own == nil || own == k ? 0 : run.text.count * (isLink ? 6 : 1))
                back[k] = best
            }
            cost = next
            from.append(back)
        }
        var k = cost.indices.min { cost[$0] < cost[$1] } ?? 0
        var out = [String](repeating: "", count: n)
        for i in runs.indices.reversed() {
            out[k] = runs[i].text + out[k]
            k = from[i][k]
        }
        for k in out.indices.dropFirst() {
            // A full stop does not start a line, and a space stays outside a link when it was.
            if phrase.nodes[k].after == .line, !out[k].contains(where: { $0.isLetter || $0.isNumber }) {
                let last = out[..<k].lastIndex { !$0.isEmpty } ?? k - 1
                out[last] += out[k].trimmingCharacters(in: .whitespaces)
                out[k] = ""
            }
            guard !out[k].isEmpty, let last = out[..<k].lastIndex(where: { !$0.isEmpty }),
                  out[last].last?.isWhitespace == true || out[k].first?.isWhitespace == true else { continue }
            while out[last].last?.isWhitespace == true { out[last].removeLast() }
            while out[k].first?.isWhitespace == true { out[k].removeFirst() }
            if phrase.nodes[last].trails || phrase.nodes[last].link == nil && phrase.nodes[k].link != nil { out[last] += " " } else { out[k] = " " + out[k] }
        }
        // A link without words could not be tapped any more.
        for (node, words) in zip(phrase.nodes, out) where node.link != nil && HTMLText.hasWords(node.text) && words.allSatisfy(\.isWhitespace) {
            let others = zip(phrase.nodes, out).contains { $0.link == node.link && !$1.allSatisfy(\.isWhitespace) }
            if !others { return nil }
        }
        return out
    }

    /// One line in which a name stays as it is written: the translator turns "Krause" into "Круассе".
    static func translate(_ text: String, keeping name: String, from source: String, to target: String) async -> String? {
        guard #available(iOS 26.4, macOS 26.4, *), !name.isEmpty, text.contains(name), await isReady(from: source, to: target) else {
            return await translate(text, from: source, to: target)
        }
        var marked = AttributedString(text)
        guard let place = marked.range(of: name) else { return nil }
        marked[place].link = URL(string: "gm:0")
        guard let done = try? await TranslationSession(installedSource: language(source), target: language(target)).translate(marked).attributedTargetText else { return nil }
        var out = "", put = false
        for run in done.runs {
            let words = String(done[run.range].characters)
            guard run.link != nil else { out += words; continue }
            // The name may come back in two pieces; the space around it is not part of it.
            if !put { out += (words.first == " " ? " " : "") + name + (words.last == " " ? " " : "") }
            put = true
        }
        return RussianForms.mended(put ? out : String(done.characters), code: target).text
    }

    static func translate(_ text: String, from source: String, to target: String) async -> String? {
        await translate([text], from: source, to: target)?.first
    }

    // MARK: Which languages need it

    /// Languages Apple's model does not have. It writes Russian all the same, but with made-up words and
    /// wrong endings ("Я спустим диван"); in English it is right, and this translator brings it back.
    static func isNeeded(_ source: String, _ target: String) -> Bool { !LocalTranslator.isAvailable || isWeak(source) || isWeak(target) }

    static func isWeak(_ code: String) -> Bool {
        guard !code.isEmpty else { return false }
        #if canImport(FoundationModels)
        return !LocalTranslator.knows(code)
        #else
        return true
        #endif
    }

    /// Letters of one alphabet only: in Russian or Ukrainian the model slips Chinese and Arabic characters
    /// or half a Latin word into its own ("За遅нную", "преsentation").
    static func isClean(_ text: String, code: String) -> Bool {
        guard ["ru", "uk", "bg"].contains(code.prefix(2)) else { return true }
        func cyrillic(_ s: Unicode.Scalar) -> Bool { (0x400...0x52F).contains(s.value) }
        func latin(_ s: Unicode.Scalar) -> Bool { s.properties.isAlphabetic && s.value < 0x250 }
        for word in text.split(whereSeparator: { !$0.isLetter }) {
            let s = word.unicodeScalars.filter(\.properties.isAlphabetic)
            if s.contains(where: { !cyrillic($0) && !latin($0) && !(0x370...0x3FF).contains($0.value) }) || s.contains(where: cyrillic) && s.contains(where: latin) { return false }
        }
        return true
    }

    /// A pair the system could translate once it has loaded the languages.
    static func isMissing(from source: String, to target: String) async -> Bool {
        guard !source.isEmpty, source.prefix(2) != target.prefix(2) else { return false }
        return await LanguageAvailability().status(from: language(source), to: language(target)) == .supported
    }
}

/// Lets the system offer to load the languages, in its own dialog: once for each pair, when they are first
/// of use, or at any time from the "AI" settings.
private struct LanguageLoading: ViewModifier {
    let source: String
    let target: String
    let wanted: Bool
    let always: Bool
    @State private var configuration: TranslationSession.Configuration?

    func body(content: Content) -> some View {
        content
            .translationTask(configuration) { session in
                try? await session.prepareTranslation()
                configuration = nil
            }
            .task(id: "\(source)|\(target)|\(wanted)") {
                let key = "languagesOffered-\(source.prefix(2))-\(target.prefix(2))"
                guard wanted, always || !UserDefaults.standard.bool(forKey: key),
                      SystemTranslator.isNeeded(source, target),
                      await SystemTranslator.isMissing(from: source, to: target) else { return }
                UserDefaults.standard.set(true, forKey: key)
                configuration = .init(source: .init(identifier: source), target: .init(identifier: target))
            }
    }
}

extension View {
    func offersLanguages(from source: String, to target: String, when wanted: Bool, always: Bool = false) -> some View {
        modifier(LanguageLoading(source: source, target: target, wanted: wanted, always: always))
    }
}
