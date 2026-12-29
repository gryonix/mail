import SwiftUI

/// "Summarise" for a whole conversation, above its letters: what was settled, who does what and
/// what is asked. Written on the device, only when asked for.
struct ConversationSummary: View {
    @Environment(MailStore.self) private var store
    /// The newest first, as the page has them.
    let letters: [MessageHeader]

    @State private var summary: String?
    @State private var working = false
    @State private var failed = false
    /// The letters it was made of: with a new one it is out of date.
    @State private var made: [String] = []

    private var keys: [String] { letters.map(\.key) }

    var body: some View {
        if AIAssistant.isReady {
            VStack(alignment: .leading, spacing: 10) {
                if working || summary != nil {
                    SummaryCard(summary: summary, working: working)
                        .transition(.asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.97, anchor: .top)), removal: .opacity))
                }
                if !working, summary == nil || made != keys {
                    Button { Task { await make() } } label: {
                        Label("Кратко о переписке", systemImage: "text.line.3.summary").font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
                if failed { Text("Не получилось составить. Попробуйте ещё раз.").font(.footnote).foregroundStyle(.secondary) }
            }
            .animation(Motion.smooth, value: working)
            .animation(Motion.smooth, value: summary)
        }
    }

    private func make() async {
        working = true
        summary = nil
        failed = false
        let asked = keys, own = store.ownAddresses
        var texts: [Gist.Earlier] = []
        for m in letters.reversed() {
            let whole = (try? await store.engine.messagePlainText(accountId: m.accountId, mailbox: m.mailbox, uid: m.uid)) ?? ""
            let from = own.contains(m.fromAddr.lowercased()) ? Gist.you : m.fromName.isEmpty ? m.fromAddr : m.fromName
            texts.append(.init(from: from, text: textWithoutQuote(subject: m.subject, text: whole) ?? whole))
        }
        let found = await AIAssistant.conversation(texts, subject: letters.last?.subject ?? "", in: TranslateTarget.englishName, code: TranslateTarget.code, store: store)
        guard asked == keys else { working = false; return }
        summary = found
        failed = found == nil
        made = asked
        working = false
    }
}
