import EventKit
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications
#if os(iOS)
import EventKitUI
#endif

// MARK: - The system's own event screens (iPhone and iPad: the reply to an invitation)

#if os(iOS)

/// The system's event view: details, edit, delete, and the reply to an
/// invitation. It is not drawn again here; the person already knows it.
struct EventViewer: UIViewControllerRepresentable {
    let event: EKEvent
    let done: () -> Void

    func makeUIViewController(context: Context) -> UINavigationController {
        let viewer = EKEventViewController()
        viewer.event = event
        viewer.allowsEditing = true
        viewer.allowsCalendarPreview = true
        viewer.delegate = context.coordinator
        viewer.navigationItem.leftBarButtonItem = UIBarButtonItem(
            systemItem: .done, primaryAction: UIAction { _ in done() })
        return UINavigationController(rootViewController: viewer)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    final class Coordinator: NSObject, EKEventViewDelegate {
        let done: () -> Void
        init(done: @escaping () -> Void) { self.done = done }
        func eventViewController(_ controller: EKEventViewController, didCompleteWith action: EKEventViewAction) {
            // Deleting or responding closes the screen; plain "done" is the button.
            done()
        }
    }
}

#endif

private struct EventSheet: View {
    let model: CalendarStore
    let event: CalEvent
    let done: () -> Void

    var body: some View {
        // A reminder drawn among the events opens as a reminder.
        if let reminder = RemindersStore.shared.reminder(forEventID: event.eventID) {
            ReminderCard(reminderID: reminder.id, done: done)
        } else {
            EventDetailView(model: model, event: event, done: done).handoff(event: event)
        }
    }
}

extension View {
    /// Opens the system's event screen over this view for the given event.
    func calendarEventSheet(model: CalendarStore, event: Binding<CalEvent?>) -> some View {
        sheet(item: event) { e in
            EventSheet(model: model, event: e) { event.wrappedValue = nil }
                #if os(macOS)
                .presentationBackground(.ultraThinMaterial)
                #endif
                .grown(Grow.event(e))
        }
    }
}

// MARK: - Which calendars show

/// The colours the system calendar names, in its order.
/// The tick of a calendar in a list, as the system calendar draws it. On the
/// iPhone a circle: filled with the calendar's colour and a thin white check when
/// shown, only a thin ring of the colour when hidden. On the Mac the small square
/// box of the sidebar, in the calendar's colour the same way.
struct CalCheckbox: View {
    let on: Bool
    let color: Color

    var body: some View {
        #if os(macOS)
        ZStack {
            if on {
                RoundedRectangle(cornerRadius: 3.5, style: .continuous).fill(color)
                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
            } else {
                RoundedRectangle(cornerRadius: 3.5, style: .continuous).strokeBorder(color, lineWidth: 1.2)
            }
        }
        .frame(width: 14, height: 14)
        #else
        ZStack {
            if on {
                Circle().fill(color)
                Image(systemName: "checkmark").font(.system(size: 12, weight: .regular)).foregroundStyle(.white)
            } else {
                Circle().strokeBorder(color, lineWidth: 1.5)
            }
        }
        .frame(width: 23, height: 23)
        #endif
    }
}

enum CalendarPalette {
    /// The seven standard colours, the same as `EventColors.standard` (iOS's system colours from iOS 26 on).
    static let named: [(name: LocalizedStringKey, rgb: [Double])] = [
        ("Красный", [1.000, 0.220, 0.235]),   // #FF383C
        ("Оранжевый", [1.000, 0.553, 0.157]), // #FF8D28
        ("Жёлтый", [1.000, 0.800, 0.000]),    // #FFCC00
        ("Зелёный", [0.204, 0.780, 0.349]),   // #34C759
        ("Синий", [0.000, 0.533, 1.000]),     // #0088FF
        ("Фиолетовый", [0.796, 0.188, 0.878]), // #CB30E0
        ("Коричневый", [0.675, 0.498, 0.369]), // #AC7F5E
    ]

    static func index(of rgb: [Double]) -> Int? {
        let shown = display(rgb)
        return named.firstIndex { zip($0.rgb, shown).allSatisfy { abs($0 - $1) < 0.03 } }
    }

