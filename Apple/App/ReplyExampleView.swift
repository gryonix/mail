import SwiftUI

/// The person's own letter, which the answers written for them take after: one for all mailboxes, and one of its own
/// for each that should sound otherwise.
struct ReplyExampleView: View {
    @Environment(MailStore.self) private var store
    @AppStorage(ReplyExample.key) private var example = ""
    /// Bumped on the way back from a mailbox's page.
    @State private var tick = 0

    var body: some View {
        let _ = tick
        let accounts = store.accounts
        Form {
            ReplyExampleSection(text: $example, title: accounts.count > 1 ? "Для всех ящиков" : nil)
            if accounts.count > 1 {
                Section {
                    ForEach(accounts) { a in
                        NavigationLink { ReplyExamplePage(address: a.email).onDisappear { tick += 1 } } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(store.name(of: a)).lineLimit(1)
                                Text(ReplyExample.shown(a.email)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                } header: { Text("Свой пример для ящика") }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Пример ответа")
        .inlineNavigationTitle()
    }
}

/// The example of one mailbox.
struct ReplyExamplePage: View {
    let address: String
    @State private var text: String

    init(address: String) {
        self.address = address
        _text = State(initialValue: ReplyExample.own(address))
    }

    var body: some View {
        Form {
            ReplyExampleSection(text: $text, title: nil)
            Section { Text("Пока здесь пусто, действует общий пример.").font(.footnote).foregroundStyle(.secondary) }
        }
        .formStyle(.grouped)
        .navigationTitle(address)
        .inlineNavigationTitle()
        .onChange(of: text) { _, now in ReplyExample.set(now, of: address) }
    }
}

extension ReplyExample {
    /// What a row says of a mailbox: the beginning of its own example.
    static func shown(_ address: String) -> String {
        own(address).split(whereSeparator: \.isNewline).first.map(String.init) ?? String(localized: "Как общий")
    }
}

private struct ReplyExampleSection: View {
    @Binding var text: String
    let title: LocalizedStringKey?
    @State private var selection: TextSelection?

    var body: some View {
        Section {
            TextEditor(text: $text, selection: $selection)
                .font(.body)
                .frame(minHeight: 200)
                .scrollContentBackground(.hidden)
                .accessibilityLabel("Пример ответа")
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("Здравствуйте, \(LetterTemplate.place)!\n\nСпасибо за ваше письмо. …\n\nС уважением,")
                            .foregroundStyle(.tertiary)
                            .padding(.top, Self.above).padding(.leading, 5)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            Button("Вставить имя получателя", systemImage: "person.crop.circle.badge.plus") { insertName() }
        } header: {
            if let title { Text(title) }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("На место «\(LetterTemplate.place)» само встанет имя того, кому вы пишете.")
                Text("Напишите письмо так, как вы обычно отвечаете: с обращением и прощанием. ИИ возьмёт из него обращение, тон и прощание, а имя и язык подставит из письма.")
            }
        }
    }

    /// Where the first line of an editor begins: UIKit leaves a margin above it, AppKit none.
    private static var above: CGFloat {
        #if os(macOS)
        0
        #else
        8
        #endif
    }

    private func insertName() {
        var at = text.endIndex
        if let selection, case .selection(let r) = selection.indices, r.upperBound <= text.endIndex { at = r.upperBound }
        let offset = text.distance(from: text.startIndex, to: at) + LetterTemplate.place.count
        text.insert(contentsOf: LetterTemplate.place, at: at)
        selection = TextSelection(insertionPoint: text.index(text.startIndex, offsetBy: offset))
    }
}
