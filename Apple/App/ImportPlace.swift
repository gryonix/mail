import SwiftUI

/// Where one imported calendar or list goes: into a new one, in the account the person picks, or into one that is there
/// already.
enum ImportPlace: Hashable {
    /// By its name, empty for "each under its own", and the account it is made in: `local` for the app's own.
    case new(String, in: String = "local")
    /// The id of a calendar, or the key of a list.
    case into(String)

    struct Failed: LocalizedError { let why: String; var errorDescription: String? { why } }

    /// The calendar's id or the list's key; a new one is made here. `mark` says what it is a copy of: brought in again, or on
    /// another device, it is the same one and not a second.
    @MainActor
    func resolved(title: String, rgb: [Double], mark: [String], todos: Bool) async throws -> String {
        guard case .new(let wish, let account) = self else { if case .into(let id) = self { return id }; return "" }
        let name = wish.trimmingCharacters(in: .whitespacesAndNewlines), named = !name.isEmpty && name != title
        guard account == "local" else { return try await made(named ? name : title, rgb: rgb, in: account, todos: todos) }
        let engine = MailStore.shared.engine, own = try engine.ownLists().filter { $0.todos == todos }
        // Several with one name given by hand go into one calendar.
        let id = named ? own.first { $0.name == name }?.id ?? OwnCloud.hash(["named", todos ? "list" : "calendar", name.lowercased()]) : OwnCloud.hash(mark)
        if !own.contains(where: { $0.id == id }) {
            let hex = "#" + rgb.prefix(3).map { String(format: "%02X", Int((min(max($0, 0), 1) * 255).rounded())) }.joined()
            try engine.ownPutList(list: OwnList(id: id, name: named ? name : title, color: hex, todos: todos))
        }
        if todos {
            if !RemindersStore.ownOn { OwnPart.reminders.show(true) }
            return "local|" + id
        }
        if !OwnPart.calendars.shown { OwnPart.calendars.show(true) }
        CalendarStore.shared.refreshCalendars()
        return CalendarStore.remoteID("local", id)
    }

    /// In an account on a server: the one of that name, else it is made there.
    @MainActor
    private func made(_ name: String, rgb: [Double], in account: String, todos: Bool) async throws -> String {
        func there() -> String? {
            todos ? AppleImport.listTargets.first { $0.accountID == account && $0.title == name }?.id
                : AppleImport.targets.first { $0.id == "dav|" + account }?.calendars.first { $0.title == name }?.id
        }
        if let id = there() { return id }
        let problem = todos ? await RemindersStore.shared.createList(name: name, rgb: rgb, accountID: account)
            : await CalendarStore.shared.create(calendar: name, rgb: rgb, in: "dav|" + account)
        if let problem { throw Failed(why: problem) }
        if !todos { CalendarStore.shared.refreshCalendars() }
        guard let id = there() else { throw Failed(why: String(localized: "Не получилось. Проверьте сеть и права на календарь.")) }
        return id
    }

    /// An account a new one can be made in, or why it cannot.
    struct Account: Identifiable {
        enum State { case ready, off, never }
        let id: String, title: String
        var state = State.ready
        /// What does not fit there, or why nothing does.
        var note = ""
    }

    /// Every account, the app's own first. One that cannot take anything stands there too, with the reason: left out
    /// without a word it looks forgotten.
    @MainActor
    static func accounts(todos: Bool) -> [Account] {
        let store = MailStore.shared
        return [Account(id: "local", title: OwnPart.name)] + store.allAccounts.map { a in
            var out = Account(id: a.id, title: store.name(of: a))
            let microsoft = store.isMicrosoft(a.id)
            let exchange = !microsoft && ((try? store.engine.calendarCachedCalendars(accountId: a.id)) ?? []).contains { CalendarStore.isExchange(account: a.id, calendar: $0.id) }
            if todos, exchange {
                out.state = .never
                out.note = String(localized: "Exchange отдаёт приложению календарь, но не напоминания.")
            } else if !(todos ? a.useReminders : a.useCalendar) {
                out.state = .off
                out.note = todos ? String(localized: "Напоминания этого аккаунта выключены.") : String(localized: "Календарь этого аккаунта выключен.")
            } else if microsoft || exchange {
                out.note = todos ? String(localized: "Без мест. Флажок станет высоким приоритетом.") : String(localized: "Одно напоминание у события, без вложенных файлов.")
            }
            return out
        }
    }

    /// What can be written to, by account.
    @MainActor
    static func offered(todos: Bool, except: String = "") -> [(title: String, places: [(id: String, title: String)])] {
        if todos {
            return Dictionary(grouping: AppleImport.listTargets, by: \.accountTitle).sorted { $0.key < $1.key }.map { ($0.key, $0.value.map { ($0.id, $0.title) }) }
        }
        return AppleImport.targets.map { s in (s.title, s.calendars.filter { $0.id != except }.map { ($0.id, $0.title) }) }.filter { !$0.places.isEmpty }
    }

    /// In words: what is made or taken, and in which account.
    @MainActor
    func said(todos: Bool) -> (what: String, account: String) {
        switch self {
        case .new(let n, let account):
            return (n.isEmpty ? String(localized: "Каждый в свой новый") : String(localized: "Новый: «\(n)»"), account == "local" ? OwnPart.name : MailStore.shared.allAccounts.first { $0.id == account }.map(MailStore.shared.name(of:)) ?? "")
        case .into(let id):
            for g in Self.offered(todos: todos) { if let p = g.places.first(where: { $0.id == id }) { return (p.title, g.title) } }
            return (String(localized: "Выбрать"), "")
        }
    }
}

