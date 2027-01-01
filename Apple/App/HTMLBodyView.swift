import SwiftUI
import WebKit

/// The message renderer. Three things make it safe, and all three matter:
///
/// * JavaScript is off at the WebView level, not by hoping the HTML has none.
/// * A `default-src 'none'` CSP means the page cannot fetch anything —
///   remote images, fonts, CSS `url()` — so tracking pixels do not fire and
///   the reader's IP is not handed to the sender. `showRemoteContent` widens
///   it to https, and only when the user asks per message; those pictures then
///   come through `LetterImages`, which keeps them on disk.
/// * `baseURL: nil` keeps relative URLs from resolving against anything real.
struct HTMLBodyView {
    let html: String
    let showRemoteContent: Bool
    /// The page's words in another language: each piece of text, as
    /// `HTMLText.split` gives it, and what to show in its place. Swapped in
    /// where they stand by the app's own script, so the page is not loaded
    /// again — not when more of the translation arrives, and not when the
    /// person switches between it and the original (an empty map).
    var translations: [String: String] = [:]
    /// The translation is still coming in: the line floats down the page.
    var translating = false
    /// How much of the letter is translated, 0…1: the line never waits for a
    /// piece it cannot find on the page, it keeps going by this.
    var progress: Double = 0
    /// The letter's own attachments that stand in its page (`gmatt:` pictures and
    /// file cards): which letter they come from, and what opens one.
    var attachments: InlineAttachmentContext? = nil
    var openAttachment: ((UInt32) -> Void)? = nil
    /// Days, numbers and addresses in the letter that can be touched, as it writes them.
    var marks: [LetterMark] = []
    var openDate: ((Int) -> Void)? = nil
    /// A link of the letter was opened in the browser.
    var openedLink: ((URL) -> Void)? = nil
    /// The numbers and addresses the marks stand for, who wrote the letter, and what is to be done with one.
    var contacts: [LetterContact] = []
    var sender = ""
    var onContact: ((LetterContact, LetterContact.Act) -> Void)? = nil
    /// Holding a picture or a file card: open, share, save to Files (the phone).
    var attachmentMenu: ((UInt32, AttachmentMenuAction) -> Void)? = nil
    /// iPhone: the letter is as tall as its content and the whole screen scrolls
    /// as one — header and body together, nothing scrolling inside anything.
    /// The view reports its content's height here.
    var height: Binding<CGFloat>? = nil
    /// iPhone: the letter is laid out and can be shown. Until then the web view is an
    /// empty white strip, which slid in with the page and grew into the letter.
    var onReady: (() -> Void)? = nil
    /// On the card of a conversation a letter without colours of its own takes those of the app, dark ones
    /// too: a white strip in a dark card is all it would be otherwise.
    var onCard = false
    /// Words and nothing else (`LetterView.page`): always in the app's colours.
    var plain = false
    private var takesColours: Bool { plain || onCard && !Self.hasLook(html) }