    static func display(_ rgb: [Double]) -> [Double] { EventColors.display(rgb) }
}

/// What the screen of one calendar edits: an existing one, or a new one.
private enum CalendarEditing: Identifiable {
    case edit(CalInfo)
    case add
    var id: String {
        switch self {
        case .edit(let c): c.id
        case .add: "new"
        }
    }
}

/// The accounts whose calendars are folded away in the list of calendars; it stays so.
enum FoldedAccounts {
    static let key = "calendarFoldedAccounts"
    static func holds(_ raw: String, _ id: String) -> Bool { raw.split(separator: "\n").contains { $0 == id } }
    static func set(_ raw: String, _ id: String, folded: Bool) -> String {
        (raw.split(separator: "\n").map(String.init).filter { $0 != id } + (folded ? [id] : [])).joined(separator: "\n")
    }
}

/// As the system calendar's own "Calendars": the accounts with their calendars,
/// a tick to show or hide each, and (i) for the name and colour.
struct CalendarsSheet: View {
    @Bindable var model: CalendarStore
    @Environment(\.dismiss) private var dismiss
    @AppStorage(FoldedAccounts.key) private var folded = ""
    @State private var editing: CalendarEditing?
    @State private var subscribing = false

    var body: some View {
        NavigationStack {
            List {
                FocusNote(kind: .calendars)
                #if os(iOS)
                Section {
                    NavigationLink("Dynamic Island") { IslandSettingsView(model: model) }
                }
                #endif
                ForEach(model.sources) { source in
                    Section {
                        if !FoldedAccounts.holds(folded, source.id) {
                            ForEach(source.calendars) { cal in row(cal) }
                        }
                    } header: {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                folded = FoldedAccounts.set(folded, source.id, folded: !FoldedAccounts.holds(folded, source.id))
                            }
                        } label: {
                            HStack {
                                Text(source.title)
                                Spacer()
                                Image(systemName: "chevron.down")
                                    .rotationEffect(.degrees(FoldedAccounts.holds(folded, source.id) ? -90 : 0))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Section {
                    Button { editing = .add } label: {
                        Label("Добавить календарь", systemImage: "plus.circle")
                    }
                    .foregroundStyle(.primary)
                    Button { subscribing = true } label: {
                        Label("Подписаться на календарь", systemImage: "calendar.badge.plus")
                    }
                    .foregroundStyle(.primary)
                }
                if !model.newEventCalendars.isEmpty {
                    Section {
                        DefaultCalendarPicker()
                    } footer: {
                        Text("Сюда попадают новые события, если в самом событии не выбран другой календарь.")
                    }
                }
                #if os(macOS)
                Section { Toggle("Показывать отклонённые", isOn: $model.showDeclined) }
                #endif
            }
            .navigationTitle("Календари")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    CloseButton { dismiss() }
                }
            }
        }
        .sheet(isPresented: $subscribing) { SubscribeSheet(model: model) }
        .sheet(item: $editing) { target in
            switch target {
            case .edit(let cal): CalendarEditSheet(model: model, calendar: cal)
            case .add: CalendarEditSheet(model: model, calendar: nil)
            }
        }
    }