/// The page where the place is chosen: a new one, with its name and its account, or one of those there are.
struct ImportPlacePage: View {
    /// Nil: one choice for several.
    let title: String?
    let todos: Bool
    let except: String
    let place: ImportPlace?
    let choose: (ImportPlace) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var account = "local"
    /// For several: each a new one of its own, or all into one.
    @State private var together = false
    @State private var accounts: [ImportPlace.Account] = []
    @State private var turning: String?
    @State private var problem: String?

    private var bare: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if title == nil {
                        Picker("Сколько", selection: $together.animation(Motion.smooth)) {
                            Text("Каждый в свой новый").tag(false)
                            Text("Все в один новый").tag(true)
                        }
                        .pickerStyle(.inline).labelsHidden()
                    }
                    if title != nil || together { TextField("Название", text: $name).accessibilityIdentifier("place.name") }
                } header: { Text(todos ? "Новый список" : "Новый календарь") }
                Section {
                    ForEach(accounts) { row($0) }
                } header: { Text("Аккаунт") } footer: {
                    if let problem { Text(problem).foregroundStyle(.red) } else {
                        Text(account == "local" ? "«\(OwnPart.name)» хранит приложение само, без сервера." : "Он появится на сервере этого аккаунта и на всех устройствах, где аккаунт подключён.")
                    }
                }
                Section {
                    Button { take(.new(title == nil && !together ? "" : bare, in: account)) } label: { Label("Создать здесь", systemImage: "plus.circle.fill") }
                        .disabled((title != nil || together) && bare.isEmpty)
                        .accessibilityIdentifier("place.create")
                }
                ForEach(ImportPlace.offered(todos: todos, except: except), id: \.title) { g in
                    Section(g.title) {
                        ForEach(g.places, id: \.id) { p in
                            Button { take(.into(p.id)) } label: {
                                HStack {
                                    Text(p.title).foregroundStyle(.primary)
                                    Spacer()
                                    if place == .into(p.id) { Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold) }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(title.map { "Куда: \($0)" } ?? "Куда все отмеченные")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() } } }
        }
        .onAppear {
            accounts = ImportPlace.accounts(todos: todos)
            name = title ?? ""
            if case .new(let n, let a) = place { if !n.isEmpty { name = n }; if accounts.contains(where: { $0.id == a && $0.state == .ready }) { account = a } }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 460)
        #endif
    }

    /// Tapped, the account is the one; one that is switched off can be switched on right here.
    private func row(_ a: ImportPlace.Account) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(a.title).foregroundStyle(a.state == .ready ? .primary : .secondary)
                if !a.note.isEmpty { Text(a.note).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 0)
            if turning == a.id { ProgressView().controlSize(.small) }
            else if a.state == .off { Button("Включить") { turnOn(a) }.buttonStyle(.borderless).disabled(turning != nil).accessibilityIdentifier("place.on." + a.id) }
            else if a.id == account { Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold) }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard a.state == .ready else { return }
            Haptics.play(.selection)
            problem = nil
            account = a.id
        }
        .accessibilityElement(children: a.state == .off ? .contain : .combine)
        .accessibilityAddTraits(a.id == account ? [.isButton, .isSelected] : a.state == .ready ? .isButton : [])
        .accessibilityIdentifier("place.account." + a.id)
    }

    private func turnOn(_ a: ImportPlace.Account) {
        turning = a.id
        problem = nil
        Task {
            problem = await MailStore.shared.setCalendar(a.id) { if todos { $0.useReminders = true } else { $0.useCalendar = true } }
            withAnimation(Motion.smooth) { accounts = ImportPlace.accounts(todos: todos) }
            if accounts.contains(where: { $0.id == a.id && $0.state == .ready }) { account = a.id }
            turning = nil
        }
    }

    private func take(_ p: ImportPlace) {
        Haptics.play(.selection)
        choose(p)
        dismiss()
    }
}

/// One calendar, list or file that can be brought in: ticked or not, and under it where it goes.
struct ImportRow: View {
    let title: String, note: String
    let rgb: [Double]
    var count: Int?
    let todos: Bool
    var except = ""
    @Binding var on: Bool
    @Binding var place: ImportPlace
    @State private var choosing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                Haptics.play(.selection)
                withAnimation(Motion.smooth) { on.toggle() }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title3).foregroundStyle(EventColors.color(rgb))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                        if !note.isEmpty { Text(note).font(.footnote).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength: 0)
                    if let count { Text("\(count)").foregroundStyle(.secondary).monospacedDigit() }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(on ? .isSelected : [])
            if on {
                let said = place.said(todos: todos)
                Button { choosing = true } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(said.what).foregroundStyle(.tint)
                            if !said.account.isEmpty { Text(said.account).font(.footnote).foregroundStyle(.secondary) }
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.callout)
                .padding(.leading, 34)
                .accessibilityIdentifier("place." + title)
                .sheet(isPresented: $choosing) { ImportPlacePage(title: title, todos: todos, except: except, place: place) { place = $0 } }
            }
        }
    }
}

/// All ticked ones at once.
struct ImportAllRow: View {
    let todos: Bool
    let choose: (ImportPlace) -> Void
    @State private var choosing = false

    var body: some View {
        Button { choosing = true } label: {
            HStack {
                Text("Куда все отмеченные")
                Spacer()
                Text("Выбрать").foregroundStyle(.tint)
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("place.all")
        .sheet(isPresented: $choosing) { ImportPlacePage(title: nil, todos: todos, except: "", place: nil, choose: choose) }
    }
}
