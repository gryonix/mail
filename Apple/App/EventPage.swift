import SwiftUI
import MapKit
import CoreLocation

// The pieces of an event's page, drawn as the system calendar draws them (measured from
// screenshots).

private struct EditorCardFillKey: EnvironmentKey {
    static let defaultValue = Color.primary.opacity(0.07)
}

extension EnvironmentValues {
    /// What a card is filled with: grey on the editor's white sheet, white on the page's grey one.
    var editorCardFill: Color {
        get { self[EditorCardFillKey.self] }
        set { self[EditorCardFillKey.self] = newValue }
    }
}

extension View {
    /// Grey behind, white cards: the look of an event's page.
    @ViewBuilder
    func eventPageBackground() -> some View {
        #if os(iOS)
        environment(\.editorCardFill, Color(uiColor: .secondarySystemGroupedBackground))
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        #else
        self
        #endif
    }
}

/// The measures of the page: a finger's on the phone, a pointer's on the Mac.
enum PageLook {
    #if os(macOS)
    static let row: CGFloat = 32, side: CGFloat = 12, corner: CGFloat = 12, symbol: CGFloat = 14, gap: CGFloat = 8
    #else
    static let row: CGFloat = 52, side: CGFloat = 16, corner: CGFloat = 26, symbol: CGFloat = 20, gap: CGFloat = 16
    #endif
}

/// The title over a group of cards.
struct PageHeader: View {
    let text: Text
    init(_ text: LocalizedStringKey) { self.text = Text(text) }
    var body: some View {
        text.font(.body.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.leading, 20).padding(.top, 14)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A row's symbol and name; the names of all rows stand under one another.
struct PageLabel: View {
    let title: LocalizedStringKey
    let symbol: String
    init(_ title: LocalizedStringKey, _ symbol: String) { self.title = title; self.symbol = symbol }
    var body: some View {
        HStack(spacing: PageLook.gap) {
            Image(systemName: symbol).font(.system(size: PageLook.symbol)).foregroundStyle(.secondary).frame(width: PageLook.symbol + 6)
            Text(title)
        }
    }
}

/// A row whose value is chosen from a menu; the whole value opens it.
struct PageMenuRow<Options: View, Value: View>: View {
    let title: LocalizedStringKey
    let symbol: String
    var enabled = true
    @ViewBuilder var options: Options
    @ViewBuilder var value: Value
    var body: some View {
        HStack(spacing: 8) {
            PageLabel(title, symbol)
            Spacer(minLength: 8)
            if enabled {
                Menu { options } label: {
                    HStack(spacing: 6) {
                        value.lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                value.lineLimit(1).foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: PageLook.row)
    }
}

struct PageDivider: View {
    var body: some View { Divider().padding(.leading, PageLook.symbol + 6 + PageLook.gap) }
}

// MARK: - The place

/// An event's place as its page words it: a short name, and the full address under it.
struct EventPlace: Equatable {
    var name: String
    var address: String

    /// Exchange writes "Name (Street, , 65189 City, Country)"; others put the address after the first line.
    init(_ location: String) {
        let text = location.trimmingCharacters(in: .whitespacesAndNewlines)
        func tidy(_ s: String) -> String {
            s.components(separatedBy: CharacterSet(charactersIn: ",\n")).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: ", ")
        }
        if text.hasSuffix(")"), let open = text.range(of: " (") {
            name = String(text[..<open.lowerBound])
            address = tidy(String(text[open.upperBound...].dropLast()))
        } else if let line = text.firstIndex(of: "\n") {
            name = String(text[..<line]).trimmingCharacters(in: .whitespaces)
            address = tidy(String(text[line...]))
        } else {
            name = text
            address = ""
        }
    }

    /// What is looked up on the map.
    var query: String { address.isEmpty ? name : address }
}

/// The telephone numbers, links and addresses in an event's text.
enum EventText {
    static func phone(in texts: [String]) -> String? {
        guard let find = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.phoneNumber.rawValue) else { return nil }
        for t in texts {
            if let m = find.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)), let n = m.phoneNumber { return n }
        }
        return nil
    }

    static func phoneURL(_ number: String) -> URL? {
        URL(string: "tel:" + number.filter { $0.isNumber || $0 == "+" })
    }

    /// The notes with what can be tapped: links and numbers in red, addresses underlined, as the system calendar has them.
    static func marked(_ text: String) -> AttributedString {
        let out = NSMutableAttributedString(string: text)
        let types: NSTextCheckingResult.CheckingType = [.link, .phoneNumber, .address]
        guard let find = try? NSDataDetector(types: types.rawValue) else { return AttributedString(text) }
        var result = AttributedString(out)
        for m in find.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let r = Range(m.range, in: text),
                  let from = AttributedString.Index(r.lowerBound, within: result),
                  let to = AttributedString.Index(r.upperBound, within: result) else { continue }
            switch m.resultType {
            case .phoneNumber:
                result[from..<to].link = m.phoneNumber.flatMap(phoneURL)
                result[from..<to].foregroundColor = .red
            case .address:
                var parts = URLComponents(string: "https://maps.apple.com/")
                parts?.queryItems = [URLQueryItem(name: "q", value: String(text[r]).replacingOccurrences(of: "\n", with: ", "))]
                result[from..<to].link = parts?.url
                result[from..<to].foregroundColor = .primary
                result[from..<to].underlineStyle = .single
            default:
                result[from..<to].link = m.url
                result[from..<to].foregroundColor = .red
            }
        }
        return result
    }
}

