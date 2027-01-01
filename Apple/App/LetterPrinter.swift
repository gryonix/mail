import SwiftUI
import WebKit

/// A letter on paper or as a PDF: who wrote it, to whom, when and about what, then the letter as it is read here,
/// with its pictures, on pages.
@MainActor
enum LetterPrinter {
    /// The page while it is loaded and printed.
    private static var busy: [Page] = []

    /// A letter, or a note as a page of its own.
    enum Source {
        case letter(MessageHeader), note(title: String, html: String)

        var title: String {
            let s = switch self { case .letter(let l): l.subject; case .note(let t, _): t }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if case .note = self, t.isEmpty { return String(localized: "Новая заметка") }
            return t.isEmpty ? String(localized: "Без темы") : t
        }
        var key: String { switch self { case .letter(let l): "\(l.uid)"; case .note: "note" } }
    }

    static func print(_ letter: MessageHeader) async { await print(.letter(letter)) }
    static func savePDF(_ letter: MessageHeader) async { await savePDF(.letter(letter)) }

    static func print(_ letter: Source) async {
        guard let page = await page(of: letter) else { return }
        #if os(iOS)
        let job = UIPrintInteractionController.shared
        let info = UIPrintInfo(dictionary: nil)
        info.jobName = title(letter)
        info.outputType = .general
        job.printInfo = info
        job.printFormatter = page.web.viewPrintFormatter()
        if !job.present(animated: true, completionHandler: { _, _, _ in done(page) }) { done(page) }
        #else
        page.run(title: title(letter), to: nil) { _ in done(page) }
        #endif
    }

    /// Ready to be shared on the phone; on the Mac the person says where it goes.
    static func savePDF(_ letter: Source) async {
        #if os(iOS)
        guard let url = await pdf(of: letter) else { MailStore.shared.report(message: String(localized: "Не удалось сохранить PDF.")); return }
        #if DEBUG
        if let copy = ProcessInfo.processInfo.environment["GM_UITEST_PDF"] { try? FileManager.default.copyItem(atPath: url.path, toPath: copy) }
        #endif
        AttachmentPresenter.share(url)
        #else
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName(letter)
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if await !writePDF(letter, to: url) { MailStore.shared.report(message: String(localized: "Не удалось сохранить PDF.")) }
        #endif
    }

