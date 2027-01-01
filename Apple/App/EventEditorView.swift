import EventKit
import SwiftUI
import MapKit
import QuickLook
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// The editor and the page of an event, drawn here and not by the system.
/// The system's own screens are drawn by another process in the system's
/// language, not the app's: "New Event" stayed English in a Russian app, and
/// they cannot show an event that does not live in the system calendar. These
/// follow the app's language, and the same screens serve every source of events.

// MARK: - What is edited

enum RepeatChoice: String, CaseIterable, Identifiable {
    case never, daily, weekly, biweekly, monthly, yearly
    /// A rule the editor has no word for; kept as it is unless another is chosen.
    case other
    var id: String { rawValue }

    static let choosable: [RepeatChoice] = [.never, .daily, .weekly, .biweekly, .monthly, .yearly]

    var title: String {
        switch self {
        case .never: String(localized: "Никогда")
        case .daily: String(localized: "Каждый день")
        case .weekly: String(localized: "Каждую неделю")
        case .biweekly: String(localized: "Каждые 2 недели")
        case .monthly: String(localized: "Каждый месяц")
        case .yearly: String(localized: "Каждый год")
        case .other: String(localized: "Другое")
        }
    }

    var rule: EKRecurrenceRule? {
        switch self {
        case .never, .other: nil
        case .daily: EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil)
        case .weekly: EKRecurrenceRule(recurrenceWith: .weekly, interval: 1, end: nil)
        case .biweekly: EKRecurrenceRule(recurrenceWith: .weekly, interval: 2, end: nil)
        case .monthly: EKRecurrenceRule(recurrenceWith: .monthly, interval: 1, end: nil)
        case .yearly: EKRecurrenceRule(recurrenceWith: .yearly, interval: 1, end: nil)
        }
    }

    /// The repeat as an iCalendar rule, for a calendar server.
    var rruleText: String? {
        switch self {
        case .never, .other: nil
        case .daily: "FREQ=DAILY"
        case .weekly: "FREQ=WEEKLY"
        case .biweekly: "FREQ=WEEKLY;INTERVAL=2"
        case .monthly: "FREQ=MONTHLY"
        case .yearly: "FREQ=YEARLY"
        }
    }

    /// From a rule a calendar server sent; one with more in it than the editor can show is `.other`.
    init(rrule: String) {
        let parts = rrule.uppercased().split(separator: ";").map(String.init)
        guard !parts.isEmpty else { self = .never; return }
        var freq = "", interval = 1
        for p in parts {
            if p.hasPrefix("FREQ=") { freq = String(p.dropFirst(5)) }
            else if p.hasPrefix("INTERVAL="), let n = Int(p.dropFirst(9)) { interval = n }
            else { self = .other; return }
        }
        switch (freq, interval) {
        case ("DAILY", 1): self = .daily
        case ("WEEKLY", 1): self = .weekly
        case ("WEEKLY", 2): self = .biweekly
        case ("MONTHLY", 1): self = .monthly
        case ("YEARLY", 1): self = .yearly
        default: self = .other
        }
    }

    init(_ rules: [EKRecurrenceRule]?) {
        guard let rules, !rules.isEmpty else { self = .never; return }
        guard rules.count == 1, let r = rules.first, r.recurrenceEnd == nil,
              r.daysOfTheWeek == nil, r.daysOfTheMonth == nil, r.monthsOfTheYear == nil, r.setPositions == nil
        else { self = .other; return }
        switch (r.frequency, r.interval) {
        case (.daily, 1): self = .daily
        case (.weekly, 1): self = .weekly
        case (.weekly, 2): self = .biweekly
        case (.monthly, 1): self = .monthly
        case (.yearly, 1): self = .yearly
        default: self = .other
        }
    }
}

enum AlertChoice: Int, CaseIterable, Identifiable {
    /// Minutes before the start.
    case none = -1, atTime = 0, m5 = 5, m15 = 15, m30 = 30, h1 = 60, h2 = 120, d1 = 1440, d2 = 2880, w1 = 10080
    case other = -2
    /// "Time to leave": the travel time before the start.
    case leave = -3
    var id: Int { rawValue }

    static let choosable: [AlertChoice] = [.none, .atTime, .m5, .m15, .m30, .h1, .h2, .d1, .d2, .w1]

    var title: String {
        switch self {
        case .none: String(localized: "Нет")
        case .atTime: String(localized: "В момент события")
        case .m5: String(localized: "За 5 минут")
        case .m15: String(localized: "За 15 минут")
        case .m30: String(localized: "За 30 минут")
        case .h1: String(localized: "За 1 час")
        case .h2: String(localized: "За 2 часа")
        case .d1: String(localized: "За 1 день")
        case .d2: String(localized: "За 2 дня")
        case .w1: String(localized: "За неделю")
        case .other: String(localized: "Другое")
        case .leave: String(localized: "Пора выезжать")
        }
    }

    init(_ alarms: [EKAlarm]?) {
        guard let alarms, !alarms.isEmpty else { self = .none; return }
        guard alarms.count == 1, let a = alarms.first, a.absoluteDate == nil else { self = .other; return }
        let minutes = Int((-a.relativeOffset / 60).rounded())
        self = AlertChoice(rawValue: minutes) ?? .other
    }
}

/// A file chosen to go on an event.
struct DraftFile: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let mime: String
    let data: Data
}

/// An event as the editor holds it.
struct EventDraft: Identifiable {
    let id = UUID()
    /// The system's identifier when an existing event is edited.
    var eventID: String?
    /// For a repeating event, the turn that was opened.
    var occurrence: Date?
    var title = ""
    var location = ""
    var allDay = false
    var start: Date
    var end: Date
    var calendarID: String
    /// Where an existing event lived when it was opened: the calendar it can be moved from.
    var originalCalendarID: String?
    var repeatChoice = RepeatChoice.never
    var alert = AlertChoice.none
    /// The second alert and the private mark, when they are changed; nil leaves them as they are.
    var alert2: AlertChoice?
    var isPrivate: Bool?
    var notes = ""
    var url = ""
    /// Set when the event lives on a calendar server.
    var remote: RemoteRef?
    var isRepeating: Bool { repeatChoice != .never }
    /// The zone the times are meant in. `start` and `end` are wall-clock times
    /// that read the same in any zone; they are turned into instants when saved.
    var timeZoneID = TimeZone.current.identifier
    var travelMinutes = 0
    var files: [DraftFile] = []
    var existingFiles: [EventAttachment] = []
    var removedFiles: [String] = []
    /// Free or busy, when it is changed; nil leaves it as it is.
    var showsFree: Bool?
    /// The system's event as it was when it was opened (one at most): what differs from it is what is written.
    private(set) var opened: [EventDraft] = []

    var zone: TimeZone { TimeZone(identifier: timeZoneID) ?? .current }

    /// What the clock reads in `zone` at `date`, as a date on the device's clock.
    static func wall(_ date: Date, in zone: TimeZone) -> Date {
        guard zone != .current else { return date }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return Calendar.current.date(from: c) ?? date
    }

