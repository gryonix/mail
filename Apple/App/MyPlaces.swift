import CoreLocation
import MapKit
import SwiftUI

/// A place the person named once and picks again for reminders: Home, Work or one of their own.
/// Found through Apple Maps; kept with where it lies and how wide it is.
struct MyPlace: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var address: String
    var latitude: Double
    var longitude: Double
    var radius: Double = 100

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }

    func reminderPlace(leaving: Bool) -> ReminderPlace {
        ReminderPlace(title: name, latitude: latitude, longitude: longitude, radius: radius, leaving: leaving)
    }

    /// Shows the place in Apple Maps.
    func openInMaps() {
        let item = MKMapItem(location: CLLocation(latitude: latitude, longitude: longitude), address: nil)
        item.name = name
        item.openInMaps()
    }
}

/// The person's own places besides Home and Work. They live in UserDefaults under one key, which
/// iCloud sync carries to the person's other devices like any setting.
@MainActor @Observable
final class MyPlaces {
    static let shared = MyPlaces()
    static let key = "myPlaces"

    private(set) var places: [MyPlace] = []

    private init() {
        load()
        // iCloud sync writes the key on another device's change.
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MyPlaces.shared.loadIfChanged() }
        }
    }

    private var raw: Data? { UserDefaults.standard.data(forKey: Self.key) }
    private var loaded: Data?

    private func load() {
        loaded = raw
        places = loaded.flatMap { try? JSONDecoder().decode([MyPlace].self, from: $0) } ?? []
    }

    private func loadIfChanged() { if raw != loaded { load() } }

    private func store() {
        let data = try? JSONEncoder().encode(places)
        loaded = data
        UserDefaults.standard.set(data, forKey: Self.key)
    }

    func save(_ place: MyPlace) {
        if let i = places.firstIndex(where: { $0.id == place.id }) { places[i] = place } else { places.append(place) }
        store()
    }

    func delete(_ id: String) {
        places.removeAll { $0.id == id }
        store()
    }

    func move(from: IndexSet, to: Int) {
        places.move(fromOffsets: from, toOffset: to)
        store()
    }
}

extension SavedPlace {
    /// Home or Work as a place, once its address has been found in Maps.
    var stored: MyPlace? {
        guard self != .current, !address.isEmpty else { return nil }
        let d = UserDefaults.standard
        guard d.string(forKey: addressKey + ".for") == address,
              let pair = d.array(forKey: addressKey + ".at") as? [Double], pair.count == 2 else { return nil }
        return MyPlace(id: rawValue, name: title, address: address, latitude: pair[0], longitude: pair[1], radius: radius)
    }

    var radius: Double {
        let r = UserDefaults.standard.double(forKey: addressKey + ".radius")
        return r > 0 ? r : 100
    }

    func keep(_ place: MyPlace) {
        remember(title: place.name, address: place.address, at: place.coordinate)
        UserDefaults.standard.set(place.radius, forKey: addressKey + ".radius")
    }

    /// Takes a new address (from the person's contact card, say) and looks it up again.
    func takeAddress(_ text: String) {
        let d = UserDefaults.standard
        d.set(text, forKey: addressKey)
        d.removeObject(forKey: addressKey + ".for")
    }
}

// MARK: - Screen

/// "My Places": Home, Work and the person's own places, each set on an Apple Maps map.
struct MyPlacesView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var editing: PlaceEditTarget?
    @State private var tick = 0

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach([SavedPlace.home, .work]) { kind in
                        Button { editing = .saved(kind) } label: {
                            row(symbol: kind.symbol, tint: .gray, title: kind.title,
                                detail: kind.isSet ? kind.address : String(localized: "Задать адрес"))
                        }
                        .buttonStyle(.plain)
                        .contextMenu { if let p = kind.stored { Button("Открыть в Картах", systemImage: "map") { p.openInMaps() } } }
                    }
                }
                Section("Мои места") {
                    ForEach(MyPlaces.shared.places) { place in
                        Button { editing = .own(place) } label: {
                            row(symbol: "mappin", tint: .red, title: place.name, detail: place.address)
                        }
                        .buttonStyle(.plain)
                        .contextMenu { Button("Открыть в Картах", systemImage: "map") { place.openInMaps() } }
                    }
                    .onDelete { set in for i in set { MyPlaces.shared.delete(MyPlaces.shared.places[i].id) } }
                    .onMove { MyPlaces.shared.move(from: $0, to: $1) }
                    Button { editing = .new } label: { Label("Добавить место", systemImage: "plus") }
                }
            }
            .id(tick)
            .navigationTitle("Мои места")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(role: .close) { dismiss() }.accessibilityLabel("Готово") }
            }
            .sheet(item: $editing, onDismiss: { tick += 1 }) { target in PlaceEditor(target: target) }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
    }

    private func row(symbol: String, tint: Color, title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.footnote.weight(.semibold)).foregroundStyle(.white)
                .frame(width: 30, height: 30).background(Circle().fill(tint))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).foregroundStyle(.primary)
                if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer()
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

enum PlaceEditTarget: Identifiable {
    case saved(SavedPlace), own(MyPlace), new
    var id: String {
        switch self {
        case .saved(let k): k.rawValue
        case .own(let p): p.id
        case .new: "new"
        }
    }
}

