import Foundation
import WebKit

/// Pictures from the web in a letter (only in one whose outside content the
/// person allowed), fetched by the app and kept on disk.
///
/// Before, each opening of a letter asked every site again: the letter came
/// together slowly, showed nothing without a network, and a tracking pixel
/// learned of every reading. Now their addresses are rewritten to `gm-img://`,
/// the web view asks the app for them (`WKURLSchemeHandler`), and the app answers
/// from its cache or fetches once and keeps it — without cookies, without a
/// referrer, whatever the site says about caching.
///
/// The cache is in Caches (not backed up; iOS may empty it when space runs low),
/// at most `diskCapacity`; URLCache throws out the oldest when it is full.
@MainActor
final class LetterImages: NSObject, WKURLSchemeHandler {
    static let shared = LetterImages()
    nonisolated static let scheme = "gm-img"

    nonisolated static let cache = URLCache(
        memoryCapacity: 16 << 20, diskCapacity: 300 << 20,
        directory: BadgeCache.folder("LetterImages"))

    nonisolated private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil   // the cache is ours, filled by hand below
        return URLSession(configuration: config)
    }()

    /// One picture is not allowed to be bigger than this.
    nonisolated private static let sizeLimit = 15 << 20

    private var running: [ObjectIdentifier: Task<Void, Never>] = [:]

    // MARK: Rewriting the letter

    /// The letter's https pictures (and CSS backgrounds and fonts) pointed at
    /// `gm-img://`. Links are left as they are: they open in the browser.
    nonisolated static func rewrite(_ html: String) -> String {
        var out = html
        // src="https://…", background=…, poster=…
        out = replace(#"(\s(?:src|background|poster)\s*=\s*["']?)\s*https://"#, in: out) { $0[1] + "\(scheme)://" }
        // url(https://…), url("https://…"), url(&quot;https://…) in CSS and style=""
        out = replace(#"(url\(\s*(?:["']|&quot;|&#39;)?)\s*https://"#, in: out) { $0[1] + "\(scheme)://" }
        // srcset="https://a 1x, https://b 2x": every address in the list.
        out = replace(#"(\ssrcset\s*=\s*)("[^"]*"|'[^']*')"#, in: out) {
            $0[1] + $0[2].replacingOccurrences(of: "https://", with: "\(scheme)://", options: .caseInsensitive)
        }
        return out
    }

    nonisolated private static func replace(_ pattern: String, in text: String, with make: ([String]) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        let ns = text as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let groups = (0..<m.numberOfRanges).map { i -> String in
                let r = m.range(at: i)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
            out += make(groups)
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    /// `gm-img://host/path?query` → `https://host/path?query`.
    nonisolated static func remote(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == scheme, parts.host?.isEmpty == false else { return nil }
        parts.scheme = "https"
        return parts.url
    }

    // MARK: Answering the web view

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        guard let asked = task.request.url, let remote = Self.remote(asked) else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        running[id] = Task { [weak self] in
            let result = await Self.load(remote)
            // Stopped meanwhile (the letter was closed): WebKit must not hear from it again.
            guard let self, self.running.removeValue(forKey: id) != nil else { return }
            switch result {
            case .some(let (mime, data)):
                task.didReceive(URLResponse(url: asked, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
                task.didReceive(data)
                task.didFinish()
            case .none:
                task.didFailWithError(URLError(.resourceUnavailable))
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        running.removeValue(forKey: ObjectIdentifier(task))?.cancel()
    }

    /// From the disk if it is there; else from the site, and then kept.
    nonisolated private static func load(_ url: URL) async -> (String?, Data)? {
        let key = URLRequest(url: url)
        if let kept = cache.cachedResponse(for: key) {
            return (kept.response.mimeType, kept.data)
        }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
        request.setValue("image/*,font/*;q=0.8,*/*;q=0.5", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count <= sizeLimit else { return nil }
        // Kept whatever the site's cache headers say: "no-store" is how a
        // tracking pixel asks to be fetched again on every reading.
        cache.storeCachedResponse(
            CachedURLResponse(response: response, data: data, userInfo: nil, storagePolicy: .allowed),
            for: key)
        return (response.mimeType, data)
    }
}