    /// The moment a device-clock reading means in `zone`.
    static func instant(_ wall: Date, in zone: TimeZone) -> Date {
        guard zone != .current else { return wall }
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: wall)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        return cal.date(from: c) ?? wall
    }

    /// A new event at a moment, an hour long, in the calendar the system suggests.
    @MainActor
    static func new(starting start: Date, model: CalendarStore) -> EventDraft {
        EventDraft(start: start, end: start.addingTimeInterval(Double(Prefs.newEventMinutes) * 60),
                   calendarID: model.defaultCalendarID)
    }

    /// A new event on a day: the next full hour for today, 09:00 for another day.
    @MainActor
    static func new(on day: Date, model: CalendarStore) -> EventDraft {
        let cal = Calendar.current
        let start: Date
        if cal.isDateInToday(day) {
            start = cal.date(bySettingHour: min(cal.component(.hour, from: .now) + 1, 23), minute: 0, second: 0, of: day) ?? day
        } else {
            start = cal.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
        }
        return new(starting: start, model: model)
    }

    init(start: Date, end: Date, calendarID: String) {
        self.start = start; self.end = end; self.calendarID = calendarID
    }

    /// An event of a calendar server, to be changed (or, with `remote` cleared, copied).
    init(remote e: CalEvent, start: Date? = nil, end: Date? = nil) {
        remote = e.remote
        occurrence = e.start
        title = e.title
        location = e.location
        allDay = e.allDay
        let cal = Calendar.current
        self.start = start ?? e.start
        // A whole-day event is held by its last day.
        self.end = end ?? (e.allDay ? cal.startOfDay(for: e.end) : e.end)
        calendarID = e.calendarID
        originalCalendarID = e.calendarID
        repeatChoice = RepeatChoice(rrule: e.remote?.rrule ?? "")
        if e.remote?.hasRepeat == true && (e.remote?.rrule ?? "").isEmpty { repeatChoice = .other }
        alert = AlertChoice(rawValue: e.remote?.alarmMinutes ?? -1) ?? .other
        notes = e.notes
        url = e.remote?.url ?? ""
        travelMinutes = e.remote?.travelMinutes ?? 0
        existingFiles = e.remote?.attachments ?? []
        // Opened as it is written (not dragged): the times read in the event's own zone.
        if start == nil, end == nil, !e.allDay, let id = e.remote?.timeZone, !id.isEmpty, let z = TimeZone(identifier: id), z != .current {
            timeZoneID = id
            self.start = Self.wall(e.start, in: z)
            self.end = Self.wall(e.end, in: z)
        }
    }

    init(_ e: EKEvent, occurrence: Date) {
        eventID = e.eventIdentifier
        self.occurrence = occurrence
        title = e.title ?? ""
        location = e.location ?? ""
        allDay = e.isAllDay
        start = e.startDate
        end = e.endDate ?? e.startDate
        calendarID = e.calendar.calendarIdentifier
        originalCalendarID = e.calendar.calendarIdentifier
        repeatChoice = RepeatChoice(e.recurrenceRules)
        alert = AlertChoice(e.alarms)
        notes = e.notes ?? ""
        url = e.url?.absoluteString ?? ""
        if !e.isAllDay, let z = e.timeZone, z != .current {
            timeZoneID = z.identifier
            start = Self.wall(e.startDate, in: z)
            end = Self.wall(e.endDate ?? e.startDate, in: z)
        }
        opened = [self]
    }
}

// MARK: - The editor

struct EventEditorView: View {
    let model: CalendarStore
    @State var draft: EventDraft
    let done: () -> Void
    /// A new item can turn into a reminder: the choice drawn on top.
    var kind: Binding<NewItemKind>?

    @Environment(\.dismiss) private var dismiss
    @FocusState private var titleFocused: Bool
    @State private var failed = false
    @State private var askSpan = false
    @State private var confirmDelete = false

    @State private var failMessage = String(localized: "Календарь не принял изменения. Проверьте, что в нём можно писать.")
    @State private var working = false

    private var isNew: Bool { draft.eventID == nil && draft.remote == nil }
    private var isRemote: Bool { CalendarStore.isRemote(draft.calendarID) }
    /// An event can be made anywhere, and an existing one moved to any calendar that takes writes.
    private var calendars: [CalInfo] { model.writableCalendars + model.writableRemoteCalendars }
    /// An existing event whose calendar was changed to one of another kind or server.
    private var isMoving: Bool {
        guard !isNew, let original = draft.originalCalendarID, original != draft.calendarID else { return false }
        return CalendarStore.isRemote(original) || isRemote
    }
    private var canSave: Bool { draft.end >= draft.start && !draft.calendarID.isEmpty }

    private enum Opened { case startDate, startTime, endDate, endTime }
    @State private var opened: Opened?
    @State private var datesOpen = false
    @State private var importing = false
    @State private var zoneSheet = false
    @State private var tooBig = false
    @State private var travel = TravelEstimator()
    @State private var past = PastField()

    private var pastChoices: [PastChoice] {
        guard isNew, titleFocused, past.picked != draft.title else { return [] }
        return model.pastEvents(like: draft.title).map { old in
            PastChoice(id: old.id, title: old.title, detail: model.pastDetail(draft, from: old), color: old.color) {
                past.picked = old.title
                withAnimation(.smooth(duration: 0.25)) { draft = model.fill(draft, from: old) }
            }
        }
    }

    static func travelChoices(including current: Int) -> [Int] {
        var list = [0, 5, 15, 30, 45, 60, 90, 120]
        if !list.contains(current) { list.append(current); list.sort() }
        return list
    }

    static func travelText(_ minutes: Int) -> String {
        minutes == 0 ? String(localized: "Нет") : Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }

    private var totalFileBytes: Int { draft.files.reduce(0) { $0 + $1.data.count } + draft.existingFiles.reduce(0) { $0 + Int($1.size) } }

