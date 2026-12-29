import EventKit
import SwiftUI
import UniformTypeIdentifiers

/// Bringing something in, step by step and the same for everything: from where, what of it and into which calendar, done.
struct ImportFlow: View {
    enum Kind: String, Identifiable { case calendars, reminders, contacts; var id: String { rawValue } }

    /// One calendar or list that can be brought in.
    struct Item: Identifiable {
        enum Origin { case account(CalendarMove.Source), apple, file(IcsTransfer.File) }
        let id: String
        let origin: Origin
        let title: String
        var note = ""
        var rgb = [0.2, 0.47, 0.96]
        /// Nil: not known before it is fetched.
        var count: Int?
        /// Completed reminders beside the open ones.
        var done = 0
        let todos: Bool
        /// The calendar here that already holds the same.
        var twin = ""
        let mark: [String]
    }

    struct Batch: Hashable {
        let title: String
        let items: [Item]
        static func == (a: Batch, b: Batch) -> Bool { a.title == b.title && a.items.map(\.id) == b.items.map(\.id) }
        func hash(into h: inout Hasher) { h.combine(title); h.combine(items.map(\.id)) }
    }

    let kind: Kind
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var path: [Batch] = []
    @State private var accounts: [(title: String, items: [Item])] = []
    @State private var picking = false
    @State private var looking = false
    @State private var refused = false
    @State private var problem: String?
    @State private var people: PeopleAsk?