    /// A PDF of its own, among the temporary files.
    static func pdf(of letter: MessageHeader) async -> URL? { await pdf(of: .letter(letter)) }
    static func pdf(of letter: Source) async -> URL? {
        let folder = FileManager.default.temporaryDirectory.appending(path: "gryonixMail/pdf-\(letter.key)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: fileName(letter))
        return await writePDF(letter, to: url) ? url : nil
    }

    private static func writePDF(_ letter: Source, to url: URL) async -> Bool {
        guard let page = await page(of: letter) else { return false }
        defer { done(page) }
        #if os(iOS)
        let sheets = Sheets()
        sheets.addPrintFormatter(page.web.viewPrintFormatter(), startingAtPageAt: 0)
        let count = sheets.numberOfPages
        guard count > 0 else { return false }
        let data = NSMutableData()
        UIGraphicsBeginPDFContextToData(data, sheets.paperRect, [kCGPDFContextTitle as String: title(letter)])
        sheets.prepare(forDrawingPages: NSRange(location: 0, length: count))
        for i in 0..<count {
            UIGraphicsBeginPDFPage()
            sheets.drawPage(at: i, in: UIGraphicsGetPDFContextBounds())
        }
        UIGraphicsEndPDFContext()
        return data.write(to: url, atomically: true)
        #else
        return await withCheckedContinuation { go in page.run(title: title(letter), to: url) { go.resume(returning: $0) } }
        #endif
    }

    private static func done(_ page: Page) { busy.removeAll { $0 === page } }

    private static func title(_ letter: Source) -> String { letter.title }
    static func fileName(_ letter: MessageHeader) -> String { fileName(.letter(letter)) }

    static func fileName(_ letter: Source) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?*\"<>|").union(.controlCharacters)
        let clean = title(letter).components(separatedBy: bad).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return (clean.isEmpty ? "PDF" : String(clean.prefix(80))) + ".pdf"
    }

    // MARK: The page

    /// A4, and Letter where that is what printers hold.
    nonisolated static var paper: CGSize {
        ["US", "CA", "MX", "PH", "CL", "CO"].contains(Locale.current.region?.identifier ?? "") ? CGSize(width: 612, height: 792) : CGSize(width: 595.2, height: 841.8)
    }
    nonisolated static let margin: CGFloat = 40

    private static func page(of source: Source) async -> Page? {
        switch source {
        case .letter(let letter): return await page(of: letter)
        case .note(_, let html):
            let page = Page(context: nil)
            busy.append(page)
            await page.load(html)
            return page
        }
    }

    private static func page(of letter: MessageHeader) async -> Page? {
        let store = MailStore.shared
        guard let body = await store.body(for: letter) else { return nil }
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        func line(_ label: String, _ value: String) -> String {
            value.isEmpty ? "" : "<div style=\"margin:0 0 3px\"><span style=\"color:#777\">\(esc(label)):</span> \(esc(value))</div>"
        }
        let from = letter.fromName.isEmpty ? letter.fromAddr : "\(letter.fromName) <\(letter.fromAddr)>"
        let date = Date(timeIntervalSince1970: TimeInterval(letter.dateUnix)).formatted(date: .long, time: .shortened)
        let files = body.attachments.filter { !$0.shownInline }.map { "\($0.filename) (\(MailFormat.size($0.size)))" }.joined(separator: ", ")
        let head = """
        <div style="all:initial;display:block;font:13px -apple-system,sans-serif;color:#000;border-bottom:1px solid #bbb;padding:0 0 12px;margin:0 0 16px">
        <div style="font:600 19px -apple-system,sans-serif;margin:0 0 8px">\(esc(title(.letter(letter))))</div>
        \(line(String(localized: "От"), from))\(line(String(localized: "Кому"), letter.toAddrs))\(line(String(localized: "Копия"), letter.ccAddrs))\
        \(line(String(localized: "Дата"), date))\(line(String(localized: "Вложения"), files))
        </div>
        """
        var inside: String
        if let html = body.html, !html.isEmpty { inside = html } else {
            inside = "<div style=\"white-space:pre-wrap\">\(esc(body.text ?? ""))</div>"
        }
        // The head goes into the letter's own page, before what is written there.
        if let at = inside.range(of: #"<body\b[^>]*>"#, options: [.regularExpression, .caseInsensitive]) { inside.insert(contentsOf: head, at: at.upperBound) }
        else { inside = head + inside }
        let context = InlineAttachmentContext(letter, body.attachments)
        let source = HTMLBodyView(html: inside, showRemoteContent: RemoteContent.allowed(for: letter.accountId), attachments: context)
        let page = Page(context: context)
        busy.append(page)
        await page.load(source.document(viewportWidth: paper.width - 2 * margin))
        return page
    }

    private final class Page: NSObject, WKNavigationDelegate {
        let web: WKWebView
        private let loader = InlineAttachmentLoader()
        private var loaded: CheckedContinuation<Void, Never>?
        #if os(macOS)
        private var finished: ((Bool) -> Void)?
        #endif

        init(context: InlineAttachmentContext?) {
            loader.context = context
            web = HTMLBodyView.makeWebView(loader: loader)
            web.frame = CGRect(origin: .zero, size: LetterPrinter.paper)
            super.init()
            web.navigationDelegate = self
        }

        /// Until the text and its pictures are there; one that never comes is not waited for longer than this.
        func load(_ html: String) async {
            let limit = Task { try? await Task.sleep(for: .seconds(12)); if !Task.isCancelled { ready() } }
            await withCheckedContinuation { loaded = $0; web.loadHTMLString(html, baseURL: nil) }
            limit.cancel()
        }

        private func ready() { loaded?.resume(); loaded = nil }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(HTMLBodyView.isOwnPage(action) ? .allow : .cancel)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { ready() }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { ready() }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { ready() }

        #if os(macOS)
        /// The system's print panel, or a file without any.
        func run(title: String, to url: URL?, then: @escaping (Bool) -> Void) {
            let info = NSPrintInfo.shared.copy() as! NSPrintInfo
            if url != nil { info.paperSize = LetterPrinter.paper }
            (info.leftMargin, info.rightMargin, info.topMargin, info.bottomMargin) = (LetterPrinter.margin, LetterPrinter.margin, LetterPrinter.margin, LetterPrinter.margin)
            info.horizontalPagination = .fit
            info.verticalPagination = .automatic
            info.isHorizontallyCentered = false
            info.isVerticallyCentered = false
            if let url {
                info.jobDisposition = .save
                info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
            }
            let job = web.printOperation(with: info)
            job.jobTitle = title
            job.showsPrintPanel = url == nil
            job.showsProgressPanel = url == nil
            // WebKit's print view has no size of its own until it is given one.
            job.view?.frame = NSRect(origin: .zero, size: info.paperSize)
            finished = then
            guard let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: \.isVisible) else { then(false); return }
            job.runModal(for: window, delegate: self, didRun: #selector(didRun(_:success:context:)), contextInfo: nil)
        }

        @objc private func didRun(_ job: NSPrintOperation, success: Bool, context: UnsafeMutableRawPointer?) {
            finished?(success)
            finished = nil
        }
        #endif
    }

    #if os(iOS)
    private final class Sheets: UIPrintPageRenderer {
        override var paperRect: CGRect { CGRect(origin: .zero, size: LetterPrinter.paper) }
        override var printableRect: CGRect { paperRect.insetBy(dx: LetterPrinter.margin, dy: LetterPrinter.margin) }
    }
    #endif
}

struct LetterPrintButtons: View {
    let letter: MessageHeader

    var body: some View {
        #if os(iOS)
        Button { Task { await LetterPrinter.savePDF(letter) } } label: { Label("Поделиться как PDF", systemImage: "square.and.arrow.up") }
        #else
        Button { Task { await LetterPrinter.savePDF(letter) } } label: { Label("Экспортировать как PDF…", systemImage: "square.and.arrow.down") }
        #endif
        Button { Task { await LetterPrinter.print(letter) } } label: { Label("Напечатать…", systemImage: "printer") }
    }
}