/// The number found in the event: call it, or pass it on.
struct EventPhoneCard: View {
    let number: String
    @Environment(\.openURL) private var openURL
    var body: some View {
        EditorCard {
            HStack(spacing: 10) {
                Image(systemName: "phone.fill").font(.system(size: 22)).foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(LinearGradient(colors: [Color(red: 0.53, green: 0.94, blue: 0.5), Color(red: 0.36, green: 0.81, blue: 0.33)],
                                               startPoint: .top, endPoint: .bottom),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityHidden(true)
                Text(number).lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: 4)
                Button { if let url = EventText.phoneURL(number) { openURL(url) } } label: {
                    Text("Позвонить").lineLimit(1).padding(.horizontal, 12).frame(height: 34)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                        .contentShape(Capsule())
                }
                .fixedSize()
                ShareLink(item: number) {
                    Image(systemName: "square.and.arrow.up").frame(width: 34, height: 34)
                        .background(Color.primary.opacity(0.08), in: Circle())
                        .contentShape(Circle())
                }
                .accessibilityLabel("Поделиться")
            }
            .buttonStyle(.plain)
            .frame(minHeight: 72)
        }
    }
}

/// The place: its name, the address and a small map with a pin; tapping it opens Maps.
struct EventLocationCard: View {
    let place: EventPlace
    private let location: String
    @State private var coordinate: CLLocationCoordinate2D?
    @State private var found = ""
    /// The venue in Apple Maps, when it knows one by this name here.
    @State private var venue: MKMapItem?

    init(address: String) { location = address; place = EventPlace(address) }

    /// "Name, street, city" in one line is told apart once Maps knows the venue.
    private var name: String { venue != nil && place.address.isEmpty ? PlaceMaps.title(of: place) : place.name }
    private var address: String {
        if !place.address.isEmpty { return place.address }
        if venue != nil, let comma = place.name.firstIndex(of: ",") {
            return place.name[place.name.index(after: comma)...].trimmingCharacters(in: .whitespaces)
        }
        return found
    }

    var body: some View {
        Button { Task { await PlaceMaps.open(location, near: coordinate, venue: venue) } } label: { card }
            .buttonStyle(.plain)
            .accessibilityHint("Открыть в Картах")
    }

