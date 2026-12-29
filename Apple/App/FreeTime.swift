import NaturalLanguage
import SwiftUI

/// Hours nothing stands in: from the calendars into a letter ("when could we meet?").
struct FreeSlot: Identifiable, Hashable {
    let start: Date
    let end: Date
    var id: Date { start }
}

enum FreeTime {
    /// The hours of a working day in which somebody would meet.
    static let startsKey = "freeTimeFrom", endsKey = "freeTimeTo", lengthKey = "freeTimeLength"
    static var from: Int { UserDefaults.standard.object(forKey: startsKey) as? Int ?? 9 }
    static var to: Int { UserDefaults.standard.object(forKey: endsKey) as? Int ?? 18 }
    /// Minutes a meeting needs at least.
    static var length: Int { UserDefaults.standard.object(forKey: lengthKey) as? Int ?? 60 }

    /// What keeps the person: not a day-long note, a birthday, a reminder, nor what was called off, declined or marked free.
    static func keepsBusy(_ e: CalEvent) -> Bool {
        !e.allDay && !e.cancelled && !e.showsFree && !e.isSpecial && !e.isBirthday && e.reminderDone == nil && e.reply != .declined && e.end > e.start
    }

    /// The gaps of the next `count` working days, each day with what it has; days without a gap are left out.
    static func slots(busy: [(start: Date, end: Date)], now: Date = .now, count: Int = 7, from: Int = Self.from, to: Int = Self.to,
                      length: Int = Self.length, calendar cal: Calendar = .current) -> [(day: Date, slots: [FreeSlot])] {
        var out: [(Date, [FreeSlot])] = []
        let busy = busy.sorted { $0.start < $1.start }
        // Not the hour that has begun: the letter has to be read first.
        let soonest = quarter(now.addingTimeInterval(3600), cal)
        var day = cal.startOfDay(for: now)
        for _ in 0..<30 where out.count < count {
            defer { day = cal.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400) }
            guard !cal.isDateInWeekend(day), let opens = cal.date(bySettingHour: from, minute: 0, second: 0, of: day),
                  let closes = to >= 24 ? cal.date(byAdding: .day, value: 1, to: day) : cal.date(bySettingHour: to, minute: 0, second: 0, of: day) else { continue }
            var at = max(opens, soonest)
            var found: [FreeSlot] = []
            func add(until end: Date) { if end.timeIntervalSince(at) >= Double(length) * 60 { found.append(FreeSlot(start: at, end: end)) } }
            for b in busy where b.end > at && b.start < closes {
                add(until: b.start)
                at = max(at, quarter(b.end, cal))
            }
            add(until: closes)
            if !found.isEmpty { out.append((day, found)) }
        }
        return out
    }

    /// Up to the next quarter of an hour: nobody offers 10:07.
    private static func quarter(_ d: Date, _ cal: Calendar) -> Date {
        let minute = cal.dateInterval(of: .minute, for: d)?.start ?? d, over = cal.component(.minute, from: minute) % 15
        let start = minute < d ? minute.addingTimeInterval(60) : minute
        let rest = minute < d ? (over + 1) % 15 : over
        return rest == 0 ? start : start.addingTimeInterval(Double(15 - rest) * 60)
    }

    @MainActor static func read(days: Int = 45) async -> [(start: Date, end: Date)] {
        let model = CalendarStore.shared
        if model.loadedYears == nil { Task { await model.start() } }
        for _ in 0..<60 where model.loadedYears == nil { try? await Task.sleep(for: .milliseconds(100)) }
        let now = Date.now
        return await model.busyEvents(from: now, to: now.addingTimeInterval(Double(days) * 86_400)).filter(keepsBusy).map { ($0.start, $0.end) }
    }

    // MARK: Words

    /// The language the letter is written in, out of those the app speaks; its own when that cannot be told.
    static func language(of letter: String) -> String {
        let own = Bundle.main.preferredLocalizations.first ?? "en"
        let text = letter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > 20 else { return own }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(text.prefix(2000)))
        guard let (language, sure) = recognizer.languageHypotheses(withMaximum: 1).first, sure > 0.6 else { return own }
        let known = Bundle.main.localizations.filter { $0 != "Base" }
        return known.first { $0 == language.rawValue } ?? known.first { $0.hasPrefix(language.rawValue + "-") } ?? own
    }

    /// One line for each day, in the words of the letter's language.
    static func text(_ slots: [FreeSlot], language: String, calendar cal: Calendar = .current) -> String {
        guard !slots.isEmpty else { return "" }
        let bundle = Bundle.main.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)) ?? .main
        // The words of that language, the clock the person has.
        let region = Locale.current.region?.identifier
        var parts = Locale.Components(identifier: language)
        if let region { parts.region = Locale.Region(region) }
        parts.hourCycle = Locale.current.hourCycle
        let locale = Locale(components: parts)
        var style = Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide).locale(locale)
        style.timeZone = cal.timeZone
        var clock = Date.FormatStyle.dateTime.hour().minute().locale(locale)
        clock.timeZone = cal.timeZone
        let lines = Dictionary(grouping: slots) { cal.startOfDay(for: $0.start) }.sorted { $0.key < $1.key }.map { day, list in
            day.formatted(style) + ": " + list.sorted { $0.start < $1.start }.map { "\($0.start.formatted(clock))–\($0.end.formatted(clock))" }.joined(separator: ", ")
        }
        let intro = bundle.localizedString(forKey: "Мне удобно:", value: nil, table: nil)
        return intro + "\n" + lines.map { "• " + $0 }.joined(separator: "\n") + "\n"
    }
}

