import SwiftUI

/// What the look of a row hangs on besides its letter, and what no view is told of when it changes: worked out once
/// for the whole list and handed down. A row is drawn anew when its letter or one of these is another one, not
/// each time the list around it is.
struct RowFacts: Equatable {
    /// "14:05" turns into the weekday, and that into a date.
    let day: Date
    /// Blocked and VIP senders, muted conversations, letters put off.
    let lists: Int
    let logos: Bool
    /// The model that writes the gists, and their language.
    let model: Bool
    let language: String

    @MainActor
    init(_ store: MailStore) {
        day = Calendar.current.startOfDay(for: .now)
        lists = store.objectWillChangeTick
        logos = Prefs.showBrandLogos
        model = AIAssistant.isReady
        language = SummaryTarget.code
    }
}

extension EnvironmentValues {
    @Entry var rowFacts: RowFacts?
}

extension MessageRow: Equatable {
    nonisolated static func == (a: Self, b: Self) -> Bool { a.message == b.message }
}

extension ThreadRow: Equatable {
    /// `toggle` does the same for the same conversation.
    nonisolated static func == (a: Self, b: Self) -> Bool { a.isExpanded == b.isExpanded && a.thread == b.thread }
}

extension ThreadLetterRow: Equatable {
    /// Whether it unfolds counts only when it first appears.
    nonisolated static func == (a: Self, b: Self) -> Bool { a.compact == b.compact && a.place == b.place && a.message == b.message }
}

extension RowPreview: Equatable {
    nonisolated static func == (a: Self, b: Self) -> Bool { a.text == b.text && a.attachment == b.attachment && a.message == b.message }
}

/// A menu whose items are worked out when it is opened. `contextMenu` asks for them at once, for every row on every
/// drawing of the list, and some of them read the database.
struct WhenOpened<Items: View>: View {
    @ViewBuilder let items: () -> Items
    var body: some View { items() }
}

// What changes while letters are being fetched is asked for in views of its own: read by the list, each step of a
// refresh went through all of its rows.

extension MailStore {
    /// The line under the name of a list.
    func listStatus(_ count: Int) -> String {
        if isSyncing || backgroundSyncing { return String(localized: "Обновление…") }
        if lastError != nil { return String(localized: "Не удалось обновить") }
        return String(localized: "Писем: \(count)")
    }
}

struct ListStatus<Content: View>: View {
    @Environment(MailStore.self) private var store
    let count: Int
    @ViewBuilder let content: (String) -> Content
    var body: some View { content(store.listStatus(count)) }
}

/// Over a list without rows, once it is known that there are none.
struct NothingListed: View {
    @Environment(MailStore.self) private var store

    var body: some View {
        if !store.isSyncing && !(store.searchingServer && !store.searchText.isEmpty) {
            ContentUnavailableView("Пусто", systemImage: "tray")
        }
    }
}
