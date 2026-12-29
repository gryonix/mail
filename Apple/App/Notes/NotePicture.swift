import ImageIO
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The files of the pictures, kept small enough for a note on every device.
@MainActor
enum NotePictures {
    static let arrivedName = Notification.Name("gmNotePictures")
    private static let cache: NSCache<NSString, NoteImage> = {
        let c = NSCache<NSString, NoteImage>()
        c.countLimit = 60
        return c
    }()

    /// A picture came down from iCloud: the open note is drawn again.
    static func arrived() { NotificationCenter.default.post(name: arrivedName, object: nil) }

    static func image(_ name: String) -> NoteImage? {
        if let known = cache.object(forKey: name as NSString) { return known }
        guard let image = NoteFileAccess.data(name).flatMap(NoteImage.init(data:)) else { return nil }
        cache.setObject(image, forKey: name as NSString)
        return image
    }

    /// The locked notes were closed: nothing of them stays in the memory.
    static func forget() { cache.removeAllObjects() }

    /// Any file, kept as it is.
    static func add(file data: Data, name: String, ext: String, kind: NoteLine.Kind = .file, locked: Bool) async -> NoteLine? {
        guard let bytes = NotesLock.shared.sealed(data, locked) else { return nil }
        let file = UUID().uuidString + "." + (ext.isEmpty ? "bin" : ext.lowercased()) + (locked ? NoteFileAccess.sealed : "")
        await NotesStore.shared.disk.addPicture(bytes, file)
        var line = NoteLine(kind)
        line.file = file
        line.name = name
        return line
    }

    /// Made smaller, turned upright and written among the files; the line for the note.
    static func add(_ data: Data, locked: Bool = false) async -> NoteLine? {
        let made = await Task.detached(priority: .userInitiated) { () -> (Data, CGSize)? in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 2048,
                  ] as CFDictionary) else { return nil }
            let out = NSMutableData()
            guard let to = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(to, small, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
            return CGImageDestinationFinalize(to) ? (out as Data, CGSize(width: small.width, height: small.height)) : nil
        }.value
        guard let made, let bytes = NotesLock.shared.sealed(made.0, locked) else { return nil }
        let name = UUID().uuidString + ".jpg" + (locked ? NoteFileAccess.sealed : "")
        await NotesStore.shared.disk.addPicture(bytes, name)
        var line = NoteLine(.picture)
        line.file = name
        line.width = made.1.width
        line.height = made.1.height
        return line
    }
}
