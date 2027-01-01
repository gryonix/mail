import SwiftUI

/// What stood in the letter before it was translated, to go back to.
struct BeforeTranslation: Equatable {
    var text: String, subject: String
    /// What the translation put in their place.
    var newText: String, newSubject: String
    var language: String
}

/// One's own letter in another language before it is sent: the own words above, the translation under them, which can be
/// changed. Nothing is put into the letter until "Insert" is pressed.
struct OwnLetterTranslationSheet: View {
    @Environment(\.dismiss) private var dismiss
    let text: String
    /// Empty where it is an answer: its subject belongs to the letter that is answered.
    let subject: String
    /// The letter being answered: its language is the likely one.
    let answered: String
    /// Names in the letter that no translator is to touch.
    let people: [String]
    let insert: (_ text: String, _ subject: String, _ language: String) -> Void

    /// The language chosen last, for a letter that answers none.
    @AppStorage("ownLetterTranslateTo") private var last = ""
    @AppStorage(TranslateTarget.favouritesKey) private var stored = ""
    @State private var source: String?
    @State private var target = ""
    @State private var done = ""
    @State private var doneSubject = ""
    @State private var working = false
    @State private var failed = false
    /// Counts the starts, so that "Try Again" is one more.
    @State private var round = 0

    private var codes: [String] {
        let all = AISettingsView.languages.map(\.code).filter { code in source.map { !TranslateTarget.same($0, code) } ?? true }
        let first = TranslateTarget.favourites(stored).filter(all.contains)
        return first + all.filter { !first.contains($0) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Перевести на", selection: $target) {
                        ForEach(codes, id: \.self) { Text(TranslateTarget.ownName(of: $0)).tag($0) }
                    }
                    .accessibilityIdentifier("ownTranslation.language")
                }
                Section("Ваш текст") {
                    if !subject.isEmpty { Text(subject).font(.headline).textSelection(.enabled) }
                    Text(text).textSelection(.enabled)
                }
                Section {
                    if working {
                        HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Перевожу…").foregroundStyle(.secondary) }
                    } else if failed {
                        Label("Перевести не удалось. Попробуйте ещё раз или выберите другой язык.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        Button("Повторить") { round += 1 }
                    } else {
                        if !subject.isEmpty { TextField("Тема", text: $doneSubject, axis: .vertical).font(.headline).labelsHidden() }
                        TextField("Перевод", text: $done, axis: .vertical).labelsHidden()
                            .accessibilityIdentifier("ownTranslation.text")
                    }
                } header: { Text("Перевод") } footer: {
                    if !working, !failed { Text("Перевод можно поправить. После вставки свой текст можно вернуть.") }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Перевод письма")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Использовать") { insert(done, doneSubject, target); dismiss() }
                        .disabled(working || failed || done.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 600, minHeight: 480, idealHeight: 620)
        #endif
        .offersLanguages(from: source ?? "", to: target, when: !target.isEmpty && source != nil)
        .task { start() }
        .task(id: "\(target)|\(round)") { if !target.isEmpty { await translate() } }
    }

    private func start() {
        guard target.isEmpty else { return }
        // Too short to be sure of: then it is the language one reads in.
        source = TranslateTarget.detect(text) ?? TranslateTarget.code
        let theirs = TranslateTarget.detect(answered).flatMap { t in codes.first { TranslateTarget.same($0, t) } }
        target = theirs ?? (codes.contains(last) ? last : nil) ?? TranslateTarget.favourites(stored).first(where: codes.contains) ?? (codes.contains("en") ? "en" : codes[0])
    }

    private func translate() async {
        guard let source else { return }
        let to = target
        working = true
        failed = false
        defer { if to == target { working = false } }
        let blocks = LetterTextBlocks.split(text)
        var items = blocks.compactMap(\.text).map(LetterTranslator.item)
        if !subject.isEmpty { items.append(LetterTranslator.item(subject)) }
        let out = await Personal.$people.withValue(people) { await LetterTranslator.translate(items, from: source, to: to) }
        guard !Task.isCancelled, to == target else { return }
        // Half a translation would go out unnoticed: all of it or none.
        let words = out.compactMap { $0?.joined() }
        guard words.count == items.count else { failed = true; return }
        doneSubject = subject.isEmpty ? "" : words[words.count - 1]
        done = LetterTextBlocks.join(blocks, texts: subject.isEmpty ? words : Array(words.dropLast()))
        last = to
        Haptics.play(.success)
    }
}
