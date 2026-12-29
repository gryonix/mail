import SwiftUI
import ImageIO
import UniformTypeIdentifiers

/// A company's logo for the round badge in the list ("this is Microsoft", "this
/// is Steam"), the way a mail client shows it when the sender is an organisation
/// rather than a person. Companies do not send their logo along with their mail,
/// so it is taken from their own website: the page's `apple-touch-icon` (the
/// picture a site offers for a home-screen shortcut), or else its favicon.
///
/// What this costs in privacy, plainly: the app asks the sender's *own* site for
/// one small picture — the same for everyone, not tied to a letter or a reader —
/// so that site can see that this IP address asked for its icon. Nothing goes to
/// anyone else. It is a switch in Settings → Message List ("Логотипы компаний").
@MainActor @Observable
final class BrandLogos {
    static let shared = BrandLogos()

    struct Logo { let data: Data; let transparent: Bool }
    /// A logo ready to draw: decoded once, not on every draw of its row.
    struct Badge { let image: Image; let transparent: Bool }

    // As with the contact photos: tables are not observed, `ticks` are.
    @ObservationIgnored private var cache: [String: Badge?] = [:]
    @ObservationIgnored private var asking = Set<String>()
    @ObservationIgnored private var arrived = Set<String>()
    @ObservationIgnored private let ticks = AnswerTicks()
    /// What the disk cache holds, listed once per launch instead of three file
    /// checks per company.
    @ObservationIgnored private lazy var onDisk: [String: Date] = BadgeCache.listing(of: BrandFetcher.dir)

    init() { BadgeCache.prune(BrandFetcher.dir, olderThanDays: 90) }

    /// The logo for the sender's address, if the site has one. Known this launch
    /// or kept on disk: at once — an old one too, while a fresh one is fetched
    /// behind it. Never seen: nil, and the badge repaints when the logo arrives.
    func logo(forAddress address: String) -> Badge? {
        guard Prefs.showBrandLogos, let root = BrandDomain.root(ofAddress: address) else { return nil }
        ticks.watch(root)
        if let known = cache[root] { return known }
        var stale = true
        for (suffix, transparent) in [("png", false), ("t.png", true)] {
            if let date = onDisk["\(root).\(suffix)"],
               let data = try? Data(contentsOf: BrandFetcher.file(root, suffix)) {
                cache[root] = .some(BadgeCache.image(data).map { Badge(image: $0, transparent: transparent) })
                stale = Date().timeIntervalSince(date) > BrandFetcher.logoDays * 86_400
                break
            }
        }
        if cache[root] == nil, let date = onDisk["\(root).none"] {
            cache[root] = .some(nil)
            stale = Date().timeIntervalSince(date) > BrandFetcher.noneDays * 86_400
        }
        if stale, asking.insert(root).inserted {
            Task { await load(root) }
        }
        return cache[root] ?? nil
    }

    private func load(_ root: String) async {
        let had = cache[root] ?? nil
        let found = await BrandFetcher.shared.fetchAndKeep(root, keepingOld: had != nil)
        // No answer (offline, the site down) does not take away a logo already shown.
        if found == nil && had != nil { return }
        cache[root] = .some(found.flatMap { logo in BadgeCache.image(logo.data).map { Badge(image: $0, transparent: logo.transparent) } })
        if arrived.isEmpty {
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                let roots = arrived
                arrived = []
                roots.forEach(ticks.changed)
            }
        }
        arrived.insert(root)
    }
}

// MARK: - Which site

