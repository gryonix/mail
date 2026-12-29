import SwiftUI

/// The letter being answered, as it stands under the answer in Apple's Mail: in violet behind a
/// thin bar, first the line that says who wrote it and when, then the letter, formatted as it
/// came. It is not part of the text field, so the cursor starts at the top and never ends up
/// below somebody else's words.
struct ComposeQuote: View {
    /// The quote as the core wrote it (`OutgoingMessage.quotePlain` and `quotedHtml`).
    let plain: String
    let html: String
    let original: MessageHeader?
    let edit: () -> Void
    let remove: () -> Void

    @Environment(MailStore.self) private var store
    @Environment(\.self) private var environment
    @State private var height: CGFloat = 60
    @State private var attachments: InlineAttachmentContext?

    var body: some View {
        let parts = Self.parts(plain)
        HStack(alignment: .top, spacing: 10) {
            Rectangle().fill(Color.indigo).frame(width: 1.5)
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(parts.attribution)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Menu { actions } label: {
                        Image(systemName: "ellipsis.circle").frame(width: 32, height: 28).contentShape(Rectangle())
                    }
                    .menuIndicator(.hidden)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Ещё")
                }
                letter(parts.text)
            }
            .foregroundStyle(Color.indigo)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 24)
        .contentShape(Rectangle())
        .contextMenu { actions }
        .task { await findAttachments() }
        #if DEBUG
        .onChange(of: height) { _, now in DebugLog.write("quote height \(Int(now))") }
        #endif
    }

    @ViewBuilder
    private var actions: some View {
        Button(action: edit) { Label("Изменить", systemImage: "pencil") }
        Button(role: .destructive, action: remove) { Label("Удалить", systemImage: "trash") }
    }

    @ViewBuilder
    private func letter(_ text: String) -> some View {
        let page = Self.page(html)
        if page.isEmpty {
            Text(text)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HTMLBodyView(html: look(of: page) + page, showRemoteContent: original.map { RemoteContent.allowed(for: $0.accountId) } ?? false,
                         attachments: attachments, height: $height)
                .frame(height: max(height, 60))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                // Only to be looked at here: a touch on it scrolls the letter being written.
                .allowsHitTesting(false)
        }
    }

    /// A letter with colours of its own stays the light page it was made for; any other is written
    /// in the quote's violet straight on the window, also a dark one.
    private func look(of page: String) -> String {
        if page.range(of: #"background|bgcolor|color\s*[:=]"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return "<style>body { padding: 12px; }</style>"
        }
        let ink = Color.indigo.resolve(in: environment)
        let rgb = [ink.red, ink.green, ink.blue].map { String(Int(($0 * 255).rounded())) }.joined(separator: ",")
        return "<style>html, body { background: transparent; } body { padding: 0; color: rgb(\(rgb)); } body > :first-child, style + * { margin-top: 0; }</style>"
    }

    private func findAttachments() async {
        guard let original, html.contains("gmatt:"), let list = await store.body(for: original)?.attachments else { return }
        attachments = InlineAttachmentContext(
            accountId: original.accountId, mailbox: original.mailbox, uid: original.uid,
            types: Dictionary(uniqueKeysWithValues: list.map { ($0.index, $0.mimeType) }),
            sizes: Dictionary(uniqueKeysWithValues: list.map { ($0.index, Int($0.size)) }),
            names: Dictionary(uniqueKeysWithValues: list.map { ($0.index, $0.filename) }))
    }

    /// What is written and the quote, apart. An edited quote no longer stands at the end as
    /// the core wrote it, and is then simply part of the text.
    static func split(_ body: String, quote: String) -> (typed: String, quote: String) {
        guard !quote.isEmpty, body.hasSuffix(quote) else { return (body, "") }
        var typed = body.dropLast(quote.count)
        for _ in 0..<2 where typed.last == "\n" { typed.removeLast() }
        return (String(typed), quote)
    }

    /// The two together again, the way the core puts them.
    static func join(_ typed: String, quote: String) -> String {
        quote.isEmpty ? typed : typed + "\n\n" + quote
    }

    /// The attribution line, and the quoted text without its "> ".
    private static func parts(_ plain: String) -> (attribution: String, text: String) {
        let lines = plain.split(separator: "\n", omittingEmptySubsequences: false)
        let start = lines.firstIndex { $0.hasPrefix(">") } ?? lines.endIndex
        let text = lines[start...].map { $0.hasPrefix("> ") ? $0.dropFirst(2) : $0.hasPrefix(">") ? $0.dropFirst() : $0 }
        return (lines[..<start].joined(separator: "\n"), text.joined(separator: "\n"))
    }

    /// The letter out of the core's `<div>attribution</div><blockquote …>letter</blockquote>`:
    /// the bar and the attribution are drawn by the app.
    private static func page(_ html: String) -> String {
        guard let open = html.range(of: "<blockquote type=\"cite\""),
              let start = html[open.upperBound...].firstIndex(of: ">"),
              let end = html.range(of: "</blockquote>", options: .backwards), end.lowerBound > start else { return html }
        return String(html[html.index(after: start)..<end.lowerBound])
    }
}