    private func row(_ cal: CalInfo) -> some View {
        HStack(spacing: 14) {
            Button { toggle(cal.id) } label: {
                HStack(spacing: 17) {
                    CalCheckbox(on: !model.hidden.contains(cal.id), color: cal.color)
                    HStack(spacing: 6) {
                        if cal.birthday { Image(systemName: "gift") }
                        Text(cal.title)
                    }
                    Spacer(minLength: 0)
                    if cal.shared { Image(systemName: "person.crop.circle").foregroundStyle(.secondary).accessibilityLabel("Общий доступ") }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { editing = .edit(cal) } label: {
                // The system calendar's own red, whatever the calendar's colour.
                Image(systemName: "info.circle").font(.title3).foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Свойства календаря")
        }
    }

    private func toggle(_ id: String) {
        Haptics.play(.selection)
        if model.hidden.contains(id) { model.hidden.remove(id) } else { model.hidden.insert(id) }
    }
}

/// "Edit Calendar" of the system calendar: name, colour, delete, and who it is shared with; the
/// same screen makes a new calendar.
struct CalendarEditSheet: View {
    let model: CalendarStore
    /// nil: a new calendar.
    let calendar: CalInfo?
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var rgb: [Double]
    @State private var account: String
    @State private var confirmDelete = false
    @State private var problem: String?
    @State private var busy = false
    /// What the server says about sharing, once asked (nil until then).
    @State private var sharing: CalendarSharing?
    @State private var publicLink = ""
    @State private var addingPerson = false
    @State private var alerts: Bool
    @State private var defaultAlert: Int?
    @State private var changes: Bool
    /// The Dynamic Island for this calendar's events, and how many minutes before an event it begins.
    @State private var island: Bool
    @State private var islandLead: Int
    @State private var islandDuring: Bool

    init(model: CalendarStore, calendar: CalInfo?) {
        self.model = model
        self.calendar = calendar
        _name = State(initialValue: calendar?.title ?? "")
        _rgb = State(initialValue: calendar?.rgb ?? CalendarPalette.named[4].rgb)
        _alerts = State(initialValue: calendar.map { CalendarAlerts.isOn($0.id) } ?? true)
        _defaultAlert = State(initialValue: calendar.flatMap { CalendarAlerts.defaultMinutes($0.id) })
        _changes = State(initialValue: calendar.map { CalendarChanges.isOn($0.id) } ?? true)
        _island = State(initialValue: calendar.map { CalendarIsland.isOn($0.id) } ?? false)
        _islandLead = State(initialValue: calendar.map { CalendarIsland.lead($0.id) } ?? CalendarIsland.defaultLead)
        _islandDuring = State(initialValue: calendar.map { CalendarIsland.during($0.id) } ?? true)
        _account = State(initialValue: model.defaultAccountForNewCalendar ?? model.accountsForNewCalendar.first?.id ?? "")
    }

    private var canRename: Bool { calendar == nil || calendar?.renamable == true }
    /// A calendar of a calendar server (not the app's own, not a feed): the server is asked about sharing.
    private var isServerCalendar: Bool {
        guard let calendar, calendar.remote, let p = CalendarStore.parts(of: calendar.id) else { return false }
        return p.account != "local" && p.account != "subs"
    }
    private var isShared: Bool { sharing.map { $0.sharedWithMe || !$0.people.isEmpty } ?? false }
    private var isOwnCalendar: Bool {
        guard let calendar, let p = CalendarStore.parts(of: calendar.id) else { return false }
        return p.account == "local"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Название", text: $name)
                        .disabled(!canRename)
                        .foregroundStyle(canRename ? .primary : .secondary)
                }
                if isServerCalendar {
                    if let sharing {
                        if sharing.supported { sharingSection(sharing) } else { unsupportedSection }
                        if isShared { changesSection }
                    } else {
                        Section { ProgressView() } header: { Text("Общий доступ") }
                    }
                }
                if let calendar, !calendar.remote, !calendar.special, !calendar.id.hasPrefix("rem|") {
                    Section("Общий доступ") {
                        if let info = model.appleSharing(of: calendar.id) { AppleSharingPeople(info: info) }
                        AppleSharingSteps(what: .calendar)
                    }
                }
                Section("Цвет") {
                    NavigationLink {
                        CalendarColorList(rgb: $rgb)
                    } label: {
                        HStack(spacing: 12) {
                            Circle().fill(EventColors.color(rgb)).frame(width: 22, height: 22)
                            if let i = CalendarPalette.index(of: rgb) { Text(CalendarPalette.named[i].name) } else { Text("Другой") }
                        }
                    }
                }
                if calendar == nil, model.accountsForNewCalendar.count > 1 {
                    Section("Учётная запись") {
                        Picker("Учётная запись", selection: $account) {
                            ForEach(model.accountsForNewCalendar, id: \.id) { Text($0.title).tag($0.id) }
                        }
                        .pickerStyle(.inline).labelsHidden()
                    }
                }
                if let calendar, calendar.remote {
                    Section {
                        Toggle("Уведомления о событиях", isOn: $alerts)
                        if alerts {
                            Picker("Напоминание по умолчанию", selection: $defaultAlert) {
                                Text(CalendarAlerts.title(forMinutes: nil)).tag(Int?.none)
                                ForEach(CalendarAlerts.defaultChoices, id: \.self) { Text(CalendarAlerts.title(forMinutes: $0)).tag(Int?.some($0)) }
                            }
                        }
                    } header: {
                        Text("Уведомления")
                    } footer: {
                        Text("Разрешить показывать уведомления о событиях этого календаря. Напоминание по умолчанию получают события, у которых на сервере своего нет.")
                    }
                }
                #if os(iOS)
                if calendar != nil { islandSection }
                #endif
                if let sharing, sharing.supported, sharing.publishSupported, !sharing.sharedWithMe { publicSection }
                if let calendar, calendar.remote, !calendar.writable {
                    Section {} footer: {
                        Text("Это общий календарь: его владелец открыл его вам только для чтения.")
                    }
                }
                if calendar?.remote == true, !isOwnCalendar {
                    Section {} footer: {
                        Text("Имя и цвет календаря сервера меняются на сервере; если сервер не разрешает, — только на этом устройстве.")
                    }
                }
                if isOwnCalendar, let calendar, let file = model.exportFile(calendar: calendar.id, name: calendar.title) {
                    Section {
                        ShareLink(item: file) { Label("Отправить календарь файлом", systemImage: "square.and.arrow.up") }
                    } footer: {
                        Text("Календарь приложения хранится на этом устройстве. Файл .ics открывается в любом календаре.")
                    }
                }
                if let problem { Section { Text(problem).foregroundStyle(.red) } }
                if calendar?.deletable == true {
                    Section {
                        Button("Удалить календарь", role: .destructive) { confirmDelete = true }
                    }
                }
            }
            .navigationTitle(calendar == nil ? "Новый календарь" : "Изменить календарь")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Text("Отмена") }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { save() } label: { Text("Готово").fontWeight(.semibold) }
                        .disabled(busy || (name.trimmingCharacters(in: .whitespaces).isEmpty && canRename))
                }
            }
            .confirmationDialog("Удалить календарь «\(calendar?.title ?? "")» со всеми событиями?",
                                isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Удалить календарь", role: .destructive) { remove() }
                Button("Отмена", role: .cancel) {}
            } message: {
                if let calendar, !calendar.remote { Text("Календарь удалится и в «Календаре» Apple, а ваш общий календарь — и у всех, с кем вы им поделились.") }
            }
            .sheet(isPresented: $addingPerson) {
                if let calendar {
                    AddPersonSheet(model: model, calendar: calendar) { await loadSharing() }
                }
            }
            .task { await loadSharing() }
        }
        #if os(macOS)
        .frame(width: 440, height: 560)
        #endif
    }

    #if os(iOS)
    /// "Dynamic Island": this calendar's events show on the island, from the chosen time before they begin
    /// until they end.
    private var islandSection: some View {
        Section {
            Toggle("Показывать в Dynamic Island", isOn: $island.animation())
            if island {
                Picker("Начинать за", selection: $islandLead) {
                    ForEach(CalendarIsland.leads, id: \.self) { m in
                        Text(m < 60 ? String(localized: "\(m) мин") : String(localized: "\(m / 60) ч")).tag(m)
                    }
                }
                Toggle("Показывать во время события", isOn: $islandDuring)
            }
        } header: {
            Text("Dynamic Island")
        } footer: {
            Text("Событие появляется в Dynamic Island за выбранное время до начала, считает время и исчезает, когда закончится. Удерживайте остров, чтобы увидеть подробности. Чтобы остров появлялся и при закрытом приложении, нужен push-сервер (адрес — в «Настройки» → «Доставка и push»): на него уходит расписание событий, зашифрованное, а он по времени просит Apple показать остров.")
        }
    }
    #endif

    // MARK: Sharing

    private func personName(_ p: CalendarSharee) -> String {
        if !p.name.isEmpty { return p.name }
        let bare = p.address.replacingOccurrences(of: "principal:", with: "")
        return bare.split(separator: "/").last.map(String.init) ?? bare
    }

    /// As the system calendar's "Shared With": the people, each opening its own screen, and "Add Person".
    /// A calendar that is somebody else's shows its owner and the people, to read.
    private func sharingSection(_ sharing: CalendarSharing) -> some View {
        Section {
            if sharing.sharedWithMe {
                LabeledContent("Владелец") {
                    Text(sharing.owner.split(separator: "/").last.map(String.init) ?? sharing.owner).foregroundStyle(.secondary)
                }
            }
            ForEach(sharing.people, id: \.address) { person in
                if sharing.sharedWithMe {
                    personRow(person)
                } else {
                    NavigationLink {
                        if let calendar {
                            SharePersonView(model: model, calendar: calendar, person: person, name: personName(person)) { await loadSharing() }
                        }
                    } label: { personRow(person) }
                }
            }
            if !sharing.sharedWithMe {
                Button { addingPerson = true } label: { Label("Добавить человека", systemImage: "person") }
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Общий доступ")
        } footer: {
            if sharing.sharedWithMe { Text("Этот календарь открыт вам другим человеком.") }
        }
    }

    private func personRow(_ person: CalendarSharee) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(personName(person))
                Text(person.readOnly ? "Только просмотр" : "Просмотр и изменение")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            statusMark(person.status)
        }
    }

    /// A server that cannot share: said plainly, with why (not every server has it).
    private var unsupportedSection: some View {
        Section {} header: {
            Text("Общий доступ")
        } footer: {
            Text("Этот сервер не предлагает общий доступ по CalDAV. Делитесь календарём там, где вы им управляете (например, в iCloud или на сервере).")
        }
    }

    /// "Shared Events": messages when other people change the calendar's events.
    private var changesSection: some View {
        Section {
            Toggle("Показывать изменения", isOn: $changes)
        } header: {
            Text("Общие события")
        } footer: {
            Text("Показывать сообщения, когда другие люди добавляют, меняют или удаляют общие события этого календаря.")
        }
    }

    /// "Public Calendar": anybody with the link may follow the calendar, to read.
    private var publicSection: some View {
        Section {
            Toggle("Публичный календарь", isOn: Binding(
                get: { !publicLink.isEmpty },
                set: { on in
                    guard let calendar else { return }
                    busy = true
                    Task {
                        let result = await model.publish(calendar: calendar.id, on: on)
                        publicLink = result.link
                        problem = result.problem
                        busy = false
                    }
                }))
                .disabled(busy)
            if let url = URL(string: publicLink), !publicLink.isEmpty {
                ShareLink(item: url) { Label("Поделиться ссылкой", systemImage: "square.and.arrow.up") }
                Button { copyToPasteboard(publicLink) } label: { Label("Скопировать ссылку", systemImage: "doc.on.doc") }
                    .foregroundStyle(.primary)
            }
        } footer: {
            Text("Разрешить всем, у кого есть ссылка, следить за этим календарём (только просмотр).")
        }
    }

    private func copyToPasteboard(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        Haptics.play(.success)
    }

    @ViewBuilder
    private func statusMark(_ status: String) -> some View {
        switch status {
        case "accepted": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.title3)
        case "declined": Image(systemName: "xmark.circle.fill").foregroundStyle(.red).font(.title3)
        case "invalid": Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.title3)
        default: Image(systemName: "clock.fill").foregroundStyle(.secondary).font(.title3)
        }
    }

    private func loadSharing() async {
        guard isServerCalendar, let calendar else { return }
        let info = await model.sharing(of: calendar.id)
        sharing = info ?? CalendarSharing(supported: false, publishSupported: false, sharedWithMe: false, owner: "", publicUrl: "", people: [])
        publicLink = info?.publicUrl ?? ""
    }

    // MARK: Saving

    private func remove() {
        guard let calendar else { return }
        busy = true
        Task {
            problem = await model.remove(calendar: calendar.id)
            busy = false
            if problem == nil { Haptics.play(.weighty); dismiss() }
        }
    }

    private func save() {
        let title = name.trimmingCharacters(in: .whitespaces)
        busy = true
        Task {
            if let calendar {
                if calendar.remote, CalendarChanges.isOn(calendar.id) != changes { CalendarChanges.set(calendar.id, on: changes) }
                #if os(iOS)
                CalendarIsland.set(calendar.id, on: island)
                CalendarIsland.setLead(calendar.id, minutes: islandLead)
                CalendarIsland.setDuring(calendar.id, on: islandDuring)
                LiveEvents.scheduleSync(after: .milliseconds(300))
                #endif
                if calendar.remote, CalendarAlerts.isOn(calendar.id) != alerts || CalendarAlerts.defaultMinutes(calendar.id) != defaultAlert {
                    CalendarAlerts.set(calendar.id, on: alerts)
                    CalendarAlerts.setDefault(calendar.id, minutes: defaultAlert)
                    model.refreshAlerts()
                }
                let ok = CalendarStore.isRemote(calendar.id)
                    ? await model.update(calendar: calendar.id, title: canRename ? title : nil, rgb: rgb)
                    : model.edit(calendar: calendar.id, title: canRename ? title : nil, rgb: rgb)
                problem = ok ? nil : String(localized: "Не получилось сохранить")
            } else {
                problem = await model.create(calendar: title, rgb: rgb, in: account.isEmpty ? nil : account)
            }
            busy = false
            if problem == nil { Haptics.play(.success); dismiss() }
        }
    }
}

