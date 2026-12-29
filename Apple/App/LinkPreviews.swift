import Foundation

/// Small cards for the links in an outgoing message: the page's title and the
/// site, so the other side sees what the link is before opening it. Each link is
/// fetched once, over HTTPS only, with a short timeout and a size cap; a page
/// that does not answer simply gets no card.
enum LinkPreviews {
    static func cards(for text: String, limit: Int = 3) async -> String {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(text.startIndex..., in: text)
        var seen = Set<URL>()
        let links = (detector?.matches(in: text, range: range) ?? [])
            .compactMap { $0.url }
            .filter { $0.scheme == "https" && seen.insert($0).inserted }
            .prefix(limit)
        var cards: [String] = []
        for url in links {
            guard let title = await title(of: url) else { continue }
            cards.append(card(title: title, url: url))
        }
        return cards.joined()
    }

    private static func title(of url: URL) async -> String? {
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("bytes=0-200000", forHTTPHeaderField: "Range")
        request.setValue("Mozilla/5.0 (compatible; gryonixMail link preview)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession(configuration: .ephemeral).data(for: request),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false,
              let html = String(data: data.prefix(200_000), encoding: .utf8) ?? String(data: data.prefix(200_000), encoding: .isoLatin1)
        else { return nil }
        return extract(from: html)
    }

    /// `og:title` if the page has one, else `<title>`.
    static func extract(from html: String) -> String? {
        func first(_ pattern: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: html) else { return nil }
            return String(html[r])
        }
        let raw = first(#"<meta[^>]+property=["']og:title["'][^>]+content=["']([^"']+)["']"#)
            ?? first(#"<meta[^>]+content=["']([^"']+)["'][^>]+property=["']og:title["']"#)
            ?? first(#"<title[^>]*>(.*?)</title>"#)
        guard let raw else { return nil }
        let clean = unescape(raw).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return clean.isEmpty ? nil : String(clean.prefix(160))
    }

    private static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func card(title: String, url: URL) -> String {
        let host = escape(url.host ?? "")
        return "<table style=\"border:1px solid #d0d0d0;border-radius:10px;margin:8px 0;max-width:420px\"><tr><td style=\"padding:10px 12px\">"
            + "<a href=\"\(escape(url.absoluteString))\" style=\"text-decoration:none;color:inherit\">"
            + "<b>\(escape(title))</b><br><span style=\"color:#8a8a8e;font-size:12px\">\(host)</span></a></td></tr></table>"
    }
}
