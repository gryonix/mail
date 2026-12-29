import SwiftUI

/// "Calendar", "Reminders" and "Contacts" of a mailbox signed in at Microsoft: the calendar and the people of
/// Outlook and the lists of Microsoft To Do. There is no address or password to type, so a switch acts at once.
struct MicrosoftCalendarSection: View {
    @Environment(MailStore.self) private var store
    let accountID: String

    @State private var contacts = ContactsMail.shared
    @State private var working = false
    @State private var error: String?

    private var account: AccountConfig? { store.allAccounts.first { $0.id == accountID } }

    var body: some View {
        if let account, store.isMicrosoft(accountID) {
            Section {
                MailboxUseToggle(use: .calendar, on: Binding(
                    get: { account.useCalendar },
                    set: { set(calendar: $0, reminders: account.useReminders) }))
                MailboxUseToggle(use: .reminders, on: Binding(
                    get: { account.useReminders },
                    set: { set(calendar: account.useCalendar, reminders: $0) }))
                MailboxUseToggle(use: .contacts, on: Binding(
                    get: { contacts.on.contains(accountID) },
                    set: { on in run { await contacts.set(accountID, on) } }))
                if working { ProgressView().frame(maxWidth: .infinity) }
                if let error = error ?? contacts.problem[accountID] {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            } footer: {
                Text("Календарь и контакты Outlook, списки Microsoft To Do. При первом включении откроется страница Microsoft: разрешите там доступ. Почта и её уведомления не меняются.")
            }
            .disabled(working)
        }
    }

    private func set(calendar: Bool, reminders: Bool) {
        run { await store.setMicrosoft(accountID, calendar: calendar, reminders: reminders) }
    }

    private func run(_ work: @escaping () async -> String?) {
        working = true
        error = nil
        Task {
            error = await work()
            working = false
        }
    }
}
