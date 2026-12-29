/// Whose a notice is, for the system's Focus filter (`UNNotificationContent.filterCriteria`).
enum NoticeOwner {
    static func mailbox(_ id: String) -> String { "mail|" + id }
    static func calendar(_ id: String) -> String { "cal|" + id }
}
