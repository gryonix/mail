import SwiftUI
import UserNotifications

/// How somebody was congratulated.
struct Greeting: Codable, Equatable {
    enum Way: String, Codable { case call, message, mail, other }
    var way: Way
    var at: Date
}

/// Whose birthday it is and who was congratulated already. The marks go to the person's other devices (`ICloudSync`),
/// so they are kept by name and day: a card has another id on every device.
@MainActor @Observable
final class Birthdays {
    static let shared = Birthdays()
    static let key = "birthdayGreetings"

    struct One: Identifiable, Equatable {
        let who: ContactBirthday
        let day: Date
        var id: String { "\(who.name)|\(who.month)-\(who.day)|\(Calendar.current.component(.year, from: day))" }
        var age: Int? { who.year.map { Calendar(identifier: .gregorian).component(.year, from: day) - $0 }.flatMap { $0 > 0 ? $0 : nil } }
        @MainActor var person: PersonItem? { PeopleStore.shared.person(who.id) }
        static func == (a: One, b: One) -> Bool { a.id == b.id && a.who.id == b.who.id }
    }

    private(set) var greeted: [String: Greeting] = [:]
    /// Called or written to from here just now: whether it worked, only the person knows.
    var asked: [String: Greeting.Way] = [:]

    private init() {
        reread()
        // Marked on another device.
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Birthdays.shared.reread() }
        }
    }

    private func reread() {
        let now = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: Greeting].self, from: $0) } ?? [:]
        if now != greeted { greeted = now }
    }

    /// The birthdays from the first day on, for so many days. None when their calendar is switched off.
    func from(_ first: Date, days: Int) -> [One] {
        let calendar = CalendarStore.shared, cal = Calendar.current, start = cal.startOfDay(for: first)
        guard !calendar.birthdaysHidden, let end = cal.date(byAdding: .day, value: days, to: start) else { return [] }
        let year = cal.component(.year, from: start)
        return calendar.birthdays.flatMap { b in
            // New Year may lie between.
            [year, year + 1].compactMap { b.event(in: $0, rgb: [])?.start }.filter { $0 >= start && $0 < end }.map { One(who: b, day: $0) }
        }
        .sorted { ($0.day, $0.who.name) < ($1.day, $1.who.name) }
    }

    func mark(_ id: String, name: String, _ way: Greeting.Way?) {
        asked[id] = nil
        greeted = greeted.filter { $0.value.at.timeIntervalSinceNow > -60 * 86_400 }
        greeted[id] = way.map { Greeting(way: $0, at: .now) }
        UserDefaults.standard.set(try? JSONEncoder().encode(greeted), forKey: Self.key)
        guard way != nil else { return DayBrief.changed() }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [BirthdayNotice.prefix + id])
        // The reminder to do it is done with it.
        let title = Self.wish(name), store = RemindersStore.shared
        for r in store.items where !r.completed && r.title == title { Task { await store.complete(id: r.id) } }
        DayBrief.changed()
    }

    static func wish(_ name: String) -> String { String(localized: "Поздравить: \(name)") }

    static func reminder(_ one: One, at date: Date?) -> Reminder {
        let list = RemindersStore.shared.defaultList
        var r = Reminder(accountID: list?.accountID ?? "local", listID: list?.listID ?? "reminders")
        r.title = wish(one.who.name)
        r.notes = ((one.person?.phones ?? []) + (one.person?.emails ?? [])).map(\.text).joined(separator: "\n")
        r.due = date
        return r
    }

    static func open(_ one: One) {
        Haptics.play(.selection)
        PeopleStore.shared.pendingOpen = one.who.id
        MailStore.shared.requestedTab = "contacts"
    }

    /// The page with the ideas for a present: the one there is, or a new one with a list to tick.
    static func present(_ one: One) {
        Haptics.play(.selection)
        let title = String(localized: "Подарок: \(one.who.name)"), notes = NotesStore.shared
        Task {
            await notes.load()
            let note = notes.alive.first { $0.title == title }
            if note == nil { notes.pendingWrite = true }
            notes.pendingOpen = note?.id ?? notes.new(lines: [NoteLine(.title, title), NoteLine(.check, "")]).id
            MailStore.shared.requestedTab = "notes"
        }
    }
}