    private var card: some View {
        EditorCard {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(name)
                    if !address.isEmpty, address != name {
                        Text(address).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                if let coordinate {
                    Map(initialPosition: .region(MKCoordinateRegion(center: coordinate, latitudinalMeters: 450, longitudinalMeters: 450)),
                        interactionModes: []) {
                        Marker("", coordinate: coordinate)
                    }
                    .id("\(coordinate.latitude),\(coordinate.longitude)")
                    .frame(width: 100, height: 92)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .allowsHitTesting(false)
                }
            }
            .padding(.vertical, 19)
        }
        .task(id: location) {
            venue = nil
            // A link to a meeting is not a place on the map.
            guard !place.query.contains("://") else { return }
            let mark = try? await CLGeocoder().geocodeAddressString(place.query).first
            coordinate = mark?.location?.coordinate
            if let mark {
                let street = [mark.thoroughfare, mark.subThoroughfare].compactMap(\.self).joined(separator: " ")
                let city = [mark.postalCode, mark.locality].compactMap(\.self).joined(separator: " ")
                found = [street, city, mark.administrativeArea ?? "", mark.country ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
            }
            venue = await PlaceMaps.venue(for: location, near: coordinate)
            if let venue { coordinate = venue.location.coordinate }
        }
    }
}

// MARK: - The strip of the day

/// The hours around the event with everything that stands in them: this event filled, the others
/// pale with a bar, side by side when they meet.
struct EventMiniDay: View {
    let event: CalEvent
    var others: [CalEvent] = []
    @Environment(\.colorScheme) private var scheme
    private let hour: CGFloat = 40
    private let top: CGFloat = 19

    private struct Placed: Identifiable {
        let event: CalEvent
        let y: CGFloat, height: CGFloat
        var column = 0, columns = 1
        var id: String { event.id }
    }

    private var hours: ClosedRange<Int> {
        let cal = Calendar.current
        let start = cal.component(.hour, from: event.start)
        let first = max(0, start - 1)
        let day = cal.startOfDay(for: event.start)
        let end = Int((event.end.timeIntervalSince(day) / 3600).rounded(.up))
        // A long event is shown by its first hours.
        return first...min(24, max(first + 3, min(end, first + 7)))
    }

    private var placed: [Placed] {
        let cal = Calendar.current
        let origin = cal.startOfDay(for: event.start).addingTimeInterval(Double(hours.lowerBound) * 3600)
        let limit = CGFloat(hours.count - 1) * hour
        func box(_ e: CalEvent) -> Placed? {
            let from = max(0, CGFloat(e.start.timeIntervalSince(origin) / 3600) * hour)
            let to = min(limit, CGFloat(e.end.timeIntervalSince(origin) / 3600) * hour)
            guard to > 0, from < limit else { return nil }
            return Placed(event: e, y: from, height: max(to - from, 14))
        }
        var all = (others.filter { $0.id != event.id && !$0.allDay } + [event]).compactMap(box)
        // Among those that start together this event stands last, on the right.
        all.sort { $0.y != $1.y ? $0.y < $1.y : ($1.event.id == event.id && $0.event.id != event.id) }
        var i = 0
        while i < all.count {
            // One knot of events that meet, directly or through another.
            var ends: [CGFloat] = [], bottom = all[i].y, j = i
            while j < all.count, j == i || all[j].y < bottom - 0.5 {
                if let free = ends.firstIndex(where: { $0 <= all[j].y + 0.5 }) {
                    all[j].column = free
                    ends[free] = all[j].y + all[j].height
                } else {
                    all[j].column = ends.count
                    ends.append(all[j].y + all[j].height)
                }
                bottom = max(bottom, all[j].y + all[j].height)
                j += 1
            }
            for k in i..<j { all[k].columns = ends.count }
            i = j
        }
        return all
    }

