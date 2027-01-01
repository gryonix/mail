import AppIntents
import SwiftUI

/// What "this" is, said to Siri: the letter, the event, the note, the list or the person that is open.
enum SiriScreen {
    static func letter(_ m: MessageHeader) -> EntityIdentifier { EntityIdentifier(for: MailMessageEntity.self, identifier: MailMessageEntity(m).id) }
    static func person(_ id: String) -> EntityIdentifier { EntityIdentifier(for: PersonEntity.self, identifier: id) }

    static func event(_ e: CalEvent) -> EntityIdentifier? {
        if #available(iOS 27.0, macOS 27.0, *) { EntityIdentifier(for: SiriEvent.self, identifier: CalendarEventEntity(e).id) } else { nil }
    }
    static func note(_ id: String) -> EntityIdentifier? {
        if #available(iOS 27.0, macOS 27.0, *) { EntityIdentifier(for: SiriNote.self, identifier: id) } else { nil }
    }
    static func reminders(_ list: String) -> EntityIdentifier? {
        if #available(iOS 27.0, macOS 27.0, *), !list.isEmpty { EntityIdentifier(for: SiriReminderList.self, identifier: list) } else { nil }
    }
    static func reminder(_ id: String) -> EntityIdentifier? {
        if #available(iOS 27.0, macOS 27.0, *), !id.isEmpty { EntityIdentifier(for: SiriReminder.self, identifier: id) } else { nil }
    }
}

/// "Find … in the app": the app's own search opens with the words.
@available(iOS 27.0, macOS 27.0, *)
@AppIntent(schema: .system.searchInApp)
struct SiriSearchInApp: ShowInAppSearchResultsIntent {
    static let title: LocalizedStringResource = "Найти в приложении"
    static let searchScopes: [StringSearchScope] = [.general]

    var criteria: StringSearchCriteria

    @MainActor
    func perform() async throws -> some IntentResult {
        #if os(macOS)
        SharedSearch.shared.search(criteria.term)
        #else
        MailStore.shared.spokenSearch = criteria.term
        MailStore.shared.requestedTab = "search"
        #endif
        return .result()
    }
}
