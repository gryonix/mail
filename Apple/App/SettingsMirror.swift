#if os(iOS)
import Foundation

/// The page "Dynamic Island" of the settings has one plain value for each of its rows; the look of the island is kept as one
/// record. This carries a change over in either direction.
@MainActor
enum SettingsMirror {
    static let islandPrefix = "island."
    /// The values as they were when both sides last agreed.
    private static let agreedKey = "settingsMirror"
    private static var working = false

    /// At launch, at every return to the app, and when a setting changed.
    static func sync() {
        guard !working else { return }
        working = true
        defer { working = false }
        let d = UserDefaults.standard
        let agreed = (d.dictionary(forKey: agreedKey) ?? [:]).filter { $0.key.hasPrefix(islandPrefix) }
        var style = IslandStyle.current()
        let styleBefore = style

        // What the person changed on the page since; before the first agreement, all that is there.
        for (key, was) in values(style).merging(agreed, uniquingKeysWith: { $1 }) {
            guard let now = d.object(forKey: key), !same(now, was) else { continue }
            take(key, now, &style)
        }
        if style != styleBefore {
            style.save()
            LiveEvents.restyle()
        }

        // And what the app says, for the page to show.
        let all = values(style)
        for (key, value) in all where !same(d.object(forKey: key), value) { d.set(value, forKey: key) }
        if !(agreed as NSDictionary).isEqual(to: all) { d.set(all, forKey: agreedKey) }
    }

    private static func values(_ s: IslandStyle) -> [String: Any] {
        var out: [String: Any] = [:]
        for field in IslandStyle.Field.allCases { out[islandPrefix + "show." + field.rawValue] = !s.hidden.contains(field) }
        out[islandPrefix + "titleLines"] = String(s.titleLines)
        out[islandPrefix + "placeLines"] = String(s.placeLines)
        out[islandPrefix + "notesLines"] = String(s.notesLines)
        out[islandPrefix + "tint"] = s.tint.rawValue
        out[islandPrefix + "leading"] = s.leading.rawValue
        out[islandPrefix + "trailing"] = s.trailing.rawValue
        out[islandPrefix + "seconds"] = s.compactSeconds
        out[islandPrefix + "captions"] = s.captions
        out[islandPrefix + "progress"] = s.progress
        return out
    }

    private static func take(_ key: String, _ value: Any, _ s: inout IslandStyle) {
        let on = value as? Bool ?? false, text = value as? String ?? ""
        let name = String(key.dropFirst(islandPrefix.count))
        if name.hasPrefix("show."), let field = IslandStyle.Field(rawValue: String(name.dropFirst(5))) {
            if on { s.hidden.remove(field) } else { s.hidden.insert(field) }
            return
        }
        switch name {
        case "titleLines": s.titleLines = min(max(Int(text) ?? s.titleLines, 1), 4)
        case "placeLines": s.placeLines = min(max(Int(text) ?? s.placeLines, 1), 4)
        case "notesLines": s.notesLines = min(max(Int(text) ?? s.notesLines, 1), 8)
        case "tint": s.tint = .init(rawValue: text) ?? s.tint
        case "leading": s.leading = .init(rawValue: text) ?? s.leading
        case "trailing": s.trailing = .init(rawValue: text) ?? s.trailing
        case "seconds": s.compactSeconds = on
        case "captions": s.captions = on
        case "progress": s.progress = on
        default: break
        }
    }

    private static func same(_ a: Any?, _ b: Any?) -> Bool {
        guard let a = a as? NSObject, let b = b as? NSObject else { return a == nil && b == nil }
        return a.isEqual(b)
    }
}
#endif