/// One person of a shared calendar: what they may do, and "Stop Sharing".
private struct SharePersonView: View {
    let model: CalendarStore
    let calendar: CalInfo
    let person: CalendarSharee
    let name: String
    let changed: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var readOnly: Bool
    @State private var problem: String?

    init(model: CalendarStore, calendar: CalInfo, person: CalendarSharee, name: String, changed: @escaping () async -> Void) {
        self.model = model
        self.calendar = calendar
        self.person = person
        self.name = name
        self.changed = changed
        _readOnly = State(initialValue: person.readOnly)
    }

    var body: some View {
        Form {
            Section {
                Text(name)
            }
            Section {
                choice("Просмотр и изменение", readOnly: false)
                choice("Только просмотр", readOnly: true)
            }
            if let problem { Section { Text(problem).foregroundStyle(.red) } }
            Section {
                Button("Прекратить доступ", role: .destructive) {
                    Task {
                        problem = await model.unshare(calendar: calendar.id, with: person.address)
                        if problem == nil { await changed(); dismiss() }
                    }
                }
            }
        }
        .navigationTitle(name)
        .inlineNavigationTitle()
    }

    private func choice(_ title: LocalizedStringKey, readOnly value: Bool) -> some View {
        Button {
            guard readOnly != value else { return }
            readOnly = value
            Task {
                problem = await model.share(calendar: calendar.id, with: person.address, readOnly: value)
                if problem != nil { readOnly = !value } else { await changed() }
            }
        } label: {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                if readOnly == value { Image(systemName: "checkmark").foregroundStyle(.red) }
            }
        }
    }
}

