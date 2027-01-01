import SwiftUI

/// The language model that works on letters: Apple's, on the device itself.
/// Here the person sees whether it is ready, picks the language letters are
/// translated into, and keeps the glossary of names. Nothing leaves the phone,
/// so there is no provider and no key.
struct AISettingsView: View {
    @AppStorage(TranslateTarget.key) private var target = "system"
    @AppStorage(TranslateTarget.autoKey) private var auto = false
    @AppStorage(LetterTranslator.key) private var by = LetterTranslator.By.apple.rawValue
    @AppStorage(LetterTranslator.helpKey) private var helper = ""
    /// What was chosen with Google in it, until the person has agreed.
    @State private var asked: (key: String, value: String)?
    @AppStorage("smartReplies") private var smartReplies = false
    @AppStorage("summarizePreviews") private var summarize = false
    @AppStorage(SummaryTarget.key) private var summaryLanguage = "same"
    @AppStorage(TranslateTarget.favouritesKey) private var favourites = ""
    @AppStorage(ReplyExample.key) private var example = ""
    @State private var askingRedo = false
    private let summaries = PreviewSummaries.shared

    /// Languages offered, as in the Settings app: the code and its own name.
    static let languages: [(code: String, name: String)] = [
        ("ru", "Русский"), ("en", "English"), ("bg", "Български"), ("cs", "Čeština"), ("da", "Dansk"),
        ("de", "Deutsch"), ("el", "Ελληνικά"), ("es", "Español"), ("et", "Eesti"), ("fi", "Suomi"),
        ("fr", "Français"), ("ga", "Gaeilge"), ("hr", "Hrvatski"), ("hu", "Magyar"), ("it", "Italiano"),
        ("ja", "日本語"), ("lt", "Lietuvių"), ("lv", "Latviešu"), ("mt", "Malti"), ("nl", "Nederlands"),
        ("pl", "Polski"), ("pt-PT", "Português (Portugal)"), ("ro", "Română"), ("sk", "Slovenčina"),
        ("sl", "Slovenščina"), ("sv", "Svenska"), ("uk", "Українська"), ("zh-Hans", "简体中文"),
    ]

    /// The reader's language, when the model does not have it and the translator is not loaded yet.
    @State private var missingLanguages = false
    @State private var loading = false
    private var weakLanguage: String { TranslateTarget.code }

    private func choice(_ key: String, _ now: Binding<String>) -> Binding<String> {
        Binding { now.wrappedValue } set: { value in
            if value == "google", by != "google", helper != "google" { asked = (key, value) } else { put(key, value) }
        }
    }

    private func put(_ key: String, _ value: String) {
        if key == LetterTranslator.key {
            by = value
            if helper == value { helper = "" }
        } else { helper = value }
    }

