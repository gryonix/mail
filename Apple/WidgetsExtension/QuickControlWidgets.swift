import SwiftUI
import WidgetKit

struct NewLetterControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "gryonixMailNewLetter") {
            ControlWidgetButton(action: NewLetterControlIntent()) { Label("Новое письмо", systemImage: "square.and.pencil") }
        }
        .displayName("Новое письмо")
        .description("Открывает пустое письмо.")
    }
}

struct NewEventControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "gryonixMailNewEvent") {
            ControlWidgetButton(action: NewEventControlIntent()) { Label("Новое событие", systemImage: "calendar.badge.plus") }
        }
        .displayName("Новое событие")
        .description("Открывает новое событие календаря.")
    }
}

struct NewReminderControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "gryonixMailNewReminder") {
            ControlWidgetButton(action: NewReminderControlIntent()) { Label("Новое напоминание", systemImage: "checklist") }
        }
        .displayName("Новое напоминание")
        .description("Открывает новое напоминание.")
    }
}
