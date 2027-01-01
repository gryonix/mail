import CoreLocation
import MapKit
import SwiftUI
import UserNotifications

/// Where a reminder rings, as in Apple's Reminders: the places on a list, the search below, and for the chosen one
/// a map with "Arriving" and "Leaving" over it and a circle whose edge is pulled wider or narrower.
struct ReminderPlacePicker: View {
    @Binding var place: ReminderPlace?
    /// Home or Work being given its address: the place found is kept as it, and used.
    var saving: SavedPlace?
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: ReminderPlace?
    /// The row with the tick.
    @State private var ticked = ""
    @State private var here: (at: CLLocationCoordinate2D, address: String)?
    @State private var hereMissing = false
    @State private var setting: SavedPlace?
    @State private var managing = false
    @State private var missed: String?
    @State private var completer = PlaceCompleter(limit: 12)
    @State private var text = ""
    @State private var working = ""
    @State private var searching = false

    var body: some View {
        NavigationStack {
            list
                .listStyle(.plain)
                .safeAreaInset(edge: .bottom, spacing: 0) { if chosen != nil { map } }
                .animation(.smooth(duration: 0.3), value: chosen == nil)
                .navigationTitle(setting?.title ?? saving?.title ?? String(localized: "Место"))
                .inlineNavigationTitle()
                .searchable(text: $text, isPresented: $searching, prompt: Text("Поиск или ввод адреса"))
                // The search stays open with its words, and the tick at the top must be there all the while.
                .searchPresentationToolbarBehavior(.avoidHidingContent)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { CloseButton { dismiss() }.accessibilityLabel("Отмена") }
                    ToolbarItem(placement: .confirmationAction) {
                        ConfirmButton { finish() }.accessibilityLabel("Готово").disabled(chosen == nil)
                    }
                    #if os(iOS)
                    BottomSearch()
                    #endif
                }
                .sheet(isPresented: $managing) { MyPlacesView() }
                .onChange(of: text) { _, now in completer.search(now) }
                .task { await start() }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 560)
        #endif
    }

    private var typing: Bool { !text.trimmingCharacters(in: .whitespaces).isEmpty }

    private var list: some View {
        List {
            PlaceAccessRow()
            #if os(macOS)
            Text("Напоминание по месту срабатывает на iPhone и iPad.").font(.footnote).foregroundStyle(.secondary)
            #endif
            if let missed { Text(missed).font(.footnote).foregroundStyle(.red) }
            if typing {
                ForEach(completer.results, id: \.self) { c in
                    let id = c.title + "|" + c.subtitle
                    row(id, symbol: "mappin", tint: .red, title: c.title, detail: c.subtitle) { Task { await choose(c, id) } }
                }
            } else if saving == nil, setting == nil {
                if let place, ticked == "kept" || ticked.isEmpty {
                    row("kept", symbol: "mappin", tint: .red, title: place.title, detail: "") { pick(place, "kept") }
                }
                row("current", symbol: "location.fill", tint: .gray, title: SavedPlace.current.title,
                    detail: here?.address ?? (hereMissing ? "" : String(localized: "Определяю, где вы…"))) { Task { await chooseHere() } }
                ForEach([SavedPlace.home, .work]) { kind in
                    row(kind.rawValue, symbol: kind.symbol, tint: .blue, title: kind.title,
                        detail: kind.isSet ? kind.address : String(localized: "Задать адрес")) { Task { await choose(kind) } }
                }
                ForEach(MyPlaces.shared.places) { own in
                    row(own.id, symbol: "mappin", tint: .red, title: own.name, detail: own.address) {
                        pick(own.reminderPlace(leaving: false), own.id)
                    }
                }
                row("mine", symbol: "ellipsis", tint: .gray, title: String(localized: "Мои места…"), detail: "") { managing = true }
            }
        }
    }

    private func row(_ id: String, symbol: String, tint: Color, title: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.footnote.weight(.semibold)).foregroundStyle(.white)
                    .frame(width: 32, height: 32).background(Circle().fill(tint))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title.isEmpty ? String(localized: "Место") : title).foregroundStyle(.primary).lineLimit(1)
                    if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer(minLength: 8)
                if working == id { ProgressView().controlSize(.small) }
                else if ticked == id { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.blue) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(ticked == id ? .isSelected : [])
    }

    private var map: some View {
        VStack(spacing: 8) {
            Picker("", selection: Binding(get: { chosen?.leaving ?? false }, set: { chosen?.leaving = $0 })) {
                Text("При прибытии").tag(false)
                Text("При выходе").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.large)
            .fixedSize()
            if let chosen {
                PlaceCircleMap(place: chosen) { self.chosen?.radius = $0 }
                    .ignoresSafeArea(edges: .bottom)   // on behind the search, as in Apple's
                    .frame(height: 190)
                    .id("\(chosen.latitude)|\(chosen.longitude)")
            }
        }
        #if os(macOS)
        .padding(.top, 8).background(.bar)
        #endif
    }

    // MARK: Choosing

    private func start() async {
        if let place, saving == nil { chosen = place; ticked = "kept" } else { searching = saving != nil }
        guard saving == nil else { return }
        guard let at = await CurrentLocation.once() else { hereMissing = true; return }
        here = (at, "")
        let address = await MKMapItem.address(of: at) ?? ""
        here = (at, address.split(whereSeparator: \.isNewline).joined(separator: ", "))
    }

    private func pick(_ p: ReminderPlace, _ id: String) {
        // Touched once more: the circle stays as it was pulled.
        guard ticked != id || chosen == nil else { return }
        var p = p
        p.leaving = chosen?.leaving ?? place?.leaving ?? false
        missed = nil
        ticked = id
        // The words stay in the search, as in Apple's; only the keyboard goes.
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
        chosen = p
        Haptics.play(.selection)
        PlaceAlerts.allow()
    }

    private func chooseHere() async {
        if here == nil {
            working = "current"
            if let at = await CurrentLocation.once() { here = (at, "") }
            working = ""
        }
        guard let here else {
            missed = String(localized: "Не удалось узнать, где вы. Разрешите приложению доступ к геопозиции.")
            return
        }
        // The banner says where it was, not "current location".
        pick(ReminderPlace(title: here.address.isEmpty ? SavedPlace.current.title : here.address,
                           latitude: here.at.latitude, longitude: here.at.longitude), "current")
    }

    /// Home or Work; one not given yet asks for its address first.
    private func choose(_ kind: SavedPlace) async {
        guard kind.isSet else { setting = kind; searching = true; return }
        working = kind.rawValue
        defer { working = "" }
        if let found = await kind.resolve(leaving: false) { pick(found, kind.rawValue) }
        else { missed = String(localized: "Адрес не найден в Картах. Измените его в «Настройки» → «Напоминания».") }
    }

    private func choose(_ c: MKLocalSearchCompletion, _ id: String) async {
        working = id
        defer { working = "" }
        guard let item = try? await MKLocalSearch(request: MKLocalSearch.Request(completion: c)).start().mapItems.first else { return }
        let at = item.spot.coordinate
        let kind = setting ?? saving
        if let kind { kind.remember(title: c.title, address: [c.title, c.subtitle].filter { !$0.isEmpty }.joined(separator: ", "), at: at) }
        pick(ReminderPlace(title: kind?.title ?? c.title, latitude: at.latitude, longitude: at.longitude), id)
    }

    private func finish() {
        guard let chosen else { return }
        place = chosen
        PlaceAlerts.allow()
        ReminderNotifier.askIfNeeded()
        dismiss()
    }
}