    init(kind: Kind, start: Batch? = nil) {
        self.kind = kind
        _path = State(initialValue: start.map { [$0] } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                Section {
                    ForEach(accounts, id: \.title) { a in
                        source(a.title, String(localized: "Календарей: \(a.items.count)"), "icloud", id: "account") { path = [Batch(title: a.title, items: a.items)] }
                    }
                    switch kind {
                    case .calendars: source(String(localized: "Календарь Apple"), String(localized: "Всё, что видно в этом приложении Apple, в том числе iCloud"), "apple.logo", id: "apple") { Task { await apple() } }
                    case .reminders: source(String(localized: "Напоминания Apple"), String(localized: "Всё, что видно в этом приложении Apple, в том числе iCloud"), "apple.logo", id: "apple") { Task { await apple() } }
                    case .contacts: source(String(localized: "Контакты Apple"), String(localized: "Всё, что видно в этом приложении Apple, в том числе iCloud"), "apple.logo", id: "apple") { people = .apple }
                    }
                    source(String(localized: "Файл"), kind == .contacts ? String(localized: "Файл .vcf из Google и других программ") : String(localized: "Файлы .ics из Google, Outlook и других программ, можно несколько"), "doc", id: "file") { pickFiles() }
                } header: { Text("Откуда взять") } footer: {
                    Text("Сюда попадает копия, в прежнем месте ничего не меняется. Доступ к данным Apple нужен один раз, для копирования.")
                }
                Section("Как получить файл") {
                    switch kind {
                    case .calendars:
                        how("Google", "Из Google: calendar.google.com → «Настройки» → «Импорт и экспорт». Скачанный архив распакуйте, внутри файлы .ics.")
                        how("Mac", "На Mac: «Календарь» → «Файл» → «Экспорт», получится файл .ics.")
                        how("Outlook", "Из Outlook и других программ сохраните календарь файлом .ics и откройте его здесь.")
                    case .reminders:
                        how("Другие программы", "Из других программ сохраните задачи файлом .ics и откройте его здесь.")
                    case .contacts:
                        how("Google", "Из Google: contacts.google.com → «Экспорт» → «vCard».")
                        how("iPhone", "На iPhone: «Контакты» → «Списки», удерживайте список → «Экспортировать». Сохраните файл .vcf в «Файлы».")
                        how("Mac", "На Mac: «Контакты» → выделите людей → «Файл» → «Экспорт» → «Экспорт vCard».")
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(looking)
            .navigationTitle(title)
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() } } }
            .overlay { if looking { ProgressView().controlSize(.large) } }
            .navigationDestination(for: Batch.self) { ImportPickPage(batch: $0) { dismiss() } }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: kind == .contacts ? [.vCard] : [.calendarEvent, .data], allowsMultipleSelection: kind != .contacts) { r in
            guard case .success(let urls) = r, let url = urls.first else { return }
            if kind == .contacts { people = .read(url) } else { Task { await read(urls) } }
        }
        .sheet(item: $people) { PeopleAskPage(ask: $0) }
        .alert("Нет доступа", isPresented: $refused) {
            Button("Открыть Настройки") {
                #if os(iOS)
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                #else
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(kind == .calendars ? "Calendars" : "Reminders")") { openURL(url) }
                #endif
            }
            Button("Отмена", role: .cancel) {}
        } message: { Text("Разрешите доступ в Настройках и попробуйте ещё раз.") }
        .alert(problem ?? "", isPresented: $problem.shown()) { Button("OK", role: .cancel) {} }
        .task {
            guard kind == .calendars, accounts.isEmpty else { return }
            await CalendarStore.shared.ready()
            accounts = Dictionary(grouping: CalendarMove.fromAccounts(), by: \.account).sorted { $0.key < $1.key }.map { ($0.key, $0.value.map(Self.item)) }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 580)
        #endif
    }

    private var title: LocalizedStringKey {
        switch kind { case .calendars: "Импорт календарей"; case .reminders: "Импорт напоминаний"; case .contacts: "Импорт контактов" }
    }

    private func source(_ title: String, _ note: String, _ symbol: String, id: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { ExchangeRow(title: title, note: note, symbol: symbol) }
            .buttonStyle(.plain)
            .accessibilityIdentifier("import." + id)
    }

    private func how(_ who: LocalizedStringKey, _ text: LocalizedStringKey) -> some View {
        DisclosureGroup(who) { Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
    }

    // MARK: What there is

    static func item(_ s: CalendarMove.Source) -> Item {
        Item(id: s.id, origin: .account(s), title: s.title, rgb: s.rgb, todos: false, mark: CalendarMove.mark(s))
    }

    static func items(_ files: [IcsTransfer.File]) -> [Item] {
        files.flatMap { f in
            [Item(id: f.id + "|e", origin: .file(f), title: f.title, count: f.events, todos: false, mark: ["file", "calendar", f.title]),
             Item(id: f.id + "|t", origin: .file(f), title: f.title, count: f.todos, todos: true, mark: ["file", "list", f.title])].filter { ($0.count ?? 0) > 0 }
        }
    }

    private func pickFiles() {
        #if DEBUG
        // `-gmFakeFiles YES`: made-up ones, for the tests.
        if UserDefaults.standard.bool(forKey: "gmFakeFiles"), kind != .contacts {
            let urls = ["Work", "Home", "Club"].map { name in
                let url = URL.temporaryDirectory.appending(path: name + ".ics")
                let events = (0..<4).map { "BEGIN:VEVENT\r\nUID:fake-\(name)-\($0)\r\nDTSTAMP:20261228T100000Z\r\nDTSTART:202612\(20 + $0)T120000Z\r\nDTEND:202612\(20 + $0)T130000Z\r\nSUMMARY:\(name) \($0)\r\nEND:VEVENT\r\n" }
                // One with no time, which nobody can keep.
                let lost = name == "Club" ? "BEGIN:VEVENT\r\nUID:fake-lost\r\nSUMMARY:Lost one\r\nEND:VEVENT\r\n" : ""
                try? ("BEGIN:VCALENDAR\r\nVERSION:2.0\r\n" + events.joined() + lost + "END:VCALENDAR\r\n").write(to: url, atomically: true, encoding: .utf8)
                return url
            }
            Task { await read(urls) }
            return
        }
        #endif
        picking = true
    }

    private func read(_ urls: [URL]) async {
        looking = true
        defer { looking = false }
        var files: [IcsTransfer.File] = []
        for u in urls { if let f = await IcsTransfer.look(u) { files.append(f) } }
        let items = Self.items(files)
        if files.isEmpty { problem = String(localized: "Это не файл календаря (.ics).") }
        else if items.isEmpty { problem = String(localized: "В файле нет событий и напоминаний.") }
        else { path = [Batch(title: String(localized: "Файл"), items: items)] }
    }

    private func apple() async {
        looking = true
        defer { looking = false }
        guard await AppleImport.ask(reminders: kind == .reminders) else { refused = true; return }
        let items: [Item]
        if kind == .reminders {
            items = await AppleImport.lists().map {
                Item(id: $0.id, origin: .apple, title: $0.title, note: $0.account, rgb: $0.rgb, count: $0.count, done: $0.done, todos: true, mark: ["copy list", $0.account, $0.title])
            }
        } else {
            items = await AppleImport.calendars().filter { !$0.special }.map {
                Item(id: $0.id, origin: .apple, title: $0.title, note: $0.account, rgb: $0.rgb, count: $0.count, todos: false, twin: $0.twin, mark: ["copy", $0.account, $0.title])
            }
        }
        if items.isEmpty { problem = String(localized: "Копировать нечего.") } else { path = [Batch(title: "Apple", items: items)] }
    }
}

/// A row with a picture, what it is, a word on it, and the arrow that says it leads on.
struct ExchangeRow: View {
    let title: String, note: String, symbol: String
    var leads = true

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.tint).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary)
                Text(note).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if leads { Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary) }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// What of it, and where each goes. The same page shows how far it is, and what came of it.