    private func addFiles(_ urls: [URL]) {
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { continue }
            if totalFileBytes + data.count > 5_000_000 { tooBig = true; continue }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            draft.files.append(DraftFile(name: url.lastPathComponent, mime: mime, data: data))
        }
    }

    /// The files already on the event, the ones just chosen, and the row that adds more.
    @ViewBuilder private var attachmentRows: some View {
        ForEach(draft.existingFiles.filter { !draft.removedFiles.contains($0.name) }, id: \.name) { f in
            HStack(spacing: 12) {
                Image(systemName: "paperclip").foregroundStyle(.secondary).frame(width: 24)
                Text(f.name).lineLimit(1)
                Spacer()
                Button { draft.removedFiles.append(f.name) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
            }
            .padding(.vertical, 12)
            Divider().padding(.leading, 36)
        }
        ForEach(draft.files) { f in
            HStack(spacing: 12) {
                Image(systemName: "paperclip").foregroundStyle(.secondary).frame(width: 24)
                Text(f.name).lineLimit(1)
                Spacer()
                Button { draft.files.removeAll { $0.id == f.id } } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
            }
            .padding(.vertical, 12)
            Divider().padding(.leading, 36)
        }
        Button { importing = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "doc.on.doc").foregroundStyle(.secondary).frame(width: 24)
                Text("Добавить вложение…").foregroundStyle(.primary)
                Spacer()
            }
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Where each choosable calendar lives; an existing event keeps to its own kind of calendar.
    private var calendarSources: [CalSource] {
        let allowed = Set(calendars.map(\.id))
        return model.writableSources.compactMap { s in
            let list = s.calendars.filter { allowed.contains($0.id) }
            return list.isEmpty ? nil : CalSource(id: s.id, title: s.title, calendars: list)
        }
    }

    private var calendarColor: Color { calendars.first { $0.id == draft.calendarID }?.color ?? .accentColor }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 10) {
                        Capsule().fill(calendarColor).frame(width: 5)
                        VStack(spacing: 8) {
                            EditorCard {
                                TextField("Название", text: $draft.title)
                                    .font(.title3.weight(.semibold))
                                    .focused($titleFocused)
                                    .padding(.vertical, 14)
                            }
                            .pastField(past)
                            datesCard
                        }
                    }
                    EditorHeader("Место")
                    EditorCard {
                        PlaceField(text: $draft.location)
                    }
                    EditorHeader("Параметры")
                    EditorCard {
                        MenuRow(title: "Календарь", symbol: "calendar") {
                            ForEach(calendarSources) { source in
                                Section(source.title) {
                                    ForEach(source.calendars) { c in
                                        Toggle(isOn: Binding(get: { draft.calendarID == c.id }, set: { _ in draft.calendarID = c.id })) {
                                            Label { Text(model.menuTitle(c, in: source)) } icon: { ColorDot.image(c.rgb) }
                                        }
                                    }
                                }
                            }
                        } value: {
                            HStack(spacing: 6) {
                                Circle().fill(calendarColor).frame(width: 12, height: 12)
                                Text(calendarSources.lazy.compactMap { src in src.calendars.first { $0.id == draft.calendarID }.map { model.menuTitle($0, in: src) } }.first ?? "")
                            }
                        }
                    }
                    EditorCard {
                        MenuRow(title: "Напоминание", symbol: "bell") {
                            Picker("", selection: $draft.alert) {
                                ForEach(draft.alert == .other ? AlertChoice.choosable + [.other] : AlertChoice.choosable) { Text($0.title).tag($0) }
                            }
                            .pickerStyle(.inline).labelsHidden()
                        } value: { Text(draft.alert.title) }
                        if isRemote {
                            Divider().padding(.leading, 36)
                            MenuRow(title: "Время в пути", symbol: "car") {
                                Picker("", selection: $draft.travelMinutes) {
                                    ForEach(Self.travelChoices(including: draft.travelMinutes), id: \.self) { Text(Self.travelText($0)).tag($0) }
                                }
                                .pickerStyle(.inline).labelsHidden()
                                if !draft.location.isEmpty {
                                    TravelEstimateOptions(estimator: travel) { draft.travelMinutes = $0 }
                                }
                            } value: { Text(Self.travelText(draft.travelMinutes)) }
                            .task(id: draft.location) {
                                try? await Task.sleep(for: .milliseconds(600))
                                await travel.estimate(to: draft.location)
                            }
                        }
                    }
                    EditorHeader("Детали")
                    EditorCard {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "text.alignleft").foregroundStyle(.secondary).frame(width: 24).padding(.top, 14)
                            TextField("Заметки", text: $draft.notes, axis: .vertical).lineLimit(1...10).padding(.vertical, 14)
                        }
                        if isRemote {
                            Divider().padding(.leading, 36)
                            attachmentRows
                        }
                        Divider().padding(.leading, 36)
                        HStack(spacing: 12) {
                            Image(systemName: "link").foregroundStyle(.secondary).frame(width: 24)
                            TextField("Ссылка", text: $draft.url).urlField().padding(.vertical, 14)
                        }
                    }
                    if !isNew {
                        EditorCard {
                            Button("Удалить событие", role: .destructive) { confirmDelete = true }
                                .frame(maxWidth: .infinity).padding(.vertical, 14)
                                .confirmationDialog("Удалить событие?", isPresented: $confirmDelete, titleVisibility: .visible) {
                                    if draft.isRepeating {
                                        Button("Только это событие", role: .destructive) { remove(futures: false) }
                                        Button("Это и все будущие", role: .destructive) { remove(futures: true) }
                                    } else {
                                        Button("Удалить", role: .destructive) { remove(futures: false) }
                                    }
                                    Button("Отмена", role: .cancel) {}
                                }
                        }
                        .padding(.top, 10)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 30)
            }
            .scrollDismissesKeyboardIfAvailable()
            .pastCard(past, title: "Из прошлых событий", query: draft.title, choices: pastChoices)
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { addFiles(urls) }
            }
            .sheet(isPresented: $zoneSheet) { TimeZoneSheet(selection: $draft.timeZoneID) }
            .alert("Вложение слишком большое: всего не больше 5 МБ.", isPresented: $tooBig) {
                Button("Понятно", role: .cancel) {}
            }
            .navigationTitle(isNew ? "Новое событие" : "Событие")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if kind != nil && KindPicker.compactBar {
                        // With the Event | Reminder switch in the middle, the bar has room only for the
                        // round glyph buttons, as in Calendar.
                        CloseButton { dismiss(); done() }.accessibilityLabel("Отмена")
                    } else {
                        Button { dismiss(); done() } label: { Text("Отмена") }
                            .accessibilityLabel("Отмена")
                    }
                }
                if let kind {
                    ToolbarItem(placement: .principal) { KindPicker(kind: kind) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Group {
                    if kind != nil && KindPicker.compactBar {
                        ConfirmButton { save() }
                            .disabled(!canSave || working)
                            .accessibilityLabel("Сохранить")
                    } else {
                        Button { save() } label: { Text("Готово").fontWeight(.semibold) }
                            .disabled(!canSave || working)
                            .accessibilityLabel("Сохранить")
                    }
                    }
                    .confirmationDialog("Повторяющееся событие", isPresented: $askSpan, titleVisibility: .visible) {
                        Button("Только это событие") { commit(futures: false) }
                        Button("Это и все будущие") { commit(futures: true) }
                        Button("Отмена", role: .cancel) {}
                    }
                }
            }
            .onChange(of: draft.start) { old, new in
                // The end keeps its distance from the start.
                draft.end = new.addingTimeInterval(max(draft.end.timeIntervalSince(old), 0))
            }
            .onAppear { if isNew { titleFocused = true } }
            .alert("Не получилось сохранить", isPresented: $failed) {
                Button("Понятно", role: .cancel) {}
            } message: {
                Text(failMessage)
            }
        }
    }

    private func save() {
        if !isNew && draft.isRepeating && !isMoving { askSpan = true } else { commit(futures: false) }
    }

    private func commit(futures: Bool) {
        if isMoving {
            working = true
            Task {
                let message = await model.move(draft)
                working = false
                if let message {
                    Haptics.play(.failure)
                    failMessage = message
                    failed = true
                } else {
                    Haptics.play(.success)
                    dismiss(); done()
                }
            }
            return
        }
        if isRemote {
            working = true
            Task {
                let message = await model.saveRemote(draft, futures: futures)
                working = false
                if let message {
                    Haptics.play(.failure)
                    failMessage = message
                    failed = true
                } else {
                    Haptics.play(.success)
                    dismiss(); done()
                }
            }
            return
        }
        if model.save(draft, futures: futures) {
            Haptics.play(.success)
            dismiss(); done()
        } else {
            Haptics.play(.failure)
            failed = true
        }
    }

    private func remove(futures: Bool) {
        if draft.remote != nil {
            let stub = CalEvent(id: draft.remote?.href ?? "", eventID: "dav|" + (draft.remote?.uid ?? ""), title: draft.title,
                                start: draft.occurrence ?? draft.start, end: draft.end, allDay: draft.allDay, location: "", notes: "",
                                organizer: "", calendarID: draft.calendarID, rgb: [0.5, 0.5, 0.5], reply: .none,
                                isSpecial: false, editable: true, remote: draft.remote)
            Haptics.play(.weighty)
            dismiss(); done()
            model.deleteRemote(stub, futures: futures)
            return
        }
        guard let id = draft.eventID, let real = model.store.event(withIdentifier: id) else { return }
        do {
            try model.store.remove(real, span: futures ? .futureEvents : .thisEvent)
            model.noteChanged()
            Haptics.play(.weighty)
            dismiss(); done()
        } catch {
            failed = true
        }
    }
}

// MARK: - Look of the editor (as in Apple's Calendar)

/// A rounded card on the sheet, as Calendar draws each group of rows.
struct EditorCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .padding(.horizontal, PageLook.side)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill, in: RoundedRectangle(cornerRadius: PageLook.corner, style: .continuous))
    }
    @Environment(\.editorCardFill) private var fill
}

struct EditorHeader: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }
    var body: some View {
        Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.leading, 6).padding(.top, 12)
    }
}

/// An icon and a name, as a row's left side.
struct EditorLabel: View {
    let title: LocalizedStringKey
    let symbol: String
    init(_ title: LocalizedStringKey, _ symbol: String) { self.title = title; self.symbol = symbol }
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 24)
            Text(title)
        }
    }
}

/// A round dot in a calendar's colour, as a picture a menu draws in colour.
enum ColorDot {
    static func image(_ rgb: [Double]) -> Image {
        #if os(iOS)
        let size = CGSize(width: 20, height: 20)
        let rgb = EventColors.display(rgb)
        let ui = UIGraphicsImageRenderer(size: size).image { _ in
            UIColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1).setFill()
            UIBezierPath(ovalIn: CGRect(origin: .zero, size: size)).fill()
        }
        return Image(uiImage: ui.withRenderingMode(.alwaysOriginal))
        #else
        return Image(systemName: "circle.fill")
        #endif
    }
}

