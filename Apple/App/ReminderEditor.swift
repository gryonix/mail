import CoreLocation
import MapKit
import SwiftUI

/// The choice at the top of the sheet that makes a new item: an event or a reminder.
enum NewItemKind: String, CaseIterable, Identifiable {
    case event, reminder
    var id: String { rawValue }
    var title: String {
        switch self {
        case .event: String(localized: "Событие")
        case .reminder: String(localized: "Напоминание")
        }
    }
}

/// A new item from the calendar's plus: starts as an event, and turns into a
/// reminder when the person chooses so (what was typed in the title goes along).
struct NewItemSheet: View {
    let model: CalendarStore
    let draft: EventDraft
    /// The tap that made it fixed a time of day, not only a day.
    let hasTime: Bool
    let done: () -> Void
    @State private var kind = NewItemKind.event

    var body: some View {
        switch kind {
        case .event:
            EventEditorView(model: model, draft: draft, done: done, kind: $kind)
        case .reminder:
            ReminderEditorView(draft: reminder, done: done, kind: $kind)
        }
    }

    private var reminder: Reminder {
        let list = RemindersStore.shared.defaultList
        var r = Reminder(accountID: list?.accountID ?? "local", listID: list?.listID ?? "reminders")
        r.title = draft.title
        r.due = hasTime ? draft.start : Calendar.current.startOfDay(for: draft.start)
        r.dueAllDay = !hasTime
        return r
    }
}

struct ReminderEditorSheet: View {
    let draft: Reminder
    let done: () -> Void
    var body: some View { ReminderEditorView(draft: draft, done: done) }
}

struct NewReminderSheet: View {
    let draft: Reminder
    let done: () -> Void
    var body: some View { ReminderEditorView(draft: draft, done: done) }
}

/// The details of a reminder, laid out as Apple's Reminders does: the title and notes on a card; Date & Time
/// with switches whose rows open a calendar or a time wheel; the repeat and its end; then Organization
/// (list, flag, priority, tags, sub-tasks) and Places & People (the place it rings at).
struct ReminderEditorView: View {
    @State var draft: Reminder
    let done: () -> Void
    var kind: Binding<NewItemKind>?
    /// The list the reminder was in when it was opened, to move it from.
    @State private var originalKey: String?

    @State private var model = RemindersStore.shared
    @Environment(\.dismiss) private var dismiss
    @FocusState private var titleFocused: Bool
    @State private var working = false
    @State private var problem: String?
    @State private var confirmDelete = false
    @State private var showCalendar = false
    @State private var showClock = false
    @State private var choosingPlace = false
    @State private var urgent = false
    @State private var past = PastField()

