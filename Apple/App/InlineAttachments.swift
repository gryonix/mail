import SwiftUI
import WebKit

/// Where a letter's own attachments are drawn in its page: a picture the sender
/// put between two paragraphs is asked for as `gmatt://a/<index>`, and the app
/// answers from the message it keeps — nothing leaves the device. A card for a
/// file opens it through `gmatt-open:<index>` (see `LinkOpener`).
struct InlineAttachmentContext: Equatable {
    var accountId: String
    var mailbox: String
    var uid: UInt32
    var types: [UInt32: String]
    var sizes: [UInt32: Int]
    var names: [UInt32: String]
}

extension InlineAttachmentContext {
    /// Nil when nothing of the letter stands in its page.
    init?(_ message: MessageHeader, _ list: [AttachmentInfo]) {
        guard list.contains(where: \.shownInline) else { return nil }
        self.init(accountId: message.accountId, mailbox: message.mailbox, uid: message.uid,
                  types: Dictionary(uniqueKeysWithValues: list.map { ($0.index, $0.mimeType) }),
                  sizes: Dictionary(uniqueKeysWithValues: list.map { ($0.index, Int($0.size)) }),
                  names: Dictionary(uniqueKeysWithValues: list.map { ($0.index, $0.filename) }))
    }
}

/// What holding a picture or a file card in a letter offers.
enum AttachmentMenuAction { case open, share, save }

@MainActor
final class InlineAttachmentLoader: NSObject, WKURLSchemeHandler {
    nonisolated static let scheme = "gmatt"
    nonisolated static let openScheme = "gmatt-open"

    var context: InlineAttachmentContext?
    private var running: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// Pictures already read, by letter and index: a picture is asked for again
    /// whenever the page is laid out again.
    private static let cache = NSCache<NSString, NSData>()

    private static func placeholder(name: String, size: Int) -> Data {
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;") }
        let line = String(localized: "\(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)) · нажмите, чтобы открыть")
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 600 200"><rect width="600" height="200" rx="16" fill="#f1f1f4"/>\
        <text x="300" y="92" text-anchor="middle" font-family="-apple-system, sans-serif" font-size="26" font-weight="600" fill="#333">\(esc(String(name.prefix(40))))</text>\
        <text x="300" y="134" text-anchor="middle" font-family="-apple-system, sans-serif" font-size="22" fill="#888">\(esc(line))</text></svg>
        """
        return Data(svg.utf8)
    }

    nonisolated func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        nonisolated(unsafe) let task = urlSchemeTask
        let url = task.request.url
        Task { @MainActor in self.serve(task, url) }
    }

    nonisolated func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        nonisolated(unsafe) let task = urlSchemeTask
        Task { @MainActor in
            self.running[ObjectIdentifier(task)]?.cancel()
            self.running[ObjectIdentifier(task)] = nil
        }
    }

    private func serve(_ task: any WKURLSchemeTask, _ url: URL?) {
        guard let url, let context, let index = UInt32(url.lastPathComponent) else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        let key = "\(context.accountId)|\(context.mailbox)|\(context.uid)|\(index)" as NSString
        var type = context.types[index] ?? "application/octet-stream"
        let id = ObjectIdentifier(task as AnyObject)
        nonisolated(unsafe) let task = task
        running[id] = Task { @MainActor [weak self] in
            defer { self?.running[id] = nil }
            var data: Data
            // A picture over the size the person allows is not shown at once: a card
            // stands in its place, and a tap opens the picture.
            let size = context.sizes[index] ?? 0
            if type.hasPrefix("image/"), Prefs.attachmentTooBigToShow(size) {
                data = Self.placeholder(name: context.names[index] ?? "", size: size)
                type = "image/svg+xml"
                task.didReceive(URLResponse(url: url, mimeType: type, expectedContentLength: data.count, textEncodingName: nil))
                task.didReceive(data)
                task.didFinish()
                return
            }
            if let hit = Self.cache.object(forKey: key) {
                data = hit as Data
            } else {
                do {
                    data = try await MailStore.shared.engine.attachmentData(
                        accountId: context.accountId, mailbox: context.mailbox, uid: context.uid, index: index)
                } catch {
                    if !Task.isCancelled { task.didFailWithError(error) }
                    return
                }
                Self.cache.setObject(data as NSData, forKey: key, cost: data.count)
            }
            guard !Task.isCancelled else { return }
            task.didReceive(URLResponse(url: url, mimeType: type, expectedContentLength: data.count, textEncodingName: nil))
            task.didReceive(data)
            task.didFinish()
        }
    }
}

#if os(iOS)
import UIKit

@MainActor
enum AttachmentPresenter {
    static func share(_ url: URL) { present(UIActivityViewController(activityItems: [url], applicationActivities: nil)) }

    /// The system's "save to Files" sheet.
    static func saveToFiles(_ url: URL) { present(UIDocumentPickerViewController(forExporting: [url], asCopy: true)) }

    static func present(_ controller: UIViewController) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
        guard var top = scene?.keyWindow?.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        if let popover = controller.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        top.present(controller, animated: true)
    }
}
#endif
