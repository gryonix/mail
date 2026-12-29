#if os(iOS)
import AppIntents

/// Turns the calendar's Dynamic Island on or off, from Shortcuts, the Action button or Siri: the
/// one switch that is wanted at once, without opening the app.
struct ToggleDynamicIslandIntent: AppIntent {
    static let title: LocalizedStringResource = "Переключить Dynamic Island"
    static let description = IntentDescription("Включает или выключает события календаря на Dynamic Island.")

    @Parameter(title: "Включить") var turnOn: Bool?

    @MainActor
    func perform() async throws -> some IntentResult {
        CalendarIsland.setMaster(turnOn ?? !CalendarIsland.master)
        return .result()
    }
}
#endif
