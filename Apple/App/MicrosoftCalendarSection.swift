import SwiftUI

/// "Calendar", "Reminders" and "Contacts" of a mailbox signed in at Microsoft: the calendar and the people of
/// Outlook and the lists of Microsoft To Do. There is no address or password to type, so a switch acts at once.
struct MicrosoftCalendarSection: View {
    @Environment(MailStore.self) private var store
    let accountID: String

    @State private var contacts = ContactsMail.shared
    @State private var working: MailboxUse?
    @State private var error: String?

    private var account: AccountConfig? { store.allAccounts.first { $0.id == accountID } }

    var body: some View {
        if let account, store.isMicrosoft(accountID) {
            Section {
                MailboxUseToggle(use: .calendar, on: Binding(
                    get: { shown(.calendar, account.useCalendar) },
                    set: { set(.calendar, calendar: $0, reminders: account.useReminders) }), busy: working == .calendar)
                MailboxUseToggle(use: .reminders, on: Binding(
                    get: { shown(.reminders, account.useReminders) },
                    set: { set(.reminders, calendar: account.useCalendar, reminders: $0) }), busy: working == .reminders)
                MailboxUseToggle(use: .contacts, on: Binding(
                    get: { shown(.contacts, contacts.on.contains(accountID)) },
                    set: { on in run(.contacts) { await contacts.set(accountID, on) } }), busy: working == .contacts)
                if let error = error ?? contacts.problem[accountID] {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            } footer: {
                Text("Календарь и контакты Outlook, списки Microsoft To Do. При первом включении откроется страница Microsoft: разрешите там доступ. Почта и её уведомления не меняются.")
            }
            .disabled(working != nil)
        }
    }

    /// Where it was turned to while Microsoft is being asked.
    private func shown(_ use: MailboxUse, _ on: Bool) -> Bool { working == use ? !on : on }

    private func set(_ use: MailboxUse, calendar: Bool, reminders: Bool) {
        run(use) { await store.setMicrosoft(accountID, calendar: calendar, reminders: reminders) }
    }

    private func run(_ use: MailboxUse, _ work: @escaping () async -> String?) {
        working = use
        error = nil
        Task {
            error = await work()
            working = nil
        }
    }
}
