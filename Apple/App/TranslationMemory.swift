import SwiftUI

/// What the person put right in a translation, and what the next ones learn from it. Apple's translator and its model cannot be trained; this stands around both:
/// - the same sentence again is not translated anew, it is the person's own;
/// - words that were changed are written that way from then on, whichever of the two translated;
/// - Apple's model is shown the corrections that are most like the text it has before it.
struct TranslationFix: Codable, Identifiable, Hashable {
    var id = UUID()
    /// The sentence of the letter, what the translator made of it, and what the person wrote.
    var source: String, wrong: String, right: String
    /// The language it was put into.
    var code: String
    var date = Date.now
    /// Written instead of `from` everywhere, when the person wants it.
    var from: String?, to: String?
}

enum TranslationMemory {
    static let key = "translationFixes"
    /// The settings that go to the other devices have little room.
    private static let most = 200, longest = 600

    static var all: [TranslationFix] {
        get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([TranslationFix].self, from: $0) } ?? [] }
        set { UserDefaults.standard.set(newValue.isEmpty ? nil : try? JSONEncoder().encode(newValue), forKey: key) }
    }

    static func learn(_ new: [TranslationFix]) {
        var kept = all
        for f in new where f.right != f.wrong && f.source.count <= longest && f.right.count <= longest {
            // The last word on a sentence counts.
            kept.removeAll { $0.code == f.code && plain($0.source) == plain(f.source) }
            kept.append(f)
        }
        all = Array(kept.suffix(most))
    }

    private static func plain(_ s: String) -> String { s.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// The person's own translation of the very same sentence.
    static func known(_ source: String, code: String, in fixes: [TranslationFix]) -> String? {
        guard !fixes.isEmpty else { return nil }
        let s = plain(source)
        return fixes.last { $0.code == code && plain($0.source) == s }?.right
    }

    // MARK: Words

    private static func words(_ s: String) -> [String] { s.split(whereSeparator: \.isWhitespace).map(String.init) }
    private static let edges = CharacterSet.punctuationCharacters.union(.symbols)

    /// The words that were changed for others, when it is one place of the sentence and a few words: that may be a rule.
    static func swap(_ wrong: String, _ right: String) -> (from: String, to: String)? {
        var a = words(wrong)[...], b = words(right)[...]
        while let x = a.first, let y = b.first, x == y { a.removeFirst(); b.removeFirst() }
        while let x = a.last, let y = b.last, x == y { a.removeLast(); b.removeLast() }
        guard (1...3).contains(a.count), (1...3).contains(b.count) else { return nil }
        let from = a.joined(separator: " ").trimmingCharacters(in: edges), to = b.joined(separator: " ").trimmingCharacters(in: edges)
        // A short word stands in too many sentences to be another one everywhere.
        guard from.filter(\.isLetter).count >= 4, to.contains(where: \.isLetter), from.lowercased() != to.lowercased() else { return nil }
        return (from, to)
    }

    static func apply(to text: String, code: String) -> String {
        var out = text
        for f in all where f.code == code {
            guard let from = f.from, let to = f.to, !from.isEmpty,
                  let re = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: from) + "(?![\\p{L}\\p{N}])", options: [.caseInsensitive]) else { continue }
            for m in re.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed() {
                guard let r = Range(m.range, in: out) else { continue }
                // At the start of a sentence it keeps its capital.
                let big = out[r].first?.isUppercase == true && from.first?.isLowercase == true
                out.replaceSubrange(r, with: big ? to.prefix(1).uppercased() + to.dropFirst() : to)
            }
        }
        return out
    }

    // MARK: For the model

    /// The corrections most like the text, as examples in a model's instructions; empty when none is.
    static func hint(for code: String, like text: String) -> String {
        func big(_ s: String) -> Set<String> { Set(s.lowercased().split { !$0.isLetter }.filter { $0.count >= 4 }.map(String.init)) }
        let mine = big(text)
        let near = all.filter { $0.code == code }.map { ($0, big($0.source).intersection(mine).count) }.filter { $0.1 >= 2 }.sorted { $0.1 > $1.1 }.prefix(3)
        guard !near.isEmpty else { return "" }
        return """


        The reader corrected earlier translations. Follow their choice of words where it fits:
        \(near.map { "- “\($0.0.source.prefix(220))” → “\($0.0.right.prefix(220))”" }.joined(separator: "\n"))
        """
    }
}

/// The translation of an open letter, sentence by sentence, to be put right.
struct TranslationFixPage: View {
    @Environment(MailStore.self) private var store
    let message: MessageHeader
    let translation: MessageTranslation

    @Environment(\.dismiss) private var dismiss
    @State private var pieces: [MessageTranslation.Piece] = []
    @State private var written: [String: String] = [:]
    /// Changed words that are not to become a rule.
    @State private var once: Set<String> = []
    @State private var search = ""