/// "Add Person": an address; the person starts with the right to change, which their own screen can take back.
/// "Add Person": an address, with people from Contacts as it is typed (iOS sheet and Mac sharing window).
struct AddPersonSheet: View {
    let model: CalendarStore
    let calendar: CalInfo
    let changed: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var busy = false
    @State private var problem: String?
    @State private var suggestions: [ContactSuggestions.Item] = []
    @State private var search: Task<Void, Never>?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Кому:") {
                        TextField("Адрес или имя", text: $address)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.leading)
                            .focused($focused)
                            .onSubmit { if let first = suggestions.first { pick(first) } }
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.emailAddress)
                            #endif
                    }
                }
                // As under the "To:" of Mail: people from Contacts, by name or by address, as it is typed.
                if !suggestions.isEmpty {
                    Section {
                        ForEach(suggestions) { item in
                            Button { pick(item) } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "person.crop.circle.fill").font(.title2).foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        if !item.name.isEmpty { Text(item.name).foregroundStyle(.primary) }
                                        Text(item.address).font(item.name.isEmpty ? .body : .subheadline)
                                            .foregroundStyle(item.name.isEmpty ? .primary : .secondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if let problem { Section { Text(problem).foregroundStyle(.red) } }
            }
            .navigationTitle("Добавить человека")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button { dismiss() } label: { Text("Отмена") } }
                ToolbarItem(placement: .confirmationAction) {
                    Button { add() } label: { Text("Добавить").fontWeight(.semibold) }
                        .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                }
            }
            .onAppear { focused = true }
            .onChange(of: address) { _, text in
                search?.cancel()
                // A finished address is not a name to look for.
                guard !text.isEmpty, !suggestions.contains(where: { $0.address == text }) else { suggestions = []; return }
                search = Task {
                    try? await Task.sleep(for: .milliseconds(120))
                    if Task.isCancelled { return }
                    let found = await ContactSuggestions.shared.find(text)
                    if !Task.isCancelled { suggestions = found }
                }
            }
        }
        #if os(macOS)
        .frame(width: 400, height: 380)
        #endif
    }

    private func pick(_ item: ContactSuggestions.Item) {
        Haptics.play(.selection)
        search?.cancel()
        address = item.address
        suggestions = []
    }

    private func add() {
        busy = true
        Task {
            problem = await model.share(calendar: calendar.id, with: address.trimmingCharacters(in: .whitespaces), readOnly: false)
            busy = false
            if problem == nil { await changed(); dismiss() }
        }
    }
}