struct ImportPickPage: View {
    let batch: ImportFlow.Batch
    let close: () -> Void

    @State private var on: Set<String>
    @State private var places: [String: ImportPlace] = [:]
    @State private var completed = true
    @State private var hide = true
    @State private var work: Task<Void, Never>?
    @State private var at: (n: Int, title: String, part: Double)?
    @State private var total = 0
    /// What came of each, in the order they were copied. Nil while nothing is finished.
    @State private var done: [Done]?
    @State private var stopped = false

    private struct Done: Identifiable {
        let item: ImportFlow.Item
        var outcome: IcsTransfer.Outcome
        /// Nothing of it was copied, and why.
        var problem: String?
        var id: String { item.id }
        var whole: Bool { problem == nil && outcome.failed == 0 }
    }

    init(batch: ImportFlow.Batch, close: @escaping () -> Void) {
        self.batch = batch
        self.close = close
        _on = State(initialValue: Set(batch.items.filter { $0.twin.isEmpty }.map(\.id)))
    }

    private var picked: [ImportFlow.Item] { batch.items.filter { on.contains($0.id) } }
    /// Something of it can be seen here already, beside its copy.
    private var seen: Bool {
        batch.items.contains { i in
            switch i.origin {
            case .account: true
            case .apple: i.todos ? RemindersStore.shared.systemListsOn : CalendarStore.shared.systemOn
            case .file: false
            }
        }
    }

    var body: some View {
        Group { if let done { finished(done) } else { form } }
            .navigationTitle(done == nil ? batch.title : "")
            .inlineNavigationTitle()
            .navigationBarBackButtonHidden(work != nil || done != nil)
            .interactiveDismissDisabled(work != nil)
    }

    private var form: some View {
        Form {
            section(false)
            section(true)
            if seen {
                Section { Toggle("Скрыть исходные в gryonixMail", isOn: $hide) } footer: { Text("Чтобы одно и то же не показывалось дважды.") }
            }
        }
        .formStyle(.grouped)
        .disabled(work != nil)
        .safeAreaInset(edge: .bottom) { bottom }
    }

    @ViewBuilder private func section(_ todos: Bool) -> some View {
        let all = batch.items.filter { $0.todos == todos }, ticked = all.filter { on.contains($0.id) }
        if !all.isEmpty {
            Section {
                if all.count > 1 {
                    Button(ticked.count == all.count ? "Снять все" : "Выбрать все") {
                        Haptics.play(.selection)
                        withAnimation(Motion.smooth) { if ticked.count == all.count { on.subtract(all.map(\.id)) } else { on.formUnion(all.map(\.id)) } }
                    }
                    .buttonStyle(.borderless)
                    if ticked.count > 1 { ImportAllRow(todos: todos) { p in for i in ticked { if case .new("", let account) = p { places[i.id] = .new(i.title, in: account) } else { places[i.id] = p } } } }
                }
                ForEach(all) { row($0) }
                if todos, all.contains(where: { $0.done > 0 }) { Toggle("Вместе с выполненными", isOn: $completed) }
            } header: { Text(todos ? "Какие списки и куда" : "Какие календари и куда") } footer: {
                if todos || !batch.items.contains(where: \.todos) { Text("Повторный импорт добавит только то, чего ещё нет.") }
            }
        }
    }

    private func row(_ i: ImportFlow.Item) -> some View {
        ImportRow(title: i.title, note: i.twin.isEmpty ? i.note : String(localized: "Уже есть здесь: «\(i.twin)»"), rgb: i.rgb,
                  count: i.count.map { $0 + (completed ? i.done : 0) }, todos: i.todos, except: i.id,
                  on: Binding(get: { on.contains(i.id) }, set: { if $0 { on.insert(i.id) } else { on.remove(i.id) } }),
                  place: Binding(get: { places[i.id] ?? .new(i.title) }, set: { places[i.id] = $0 }))
    }

    @ViewBuilder private var bottom: some View {
        VStack(spacing: 12) {
            if let at { progress(at)
            } else {
                Button { run(picked) } label: { Text("Скопировать: \(picked.count)").fontWeight(.semibold).frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(picked.isEmpty)
                    .accessibilityIdentifier("import.start")
            }
        }
        .padding(16)
        .background { if at != nil { RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.regularMaterial).padding(.horizontal, 6) } }
    }