enum BrandDomain {
    /// Addresses at these are people, not organisations: the provider's logo on a
    /// friend's badge would be wrong.
    static let personalProviders: Set<String> = [
        "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "msn.com", "icloud.com",
        "me.com", "mac.com", "yahoo.com", "ymail.com", "aol.com", "proton.me", "protonmail.com", "pm.me",
        "mail.com", "zoho.com", "fastmail.com", "fastmail.fm", "posteo.de", "mailbox.org", "gmx.de",
        "gmx.net", "gmx.com", "gmx.at", "gmx.ch", "web.de", "t-online.de", "freenet.de", "arcor.de",
        "mail.ru", "inbox.ru", "list.ru", "bk.ru", "yandex.ru", "yandex.com", "ya.ru", "rambler.ru",
        "ukr.net", "i.ua", "meta.ua", "qq.com", "163.com", "126.com", "naver.com", "daum.net",
        "hotmail.de", "hotmail.fr", "hotmail.co.uk", "live.de", "outlook.de", "yahoo.de", "yahoo.fr",
        "yahoo.co.uk", "yahoo.it", "yahoo.es", "libero.it", "orange.fr", "wanadoo.fr", "laposte.net",
        "free.fr", "sfr.fr", "btinternet.com", "virginmedia.com", "comcast.net", "att.net", "verizon.net",
    ]

    /// Two-label endings where the name sits one label further left.
    private static let secondLevel: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk", "com.au", "net.au", "org.au", "co.nz", "co.jp", "ne.jp",
        "co.kr", "com.br", "com.mx", "com.ar", "com.tr", "com.cn", "com.hk", "com.sg", "com.ua", "co.za",
        "co.in", "co.il", "com.pl", "com.ru",
    ]

    /// `no-reply@accounts.steampowered.com` → `steampowered.com`; nil for a person's
    /// mail provider or something that is not an address.
    static func root(ofAddress address: String) -> String? {
        guard let at = address.lastIndex(of: "@") else { return nil }
        let host = address[address.index(after: at)...].lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .>"))
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty }) else { return nil }
        let tail2 = labels.suffix(2).joined(separator: ".")
        let root = (secondLevel.contains(tail2) && labels.count >= 3) ? labels.suffix(3).joined(separator: ".") : tail2
        if personalProviders.contains(root) || personalProviders.contains(host) { return nil }
        // Only plain host names go into a URL.
        guard root.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
        return root
    }
}

// MARK: - Fetching

