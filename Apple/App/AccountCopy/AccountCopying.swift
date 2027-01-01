import SwiftUI

/// Something of one account kept as a copy in others: contacts, calendars, reminders or notes. It goes one way: what is
/// new is added there, what changed changes there too, and nothing is ever deleted.
@MainActor
protocol AccountCopying: AnyObject, Observable {
    var use: MailboxUse { get }
    /// The account it comes from, by its id.
    var from: String { get set }
    var sources: [CopyPlace] { get }
    /// Where it can go: the app's own space first, then the mailboxes, without the one it comes from.
    var targets: [CopyPlace] { get }
    var to: Set<String> { get }
    var working: Set<String> { get }
    var problem: [String: String] { get }
    func count(_ account: String) -> (there: Int, total: Int)?
    var missed: [CopyMissed] { get }
    func set(_ account: String, _ on: Bool) async
    func run(all: Bool) async
}

/// All four, in the order of the sections.
@MainActor
enum AccountCopies {
    static let all: [any AccountCopying] = [PeopleCopy.shared, AccountCopy.calendars, AccountCopy.reminders, AccountCopy.notes]
    static func of(_ use: MailboxUse) -> any AccountCopying { all.first { $0.use == use } ?? PeopleCopy.shared }

    static func run() async { for c in all where !Task.isCancelled { await c.run(all: false) } }
    /// Whether the calendars or the reminders of this mailbox are copied: its server is asked then, shown or not.
    static func needsCalendars(_ account: String) -> Bool { AccountCopy.calendars.needs(account) || AccountCopy.reminders.needs(account) }
    /// The mailbox is gone from the app. Its contacts are taken back by `ContactsMail`.
    static func forget(_ account: String) { for c in [AccountCopy.calendars, .reminders, .notes] { c.forget(account) } }
}

struct CopyMissed: Identifiable, Equatable {
    var id: String { name + why }
    let name: String, why: String
}

/// An end of a copy.
struct CopyPlace: Identifiable, Equatable {
    enum Kind { case own, apple, mailbox }
    let id: String, name: String
    let kind: Kind
    /// Why nothing can go there.
    var never: String?

    static let own = "local"

    @MainActor static func own(_ part: OwnPart) -> CopyPlace { CopyPlace(id: own, name: OwnPart.name, kind: .own) }
    @MainActor static func mailbox(_ a: AccountConfig, never: String? = nil) -> CopyPlace {
        CopyPlace(id: a.id, name: MailStore.shared.name(of: a), kind: .mailbox, never: never)
    }

    /// What tells it from another of the same name: "iCloud" may be Apple's Contacts and a mailbox too.
    @MainActor func about(_ use: MailboxUse) -> String {
        switch kind {
        case .own: use.part.map { DeviceSync.shared.enabled && $0.carried ? String(localized: "В приложении, общие через iCloud") : String(localized: "В приложении, только здесь") } ?? ""
        case .apple: String(localized: "Приложение «Контакты» Apple")
        case .mailbox: MailStore.shared.allAccounts.first { $0.id == id }.flatMap { $0.email == name ? nil : $0.email } ?? ""
        }
    }
}

extension MailboxUse {
    var part: OwnPart? {
        switch self {
        case .mail: nil
        case .calendar: .calendars
        case .reminders: .reminders
        case .contacts: .contacts
        case .notes: .notes
        }
    }

    /// "Calendars" where all of them are meant.
    var copied: String {
        switch self {
        case .mail: String(localized: "Почта")
        case .calendar: String(localized: "Календари")
        case .reminders: String(localized: "Напоминания")
        case .contacts: String(localized: "Контакты")
        case .notes: String(localized: "Заметки")
        }
    }
}