/// The place in the middle of a map, and how near one has to come: the edge of the circle is pulled, and when it is let
/// go the map draws near or away until the circle has its size again, as in Apple's Reminders.
struct PlaceCircleMap: View {
    let place: ReminderPlace
    let changed: (Double) -> Void
    @State private var camera: MapCameraPosition
    /// The edge under the finger, in points from the middle.
    @State private var pulled: CGFloat?
    /// The part of the world in sight: from it follows where the circle stands and how large it is.
    @State private var sight: MKMapRect?
    static let narrowest = 100.0, widest = 50_000.0

    init(place: ReminderPlace, changed: @escaping (Double) -> Void) {
        self.place = place
        self.changed = changed
        _camera = State(initialValue: .region(Self.region(place, place.radius)))
    }

    private var middle: CLLocationCoordinate2D { .init(latitude: place.latitude, longitude: place.longitude) }

    private static func region(_ p: ReminderPlace, _ radius: Double) -> MKCoordinateRegion {
        let r = max(radius, narrowest), high = r * 5.5
        // The place stands a little over the middle: the search lies on the lower edge.
        return MKCoordinateRegion(center: .init(latitude: p.latitude - high * 0.08 / 111_320, longitude: p.longitude),
                                  latitudinalMeters: high, longitudinalMeters: r)
    }