    var body: some View {
        let list = Array(hours)
        return ZStack(alignment: .topLeading) {
            ForEach(Array(list.enumerated()), id: \.offset) { i, h in
                HStack(spacing: 10) {
                    Text(Self.label(h)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: 57, alignment: .trailing)
                    Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1)
                }
                .frame(height: 16)
                .offset(y: top - 8 + CGFloat(i) * hour)
            }
            GeometryReader { g in
                ForEach(placed) { p in
                    let w = g.size.width / CGFloat(p.columns)
                    block(p).frame(width: max(w - 2, 4), height: max(p.height - 2, 12), alignment: .topLeading)
                        .offset(x: CGFloat(p.column) * w, y: p.y + 1)
                }
            }
            .padding(.leading, 73).padding(.trailing, 11)
            .padding(.top, top)
        }
        .frame(height: top + CGFloat(list.count - 1) * hour + 16, alignment: .top)
        .padding(.trailing, 16)
        .background(cardFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    @Environment(\.editorCardFill) private var cardFill

    static func label(_ h: Int) -> String {
        let day = Calendar.current.startOfDay(for: .now)
        let at = Calendar.current.date(bySettingHour: h % 24, minute: 0, second: 0, of: day) ?? day
        return at.formatted(date: .omitted, time: .shortened)
    }

    private func block(_ p: Placed) -> some View {
        let e = p.event, mine = e.id == event.id
        let words: Color = mine ? .white : (scheme == .dark ? e.color.mix(with: .white, by: 0.45) : e.color.mix(with: .black, by: 0.55))
        let lines = max(1, Int((p.height - 6) / 13))
        let place = EventPlace(e.location).name
        return HStack(alignment: .top, spacing: 5) {
            Capsule().fill(mine ? Color.clear : e.color).frame(width: 3).padding(.vertical, 3)
            VStack(alignment: .leading, spacing: 1) {
                Text(e.title.isEmpty ? String(localized: "Без названия") : e.title)
                    .font(.system(size: 11.5, weight: .semibold).leading(.tight))
                    .lineLimit(place.isEmpty ? lines : max(1, lines - 1))
                if !place.isEmpty, lines > 1 {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Image(systemName: "location.circle").font(.system(size: 9))
                        Text(place).font(.system(size: 11.5).leading(.tight))
                    }
                    .opacity(0.85)
                }
            }
            .padding(.top, p.height < 20 ? 0 : 3)
            Spacer(minLength: 0)
        }
        .foregroundStyle(words)
        .padding(.leading, 4).padding(.trailing, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(mine ? e.color : e.color.opacity(scheme == .dark ? 0.28 : 0.16))
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

// MARK: - The people

/// Someone on an event, from a server's list or the system's.
struct EventPerson: Hashable, Identifiable {
    var name: String
    var email: String
    /// `ACCEPTED`, `TENTATIVE`, `DECLINED`, `DELEGATED`, else no answer yet.
    var status: String
    var optional = false
    var id: String { email + "|" + name }
    var title: String { name.isEmpty ? email : name }

    var symbol: String {
        switch status.uppercased() {
        case "ACCEPTED": "checkmark.circle.fill"
        case "TENTATIVE": "questionmark.circle.fill"
        case "DECLINED": "xmark.circle.fill"
        case "DELEGATED": "arrow.right.circle.fill"
        default: "circle.dashed"
        }
    }
    var tint: Color {
        switch status.uppercased() {
        case "ACCEPTED": .green
        case "TENTATIVE": .orange
        case "DECLINED": .red
        default: .secondary
        }
    }
    var word: String {
        switch status.uppercased() {
        case "ACCEPTED": String(localized: "Принято")
        case "TENTATIVE": String(localized: "Возможно")
        case "DECLINED": String(localized: "Отклонено")
        case "DELEGATED": String(localized: "Передано")
        default: String(localized: "Нет ответа")
        }
    }
}

/// The organiser, the people asked with their answers, and a letter or message to them all.
struct EventPeopleCard: View {
    let organizer: EventPerson?
    let people: [EventPerson]
    /// Everyone but the person themself: who a letter or a message goes to.
    let others: [String]
    let mail: ([String]) -> Void
    @Environment(\.openURL) private var openURL

    private var messageURL: URL? {
        let list = others.compactMap { $0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) }.joined(separator: ",")
        return URL(string: "sms://open?addresses=" + list)
    }

    var body: some View {
        EditorCard {
            VStack(alignment: .leading, spacing: 0) {
                if let organizer {
                    HStack(spacing: 9) {
                        AvatarCircle(address: organizer.email, name: organizer.name, diameter: 40, person: true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(organizer.title).lineLimit(1)
                            Text("Организатор").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 24).padding(.bottom, 22)
                    if !people.isEmpty { Divider() }
                }
                if !people.isEmpty {
                    NavigationLink { EventPeopleList(organizer: organizer, people: people) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(people.prefix(4)) { p in
                                    HStack(spacing: 3) {
                                        Image(systemName: p.symbol).font(.system(size: 13)).foregroundStyle(p.tint)
                                        Text(p.title).font(.subheadline).lineLimit(1)
                                    }
                                    .accessibilityElement(children: .combine)
                                    .accessibilityValue(p.word)
                                }
                                if people.count > 4 {
                                    Text(verbatim: "+\(people.count - 4)").font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right").font(.body.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .padding(.top, 24).padding(.bottom, 15)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if !others.isEmpty {
                    HStack(spacing: 12) {
                        action("Письмо всем", "envelope") { mail(others) }
                        action("Сообщение всем", "message") { if let messageURL { openURL(messageURL) } }
                    }
                    .padding(.bottom, 26)
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private func action(_ title: LocalizedStringKey, _ symbol: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                Text(title).lineLimit(1).minimumScaleFactor(0.7)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity).frame(height: 39)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// Everyone on the event, each with their address and answer.
struct EventPeopleList: View {
    let organizer: EventPerson?
    let people: [EventPerson]
    var body: some View {
        List {
            if let organizer {
                Section("Организатор") { row(organizer, word: nil) }
            }
            Section("Приглашённые") { ForEach(people) { row($0, word: $0.word) } }
        }
        .navigationTitle("Приглашённые")
        .inlineNavigationTitle()
    }

    private func row(_ p: EventPerson, word: String?) -> some View {
        HStack(spacing: 12) {
            AvatarCircle(address: p.email, name: p.name, diameter: 36, person: true)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(p.title).lineLimit(1)
                    if p.optional { Text("по желанию").font(.caption).foregroundStyle(.secondary) }
                }
                if !p.name.isEmpty { Text(p.email).font(.caption).foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled) }
            }
            Spacer(minLength: 8)
            if let word { Label(word, systemImage: p.symbol).labelStyle(.iconOnly).foregroundStyle(p.tint) }
        }
    }
}

// MARK: - The notes

/// Notes cut at four lines, with "See More" at the end of the last one, as in the system calendar.
struct ExpandableNotes: View {
    let text: String
    @State private var open = false
    @State private var whole: CGFloat = 0
    @State private var shown: CGFloat = 0
    @Environment(\.editorCardFill) private var fill

    var body: some View {
        let words = EventText.marked(text.trimmingCharacters(in: .whitespacesAndNewlines))
        Text(words).lineLimit(open ? nil : 4)
            .tint(.red)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { shown = $0 }
            .background(alignment: .top) {
                Text(words).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .hidden()
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { whole = $0 }
            }
            .overlay(alignment: .bottomTrailing) {
                if !open, whole > shown + 2 {
                    Button("Показать ещё") { withAnimation { open = true } }
                        .buttonStyle(.plain).foregroundStyle(.red)
                        .padding(.leading, 44)
                        .background {
                            // The end of the line fades out under the button.
                            LinearGradient(stops: [.init(color: fill.opacity(0), location: 0), .init(color: fill, location: 0.35)],
                                           startPoint: .leading, endPoint: .trailing)
                        }
                }
            }
            .padding(.vertical, 14).padding(.horizontal, 4)
    }
}

// MARK: - Another time

/// Another time for an invitation, sent to its organiser by mail.
struct ProposeTimeSheet: View {
    let event: CalEvent
    let send: (Date, Date) async -> String?
    @State private var start: Date
    @State private var end: Date
    @State private var working = false
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    init(event: CalEvent, send: @escaping (Date, Date) async -> String?) {
        self.event = event
        self.send = send
        _start = State(initialValue: event.start)
        _end = State(initialValue: event.end)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("Начало", selection: $start)
                    DatePicker("Конец", selection: $end, in: start...)
                } footer: {
                    Text("Организатор получит письмо с вашим вариантом. Событие изменится, когда он пришлёт новое приглашение.")
                }
            }
            .navigationTitle("Предложить другое время")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Отправить") {
                        working = true
                        Task {
                            problem = await send(start, end)
                            working = false
                            if problem == nil { dismiss() }
                        }
                    }
                    .disabled(working || (start == event.start && end == event.end))
                }
            }
            // The end moves along with the start, so the event keeps its length.
            .onChange(of: start) { old, new in end = end.addingTimeInterval(new.timeIntervalSince(old)) }
            .alert("Не получилось отправить", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("Понятно", role: .cancel) {}
            } message: { Text(problem ?? "") }
        }
        .presentationDetents([.medium, .large])
    }
}
