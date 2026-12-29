import CryptoKit
import Foundation
import SwiftUI

/// A way to a ticket for a phone's wallet that a letter gives as a link, not as a file.
struct WalletLink: Hashable, Identifiable {
    enum Kind { case apple, google }
    var kind: Kind
    var url: URL
    var id: URL { url }
}

enum WalletLinks {
    /// The links to Wallet tickets in a letter, in their order. Nothing is fetched here: that happens when the person asks.
    static func find(html: String?, text: String?) -> [WalletLink] {
        var out: [WalletLink] = []
        func add(_ kind: WalletLink.Kind?, _ url: URL) {
            guard let kind, !out.contains(where: { $0.url == url }), out.filter({ $0.kind == kind }).count < 10 else { return }
            out.append(WalletLink(kind: kind, url: url))
        }
        if let html, !html.isEmpty, let re = try? NSRegularExpression(pattern: #"<a\b[^>]*?\bhref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))[^>]*>([\s\S]*?)</a>"#, options: .caseInsensitive) {
            var last = html.startIndex
            for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                guard let whole = Range(m.range, in: html), let words = Range(m.range(at: 4), in: html),
                      let href = Range(m.range(at: 1), in: html) ?? Range(m.range(at: 2), in: html) ?? Range(m.range(at: 3), in: html) else { continue }
                let before = html[last..<whole.lowerBound].suffix(1500)
                last = whole.upperBound
                guard let url = address(html[href]) else { continue }
                add(kind(url, words: label(html[words]), before: String(MailEvents.plain(html: String(before)).suffix(60))), url)
            }
        } else if let text {
            var above = ""
            for line in text.split(whereSeparator: \.isNewline) {
                var own = String(line)
                while let r = own.range(of: #"https://[^\s<>"')\]]+"#, options: .regularExpression) {
                    let words = own[..<r.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: " <(["))
                    if let url = address(own[r]) { add(kind(url, words: "", before: words.isEmpty ? above : words), url) }
                    own = String(own[r.upperBound...])
                }
                let rest = line.trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty { above = rest.contains("://") ? "" : String(rest.suffix(60)) }
            }
        }
        return out
    }

    private static func address(_ raw: some StringProtocol) -> URL? {
        let s = raw.replacingOccurrences(of: "&amp;", with: "&").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: s), url.host() != nil else { return nil }
        #if DEBUG && targetEnvironment(simulator)
        if UITest.server != nil, url.scheme == "http", url.host() == "127.0.0.1" { return url }
        #endif
        // Many shops count the presses through an address without a lock; the ticket itself is only fetched with one.
        return ["https", "http"].contains(url.scheme?.lowercased()) ? url : nil
    }

    /// The words of a link, and what its picture says: "Add to Apple Wallet" is mostly a picture.
    private static func label(_ inner: Substring) -> String {
        var out = MailEvents.plain(html: String(inner))
        if let re = try? NSRegularExpression(pattern: #"\b(alt|title|src)\s*=\s*["']([^"']{1,500})["']"#, options: .caseInsensitive) {
            let s = String(inner)
            for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
                guard let k = Range(m.range(at: 1), in: s), let v = Range(m.range(at: 2), in: s) else { continue }
                let value = s[k].lowercased() == "src" ? (URL(string: String(s[v]))?.lastPathComponent ?? "") : String(s[v])
                out += " " + value.replacingOccurrences(of: #"[_\-.+]+"#, with: " ", options: .regularExpression)
            }
        }
        return out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func kind(_ url: URL, words: String, before: String) -> WalletLink.Kind? {
        let host = (url.host() ?? "").lowercased(), path = url.path().lowercased()
        if path.hasSuffix(".pkpass") || path.hasSuffix(".pkpasses") { return .apple }
        if host == "pay.google.com" && path.contains("/save") || host == "wallet.google.com" && path.count > 1 { return .google }
        // Pages about the wallets and the apps themselves.
        if ["apple.com", "google.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return nil }
        // A sentence that only mentions a wallet is no button; one word ("here") takes its meaning from what stands before it.
        if let k = named(words) { return words.count <= 90 ? k : nil }
        guard words.count <= 40, words.isEmpty || before.trimmingCharacters(in: .whitespaces).hasSuffix(":")
                || LetterDays.has(words, #"^\W*(click |hier |bitte )*(here|hier|download|herunterladen|laden|open|öffnen|save|speichern|add|hinzufügen|link|ticket|get|ici|télécharger|ajouter|aquí|descargar|añadir|qui|scarica|aggiungi|здесь|скачать|добавить|открыть|тут|завантажити|додати|tutaj|pobierz|dodaj|hier|toevoegen|baixar|adicionar)"#) else { return nil }
        return named(before)
    }

    private static func named(_ s: String) -> WalletLink.Kind? {
        func has(_ p: String) -> Bool { s.range(of: p, options: [.regularExpression, .caseInsensitive]) != nil }
        // Paying, a card of a bank and the wallets of others are something else.
        if has(#"\bpay (with|by)|bezahl|zahl(en|ung)|оплат|\b(debit|credit|bank|kredit)\p{L}*[\s-]*(card|karte)|kreditkarte|банковск"#) { return nil }
        if has(#"samsung"#), !has(#"apple|google"#) { return nil }
        if has(#"apple\s*wallet|passbook|apple\s*pass\b"#) { return .apple }
        if has(#"google\s*(wallet|pay\b)|android\s*(wallet|pay\b)"#) { return .google }
        if has(#"\b(add|save|hinzufügen|speichern|ajouter|añadir|aggiungi|dodaj|toevoegen|adicionar)\b.{0,20}\bwallet\b|\bwallet\b.{0,20}\b(hinzufügen|speichern|legen)\b|(добав|сохран|додат).{0,20}wallet"#) { return .apple }
        return nil
    }

    // MARK: The ticket behind a link

    /// The ticket of a link pressed before, so the letter shows it when it is opened again.
    static func kept(_ url: URL) -> Data? { try? Data(contentsOf: file(url)) }

    private static func file(_ url: URL) -> URL {
        URL.cachesDirectory.appending(path: "wallet/" + SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined() + ".pkpass")
    }

    /// Fetches the ticket. Nil when the link leads to a page (a sign-in, a choice of phones) and not to a ticket.
    static func fetch(_ url: URL) async -> Data? {
        if let data = kept(url) { return data }
        var safe = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if url.scheme?.lowercased() == "http", url.host() != "127.0.0.1" { safe?.scheme = "https" }
        var request = URLRequest(url: safe?.url ?? url, timeoutInterval: 20)
        // Shops give each phone its own ticket.
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, answer) = try? await session.data(for: request), (answer as? HTTPURLResponse)?.statusCode == 200,
              !WalletTicket.read(data).isEmpty else { return nil }
        let to = file(url)
        try? FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: to, options: .atomic)
        return data
    }
}

/// "There is a ticket for Wallet behind a link": the buttons for it, drawn like the card of a ticket that came as a file.
struct WalletLinksCard<Close: View>: View {
    let links: [WalletLink]
    @ViewBuilder let close: () -> Close
    /// The tickets that were fetched, to be shown as such and handed to Wallet.
    let got: ([WalletTicket]) -> Void
    @State private var working = false
    @State private var opened: [WalletTicket]?
    @Environment(\.openURL) private var openURL

    private var apple: [URL] { links.filter { $0.kind == .apple }.map(\.url) }
    private var google: [URL] { links.filter { $0.kind == .google }.map(\.url) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "wallet.pass").font(.title2).foregroundStyle(.blue)
                Text("Билет для Wallet").font(.headline)
                Spacer(minLength: 0)
                close()
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons }
                VStack(alignment: .leading, spacing: 8) { buttons }
            }
        }
        .letterCard()
        .sheet(isPresented: Binding(get: { opened != nil }, set: { if !$0 { let t = opened ?? []; opened = nil; got(t) } })) {
            if let opened, let first = opened.first { TicketPage(tickets: opened, shown: first.id) }
        }
    }

    @ViewBuilder private var buttons: some View {
        if !apple.isEmpty {
            Button { Task { await show() } } label: {
                Label { WalletPresenter.isHere ? Text("Открыть в Wallet") : Text("Открыть билет") } icon: {
                    if working { ProgressView().controlSize(.small) } else { Image(systemName: WalletPresenter.isHere ? "wallet.pass" : "qrcode") }
                }
                .fixedSize()
            }
            .walletCapsule()
            .disabled(working)
        }
        if google.count == 1 {
            Button { openURL(google[0]) } label: { Label("Добавить в Google Wallet", systemImage: "arrow.up.right").fixedSize() }.walletCapsule()
        } else if google.count > 1 {
            Menu {
                ForEach(Array(google.enumerated()), id: \.element) { i, url in Button("Билет \(i + 1)") { openURL(url) } }
            } label: { Label("Добавить в Google Wallet", systemImage: "arrow.up.right").fixedSize() }.walletCapsule()
        }
    }

    private func show() async {
        Haptics.play(.selection)
        working = true
        var tickets: [WalletTicket] = []
        for url in apple { if let data = await WalletLinks.fetch(url) { tickets += WalletTicket.read(data) } }
        working = false
        // A page and no ticket: the browser can go on from there.
        guard !tickets.isEmpty else { if let first = apple.first { openURL(first) }; return }
        if WalletPresenter.show(tickets[0], of: tickets) { got(tickets); return }
        // The card of the tickets takes this one's place, so here the ticket is shown first and handed over after it.
        opened = tickets
    }
}
