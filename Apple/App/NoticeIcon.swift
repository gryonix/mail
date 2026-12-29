import SwiftUI
import UserNotifications
#if os(iOS)
import Intents
import UIKit
#endif

/// The picture of a notification that is not a letter's. iOS puts the app's own icon, the envelope, on every
/// notification, so a reminder looked like mail. The one other large picture it draws is
/// that of a sender, with the app's icon small in its corner: a reminder comes with the tick of the Reminders
/// tab in the colour of its list, an event with the calendar in the colour of its calendar. Letters keep the
/// envelope. On the Mac the picture stands at the right: a sender's needs a right a Developer ID app has not.
enum NoticeIcon {
    enum Kind: String { case reminder, event }

    /// `id`: what the notification is about; `rgb`: the colour of its list or calendar.
    static func dress(_ content: UNMutableNotificationContent, _ kind: Kind, id: String, rgb: [Double]?) -> UNNotificationContent {
        #if os(iOS)
        guard let picture = picture(kind, rgb: rgb) else { return content }
        let sender = INPerson(personHandle: INPersonHandle(value: "\(kind.rawValue)|\(id)", type: .unknown), nameComponents: nil,
                              displayName: content.title, image: INImage(imageData: picture), contactIdentifier: nil,
                              customIdentifier: "\(kind.rawValue)|\(id)")
        let intent = INSendMessageIntent(recipients: nil, outgoingMessageType: .outgoingMessageText, content: content.body,
                                         speakableGroupName: nil, conversationIdentifier: content.threadIdentifier.isEmpty ? id : content.threadIdentifier,
                                         serviceName: nil, sender: sender, attachments: nil)
        // Not donated: Siri is not to take reminders for people. Refused, it stays a plain notification.
        do { return try content.updating(from: intent) } catch {
            DebugLog.write("notice picture refused: \(error)")
            return content
        }
        #else
        // The system moves the file away, so each notification brings its own.
        guard let picture = picture(kind, rgb: rgb) else { return content }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("notice-\(UUID().uuidString).png")
        guard (try? picture.write(to: file)) != nil, let a = try? UNNotificationAttachment(identifier: kind.rawValue, url: file) else { return content }
        content.attachments = [a]
        return content
        #endif
    }

    /// White on the colour, all the way to the edges: the system cuts the circle.
    private static func picture(_ kind: Kind, rgb: [Double]?) -> Data? {
        let c = rgb.flatMap { $0.count >= 3 ? $0 : nil } ?? (kind == .reminder ? [0, 0.48, 1] : [1, 0.23, 0.19])
        let side: CGFloat = 180, symbol = kind == .reminder ? "checklist" : "calendar"
        #if os(iOS)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
            UIColor(red: c[0], green: c[1], blue: c[2], alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            guard let glyph = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: side * 0.46, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal) else { return }
            glyph.draw(at: CGPoint(x: (side - glyph.size.width) / 2, y: (side - glyph.size.height) / 2))
        }
        #else
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(side), pixelsHigh: Int(side), bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSColor(red: c[0], green: c[1], blue: c[2], alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: 0, y: 0, width: side, height: side)).fill()
        let look = NSImage.SymbolConfiguration(pointSize: side * 0.42, weight: .semibold).applying(.init(paletteColors: [.white]))
        if let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(look) {
            glyph.draw(in: NSRect(x: (side - glyph.size.width) / 2, y: (side - glyph.size.height) / 2, width: glyph.size.width, height: glyph.size.height))
        }
        return bitmap.representation(using: .png, properties: [:])
        #endif
    }

    // The colours of the reminder lists, for a notification made while the lists are not read yet.
    private static let store = "noticeListColours"
    static func keep(_ colours: [String: [Double]]) {
        guard !colours.isEmpty, UserDefaults.standard.dictionary(forKey: store) as? [String: [Double]] != colours else { return }
        UserDefaults.standard.set(colours, forKey: store)
    }
    static func colour(ofList key: String) -> [Double]? { (UserDefaults.standard.dictionary(forKey: store) as? [String: [Double]])?[key] }
}
