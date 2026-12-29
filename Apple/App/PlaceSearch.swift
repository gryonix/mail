import CoreLocation
import MapKit
import SwiftUI

/// Places from Apple Maps while the person types an event's location: the same suggestions the Maps
/// search field gives. A chosen one becomes the name and the address of the place.
@Observable @MainActor
final class PlaceCompleter: NSObject, MKLocalSearchCompleterDelegate {
    private(set) var results: [MKLocalSearchCompletion] = []
    @ObservationIgnored private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func search(_ text: String) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.count < 2 {
            completer.cancel()
            results = []
        } else {
            completer.queryFragment = query
        }
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let found = Array(completer.results.prefix(5))
        Task { @MainActor in self.results = found }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor in self.results = [] }
    }

    /// The words an event keeps for a suggestion: the place's name and its full address.
    static func text(for completion: MKLocalSearchCompletion) async -> String {
        // The suggestion's own lines are what the person saw (the name and the street address); Maps
        // is asked only when the suggestion has no address line.
        var address = completion.subtitle
        if address.isEmpty, let item = try? await MKLocalSearch(request: MKLocalSearch.Request(completion: completion)).start().mapItems.first {
            address = (item.address?.fullAddress ?? "").split(whereSeparator: \.isNewline).joined(separator: ", ")
        }
        if address.isEmpty || address.hasPrefix(completion.title) { return address.isEmpty ? completion.title : address }
        return completion.title + ", " + address
    }
}

/// Opens an event's place in Apple Maps: the venue itself (a cinema, a restaurant) when Maps knows it,
/// else the address. Asked for "name, address" Maps answers with the bare building, so the venue is
/// looked for among points of interest only.
@MainActor
enum PlaceMaps {
    static func venue(for location: String, near spot: CLLocationCoordinate2D? = nil) async -> MKMapItem? {
        let place = EventPlace(location)
        let words = [place.name, place.address].filter { !$0.isEmpty }.joined(separator: ", ")
        guard !words.isEmpty, !words.contains("://") else { return nil }
        // A name alone: the spot is only the geocoder's guess at it, Maps knows better.
        let spot = words.contains(",") ? spot : nil
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = words
        request.resultTypes = .pointOfInterest
        if let spot { request.region = MKCoordinateRegion(center: spot, latitudinalMeters: 2000, longitudinalMeters: 2000) }
        guard let items = try? await MKLocalSearch(request: request).start().mapItems else { return nil }
        let name = title(of: place)
        return items.first { item in
            guard matches(name, item.name ?? "") else { return false }
            guard let spot else { return true }
            return item.location.distance(from: CLLocation(latitude: spot.latitude, longitude: spot.longitude)) < 1000
        }
    }

    /// The name alone: the part before the first comma.
    static func title(of place: EventPlace) -> String {
        (place.name.split(separator: ",").first.map(String.init) ?? "").trimmingCharacters(in: .whitespaces)
    }

    /// For a bare address Maps offers some neighbour, so the venue has to carry the event's own name.
    /// A name with a number may be a street ("Potsdamer Platz 1"): a shorter venue name is not enough then.
    static func matches(_ name: String, _ venue: String) -> Bool {
        func plain(_ s: String) -> String {
            s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
        }
        let a = plain(name), b = plain(venue)
        guard a.count >= 3, b.count >= 3 else { return !a.isEmpty && a == b }
        let numbered = a.contains(where: \.isNumber)
        if b.contains(a) || (a.contains(b) && !numbered) { return true }
        // The same words in another order or shortened: "Flughafen Frankfurt" is "Frankfurt Airport" in Maps.
        let mine = words(of: name), theirs = words(of: venue)
        guard !mine.isEmpty, !theirs.isEmpty else { return false }
        return mine.isSubset(of: theirs) || (theirs.isSubset(of: mine) && !numbered)
    }

    /// The words of a name; those Maps writes in its own way are brought to one form.
    private static func words(of name: String) -> Set<String> {
        let same = ["hbf": "station", "hauptbahnhof": "station", "bahnhof": "station", "bhf": "station",
                    "вокзал": "station", "flughafen": "airport", "аэропорт": "airport", "аеропорт": "airport",
                    "aeroport": "airport", "aeropuerto": "airport", "aeroporto": "airport", "lotnisko": "airport"]
        let parts = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return Set(parts.map { same[$0] ?? $0 })
    }

    static func open(_ location: String, near spot: CLLocationCoordinate2D? = nil, venue known: MKMapItem? = nil) async {
        var item = known
        if item == nil { item = await venue(for: location, near: spot) }
        #if os(macOS)
        if let item, await item.openInMaps() { return }
        #else
        if let item, item.openInMaps() { return }
        #endif
        var parts = URLComponents(string: "https://maps.apple.com/")
        var query = [URLQueryItem(name: "q", value: EventPlace(location).query)]
        if let spot { query.append(URLQueryItem(name: "ll", value: "\(spot.latitude),\(spot.longitude)")) }
        parts?.queryItems = query
        guard let url = parts?.url else { return }
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        await UIApplication.shared.open(url)
        #endif
    }
}

