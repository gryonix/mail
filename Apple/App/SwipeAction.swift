import SwiftUI

/// What a swipe on a row can do. The choices live in the iOS Settings app
/// (Settings.bundle); the keys and defaults are here and in its Root.plist.
enum SwipeAction: String {
    case none, read, flag, archive, junk, delete

    /// Three places on each side, each its own setting. The first one is what a
    /// long swipe all the way across does.
    static let leadingKeys = ["swipeLeading1", "swipeLeading2", "swipeLeading3"]
    static let defaultLeading = ["read", "flag", "none"]
    static let defaultTrailing = ["delete", "archive", "none"]

    /// Before there were three places on the left there was one, "swipeLeading".
    static func migrate() {
        let d = UserDefaults.standard
        if let old = d.string(forKey: "swipeLeading"), d.string(forKey: leadingKeys[0]) == nil {
            d.set(old, forKey: leadingKeys[0])
        }
    }

    init(_ raw: String) { self = SwipeAction(rawValue: raw) ?? .none }
}

extension MessageList {
    /// The button for one action on one message, or nothing when it does not
    /// apply (no Archive folder, say).
    @ViewBuilder
    func swipeButton(_ action: SwipeAction, for message: MessageHeader) -> some View {
        switch action {
        case .none:
            EmptyView()
        case .read:
            Button {
                Task { await store.toggleUnread(message) }
            } label: {
                Label(message.seen ? "Не прочитано" : "Прочитано",
                      systemImage: message.seen ? "envelope.badge" : "envelope.open")
            }
            .tint(.blue)
        case .flag:
            Button {
                Task { await store.toggleFlag(message) }
            } label: {
                Label(message.flagged ? "Снять флажок" : "Флажок",
                      systemImage: message.flagged ? "flag.slash" : "flag")
            }
            .tint(.orange)
        case .archive:
            if store.has(.archive, for: message) {
                Button {
                    Task { await store.archive(message) }
                } label: {
                    Label("В архив", systemImage: "archivebox")
                }
                .tint(.green)
            }
        case .junk:
            if store.has(.junk, for: message) {
                Button {
                    Task { await store.markJunk(message) }
                } label: {
                    Label("В спам", systemImage: "xmark.bin")
                }
                .tint(.gray)
            }
        case .delete:
            Button(role: .destructive) {
                store.requestDelete(message)
            } label: {
                Label("Удалить", systemImage: "trash")
            }
        }
    }

    /// The same for a conversation. Flag and Junk act on the conversation's
    /// newest message — there is no such thing as a flagged conversation on
    /// the server — and are left off where that would mislead.
    @ViewBuilder
    func swipeButton(_ action: SwipeAction, for thread: MessageThread) -> some View {
        switch action {
        case .none, .junk:
            EmptyView()
        case .read:
            Button {
                Task { await store.markThreadRead(thread, seen: thread.unread > 0) }
            } label: {
                Label(thread.unread > 0 ? "Прочитано" : "Не прочитано",
                      systemImage: thread.unread > 0 ? "envelope.open" : "envelope.badge")
            }
            .tint(.blue)
        case .flag:
            if let newest = thread.messages.first {
                swipeButton(.flag, for: newest)
            }
        case .archive:
            if store.has(.archive, for: thread.messages.first) {
                Button {
                    Task { await store.archiveThread(thread) }
                } label: {
                    Label("В архив", systemImage: "archivebox")
                }
                .tint(.green)
            }
        case .delete:
            Button(role: .destructive) {
                store.requestDelete(thread)
            } label: {
                Label("Удалить", systemImage: "trash")
            }
        }
    }
}