/// In the afternoon of a birthday, to whoever has not congratulated yet: one notice, from which one can call or write.
@MainActor
enum BirthdayNotice {
    static let settingKey = "birthdayNotice"
    nonisolated static let prefix = "gm-birthday-", category = "gm-birthday"
    nonisolated static let call = "birthday-call", message = "birthday-message", done = "birthday-done"
    private static let hour = 17

    nonisolated static var categories: Set<UNNotificationCategory> {
        let call = UNNotificationAction(identifier: Self.call, title: String(localized: "Позвонить"), options: [.foreground], icon: .init(systemImageName: "phone"))
        let message = UNNotificationAction(identifier: Self.message, title: String(localized: "Сообщение"), options: [.foreground], icon: .init(systemImageName: "message"))
        let done = UNNotificationAction(identifier: Self.done, title: String(localized: "Уже поздравлено"), icon: .init(systemImageName: "checkmark.circle"))
        return [.init(identifier: category, actions: [call, message, done], intentIdentifiers: []), .init(identifier: category + "-plain", actions: [done], intentIdentifiers: [])]
    }

    /// The phone tells of it, not every device at once: the Mac only when none of the person's phones is known.
    private static var mine: Bool {
        #if os(iOS)
        true
        #else
        !DeviceSync.shared.devices.contains { $0.on && $0.system.hasPrefix("iOS") }
        #endif
    }

    static func plan() async {
        let center = UNUserNotificationCenter.current(), cal = Calendar.current
        let there = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(prefix) }
        let calendar = CalendarStore.shared
        // Nothing is read yet: what was planned before stays.
        guard !calendar.days.isEmpty else { return }
        var wanted: [String: (UNMutableNotificationContent, Date)] = [:]
        if mine, UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true {
            await PeopleStore.shared.load()
            for one in Birthdays.shared.from(.now, days: 14).prefix(5) where Birthdays.shared.greeted[one.id] == nil {
                guard let at = cal.date(bySettingHour: hour, minute: 0, second: 0, of: one.day), at > .now else { continue }
                let c = UNMutableNotificationContent()
                c.title = String(localized: "Сегодня день рождения: \(one.who.name)")
                c.body = String(localized: "Позвонить или написать?")
                c.sound = .default
                let phone = one.person?.phones.first?.text ?? ""
                c.categoryIdentifier = phone.isEmpty ? category + "-plain" : category
                c.userInfo = ["birthday": one.id, "name": one.who.name, "phone": phone, "screen": "day"]
                wanted[prefix + one.id] = (c, at)
            }
        }
        center.removePendingNotificationRequests(withIdentifiers: there.filter { wanted[$0] == nil })
        for (id, (c, at)) in wanted {
            let parts = cal.dateComponents([.year, .month, .day, .hour, .minute], from: at)
            try? await center.add(UNNotificationRequest(identifier: id, content: c, trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
        }
    }

    static func handle(_ action: String, id: String, name: String, phone: String) {
        switch action {
        case done: Birthdays.shared.mark(id, name: name, .other)
        case call where !phone.isEmpty: Birthdays.shared.asked[id] = .call; DayBrief.open(); PersonDo.call(phone)
        case message where !phone.isEmpty: Birthdays.shared.asked[id] = .message; DayBrief.open(); PersonDo.message([phone])
        default: DayBrief.open()
        }
    }
}

// MARK: In "My Day"

/// Somebody whose birthday is today: the picture, the ways to reach them, and the mark that it was done.
struct BirthdayCard: View {
    let one: Birthdays.One
    @State private var store = Birthdays.shared

    private var greeting: Greeting? { store.greeted[one.id] }

