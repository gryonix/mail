import SwiftUI

/// Where the calendar stood when it was last seen: the level, the day and the month or year on top. It
/// opens there again. "Today" and "this month" are kept as such: left on today,
/// it opens tomorrow on tomorrow.
struct CalendarPlace: Equatable {
    static let key = "calendarPlace"

    /// "year", "month" or "day" on the iPhone and iPad; the Mac keeps its own level.
    var level = "month"
    var day: Date
    /// By `MonthIndex`.
    var month: Int

    static var now: CalendarPlace { .init(day: Calendar.current.startOfDay(for: .now), month: MonthIndex.shared.index(of: .now)) }

    static var last: CalendarPlace {
        var place = now
        guard KeptPlace.keeps("calendar"), let kept = UserDefaults.standard.dictionary(forKey: key) else { return place }
        if let level = kept["level"] as? String { place.level = level }
        if let t = kept["day"] as? Double { place.day = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: t)) }
        if let m = kept["month"] as? Int, MonthIndex.shared.starts.indices.contains(m) { place.month = m }
        return place
    }

    func keep() {
        guard KeptPlace.keeps("calendar") else { return }
        let now = Self.now
        var kept: [String: Any] = ["level": level]
        // Noon: still the same day after a flight of a few time zones.
        if day != now.day { kept["day"] = day.addingTimeInterval(12 * 3600).timeIntervalSince1970 }
        if month != now.month { kept["month"] = month }
        UserDefaults.standard.set(kept, forKey: Self.key)
    }
}

extension View {
    /// Keeps the place once the calendar rests there, and at once when the app is left. `renewed`: the app
    /// is back, and "today" may be another day than when it was left.
    func keeps(_ place: CalendarPlace, renewed: @escaping (CalendarPlace) -> Void) -> some View {
        modifier(KeepsPlace(place: place, renewed: renewed))
    }
}

private struct KeepsPlace: ViewModifier {
    let place: CalendarPlace
    let renewed: (CalendarPlace) -> Void
    @State private var away: Date?
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .task(id: place) {
                // Scrolling goes through dozens of months: only where it ends is written.
                try? await Task.sleep(for: .milliseconds(400))
                if !Task.isCancelled { place.keep() }
            }
            .onChange(of: phase) { was, now in
                // Coming back goes through "inactive" too: by then today may be over.
                if was == .active { place.keep(); away = .now }
                guard now == .active, let left = away else { return }
                away = nil
                // Where nothing is kept, only another day moves it.
                if KeptPlace.keeps("calendar") || !Calendar.current.isDateInToday(left) { renewed(.last) }
            }
            .onDisappear { place.keep() }
    }
}