    private var listColor: Color { model.list(draft.listKey)?.color ?? .blue }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Название", text: $draft.title, axis: .vertical)
                        .font(.title2)
                        .focused($titleFocused)
                        .pastField(past)
                        .listRowSeparator(.hidden)
                    TextField("Заметки", text: $draft.notes, axis: .vertical)
                        .lineLimit(1...10)
                        .listRowSeparator(.hidden)
                    if let letter = draft.letterID {
                        LetterLinkButton(messageID: letter, color: .blue) { done() }
                            .listRowSeparator(.hidden)
                            .disabled(draft.isNew)
                            .swipeActions { Button("Удалить", systemImage: "trash", role: .destructive) { draft.url = "" } }
                    } else {
                        TextField("URL", text: $draft.url).urlField()
                            .listRowSeparator(.hidden)
                    }
                }

                Section("Дата и время") {
                    switchRow(icon: "calendar", title: "Дата", value: draft.due == nil ? nil : longDay, isOn: hasDate) {
                        withAnimation(.smooth(duration: 0.3)) { showCalendar.toggle(); showClock = false }
                    }
                    if showCalendar, draft.due != nil {
                        DatePicker("", selection: dateBinding, displayedComponents: .date)
                            .datePickerStyle(.graphical)
                            .labelsHidden()
                            .tint(.blue)
                    }
                    switchRow(icon: "clock", title: "Время", value: draft.hasTime ? draft.due?.formatted(.dateTime.hour().minute()) : nil,
                              isOn: hasTime) {
                        withAnimation(.smooth(duration: 0.3)) { showClock.toggle(); showCalendar = false }
                    }
                    if showClock, draft.hasTime {
                        DatePicker("", selection: timeBinding, displayedComponents: .hourAndMinute)
                            #if os(iOS)
                            .datePickerStyle(.wheel)
                            #endif
                            .labelsHidden()
                            .frame(maxWidth: .infinity)
                        NavigationLink {
                            TimeZoneChooser(selection: $draft.timeZone)
                        } label: {
                            row(icon: "globe", title: "Часовой пояс") {
                                Text(TimeZoneChooser.city(draft.timeZone)).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if draft.hasTime {
                        HStack(spacing: 14) {
                            Image(systemName: "alarm.fill").foregroundStyle(.pink).frame(width: 30)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Срочно")
                                Text("Звонит как будильник, пока не остановите").font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle("", isOn: $urgent).labelsHidden()
                        }
                    }
                    if draft.hasTime {
                        Picker(selection: earlyBinding) {
                            ForEach(Self.early, id: \.self) { Text(Self.earlyTitle($0)).tag($0) }
                        } label: {
                            row(icon: "bell", title: "Ранее напоминание") { EmptyView() }
                        }
                        .pickerStyle(.menu)
                        .tint(.secondary)
                    }
                }

                if draft.due != nil {
                    Section {
                        Picker(selection: repeatBinding) {
                            Text(ReminderRepeat.never.title).tag(ReminderRepeat.never)
                            Divider()
                            ForEach(ReminderRepeat.details) { Text($0.title).tag($0) }
                            if draft.repeatKind == .other { Text(ReminderRepeat.other.title).tag(ReminderRepeat.other) }
                        } label: {
                            row(icon: "repeat", title: "Повтор") { EmptyView() }
                        }
                        .pickerStyle(.menu)
                        .tint(.secondary)
                        if !draft.rrule.isEmpty {
                            Picker(selection: endsBinding) {
                                Text("Никогда").tag(false)
                                Text("В дату").tag(true)
                            } label: {
                                row(icon: "repeat.badge.xmark", title: "Конец повтора") { EmptyView() }
                            }
                            .pickerStyle(.menu)
                        .tint(.secondary)
                            if draft.repeatEnd != nil {
                                DatePicker("Дата окончания", selection: endBinding, in: (draft.due ?? .now)..., displayedComponents: .date)
                            }
                        }
                    }
                }

                Section("Организация") {
                    NavigationLink {
                        ReminderListChooser(key: $draft.listKeyBinding)
                    } label: {
                        HStack(spacing: 14) {
                            ListBadge(color: listColor, size: 30, icon: model.list(draft.listKey)?.icon ?? "list.bullet")
                            Text("Список")
                            Spacer()
                            Text(model.list(draft.listKey)?.title ?? "").foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $draft.flagged.animation()) {
                        HStack(spacing: 14) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.orange)
                                Image(systemName: "flag.fill").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                            }
                            .frame(width: 30, height: 30)
                            Text("Флажок")
                        }
                    }
                    Picker(selection: $draft.priority) {
                        Text(ReminderPriority.none.title).tag(ReminderPriority.none)
                        Divider()
                        ForEach([ReminderPriority.low, .medium, .high]) { Text($0.title).tag($0) }
                    } label: {
                        row(icon: "exclamationmark", title: "Приоритет") { EmptyView() }
                    }
                    .pickerStyle(.menu)
                        .tint(.secondary)
                    // Apple gives these to its own app only: where they would be lost, they are not offered.
                    if SystemReminders.holdsAll(draft) { HStack(spacing: 14) {
                        Image(systemName: "number").foregroundStyle(.secondary).frame(width: 30)
                        TextField("Теги", text: tagsText)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                    } }
                    if !draft.isNew, !draft.uid.isEmpty, draft.parentUID.isEmpty, SystemReminders.holdsAll(draft) {
                        NavigationLink {
                            ReminderSubtasks(parent: draft)
                        } label: {
                            row(icon: "list.bullet.indent", title: "Подзадачи") {
                                let n = model.items.filter { $0.parentUID == draft.uid && $0.listKey == draft.listKey }.count
                                if n > 0 { Text("\(n)").foregroundStyle(.secondary) }
                            }
                        }
                    }
                    let parents = possibleParents
                    if !parents.isEmpty {
                        Picker(selection: $draft.parentUID) {
                            Text("Нет").tag("")
                            ForEach(parents) { Text($0.title.isEmpty ? String(localized: "Новое напоминание") : $0.title).tag($0.uid) }
                        } label: {
                            row(icon: "arrow.turn.down.right", title: "Подзадача для") { EmptyView() }
                        }
                        .pickerStyle(.menu)
                        .tint(.secondary)
                    }
                }

                Section("Места и люди") {
                    if let list = model.list(draft.listKey), model.isShared(list), !list.isSystem {
                        let people = model.people(of: list)
                        Menu {
                            Button { draft.assignee = ""; draft.assigneeName = "" } label: {
                                if draft.assignee.isEmpty { Label("Никому", systemImage: "checkmark") } else { Text("Никому") }
                            }
                            Divider()
                            ForEach(people, id: \.address) { p in
                                Button { draft.assignee = p.address; draft.assigneeName = p.name } label: {
                                    let title = p.name.isEmpty ? p.address : p.name
                                    if draft.assignee.caseInsensitiveCompare(p.address) == .orderedSame { Label(title, systemImage: "checkmark") } else { Text(title) }
                                }
                            }
                        } label: {
                            HStack(spacing: 14) {
                                if draft.assignee.isEmpty {
                                    Image(systemName: "person.crop.circle.badge.plus").foregroundStyle(.secondary).frame(width: 30)
                                } else {
                                    AssigneeMark(name: draft.assigneeName, address: draft.assignee, size: 30)
                                }
                                Text("Назначить").foregroundStyle(.primary)
                                Spacer()
                                Text(draft.assignee.isEmpty ? String(localized: "Никому") : (draft.assigneeName.isEmpty ? draft.assignee : draft.assigneeName))
                                    .foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    Toggle(isOn: placeBinding) {
                        row(icon: "location", title: "Место") {
                            if let p = draft.place { Text(p.title).font(.footnote).foregroundStyle(.blue).lineLimit(1) }
                        }
                    }
                    if draft.place != nil {
                        Picker("", selection: leavingBinding) {
                            Text("При прибытии").tag(false)
                            Text("При выходе").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        Button("Изменить место") { choosingPlace = true }
                    }
                }

                if let problem { Section { Text(problem).foregroundStyle(.red) } }
                if !draft.isNew {
                    Section {
                        Button("Удалить напоминание", role: .destructive) { confirmDelete = true }
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .formStyle(.grouped)
            .pastCard(past, title: "Из прошлых напоминаний", query: draft.title,
                      choices: titleFocused ? model.pastChoices(for: draft, field: past, list: true) { new in withAnimation(.smooth(duration: 0.25)) { draft = new } } : [])
            .toggleStyle(.switch)
            .navigationTitle("Подробности")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { close() }.accessibilityLabel("Отмена")
                }
                if let kind { ToolbarItem(placement: .principal) { KindPicker(kind: kind) } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(role: .confirm) { Task { await save() } }
                        .disabled(draft.title.trimmingCharacters(in: .whitespaces).isEmpty || working)
                        .accessibilityLabel("Готово")
                }
            }
            .confirmationDialog("Удалить это напоминание?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Удалить", role: .destructive) { model.delete(draft); close() }
            }
            .sheet(isPresented: $choosingPlace) { ReminderPlacePicker(place: $draft.place) }
        }
        .onAppear {
            urgent = ReminderExtras.shared.isUrgent(draft.id)
            if draft.isNew && draft.title.isEmpty { titleFocused = true }
            if originalKey == nil && !draft.isNew { originalKey = draft.listKey }
        }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 500, minHeight: 600, idealHeight: 720)
        #endif
    }

    // MARK: Rows

    /// A row with a grey mark in front, its title, and what it holds after it.
    private func row<Trailing: View>(icon: String, title: LocalizedStringKey, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 30)
            Text(title)
            Spacer(minLength: 8)
            trailing()
        }
    }

    /// A switch row as in Apple's Date & Time: title, the chosen value in blue under it; tapping the
    /// row (not the switch) opens or closes the picker under it.
    private func switchRow(icon: String, title: LocalizedStringKey, value: String?, isOn: Binding<Bool>,
                           tap: @escaping () -> Void) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let value { Text(value).font(.footnote).foregroundStyle(.blue) }
            }
            Spacer()
            Toggle("", isOn: isOn).labelsHidden()
        }
        .contentShape(Rectangle())
        .onTapGesture { if isOn.wrappedValue { tap() } }
    }

    private var longDay: String {
        guard let due = draft.due else { return "" }
        let cal = Calendar.current
        if cal.isDateInToday(due) || cal.isDateInTomorrow(due) || cal.isDateInYesterday(due) { return draft.dueDayText }
        return due.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
    }

    private func close() {
        done()
        dismiss()
    }

    private func save() async {
        working = true
        defer { working = false }
        draft.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if draft.due != nil || draft.place != nil { ReminderNotifier.askIfNeeded() }
        model.setUrgent(draft, urgent && draft.hasTime)
        if !draft.isNew, let from = originalKey, from != draft.listKey {
            if let message = await model.move(draft, fromList: from) { problem = message } else { close() }
            return
        }
        if let message = await model.save(draft) { problem = message } else { close() }
    }

    // MARK: Bindings

    private var hasDate: Binding<Bool> {
        Binding(get: { draft.due != nil }, set: { on in
            withAnimation(.smooth(duration: 0.3)) {
                if on {
                    draft.due = Calendar.current.startOfDay(for: .now)
                    draft.dueAllDay = true
                    showCalendar = true
                    showClock = false
                } else {
                    draft.due = nil
                    draft.dueAllDay = false
                    draft.alertMinutes = nil
                    draft.rrule = ""
                    showCalendar = false
                    showClock = false
                }
            }
        })
    }

    private var hasTime: Binding<Bool> {
        Binding(get: { draft.hasTime }, set: { on in
            withAnimation(.smooth(duration: 0.3)) {
                let cal = Calendar.current
                let due = draft.due ?? cal.startOfDay(for: .now)
                if on {
                    let hour = cal.isDateInToday(due) ? min(cal.component(.hour, from: .now) + 1, 23) : 9
                    draft.due = cal.date(bySettingHour: hour, minute: 0, second: 0, of: due) ?? due
                    draft.dueAllDay = false
                    showClock = true
                    showCalendar = false
                } else {
                    draft.due = cal.startOfDay(for: due)
                    draft.dueAllDay = true
                    draft.alertMinutes = nil
                    showClock = false
                }
            }
        })
    }

    /// Choosing another day keeps the time of day.
    private var dateBinding: Binding<Date> {
        Binding(get: { draft.due ?? .now }, set: { day in
            let cal = Calendar.current
            guard draft.hasTime, let old = draft.due else { draft.due = cal.startOfDay(for: day); return }
            let t = cal.dateComponents([.hour, .minute], from: old)
            draft.due = cal.date(bySettingHour: t.hour ?? 9, minute: t.minute ?? 0, second: 0, of: day) ?? day
        })
    }

    private var timeBinding: Binding<Date> {
        Binding(get: { draft.due ?? .now }, set: { draft.due = $0 })
    }

    /// Minutes of Apple's "Early Reminder" choices; -1 for none.
    private static let early = [-1, 5, 15, 30, 60, 120, 1440, 2880, 10080]

    private static func earlyTitle(_ minutes: Int) -> String {
        switch minutes {
        case -1: String(localized: "Нет")
        case 5: String(localized: "За 5 минут")
        case 15: String(localized: "За 15 минут")
        case 30: String(localized: "За 30 минут")
        case 60: String(localized: "За 1 час")
        case 120: String(localized: "За 2 часа")
        case 1440: String(localized: "За 1 день")
        case 2880: String(localized: "За 2 дня")
        case 10080: String(localized: "За 1 неделю")
        default: String(localized: "За \(minutes) мин")
        }
    }

    private var earlyBinding: Binding<Int> {
        Binding(get: {
            let m = draft.alertMinutes ?? -1
            return m <= 0 ? -1 : m
        }, set: { draft.alertMinutes = $0 < 0 ? nil : $0 })
    }

    private var repeatBinding: Binding<ReminderRepeat> {
        Binding(get: { draft.repeatKind }, set: { new in withAnimation { draft.repeatKind = new } })
    }

    private var endsBinding: Binding<Bool> {
        Binding(get: { draft.repeatEnd != nil }, set: { on in
            withAnimation {
                draft.repeatEnd = on ? Calendar.current.date(byAdding: .month, value: 1, to: draft.due ?? .now) : nil
            }
        })
    }

    private var endBinding: Binding<Date> {
        Binding(get: { draft.repeatEnd ?? .now }, set: { draft.repeatEnd = $0 })
    }

    private var placeBinding: Binding<Bool> {
        Binding(get: { draft.place != nil }, set: { on in
            if on { choosingPlace = true } else { withAnimation { draft.place = nil } }
        })
    }

    private var leavingBinding: Binding<Bool> {
        Binding(get: { draft.place?.leaving ?? false }, set: { draft.place?.leaving = $0 })
    }

    private var tagsText: Binding<String> {
        Binding(get: { draft.tags.map { "#" + $0 }.joined(separator: " ") }, set: { text in
            draft.tags = text.split(whereSeparator: { ",; ".contains($0) })
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " #")) }
                .filter { !$0.isEmpty }
        })
    }

    /// The top reminders of the same list this one can hang under (not when it has sub-tasks itself).
    private var possibleParents: [Reminder] {
        // One of Apple's becomes a sub-task only when it is made.
        guard draft.accountID != SystemReminders.account || draft.isNew && SystemReminders.holdsAll(draft) else { return [] }
        guard draft.uid.isEmpty || !model.items.contains(where: { $0.parentUID == draft.uid }) else { return [] }
        return model.items.filter { $0.listKey == draft.listKey && $0.parentUID.isEmpty && !$0.uid.isEmpty && $0.uid != draft.uid && !$0.completed }
    }
}

