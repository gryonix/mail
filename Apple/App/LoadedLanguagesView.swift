import SwiftUI
import Translation

/// The languages Apple's translator has on this device, and those it can load: into the language letters are
/// translated to. The system asks and shows how far it is; the page only starts it.
struct LoadedLanguagesView: View {
    private struct Row: Identifiable { let code: String, name: String, isLoaded: Bool; var id: String { code } }

    @Environment(\.scenePhase) private var phase
    @State private var rows: [Row] = []
    @State private var configuration: TranslationSession.Configuration?
    @State private var loading: String?
    private let target = TranslateTarget.code

    var body: some View {
        Form {
            Section {
                ForEach(rows) { row in
                    HStack {
                        Text(row.name)
                        Spacer()
                        if row.isLoaded {
                            Image(systemName: "checkmark").foregroundStyle(.secondary).accessibilityLabel("Загружен")
                        } else if loading == row.code {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("Загрузить") { load(row.code) }.buttonStyle(.borderless).disabled(loading != nil)
                                .accessibilityIdentifier("languages.load." + row.code)
                        }
                    }
                }
            } footer: {
                Text("С загруженными языками переводчик Apple переводит письма на устройстве, без интернета. Язык перевода: \(TranslateTarget.ownName(of: target)).")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Загруженные языки")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .translationTask(configuration) { session in
            try? await session.prepareTranslation()
            configuration = nil
            loading = nil
            await look()
        }
        .task(id: phase) { await look() }
    }

    private func load(_ code: String) {
        loading = code
        configuration = .init(source: .init(identifier: code), target: .init(identifier: target))
    }

    private func look() async {
        let system = LanguageAvailability()
        var found: [Row] = []
        for (code, name) in AISettingsView.languages where !TranslateTarget.same(code, target) {
            let status = await system.status(from: .init(identifier: code), to: .init(identifier: target))
            if status != .unsupported { found.append(Row(code: code, name: name, isLoaded: status == .installed)) }
        }
        rows = found
    }
}