    var body: some View {
        Form {
            Section {
                if let reason = LocalTranslator.unavailableReason {
                    Label(reason, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                } else {
                    Label("Модель Apple на устройстве готова", systemImage: "checkmark.circle")
                        .font(.footnote)
                }
                if missingLanguages {
                    Button { loading = true } label: { Label("Загрузить язык для ИИ", systemImage: "arrow.down.circle") }
                        .offersLanguages(from: weakLanguage, to: "en", when: loading, always: true)
                }
            } header: {
                Text("ИИ")
            } footer: {
                Text("Пересказы и умные ответы делает модель Apple прямо на устройстве, текст писем для них никуда не отправляется.")
            }

            Section {
                Picker("Переводит", selection: choice(LetterTranslator.key, $by)) {
                    ForEach(LetterTranslator.By.offered) { Text($0.name).tag($0.rawValue) }
                }
                .accessibilityIdentifier("ai.translator")
                Picker("Помогает", selection: choice(LetterTranslator.helpKey, $helper)) {
                    Text("Никто").tag("")
                    ForEach(LetterTranslator.By.offered.filter { $0.rawValue != by }) { Text($0.name).tag($0.rawValue) }
                }
                .accessibilityIdentifier("ai.helper")
                NavigationLink("Загруженные языки") { LoadedLanguagesView() }
                    .accessibilityIdentifier("ai.languages")
            } header: {
                Text("Переводчик")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Помощник заново переводит только предложения, в которых нашлись ошибки, и остаётся лучший вариант.")
                    if LetterTranslator.By.offered.contains(.google) { Text("Точнее всего переводит Google с помощью Apple. Чтобы ничего не покидало устройство, выберите Apple без помощника.") }
                    if by == "google" || helper == "google" { Text("Google получает текст предложений и видит IP-адрес. Найденные имена, адреса, ссылки, номера, коды и суммы остаются на устройстве, предложения уходят вперемешку, без аккаунта и cookie.") }
                }
            }
            .alert("Отправлять письма в Google?", isPresented: Binding { asked != nil } set: { if !$0 { asked = nil } }, presenting: asked) { wish in
                Button("Отправлять") { put(wish.key, wish.value) }
                Button("Отмена", role: .cancel) {}
            } message: { _ in
                Text("Google получает текст предложений и видит IP-адрес. Найденные имена, адреса, ссылки, номера, коды и суммы остаются на устройстве, предложения уходят вперемешку, без аккаунта и cookie.")
            }

            Section {
                Picker("Переводить на", selection: $target) {
                    Text("Как в системе").tag("system")
                    ForEach(Self.languages, id: \.code) { Text($0.name).tag($0.code) }
                }
                NavigationLink {
                    FavouriteLanguagesView()
                } label: {
                    HStack {
                        Text("Избранные языки")
                        Spacer(minLength: 12)
                        Text(TranslateTarget.favourites(favourites).map(TranslateTarget.ownName).joined(separator: ", "))
                            .foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Toggle("Переводить автоматически", isOn: $auto)
                if !LocalTranslator.supports(TranslateTarget.code) {
                    Label("Модель на устройстве не пишет на этом языке (\(TranslateTarget.name(of: TranslateTarget.code))). Выберите другой.",
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                }
            } header: {
                Text("Перевод писем")
            } footer: {
                Text("Автоматически письмо переводится только если оно на другом языке, чем выбран здесь.")
            }

            Section {
                Toggle("Умные ответы", isOn: $smartReplies)
                Toggle("Краткое содержание в списке", isOn: $summarize)
                Picker("Язык краткого содержания", selection: $summaryLanguage) {
                    Text("Как язык перевода").tag("same")
                    ForEach(Self.languages, id: \.code) { Text($0.name).tag($0.code) }
                }
            } footer: {
                Text("Умные ответы и краткие пересказы тоже делает модель Apple на устройстве. Они расходуют заряд, поэтому по умолчанию выключены.")
            }

            Section {
                Button {
                    askingRedo = true
                } label: {
                    Label("Переделать с Apple Intelligence", systemImage: "arrow.triangle.2.circlepath")
                }
                if summaries.working {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Модель работает…").foregroundStyle(.secondary) }
                        .font(.footnote)
                }
                if summaries.made > 0 || summaries.failed > 0 {
                    Text("Краткое содержание: сделано \(summaries.made), не получилось \(summaries.failed)")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let problem = summaries.lastProblem {
                    Label(problem, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
                }
            } footer: {
                Text("Выбросить все краткие содержания, переводы и категории и сделать заново на выбранных выше языках. Нужно, если язык был другим или результат вышел плохим.")
            }

            Section {
                NavigationLink {
                    ReplyExampleView()
                } label: {
                    HStack {
                        Label("Пример ответа", systemImage: "square.and.pencil")
                        Spacer()
                        if !example.isEmpty || !ReplyExample.all.isEmpty { Image(systemName: "checkmark").foregroundStyle(.secondary) }
                    }
                }
            } footer: {
                Text("Напишите письмо так, как вы обычно отвечаете: с обращением и прощанием. ИИ возьмёт из него обращение, тон и прощание, а имя и язык подставит из письма.")
            }

            Section {
                NavigationLink {
                    GlossaryView()
                } label: {
                    HStack {
                        Label("Словарь", systemImage: "character.book.closed")
                        Spacer()
                        let count = Glossary.entries.count
                        if count > 0 { Text("\(count)").foregroundStyle(.secondary) }
                    }
                }
            } footer: {
                Text("Свои имена, фамилии и названия: ИИ переводит их так, как вы укажете.")
            }

            Section {
                NavigationLink {
                    TranslationMemoryView()
                } label: {
                    HStack {
                        Label("Исправленные переводы", systemImage: "character.cursor.ibeam")
                        Spacer()
                        let count = TranslationMemory.all.count
                        if count > 0 { Text("\(count)").foregroundStyle(.secondary) }
                    }
                }
                .accessibilityIdentifier("ai.fixes")
            } footer: {
                Text("Исправьте перевод карандашом в самом письме, и приложение запомнит: то же предложение оно возьмёт готовым, а исправленные слова напишет по-вашему. Работает и без Apple Intelligence.")
            }
        }
        .formStyle(.grouped)
        .alert("Переделать всё?", isPresented: $askingRedo) {
            Button("Переделать") { summaries.redoAll() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Краткие содержания, переводы и категории писем будут сделаны заново моделью Apple. Это займёт время и заряд.")
        }
        .task(id: loading) { missingLanguages = SystemTranslator.isWeak(weakLanguage) ? await SystemTranslator.isMissing(from: weakLanguage, to: "en") : false }
        .navigationTitle("ИИ и перевод")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

/// The languages that stand first in the menu beside the translate button.
struct FavouriteLanguagesView: View {
    @AppStorage(TranslateTarget.favouritesKey) private var stored = ""

    var body: some View {
        let chosen = TranslateTarget.favourites(stored)
        // Only what the model can write in: the menu offers nothing else.
        let offered = AISettingsView.languages.filter { LocalTranslator.supports($0.code) || chosen.contains($0.code) }
        Form {
            Section {
                ForEach(offered, id: \.code) { language in
                    Button {
                        let now = chosen.contains(language.code) ? chosen.filter { $0 != language.code } : chosen + [language.code]
                        stored = now.joined(separator: ",")
                    } label: {
                        HStack {
                            Text(language.name)
                            Spacer()
                            if chosen.contains(language.code) {
                                Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(chosen.contains(language.code) ? .isSelected : [])
                }
            } footer: {
                Text("Эти языки стоят первыми в меню рядом с кнопкой перевода.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Избранные языки")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
