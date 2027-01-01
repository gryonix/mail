import AppIntents
import SwiftUI

/// What can be said to Siri: Apple shows it nowhere, and what nobody knows of nobody says.
struct SiriPage: View {
    private struct Part: Identifiable { let id: String, title: LocalizedStringKey, symbol: String, said: [LocalizedStringKey] }

    private var parts: [Part] {
        var all = [Part(id: "mail", title: "Почта", symbol: "envelope", said: ["Напиши Анне, что я опоздаю на десять минут", "Ответь на это письмо"]),
                   Part(id: "calendar", title: "Календарь", symbol: "calendar", said: ["Создай событие «Ужин» завтра в семь вечера"])]
        if #available(iOS 27.0, macOS 27.0, *) {
            all += [Part(id: "reminders", title: "Напоминания", symbol: "checklist", said: ["Напомни мне завтра в девять позвонить врачу", "Добавь молоко в список покупок"]),
                    Part(id: "notes", title: "Заметки", symbol: "note.text", said: ["Создай заметку «Идеи для отпуска»", "Допиши в эту заметку: взять паспорт"])]
        }
        return all + [Part(id: "contacts", title: "Контакты", symbol: "person.crop.circle", said: ["Какой телефон у Анны?"])]
    }

    var body: some View {
        Form {
            Section {} footer: { Text("Добавьте в конце «в \(Self.app)», чтобы Siri выбрала это приложение, а не приложение Apple. «Это» — то, что открыто на экране.") }
            ForEach(parts) { part in
                Section {
                    ForEach(Array(part.said.enumerated()), id: \.offset) { Text($0.element) }
                } header: { Label(part.title, systemImage: part.symbol) }
            }
            Section {
                #if os(iOS)
                ShortcutsLink().frame(maxWidth: .infinity)
                #endif
            } footer: {
                Text("Письма и приглашения Siri отправляет только после вашего «да». Из защищённых заметок ей видно лишь название.")
            }
        }
    }

    static var app: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "gryonixMail" }
}
