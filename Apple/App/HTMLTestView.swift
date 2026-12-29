import SwiftUI

#if DEBUG && os(iOS)

/// Developer check (launch with GM_HTML_TEST=1): the letter body in the same
/// arrangement as the real screen — header, then the page, one scroll for both.
struct HTMLTestView: View {
    @State private var height: CGFloat = 60
    /// GM_HTML_TRANSLATE=1: a pretend translation (capitals) coming in batch by batch.
    @State private var pairs: [String: String] = [:]
    @State private var translating = false

    /// GM_HTML_TEST=/path/to/page.html shows that page instead of the sample;
    /// GM_HTML_REMOTE=1 lets its pictures from the web load (through `LetterImages`).
    private var page: String {
        if let path = ProcessInfo.processInfo.environment["GM_HTML_TEST"], path.hasPrefix("/"),
           let text = try? String(contentsOfFile: path, encoding: .utf8) { return text }
        return html
    }

    private let html = """
    <table width="100%" cellpadding="0" cellspacing="0" style="background:#c8e07a"><tr><td align="center">
    <table width="600" cellpadding="0" cellspacing="0" style="background:#ffffff;margin:0 12px">
    <tr><td style="padding:20px"><h2>Elektronische Steuerbescheide ab 2027</h2>
    <p>Guten Tag, ab dem 1. Januar 2027 erhalten Sie bestimmte Steuerbescheide und andere Schreiben Ihres Finanzamts grundsätzlich über Ihr ELSTER-Nutzerkonto.</p>
    <p>Die elektronische Bekanntgabe wird künftig der Regelfall.</p>
    <p>Mit freundlichen Grüßen,<br>Ihre Finanzverwaltung</p></td></tr>
    <tr><td style="padding:0 20px;height:60px;font-size:11px">Kleingedrucktes in einer Zeile fester Höhe: Rechtliches, Anschrift, Telefon, Telefax, E-Mail und noch ein langer Satz, der umbrechen muss.</td></tr>
    <tr><td style="background:#055;color:#fff;padding:20px">Hilfe, FAQ · Kontakt · ELSTER</td></tr>
    </table></td></tr></table>
    """

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Header of the letter").font(.title2.bold()).padding(16)
                Divider()
                HTMLBodyView(html: page, showRemoteContent: ProcessInfo.processInfo.environment["GM_HTML_REMOTE"] != nil,
                             translations: pairs, translating: translating, height: $height)
                    .frame(height: max(height, 60))
                Text("height \(Int(height))").font(.caption).padding(8)
            }
        }
        .task {
            guard ProcessInfo.processInfo.environment["GM_HTML_TRANSLATE"] != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            translating = true
            for unit in HTMLText.units(HTMLText.split(page).nodes) {
                try? await Task.sleep(for: .seconds(0.3))
                switch unit {
                case .text(let t): pairs[t] = t.uppercased()
                // A sentence of several nodes: its words between angle marks, to tell it from the rest.
                case .phrase(let p): for (key, node) in zip(p.keys, p.nodes) { pairs[key] = (node.spaced ? " " : "") + "‹\(node.text.uppercased())›" }
                }
            }
            try? await Task.sleep(for: .seconds(0.5))
            translating = false
        }
    }
}
#endif

/// The app's root; in a debug build on iPhone, GM_HTML_TEST swaps in the page check.
struct RootOrTest: View {
    var body: some View {
        #if DEBUG && os(iOS)
        if AnswerCheck.wanted {
            AnswerCheckView()
        } else if LetterSizeCheck.path != nil {
            LetterSizeCheck()
        } else if ProcessInfo.processInfo.environment["GM_ADD_TEST"] != nil {
            AddAccountSheet()
        } else if ProcessInfo.processInfo.environment["GM_LOGO_TEST"] != nil {
            LogoTestView()
        } else if ProcessInfo.processInfo.environment["GM_LIST_TEST"] != nil {
            ListScrollTestView()
        } else if ProcessInfo.processInfo.environment["GM_EVENT_TEST"] != nil {
            EventCardsTestView()
        } else if TicketTestView.path != nil {
            TicketTestView()
        } else if UserDefaults.standard.string(forKey: "debugEventImport") != nil || UserDefaults.standard.string(forKey: "debugDictation") != nil {
            EventImportTestView()
        } else if ProcessInfo.processInfo.environment["GM_AI_TEST"] != nil {
            IntelligenceTestView()
        } else if ProcessInfo.processInfo.environment["GM_TEXT_TEST"] == "live" {
            LanguagesTestView()
        } else if ProcessInfo.processInfo.environment["GM_TEXT_TEST"] != nil {
            TextLetterTestView()
        } else if ProcessInfo.processInfo.environment["GM_HTML_TEST"] != nil {
            HTMLTestView()
        } else if ProcessInfo.processInfo.environment["GM_COMPOSE_TEST"] != nil {
            ComposeTestView()
        } else {
            RootView()
        }
        #else
        RootView()
        #endif
    }
}

