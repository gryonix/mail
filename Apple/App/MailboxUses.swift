import SwiftUI

/// What a mailbox can be used for besides its letters.
enum MailboxUse: Identifiable {
    case mail, calendar, reminders, contacts, notes
    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .mail: "Почта"
        case .calendar: "Календарь"
        case .reminders: "Напоминания"
        case .contacts: "Контакты"
        case .notes: "Заметки"
        }
    }

    /// The same line pictures as under "On My Devices", no icons of Apple's apps.
    var symbol: String {
        switch self {
        case .mail: "envelope"
        case .calendar: "calendar"
        case .reminders: "checklist"
        case .contacts: "person.crop.circle"
        case .notes: "note.text"
        }
    }
}

/// A switch with the picture of its section, as in the settings of an account on the iPhone.
struct MailboxUseToggle: View {
    let use: MailboxUse
    @Binding var on: Bool
    /// Its server is being asked: a spinner before the switch, which stays where it is.
    var busy = false

    var body: some View {
        Toggle(isOn: $on) {
            HStack {
                Label(use.title, systemImage: use.symbol)
                Spacer(minLength: 8)
                if busy { ProgressView().controlSize(.small).transition(.opacity) }
            }
        }
            .animation(Motion.smooth, value: busy)
            .accessibilityIdentifier("mailbox.use.\(String(describing: use))")
    }
}

/// The switches on the page of a mailbox. Each acts at once; the server is asked before one stays on.
struct MailboxUsesSection: View {
    @Environment(MailStore.self) private var store
    let account: AccountConfig
    @State private var contacts = ContactsMail.shared
    @State private var notes = NotesMail.shared
    @State private var working: MailboxUse?
    @State private var error: String?

    private var own: Bool { !store.isOAuth(account.id) && account.protocol != .graph }

    var body: some View {
        Section {
            row(.mail, account.useMail) { on in
                var config = account
                config.useMail = on
                return await store.updateAccount(config: config, password: nil)
            }
            if own {
                row(.calendar, account.useCalendar) { on in await setCalendar { $0.useCalendar = on } }
                row(.reminders, account.useReminders) { on in await setCalendar { $0.useReminders = on } }
                row(.contacts, contacts.on.contains(account.id)) { await contacts.set(account.id, $0) }
            }
            if NotesMail.can(account) { row(.notes, notes.on.contains(account.id)) { notes.set(account.id, $0); return nil } }
            if let error = error ?? (own ? contacts.problem[account.id] : nil) ?? notes.problem[account.id] {
                Label(error, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.red)
            }
        } header: {
            InfoHeader(String(localized: "Использовать для"), note: String(localized: "События, напоминания и контакты этого ящика показываются рядом с системными, заметки – отдельной группой. Они лежат на его сервере; выключите, и они исчезнут только с этого устройства."))
        }
        .disabled(working != nil)
    }

    private func row(_ use: MailboxUse, _ on: Bool, _ set: @escaping (Bool) async -> String?) -> some View {
        MailboxUseToggle(use: use, on: Binding(get: { working == use ? !on : on }, set: { to in
            working = use
            error = nil
            Task { error = await set(to); working = nil }
        }), busy: working == use)
    }

    private func setCalendar(_ change: @escaping (inout AccountConfig) -> Void) async -> String? { await store.setCalendar(account.id, change) }
}

extension MailStore {
    /// Switches the calendar or the reminders of a mailbox. The first time its server is asked for them.
    /// Nil when it worked, else what to tell the person.
    func setCalendar(_ id: String, _ change: (inout AccountConfig) -> Void) async -> String? {
        guard let account = allAccounts.first(where: { $0.id == id }) else { return nil }
        var config = account
        change(&config)
        if isMicrosoft(id) { return await setMicrosoft(id, calendar: config.useCalendar, reminders: config.useReminders) }
        if config.useCalendar || config.useReminders, !(account.useCalendar || account.useReminders) {
            do { _ = try await engine.calendarDiscover(accountId: id, server: account.calendarServer) } catch {
                return String(localized: "Календарь на сервере не найден.") + "\n" + message(for: error)
            }
        }
        if let failure = await updateAccount(config: config, password: nil) { return failure }
        await CalendarStore.shared.reload()
        await RemindersStore.shared.reload()
        return nil
    }
}