    /// Whether a page says anything about how it wants to look, or carries pictures drawn for white.
    static func hasLook(_ html: String) -> Bool {
        html.range(of: #"<(?:style|table|font|img|svg|link)\b|\b(?:style|class|bgcolor|color|background)\s*="#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The page the app itself put in. A letter goes nowhere on its own: no page that opens by itself, no form.
    static func isOwnPage(_ action: WKNavigationAction) -> Bool {
        action.navigationType == .other && action.targetFrame?.isMainFrame == true && action.request.url?.absoluteString == "about:blank"
    }

    static func makeWebView(loader: InlineAttachmentLoader) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(loader, forURLScheme: InlineAttachmentLoader.scheme)
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        // Pictures from the web come through the app and its disk cache.
        config.setURLSchemeHandler(LetterImages.shared, forURLScheme: LetterImages.scheme)
        #if os(macOS)
        let view = FlatWebView(frame: .zero, configuration: config)
        #else
        let view = LetterWebView(frame: .zero, configuration: config)
        #endif
        #if os(iOS)
        view.scrollView.backgroundColor = .clear
        view.isOpaque = false
        // The page is a light page (see the stylesheet): the letter's own dark-mode
        // rules must not switch on and paint grey text on its dark green.
        view.overrideUserInterfaceStyle = .light
        #else
        view.appearance = NSAppearance(named: .aqua)
        #endif
        return view
    }

    /// "As tall as the screen" (`100vh`) has no meaning on a page whose view is as tall as the
    /// page: the page grows, the view follows, the page grows again, up to millions of points.
    /// Such lengths, in the letter's styles only, are counted from a fixed screen instead.
    static func withoutScreenHeights(_ html: String) -> String {
        guard html.range(of: #"\d(?:[dsl]?v(?:h|b|max))\b"#, options: [.regularExpression, .caseInsensitive]) != nil,
              let styles = try? NSRegularExpression(
                pattern: #"<style\b[^>]*>.*?</style>|\bstyle\s*=\s*(?:"[^"]*"|'[^']*')"#,
                options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let least = try? NSRegularExpression(
                pattern: #"(min-(?:height|block-size)\s*:\s*)[\d.]+[dsl]?v(?:h|b|max)\b"#, options: .caseInsensitive),
              let length = try? NSRegularExpression(
                pattern: #"(?<![\w.#-])(\d*\.?\d+)[dsl]?v(?:h|b|max)\b"#, options: .caseInsensitive)
        else { return html }
        let out = NSMutableString(string: html)
        for style in styles.matches(in: html, range: NSRange(location: 0, length: out.length)).reversed() {
            let css = NSMutableString(string: out.substring(with: style.range))
            // At least a screen tall: as tall as what is in it.
            least.replaceMatches(in: css, range: NSRange(location: 0, length: css.length), withTemplate: "$1auto")
            for m in length.matches(in: css as String, range: NSRange(location: 0, length: css.length)).reversed() {
                let share = Double(css.substring(with: m.range(at: 1))) ?? 0
                css.replaceCharacters(in: m.range, with: "\(Int((share * 6.5).rounded()))px")
            }
            out.replaceCharacters(in: style.range, with: css as String)
        }
        return out as String
    }

    func document(viewportWidth: CGFloat? = nil) -> String {
        let cleaned = Prefs.protectMailActivity ? MailPrivacy.clean(self.html) : self.html
        // Allowed outside content goes through `LetterImages` (kept on disk);
        // plain https stays allowed for whatever the rewrite does not catch.
        let rewritten = showRemoteContent ? LetterImages.rewrite(cleaned) : cleaned
        // The letter's own viewport tag would come after ours and win: the app
        // decides the page's width, so it goes. So does everything else of that kind: `http-equiv=refresh`
        // opens a page by itself, and WebKit connects to its server before it asks whether it may.
        // A space stays in its place: with nothing there, "<li<link x>nk rel=preconnect>" became a tag again.
        let html = Self.withoutScreenHeights(rewritten.replacingOccurrences(
            of: #"<(?:meta|base|link)\b[^>]*(?:>|\z)"#, with: " ",
            options: [.regularExpression, .caseInsensitive]))
        let cached = "\(LetterImages.scheme):"
        let own = "\(InlineAttachmentLoader.scheme):"
        let imgSrc = showRemoteContent ? "\(cached) https: data: \(own)" : "data: \(own)"
        let fonts = showRemoteContent ? "\(cached) https:" : "'none'"
        let remote = showRemoteContent ? "https:" : "'none'"
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="\(viewportWidth.map { "width=\(Int($0.rounded(.up)))" } ?? "width=device-width, initial-scale=1")">
        <meta name="referrer" content="no-referrer">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; \
        style-src 'unsafe-inline'; img-src \(imgSrc); font-src \(fonts); media-src \(remote); form-action 'none'; base-uri 'none';">
        <style>
          /* Newsletters are drawn for a white page: their own colours (and white cells
             with dark text) only work on white. In dark mode the default text turned
             white, on those white cells: no text at all. So the page stays a light page. */
          :root { color-scheme: light; }
          html { background: #fff; }
          /* A page shown shrunk to fit must not have its text "helpfully" enlarged
             block by block: that is what made lines run into the ones below. */
          html { -webkit-text-size-adjust: 100%; text-size-adjust: 100%; }
          body {
            margin: 0; padding: 16px;
            color: #000; background: #fff;
            font: -apple-system-body;
            font-family: -apple-system, system-ui, sans-serif;
            line-height: 1.45;
            /* Only a word too long for any line is broken. "word-break: break-word"
               also let table columns shrink below their words, which is what tore
               "ELSTER" into a column of letters. */
            overflow-wrap: break-word;
          }
          /* A newsletter keeps its own layout, columns and all; a page wider than
             the screen is shown shrunk to fit, as Apple Mail does (see LinkOpener). */
          img { max-width: 100%; height: auto; }
          table { border-collapse: collapse; }
          /* Newsletters say "height: 100%" for the whole page. Here the page is as tall
             as its content, so 100% of what? Whatever the frame was while it loaded
             — and what overflowed that height was drawn over what came after it. */
          html, body, #bodyTable, [height="100%"], [style*="height: 100%"], [style*="height:100%"] {
            height: auto !important; min-height: 0 !important;
          }
          blockquote {
            margin: 0 0 0 12px; padding-left: 12px;
            border-left: 2px solid rgba(128,128,128,.4);
            color: rgba(128,128,128,1);
          }
          pre { white-space: pre-wrap; }
          gm-text { display: block; white-space: pre-wrap; line-height: 1.3; }
          /* A file the sender put in the letter: a card, its words drawn from
             attributes so they are not taken for the letter's text. */
          a.gm-att { display: flex; align-items: center; gap: 12px; margin: 8px 0; padding: 10px 12px;
            max-width: 420px; border: 1px solid rgba(128,128,128,.35); border-radius: 12px;
            text-decoration: none; color: #000; -webkit-touch-callout: none; }
          a.gm-att::before { content: attr(data-ext); flex: none; min-width: 46px; box-sizing: border-box;
            text-align: center; font: 600 11px -apple-system, sans-serif; padding: 11px 6px;
            border-radius: 8px; background: rgba(128,128,128,.16); color: #555; }
          a.gm-att .gm-b { display: block; min-width: 0; }
          a.gm-att .gm-n, a.gm-att .gm-s { display: block; }
          a.gm-att .gm-n::before { content: attr(data-t); font-weight: 600; overflow-wrap: anywhere; }
          a.gm-att .gm-s::before { content: attr(data-t); font-size: 12px; color: #777; }
          a { color: -apple-system-blue; }
          \(takesColours ? ":root { color-scheme: light dark; } html, body { background: transparent; color: CanvasText; }" : "")
        </style>
        </head>
        <body>\(html)</body>
        </html>
        """
    }
}

#if os(macOS)
extension HTMLBodyView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView {
        let view = Self.makeWebView(loader: context.coordinator.attachmentLoader)
        view.navigationDelegate = context.coordinator
        view.setValue(false, forKey: "drawsBackground")
        // The letter is as tall as it is, inside the one scroll view of the window.
        if let height {
            let c = context.coordinator
            c.onHeight = { newHeight in
                MainActor.assumeIsolated { if abs(height.wrappedValue - newHeight) > 0.5 { height.wrappedValue = newHeight } }
            }
        }
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        view.appearance = takesColours ? nil : NSAppearance(named: .aqua)
        let c = context.coordinator
        c.attachmentLoader.context = attachments
        c.openAttachment = openAttachment
        c.marks = marks
        c.openDate = openDate
        c.openedLink = openedLink
        (c.contacts, c.sender, c.onContact) = (contacts, sender, onContact)
        c.attachmentMenu = attachmentMenu
        let docKey = html + (showRemoteContent ? "|remote" : "|local") + (takesColours ? "|card" : "")
        if c.docKey != docKey { c.docKey = docKey; c.doc = document() }
        let doc = c.doc
        if c.loaded != doc {
            c.loaded = doc
            view.loadHTMLString(doc, baseURL: nil)
        }
        c.translate(view, translations, translating: translating, progress: progress)
        c.mark(view)
    }

    func makeCoordinator() -> LinkOpener {
        let opener = LinkOpener()
        opener.attachmentLoader = InlineAttachmentLoader()
        return opener
    }
}
#else
extension HTMLBodyView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let c = context.coordinator
        let view = c.prepared ?? Self.makeWebView(loader: c.attachmentLoader)
        c.prepared = nil
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.backgroundColor = .clear
        if let height {
            view.scrollView.isScrollEnabled = false
            view.scrollView.contentInsetAdjustmentBehavior = .never
            let coordinator = context.coordinator
            coordinator.web = view
            coordinator.setHeight = { newHeight in height.wrappedValue = newHeight }
            coordinator.follow(view) { [weak coordinator] newHeight in
                // As tall as its view, which a page always is: that says nothing about the letter.
                if let web = coordinator?.web, abs(newHeight - web.bounds.height) < 0.5 { coordinator?.shortenSoon(web); return }
                // Laid out: a height of its own, not the empty view's.
                if let coordinator, coordinator.committed, let web = coordinator.web,
                   newHeight > 1, abs(newHeight - web.bounds.height) > 0.5 { coordinator.ready() }
                guard abs(height.wrappedValue - newHeight) > 0.5 else { return }
                // While the words are being swapped the letter grows and shrinks
                // line by line; its frame follows smoothly instead of jumping.
                MainActor.assumeIsolated {
                    if coordinator?.animatesHeight == true { Motion.run(Motion.smooth) { height.wrappedValue = newHeight } }
                    else { height.wrappedValue = newHeight }
                }
            }
        }
        (view as? LetterWebView)?.onWidth = { [weak c] web in c?.widthChanged(web) }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        view.overrideUserInterfaceStyle = takesColours ? .unspecified : .light
        let c = context.coordinator
        c.attachmentLoader.context = attachments
        c.openAttachment = openAttachment
        c.marks = marks
        c.openDate = openDate
        c.openedLink = openedLink
        (c.contacts, c.sender, c.onContact) = (contacts, sender, onContact)
        c.attachmentMenu = attachmentMenu
        c.onReady = onReady
        c.animatesHeight = translating || !translations.isEmpty
        // Of the letter shown now: a page laid out again was once built from the one before it.
        if height != nil { c.makeDocument = { width in self.document(viewportWidth: width) } }
        // A different letter (or remote-content choice) starts again at the
        // screen's width; the height report re-runs this, and nothing then reloads.
        let key = html + (showRemoteContent ? "|remote" : "|local") + (takesColours ? "|card" : "")
        if c.baseKey != key {
            c.baseKey = key
            c.viewport = nil
            c.widenings = 0
            c.settle()
            c.loaded = ""
        }
        // The page is built once per letter and width: cleaning and rewriting a
        // big newsletter on every update (each batch of a translation, each
        // height report) is what made scrolling stutter.
        let docKey = key + "|\(c.viewport ?? 0)"
        if c.docKey != docKey { c.docKey = docKey; c.doc = document(viewportWidth: c.viewport) }
        c.load(view)
        c.translate(view, translations, translating: translating, progress: progress)
        c.mark(view)
    }

    func makeCoordinator() -> LinkOpener {
        let opener = LinkOpener()
        if let spare = SpareLetterView.take() {
            opener.attachmentLoader = spare.loader
            opener.prepared = spare.view
        } else {
            opener.attachmentLoader = InlineAttachmentLoader()
        }
        return opener
    }
}

/// Says when it is given another width: a letter is laid out for the width it is shown in, and for no other.
final class LetterWebView: WKWebView {
    var onWidth: ((WKWebView) -> Void)?
    private var width: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width != width else { return }
        width = bounds.width
        onWidth?(self)
    }
}

/// One web view kept ready for the next letter. Starting WebKit's process for a new one
/// takes long enough to see: the page had slid in and stood empty until it was there.
/// Every letter still gets a view and a store of its own, used once.
@MainActor
enum SpareLetterView {
    private static var spare: (view: WKWebView, loader: InlineAttachmentLoader)?
    private static var preparing: Task<Void, Never>?
    private static var memoryWatch: NSObjectProtocol?

    /// Makes the next one a little later, so that it never costs the page sliding in now.
    static func prepare(after delay: Duration = .seconds(1)) {
        guard spare == nil, preparing == nil else { return }
        if memoryWatch == nil {
            memoryWatch = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
            ) { _ in MainActor.assumeIsolated { spare = nil } }
        }
        preparing = Task {
            try? await Task.sleep(for: delay)
            preparing = nil
            guard spare == nil else { return }
            let loader = InlineAttachmentLoader()
            let view = HTMLBodyView.makeWebView(loader: loader)
            view.loadHTMLString("<html></html>", baseURL: nil)
            spare = (view, loader)
        }
    }

    static func take() -> (view: WKWebView, loader: InlineAttachmentLoader)? {
        let ready = spare
        spare = nil
        prepare()
        return ready
    }
}
#endif

/// A link in a message opens in the browser, never inside the mail window —
/// a page rendered in-app next to the user's mail is a phishing surface.
final class LinkOpener: NSObject, WKNavigationDelegate {
    var loaded = ""
    var baseKey = ""
    /// The built page and what it was built for.
    var doc = ""
    var docKey = ""
    /// A page laid out wider than the screen is shown shrunk to fit, as Apple
    /// Mail does, instead of running off the right edge: its own width.
    var viewport: CGFloat?
    /// The page's height changes smoothly (a translation is being swapped in or out).
    var animatesHeight = false
    #if os(macOS)
    /// The page's measured height, for the frame the window gives it.
    var onHeight: ((CGFloat) -> Void)?
    #endif
    /// Answers the page's `gmatt:` pictures; set by the representable.
    var attachmentLoader: InlineAttachmentLoader!
    /// A file card in the page was tapped.
    var openAttachment: ((UInt32) -> Void)?
    var marks: [LetterMark] = []
    var openDate: ((Int) -> Void)?
    var openedLink: ((URL) -> Void)?
    var contacts: [LetterContact] = []
    var sender = ""
    var onContact: ((LetterContact, LetterContact.Act) -> Void)?
    /// What is marked in the page now.
    private var marked: [LetterMark] = []

    /// The number or the address behind a link: one the app marked, or the sender's own.
    func contact(_ url: URL) -> LetterContact? {
        if let i = LetterContactLinks.index(url) { return contacts.indices.contains(i) ? contacts[i] : nil }
        return LetterContact(url)
    }
    var attachmentMenu: ((UInt32, AttachmentMenuAction) -> Void)?
    weak var web: WKWebView?
    var makeDocument: ((CGFloat?) -> String)?
    private var observation: NSKeyValueObservation?

    #if os(iOS)
    /// The letter's own page is in the web view, not the empty one it starts with.
    var committed = false
    /// The load of the letter itself; a prepared view may still be finishing its empty page.
    var letterLoad: WKNavigation?
    /// The view kept ready for this letter, until it is on screen.
    var prepared: WKWebView?
    var onReady: (() -> Void)?

    /// Says once per letter that it can be shown.
    func ready() {
        guard let onReady else { return }
        self.onReady = nil
        DispatchQueue.main.async { onReady() }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if navigation === letterLoad { committed = true }
    }

    /// The letter goes into the view once that has a width. Laid out before, a page was as narrow as its longest
    /// word (or 980 points broad) and stood there far too large or too small.
    func load(_ view: WKWebView) {
        guard loaded != doc, view.bounds.width > 1 else { return }
        loaded = doc
        committed = false
        letterLoad = view.loadHTMLString(doc, baseURL: nil)
    }

    /// Sets the height of the letter's frame.
    var setHeight: ((CGFloat) -> Void)?
    private var resizing: Task<Void, Never>?

    /// The view's width is there, or is another one: turned on its side, a column more or less.
    func widthChanged(_ view: WKWebView) {
        guard view.bounds.width > 1, !doc.isEmpty else { return }
        guard loaded == doc else { return load(view) }
        guard setHeight != nil else { return }
        resizing?.cancel()
        // Once it stands still; meanwhile WebKit fits the page by itself.
        resizing = Task { [weak self, weak view] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, let view, !Task.isCancelled else { return }
            self.settle()
            self.widenings = 0
            if self.viewport != nil, let make = self.makeDocument {
                // Widened for the other width: from the start again.
                self.viewport = nil
                self.doc = make(nil)
                self.docKey = self.baseKey + "|0"
                self.load(view)
            } else if !view.isLoading {
                self.measure(view)
                self.shorten(view)
            }
        }
    }

    /// A page says that it is at least as tall as its view: laid out anew it may need less, and would end in empty
    /// white. How far down it really goes has to be asked for.
    private func shorten(_ view: WKWebView) {
        shortening?.cancel()
        guard setHeight != nil else { return }
        let load = letterLoad, shown = view.bounds.width
        let js = "(function(){var b=document.body,m=0;if(!b)return 0;m=b.getBoundingClientRect().bottom;[].forEach.call(b.querySelectorAll('*'),function(e){m=Math.max(m,e.getBoundingClientRect().bottom)});return m+scrollY})()"
        view.evaluateJavaScript(js) { [weak self, weak view] result, _ in
            guard let self, let view, load === self.letterLoad, view.bounds.width == shown, let bottom = result as? Double, bottom > 1 else { return }
            // Drawn smaller than it is laid out when it is broader than the screen.
            let tall = (bottom * min(1, shown / (self.viewport ?? shown))).rounded(.up)
            if tall < view.bounds.height - 1 { self.shortened += 1; self.setHeight?(tall) }
        }
    }
    private var shortening: Task<Void, Never>?
    /// A few times a letter: one that grows back each time is as tall as it says.
    private var shortened = 0

    /// Once the page stands still. A broad one is first drawn at full size and then smaller.
    func shortenSoon(_ view: WKWebView) {
        guard committed, shortened < 4, !animatesHeight else { return }
        shortening?.cancel()
        shortening = Task { [weak self, weak view] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let self, let view, !view.isLoading else { return }
            self.shorten(view)
        }
    }

    /// Re-layouts at a wider width so far for this letter (pictures that arrive
    /// late can widen a page more than once; not without end).
    var widenings = 0

    /// Tell `onChange` how tall the page is, now and whenever it changes. A
    /// change of width (a picture arrived) has the page measured again.
    func follow(_ view: WKWebView, _ onChange: @escaping (CGFloat) -> Void) {
        observation = view.scrollView.observe(\.contentSize, options: [.new]) { [weak self] scroll, _ in
            DispatchQueue.main.async {
                // What it is now, not when it was said: the view may have been made shorter meanwhile.
                let size = scroll.contentSize
                if self?.chasesItself(size.height) != true { onChange(size.height) }
                guard let self, let web = self.web, !web.isLoading, web.bounds.width > 0,
                      size.width > web.bounds.width + 1 else { return }
                self.measure(web)
            }
        }
    }

    /// A page that grows because its view grew never stops. Real letters settle after a few
    /// steps (pictures arriving); one that has grown this often in a row is left as it is.
    private var growths = 0
    private var lastHeight: CGFloat = 0
    /// Another letter: count anew.
    func settle() { growths = 0; lastHeight = 0; unsettled = 0; shortened = 0 }
    /// How often the page was asked before it knew its width.
    private var unsettled = 0
    private func chasesItself(_ height: CGFloat) -> Bool {
        defer { lastHeight = height }
        // A translation changes the letter line by line, and is meant to.
        if animatesHeight || height < lastHeight { growths = 0; return false }
        if height > lastHeight + 0.5 { growths += 1 }
        return growths > 60
    }

    /// The page's own width, measured in it once it is there — not the web
    /// view's size before the page loaded (980 points, a desktop page), which
    /// is what made every letter "wide". A page wider than the screen is laid
    /// out again at its own width, and the view then shows that width shrunk
    /// to the screen's, as Apple Mail does.
    func measure(_ web: WKWebView) {
        // What is measured has to be this letter, and in the width it is shown in.
        let load = letterLoad, shown = web.bounds.width
        guard committed, shown > 1 else { return }
        let js = "[document.documentElement.scrollWidth, document.body ? document.body.scrollWidth : 0, innerWidth]"
        web.evaluateJavaScript(js) { [weak self, weak web] result, _ in
            guard let self, let web, let values = result as? [Double], values.count == 3,
                  let make = self.makeDocument, load === self.letterLoad else { return }
            let natural = CGFloat(max(values[0], values[1]))
            let laidOut = CGFloat(values[2])
            // The page has not heard of its width yet, or the view has another one by now.
            guard web.bounds.width == shown, laidOut >= shown - 2 else {
                if self.unsettled < 20 {
                    self.unsettled += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak web] in
                        if let self, let web, load === self.letterLoad { self.measure(web) }
                    }
                }
                return
            }
            guard natural > laidOut + 1, natural > (self.viewport ?? shown) + 1, self.widenings < 3 else { return }
            self.widenings += 1
            self.viewport = natural.rounded(.up)
            // Kept as the letter's page, or the next update of the view would load the narrow one again.
            self.doc = make(self.viewport)
            self.docKey = self.baseKey + "|\(self.viewport ?? 0)"
            self.load(web)
        }
    }
    #endif

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        #if os(macOS)
        // Pictures arrive after the text: measure again a few times.
        for delay in [0.0, 0.35, 1.0, 2.5, 6.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak webView] in
                guard let webView else { return }
                webView.evaluateJavaScript("(function(){var b=document.body;if(!b)return 0;var r=b.getBoundingClientRect();return Math.ceil(r.bottom+window.scrollY+(parseFloat(getComputedStyle(b).marginBottom)||0));})()") { result, _ in
                    if let h = result as? Double, h > 0 { self?.onHeight?(CGFloat(h)) }
                }
            }
        }
        #endif
        #if os(iOS)
        guard navigation === letterLoad else { return }
        // Newsletters switch their table cells to plain blocks on small screens, and
        // a block with the cell's `height` is that tall and no taller: what is in it
        // runs out of the bottom and over what follows. A cell turned block gets its
        // natural height back. (The page's own scripts are off; this is the app's.)
        let js = """
        (function(){var n=0;[].forEach.call(document.querySelectorAll('td,th'),function(e){
          if(getComputedStyle(e).display==='block'){e.style.setProperty('height','auto','important');n++;}});return n;})()
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
        if makeDocument != nil { measure(webView) }
        shorten(webView)
        // A letter exactly as tall as the empty view reports no new height.
        let load = letterLoad
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self, weak webView] in
            guard let self else { return }
            // By now it is drawn in the size it keeps.
            if let webView, load === self.letterLoad { self.shorten(webView) }
            self.ready()
        }
        #endif
        // A page loaded again (a wide page laid out at its own width) gets its
        // translation back.
        applied = nil
        marked = []
        translate(webView, translations, translating: translating, progress: progress)
        mark(webView)
    }

    /// Marks the days, numbers and addresses of the letter; a page in another language has none.
    func mark(_ webView: WKWebView) {
        guard !webView.isLoading, translations.isEmpty, !translating, marked != marks, let js = LetterDateLinks.script(marks) else { return }
        marked = marks
        webView.evaluateJavaScript(LetterDateLinks.clear + js, completionHandler: nil)
    }

    /// The translation the page should show; empty for the original.
    private var translations: [String: String] = [:]
    private var translating = false
    private var progress = 0.0
    private struct Applied: Equatable { var map: [String: String]; var translating: Bool; var progress: Double }
    /// What the page shows now, when known: nil while a page is loading.
    private var applied: Applied?

    /// Swap the page's words for `map` (or back, for an empty map). Every text
    /// node keeps its original in `__gm`, so it can always go back and the
    /// lookup is always by the original. Keys are the pieces as `HTMLText`
    /// cut them: whitespace flattened and trimmed, entities decoded — what the
    /// browser did not decode the same way is decoded here by the browser.
    func translate(_ webView: WKWebView, _ map: [String: String], translating: Bool = false, progress: Double = 0) {
        translations = map
        self.translating = translating
        self.progress = progress
        let state = Applied(map: map, translating: translating, progress: (progress * 100).rounded() / 100)
        guard !webView.isLoading, applied != state else { return }
        // Nothing to swap and no line to draw: a letter that is just being read.
        if applied == nil, map.isEmpty, !translating { applied = state; return }
        // The page keeps what it was given, so a growing translation sends
        // only what is new (a long letter's whole map, again and again, was
        // most of the cost); the page is told to start over when it is fresh
        // or when something was taken back.
        let previous = applied?.map ?? [:]
        let reset = applied == nil || previous.keys.contains { map[$0] == nil }
        let delta = reset ? map : map.filter { previous[$0.key] != $0.value }
        applied = state
        marked = []
        guard let data = try? JSONSerialization.data(withJSONObject: delta),
              let json = String(data: data, encoding: .utf8) else { return }
        let motion = !Motion.reduces
        let js = """
        (function(m,reset,going,motion,prog){
          if(!document.body)return 0;
          \(LetterDateLinks.clear)
          var n2=window.__gmT||(window.__gmT={});
          if(reset){for(var q in n2)delete n2[q];}
          var t=document.createElement('textarea');
          for(var k in m){var d=k;if(k.indexOf('&')>=0){t.innerHTML=k;d=t.value.replace(/\\s+/g,' ').trim();}n2[d]=m[k];}
          var w=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT),n,c=0,skip={SCRIPT:1,STYLE:1,TEXTAREA:1,NOSCRIPT:1,TITLE:1},moved=[],all=[];
          while((n=w.nextNode())){
            var p=n.parentNode;if(!p||skip[p.nodeName]||(p.closest&&p.closest('#gm-line')))continue;
            if(n.__gm===undefined){n.__gm=n.nodeValue;n.__k=n.__gm.replace(/\\s+/g,' ').trim();}
            if(n.__k)all.push(n);
          }
          for(var a=0;a<all.length;a++){
            n=all[a];p=n.parentNode;
            // Part of a sentence that runs through several tags: found by its neighbours, spaces and all.
            var o=n.__gm,key=n.__k,whole=n2[(a?all[a-1].__k:'')+'\u{241F}'+key+'\u{241F}'+(a+1<all.length?all[a+1].__k:'')],tr=n2[key];
            var v=whole!==undefined?whole:tr===undefined?o:(o.match(/^\\s*/)[0]+tr+o.match(/\\s*$/)[0]);
            if(n.nodeValue!==v){n.nodeValue=v;c++;if(moved.indexOf(p)<0)moved.push(p);}
          }
          var root=document.documentElement;
          // The line: it floats down the page to where the translation has got to
          // (and never behind the share of the letter that is done), its colours
          // running along it; done, it goes to the end and fades. It sits on the
          // page itself, not in the body, so no letter's own styles reach it.
          var L=document.getElementById('gm-line');
          if(!L&&going){
            var st=document.createElement('style');st.id='gm-line-style';
            st.textContent='#gm-line{position:absolute;left:0;top:0;width:100%;height:0;pointer-events:none;z-index:2147483647;opacity:0;'+
              'transition:'+(motion?'transform .9s cubic-bezier(.22,.8,.25,1),opacity .5s ease':'none')+';will-change:transform,opacity}'+
              '#gm-line .gb{position:absolute;left:0;right:0;bottom:0;height:90px;background:linear-gradient(to bottom,rgba(188,130,243,0),rgba(245,185,234,.10) 55%,rgba(141,159,255,.20))}'+
              '#gm-line .gl{position:absolute;left:0;right:0;top:-1.5px;height:3px;border-radius:2px;'+
              'background:linear-gradient(90deg,#BC82F3,#F5B9EA,#8D9FFF,#FF6778,#FFBA71,#C686FF,#BC82F3);background-size:200% 100%;'+
              'box-shadow:0 0 14px 3px rgba(188,130,243,.55);'+(motion?'animation:gmflow 2.2s linear infinite':'')+'}'+
              '@keyframes gmflow{to{background-position:-200% 0}}';
            root.appendChild(st);
            L=document.createElement('div');L.id='gm-line';L.innerHTML='<div class="gb"></div><div class="gl"></div>';
            L.style.transform='translateY(0px)';root.appendChild(L);L.__y=0;
            // Shown on the next frame, so it fades in from the top instead of appearing.
            requestAnimationFrame(function(){requestAnimationFrame(function(){L.style.opacity='1';});});
          }
          var total=Math.max(root.scrollHeight,document.body.scrollHeight);
          if(L){
            var y=L.__y||0;
            moved.forEach(function(e){var r=e.getBoundingClientRect();if(r.height>0)y=Math.max(y,r.bottom+window.scrollY);});
            y=Math.max(y,Math.min(prog,1)*total*0.97);
            if(going){L.__y=y;L.style.opacity='1';L.style.transform='translateY('+Math.round(y)+'px)';}
            else{L.style.transform='translateY('+total+'px)';L.style.opacity='0';}
          }
          // New words come in softly behind the line, each place once: the line
          // being written changes with every word, and fading it in each time
          // is what made the letter flicker. A whole page changing at once (the
          // switch between the translation and the original) fades as one.
          if(motion&&Element.prototype.animate){
            var now=Date.now();
            if(moved.length>40){
              if(!window.__gmB||now-window.__gmB>600){window.__gmB=now;document.body.animate([{opacity:.55},{opacity:1}],{duration:380,easing:'ease-out'});}
            }else{
              moved.forEach(function(e){if(e.__a&&now-e.__a<1800)return;e.__a=now;e.animate([{opacity:.45},{opacity:1}],{duration:500,easing:'ease-out'});});
            }
          }
          return c;
        })(\(json),\(reset ? "true" : "false"),\(translating ? "true" : "false"),\(motion ? "true" : "false"),\(min(max(progress, 0), 1)))
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard navigationAction.navigationType == .linkActivated,
              let url = navigationAction.request.url else {
            decisionHandler(HTMLBodyView.isOwnPage(navigationAction) ? .allow : .cancel)
            return
        }
        // To another place in the same letter.
        if url.scheme == "about", url.fragment() != nil { decisionHandler(.allow); return }
        // A picture or a file card of the letter itself: opened by the app.
        if url.scheme == InlineAttachmentLoader.openScheme {
            if let index = UInt32(url.absoluteString.dropFirst(InlineAttachmentLoader.openScheme.count + 1)) {
                openAttachment?(index)
            }
            decisionHandler(.cancel)
            return
        }
        if let index = LetterDateLinks.index(url) {
            openDate?(index)
            decisionHandler(.cancel)
            return
        }
        if LetterContactLinks.index(url) != nil {
            if let one = contact(url) {
                #if os(macOS)
                if let onContact { LetterContactMenu.show(one, sender: sender, in: webView) { onContact(one, $0) } }
                #else
                onContact?(one, .use)
                #endif
            }
            decisionHandler(.cancel)
            return
        }
        // A mail address in a letter writes a new message here, not in whatever app
        // happens to be the system's.
        if url.scheme?.lowercased() == "mailto" {
            Task { @MainActor in MailStore.shared.composeMailto(url) }
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.cancel)
        guard SafeLink.allowed(url) else { Haptics.play(.failure); return }
        openedLink?(url)
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }
}

#if os(iOS)
/// Holding a picture, a file card, a number or an address of the letter: the app's own menu instead of
/// the system's preview of an address it cannot open.
extension LinkOpener: WKUIDelegate {
    func webView(_ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
                 completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
        // A number or an address: who it belongs to, or a card for it.
        if let url = elementInfo.linkURL, let one = contact(url), let onContact {
            let sender = sender
            Task { @MainActor in
                let menu = await LetterContactMenu.menu(one, sender: sender) { onContact(one, $0) }
                completionHandler(UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu })
            }
            return
        }
        guard let url = elementInfo.linkURL, url.scheme == InlineAttachmentLoader.openScheme,
              let index = UInt32(url.absoluteString.dropFirst(InlineAttachmentLoader.openScheme.count + 1)),
              let menu = attachmentMenu else {
            completionHandler(nil)
            return
        }
        completionHandler(UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: [
                UIAction(title: String(localized: "Открыть"), image: UIImage(systemName: "eye")) { _ in menu(index, .open) },
                UIAction(title: String(localized: "Поделиться"), image: UIImage(systemName: "square.and.arrow.up")) { _ in menu(index, .share) },
                UIAction(title: String(localized: "Сохранить в Файлы"), image: UIImage(systemName: "folder")) { _ in menu(index, .save) },
            ])
        })
    }
}
#endif

#if os(macOS)
/// A web view that does not scroll on its own: the wheel goes on to the window's scroll view,
/// so the letter and its header move together.
final class FlatWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }

    /// The right button on a number or an address, the sender's own links too: the app's menu. The page is asked what
    /// stands there; anything else gets the system's menu a moment later.
    override func rightMouseDown(with event: NSEvent) {
        let at = convert(event.locationInWindow, from: nil), y = isFlipped ? at.y : bounds.height - at.y
        evaluateJavaScript("(function(){var e=document.elementFromPoint(\(at.x),\(y)),a=e&&e.closest&&e.closest('a[href]');return a?a.href:'';})()") { [weak self] found, _ in
            guard let self else { return }
            if let text = found as? String, let url = URL(string: text), let c = self.navigationDelegate as? LinkOpener, let one = c.contact(url), let act = c.onContact {
                LetterContactMenu.show(one, sender: c.sender, in: self) { act(one, $0) }
            } else { self.systemMenu(event) }
        }
    }

    private func systemMenu(_ event: NSEvent) { super.rightMouseDown(with: event) }
}
#endif