    var body: some View {
        Map(position: $camera, interactionModes: []) {
            Marker(place.title, coordinate: middle)
        }
        .onMapCameraChange(frequency: .continuous) { sight = $0.rect }
        .overlay { GeometryReader { geo in circle(geo.size) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Радиус")
        .accessibilityValue(Text(Self.words(place.radius)))
        .accessibilityIdentifier("place.radius")
        .accessibilityAdjustableAction { way in set(place.radius * (way == .increment ? 1.25 : 0.8)) }
    }

    @ViewBuilder private func circle(_ size: CGSize) -> some View {
        if let sight, sight.width > 0, sight.height > 0 {
            let at = MKMapPoint(middle)
            let c = CGPoint(x: (at.x - sight.minX) / sight.width * size.width, y: (at.y - sight.minY) / sight.height * size.height)
            // Points of the screen in one metre.
            let metre = size.width / sight.width * MKMapPointsPerMeterAtLatitude(place.latitude)
            let r = pulled ?? CGFloat(max(place.radius, Self.narrowest)) * metre
            ZStack {
                Circle().fill(.blue.opacity(0.14)).stroke(.blue, lineWidth: pulled == nil ? 3 : 1.5)
                    .frame(width: r * 2, height: r * 2).position(c)
                    .allowsHitTesting(false)
                Path { $0.move(to: c); $0.addLine(to: CGPoint(x: c.x + r, y: c.y)) }
                    .stroke(.blue, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [0.5, 5]))
                    .allowsHitTesting(false)
                if pulled != nil {
                    // Over the dotted line, half way to the finger.
                    Text(Self.words(Double(r / metre))).font(.footnote.weight(.semibold)).monospacedDigit().foregroundStyle(.blue)
                        .lineLimit(1).fixedSize()
                        .position(x: c.x + r / 2, y: c.y - 11).allowsHitTesting(false)
                }
                Circle().fill(.blue).frame(width: 18, height: 18)
                    .frame(width: 48, height: 48).contentShape(Rectangle())
                    .position(x: c.x + r, y: c.y)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("place.map"))
                        .onChanged { g in pulled = max(g.location.x - c.x, CGFloat(Self.narrowest) * metre) }
                        .onEnded { _ in
                            if let pulled { set(Double(pulled / metre)) }
                            pulled = nil
                        })
            }
            .coordinateSpace(.named("place.map"))
        }
    }

    private func set(_ radius: Double) {
        let step = radius < 1000 ? 10.0 : 100
        let r = min(max((radius / step).rounded() * step, Self.narrowest), Self.widest)
        changed(r)
        Haptics.play(.selection)
        withAnimation(.smooth(duration: 0.45)) { camera = .region(Self.region(place, r)) }
    }

    static func words(_ radius: Double) -> String {
        Measurement(value: radius, unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .road))
    }
}

/// What the alerts at a place need from the system. Without one of them iOS says nothing and the alert never comes.
@MainActor @Observable
final class PlaceAlerts: NSObject, CLLocationManagerDelegate {
    static let shared = PlaceAlerts()
    enum Lack { case location, exact, notices }
    private(set) var lack: Lack?
    @ObservationIgnored private let manager = CLLocationManager()

    override private init() {
        super.init()
        manager.delegate = self
    }

    /// Asks once to know where the device is.
    static func allow() {
        #if os(iOS)
        if shared.manager.authorizationStatus == .notDetermined { shared.manager.requestWhenInUseAuthorization() }
        #endif
    }