/// A row with a name on the left and the chosen value, grey with up-down arrows, on the right;
/// tapping it opens the list of choices as a menu.
struct MenuRow<Options: View, Value: View>: View {
    let title: LocalizedStringKey
    let symbol: String
    @ViewBuilder var options: Options
    @ViewBuilder var value: Value
    var body: some View {
        HStack {
            EditorLabel(title, symbol)
            Spacer(minLength: 8)
            Menu {
                options
            } label: {
                HStack(spacing: 6) {
                    value.lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold))
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 14)
    }
}

/// The Event | Reminder switch in the middle of the sheet's top bar.
struct KindPicker: View {
    @Binding var kind: NewItemKind
    var body: some View {
        Picker("", selection: $kind) {
            ForEach(NewItemKind.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        #if os(iOS)
        // As wide as its words, never wider than the room between the bar's buttons.
        .fixedSize()
        #else
        .frame(width: 250)
        #endif
    }

    /// The iPhone's bar is narrow: next to the switch its buttons are glyphs, not words.
    static var compactBar: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }
}

#if os(iOS)
/// The hour and minute wheels, the minutes five at a time, as in Calendar.
private struct MinuteWheel: UIViewRepresentable {
    @Binding var date: Date

    func makeUIView(context: Context) -> UIDatePicker {
        let p = UIDatePicker()
        p.datePickerMode = .time
        p.preferredDatePickerStyle = .wheels
        p.minuteInterval = 5
        p.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        return p
    }

