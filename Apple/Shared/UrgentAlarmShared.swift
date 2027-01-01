#if os(iOS)
import AlarmKit
import AppIntents
import Foundation

/// What the island and the Lock Screen card of a snoozed urgent reminder show beside its title.
@available(iOS 26.0, *)
struct UrgentReminderMeta: AlarmMetadata {
    /// The reminder as its island names it (`ReminderIsland.key`): the round box ticks it off by this.
    var eventID = ""
    var title = ""
    var list = ""
    /// The list's symbol.
    var symbol = "list.bullet"
    var rgb = 0
}

/// "Stop" on the snoozed alarm: it does not ring again. The reminder stays as it is.
struct StopUrgentAlarmIntent: LiveActivityIntent {
    static var title: LocalizedStringResource { "Остановить" }
    static var isDiscoverable: Bool { false }

    @Parameter(title: "Напоминание") var alarmID: String

    init() {}
    init(alarmID: String) { self.alarmID = alarmID }

    func perform() async throws -> some IntentResult {
        if #available(iOS 26.0, *), let id = UUID(uuidString: alarmID) { try? AlarmManager.shared.cancel(id: id) }
        return .result()
    }
}
#endif