/// The free hours of the coming days, to tick those that go into the letter.
struct FreeTimeSheet: View {
    /// What tells the language: the letter being answered, or what is written so far.
    let letter: String
    let insert: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage(FreeTime.startsKey) private var from = 9
    @AppStorage(FreeTime.endsKey) private var to = 18
    @AppStorage(FreeTime.lengthKey) private var length = 60
    @State private var busy: [(start: Date, end: Date)]?
    @State private var off: Set<Date> = []
    @State private var on: Set<Date> = []

    private var days: [(day: Date, slots: [FreeSlot])] { busy.map { FreeTime.slots(busy: $0, from: from, to: to, length: length) } ?? [] }

    /// The first three days are offered from the start.
    private func isChosen(_ s: FreeSlot, _ days: [(day: Date, slots: [FreeSlot])]) -> Bool {
        on.contains(s.start) || !off.contains(s.start) && days.prefix(3).contains { $0.slots.contains(s) }
    }

    var body: some View {
        let days = self.days
        NavigationStack {
            Form {
                Section {
                    Picker("С", selection: $from) { ForEach(0..<24, id: \.self) { h in Text(hour(h)).tag(h) } }
                    Picker("До", selection: $to) { ForEach(1..<25, id: \.self) { h in Text(hour(h)).tag(h) } }
                    Picker("Не короче", selection: $length) {
                        ForEach([15, 30, 45, 60, 90, 120], id: \.self) { m in
                            Text(Duration.seconds(m * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))).tag(m)
                        }
                    }
                }
                ForEach(days, id: \.day) { day in
                    Section(day.day.formatted(.dateTime.weekday(.wide).day().month(.wide))) {
                        ForEach(day.slots) { s in
                            Button {
                                Haptics.play(.selection)
                                if isChosen(s, days) { on.remove(s.start); off.insert(s.start) } else { off.remove(s.start); on.insert(s.start) }
                            } label: {
                                HStack {
                                    Text((s.start..<s.end).formatted(.interval.hour().minute())).foregroundStyle(.primary)
                                    Spacer()
                                    if isChosen(s, days) { Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold) }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isChosen(s, days) ? .isSelected : [])
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .overlay {
                if busy == nil { ProgressView() }
                else if days.isEmpty { ContentUnavailableView("Свободного времени нет", systemImage: "calendar") }
            }
            .navigationTitle("Свободное время")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    let chosen = days.flatMap(\.slots).filter { isChosen($0, days) }
                    Button("Добавить") {
                        insert(FreeTime.text(chosen, language: FreeTime.language(of: letter)))
                        dismiss()
                    }
                    .disabled(chosen.isEmpty)
                }
            }
        }
        .task { busy = await FreeTime.read() }
        #if os(macOS)
        .frame(width: 420, height: 560)
        #endif
    }

    private func hour(_ h: Int) -> String {
        let cal = Calendar.current, day = cal.startOfDay(for: .now)
        return (cal.date(bySettingHour: h % 24, minute: 0, second: 0, of: day) ?? day).formatted(date: .omitted, time: .shortened)
    }
}