#if DEBUG && os(iOS)
/// Developer check (GM_LOGO_TEST=1): badges for a few senders, organisations and a person.
struct LogoTestView: View {
    private let addresses = [
        "no-reply@amazon.de", "noreply@steampowered.com", "account-security-noreply@accountprotection.microsoft.com",
        "info@ionos.de", "newsletter@uni.example", "portal@elster.de", "kontakt@aok.de", "friend@gmail.com",
        "support@github.com", "noreply@apple.com", "hello@notion.so", "team@no-such-company-xyz.invalid",
    ]
    var body: some View {
        List(addresses, id: \.self) { a in
            HStack(spacing: 12) {
                AvatarCircle(address: a, name: a, diameter: 56)
                Text(a).font(.footnote)
            }
        }
    }
}
#endif

#if DEBUG && os(iOS)
/// Developer check (GM_EVENT_TEST=1): the card for an event found in the words of a letter.
struct EventCardsTestView: View {
    @State private var store = MailStore()
    private func header(_ n: UInt32, _ subject: String) -> MessageHeader {
        MessageHeader(accountId: "t", mailbox: "INBOX", uid: n, subject: subject, fromName: "Anna", fromAddr: "a@example.com",
                      toAddrs: "me@example.com", ccAddrs: "", replyTo: "", messageId: "", inReplyTo: "", references: "",
                      dateUnix: Int64(Date().timeIntervalSince1970), seen: true, flagged: false, hasAttachments: false,
                      preview: "", size: 0)
    }
    private func letter(_ text: String) -> MessageBody { MessageBody(uid: 1, html: nil, text: text, attachments: []) }
    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                MailEventCards(message: header(1, "Re: Dinner"), letter: letter("Let's meet on 20 December 2026 at 19:30 at Hauptstrasse 5, 10115 Berlin."))
                MailEventCards(message: header(2, "Встреча"), letter: letter("Давайте встретимся 22 декабря 2026 в 15:00."))
                MailEventCards(message: header(3, "Nothing"), letter: letter("No dates here at all."))
            }
            .padding()
        }
        .environment(store)
    }
}
#endif

#if DEBUG && os(iOS)
/// Developer check (GM_TEXT_TEST=1): a plain-text letter whose pretend translation comes in paragraph by paragraph.
struct TextLetterTestView: View {
    @State private var translation = MessageTranslation()
    private let letter = """
    Guten Tag Frau Meyer,

    vielen Dank für Ihre Nachricht vom Montag. Wir haben Ihre Unterlagen geprüft und freuen uns, Ihnen mitteilen zu können, dass alles vollständig ist.

    > Sehr geehrte Damen und Herren, anbei sende ich Ihnen die gewünschten Dokumente für die Anmeldung.

    Der nächste Schritt ist ein kurzes Gespräch. Bitte nennen Sie uns zwei Termine in der kommenden Woche, die Ihnen passen.

    Mit freundlichen Grüßen
    Ihr Kundenservice
    """

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Header of the letter").font(.title2.bold()).padding(16)
                Divider()
                TranslatedLetterText(translation: translation)
                Text(translation.showing ? "showing \(Int(translation.progress * 100))%" : "original").font(.caption).padding(8)
            }
        }
        .task { await translation.simulateText(letter) }
    }
}
#endif

#if DEBUG
/// Developer check (GM_TEXT_TEST=live): the real translation strip over a made-up letter, and rows whose
/// menu has the one-letter summary, with the lines of the list switched off.
struct LanguagesTestView: View {
    @Environment(MailStore.self) private var store
    @State private var translation = MessageTranslation()
    private static let letter = """
    Guten Tag Frau Meyer,

    vielen Dank für Ihre Nachricht vom Montag. Wir haben Ihre Unterlagen geprüft und alles ist vollständig.

    Der nächste Schritt ist ein kurzes Gespräch. Bitte nennen Sie uns bis Freitag zwei Termine, die Ihnen passen.

    Mit freundlichen Grüßen
    Ihr Kundenservice
    """

