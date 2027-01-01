import MapKit
import SwiftUI

/// The app that places open in: Apple Maps, unless the person chose another one that is on the device.
@MainActor
enum MapsApp: String, CaseIterable {
    case apple, google, waze, citymapper, organic, yandex

    static let key = "mapsApp"

    var title: String {
        switch self {
        case .apple: String(localized: "Apple Карты")
        case .google: "Google Maps"
        case .waze: "Waze"
        case .citymapper: "Citymapper"
        case .organic: "Organic Maps"
        case .yandex: "Yandex Maps"
        }
    }

    /// Each is also in `LSApplicationQueriesSchemes`: without that iOS does not say whether the app is there.
    private var scheme: String {
        switch self {
        case .apple: "maps"
        case .google: "comgooglemaps"
        case .waze: "waze"
        case .citymapper: "citymapper"
        case .organic: "om"
        case .yandex: "yandexmaps"
        }
    }

    private var isHere: Bool {
        #if os(iOS)
        self == .apple || URL(string: scheme + "://").map(UIApplication.shared.canOpenURL) == true
        #else
        // The Mac has none of the others as an app; Google's opens in the browser.
        self == .apple || self == .google
        #endif
    }

    static var installed: [MapsApp] { allCases.filter(\.isHere) }

    /// The one that was chosen, or Apple Maps when it is not on this device (any more).
    static var current: MapsApp {
        UserDefaults.standard.string(forKey: key).flatMap(MapsApp.init).flatMap { $0.isHere ? $0 : nil } ?? .apple
    }

    /// Looks for these words, near `spot` when that is known.
    func url(_ words: String, near spot: CLLocationCoordinate2D? = nil) -> URL? {
        let words = words.split(whereSeparator: \.isNewline).joined(separator: ", "), at = spot.map { "\($0.latitude),\($0.longitude)" }
        func link(_ base: String, _ items: [(String, String?)]) -> URL? {
            var parts = URLComponents(string: base)
            parts?.queryItems = items.compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
            // A plus sign in an address would be read as a space.
            let query = parts?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            parts?.percentEncodedQuery = query
            return parts?.url
        }
        switch self {
        case .apple: return link("https://maps.apple.com/", [("q", words), ("ll", at)])
        case .google:
            #if os(iOS)
            return link("comgooglemaps://", [("q", words), ("center", at)])
            #else
            return link("https://www.google.com/maps/search/", [("api", "1"), ("query", words)])
            #endif
        case .waze: return link("waze://", [("q", words), ("ll", at)])
        case .citymapper: return link("citymapper://directions", [("endcoord", at), ("endname", words), ("endaddress", words)])
        case .organic: return link("om://search", [("query", words), ("cll", at)])
        case .yandex: return link("yandexmaps://maps.yandex.ru/", [("text", words), ("ll", spot.map { "\($0.longitude),\($0.latitude)" })])
        }
    }

    static func open(_ words: String, near spot: CLLocationCoordinate2D? = nil) async {
        guard let url = current.url(words, near: spot) else { return }
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        await UIApplication.shared.open(url)
        #endif
    }
}