/// "Show Changes": for shared calendars, a message when somebody else adds, changes or deletes an event.
enum CalendarChanges {
    private static let offKey = "calendarChangesOff"
    private static let sharedKey = "calendarSharedIDs"
    private static func list(_ key: String) -> Set<String> { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }

    static func isOn(_ id: String) -> Bool { !list(offKey).contains(id) }
    static func set(_ id: String, on: Bool) {
        var now = list(offKey)
        if on { now.remove(id) } else { now.insert(id) }
        UserDefaults.standard.set(Array(now), forKey: offKey)
    }

    /// What the server last said: this calendar is shared (somebody else's, or shared with people), or not.
    static func note(_ id: String, shared: Bool) {
        var now = list(sharedKey)
        if shared { now.insert(id) } else { now.remove(id) }
        UserDefaults.standard.set(Array(now), forKey: sharedKey)
    }
    static func isShared(_ id: String) -> Bool { list(sharedKey).contains(id) }

    /// A change is told once it is found; what the person did themselves is not news (`CalendarStore.quiet`).
    /// A calendar that was not here before is new to this device, not changed: nothing is said for it.
    static func announce(old: [CalEvent], new: [CalEvent], titles: [String: String]) {
        func key(_ e: CalEvent) -> String { (e.remote.map { $0.accountID == "subs" ? e.id : $0.href + "|" + String($0.recurrenceID ?? 0) }) ?? e.id }
        func mark(_ e: CalEvent) -> String {
            e.remote?.etag.isEmpty == false ? e.remote!.etag : "\(e.title)|\(e.start.timeIntervalSince1970)|\(e.end.timeIntervalSince1970)|\(e.location)|\(e.notes)"
        }
        let known = Set(old.map(\.calendarID))
        let oldMap = Dictionary(old.map { (key($0), $0) }, uniquingKeysWith: { a, _ in a })
        let newMap = Dictionary(new.map { (key($0), $0) }, uniquingKeysWith: { a, _ in a })
        var lines: [String: [String]] = [:]
        for (k, e) in newMap where known.contains(e.calendarID) && isShared(e.calendarID) && isOn(e.calendarID) {
            if let before = oldMap[k] {
                if mark(before) != mark(e) { lines[e.calendarID, default: []].append(String(localized: "Изменено: \(e.title)")) }
            } else {
                lines[e.calendarID, default: []].append(String(localized: "Добавлено: \(e.title)"))
            }
        }
        for (k, e) in oldMap where newMap[k] == nil && isShared(e.calendarID) && isOn(e.calendarID) {
            // Gone from the window the server gave, not just moved out of it.
            if new.contains(where: { $0.calendarID == e.calendarID }) || !new.isEmpty {
                lines[e.calendarID, default: []].append(String(localized: "Удалено: \(e.title)"))
            }
        }
        for (calendar, list) in lines where !list.isEmpty {
            let content = UNMutableNotificationContent()
            content.title = titles[calendar] ?? String(localized: "Календарь")
            content.body = list.prefix(3).joined(separator: "\n") + (list.count > 3 ? "\n" + String(localized: "и ещё \(list.count - 3)") : "")
            content.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "gm-change-\(UUID().uuidString)",
                                                                         content: NoticeIcon.dress(content, .event, id: calendar, rgb: nil), trigger: nil))
        }
    }
}