/// The location field of an event: typed freely (a video call link is fine too), with places from
/// Apple Maps under it while typing, as in Calendar.
struct PlaceField: View {
    @Binding var text: String
    @State private var completer = PlaceCompleter()
    @FocusState private var focused: Bool
    /// The text a suggestion put in: no new suggestions for it until the person types again.
    @State private var picked = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "location").foregroundStyle(.secondary).frame(width: 24)
                TextField("Место или видеозвонок", text: $text)
                    .focused($focused)
                    .padding(.vertical, 14)
                if !text.isEmpty && focused {
                    Button { text = ""; picked = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Очистить")
                }
            }
            if focused && text != picked && !completer.results.isEmpty {
                ForEach(completer.results, id: \.self) { place in
                    Divider().padding(.leading, 36)
                    Button {
                        Task {
                            let chosen = await PlaceCompleter.text(for: place)
                            picked = chosen
                            text = chosen
                            focused = false
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "mappin.circle.fill").font(.title3).foregroundStyle(.red).frame(width: 24)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(place.title).foregroundStyle(.primary).lineLimit(1)
                                if !place.subtitle.isEmpty {
                                    Text(place.subtitle).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .onChange(of: text) { _, now in if now != picked { completer.search(now) } }
        .animation(.smooth(duration: 0.2), value: completer.results.count)
    }
}

/// How long the way to an event's place takes from where the phone is now, by Apple Maps: by car, on
/// foot and by public transport. Shown in the "Travel Time" menu; a choice sets the travel time.
@Observable @MainActor
final class TravelEstimator: NSObject, CLLocationManagerDelegate {
    enum Mode: CaseIterable, Hashable {
        case car, walk, transit
        var transport: MKDirectionsTransportType {
            switch self {
            case .car: .automobile
            case .walk: .walking
            case .transit: .transit
            }
        }
        var symbol: String {
            switch self {
            case .car: "car.fill"
            case .walk: "figure.walk"
            case .transit: "tram.fill"
            }
        }
        var title: LocalizedStringKey {
            switch self {
            case .car: "На машине"
            case .walk: "Пешком"
            case .transit: "На транспорте"
            }
        }
    }

    /// Minutes for each way Maps found.
    private(set) var minutes: [Mode: Int] = [:]
    private(set) var working = false
    @ObservationIgnored private let manager = CLLocationManager()
    @ObservationIgnored private var address = ""

    /// The answer to the system question, kept here so the menu changes when it is given.
    private(set) var status: CLAuthorizationStatus

    override init() {
        status = manager.authorizationStatus
        super.init()
        manager.delegate = self
    }

    var needsPermission: Bool { status == .notDetermined }
    var denied: Bool { [.denied, .restricted].contains(status) }

    /// Asks for the phone's location once (the system question), then estimates.
    func allow() { manager.requestWhenInUseAuthorization() }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let now = manager.authorizationStatus
        Task { @MainActor in
            guard now != self.status else { return }
            self.status = now
            if !self.address.isEmpty { await self.estimate(to: self.address) }
        }
    }

    func estimate(to place: String) async {
        address = place
        minutes = [:]
        let target = place.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !target.contains("://"), !needsPermission, !denied else { return }
        working = true
        defer { working = false }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = target
        guard let destination = try? await MKLocalSearch(request: request).start().mapItems.first else { return }
        await withTaskGroup(of: (Mode, Int?).self) { group in
            for mode in Mode.allCases {
                group.addTask {
                    let ask = MKDirections.Request()
                    ask.source = MKMapItem.forCurrentLocation()
                    ask.destination = destination
                    ask.transportType = mode.transport
                    let eta = try? await MKDirections(request: ask).calculateETA()
                    return (mode, eta.map { Int(($0.expectedTravelTime / 60).rounded(.up)) })
                }
            }
            for await (mode, value) in group {
                if let value, address == place { minutes[mode] = value }
            }
        }
    }

    /// A travel time the menu offers for a way: rounded up to five minutes, as Calendar does.
    static func rounded(_ minutes: Int) -> Int { max(5, (minutes + 4) / 5 * 5) }
}

/// The "From Apple Maps" part of the travel time menu.
struct TravelEstimateOptions: View {
    let estimator: TravelEstimator
    let choose: (Int) -> Void

    var body: some View {
        Section("Apple Карты") {
            if estimator.needsPermission {
                Button { estimator.allow() } label: {
                    Label("Рассчитать от текущего места", systemImage: "location.fill")
                }
            } else if estimator.denied {
                Text("Нет доступа к геопозиции")
            } else if estimator.minutes.isEmpty {
                Text(estimator.working ? "Считаю маршрут…" : "Маршрут не найден")
            } else {
                ForEach(TravelEstimator.Mode.allCases, id: \.self) { mode in
                    if let m = estimator.minutes[mode] {
                        Button { choose(TravelEstimator.rounded(m)) } label: {
                            Label {
                                Text(mode.title) + Text(verbatim: " · ") + Text(EventEditorView.travelText(m))
                            } icon: { Image(systemName: mode.symbol) }
                        }
                    }
                }
            }
        }
    }
}
