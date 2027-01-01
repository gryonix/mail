import Foundation
import Observation

/// Which notes belong to a day, out of the days on which each was used. Only arithmetic: no settings, no clock.
enum NoteHabitModel {
    struct Habit: Equatable {
        var id: String
        /// Used nearly every day, and not only on this day of the week.
        var daily: Bool
    }

    /// On two of the last three such days of the week, or on four of the last seven days.
    static func habits(on day: Date, uses: [String: [Date]], _ cal: Calendar = .current) -> [Habit] {
        let today = cal.startOfDay(for: day)
        return uses.compactMap { id, times -> (habit: Habit, weight: Double)? in
            let ages = Set(times.map { cal.dateComponents([.day], from: cal.startOfDay(for: $0), to: today).day ?? 0 })
            let week = (1...7).filter(ages.contains)
            if week.count >= 4 { return (Habit(id: id, daily: true), Double(week.count)) }
            let alike = [7, 14, 21].filter(ages.contains)
            guard alike.count >= 2 else { return nil }
            // What belongs to this day alone comes before what is used all the time.
            return (Habit(id: id, daily: false), 10 + Double(alike.count) - Double(week.count) / 7)
        }
        .sorted { ($0.weight, $1.habit.id) > ($1.weight, $0.habit.id) }.map(\.habit)
    }
}

/// Learns which notes are used on which days, for "My Day". It stays on the device; a note written on another one counts
/// by its own dates, which come along with it.
@MainActor @Observable
final class NoteHabits {
    static let shared = NoteHabits()
    private static let usesKey = "noteUses", hiddenKey = "noteHabitsHidden"
    private static let kept: TimeInterval = 30 * 86_400

    private var uses: [String: [Date]]
    private var hidden: Set<String>
    @ObservationIgnored private var plain: [String: String] = [:]
    @ObservationIgnored private var worked: (day: Date, uses: [String: [Date]], habits: [NoteHabitModel.Habit])?

    private init() {
        uses = UserDefaults.standard.data(forKey: Self.usesKey).flatMap { try? JSONDecoder().decode([String: [Date]].self, from: $0) } ?? [:]
        hidden = Set(UserDefaults.standard.stringArray(forKey: Self.hiddenKey) ?? [])
        #if DEBUG
        if let n = ProcessInfo.processInfo.environment["GM_UITEST_NOTE_HABIT"] { Task { await Self.pretend(n) } }
        #endif
    }

    /// Read for a while or written: once a day is enough.
    func used(_ id: String, at now: Date = .now) {
        guard uses[id]?.contains(where: { Calendar.current.isDate($0, inSameDayAs: now) }) != true else { return }
        uses[id, default: []].append(now)
        uses = uses.compactMapValues { days in
            let left = days.filter { $0 > now.addingTimeInterval(-Self.kept) }
            return left.isEmpty ? nil : left
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(uses), forKey: Self.usesKey)
    }

    func hide(_ id: String) {
        hidden.insert(id)
        UserDefaults.standard.set(hidden.sorted(), forKey: Self.hiddenKey)
    }

    struct Suggestion: Identifiable {
        let note: Note
        let reason: String
        var id: String { note.id }
    }

    /// The notes of a day: those that go with its events, then those the person usually takes up on such a day.
    func suggestions(on day: Date, events: [CalEvent]) -> [Suggestion] {
        let store = NotesStore.shared
        let alive = Dictionary(store.alive.filter { !hidden.contains($0.id) && !$0.isEmpty }.map { ($0.id, $0) }) { a, _ in a }
        var out: [Suggestion] = []
        for e in events where !e.isBirthday && !e.isHoliday && e.title.count > 3 {
            let named = words(e.title)
            guard let note = alive.values.filter({ Self.belongs(words($0.title), to: named) }).max(by: { $0.modified < $1.modified }), !out.contains(where: { $0.id == note.id }) else { continue }
            out.append(Suggestion(note: note, reason: String(localized: "К событию «\(e.title)»")))
        }
        let known = alive.reduce(into: [String: [Date]]()) { $0[$1.key] = (uses[$1.key] ?? []) + [$1.value.created, $1.value.modified] }
        // "My Day" is drawn anew with every change in the mail; the habits change once a day or with a note.
        let today = Calendar.current.startOfDay(for: day)
        if worked?.day != today || worked?.uses != known { worked = (today, known, NoteHabitModel.habits(on: day, uses: known)) }
        for h in worked?.habits ?? [] {
            guard let note = alive[h.id], !out.contains(where: { $0.id == h.id }) else { continue }
            let name = day.formatted(.dateTime.weekday(.wide))
            out.append(Suggestion(note: note, reason: h.daily ? String(localized: "Обычно каждый день") : String(localized: "Обычно в этот день: \(name)")))
        }
        return Array(out.prefix(3))
    }

    /// The title of the one stands in the title of the other as whole words.
    private static func belongs(_ a: String, to b: String) -> Bool {
        guard a.utf8.count > 5, b.utf8.count > 5, a.count > 5, b.count > 5 else { return false }
        return a.contains(b) || b.contains(a)
    }

    /// A title as plain words. Kept: "My Day" asks for every note's title with every change in the mail.
    private func words(_ title: String) -> String {
        if let known = plain[title] { return known }
        let made = " " + title.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
        if plain.count > 5000 { plain.removeAll() }
        plain[title] = made
        return made
    }

    #if DEBUG
    /// For the check: a note of that name, used on this day of the last two weeks.
    private static func pretend(_ title: String) async {
        let store = NotesStore.shared
        await store.load()
        let note = store.alive.first { $0.title == title } ?? store.new(lines: [NoteLine(.title, title), NoteLine(.check, "Milk"), NoteLine(.check, "Bread")])
        for n in [7, 14] { shared.used(note.id, at: .now.addingTimeInterval(-86_400 * Double(n))) }
    }
    #endif
}