/// Which calendars of a server may raise the alerts of their events (all, until switched off).
enum CalendarAlerts {
    private static let key = "calendarAlertsOff"
    private static var off: Set<String> { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
    static func isOn(_ id: String) -> Bool { !off.contains(id) }
    static func set(_ id: String, on: Bool) {
        var now = off
        if on { now.remove(id) } else { now.insert(id) }
        UserDefaults.standard.set(Array(now), forKey: key)
    }

    // The alert an event gets when the server gave it none (an Exchange calendar of a school, a
    // subscribed one: their events often carry no alert, and the app cannot add one to a read-only
    // calendar). Minutes before the start; nil is "none".
    private static let defaultKey = "calendarAlertDefault"
    static let defaultChoices: [Int] = [0, 5, 10, 15, 30, 60, 120, 1440]
    static func defaultMinutes(_ id: String) -> Int? {
        let all = UserDefaults.standard.dictionary(forKey: defaultKey) as? [String: Int] ?? [:]
        guard let m = all[id], m >= 0 else { return nil }
        return m
    }
    static func setDefault(_ id: String, minutes: Int?) {
        var all = UserDefaults.standard.dictionary(forKey: defaultKey) as? [String: Int] ?? [:]
        all[id] = minutes ?? -1
        UserDefaults.standard.set(all, forKey: defaultKey)
    }
    static func title(forMinutes m: Int?) -> String {
        switch m {
        case nil: return String(localized: "Нет")
        case 0: return String(localized: "В момент начала")
        case 60: return String(localized: "За 1 час")
        case 120: return String(localized: "За 2 часа")
        case 1440: return String(localized: "За 1 день")
        case let m?: return String(localized: "За \(m) мин")
        }
    }
}

/// Events the person skipped ("no lesson today"): they raise no alert and no Dynamic Island, and are
/// crossed with slanted lines in the calendar. Kept per occurrence (`SkippedEvents`).
enum EventSkips {
    static func key(_ e: CalEvent) -> String { SkippedEvents.key(eventID: e.eventID, start: e.start) }
    static func isSkipped(_ e: CalEvent) -> Bool { SkippedEvents.contains(key(e)) }

    @MainActor static func set(_ e: CalEvent, skipped: Bool) {
        SkippedEvents.set(key(e), end: e.end, skipped: skipped)
        EventSkipMarks.shared.reread()
    }

    /// "Skip" pressed on the island: the event's alert is taken back and the calendar shows it crossed.
    /// The app may have been woken only for this, with no calendar read: then the one alert is removed
    /// by its name, and the lists are left as they are (an empty one would wipe every alert).
    @MainActor static func skippedFromIsland(_ key: String) {
        EventSkipMarks.shared.reread()
        EventNotifier.cancel(skipKey: key)
        #if os(iOS)
        LateNotice.drop(key)
        // The relay has to hear of it in any case, or it starts the island of the event's next alert: the sync
        // reads the calendar first when the app was woken only for this.
        let keep = BackgroundTime("skip")
        Task {
            await LiveEvents.endAlerts(of: key)
            await ReminderNotifier.wake()
            LiveEvents.scheduleSync(after: .zero)
            keep.end()
        }
        #endif
    }
}

/// The skipped events as the pages draw them: read once, and the pages redraw when it changes.
@MainActor @Observable
final class EventSkipMarks {
    static let shared = EventSkipMarks()
    private(set) var keys: Set<String> = SkippedEvents.keys

