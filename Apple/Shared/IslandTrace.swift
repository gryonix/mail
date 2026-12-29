#if os(iOS)
import Foundation
import UserNotifications

/// What is left of an island. The rule: a reminder's or an event's ring is the island
/// alone, with nothing after it; a letter's leaves a line without sound or banner. Both the app and the island itself (the widget
/// extension that draws it) keep to it: the island is drawn even when iOS did not wake the app in time.
enum IslandTrace {
    static let prefix = "gm-late-"

    static func name(_ key: String) -> String { prefix + ShortIsland.digest(key) }

    /// Puts a notification without sound and banner at `at`. `counts`: the name it is counted under on
    /// the icon (a letter is counted as unread already).
    static func quiet(_ from: UNNotificationContent, id: String, at: Date, counts key: String?) {
        guard let c = from.mutableCopy() as? UNMutableNotificationContent else { return }
        c.sound = nil
        c.interruptionLevel = .passive
        if let key, var badge = IconBadge.load() {
            badge.missed = (badge.missed ?? [:]).merging([key: at]) { _, new in new }
            badge.save()
            c.badge = NSNumber(value: badge.total(at: at))
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c,
                                                                     trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(at.timeIntervalSinceNow, 1), repeats: false)))
    }

    /// The island is up: takes off what was planned for the same ring, should there be any.
    static func sweep(_ key: String) {
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { list in
            let loud = list.filter { !$0.identifier.hasPrefix(prefix) && $0.content.userInfo["islandKey"] as? String == key }
            if !loud.isEmpty { center.removePendingNotificationRequests(withIdentifiers: loud.map(\.identifier)) }
        }
        // An island that came late: the notification that stood in for it goes.
        center.getDeliveredNotifications { list in
            let loud = list.map(\.request).filter { !$0.identifier.hasPrefix(prefix) && $0.content.userInfo["islandKey"] as? String == key }
            if !loud.isEmpty { center.removeDeliveredNotifications(withIdentifiers: loud.map(\.identifier)) }
        }
    }
}
#endif
