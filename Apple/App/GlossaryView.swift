import SwiftUI

/// "Словарь": the names and terms translation must write the way the person wants.
struct GlossaryView: View {
    @State private var entries = Glossary.entries
    @State private var editing: GlossaryEntry?

    var body: some View {
        List {
            ForEach(entries) { entry in
                Button { editing = entry } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.term).foregroundStyle(.primary)
                        let wanted = entry.forms[TranslateTarget.code]
                        Text(wanted.map { "\(TranslateTarget.name(of: TranslateTarget.code)): \($0)" }
                             ?? String(localized: "Формы: \(entry.forms.count)"))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .onDelete { offsets in
                entries.remove(atOffsets: offsets)
                Glossary.entries = entries
            }
        }
        .overlay {
            if entries.isEmpty {
                ContentUnavailableView("Словарь пуст", systemImage: "character.book.closed",
                                       description: Text("Впишите фамилию, имя или название на одном языке: ИИ напишет его на остальных, и перевод будет использовать именно эти формы."))
            }
        }
        .navigationTitle("Словарь")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem {
                Button { editing = GlossaryEntry() } label: { Label("Добавить", systemImage: "plus") }
            }
        }
        .sheet(item: $editing) { entry in
            GlossaryEditor(entry: entry) { saved in
                if let saved {
                    if let i = entries.firstIndex(where: { $0.id == saved.id }) { entries[i] = saved } else { entries.append(saved) }
                    Glossary.entries = entries
                }
                editing = nil
            }
        }
    }
}

private struct GlossaryEditor: View {
    @Environment(MailStore.self) private var store
    @State var entry: GlossaryEntry
    let done: (GlossaryEntry?) -> Void
    @State private var filling = false
    @State private var problem: String?

    private func name(_ code: String) -> String { TranslateTarget.name(of: code) }

    private var shownCodes: [String] {
        Glossary.languages.filter { entry.forms[$0] != nil }.sorted { name($0) < name($1) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Слово или имя", text: $entry.term)
                    Picker("Написано на языке", selection: $entry.language) {
                        Text("Не указан").tag("")
                        ForEach(Glossary.languages.sorted { name($0) < name($1) }, id: \.self) { Text(name($0)).tag($0) }
                    }
                } footer: {
                    Text("Например, ваша фамилия так, как вы её пишете.")
                }

                Section {
                    Button {
                        start()
                    } label: {
                        HStack {
                            Label("Создать перевод с помощью ИИ", systemImage: "sparkles")
                            if filling { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(filling || entry.term.trimmingCharacters(in: .whitespaces).isEmpty)
                    if let problem { Text(problem).font(.footnote).foregroundStyle(.secondary) }
                }

                Section {
                    ForEach(shownCodes, id: \.self) { code in
                        LabeledContent(name(code)) {
                            TextField("", text: Binding(get: { entry.forms[code] ?? "" }, set: { entry.forms[code] = $0 }))
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    Menu("Добавить язык") {
                        ForEach(Glossary.languages.filter { entry.forms[$0] == nil }.sorted { name($0) < name($1) }, id: \.self) { code in
                            Button(name(code)) { entry.forms[code] = "" }
                        }
                    }
                } header: {
                    Text("Как писать")
                } footer: {
                    Text("Перевод на язык письма использует эту форму всегда. Исправьте любую, если ИИ ошибся.")
                }
            }
            .navigationTitle(entry.term.isEmpty ? String(localized: "Новое слово") : entry.term)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { done(nil) } }
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { done(cleaned()) }.disabled(cleaned() == nil) }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
    }

    /// The entry without empty forms; nil when there is nothing worth keeping.
    private func cleaned() -> GlossaryEntry? {
        var e = entry
        e.term = e.term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !e.term.isEmpty else { return nil }
        e.forms = e.forms.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty }
        if !e.language.isEmpty, e.forms[e.language] == nil { e.forms[e.language] = e.term }
        return e
    }

    private func start() {
        problem = nil
        guard AIChoice.isConfigured else {
            problem = LocalTranslator.unavailableReason
            return
        }
        fill()
    }

    private func fill() {
        filling = true
        Task {
            defer { filling = false }
            do {
                let made = try await Glossary.suggest(term: entry.term.trimmingCharacters(in: .whitespacesAndNewlines),
                                                      language: entry.language, store: store)
                // What the person already wrote stays as they wrote it.
                withAnimation(Motion.smooth) {
                    for (code, form) in made where (entry.forms[code] ?? "").isEmpty { entry.forms[code] = form }
                }
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