    var body: some View {
        let person = one.person
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Button { Birthdays.open(one) } label: {
                    HStack(spacing: 12) {
                        BirthdayFace(one: one, size: 52)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(one.who.name).font(.headline).lineLimit(2)
                            Text(line).font(.subheadline).foregroundStyle(.secondary).contentTransition(.opacity)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Открыть контакт")
                mark
            }
            if greeting == nil {
                HStack(spacing: 8) {
                    way("Позвонить", "phone.fill", person?.phones ?? []) { act(.call) { PersonDo.call($0) }($0) }
                    way("Сообщение", "message.fill", (person?.phones ?? []) + (person?.emails ?? [])) { act(.message) { PersonDo.message([$0]) }($0) }
                    way("\(PersonWords.mail)", "envelope.fill", MailStore.shared.accounts.isEmpty ? [] : person?.emails ?? []) { act(.mail) { MailStore.shared.compose(to: [$0]) }($0) }
                    later
                }
                .transition(.opacity)
                if let asked = store.asked[one.id] {
                    HStack(spacing: 8) {
                        Text(asked == .call ? "Дозвонились?" : "Отправили?").font(.subheadline)
                        Spacer(minLength: 8)
                        Button("Да") { set(asked) }.buttonStyle(.borderedProminent)
                        Button("Ещё нет") { Motion.run(Motion.smooth) { store.asked[one.id] = nil } }.buttonStyle(.bordered)
                    }
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .transition(.opacity)
                }
            }
        }
        .padding(.vertical, 4)
        .contextMenu { menu }
    }

    private var line: String {
        if let greeting {
            return switch greeting.way {
            case .call: String(localized: "Поздравлено по телефону")
            case .message, .mail: String(localized: "Поздравление отправлено")
            case .other: String(localized: "Поздравлено")
            }
        }
        return one.age.map { String(localized: "Сегодня исполняется \($0)") } ?? String(localized: "Сегодня день рождения")
    }

    /// The circle of a reminder: empty until it is done, then ticked.
    private var mark: some View {
        Menu {
            if greeting == nil {
                Button("По телефону", systemImage: "phone") { set(.call) }
                Button("Письменно", systemImage: "message") { set(.message) }
                Button("Лично", systemImage: "person.2") { set(.other) }
            } else {
                Button("Снять отметку", systemImage: "arrow.uturn.backward") { set(nil) }
            }
        } label: {
            Image(systemName: greeting == nil ? "circle" : "checkmark.circle.fill").font(.title2)
                .foregroundStyle(greeting == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.green))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.borderless)
        .fixedSize()
        .accessibilityLabel(greeting == nil ? "Отметить поздравление" : "Уже поздравлено")
        .accessibilityIdentifier("birthday.mark")
        .help("Отметить поздравление")
    }

    private var later: some View {
        Menu {
            ForEach(Snoozed.presets().filter { Calendar.current.isDateInToday($0.date) }, id: \.title) { c in Button(c.title) { remind(c.date) } }
            Button("Другое время") { MailStore.shared.remindingOf = LetterReminder(draft: Birthdays.reminder(one, at: .now.addingTimeInterval(3600))) }
        } label: { face("Напомнить", "bell.fill") }
        .menuIndicator(.hidden)
        .buttonStyle(.bordered)
        .buttonBorderShape(.roundedRectangle(radius: 12))
    }

    /// One number is used at once; of several one is chosen.
    @ViewBuilder
    private func way(_ title: LocalizedStringKey, _ symbol: String, _ values: [PersonItem.Value], _ run: @escaping (String) -> Void) -> some View {
        Group {
            if values.count > 1 {
                Menu {
                    ForEach(PersonLabels.byUse(values), id: \.self) { v in
                        Button { run(v.text) } label: { if v.label.isEmpty { Text(v.text) } else { Text(v.label); Text(v.text) } }
                    }
                } label: { face(title, symbol) }
                .menuOrder(.fixed)
                .menuIndicator(.hidden)
            } else {
                Button { if let v = values.first { run(v.text) } } label: { face(title, symbol) }
            }
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.roundedRectangle(radius: 12))
        .disabled(values.isEmpty)
    }

