import Foundation

extension MessageSort: CaseIterable {
    public static var allCases: [MessageSort] {
        [.dateNewest, .dateOldest, .sender, .subject, .unreadFirst, .flaggedFirst, .attachmentsFirst]
    }

    /// The name the choice is saved under — not the enum's own, so a renamed
    /// case never silently resets what somebody picked.
    var storageName: String {
        switch self {
        case .dateNewest: "dateNewest"
        case .dateOldest: "dateOldest"
        case .sender: "sender"
        case .subject: "subject"
        case .unreadFirst: "unreadFirst"
        case .flaggedFirst: "flaggedFirst"
        case .attachmentsFirst: "attachmentsFirst"
        }
    }

    static func stored() -> MessageSort {
        let name = UserDefaults.standard.string(forKey: "messageSort")
        return allCases.first { $0.storageName == name } ?? .dateNewest
    }

    var title: String {
        switch self {
        case .dateNewest: String(localized: "Сначала новые")
        case .dateOldest: String(localized: "Сначала старые")
        case .sender: String(localized: "По отправителю")
        case .subject: String(localized: "По теме")
        case .unreadFirst: String(localized: "Непрочитанные сверху")
        case .flaggedFirst: String(localized: "С флажком сверху")
        case .attachmentsFirst: String(localized: "С вложениями сверху")
        }
    }

    var symbol: String {
        switch self {
        case .dateNewest: "arrow.down.circle"
        case .dateOldest: "arrow.up.circle"
        case .sender: "person"
        case .subject: "textformat"
        case .unreadFirst: "envelope.badge"
        case .flaggedFirst: "flag"
        case .attachmentsFirst: "paperclip"
        }
    }
}
