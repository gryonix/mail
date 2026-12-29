import SwiftUI

/// "Send new letters from": the mailbox a new letter starts in (a reply always goes from the mailbox
/// it answers). "Automatically" keeps the old way: the mailbox being looked at.
struct DefaultSendPicker: View {
    @Environment(MailStore.self) private var store
    @State private var chosen = ""

    var body: some View {
        Picker("Отправлять новые письма с", selection: $chosen) {
            Text("Автоматически").tag("")
            ForEach(store.accounts, id: \.id) { account in
                Text(account.email).tag(account.id)
            }
        }
        .onAppear { chosen = store.defaultSendAccountID ?? "" }
        .onChange(of: chosen) { _, id in store.defaultSendAccountID = id.isEmpty ? nil : id }
    }
}

/// "Default calendar": where a new event goes unless another calendar is picked in it.
struct DefaultCalendarPicker: View {
    @Bindable private var model = CalendarStore.shared

    var body: some View {
        let calendars = model.newEventCalendars
        Picker("Календарь по умолчанию", selection: Binding(
            get: { model.defaultCalendarID },
            set: { model.chosenDefaultCalendar = $0 })) {
            ForEach(calendars) { cal in
                Label { Text(cal.title) } icon: { ColorDot.image(cal.rgb) }
                    .tag(cal.id)
            }
        }
        .disabled(calendars.isEmpty)
    }
}
