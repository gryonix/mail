import AppIntents

/// The phrases Siri knows without being taught: they work from the first launch,
/// with the app's name in them. Every other action is in Shortcuts and is found
/// by Siri and Apple Intelligence by what it is called and described as.
struct GryonixShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ComposeMailIntent(),
                    phrases: ["Новое письмо в \(.applicationName)", "Напиши письмо в \(.applicationName)"],
                    shortTitle: "Новое письмо", systemImageName: "square.and.pencil")
        AppShortcut(intent: UnreadCountIntent(),
                    phrases: ["Сколько непрочитанных писем в \(.applicationName)", "Есть новые письма в \(.applicationName)"],
                    shortTitle: "Непрочитанные", systemImageName: "envelope.badge")
        AppShortcut(intent: LatestMailIntent(),
                    phrases: ["Прочитай последнее письмо в \(.applicationName)", "Последнее письмо в \(.applicationName)"],
                    shortTitle: "Последнее письмо", systemImageName: "envelope.open")
        AppShortcut(intent: CheckMailIntent(),
                    phrases: ["Проверь почту в \(.applicationName)", "Обнови почту в \(.applicationName)"],
                    shortTitle: "Проверить почту", systemImageName: "arrow.triangle.2.circlepath")
        AppShortcut(intent: SearchMailIntent(),
                    phrases: ["Найди письма в \(.applicationName)", "Поищи в почте в \(.applicationName)"],
                    shortTitle: "Найти письма", systemImageName: "magnifyingglass")
        AppShortcut(intent: DaySummaryIntent(),
                    phrases: ["Мой день в \(.applicationName)", "Что у меня сегодня в \(.applicationName)"],
                    shortTitle: "Мой день", systemImageName: "sun.max")
        AppShortcut(intent: NextEventIntent(),
                    phrases: ["Что дальше в календаре в \(.applicationName)", "Следующее событие в \(.applicationName)"],
                    shortTitle: "Следующее событие", systemImageName: "calendar")
        AppShortcut(intent: CreateEventIntent(),
                    phrases: ["Создай событие в \(.applicationName)", "Добавь событие в \(.applicationName)"],
                    shortTitle: "Создать событие", systemImageName: "calendar.badge.plus")
        // Ten are all the system takes.
        if #available(iOS 27.0, macOS 27.0, *) {
            AppShortcut(intent: SiriCreateReminder(),
                        phrases: ["Новое напоминание в \(.applicationName)", "Напомни мне в \(.applicationName)"],
                        shortTitle: "Создать напоминание", systemImageName: "checklist")
            AppShortcut(intent: SiriCreateNote(),
                        phrases: ["Новая заметка в \(.applicationName)", "Создай заметку в \(.applicationName)"],
                        shortTitle: "Создать заметку", systemImageName: "note.text.badge.plus")
        }
    }
}