extension Reminder {
    /// The list as the editor's picker sees it ("account|list").
    var listKeyBinding: String {
        get { listKey }
        set {
            let parts = newValue.split(separator: "|", maxSplits: 1).map(String.init)
            if parts.count == 2 { accountID = parts[0]; listID = parts[1] }
        }
    }
}

// MARK: - Choosers

/// The lists a reminder can go to, by account, the chosen one ticked.
struct ReminderListChooser: View {
    @Binding var key: String
    @State private var model = RemindersStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            ForEach(groups, id: \.title) { group in
                Section(group.title) {
                    ForEach(group.lists) { list in
                        Button {
                            Haptics.play(.selection)
                            key = list.id
                            dismiss()
                        } label: {
                            HStack(spacing: 14) {
                                ListBadge(color: list.color, size: 30, icon: list.icon)
                                Text(list.title).foregroundStyle(.primary)
                                Spacer()
                                if key == list.id { Image(systemName: "checkmark").foregroundStyle(.blue).fontWeight(.semibold) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .navigationTitle("Список")
        .inlineNavigationTitle()
    }

    private var groups: [(title: String, lists: [ReminderList])] {
        var out: [(title: String, lists: [ReminderList])] = []
        for list in model.orderedLists where list.writable {
            if let i = out.firstIndex(where: { $0.title == list.accountTitle }) { out[i].lists.append(list) }
            else { out.append((list.accountTitle, [list])) }
        }
        return out
    }
}

/// The time zone of a reminder's time, chosen by city.
struct TimeZoneChooser: View {
    @Binding var selection: String
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    static func city(_ id: String) -> String {
        (id.split(separator: "/").last.map(String.init) ?? id).replacingOccurrences(of: "_", with: " ")
    }

    var body: some View {
        let all = TimeZone.knownTimeZoneIdentifiers.filter {
            search.isEmpty || Self.city($0).localizedCaseInsensitiveContains(search) || $0.localizedCaseInsensitiveContains(search)
        }
        List(all, id: \.self) { id in
            Button {
                selection = id
                dismiss()
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(Self.city(id)).foregroundStyle(.primary)
                        Text(id).font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if id == selection { Image(systemName: "checkmark").foregroundStyle(.blue) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .searchable(text: $search)
        .navigationTitle("Часовой пояс")
        .inlineNavigationTitle()
    }
}

/// The sub-tasks of a reminder: ticked off here, and new ones added at the bottom.
struct ReminderSubtasks: View {
    let parent: Reminder
    @State private var model = RemindersStore.shared
    @State private var adding = ""
    @FocusState private var focused: Bool

    private var tint: Color { model.list(parent.listKey)?.color ?? .blue }

    var body: some View {
        List {
            ForEach(model.items.filter { $0.parentUID == parent.uid && $0.listKey == parent.listKey }) { r in
                ReminderRowView(reminder: r, tint: tint)
                    .swipeActions { Button(role: .destructive) { model.delete(r) } label: { Label("Удалить", systemImage: "trash") } }
            }
            HStack(spacing: 12) {
                Circle().strokeBorder(Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1.6, dash: [2.5, 2.5]))
                    .frame(width: 24, height: 24)
                TextField("Добавить подзадачу", text: $adding)
                    .focused($focused)
                    .submitLabel(.next)
                    .onSubmit(add)
            }
        }
        .navigationTitle("Подзадачи")
        .inlineNavigationTitle()
    }

    private func add() {
        let text = adding.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        adding = ""
        var r = Reminder(accountID: parent.accountID, listID: parent.listID)
        r.title = text
        r.parentUID = parent.uid
        focused = true
        Task { if let m = await model.save(r) { model.notice = m } }
    }
}

/// A place for a reminder from Apple Maps: searched by name or address; it rings on arriving there or
/// on leaving it (on the iPhone and iPad, which know where they are).
struct ReminderPlacePicker: View {
    @Binding var place: ReminderPlace?
    /// Home or Work being given its address: the place found is kept as it, and used.
    var saving: SavedPlace?
    @Environment(\.dismiss) private var dismiss
    @State private var settingUp: SavedPlace?
    @State private var managing = false
    @State private var missed: String?
    @State private var completer = PlaceCompleter()
    @State private var text = ""
    @State private var leaving = false
    @State private var working = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Поиск места", text: $text).focused($focused)
                        if working { ProgressView().controlSize(.small) }
                    }
                }
                if saving == nil && text.isEmpty {
                    Section {
                        ForEach(SavedPlace.allCases) { kind in
                            Button { Task { await pick(kind) } } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: kind.symbol).font(.footnote.weight(.semibold)).foregroundStyle(.white)
                                        .frame(width: 30, height: 30).background(Circle().fill(kind == .current ? Color.blue : Color.gray))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(kind.title).foregroundStyle(.primary)
                                        if kind != .current {
                                            Text(kind.isSet ? kind.address : String(localized: "Задать адрес"))
                                                .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        ForEach(MyPlaces.shared.places) { own in
                            Button {
                                place = own.reminderPlace(leaving: leaving)
                                PlaceAlerts.allow()
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "mappin").font(.footnote.weight(.semibold)).foregroundStyle(.white)
                                        .frame(width: 30, height: 30).background(Circle().fill(Color.red))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(own.name).foregroundStyle(.primary)
                                        if !own.address.isEmpty { Text(own.address).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        Button { managing = true } label: { Label("Мои места…", systemImage: "mappin.and.ellipse") }
                        if let missed { Text(missed).font(.footnote).foregroundStyle(.red) }
                    }
                }
                Section {
                    Picker("", selection: $leaving) {
                        Text("При прибытии").tag(false)
                        Text("При выходе").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                } footer: {
                    #if os(macOS)
                    Text("Напоминание по месту срабатывает на iPhone и iPad.")
                    #endif
                }
                if let p = place {
                    Section("Выбрано") {
                        Label(p.title, systemImage: "mappin.circle.fill").foregroundStyle(.primary)
                    }
                }
                if !completer.results.isEmpty {
                    Section {
                        ForEach(completer.results, id: \.self) { c in
                            Button { Task { await choose(c) } } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "mappin.circle.fill").font(.title2).foregroundStyle(.red)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(c.title).foregroundStyle(.primary)
                                        if !c.subtitle.isEmpty { Text(c.subtitle).font(.footnote).foregroundStyle(.secondary) }
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .navigationTitle(saving?.title ?? String(localized: "Место"))
            .inlineNavigationTitle()
            .sheet(item: $settingUp) { kind in
                ReminderPlacePicker(place: $place, saving: kind)
            }
            .sheet(isPresented: $managing) { MyPlacesView() }
            // Home or Work was just given its address and chosen: this sheet is done too.
            .onChange(of: place) { _, new in
                if saving == nil, settingUp == nil, let new, SavedPlace.allCases.contains(where: { $0.title == new.title }) { dismiss() }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() }.accessibilityLabel("Отмена") }
                if place != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(role: .confirm) { place?.leaving = leaving; dismiss() }.accessibilityLabel("Готово")
                    }
                }
            }
            .onChange(of: text) { _, now in completer.search(now) }
            .onAppear {
                leaving = place?.leaving ?? false
                focused = true
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 420)
        #endif
    }

    private func choose(_ c: MKLocalSearchCompletion) async {
        working = true
        defer { working = false }
        guard let item = try? await MKLocalSearch(request: MKLocalSearch.Request(completion: c)).start().mapItems.first else { return }
        let at = item.location.coordinate
        if let saving {
            saving.remember(title: c.title, address: [c.title, c.subtitle].filter { !$0.isEmpty }.joined(separator: ", "), at: at)
            place = ReminderPlace(title: saving.title, latitude: at.latitude, longitude: at.longitude, radius: 100, leaving: leaving)
        } else {
            place = ReminderPlace(title: c.title, latitude: at.latitude, longitude: at.longitude, radius: 100, leaving: leaving)
        }
        PlaceAlerts.allow()
        dismiss()
    }

    /// Where the device is now, Home or Work; one not given yet asks for its address first.
    private func pick(_ kind: SavedPlace) async {
        missed = nil
        guard kind.isSet else { settingUp = kind; return }
        working = true
        defer { working = false }
        if let found = await kind.resolve(leaving: leaving) {
            place = found
            PlaceAlerts.allow()
            dismiss()
        } else {
            missed = kind == .current
                ? String(localized: "Не удалось узнать, где вы. Разрешите приложению доступ к геопозиции.")
                : String(localized: "Адрес не найден в Картах. Измените его в «Настройки» → «Напоминания».")
        }
    }
}

/// Asks once to know where the device is, which place alerts need.
@MainActor
enum PlaceAlerts {
    private static let manager = CLLocationManager()
    static func allow() {
        #if os(iOS)
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
        #endif
    }
}