    func reread() { keys = SkippedEvents.keys }
    func isSkipped(_ e: CalEvent) -> Bool { !keys.isEmpty && !e.isReminder && keys.contains(EventSkips.key(e)) }
}

/// "Calendar Color": the named colours and "Custom…".
private struct CalendarColorList: View {
    @Binding var rgb: [Double]
    @Environment(\.dismiss) private var dismiss

    private var custom: Binding<Color> {
        Binding(
            get: { EventColors.color(rgb) },
            set: { new in
                #if os(iOS)
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                UIColor(new).getRed(&r, green: &g, blue: &b, alpha: &a)
                rgb = [Double(r), Double(g), Double(b)]
                #else
                if let c = NSColor(new).usingColorSpace(.sRGB) { rgb = [Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)] }
                #endif
            })
    }

    var body: some View {
        List {
            Section("Цвет") {
                ForEach(Array(CalendarPalette.named.enumerated()), id: \.offset) { _, item in
                    Button {
                        Haptics.play(.selection)
                        rgb = item.rgb
                    } label: {
                        HStack(spacing: 12) {
                            Circle().fill(Color(red: item.rgb[0], green: item.rgb[1], blue: item.rgb[2])).frame(width: 22, height: 22)
                            Text(item.name)
                            Spacer()
                            if CalendarPalette.index(of: rgb).map({ CalendarPalette.named[$0].rgb == item.rgb }) == true {
                                Image(systemName: "checkmark").foregroundStyle(.red)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                ColorPicker(selection: custom, supportsOpacity: false) {
                    HStack(spacing: 12) {
                        Circle().fill(EventColors.color(rgb)).frame(width: 22, height: 22)
                        Text("Другой…")
                    }
                }
            }
        }
        .navigationTitle("Цвет календаря")
        .inlineNavigationTitle()
    }
}

// MARK: - Invitations

struct InvitationsSheet: View {
    let model: CalendarStore
    @Environment(\.dismiss) private var dismiss
    @State private var replied = false
    @State private var all: [CalEvent] = []
    @State private var loaded = false
    @State private var open: CalEvent?
    @State private var busy: String?
    @State private var problem: String?

    private var shown: [CalEvent] {
        all.filter { replied ? !$0.awaitsReply : $0.awaitsReply }
    }

    var body: some View {
        NavigationStack {
            Group {
                if shown.isEmpty && loaded {
                    ContentUnavailableView("Нет приглашений", systemImage: "tray")
                } else {
                    List(shown) { e in
                        VStack(alignment: .leading, spacing: 10) {
                            Button { open = e } label: { CalendarEventRow(event: e, showsDate: true) }
                                .buttonStyle(.plain)
                            if !e.organizer.isEmpty {
                                Text("От: \(e.organizer)").font(.footnote).foregroundStyle(.secondary)
                            }
                            if e.cancelled {
                                Label("Отменено организатором", systemImage: "xmark.octagon").font(.footnote).foregroundStyle(.red)
                            } else if e.remote != nil {
                                // Answered right here, as in the system calendar's inbox.
                                HStack(spacing: 8) {
                                    answer(e, .accepted, "Принять", .green)
                                    answer(e, .tentative, "Возможно", .orange)
                                    answer(e, .declined, "Отклонить", .red)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .listStyle(.plain)
                }
            }
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Text("Закрыть") }
                }
                ToolbarItem(placement: .principal) {
                    Picker("", selection: $replied) {
                        Text("Новые").tag(false)
                        Text("Отвеченные").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }
            }
        }
        .task { await load() }
        .onChange(of: open) { _, now in if now == nil { Task { await load() } } }
        .alert("Не получилось ответить", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: { Text(problem ?? "") }
        .calendarEventSheet(model: model, event: $open)
    }

    private func load() async {
        all = await model.invitations()
        loaded = true
    }

    private func answer(_ e: CalEvent, _ r: CalEvent.Reply, _ title: LocalizedStringKey, _ tint: Color) -> some View {
        let on = e.reply == r
        return Button {
            Task {
                busy = e.id
                defer { busy = nil }
                let outcome = await model.respond(e, r)
                if outcome.saved { await load() }
                problem = outcome.problem
            }
        } label: {
            Text(title).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity).padding(.vertical, 8)
                .foregroundStyle(on ? Color.white : tint)
                .background(on ? AnyShapeStyle(tint) : AnyShapeStyle(tint.opacity(0.15)), in: Capsule())
        }
        .buttonStyle(.borderless)
        .disabled(busy != nil)
    }
}