    @ViewBuilder private func progress(_ at: (n: Int, title: String, part: Double)) -> some View {
        ProgressView(value: min(Double(at.n) + at.part, Double(max(total, 1))), total: Double(max(total, 1))) {
            HStack {
                Text(at.title).lineLimit(1)
                Spacer()
                Text("\(at.n + 1) из \(total)").monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.footnote)
        }
        Button("Остановить", role: .cancel) { work?.cancel() }
    }

    private func finished(_ all: [Done]) -> some View {
        let again = all.filter { !$0.whole }.map(\.item), missed = all.flatMap(\.outcome.missed), fine = again.isEmpty && !stopped
        return Form {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: fine ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").font(.system(size: 56)).foregroundStyle(fine ? .green : .orange)
                        .symbolRenderingMode(.hierarchical)
                    Text(fine ? "Готово" : stopped ? "Остановлено" : "Скопировано не всё").font(.title2.bold())
                    Text("Ищите их в «\(OwnPart.name)» или в календаре, который вы выбрали.").font(.footnote).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }
            Section { ForEach(all) { result($0) } }
            if !missed.isEmpty {
                Section {
                    ForEach(missed) { m in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(m.title.isEmpty ? String(localized: "Без названия") : m.title)
                            if let day = m.day { Text(day, format: .dateTime.day().month().year()).font(.footnote).foregroundStyle(.secondary) }
                            Text(m.why).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } header: { Text("Не скопировалось") }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                if let at { progress(at) } else {
                    if !again.isEmpty { Button("Попробовать ещё раз") { run(again) }.accessibilityIdentifier("import.again") }
                    Button { close() } label: { Text("Готово").fontWeight(.semibold).frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .accessibilityIdentifier("import.done")
                }
            }
            .padding(16)
        }
    }

    private func result(_ d: Done) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: d.whole ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(d.whole ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(d.item.title)
                Text(d.problem ?? (d.outcome.events + d.outcome.reminders + d.outcome.already + d.outcome.failed == 0 ? String(localized: "Здесь пусто") : d.outcome.summary))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func run(_ all: [ImportFlow.Item]) {
        total = all.count
        work = Task {
            var out: [Done] = []
            for (n, i) in all.enumerated() where !Task.isCancelled {
                withAnimation(Motion.smooth) { at = (n, i.title, 0) }
                do {
                    out.append(Done(item: i, outcome: try await ImportFlow.bring(i, to: places[i.id] ?? .new(i.title), completed: completed, hide: hide && seen) { part in at = (n, i.title, part) }))
                } catch {
                    DebugLog.write("import: \(error)")
                    out.append(Done(item: i, outcome: .init(), problem: error is MailError ? EventCopy.why(error) : error.localizedDescription))
                }
            }
            CalendarStore.shared.refreshCalendars()
            await RemindersStore.shared.reload(network: false)
            await CalendarStore.shared.reload()
            stopped = Task.isCancelled
            work = nil
            at = nil
            Haptics.play(out.allSatisfy(\.whole) ? .success : .failure)
            // A second try tells of those it took; the others stand as they were.
            withAnimation(Motion.smooth) { done = (done ?? []).map { d in out.first { $0.id == d.id } ?? d } + out.filter { o in !(done ?? []).contains { $0.id == o.id } } }
        }
    }
}

extension ImportFlow {
    /// One calendar or list to its place. The originals are hidden only when the whole of it arrived.
    static func bring(_ i: Item, to place: ImportPlace, completed: Bool = true, hide: Bool = false, step: @escaping (Double) -> Void = { _ in }) async throws -> IcsTransfer.Outcome {
        let to = try await place.resolved(title: i.title, rgb: i.rgb, mark: i.mark, todos: i.todos), model = CalendarStore.shared
        let count: (Int, Int) -> Void = { step(Double($0) / Double(max($1, 1))) }
        let out: IcsTransfer.Outcome
        switch i.origin {
        case .account(let s): out = try await CalendarMove.copy(s, to: to)
        case .file(let f):
            if i.todos { await RemindersStore.shared.reload(network: false) }
            out = await IcsTransfer.importText(f.text, calendarID: i.todos ? nil : to, listKey: i.todos ? to : nil, only: i.todos ? .todos : .events)
        case .apple:
            out = i.todos ? await AppleImport.copyReminders(from: [i.id], to: to, completed: completed, step: count) : await AppleImport.copyEvents(from: [i.id], to: to, step: count)
        }
        guard !Task.isCancelled else { return out }
        if !i.todos {
            model.hidden.remove(to)
            if hide, out.failed == 0, to != i.id {
                // New events go on into the same calendar, now the one here.
                if model.defaultCalendarID == i.id { model.chosenDefaultCalendar = to }
                model.hidden.insert(i.id)
            }
        } else if hide, out.failed == 0 { SystemReminders.hiddenLists.insert(i.id) }
        return out
    }
}