    /// A reminder with a place came from another device or from Siri: here nobody was asked yet. "Allow Once" ends too.
    static func needed() {
        #if DEBUG
        if UITest.server != nil { return }
        #endif
        #if os(iOS)
        if UIApplication.shared.applicationState == .active { allow() }
        #endif
    }

    func look() async {
        #if os(iOS)
        let notices = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        lack = switch manager.authorizationStatus {
        case .denied, .restricted: .location
        case .notDetermined: nil
        default: manager.accuracyAuthorization == .reducedAccuracy ? .exact : notices == .denied ? .notices : nil
        }
        #endif
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in await look() }
    }
}

/// Says what is switched off, and leads to where it is switched on.
struct PlaceAccessRow: View {
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            if let lack = PlaceAlerts.shared.lack {
                VStack(alignment: .leading, spacing: 6) {
                    Label {
                        switch lack {
                        case .location: Text("Нет доступа к геопозиции: уведомление по месту не придёт.")
                        case .exact: Text("Точная геопозиция выключена: уведомление по месту не придёт.")
                        case .notices: Text("Уведомления приложения выключены.")
                        }
                    } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    #if os(iOS)
                    Button("Открыть Настройки") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
                    #endif
                }
                .font(.footnote)
            }
        }
        .task(id: phase) { await PlaceAlerts.shared.look() }
    }
}

/// The round buttons under the switch "Location" in the details: here, Home, Work, another one; and under them
/// the place with "Arriving" or "Leaving".
struct ReminderPlaceButtons: View {
    @Binding var place: ReminderPlace?
    let other: (SavedPlace?) -> Void
    @State private var working: SavedPlace?
    @State private var missed = false

    private var kind: SavedPlace? {
        guard let place else { return nil }
        return [SavedPlace.home, .work].first { $0.title == place.title } ?? (place.title == here ? .current : nil)
    }
    @State private var here = ""

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(SavedPlace.allCases) { k in
                button(k == .current ? String(localized: "Текущее") : k.title, symbol: k.symbol, tint: k == .current ? .gray : .blue,
                       on: kind == k, busy: working == k) { Task { await choose(k) } }
            }
            button(String(localized: "Другое"), symbol: "ellipsis", tint: .gray, on: place != nil && kind == nil, busy: false) { other(nil) }
        }
        .padding(.vertical, 4)
        PlaceAccessRow()
        if missed { Text("Не удалось узнать, где вы. Разрешите приложению доступ к геопозиции.").font(.footnote).foregroundStyle(.red) }
        if let place {
            Picker(selection: Binding(get: { place.leaving }, set: { self.place?.leaving = $0 })) {
                Text("При прибытии").tag(false)
                Text("При выходе").tag(true)
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: "mappin.and.ellipse").foregroundStyle(.secondary).frame(width: 30)
                    Text(place.title.isEmpty ? String(localized: "Место") : place.title).lineLimit(1)
                }
            }
            .pickerStyle(.menu)
            .tint(.secondary)
        }
    }

    private func button(_ title: String, symbol: String, tint: Color, on: Bool, busy: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                ZStack {
                    Circle().fill(tint)
                    if busy { ProgressView().tint(.white) } else { Image(systemName: symbol).font(.title2).foregroundStyle(.white) }
                }
                .frame(width: 58, height: 58)
                Text(title).font(.caption.weight(on ? .semibold : .regular)).lineLimit(1).minimumScaleFactor(0.7)
                    .foregroundStyle(on ? Color.white : .primary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(on ? Color.blue : .clear, in: .rect(cornerRadius: 8, style: .continuous))
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .animation(.snappy(duration: 0.2), value: on)
    }

    private func choose(_ k: SavedPlace) async {
        missed = false
        guard k.isSet else { return other(k) }
        working = k
        defer { working = nil }
        guard let found = await k.resolve(leaving: place?.leaving ?? false) else {
            if k == .current { missed = true } else { other(k) }
            return
        }
        if k == .current { here = found.title }
        withAnimation(.smooth(duration: 0.25)) { place = found }
        Haptics.play(.selection)
        PlaceAlerts.allow()
    }
}
