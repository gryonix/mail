import Foundation

/// How much a push may say about the mail. Every step above `wake` lets the
/// push relay read more of the mailbox's mail; see `PushRelay.warning`.
enum DeliveryDetail: String, CaseIterable, Identifiable, Codable {
    case wake, fact, sender, full

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wake:
            #if os(macOS)
            String(localized: "Только будит Mac")
            #else
            String(localized: "Только будит телефон")
            #endif
        case .fact: String(localized: "Новая почта на этом ящике")
        case .sender: String(localized: "Отправитель и тема")
        case .full: String(localized: "Начало письма")
        }
    }

    /// What the notification shows, and what it costs.
    var explanation: String {
        switch self {
        case .wake:
            #if os(macOS)
            String(localized: "Сервер лишь сообщает Mac «посмотри почту». Письмо забирает и уведомление показывает само приложение: ни сервер, ни Apple ничего о письме не передают. Минус: такое сообщение доходит, только пока приложение запущено; если оно закрыто, уведомления не будет.")
            #else
            String(localized: "Сервер лишь сообщает телефону «посмотри почту». Письмо забирает и уведомление показывает сам телефон: ни сервер, ни Apple ничего о письме не передают. Минус: iOS сама решает, будить ли приложение, и не будит его, если вы смахнули его из переключателя приложений — уведомления тогда не будет.")
            #endif
        case .fact:
            String(localized: "Уведомление «Новая почта» с адресом ящика и числом писем. Сервер видит, что письмо пришло и когда, но не читает его. Уведомление приходит само, даже если приложение закрыто.")
        case .sender:
            String(localized: "Показывает, от кого письмо и с какой темой. Для этого сервер читает заголовки каждого нового письма. Apple видит только зашифрованные данные.")
        case .full:
            String(localized: "Показывает и начало текста письма (примерно 1000 знаков; всё письмо в уведомление не помещается). Для этого сервер скачивает и читает каждое новое письмо. Вложения и картинки в уведомление не попадают. Apple видит только зашифрованные данные.")
        }
    }

    /// The same where nobody signs in to the mailbox for this device: what is shown, the device learns itself.
    var ownWords: String {
        switch self {
        case .wake: String(localized: "Устройство только будят: письмо забирает и уведомление показывает само приложение. Система решает, будить ли его, поэтому иногда уведомления не будет.")
        case .fact: String(localized: "Уведомление «Новая почта» с адресом ящика.")
        case .sender: String(localized: "Показывает, от кого письмо и с какой темой. Устройство узнаёт это само, ни gryonix, ни Apple этого не видят.")
        case .full: String(localized: "Показывает и начало письма. Через Mac приходят только отправитель и тема.")
        }
    }

    var needsKey: Bool { self != .wake }
}

/// The choice made for one mailbox: fetch on a schedule, or be pushed to.
/// The two exclude each other, but for a mailbox the person's Mac speaks for
/// (`MailStore.isPushed`): the Mac may sleep.
struct AccountDelivery: Codable, Equatable {
    var push = false
    var detail = DeliveryDetail.wake
}

enum Delivery {
    private static let key = "accountDelivery"

    private static var all: [String: AccountDelivery] {
        get {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let decoded = try? JSONDecoder().decode([String: AccountDelivery].self, from: data) else { return [:] }
            return decoded
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key)
        }
    }

    static func get(_ accountID: String) -> AccountDelivery {
        all[accountID] ?? AccountDelivery()
    }

    static func set(_ value: AccountDelivery, for accountID: String) {
        var current = all
        current[accountID] = value
        all = current
    }

    static func forget(_ accountID: String) {
        var current = all
        current[accountID] = nil
        all = current
    }
}