    private static func header(_ uid: UInt32, _ subject: String, _ preview: String) -> MessageHeader {
        MessageHeader(accountId: "made-up", mailbox: "INBOX", uid: uid, subject: subject, fromName: "Kundenservice", fromAddr: "service@example.com",
                      toAddrs: "", ccAddrs: "", replyTo: "", messageId: "m\(uid)@example.com", inReplyTo: "", references: "",
                      dateUnix: 1_798_000_000, seen: true, flagged: false, hasAttachments: false, preview: preview, size: 0)
    }

    var body: some View {
        let one = Self.header(1, "Ihre Unterlagen", Self.letter)
        let short = Self.header(2, "Hi", "Ok")
        NavigationStack {
            List {
                MessageRow(message: one).contextMenu { GistMenuButton(message: one) }
                MessageRow(message: short).contextMenu { GistMenuButton(message: short) }
                ThreadRow(thread: MessageThread(id: "t", subject: one.subject, participants: ["Kundenservice"], count: 2, unread: 0, flagged: false, hasAttachments: false, dateUnix: one.dateUnix, preview: one.preview, messages: [one, short]), isExpanded: false) {}
                Section {
                    TranslationBanner(message: one, translation: translation)
                    TranslatedLetterText(translation: translation)
                }
                NavigationLink("AI") { AISettingsView() }
                if let error = store.lastError { Text(error).foregroundStyle(.red) }
            }
        }
        .task { await translation.prepare(store: store, message: one, body: nil, text: Self.letter) }
    }
}
#endif

#if DEBUG
/// Developer check (GM_COMPOSE_TEST=html, page, signed, text, new, replies, long or longnew): the composer over a made-up long letter,
/// filled in the way the core fills in an answer. The caption shows what would be sent.
struct ComposeTestView: View {
    @Environment(MailStore.self) private var store
    @State private var open = true

    private static let lines = (1...40).map { $0 % 4 == 0 ? "" : "Line \($0) of a made-up letter, long enough to wrap on a phone." }

    /// What the offered answers are written to, and the person's own example, for "replies".
    static let letter = "Hallo Daniel,\n\nwir planen für nächsten Donnerstag einen Spieleabend. Hättest du Interesse und Zeit, beim Aufbau zu helfen?\n\nViele Grüße\nMax"
    static let example = "Sehr geehrter Herr Schneider,\n\nvielen Dank für Ihre Nachricht. Den Termin nehme ich gerne wahr.\n\nMit freundlichen Grüßen\nDaniel"

    static var draft: OutgoingMessage {
        // GM_COMPOSE_TEST=long: an answer of many lines over the letter, to scroll with the keyboard up.
        let long = ProcessInfo.processInfo.environment["GM_COMPOSE_TEST"]?.hasPrefix("long") == true
        let kind = ProcessInfo.processInfo.environment["GM_COMPOSE_TEST"] ?? "text"
        let said = "On 22.12.2026, 10:15, Anna Example <anna@example.com> wrote:"
        let quote = said + "\n" + Self.lines.map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
        let html = "<div>\(said.replacingOccurrences(of: "<", with: "&lt;"))</div><blockquote type=\"cite\" style=\"margin:0 0 0 .8ex;border-left:2px solid #ccc;padding-left:1ex\"><h2>Project</h2>"
            + Self.lines.filter { !$0.isEmpty }.map { "<p>\($0)</p>" }.joined() + "</blockquote>"
        let new = kind == "new" || kind == "longnew"
        return OutgoingMessage(
            to: new ? [] : ["anna@example.com"], cc: [], bcc: [], subject: new ? "" : "Re: Project",
            bodyText: new && !long ? "" : (long ? (1...45).map { "Answer line \($0)" }.joined(separator: "\n") : kind == "signed" ? "\n\nBest regards\nDaniel" : "") + (new ? "" : "\n\n" + quote), attachments: [], inReplyTo: new ? "" : "m1@example.com", references: "",
            quotePlain: new ? "" : quote, quotedHtml: kind == "html" || kind == "signed" || kind == "long" ? html : kind == "page" ? html.replacingOccurrences(of: "<h2>", with: "<h2 style=\"color:#c00\">") : "", linkCardsHtml: "")
    }

    var body: some View {
        VStack {
            Button("Open") { open = true }
            Text(store.minimized.last?.message.bodyText ?? "—").font(.caption).lineLimit(12)
            Button("Reopen") { if let last = store.minimized.last { store.composing = ComposeRequest(message: last.message, restored: true) } }
        }
        .sheet(isPresented: $open) { ComposeSheet(draft: Self.draft) }
        .sheet(item: Bindable(store).composing) { ComposeSheet(draft: $0.message, original: $0.original, restored: $0.restored) }
    }
}
#endif