/// One place on an Apple Maps map: searched in Maps, moved by a tap, its circle sized by the slider.
struct PlaceEditor: View {
    let target: PlaceEditTarget
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""
    @State private var at: CLLocationCoordinate2D?
    @State private var radius: Double = 100
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var completer = PlaceCompleter()
    @State private var text = ""
    @FocusState private var searching: Bool

    private var isOwn: Bool { if case .saved = target { false } else { true } }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(spacing: 10) {
                    if isOwn { TextField("Название", text: $name).textFieldStyle(.roundedBorder) }
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Поиск в Картах", text: $text).focused($searching)
                        Button { Task { await useCurrent() } } label: { Image(systemName: "location.fill") }
                            .accessibilityLabel("Текущее место")
                    }
                    .padding(10)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .padding()
                if !completer.results.isEmpty && searching {
                    List(completer.results, id: \.self) { c in
                        Button { Task { await choose(c) } } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(c.title).foregroundStyle(.primary)
                                if !c.subtitle.isEmpty { Text(c.subtitle).font(.footnote).foregroundStyle(.secondary) }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.plain)
                } else {
                    map
                    VStack(alignment: .leading, spacing: 6) {
                        if !address.isEmpty { Text(address).font(.subheadline).lineLimit(2) }
                        HStack {
                            Text("Радиус")
                            Slider(value: $radius, in: 50...2000, step: 25)
                            Text(Measurement(value: radius, unit: UnitLength.meters)
                                .formatted(.measurement(width: .abbreviated, usage: .road)))
                                .monospacedDigit().frame(minWidth: 60, alignment: .trailing)
                        }
                        .font(.subheadline)
                        if let place = current {
                            Button("Открыть в Картах", systemImage: "map") { place.openInMaps() }.font(.subheadline)
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle(title)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() }.accessibilityLabel("Отмена") }
                ToolbarItem(placement: .confirmationAction) {
                    Button(role: .confirm) { save(); dismiss() }.accessibilityLabel("Готово")
                        .disabled(current == nil)
                }
            }
            .onChange(of: text) { _, now in completer.search(now) }
            .task { await start() }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
    }

    private var title: String {
        switch target {
        case .saved(let k): k.title
        case .own(let p): p.name
        case .new: String(localized: "Новое место")
        }
    }

    private var map: some View {
        MapReader { proxy in
            Map(position: $camera) {
                if let at {
                    MapCircle(center: at, radius: radius).foregroundStyle(.blue.opacity(0.18)).stroke(.blue, lineWidth: 2)
                    Marker(name.isEmpty ? title : name, coordinate: at)
                }
                UserAnnotation()
            }
            .onTapGesture { point in
                guard let c = proxy.convert(point, from: .local) else { return }
                at = c
                Task { await lookUp(c) }
            }
        }
    }

    private var current: MyPlace? {
        guard let at else { return nil }
        let id: String = switch target {
        case .saved(let k): k.rawValue
        case .own(let p): p.id
        case .new: UUID().uuidString
        }
        let label = isOwn ? (name.trimmingCharacters(in: .whitespaces).isEmpty ? (address.isEmpty ? String(localized: "Место") : address) : name) : title
        return MyPlace(id: id, name: label, address: address, latitude: at.latitude, longitude: at.longitude, radius: radius)
    }

    private func start() async {
        switch target {
        case .saved(let k):
            radius = k.radius
            address = k.address
            if let p = k.stored { show(p.coordinate) }
            else if !k.address.isEmpty, let item = await find(k.address) { show(item.location.coordinate) }
        case .own(let p):
            name = p.name; address = p.address; radius = p.radius
            show(p.coordinate)
        case .new:
            searching = true
        }
    }

    private func show(_ c: CLLocationCoordinate2D) {
        at = c
        camera = .region(MKCoordinateRegion(center: c, latitudinalMeters: max(radius * 6, 600), longitudinalMeters: max(radius * 6, 600)))
    }

    private func find(_ query: String) async -> MKMapItem? {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        return try? await MKLocalSearch(request: request).start().mapItems.first
    }

    private func choose(_ c: MKLocalSearchCompletion) async {
        guard let item = try? await MKLocalSearch(request: MKLocalSearch.Request(completion: c)).start().mapItems.first else { return }
        address = [c.title, c.subtitle].filter { !$0.isEmpty }.joined(separator: ", ")
        if isOwn && name.isEmpty { name = c.title }
        text = ""
        searching = false
        show(item.location.coordinate)
    }

    private func useCurrent() async {
        guard let c = await CurrentLocation.once() else { return }
        searching = false
        show(c)
        await lookUp(c)
    }

    /// The address of a point, from Apple Maps.
    private func lookUp(_ c: CLLocationCoordinate2D) async {
        guard let request = MKReverseGeocodingRequest(location: CLLocation(latitude: c.latitude, longitude: c.longitude)),
              let item = try? await request.mapItems.first else { return }
        address = item.address?.shortAddress ?? item.address?.fullAddress ?? item.name ?? ""
    }

    private func save() {
        guard let place = current else { return }
        switch target {
        case .saved(let k):
            k.keep(place)
            Task { await MyCard.put(k, place.address) }
        case .own, .new: MyPlaces.shared.save(place)
        }
        PlaceAlerts.allow()
    }
}
