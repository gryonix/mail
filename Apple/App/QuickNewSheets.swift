import SwiftUI

/// A new event asked for from outside the calendar (Control Center, the Lock Screen).
struct QuickEvent: Identifiable { let id = UUID(); let start: Date }

struct QuickEventSheet: View {
    let request: QuickEvent
    @Environment(\.dismiss) private var dismiss
    @State private var ready = false

    var body: some View {
        let model = CalendarStore.shared
        Group {
            if ready {
                NewItemSheet(model: model, draft: .new(starting: request.start, model: model), hasTime: true) { dismiss() }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 460, minHeight: 520, idealHeight: 620)
        #endif
        .task {
            // The calendar may not have been opened yet: without its calendars the event has nowhere to go.
            if model.sources.isEmpty { await model.prepare(); model.refreshCalendars() }
            ready = true
        }
    }
}

extension MailStore {
    /// Something new, whatever is on screen; a letter being written is put aside first, not lost.
    func quickNew(_ what: QuickNew) async {
        _ = await IntentSupport.mail()
        // One page at a time: a sheet asked for while another is up is never shown.
        remindingOf = nil
        quickEvent = nil
        switch what {
        case .letter:
            guard composing == nil else { return }
            compose()
        case .event:
            quickEvent = QuickEvent(start: CalendarStore.nextFullHour())
        case .reminder:
            remindingOf = LetterReminder(draft: Reminder(accountID: "local", listID: "reminders"))
        }
    }
}

extension CalendarStore {
    /// The next full hour, as every calendar starts a new event.
    static func nextFullHour(_ now: Date = .now) -> Date {
        Calendar.current.nextDate(after: now, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? now
    }
}
