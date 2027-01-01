import SwiftUI

/// Where each section was left: the folder, the note, the letter, the list, the card, the page. It opens there again,
/// after another section and after the app was closed. Each section can be told not to: then it opens at its beginning.
/// The calendar keeps its own (`CalendarPlace`) and asks here whether it may.
@MainActor @Observable
final class KeptPlace {
    static let shared = KeptPlace()
    /// All places in one record. It belongs to this device and does not travel.
    nonisolated static let key = "keptPlaces"

    nonisolated static func settingKey(_ section: String) -> String { "keepsPlace." + section }
    nonisolated static func keeps(_ section: String) -> Bool {
        let d = UserDefaults.standard, key = settingKey(section)
        return d.object(forKey: key) == nil || d.bool(forKey: key)
    }

    static func read<T: Decodable>(_ section: String, _ type: T.Type = T.self) -> T? {
        guard keeps(section), let data = (UserDefaults.standard.dictionary(forKey: key) as? [String: Data])?[section] else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    static func write(_ section: String, _ place: some Encodable) {
        guard keeps(section) else { return }
        put(section, try? JSONEncoder().encode(place))
    }

    static func forget(_ section: String) { put(section, nil) }

    private static func put(_ section: String, _ data: Data?) {
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: Data] ?? [:]
        guard all[section] != data else { return }
        all[section] = data
        UserDefaults.standard.set(all, forKey: key)
    }

    /// How often a section that keeps no place was left: its screen goes back to its beginning.
    private(set) var left: [String: Int] = [:]
    func leave(_ section: String) { if !Self.keeps(section) { left[section, default: 0] += 1 } }

    /// The line at the top of the note that was open, for its page to go to once.
    struct Reading: Codable { var note: String, at: Int }
    @ObservationIgnored var reading: Reading?
}

/// A letter by its place in the mailbox.
struct LetterRef: Codable, Equatable {
    var account: String, mailbox: String, uid: UInt32

    init(_ m: MessageHeader) { (account, mailbox, uid) = (m.accountId, m.mailbox, m.uid) }
    func isOf(_ m: MessageHeader?) -> Bool { m.map { LetterRef($0) == self } ?? false }
}

/// Of what a section with letters keeps, only the letter.
struct KeptLetter: Decodable { var letter: LetterRef? }

/// Nothing is shown while a place is being looked up, or the first page would flash by; never for long.
struct WaitsForPlace: ViewModifier {
    let on: Bool
    @State private var late = false

    func body(content: Content) -> some View {
        content.opacity(on && !late ? 0 : 1).task { try? await Task.sleep(for: .milliseconds(600)); late = true }
    }
}

/// For every section: whether it opens where it was left.
struct KeptPlaceSection: View {
    @AppStorage(TabBarLayout.orderKey) private var orderRaw = ""
    @AppStorage(TabBarLayout.hiddenKey) private var hiddenRaw = ""

    static var title: String { String(localized: "Открывать там, где остановились") }

    private var names: [String] {
        let hidden = TabBarLayout.hidden(hiddenRaw)
        return TabBarLayout.order(orderRaw).filter { name in
            #if os(macOS)
            // A view of Mail there.
            if name == "day" { return false }
            #endif
            return name != "search" && !hidden.contains(name)
        }
    }

    var body: some View {
        Section {
            ForEach(names, id: \.self) { KeptPlaceRow(name: $0) }
        } header: {
            InfoHeader(Self.title, note: String(localized: "Раздел открывается там, где вы его оставили: та же папка, письмо, заметка, список, контакт или день календаря. Если выключить, он каждый раз открывается с начала."))
        }
    }
}

private struct KeptPlaceRow: View {
    let name: String
    @AppStorage private var on: Bool

    init(name: String) {
        self.name = name
        _on = AppStorage(wrappedValue: true, KeptPlace.settingKey(name))
    }

    var body: some View {
        Toggle(isOn: $on) { Label(TabBarLayout.title[name] ?? name, systemImage: TabBarLayout.symbol[name] ?? "circle") }
            .onChange(of: on) { _, now in
                Haptics.play(.selection)
                if !now { KeptPlace.forget(name); if name == "calendar" { UserDefaults.standard.removeObject(forKey: CalendarPlace.key) } }
            }
    }
}
