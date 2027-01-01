import CoreLocation
import MapKit
import SwiftUI

/// The places a reminder offers before any search, as Apple's Reminders does: where the device is now,
/// Home and Work. Home and Work are addresses the person gives once (in the iOS Settings app, or the
/// first time they are chosen); where they lie is looked up in Apple Maps and kept.
enum SavedPlace: String, CaseIterable, Identifiable {
    case current, home, work
    var id: String { rawValue }

    var title: String {
        switch self {
        case .current: String(localized: "Текущее место")
        case .home: String(localized: "Дом")
        case .work: String(localized: "Работа")
        }
    }

    var symbol: String {
        switch self {
        case .current: "location.fill"
        case .home: "house.fill"
        case .work: "building.2.fill"
        }
    }

    /// The address the person gave (Home and Work); the Settings app writes the same key.
    var addressKey: String { self == .home ? "placeHomeAddress" : "placeWorkAddress" }

    var address: String {
        guard self != .current else { return "" }
        return UserDefaults.standard.string(forKey: addressKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    var isSet: Bool { self == .current || !address.isEmpty }

    /// Keep a place found in Maps as this one: its address, and where it lies.
    func remember(title: String, address: String, at: CLLocationCoordinate2D) {
        guard self != .current else { return }
        let d = UserDefaults.standard
        let text = address.isEmpty ? title : address
        d.set(text, forKey: addressKey)
        d.set([at.latitude, at.longitude], forKey: addressKey + ".at")
        d.set(text, forKey: addressKey + ".for")
    }

    /// The place, ready for a reminder; nil when it is not set or could not be found.
    func resolve(leaving: Bool) async -> ReminderPlace? {
        switch self {
        case .current:
            guard let at = await CurrentLocation.once() else { return nil }
            // The banner says where it was, not "current location".
            let address = (await MKMapItem.address(of: at) ?? "").split(whereSeparator: \.isNewline).joined(separator: ", ")
            return ReminderPlace(title: address.isEmpty ? title : address, latitude: at.latitude, longitude: at.longitude, leaving: leaving)
        case .home, .work:
            let address = self.address
            guard !address.isEmpty else { return nil }
            let d = UserDefaults.standard
            // Looked up again only when the address was changed (in the Settings app, say).
            if d.string(forKey: addressKey + ".for") == address,
               let pair = d.array(forKey: addressKey + ".at") as? [Double], pair.count == 2 {
                return ReminderPlace(title: title, latitude: pair[0], longitude: pair[1], radius: radius, leaving: leaving)
            }
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = address
            guard let item = try? await MKLocalSearch(request: request).start().mapItems.first else { return nil }
            let at = item.spot.coordinate
            d.set([at.latitude, at.longitude], forKey: addressKey + ".at")
            d.set(address, forKey: addressKey + ".for")
            return ReminderPlace(title: title, latitude: at.latitude, longitude: at.longitude, radius: radius, leaving: leaving)
        }
    }
}

/// Where the device is, asked for once.
@MainActor
final class CurrentLocation: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var waiting: CheckedContinuation<CLLocationCoordinate2D?, Never>?
    private static var running: CurrentLocation?

    static func once() async -> CLLocationCoordinate2D? {
        let asker = CurrentLocation()
        running = asker
        defer { running = nil }
        return await asker.ask()
    }

    private func ask() async -> CLLocationCoordinate2D? {
        await withCheckedContinuation { c in
            waiting = c
            manager.delegate = self
            manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
            switch manager.authorizationStatus {
            case .notDetermined:
                #if os(iOS)
                manager.requestWhenInUseAuthorization()
                #else
                manager.requestAlwaysAuthorization()
                #endif
            case .denied, .restricted:
                finish(nil)
            default:
                manager.requestLocation()
            }
        }
    }

    private func finish(_ at: CLLocationCoordinate2D?) {
        waiting?.resume(returning: at)
        waiting = nil
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            switch status {
            case .notDetermined: break
            case .denied, .restricted: finish(nil)
            default: self.manager.requestLocation()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let at = locations.last?.coordinate
        Task { @MainActor in finish(at) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in finish(nil) }
    }
}
