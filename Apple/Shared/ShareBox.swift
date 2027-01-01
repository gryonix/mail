import Foundation

/// What another app shared, on its way from the share extension into the app: a folder for each, in the group both may
/// open. It stays on this device and goes as soon as the app has taken it.
struct SharedParcel: Codable {
    enum Goal: String, Codable { case letter, note }
    struct File: Codable { var name: String, stored: String, type: String }

    var goal: Goal
    var subject = ""
    var text = ""
    var links: [String] = []
    var files: [File] = []
    var date = Date.now
}

enum ShareBox {
    static let host = "shared"
    static let link = URL(string: "gryonixmail://shared")!
    private static let list = "parcel.json"

    /// Nil where the group is not to be had: a build without a team.
    static var root: URL? {
        #if DEBUG
        if let at = ProcessInfo.processInfo.environment["GM_SHARE_BOX"] { return URL(fileURLWithPath: at, isDirectory: true) }
        #endif
        guard let id = Bundle.main.object(forInfoDictionaryKey: "GMShareGroup") as? String, !id.isEmpty, !id.hasPrefix("com."), !id.contains("$") else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)?.appending(path: "Parcels", directoryHint: .isDirectory)
    }

    /// A folder to fill; the app does not look at it before `close`.
    static func open() throws -> URL {
        guard let root else { throw CocoaError(.fileNoSuchFile) }
        let at = root.appending(path: "." + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: at, withIntermediateDirectories: true)
        return at
    }

    static func close(_ dir: URL, _ parcel: SharedParcel) throws {
        try JSONEncoder().encode(parcel).write(to: dir.appending(path: list))
        try FileManager.default.moveItem(at: dir, to: dir.deletingLastPathComponent().appending(path: String(dir.lastPathComponent.dropFirst()), directoryHint: .isDirectory))
    }

    /// What waits, the oldest first.
    static func waiting() -> [(dir: URL, parcel: SharedParcel)] {
        guard let root, let all = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return all.compactMap { dir in
            // Left half filled: the extension was closed over it.
            if dir.lastPathComponent.hasPrefix(".") {
                let made = (try? dir.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .now
                if made < .now - 86_400 { try? FileManager.default.removeItem(at: dir) }
                return nil
            }
            return (try? Data(contentsOf: dir.appending(path: list))).flatMap { try? JSONDecoder().decode(SharedParcel.self, from: $0) }.map { (dir, $0) }
        }
        .sorted { $0.1.date < $1.1.date }
    }

    static func file(_ f: SharedParcel.File, in dir: URL) -> Data? {
        guard !f.stored.contains("/"), !f.stored.hasPrefix(".") else { return nil }
        return try? Data(contentsOf: dir.appending(path: f.stored))
    }
}
