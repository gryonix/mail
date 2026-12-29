import SwiftUI

/// A text written once and put into letters with one tap. `{name}` in it, whatever stands in the braces,
/// becomes the first name of the person the letter goes to.
struct LetterTemplate: Codable, Identifiable, Hashable {
    var id = UUID()
    var title = ""
    var text = ""

    /// Its first line when it was given no name.
    var shownTitle: String {
        let own = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty { return own }
        return text.split(whereSeparator: \.isNewline).first.map { String($0.prefix(40)) } ?? String(localized: "Без названия")
    }

    var isEmpty: Bool { (title + text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The text for this person; without a name the place for it closes up: "Hello {name}!" is "Hello!".
    func filled(name: String) -> String {
        Self.replacing(text, with: name)
    }

    static func replacing(_ text: String, with name: String) -> String {
        let place = #"\{[^{}\n]{0,30}\}"#
        let name = name.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "$", with: "")
        if name.isEmpty { return text.replacingOccurrences(of: ",? ?" + place, with: "", options: .regularExpression) }
        return text.replacingOccurrences(of: place, with: name, options: .regularExpression)
    }

    /// How the place for the name is written: "{Name}".
    static var place: String { "{" + String(localized: "имя").capitalized + "}" }

    /// What people are called in a letter: "Berger, Maximilian" and "Maximilian Berger" are both Maximilian.
    /// An address or a firm in capitals is no name to greet.
    static func firstName(_ full: String) -> String {
        let clean = full.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        guard !clean.isEmpty, !clean.contains("@") else { return "" }
        let parts = clean.components(separatedBy: ","), given = parts.count == 2 ? parts[1] : clean
        let titles: Set<String> = ["dr", "prof", "mr", "mrs", "ms", "herr", "frau", "dipl", "ing", "mag"]
        let words = given.split(separator: " ").map(String.init).filter { !titles.contains($0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))) }
        // Only a title and a surname are left of "Prof. Weber": they are greeted as they are written.
        return words.count == 1 && words[0] != given.trimmingCharacters(in: .whitespaces) ? given.trimmingCharacters(in: .whitespaces) : words.first ?? ""
    }
}

@MainActor @Observable
final class LetterTemplates {
    static let shared = LetterTemplates()
    nonisolated static let key = "letterTemplates"

    var all: [LetterTemplate] {
        didSet {
            guard all != oldValue, let data = try? JSONEncoder().encode(all) else { return }
            UserDefaults.standard.set(String(decoding: data, as: UTF8.self), forKey: Self.key)
        }
    }

    private init() { all = Self.stored }

    /// Another device changed them (iCloud).
    func adopt() { if all != Self.stored { all = Self.stored } }

    private static var stored: [LetterTemplate] {
        let raw = UserDefaults.standard.string(forKey: key) ?? ""
        return (try? JSONDecoder().decode([LetterTemplate].self, from: Data(raw.utf8))) ?? []
    }

    func save(_ t: LetterTemplate) {
        if t.isEmpty { all.removeAll { $0.id == t.id } }
        else if let i = all.firstIndex(where: { $0.id == t.id }) { all[i] = t }
        else { all.append(t) }
    }
}

/// The ready texts in the composer's bar: a tap puts one into the letter.
struct TemplateChoices: View {
    let insert: (LetterTemplate) -> Void
    /// Opens the sheet: with a text to begin from, or the whole list.
    let edit: (LetterTemplate?) -> Void
    /// What is written in the letter already, to keep as a ready text.
    let written: String

    var body: some View {
        let all = LetterTemplates.shared.all
        ForEach(all) { t in Button(t.shownTitle) { insert(t) } }
        if !all.isEmpty { Divider() }
        if !written.isEmpty {
            Button("Сохранить написанное как готовый текст", systemImage: "plus.square.on.square") { edit(LetterTemplate(text: written)) }
        }
        Button("Новый готовый текст", systemImage: "plus") { edit(LetterTemplate()) }
        if !all.isEmpty { Button("Изменить готовые тексты…", systemImage: "slider.horizontal.3") { edit(nil) } }
    }
}

/// What the sheet of ready texts opens with.
struct TemplateEditing: Identifiable {
    let id = UUID()
    /// Nil: the list of all.
    let template: LetterTemplate?
}

struct TemplatesSheet: View {
    let start: LetterTemplate?
    @Environment(\.dismiss) private var dismiss
    private var model: LetterTemplates { .shared }

    var body: some View {
        NavigationStack {
            if let start {
                TemplateEditor(template: start, close: { dismiss() })
            } else {
                list
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 440)
        #endif
    }

    private var list: some View {
        List {
            ForEach(model.all) { t in
                NavigationLink {
                    TemplateEditor(template: t, close: nil)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.shownTitle).lineLimit(1)
                        // Without a name of its own the line above is already the text.
                        if t.shownTitle != t.text.trimmingCharacters(in: .whitespacesAndNewlines) {
                            Text(t.text).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                .contextMenu { Button("Удалить", systemImage: "trash", role: .destructive) { remove(t) } }
            }
            .onDelete { model.all.remove(atOffsets: $0) }
            .onMove { model.all.move(fromOffsets: $0, toOffset: $1) }
        }
        .overlay {
            if model.all.isEmpty { ContentUnavailableView("Готовых текстов нет", systemImage: "text.document") }
        }
        .navigationTitle("Готовые тексты")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .topBarLeading) { EditButton() }
            #endif
            ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
        }
    }

    private func remove(_ t: LetterTemplate) { withAnimation(Motion.smooth) { model.all.removeAll { $0.id == t.id } } }
}

private struct TemplateEditor: View {
    @State var template: LetterTemplate
    /// Nil when it stands in the list: it is saved on the way back.
    let close: (() -> Void)?
    @State private var selection: TextSelection?
    @FocusState private var titleFocused: Bool

    var body: some View {
        Form {
            Section { TextField("Название", text: $template.title, prompt: Text("Название")).labelsHidden().focused($titleFocused) }
            Section {
                TextEditor(text: $template.text, selection: $selection)
                    .font(.body)
                    .frame(minHeight: 180)
                    .accessibilityLabel("Текст")
                Button("Вставить имя получателя", systemImage: "person.crop.circle.badge.plus") { insertName() }
            } header: {
                Text("Текст")
            } footer: {
                Text("На место «\(Self.place)» само встанет имя того, кому вы пишете.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle(template.title.isEmpty ? String(localized: "Готовый текст") : template.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if let close {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { close() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") { LetterTemplates.shared.save(template); Haptics.play(.success); close() }
                        .disabled(template.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .onAppear { if close != nil { titleFocused = true } }
        .onDisappear { if close == nil { LetterTemplates.shared.save(template) } }
    }

    private static var place: String { LetterTemplate.place }

    private func insertName() {
        var at = template.text.endIndex
        if let selection, case .selection(let r) = selection.indices, r.upperBound <= template.text.endIndex { at = r.upperBound }
        let offset = template.text.distance(from: template.text.startIndex, to: at) + Self.place.count
        template.text.insert(contentsOf: Self.place, at: at)
        selection = TextSelection(insertionPoint: template.text.index(template.text.startIndex, offsetBy: offset))
    }
}
