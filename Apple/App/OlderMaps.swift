import CoreLocation
import MapKit

// Places of Apple Maps the same way on every system: iOS 26 gave them other names.
extension MKMapItem {
    var spot: CLLocation {
        if #available(iOS 26.0, *) { return location }
        #if os(iOS)
        return placemark.location ?? CLLocation(latitude: placemark.coordinate.latitude, longitude: placemark.coordinate.longitude)
        #else
        return location
        #endif
    }

    /// On several lines, as on an envelope.
    var wholeAddress: String? {
        if #available(iOS 26.0, *) { return address?.fullAddress }
        #if os(iOS)
        return placemark.lines
        #else
        return nil
        #endif
    }

    var briefAddress: String? {
        if #available(iOS 26.0, *) { return address?.shortAddress }
        #if os(iOS)
        let street = [placemark.thoroughfare, placemark.subThoroughfare].compactMap(\.self).joined(separator: " ")
        return [street, placemark.locality ?? ""].filter { !$0.isEmpty }.joined(separator: ", ").nonEmpty
        #else
        return nil
        #endif
    }

    var town: String? {
        if #available(iOS 26.0, *) { return addressRepresentations?.cityName }
        #if os(iOS)
        return placemark.locality
        #else
        return nil
        #endif
    }

    static func at(_ c: CLLocationCoordinate2D) -> MKMapItem {
        if #available(iOS 26.0, *) { return MKMapItem(location: CLLocation(latitude: c.latitude, longitude: c.longitude), address: nil) }
        #if os(iOS)
        return MKMapItem(placemark: MKPlacemark(coordinate: c))
        #else
        return MKMapItem()
        #endif
    }

    /// The address of a point.
    static func address(of c: CLLocationCoordinate2D) async -> String? {
        let place = CLLocation(latitude: c.latitude, longitude: c.longitude)
        if #available(iOS 26.0, *) {
            guard let request = MKReverseGeocodingRequest(location: place), let item = try? await request.mapItems.first else { return nil }
            return item.address?.shortAddress ?? item.address?.fullAddress ?? item.name ?? ""
        }
        #if os(iOS)
        guard let mark = try? await CLGeocoder().reverseGeocodeLocation(place).first else { return nil }
        return mark.lines ?? mark.name ?? ""
        #else
        return nil
        #endif
    }
}

#if os(iOS)
private extension CLPlacemark {
    var lines: String? {
        let street = [thoroughfare, subThoroughfare].compactMap(\.self).joined(separator: " ")
        let city = [postalCode, locality].compactMap(\.self).joined(separator: " ")
        return [street, city, country ?? ""].filter { !$0.isEmpty }.joined(separator: "\n").nonEmpty
    }
}
#endif