    private var changed: [MessageTranslation.Piece] {
        pieces.filter { p in written[p.key].map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0 != p.now } ?? false }
    }

    var body: some View {
        NavigationStack {
            Form {
                ForEach(pieces.filter { search.isEmpty || $0.source.localizedCaseInsensitiveContains(search) || $0.now.localizedCaseInsensitiveContains(search) }) { p in
                    Section {
                        Text(p.source).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                        TextField("Перевод", text: Binding(get: { written[p.key] ?? p.now }, set: { written[p.key] = $0 }), axis: .vertical)
                            .labelsHidden()
                            .accessibilityIdentifier("fix.field")
                        if let s = swap(p) {
                            Toggle("Всегда «\(s.to)» вместо «\(s.from)»", isOn: Binding(get: { !once.contains(p.key) }, set: { if $0 { once.remove(p.key) } else { once.insert(p.key) } }))
                                .font(.footnote)
                                .accessibilityIdentifier("fix.always")
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .searchable(text: $search)
            .navigationTitle("Исправить перевод")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(role: .confirm) { save() }.disabled(changed.isEmpty).accessibilityIdentifier("fix.save") }
            }
        }
        .onAppear { if pieces.isEmpty { pieces = translation.pieces } }
        .interactiveDismissDisabled(!changed.isEmpty)
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 560)
        #endif
    }

    private func swap(_ p: MessageTranslation.Piece) -> (from: String, to: String)? {
        written[p.key].flatMap { TranslationMemory.swap(p.now, $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    private func save() {
        let done = changed
        TranslationMemory.learn(done.map { p in
            let rule = once.contains(p.key) ? nil : swap(p)
            return TranslationFix(source: p.source, wrong: p.now, right: written[p.key]!.trimmingCharacters(in: .whitespacesAndNewlines), code: translation.language, from: rule?.from, to: rule?.to)
        })
        translation.put(right: Dictionary(uniqueKeysWithValues: done.map { ($0.key, written[$0.key]!.trimmingCharacters(in: .whitespacesAndNewlines)) }), store: store, message: message)
        Haptics.play(.success)
        dismiss()
    }
}

/// All that was learnt, to look at and to take back.
struct TranslationMemoryView: View {
    @State private var fixes = TranslationMemory.all

    var body: some View {
        List {
            ForEach(fixes.reversed()) { f in
                VStack(alignment: .leading, spacing: 3) {
                    Text(f.source).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
                    Text(f.right).lineLimit(4)
                    if let from = f.from, let to = f.to {
                        Label("Всегда «\(to)» вместо «\(from)»", systemImage: "arrow.left.arrow.right").font(.footnote).foregroundStyle(.tint)
                    }
                    Text(TranslateTarget.ownName(of: f.code)).font(.caption).foregroundStyle(.tertiary)
                }
                .contextMenu { Button(role: .destructive) { forget(f) } label: { Label("Удалить", systemImage: "trash") } }
                .swipeActions { Button(role: .destructive) { forget(f) } label: { Label("Удалить", systemImage: "trash") } }
            }
        }
        .overlay {
            if fixes.isEmpty {
                ContentUnavailableView("Исправлений пока нет", systemImage: "character.cursor.ibeam",
                                       description: Text("Откройте переведённое письмо и нажмите карандаш рядом с «Оригинал». Следующие переводы учтут ваши исправления."))
            }
        }
        .navigationTitle("Исправленные переводы")
        .inlineNavigationTitle()
    }

    private func forget(_ f: TranslationFix) {
        withAnimation(Motion.smooth) { fixes.removeAll { $0.id == f.id } }
        TranslationMemory.all = fixes
    }
}

#if DEBUG
extension TranslationMemory {
    /// `-gmFixTest YES`: made-up sentences; what was learnt before is put back.
    static func test() {
        guard UserDefaults.standard.bool(forKey: "gmFixTest") else { return }
        let before = all
        func say(_ what: String, _ ok: Bool) { print("FIX", ok ? "ok  " : "FAIL", what) }
        all = []
        let s = swap("Завтра будет митинг в офисе.", "Завтра будет встреча в офисе.")
        say("one changed word is found", s?.from == "митинг" && s?.to == "встреча")
        say("a sentence written anew is no rule", swap("Завтра будет митинг в нашем офисе с утра.", "Утром все собираются, приходите к девяти.") == nil)
        say("a short word is no rule", swap("Он в доме", "Он на доме") == nil)
        learn([.init(source: "Tomorrow there is a meeting in the office.", wrong: "Завтра будет митинг в офисе.", right: "Завтра будет встреча в офисе.", code: "ru", from: s?.from, to: s?.to)])
        say("the same sentence is the person's own", known("  tomorrow there is a meeting in the  office.", code: "ru", in: all) == "Завтра будет встреча в офисе.")
        say("in another language it is not", known("Tomorrow there is a meeting in the office.", code: "de", in: all) == nil)
        say("the word is changed elsewhere, its capital kept", Glossary.apply(to: "Митинг перенесён, митинг в среду, митинговать не будем.", code: "ru") == "Встреча перенесён, встреча в среду, митинговать не будем.")
        say("not in another language", Glossary.apply(to: "митинг", code: "uk") == "митинг")
        say("the model hears of it for a text like it", hint(for: "ru", like: "The meeting tomorrow in the office is off").contains("встреча") && hint(for: "ru", like: "Your parcel has arrived").isEmpty)
        learn([.init(source: "Tomorrow there is a meeting in the office.", wrong: "x", right: "Завтра собрание в офисе.", code: "ru")])
        say("the last word counts, once", all.count == 1 && all[0].right == "Завтра собрание в офисе.")
        all = before
        // With `-gmNoModel YES`: a letter goes through Apple's translator, as on an iPhone without Apple Intelligence.
        Task { @MainActor in
            await SystemTranslator.findLanguages()
            print("FIX model:", LocalTranslator.isAvailable, "languages:", SystemTranslator.offered.sorted().joined(separator: " "))
            for (from, to) in [("de", "en"), ("en", "ru"), ("de", "ru")] {
                print("FIX pair", from, to, await SystemTranslator.isReady(from: from, to: to) ? "on this device" : "not loaded")
            }
            let done = try? await LocalTranslator.translate("Guten Tag, die Besprechung findet am Freitag um zehn Uhr statt.", into: "Russian", code: "ru")
            print("FIX letter:", done ?? "not translated")
            fflush(stdout); exit(0)
        }
    }
}
#endif
