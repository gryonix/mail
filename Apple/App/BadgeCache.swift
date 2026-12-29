import SwiftUI
import CryptoKit
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The pictures on the round badges of the list — contact photos and company
/// logos — kept twice: decoded in memory, so a row that draws again does not
/// decode its PNG again, and as files in Caches, so after a launch a badge is
/// there with its row instead of starting as initials and changing a moment later.
///
/// Caches is the system's own place for what can be fetched again: it is not
/// backed up, and iOS may empty it when the phone runs out of space.
enum BadgeCache {
    /// A picture ready to draw.
    static func image(_ data: Data) -> Image? {
        #if os(iOS)
        guard let picture = UIImage(data: data) else { return nil }
        // Decoded now, once, instead of on every draw of the row.
        return Image(uiImage: picture.preparingForDisplay() ?? picture)
        #else
        return NSImage(data: data).map(Image.init(nsImage:))
        #endif
    }

    /// A folder in Caches, made if missing.
    static func folder(_ name: String) -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Every file of a folder with the day it was written, read in one go.
    static func listing(of folder: URL) -> [String: Date] {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
        var out: [String: Date] = [:]
        for file in files {
            out[file.lastPathComponent] = (try? file.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast
        }
        return out
    }

    /// Files nobody has needed for a long time go, so the folder does not only grow.
    /// A file in use is rewritten when it is checked again, which keeps it young.
    static func prune(_ folder: URL, olderThanDays days: Double) {
        Task.detached(priority: .background) {
            let limit = Date().addingTimeInterval(-days * 86_400)
            for (name, date) in listing(of: folder) where date < limit {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
        }
    }

    /// A file name that does not spell out the address it is for.
    static func hashed(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