    func updateUIView(_ p: UIDatePicker, context: Context) {
        if abs(p.date.timeIntervalSince(date)) > 1 { p.setDate(date, animated: false) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject {
        var parent: MinuteWheel
        init(_ parent: MinuteWheel) { self.parent = parent }
        @objc func changed(_ p: UIDatePicker) { parent.date = p.date }
    }
}
#endif

/// The list of time zones, searchable, with the offset of each.
struct TimeZoneSheet: View {
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var zones: [String] {
        let all = TimeZone.knownTimeZoneIdentifiers.sorted()
        guard !query.isEmpty else { return all }
        return all.filter { $0.replacingOccurrences(of: "_", with: " ").localizedCaseInsensitiveContains(query) }
    }

    private func offset(_ id: String) -> String {
        let s = TimeZone(identifier: id)?.secondsFromGMT() ?? 0
        return String(format: "GMT%+d:%02d", s / 3600, abs(s / 60) % 60)
    }

    var body: some View {
        NavigationStack {
            List(zones, id: \.self) { id in
                Button {
                    selection = id
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(id.replacingOccurrences(of: "_", with: " ")).foregroundStyle(.primary)
                            Text(offset(id)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if id == selection { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                }
            }
            .searchable(text: $query, prompt: Text("Поиск"))
            .navigationTitle("Часовой пояс")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button { dismiss() } label: { Text("Закрыть") } }
            }
        }
    }
}

/// A date or time as a grey pill, which opens its picker when tapped.
private struct Pill: View {
    let text: String
    let on: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(text).monospacedDigit()
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Color.primary.opacity(on ? 0.2 : 0.1), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

extension View {
    @ViewBuilder func scrollDismissesKeyboardIfAvailable() -> some View {
        #if os(iOS)
        scrollDismissesKeyboard(.interactively)
        #else
        self
        #endif
    }
}

extension EventEditorView {
    /// One line while closed; Starts, Ends, All-day and Repeat once opened.
    @ViewBuilder fileprivate var datesCard: some View {
        EditorCard {
            if !datesOpen {
                Button {
                    withAnimation { datesOpen = true }
                } label: {
                    HStack {
                        Text(draft.start, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated).year())
                        Spacer()
                        Text(draft.allDay ? String(localized: "Весь день") : timeRange)
                    }
                    .foregroundStyle(.primary)
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                dateRow("Начало", date: $draft.start, dateKey: .startDate, timeKey: .startTime)
                if opened == .startDate || opened == .startTime { picker(for: $draft.start, opened == .startTime) }
                Divider()
                dateRow("Конец", date: $draft.end, dateKey: .endDate, timeKey: .endTime)
                if opened == .endDate || opened == .endTime { picker(for: $draft.end, opened == .endTime, from: draft.start) }
                Divider()
                Toggle(isOn: $draft.allDay.animation()) { EditorLabel("Весь день", "rectangle.topthird.inset.filled") }
                    .padding(.vertical, 8)
                Divider().padding(.leading, 36)
                MenuRow(title: "Повтор", symbol: "repeat") {
                    Picker("", selection: $draft.repeatChoice) {
                        ForEach(draft.repeatChoice == .other ? RepeatChoice.choosable + [.other] : RepeatChoice.choosable) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                } value: { Text(draft.repeatChoice.title) }
            }
        }
    }

    private var timeRange: String {
        let cal = Calendar.current
        let t = draft.start.formatted(date: .omitted, time: .shortened)
        if cal.isDate(draft.start, inSameDayAs: draft.end) {
            return t + "–" + draft.end.formatted(date: .omitted, time: .shortened)
        }
        return t + "–" + draft.end.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

    @ViewBuilder
    private func dateRow(_ title: LocalizedStringKey, date: Binding<Date>, dateKey: Opened, timeKey: Opened) -> some View {
        HStack(spacing: 8) {
            Text(title)
            Spacer()
            Pill(text: date.wrappedValue.formatted(.dateTime.day().month(.abbreviated).year()), on: opened == dateKey) {
                withAnimation { opened = opened == dateKey ? nil : dateKey }
            }
            if !draft.allDay {
                Pill(text: date.wrappedValue.formatted(date: .omitted, time: .shortened), on: opened == timeKey) {
                    withAnimation { opened = opened == timeKey ? nil : timeKey }
                }
            }
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func picker(for date: Binding<Date>, _ time: Bool, from floor: Date? = nil) -> some View {
        Divider()
        if time {
            #if os(iOS)
            MinuteWheel(date: date).frame(maxWidth: .infinity).frame(height: 190)
            Divider()
            Button { zoneSheet = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "globe").foregroundStyle(.secondary).frame(width: 24)
                    Text("Часовой пояс").foregroundStyle(.primary)
                    Spacer(minLength: 12)
                    Text(draft.zone.localizedName(for: .standard, locale: .current) ?? draft.timeZoneID)
                        .foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            #else
            DatePicker("", selection: date, displayedComponents: .hourAndMinute).labelsHidden()
            #endif
        } else {
            DatePicker("", selection: date, displayedComponents: .date)
                .datePickerStyle(.graphical).labelsHidden().tint(.red)
        }
    }
}

// MARK: - The page of an event

struct EventDetailView: View {
    let model: CalendarStore
    let event: CalEvent
    let done: () -> Void
    /// Beside the event it belongs to (Mac): a click elsewhere closes it, so it has no button for that.
    var beside = false

    @State var real: EKEvent?
    @State var editing: EventDraft?
    @State private var systemReply = false
    @State var confirmDelete = false
    @State var moveProblem: String?
    @State private var answerProblem: String?
    @State private var alertChoice = AlertChoice.none
    @State private var scrolledPast = false
    @State private var travelMinutes = 0
    @State private var travel = TravelEstimator()
    /// Free or busy as just chosen on this page, before the calendar reads the event again.
    @State private var freeNow: Bool?
    /// The file being shown in Quick Look, and the one being read for it.
    @State private var preview: URL?
    @State private var openingFile: String?
    /// The Wallet tickets kept in the event.
    @State private var tickets: [WalletTicket] = []
    @State private var fileProblem: String?
    @Environment(\.openURL) private var openLink
    /// The answer just given on this page, before the calendar reads the event again.
    @State private var answered: CalEvent.Reply?
    @State private var answering = false
    @State private var skippedNow: Bool?
    @State private var snoozing: SnoozeTarget?
    @State private var alert2 = AlertChoice.none
    @State private var privateNow: Bool?
    @State private var comment = ""
    @State private var sentComment = ""
    @State private var proposing = false
    /// "Time to leave" was chosen and waits for the way to be found.
    @State private var leaveWaits = false
    @FocusState private var commentFocused: Bool

    #if os(macOS)
    /// The words and times as they are being changed on the page itself, and as they were (`MacEventPage`).
    @State var words: EventDraft?
    @State var before: EventDraft?
    @State var whenOpen = false
    @State var notesOpen = false
    #endif

    private var reply: CalEvent.Reply { answered ?? event.reply }

    private var stand: some View {
            Group {
                if event.remote != nil { remotePage } else if let real { page(real) } else if event.isBirthday {
                    ContentUnavailableView(event.title, systemImage: "gift.fill",
                                           description: Text(event.start, format: .dateTime.weekday(.wide).day().month(.wide).year()))
                } else {
                    ContentUnavailableView("Событие не найдено", systemImage: "calendar.badge.exclamationmark")
                }
            }
    }

    @ViewBuilder private var whole: some View {
        #if os(macOS)
        stand
        #else
        NavigationStack {
            stand
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    CloseButton { done() }
                }
                if scrolledPast {
                    ToolbarItem(placement: .principal) {
                        Text(event.title.isEmpty ? String(localized: "Без названия") : event.title)
                            .font(.headline).lineLimit(1)
                    }
                }
                if let real, event.remote == nil, event.editable || real.calendar.allowsContentModifications {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Изменить") { editing = EventDraft(real, occurrence: event.start) }
                    }
                }
                // An invitation is the organizer's: the person answers it, not edits it.
                if let r = event.remote, !r.readOnly, event.reply == .none {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Изменить") { editing = EventDraft(remote: model.current(event)) }
                    }
                }
            }
        }
        #endif
    }

    var body: some View {
        whole
        .onAppear { real = model.ekEvent(for: event) }
        .task { await loadTickets() }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // An invitation the app keeps: the three answers along the bottom, as in the system calendar.
            if event.remote != nil, event.reply != .none, !event.cancelled, event.end > .now { answerBar }
        }
        .sheet(isPresented: $proposing) {
            ProposeTimeSheet(event: event) { start, end in await model.propose(event, start: start, end: end) }
        }
        .onChange(of: travel.working) { _, busy in if !busy { leaveFound() } }
        .alert("Не получилось сохранить", isPresented: Binding(get: { moveProblem != nil }, set: { if !$0 { moveProblem = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: { Text(moveProblem ?? "") }
        .alert("Файл не открылся", isPresented: Binding(get: { fileProblem != nil }, set: { if !$0 { fileProblem = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: { Text(fileProblem ?? "") }
        .quickLookPreview($preview)
        .alert("Не получилось ответить", isPresented: Binding(get: { answerProblem != nil }, set: { if !$0 { answerProblem = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: { Text(answerProblem ?? "") }
        .sheet(item: $editing, onDismiss: { done() }) { draft in
            EventEditorView(model: model, draft: draft) { editing = nil }
        }
        #if os(iOS)
        .sheet(isPresented: $systemReply) {
            if let real { EventViewer(event: real) { systemReply = false }.ignoresSafeArea() }
        }
        #endif
    }

    private func page(_ e: EKEvent) -> some View {
        let cal = Calendar.current
        return cardPage(
            when: whenText(e, cal), repeatTitle: e.hasRecurrenceRules ? RepeatChoice(e.recurrenceRules).title : nil,
            calendarName: e.calendar.title, calendarEditable: event.editable || e.calendar.allowsContentModifications,
            canEdit: e.calendar.allowsContentModifications, canDelete: e.calendar.allowsContentModifications,
            url: e.url?.absoluteString, isRemoteEvent: false
        ) {
            #if os(iOS)
            if event.reply == .pending {
                EditorCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Вас пригласили. Ответ (принять, возможно, отклонить) даёт системное окно.", systemImage: "envelope.badge")
                            .font(.subheadline)
                        Button("Ответить…") { systemReply = true }
                    }
                    .padding(.vertical, 14)
                }
            }
            #endif
            peopleSection(
                organizer: e.organizer.map { person($0, status: "") },
                people: (e.attendees ?? []).filter { $0.url != e.organizer?.url }.map { person($0, status: statusName($0.participantStatus)) },
                me: Set((e.attendees ?? []).filter(\.isCurrentUser).map { address($0) }))
        }
    }

    /// Puts the event on another calendar at once, from its page.
    func changeCalendar(to id: String) {
        guard id != event.calendarID else { return }
        var draft: EventDraft
        if event.remote != nil {
            draft = EventDraft(remote: model.current(event))
        } else if let real {
            draft = EventDraft(real, occurrence: event.start)
        } else { return }
        draft.calendarID = id
        let across = CalendarStore.isRemote(event.calendarID) || CalendarStore.isRemote(id)
        Task {
            if across {
                if let message = await model.move(draft) { Haptics.play(.failure); moveProblem = message; return }
            } else if !model.save(draft, futures: false) {
                Haptics.play(.failure); moveProblem = String(localized: "Календарь не принял изменения. Проверьте, что в нём можно писать."); return
            }
            Haptics.play(.success)
            done()
        }
    }

    private func address(_ p: EKParticipant) -> String {
        p.url.absoluteString.replacingOccurrences(of: "mailto:", with: "", options: .caseInsensitive).removingPercentEncoding ?? ""
    }

    private func person(_ p: EKParticipant, status: String) -> EventPerson {
        EventPerson(name: p.name ?? "", email: address(p), status: status, optional: p.participantRole == .optional)
    }

    private func statusName(_ s: EKParticipantStatus) -> String {
        switch s {
        case .accepted: "ACCEPTED"
        case .declined: "DECLINED"
        case .tentative: "TENTATIVE"
        case .delegated: "DELEGATED"
        default: ""
        }
    }

    /// The organiser and the people asked, as the system calendar lists them.
    @ViewBuilder
    private func peopleSection(organizer: EventPerson?, people: [EventPerson], me: Set<String>) -> some View {
        #if os(macOS)
        MacEventPeople(organizer: organizer, people: people, others: ([organizer].compactMap(\.self) + people).map(\.email)
            .filter { $0.contains("@") && !me.contains($0) && !me.contains($0.lowercased()) }, leave: done)
        #else
        if organizer != nil || !people.isEmpty {
            if people.isEmpty { PageHeader("Организатор") } else { PageHeader("Приглашённые (\(people.count))") }
            EventPeopleCard(
                organizer: organizer, people: people,
                others: ([organizer].compactMap(\.self) + people).map(\.email)
                    .filter { $0.contains("@") && !me.contains($0) && !me.contains($0.lowercased()) }
            ) { addresses in
                // The letter opens over the main window: this page goes first.
                done()
                Task {
                    try? await Task.sleep(for: .milliseconds(600))
                    MailStore.shared.compose(to: addresses)
                }
            }
        }
        #endif
    }

    /// The question stands at the button that asked it.
    @ViewBuilder var deleteChoices: some View {
        let repeats = event.remote.map(\.hasRepeat) ?? (real?.hasRecurrenceRules == true)
        if repeats {
            Button("Только это событие", role: .destructive) { removeAsked(futures: false) }
            Button("Это и все будущие", role: .destructive) { removeAsked(futures: true) }
        } else {
            Button("Удалить", role: .destructive) { removeAsked(futures: false) }
        }
        Button("Отмена", role: .cancel) {}
    }

    private func removeAsked(futures: Bool) {
        if event.remote != nil { removeRemote(futures: futures) } else if let real { remove(real, futures: futures) }
    }

    /// The page of an event that lives on a calendar server.
    private var remotePage: some View {
        let cal = Calendar.current
        let r = event.remote
        let calendarName = model.sources.flatMap(\.calendars).first { $0.id == event.calendarID }?.title ?? ""
        return cardPage(
            when: whenText(start: event.start, end: event.end, allDay: event.allDay, cal),
            repeatTitle: r?.hasRepeat == true ? RepeatChoice(rrule: r?.rrule ?? "").title : nil,
            calendarName: calendarName, calendarEditable: r?.readOnly == false,
            canEdit: r?.readOnly == false, canDelete: r?.readOnly == false,
            url: (r?.url).flatMap { $0.isEmpty ? nil : $0 }, isRemoteEvent: true
        ) {
            if !event.attendees.isEmpty || !event.organizerEmail.isEmpty {
                let boss = event.organizerEmail.lowercased()
                let list = event.attendees.map { EventPerson(name: $0.name, email: $0.email, status: $0.status, optional: $0.role == "OPT-PARTICIPANT") }
                peopleSection(
                    organizer: boss.isEmpty ? nil : EventPerson(name: event.organizer, email: event.organizerEmail, status: ""),
                    people: list.filter { $0.email.lowercased() != boss }.map { p in
                        // The answer just given shows here at once.
                        guard let answered, CalendarStore.myAddresses.contains(p.email.lowercased()) else { return p }
                        var p = p
                        p.status = answered == .accepted ? "ACCEPTED" : answered == .tentative ? "TENTATIVE" : "DECLINED"
                        return p
                    },
                    me: CalendarStore.myAddresses)
            }
        }
    }

    // MARK: Invitation, people, the rest of what the event says

    /// Accept / Maybe / Decline in one glass capsule over the page, with the one given filled.
    private var answerBar: some View {
        let bar = HStack(spacing: 0) {
            answerButton(.accepted, "Принять")
            answerButton(.tentative, "Возможно")
            answerButton(.declined, "Отклонить")
        }
        .padding(5)
        return bar
            .frosted(.regular, in: Capsule())
            .padding(.horizontal, 11).padding(.top, 8)
    }

    private func answerButton(_ r: CalEvent.Reply, _ title: LocalizedStringKey) -> some View {
        let on = reply == r
        let tint: Color = r == .declined ? .red : (r == .tentative ? .orange : .green)
        return Button { answer(r) } label: {
            Text(title).lineLimit(1).minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity).frame(height: 38)
                .foregroundStyle(on ? Color.white : Color.primary)
                .background(on ? tint : Color.clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(answering)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func answer(_ r: CalEvent.Reply) {
        guard !answering else { return }
        answering = true
        let words = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { answering = false }
            let outcome = await model.respond(event, r, comment: words)
            if outcome.saved { withAnimation { answered = r }; sentComment = words }
            answerProblem = outcome.problem
        }
    }

    /// The files of a server event.
    @ViewBuilder
    var remoteFiles: some View {
        if let files = event.remote?.attachments, !files.isEmpty {
            PageHeader("Вложения")
            EditorCard {
                ForEach(Array(files.enumerated()), id: \.offset) { i, f in
                    if i > 0 { Divider().padding(.leading, 36) }
                    Button { open(f) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: EventFiles.symbol(f)).foregroundStyle(.secondary).frame(width: 24)
                            Text(f.name.isEmpty ? String(localized: "Файл") : f.name).lineLimit(1).foregroundStyle(.primary)
                            Spacer()
                            if openingFile == f.name {
                                ProgressView().controlSize(.small)
                            } else if f.size > 0 {
                                Text(ByteCountFormatter.string(fromByteCount: Int64(f.size), countStyle: .file)).foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Открыть файл")
                }
            }
        }
    }

    // MARK: The page of an event, the same for every event

    /// The system calendar's page: the title with the colour bar, the day and hours, a small
    /// strip of the day with the event on it, the options (calendar, alert, travel time), the
    /// details, and the delete button.
    /// "Skip": this one time raises no alert and no island. In the colour of the event's calendar; off once
    /// it is skipped (the small "Undo" brings it back) and when the event is already over.
    @ViewBuilder
    var skipButton: some View {
        let skipped = skippedNow ?? EventSkips.isSkipped(event)
        let over = event.end <= .now
        HStack(spacing: 10) {
            Button {
                EventSkips.set(event, skipped: true)
                skippedNow = true
                model.refreshAlerts()
                #if os(iOS)
                LiveEvents.scheduleSync(after: .milliseconds(200))
                #endif
                Haptics.play(.success)
            } label: {
                Label(skipped ? String(localized: "Пропущено") : String(localized: "Пропустить"), systemImage: skipped ? "checkmark" : "forward.end")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    // Inside the label, with its shape: the whole coloured field is the button. Put around
                    // the button, only the words took the touch.
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(event.color))
                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .opacity(skipped || over ? 0.4 : 1)
            .disabled(skipped || over)
            if !skipped && !over {
                // Rings again after the time chosen on the wheel; the event itself stays where it is.
                Button { snoozing = SnoozeTarget(event) } label: {
                    Label("Отложить", systemImage: "timer")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(event.color)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(event.color.opacity(0.18)))
                        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .snoozeWheel($snoozing)
            }
            if skipped {
                Button {
                    EventSkips.set(event, skipped: false)
                    skippedNow = false
                    model.refreshAlerts()
                    #if os(iOS)
                    LiveEvents.scheduleSync(after: .milliseconds(200))
                    #endif
                } label: {
                    Text("Вернуть")
                        .font(.subheadline)
                        .foregroundStyle(event.color)
                        .padding(.horizontal, 10).padding(.vertical, 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func cardPage<Extra: View>(
        when: String, repeatTitle: String?, calendarName: String, calendarEditable: Bool,
        canEdit: Bool, canDelete: Bool, url: String?, isRemoteEvent: Bool,
        @ViewBuilder extra: () -> Extra
    ) -> some View {
        #if os(macOS)
        macPage(when: when, repeatTitle: repeatTitle, calendarName: calendarName, canEdit: canEdit && event.reply == .none, canDelete: canDelete, url: url, isRemoteEvent: isRemoteEvent, extra: extra)
            .onAppear { loadOptions() }
        #else
        phonePage(when: when, repeatTitle: repeatTitle, calendarName: calendarName, calendarEditable: calendarEditable, canEdit: canEdit, canDelete: canDelete,
                  url: url, isRemoteEvent: isRemoteEvent, extra: extra)
        #endif
    }

    #if os(iOS)
    private func phonePage<Extra: View>(
        when: String, repeatTitle: String?, calendarName: String, calendarEditable: Bool,
        canEdit: Bool, canDelete: Bool, url: String?, isRemoteEvent: Bool,
        @ViewBuilder extra: () -> Extra
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 11) {
                    Capsule().fill(event.color).frame(width: 6)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(event.title.isEmpty ? String(localized: "Без названия") : event.title)
                            .font(.title.weight(.bold))
                        Text(when)
                        if let repeatTitle {
                            Label(repeatTitle, systemImage: "repeat").font(.subheadline).foregroundStyle(.secondary)
                        }
                        if let zoneName { Label(zoneName, systemImage: "globe").font(.subheadline).foregroundStyle(.secondary) }
                    }
                    .padding(.vertical, 3)
                    Spacer(minLength: 0)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 22)
                if event.cancelled {
                    EditorCard {
                        Label("Организатор отменил это событие.", systemImage: "xmark.octagon").foregroundStyle(.red)
                            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                    }
                }
                skipButton.padding(.top, 4)
                if !tickets.isEmpty { WalletTicketsCard(tickets: tickets) { EmptyView() } }
                let phone = EventText.phone(in: [event.location, event.notes])
                if !event.location.isEmpty || phone != nil {
                    PageHeader("Место")
                    if let phone { EventPhoneCard(number: phone) }
                    if !event.location.isEmpty { EventLocationCard(address: event.location) }
                }
                if !event.allDay {
                    EventMiniDay(event: event, others: model.days[Calendar.current.startOfDay(for: event.start)] ?? [])
                        .padding(.top, 10)
                }
                extra()
                PageHeader("Параметры")
                if isRemoteEvent, event.reply != .none, !event.cancelled, !event.allDay, event.end > .now, event.remote?.hasRepeat == false {
                    EditorCard {
                        Button { proposing = true } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "calendar.badge.clock").font(.system(size: 20)).foregroundStyle(.secondary).frame(width: 26)
                                Text("Предложить другое время")
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                if !calendarName.isEmpty {
                    EditorCard { calendarOption(current: calendarName, editable: calendarEditable) }
                }
                optionsCard(canEdit: canEdit, isRemoteEvent: isRemoteEvent)
                if isRemoteEvent { remoteFiles }
                if !event.notes.isEmpty || url != nil {
                    PageHeader("Детали")
                    EditorCard {
                        if !event.notes.isEmpty { ExpandableNotes(text: event.notes) }
                        if let url, let link = URL(string: url) {
                            if !event.notes.isEmpty { Divider() }
                            if let letter = LetterLink.messageID(in: link) {
                                LetterLinkButton(messageID: letter) { done() }
                            } else {
                                Link(destination: link) {
                                    Label(url, systemImage: "link")
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                                }
                                .tint(.red)
                            }
                        }
                    }
                }
                if answers { commentCard }
                // An invitation is declined, not deleted, as in the system calendar.
                if canDelete, !answers {
                    EditorCard {
                        Button(role: .destructive) { confirmDelete = true } label: {
                            Text("Удалить событие").foregroundStyle(.red).frame(maxWidth: .infinity, minHeight: 52)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .confirmationDialog("Удалить событие?", isPresented: $confirmDelete, titleVisibility: .visible) { deleteChoices }
                    }
                    .padding(.top, 20)
                }
            }
            .padding(.horizontal, 16)
            // The answers stand over the end of the page.
            .padding(.bottom, answers ? 100 : 30)
        }
        .eventPageBackground()
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 70 } action: { _, v in scrolledPast = v }
        .onAppear { loadOptions() }
    }
    #endif

    /// An invitation the person can still answer here.
    var answers: Bool { event.remote != nil && event.reply != .none && !event.cancelled && event.end > .now }

    /// The zone the event is written in, when it is not the phone's.
    var zoneName: String? {
        guard let tz = event.remote?.timeZone, !tz.isEmpty, !event.allDay, let zone = TimeZone(identifier: tz),
              zone.secondsFromGMT(for: event.start) != TimeZone.current.secondsFromGMT(for: event.start) else { return nil }
        return zone.localizedName(for: .generic, locale: .current) ?? tz
    }

    /// Busy or free, the alerts, the way there and private, one under another in one card.
    func optionsCard(canEdit: Bool, isRemoteEvent: Bool) -> some View {
        let exchange = CalendarStore.isExchange(event)
        return EditorCard {
            if isRemoteEvent {
                PageMenuRow(title: "Показывать как", symbol: "hand.raised", enabled: canEdit) {
                    Picker("", selection: Binding(get: { freeNow ?? event.showsFree }, set: { changeOptions(free: $0) })) {
                        Text("Занят").tag(false)
                        Text("Свободен").tag(true)
                    }
                    .pickerStyle(.inline).labelsHidden()
                } value: {
                    Text((freeNow ?? event.showsFree) ? String(localized: "Свободен") : String(localized: "Занят"))
                }
                PageDivider()
            }
            alertRow(alertChoice, enabled: canEdit) { a in
                if a == .leave { chooseLeave() } else { leaveWaits = false; changeOptions(alert: a) }
            }
            if isRemoteEvent, !exchange, alertChoice != .none || alert2 != .none {
                PageDivider()
                alertRow(alert2, enabled: canEdit, second: true) { changeOptions(second: $0) }
            }
            ForEach(Array(extraAlerts.enumerated()), id: \.offset) { _, text in
                PageDivider()
                HStack {
                    PageLabel("Оповещение", "bell")
                    Spacer(minLength: 8)
                    Text(text).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(minHeight: PageLook.row)
            }
            // On an invitation "time to leave" stands among the alerts, as in the system calendar.
            if isRemoteEvent, event.reply == .none {
                PageDivider()
                PageMenuRow(title: "Время в пути", symbol: "car", enabled: canEdit) {
                    Picker("", selection: Binding(get: { travelMinutes }, set: { changeOptions(travel: $0) })) {
                        ForEach(EventEditorView.travelChoices(including: travelMinutes), id: \.self) { Text(EventEditorView.travelText($0)).tag($0) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                    if !event.location.isEmpty {
                        TravelEstimateOptions(estimator: travel) { changeOptions(travel: $0) }
                    }
                } value: { Text(EventEditorView.travelText(travelMinutes)) }
            }
            if isRemoteEvent, !exchange {
                PageDivider()
                Toggle(isOn: Binding(get: { privateNow ?? event.remote?.isPrivate ?? false }, set: { changeOptions(hidden: $0) })) {
                    PageLabel("Частное", "eye")
                }
                .disabled(!canEdit)
                .frame(minHeight: PageLook.row)
            }
        }
        .task(id: event.location) {
            if canEdit, isRemoteEvent, !event.location.isEmpty { await travel.estimate(to: EventPlace(event.location).query) }
        }
    }

    private func alertRow(_ current: AlertChoice, enabled: Bool, second: Bool = false, choose: @escaping (AlertChoice) -> Void) -> some View {
        var list = AlertChoice.choosable
        if !second, event.remote != nil, !event.allDay, !event.location.isEmpty { list.insert(.leave, at: 1) }
        if !list.contains(current) { list.append(current) }
        return PageMenuRow(title: "Оповещение", symbol: "bell", enabled: enabled) {
            Picker("", selection: Binding(get: { current }, set: choose)) {
                ForEach(list) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline).labelsHidden()
        } value: {
            if !second, leaveWaits { ProgressView().controlSize(.small) } else { Text(current.title) }
        }
    }

    /// "Time to leave": the alert goes off as long before the start as the way takes by car.
    private func chooseLeave() {
        if travelMinutes > 0 { changeOptions(alert: .leave); return }
        if travel.denied { moveProblem = String(localized: "Нет доступа к геопозиции"); return }
        leaveWaits = true
        if travel.needsPermission { travel.allow() } else if !travel.working { leaveFound() }
    }

    private func leaveFound() {
        guard leaveWaits else { return }
        leaveWaits = false
        guard let m = travel.minutes[.car] ?? travel.minutes[.transit] ?? travel.minutes[.walk] else {
            Haptics.play(.failure)
            moveProblem = String(localized: "Маршрут не найден")
            return
        }
        changeOptions(alert: .leave, travel: TravelEstimator.rounded(m))
    }

    /// What goes to the organiser along with the answer. Sent again when it is changed after answering.
    var commentCard: some View {
        EditorCard {
            HStack(spacing: 16) {
                Image(systemName: "bubble.left").font(.system(size: 20)).foregroundStyle(.secondary).frame(width: 26)
                TextField("Комментарий организатору", text: $comment)
                    .focused($commentFocused)
                    .submitLabel(.send)
                    .onSubmit { if reply != .pending, comment != sentComment { answer(reply) } }
            }
            .frame(minHeight: PageLook.row)
        }
    }

    /// The calendar row in the card's style: a menu of calendars that take writes when it can change.
    @ViewBuilder
    private func calendarOption(current: String, editable: Bool) -> some View {
        if editable {
            PageMenuRow(title: "Календарь", symbol: "calendar") {
                ForEach(model.writableSources) { source in
                    Section(source.title) {
                        ForEach(source.calendars) { c in
                            Toggle(isOn: Binding(get: { c.id == event.calendarID }, set: { _ in changeCalendar(to: c.id) })) {
                                Label { Text(model.menuTitle(c, in: source)) } icon: { ColorDot.image(c.rgb) }
                            }
                        }
                    }
                }
            } value: {
                HStack(spacing: 6) { Circle().fill(event.color).frame(width: 12, height: 12); Text(current) }
            }
        } else {
            HStack {
                PageLabel("Календарь", "calendar")
                Spacer()
                HStack(spacing: 6) { Circle().fill(event.color).frame(width: 12, height: 12); Text(current) }
                    .foregroundStyle(.secondary)
            }
            .frame(minHeight: PageLook.row)
        }
    }

    /// Alerts after the first one, as the system calendar lists them each on its own row.
    private var extraAlerts: [String] {
        guard event.remote == nil, let alarms = real?.alarms, alarms.count > 1 else { return [] }
        return alarms.dropFirst().map { a in
            if a.absoluteDate != nil { return AlertChoice.other.title }
            let m = Int((-a.relativeOffset / 60).rounded())
            return AlertChoice(rawValue: m)?.title ?? AlertChoice.other.title
        }
    }

    private var draftOfThis: EventDraft? {
        if event.remote != nil { return EventDraft(remote: model.current(event)) }
        if let real { return EventDraft(real, occurrence: event.start) }
        return nil
    }

    /// Opens a file of the event: one kept in it in Quick Look (it can be shared or saved from there),
    /// one it only links to in the browser.
    private func open(_ f: EventAttachment) {
        guard let r = event.remote, openingFile == nil else { return }
        openingFile = f.name
        Task {
            defer { openingFile = nil }
            do {
                let file = try MailStore.shared.engine.calendarAttachment(accountId: r.accountID, calendarId: r.calendarID, href: r.href, name: f.name)
                if !file.url.isEmpty {
                    if let link = URL(string: file.url) { openLink(link) }
                    return
                }
                let url = try EventFiles.write(file)
                if !WalletPresenter.open(url, mime: file.mime) { preview = url }
            } catch {
                Haptics.play(.failure)
                fileProblem = MailStore.shared.message(for: error)
            }
        }
    }

    /// Reads the tickets among the event's own files, to show them on its page with Wallet's button.
    private func loadTickets() async {
        #if os(iOS)
        guard let r = event.remote else { return }
        let names = r.attachments.filter { $0.size > 0 && WalletTicket.isTicket(name: $0.name, mime: $0.mime) }.map(\.name)
        var seen: Set<String> = []
        tickets = names.prefix(10).compactMap {
            try? MailStore.shared.engine.calendarAttachment(accountId: r.accountID, calendarId: r.calendarID, href: r.href, name: $0).data
        }.flatMap(WalletTicket.read).filter { seen.insert($0.id).inserted }
        #endif
    }

    private func loadOptions() {
        guard let d = draftOfThis else { return }
        let now = model.current(event).remote
        alertChoice = d.alert
        travelMinutes = d.travelMinutes
        // An alert as long before the start as the way takes is "time to leave".
        if now != nil, travelMinutes > 0, now?.alarmMinutes == travelMinutes { alertChoice = .leave }
        alert2 = now?.alarm2Minutes.map { AlertChoice(rawValue: $0) ?? .other } ?? .none
        comment = now?.myComment ?? ""
        sentComment = comment
    }

    /// An alert or travel time chosen on the page is kept at once, as in the system calendar.
    private func changeOptions(alert: AlertChoice? = nil, second: AlertChoice? = nil, travel: Int? = nil, free: Bool? = nil, hidden: Bool? = nil) {
        guard var d = draftOfThis else { return }
        // The event as it was opened does not know what was changed here since: all of it is written together.
        d.alert = alertChoice
        d.travelMinutes = travelMinutes
        if event.remote != nil, !CalendarStore.isExchange(event) { d.alert2 = alert2; d.isPrivate = privateNow }
        d.showsFree = freeNow
        if let second { d.alert2 = second; alert2 = second }
        if let hidden { d.isPrivate = hidden; privateNow = hidden }
        if let alert { d.alert = alert; alertChoice = alert }
        if let travel { d.travelMinutes = travel; travelMinutes = travel }
        if let free { d.showsFree = free; freeNow = free }
        Task {
            if event.remote != nil {
                let leaves = alertChoice == .leave
                // Only what was chosen now: the rest is taken from the event as it stands.
                if let message = await model.change(event, { now in
                    if let alert { now.alert = alert } else if leaves { now.alert = .leave }
                    if let second { now.alert2 = second }
                    if let travel { now.travelMinutes = travel }
                    if let free { now.showsFree = free }
                    if let hidden { now.isPrivate = hidden }
                }) { Haptics.play(.failure); moveProblem = message; freeNow = nil; privateNow = nil; loadOptions(); return }
            } else if !model.save(d, futures: false) {
                Haptics.play(.failure)
                moveProblem = String(localized: "Календарь не принял изменения. Проверьте, что в нём можно писать.")
                loadOptions()
                return
            }
            Haptics.play(.success)
        }
    }

    private func removeRemote(futures: Bool) {
        Haptics.play(.weighty)
        done()
        model.deleteRemote(event, futures: futures)
    }

    private func whenText(_ e: EKEvent, _ cal: Calendar) -> String {
        whenText(start: e.startDate ?? event.start, end: e.endDate ?? (e.startDate ?? event.start), allDay: e.isAllDay, cal)
    }

    func whenText(start: Date, end: Date, allDay: Bool, _ cal: Calendar) -> String {
        if allDay {
            let last = end.addingTimeInterval(-1)
            if cal.isDate(start, inSameDayAs: last) { return start.formatted(.dateTime.weekday(.wide).day().month(.wide).year()) }
            return "\(start.formatted(.dateTime.day().month(.wide))) – \(last.formatted(.dateTime.day().month(.wide).year()))"
        }
        if cal.isDate(start, inSameDayAs: end) {
            return "\(start.formatted(.dateTime.weekday(.wide).day().month(.wide).year()))\n\(start.formatted(.dateTime.hour().minute()))–\(end.formatted(.dateTime.hour().minute()))"
        }
        return "\(start.formatted(.dateTime.day().month(.abbreviated).hour().minute())) – \(end.formatted(.dateTime.day().month(.abbreviated).year().hour().minute()))"
    }

    private func remove(_ e: EKEvent, futures: Bool) {
        do {
            try model.store.remove(e, span: futures ? .futureEvents : .thisEvent)
            model.noteChanged()
            Haptics.play(.weighty)
            done()
        } catch {
            Haptics.play(.failure)
        }
    }
}


/// The files of an event as the page shows and opens them.
enum EventFiles {
    static func symbol(_ f: EventAttachment) -> String {
        if f.size == 0 { return "link" }
        if WalletTicket.isTicket(name: f.name, mime: f.mime) { return "wallet.pass" }
        let type = UTType(mimeType: f.mime) ?? UTType(filenameExtension: (f.name as NSString).pathExtension)
        if type?.conforms(to: .pdf) == true { return "doc.richtext" }
        if type?.conforms(to: .image) == true { return "photo" }
        if type?.conforms(to: .movie) == true { return "film" }
        if type?.conforms(to: .audio) == true { return "waveform" }
        if type?.conforms(to: .archive) == true { return "doc.zipper" }
        return "doc"
    }

    /// The file put where Quick Look can read it: a folder of its own under the caches, under its own
    /// name (with the extension its type has, when the name has none). Old ones go when the system
    /// clears the caches.
    static func write(_ file: EventAttachmentFile) throws -> URL {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EventFiles", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var name = file.name.replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = "file" }
        if (name as NSString).pathExtension.isEmpty, let ext = UTType(mimeType: file.mime)?.preferredFilenameExtension {
            name += "." + ext
        }
        let url = folder.appendingPathComponent(name)
        try file.data.write(to: url)
        return url
    }
}
