import Foundation

/// "Protect Mail Activity", as far as a client without a proxy can: tracking
/// pixels are removed before the page is drawn, tracking parameters are cut from
/// links, and nothing is fetched with a referrer. What it cannot do is hide the
/// reader's IP address from a server that an allowed image is loaded from — that
/// takes a proxy in between, and this app has none; images stay blocked by
/// default for exactly that reason.
enum MailPrivacy {
    /// Address fragments that mark an image as an "opened" beacon.
    static let beaconPatterns = [
        "/track/open", "/open.gif", "/open?", "/o.gif", "/wf/open", "/e/o/", "/pixel", "pixel.gif", "pixel.png",
        "/beacon", "/trk?", "emltrk", "mailtrack", "/track.gif", "/tracking/", "/impression", "list-manage.com/track",
        "mandrillapp.com/track", "sendgrid.net/wf/open", "hubspotemail", "t.sidekickopen", "ct.sendgrid", "/ss/o",
        "click.", "email.mg.", "/wf/click",
    ]

    /// Query parameters that only exist to say who clicked.
    static let trackingParameters: Set<String> = [
        "fbclid", "gclid", "gclsrc", "dclid", "msclkid", "yclid", "igshid", "mc_eid", "mc_cid", "_hsenc", "_hsmi",
        "vero_id", "vero_conv", "oly_enc_id", "oly_anon_id", "mkt_tok", "ck_subscriber_id", "s_cid", "trk",
        "trkid", "trkcampaign", "sc_cid", "rb_clickid", "wickedid", "twclid", "ttclid",
    ]

    static func clean(_ html: String) -> String {
        removeBeacons(from: cleanLinks(in: html))
    }

    // MARK: Pixels

    private static let imageTag = try? NSRegularExpression(pattern: #"<img\b[^>]*>"#, options: [.caseInsensitive])
    private static let hrefAttribute = try? NSRegularExpression(pattern: #"href=(["'])(.*?)\1"#, options: [.caseInsensitive, .dotMatchesLineSeparators])

    static func removeBeacons(from html: String) -> String {
        guard let regex = imageTag else { return html }
        var result = html
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            if isBeacon(String(result[range])) { result.removeSubrange(range) }
        }
        return result
    }

    static func isBeacon(_ tag: String) -> Bool {
        let lower = tag.lowercased()
        if beaconPatterns.contains(where: { lower.contains($0) }) { return true }
        func number(_ attribute: String) -> Int? {
            guard let r = lower.range(of: attribute + #"=""#) ?? lower.range(of: attribute + "='") ?? lower.range(of: attribute + "=") else { return nil }
            let digits = lower[r.upperBound...].prefix { $0.isNumber }
            return Int(digits)
        }
        if let w = number("width"), let h = number("height"), w <= 2, h <= 2 { return true }
        if lower.contains("width:1px") || lower.contains("width: 1px") || lower.contains("height:1px") || lower.contains("height: 1px") { return true }
        if lower.contains("display:none") || lower.contains("display: none") { return lower.contains("src=") }
        return false
    }

    // MARK: Links

    static func cleanLinks(in html: String) -> String {
        guard let regex = hrefAttribute else { return html }
        var result = html
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).reversed() {
            guard match.numberOfRanges >= 3, let whole = Range(match.range, in: result),
                  let quote = Range(match.range(at: 1), in: result), let value = Range(match.range(at: 2), in: result) else { continue }
            let cleaned = stripTracking(String(result[value]))
            result.replaceSubrange(whole, with: "href=\(result[quote])\(cleaned)\(result[quote])")
        }
        return result
    }

    static func stripTracking(_ href: String) -> String {
        let decoded = href.replacingOccurrences(of: "&amp;", with: "&")
        guard decoded.hasPrefix("http"), var parts = URLComponents(string: decoded), let items = parts.queryItems, !items.isEmpty else { return href }
        let kept = items.filter { item in
            let name = item.name.lowercased()
            return !(name.hasPrefix("utm_") || trackingParameters.contains(name))
        }
        guard kept.count != items.count else { return href }
        parts.queryItems = kept.isEmpty ? nil : kept
        return (parts.string ?? decoded).replacingOccurrences(of: "&", with: "&amp;")
    }
}
