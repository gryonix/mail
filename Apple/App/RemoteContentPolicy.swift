import SwiftUI

/// Remote content (pictures and the like that reveal the message was opened)
/// is blocked by default. The general choice is in Settings → Letters; a
/// mailbox can have its own, which wins over it: always shown, or always blocked.
enum RemoteContent {
    enum Choice: String, CaseIterable, Identifiable {
        case inherit, always, never
        var id: String { rawValue }
        var title: String {
            switch self {
            case .inherit: String(localized: "Как для всех ящиков")
            case .always: String(localized: "Всегда показывать")
            case .never: String(localized: "Всегда блокировать")
            }
        }
    }

    private static let key = "remoteContentByAccount"

    private static var all: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    static func choice(for accountID: String) -> Choice { Choice(rawValue: all[accountID] ?? "") ?? .inherit }

    static func set(_ choice: Choice, for accountID: String) {
        var current = all
        current[accountID] = choice == .inherit ? nil : choice.rawValue
        all = current
    }

    /// Whether a message of this mailbox opens with its remote content shown.
    static func allowed(for accountID: String) -> Bool {
        switch choice(for: accountID) {
        case .always: true
        case .never: false
        case .inherit: Prefs.loadRemoteImages
        }
    }
}

/// The mailbox's own choice about remote content, for the screens that list
/// the mailboxes' settings.
struct RemoteContentPicker: View {
    let accountID: String
    @State private var choice: RemoteContent.Choice

    init(accountID: String) {
        self.accountID = accountID
        _choice = State(initialValue: RemoteContent.choice(for: accountID))
    }

    var body: some View {
        Picker("Внешний контент", selection: $choice) {
            ForEach(RemoteContent.Choice.allCases) { Text($0.title).tag($0) }
        }
        .onChange(of: choice) { _, new in RemoteContent.set(new, for: accountID) }
    }
}
