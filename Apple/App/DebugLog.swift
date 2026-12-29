import Foundation
import os

/// A small trace kept in the app's Documents folder (`debug.log`), so that what happened on
/// a phone can be read back from it. Never leaves the device on its own.
enum DebugLog {
    private static let queue = DispatchQueue(label: "debuglog")
    private static let url = URL.documentsDirectory.appending(path: "debug.log")

    /// The same lines in the system's log too, where `log show` on the Mac reads them (the app's
    /// own folder is closed to other programs there).
    private static let system = Logger(subsystem: "com.skaymer.gryonixmail", category: "debug")

    static func write(_ line: String) {
        system.notice("\(line, privacy: .public)")
        let stamp = Date.now.formatted(.iso8601.time(includingFractionalSeconds: true))
        queue.async {
            let text = "\(stamp) \(line)\n"
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int), size > 300_000 {
                try? FileManager.default.removeItem(at: url)
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(text.utf8))
            } else {
                try? text.write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }
}
