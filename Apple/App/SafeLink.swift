import Foundation

/// Which addresses written by somebody else may be handed to the system. A letter, an invitation or a card can name
/// anything: a file of this Mac, a disk on a stranger's server, a command of another app.
enum SafeLink {
    private static let known: Set<String> = [
        "http", "https", "mailto", "tel", "sms", "facetime", "facetime-audio", "webcal", "webcals", "geo", "maps", "sip", "sips", "xmpp",
        // Meetings.
        "zoommtg", "zoomus", "msteams", "webex",
    ]
    /// Never, not even from the person's own note: the text may have come from anywhere.
    private static let harmful: Set<String> = [
        "file", "smb", "cifs", "afp", "nfs", "ftp", "ftps", "sftp", "ssh", "telnet", "vnc", "javascript", "data", "blob", "about", "applescript",
        "shortcuts", "workflow", "terminal", "x-man-page", "help", "itms-services",
    ]

    /// From a letter, an event or a card.
    static func allowed(_ url: URL) -> Bool { known.contains(url.scheme?.lowercased() ?? "") }

    /// From a note, where links to other apps are the person's own.
    static func allowedInNote(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return false }
        return !harmful.contains(scheme) && !scheme.hasPrefix("x-apple")
    }
}
