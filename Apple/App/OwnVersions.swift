import Foundation

/// The versions of server files (events, reminders) this device wrote itself.
///
/// A server takes a change only for the version it has now. A page that stays open knows the version it
/// was opened with, so its second change went out with an old one and came back as "changed on another
/// device" though nobody else had touched it. Here is kept which versions our own
/// writes replaced; a version that somebody else replaced is not known here and stays a conflict.
@MainActor
final class OwnVersions {
    private var written: [String: (replaced: Set<String>, latest: String)] = [:]
    private var turns: [String: (id: UUID, end: Task<Void, Never>)] = [:]

    static func key(_ account: String, _ collection: String, _ href: String) -> String { "\(account)|\(collection)|\(href)" }

    /// The version to name to the server for something seen as `etag`.
    func latest(_ key: String, _ etag: String) -> String {
        guard !etag.isEmpty, let w = written[key], w.replaced.contains(etag) else { return etag }
        return w.latest
    }

    func wrote(_ key: String, over old: String, now: String) {
        guard !old.isEmpty, !now.isEmpty, old != now else { return }
        // Not a continuation of our own writes: somebody else's version lies between, and what was
        // seen before that must stay a conflict.
        var replaced = written[key].flatMap { $0.latest == old ? $0.replaced : nil } ?? []
        replaced.insert(old)
        replaced.remove(now)
        written[key] = (replaced, now)
    }

    /// Changes of one file go one after another, each knowing what the one before it made.
    func turn<T: Sendable>(_ key: String, _ work: @escaping @MainActor () async -> T) async -> T {
        let before = turns[key]?.end
        let id = UUID()
        let mine = Task { @MainActor in
            await before?.value
            return await work()
        }
        turns[key] = (id, Task { _ = await mine.value })
        let result = await mine.value
        if turns[key]?.id == id { turns[key] = nil }
        return result
    }
}
