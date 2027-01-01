#if GM_OPEN
import Foundation
import NaturalLanguage

/// Google's translator, only when the person chose it. Google gets the sentences and sees the address they come from;
/// that cannot be helped. What can: no account, no cookies, nothing that ties one request to the next; names, addresses,
/// links and long numbers stay here and a number goes in their place; the sentences are mixed up and sent in small parts.
enum GoogleTranslator {
    static func translate(_ items: [LetterTranslator.Item], from source: String, to target: String) async -> [[String]?] {
        var out = [[String]?](repeating: nil, count: items.count)
        let masked = items.map { Personal.mask($0, code: source) }
        var parts: [[Int]] = [], size = 0
        // What is nothing but a name or a number does not go at all.
        let empty = Set(items.indices.filter { i in
            !HTMLText.hasWords(masked[i].item.nodes.map(\.text).joined(separator: " ").replacingOccurrences(of: #"\[\[\d+\]\]"#, with: "", options: .regularExpression))
        })
        for i in empty { out[i] = items[i].nodes.enumerated().map { k, node in (k > 0 && node.spaced ? " " : "") + node.text } }
        for i in items.indices.shuffled() where !empty.contains(i) {
            if parts.isEmpty || parts[parts.count - 1].count >= 4 || size + items[i].count > 1500 { parts.append([]); size = 0 }
            parts[parts.count - 1].append(i)
            size += items[i].count
        }
        await withTaskGroup(of: ([Int], [String])?.self) { group in
            for part in parts {
                group.addTask { await ask(part.map { LetterTranslator.Marked.html(masked[$0].item) }, source, target).map { (part, $0) } }
            }
            for await done in group {
                guard let (part, answers) = done else { continue }
                for (i, answer) in zip(part, answers) {
                    out[i] = LetterTranslator.Marked.words(answer, of: items[i]).flatMap { Personal.unmask($0, masked[i].hidden) }
                }
            }
        }
        return out
    }

    private static func ask(_ texts: [String], _ source: String, _ target: String) async -> [String]? {
        var url = URLComponents(string: "https://translate.googleapis.com/translate_a/t")!
        func code(_ c: String) -> String { c.isEmpty ? "auto" : c.hasPrefix("zh") ? "zh-CN" : c.hasPrefix("pt") ? c : String(c.prefix(2)) }
        url.queryItems = [.init(name: "client", value: "gtx"), .init(name: "sl", value: code(source)), .init(name: "tl", value: code(target)), .init(name: "format", value: "html")]
        var request = URLRequest(url: url.url!, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        // Not the app's name, nor the languages of the device.
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        request.httpBody = Data(texts.map { "q=" + ($0.addingPercentEncoding(withAllowedCharacters: safe) ?? "") }.joined(separator: "&").utf8)
        // A session of its own for every request: no cookies, no cache, a new connection.
        let settings = URLSessionConfiguration.ephemeral
        settings.httpCookieStorage = nil
        settings.httpShouldSetCookies = false
        settings.urlCache = nil
        let session = URLSession(configuration: settings)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, answer) = try? await session.data(for: request), (answer as? HTTPURLResponse)?.statusCode == 200,
              let lines = try? JSONSerialization.jsonObject(with: data) as? [String], lines.count == texts.count else { return nil }
        return lines
    }
}
#endif