actor BrandFetcher {
    static let shared = BrandFetcher()

    private var running = 0
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 20
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    static let dir = BadgeCache.folder("BrandLogos")
    /// A logo is fetched again after a month; "this site has none" after a week.
    static let logoDays = 30.0
    static let noneDays = 7.0

    /// Asks the site and keeps the answer on disk. With `keepingOld`, a failed
    /// attempt leaves the old logo's file alone, to be tried again next launch.
    func fetchAndKeep(_ root: String, keepingOld: Bool) async -> BrandLogos.Logo? {
        // A few at a time: a list opens with dozens of senders.
        while running >= 3 { try? await Task.sleep(for: .milliseconds(150)) }
        running += 1
        defer { running -= 1 }
        let found = await fetch(root)
        if found != nil || !keepingOld { Self.write(root, found) }
        return found
    }

    static func file(_ root: String, _ suffix: String) -> URL { dir.appendingPathComponent("\(root).\(suffix)") }

    private static func write(_ root: String, _ logo: BrandLogos.Logo?) {
        for s in ["png", "t.png", "none"] { try? FileManager.default.removeItem(at: file(root, s)) }
        if let logo {
            try? logo.data.write(to: file(root, logo.transparent ? "t.png" : "png"), options: .atomic)
        } else {
            try? Data().write(to: file(root, "none"))
        }
    }

    // MARK: Network

    private func fetch(_ root: String) async -> BrandLogos.Logo? {
        var candidates: [URL] = []
        for host in [root, "www." + root] {
            guard let home = URL(string: "https://\(host)/"),
                  let (html, finalURL) = await text(home) else { continue }
            candidates = Self.iconLinks(in: html, base: finalURL)
            candidates.append(URL(string: "/apple-touch-icon.png", relativeTo: finalURL)!.absoluteURL)
            candidates.append(URL(string: "/favicon.ico", relativeTo: finalURL)!.absoluteURL)
            break
        }
        if candidates.isEmpty, let base = URL(string: "https://\(root)/") {
            candidates = [URL(string: "/apple-touch-icon.png", relativeTo: base)!.absoluteURL,
                          URL(string: "/favicon.ico", relativeTo: base)!.absoluteURL]
        }
        for url in candidates.prefix(5) {
            if let data = await bytes(url, limit: 600_000), let logo = Self.normalized(data) { return logo }
        }
        return nil
    }

    private func request(_ url: URL, accept: String) -> URLRequest? {
        guard url.scheme == "https" else { return nil }
        var r = URLRequest(url: url)
        // Sites that serve icons often refuse requests that do not look like a browser.
        r.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        r.setValue(accept, forHTTPHeaderField: "Accept")
        return r
    }

    private func text(_ url: URL) async -> (String, URL)? {
        guard let r = request(url, accept: "text/html"),
              let (data, resp) = try? await session.data(for: r),
              let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        // Only the top of the page matters; the icon links are in the head.
        let head = data.prefix(300_000)
        let s = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) ?? ""
        return (s, http.url ?? url)
    }

    private func bytes(_ url: URL, limit: Int) async -> Data? {
        guard let r = request(url, accept: "image/png,image/*;q=0.8"),
              let (data, resp) = try? await session.data(for: r),
              let http = resp as? HTTPURLResponse, http.statusCode == 200, data.count <= limit, !data.isEmpty else { return nil }
        return data
    }

    // MARK: Reading the page

    /// The icon links of a page, best first: the big home-screen icons, then the
    /// largest ordinary icon. Vector icons are left out (the system cannot draw them
    /// here) and so is anything that is not https.
    static func iconLinks(in html: String, base: URL) -> [URL] {
        let head = html.range(of: "</head>", options: .caseInsensitive).map { String(html[..<$0.lowerBound]) } ?? html
        guard let tags = try? NSRegularExpression(pattern: "<link\\b[^>]*>", options: [.caseInsensitive]) else { return [] }
        var scored: [(Int, URL)] = []
        for m in tags.matches(in: head, range: NSRange(head.startIndex..., in: head)) {
            let tag = String(head[Range(m.range, in: head)!])
            let rel = attribute("rel", in: tag)?.lowercased() ?? ""
            guard rel.contains("icon"), !rel.contains("mask"),
                  let href = attribute("href", in: tag),
                  let url = URL(string: href.replacingOccurrences(of: "&amp;", with: "&"), relativeTo: base)?.absoluteURL,
                  url.scheme == "https" else { continue }
            let type = attribute("type", in: tag)?.lowercased() ?? ""
            if url.path.lowercased().hasSuffix(".svg") || type.contains("svg") { continue }
            let size = (attribute("sizes", in: tag) ?? "").split(separator: " ")
                .compactMap { $0.lowercased().split(separator: "x").first.flatMap { Int($0) } }.max() ?? 0
            let apple = rel.contains("apple-touch-icon")
            scored.append(((apple ? 10_000 : 0) + (size > 0 ? size : 32), url))
        }
        return scored.sorted { $0.0 > $1.0 }.map(\.1)
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = "\\b\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = re.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) else { return nil }
        for i in 1...3 {
            if let r = Range(m.range(at: i), in: tag) { return String(tag[r]) }
        }
        return nil
    }

    // MARK: Picture

    /// A decodable picture, shrunk to badge size (nothing smaller than 32 px is kept:
    /// a 16 px favicon blown up is worse than the initials).
    static func normalized(_ data: Data) -> BrandLogos.Logo? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 160,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              image.width >= 32, image.height >= 32 else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        let opaque: Bool
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: opaque = true
        default: opaque = false
        }
        return BrandLogos.Logo(data: out as Data, transparent: !opaque)
    }
}