    private func face(_ title: LocalizedStringKey, _ symbol: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.body)
            Text(title).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, minHeight: 38)
    }

    @ViewBuilder private var menu: some View {
        Button("Открыть контакт", systemImage: "person.crop.circle") { Birthdays.open(one) }
        Button("Идеи подарка", systemImage: "gift") { Birthdays.present(one) }
        Button("Создать напоминание", systemImage: "checklist") { MailStore.shared.remindingOf = LetterReminder(draft: Birthdays.reminder(one, at: .now.addingTimeInterval(3600))) }
    }

    private func act(_ way: Greeting.Way, _ run: @escaping (String) -> Void) -> (String) -> Void {
        { to in
            Haptics.play(.tap)
            run(to)
            Motion.run(Motion.smooth) { store.asked[one.id] = way }
        }
    }

    private func set(_ way: Greeting.Way?) {
        Haptics.play(way == nil ? .selection : .success)
        Motion.run(Motion.smooth) { store.mark(one.id, name: one.who.name, way) }
    }

    private func remind(_ date: Date) {
        Haptics.play(.success)
        Task { await RemindersStore.shared.save(Birthdays.reminder(one, at: date)) }
    }
}

/// Somebody whose birthday comes in the next days, with a page for the present.
struct BirthdayRow: View {
    let one: Birthdays.One

    var body: some View {
        HStack(spacing: 12) {
            Button { Birthdays.open(one) } label: {
                HStack(spacing: 12) {
                    BirthdayFace(one: one, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(one.who.name).lineLimit(1)
                        Text(line).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            Button { Birthdays.present(one) } label: {
                Image(systemName: "gift").font(.title3).foregroundStyle(.tint).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Идеи подарка")
            .help("Идеи подарка")
        }
        .contextMenu {
            Button("Открыть контакт", systemImage: "person.crop.circle") { Birthdays.open(one) }
            Button("Идеи подарка", systemImage: "gift") { Birthdays.present(one) }
            Button("Создать напоминание", systemImage: "checklist") {
                let nine = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: one.day)
                MailStore.shared.remindingOf = LetterReminder(draft: Birthdays.reminder(one, at: nine))
            }
        }
    }

    private var line: String {
        let day = one.day.formatted(.dateTime.weekday(.wide).day().month(.wide))
        return one.age.map { "\(day) · \($0)" } ?? day
    }
}

private struct BirthdayFace: View {
    let one: Birthdays.One
    let size: CGFloat

    var body: some View {
        Group {
            if let p = one.person { PersonAvatar(person: p, size: size) } else {
                Monogram(letters: one.who.name.split(separator: " ").prefix(2).compactMap { $0.first.map(String.init) }.joined().uppercased(), size: size)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: "birthday.cake.fill").font(.system(size: size * 0.2)).foregroundStyle(.white).padding(size * 0.08)
                .background(.pink, in: .circle).overlay { Circle().strokeBorder(.background, lineWidth: 1.5) }.offset(x: 3, y: 3)
        }
        .accessibilityHidden(true)
    }
}

/// A note that belongs to the day, and why.
struct DayNoteRow: View {
    let one: NoteHabits.Suggestion

    var body: some View {
        Button {
            Haptics.play(.selection)
            NotesStore.shared.pendingOpen = one.id
            MailStore.shared.requestedTab = "notes"
        } label: {
            HStack(spacing: 12) {
                Image(systemName: one.note.isLocked ? "lock.fill" : "note.text").font(.title3).foregroundStyle(.yellow).frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(one.note.title).lineLimit(1)
                    Text(one.reason).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 8)
                if left > 0 { Label("\(left)", systemImage: "checklist").font(.subheadline).foregroundStyle(.secondary).labelStyle(.titleAndIcon).accessibilityLabel("Осталось: \(left)") }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { hide }
        #if os(iOS)
        .swipeActions(edge: .trailing) { hide.tint(.gray) }
        #endif
    }

    /// What is not ticked yet of its lists.
    private var left: Int { one.note.lines.filter { $0.kind == .check && !$0.done && !$0.text.isEmpty }.count }

    private var hide: some View {
        Button("Не предлагать", systemImage: "eye.slash") {
            Haptics.play(.selection)
            Motion.run(Motion.smooth) { NoteHabits.shared.hide(one.id) }
        }
    }
}
