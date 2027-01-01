import AppIntents

/// Something new in one tap: the buttons of Control Center, the Lock Screen and the Action button. The intents
/// are part of both the app and its widgets: the system runs them in the app, which is brought to the front.
enum QuickNew: String {
    case letter, event, reminder

    /// Set by the app at launch.
    @MainActor static var open: ((QuickNew) -> Void)?
}

struct NewLetterControlIntent: AppIntent {
    static let title: LocalizedStringResource = "Новое письмо"
    static let isDiscoverable = false
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground }
    static let openAppWhenRun = true

    @MainActor func perform() async throws -> some IntentResult {
        QuickNew.open?(.letter)
        return .result()
    }
}

struct NewEventControlIntent: AppIntent {
    static let title: LocalizedStringResource = "Новое событие"
    static let isDiscoverable = false
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground }
    static let openAppWhenRun = true

    @MainActor func perform() async throws -> some IntentResult {
        QuickNew.open?(.event)
        return .result()
    }
}

struct NewReminderControlIntent: AppIntent {
    static let title: LocalizedStringResource = "Новое напоминание"
    static let isDiscoverable = false
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground }
    static let openAppWhenRun = true

    @MainActor func perform() async throws -> some IntentResult {
        QuickNew.open?(.reminder)
        return .result()
    }
}
