import SwiftUI

#if os(iOS)
import UIKit

/// The text of a note on the iPhone and iPad.
final class NoteTextView: UITextView, UITextViewDelegate, UIGestureRecognizerDelegate {
    let writer: NoteWriter
    var onLink: ((String) -> Void)?
    private let dateLabel = UILabel()
    private static let blank = UIView()
    private let tap = UITapGestureRecognizer()

    init(_ writer: NoteWriter) {
        self.writer = writer
        super.init(frame: .zero, textContainer: writer.container)
        writer.view = self
        delegate = self
        backgroundColor = .clear
        alwaysBounceVertical = true
        keyboardDismissMode = .interactive
        textContainerInset = UIEdgeInsets(top: 34, left: 20, bottom: 40, right: 20)
        tintColor = NoteLook.tint
        dateLabel.font = .preferredFont(forTextStyle: .footnote)
        dateLabel.textColor = .secondaryLabel
        dateLabel.textAlignment = .center
        addSubview(dateLabel)
        tap.addTarget(self, action: #selector(tapped))
        tap.delegate = self
        addGestureRecognizer(tap)
        accessibilityIdentifier = "note.text"
        // After a sheet the system gives the keyboard back without asking the text.
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardCame), name: UIResponder.keyboardDidShowNotification, object: nil)
        isFindInteractionEnabled = true
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (me: NoteTextView, _) in me.writer.show(me.writer.lines) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    var date = "" { didSet { if date != oldValue { dateLabel.text = date; setNeedsLayout() } } }
    private let paperView = NotePaperView()
    var paper: NotePaper? { didSet { if paper != oldValue { paperView.paper = paper; setNeedsLayout() } } }
    /// A light page on a dark device.
    var light = false {
        didSet {
            guard light != oldValue else { return }
            overrideUserInterfaceStyle = light ? .light : .unspecified
            backgroundColor = light ? .white : .clear
        }
    }
    /// How much of the lower end the buttons over it cover: the line being written stays above them.
    var covered: CGFloat = 0 {
        didSet {
            guard abs(covered - oldValue) > 0.5 else { return }
            contentInset.bottom = covered
            verticalScrollIndicatorInsets.bottom = covered
            if isFirstResponder { UIView.animate(withDuration: 0.25) { self.scrollRangeToVisible(self.selectedRange) } }
        }
    }
    var textStart: CGPoint { CGPoint(x: textContainerInset.left, y: textContainerInset.top) }

    /// Where the first line that is seen begins; 0 at the top.
    var topLine: Int {
        let y = contentOffset.y + adjustedContentInset.top - textContainerInset.top
        guard y > 8, writer.storage.length > 0 else { return 0 }
        return writer.layout.characterIndexForGlyph(at: writer.layout.glyphIndex(for: CGPoint(x: 0, y: y), in: writer.container))
    }
    /// The line to go to once the page has its size.
    var returnTo: Int? { didSet { setNeedsLayout() } }

    private func comeBack() {
        guard let at = returnTo, window != nil, bounds.width > 0, adjustedContentInset.top > 0 else { return }
        returnTo = nil
        guard at > 0, at < writer.storage.length else { return }
        writer.layout.ensureLayout(for: writer.container)
        let line = writer.layout.lineFragmentRect(forGlyphAt: writer.layout.glyphIndexForCharacter(at: at), effectiveRange: nil)
        let last = max(contentSize.height + adjustedContentInset.bottom - bounds.height, -adjustedContentInset.top)
        setContentOffset(CGPoint(x: contentOffset.x, y: min(line.minY + textContainerInset.top - adjustedContentInset.top, last)), animated: false)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // On a wide page the lines stay readable, as in Apple's Notes.
        let side = max(20, (bounds.width - 720) / 2)
        if textContainerInset.left != side { textContainerInset = UIEdgeInsets(top: 34, left: side, bottom: 40, right: side) }
        dateLabel.frame = CGRect(x: 0, y: 6, width: bounds.width, height: 20)
        if let paper {
            if paperView.superview == nil { insertSubview(paperView, at: 0) }
            // It reaches beyond both ends, for the pull past them.
            let high = max(contentSize.height, bounds.height)
            // A whole number of lines above the page: it stays where it is when the keyboard comes.
            let above = paper.step * 60
            paperView.frame = CGRect(x: 0, y: -above, width: bounds.width, height: high + 2 * above)
        } else { paperView.removeFromSuperview() }
        writer.blocks.place()
        comeBack()
    }

    /// The page's own scroll view: under the glass on top the words fade as in every other list.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        var next: UIResponder? = window == nil ? nil : self
        while let r = next {
            if let page = r as? UIViewController {
                page.setContentScrollView(self, for: .top)
                if page.parent is UINavigationController { break }
            }
            next = r.next
        }
    }

    // MARK: For the writer

    var selected: NSRange { get { selectedRange } set { if selectedRange != newValue { selectedRange = newValue } } }
    var composing: Bool { markedTextRange != nil }
    var typingLook: [NSAttributedString.Key: Any] { get { typingAttributes } set { typingAttributes = newValue } }
    func insert(_ text: String) { insertText(text) }
    /// The keyboard is told of a change it has not made, or its corrections go wrong.
    func told(_ change: () -> Void) {
        inputDelegate?.textWillChange(self)
        change()
        inputDelegate?.textDidChange(self)
    }
    var hasCursor: Bool { isFirstResponder }
    func redraw(scroll: Bool) {
        // The marks before the lines are drawn by the layout, which does not know that they changed.
        writer.layout.invalidateDisplay(forCharacterRange: NSRange(location: 0, length: writer.storage.length))
        if scroll { scrollRangeToVisible(selectedRange) }
    }

    /// The keyboard gives its place to the formats; the cursor and what is selected stay.
    var formatsShown = false {
        didSet {
            guard formatsShown != oldValue else { return }
            inputView = formatsShown ? Self.blank : nil
            reloadInputViews()
        }
    }

    func find() {
        guard let find = findInteraction else { return }
        find.presentFindNavigator(showingReplace: false)
        writer.tools.finding = true
        // Nothing tells that the panel was closed.
        Task { [weak self] in
            repeat { try? await Task.sleep(for: .milliseconds(200)) } while self?.window != nil && find.isFindNavigatorVisible
            self?.writer.tools.finding = false
        }
    }
    func scanText() { if !isFirstResponder { becomeFirstResponder() }; captureTextFromCamera(nil) }
    func print(_ title: String) {
        let job = UIPrintInteractionController.shared, info = UIPrintInfo(dictionary: nil)
        info.jobName = title
        job.printInfo = info
        job.printFormatter = viewPrintFormatter()
        job.present(animated: true)
    }

    @objc private func keyboardCame() {
        guard window != nil, writer.tools.writing != isFirstResponder else { return }
        writer.tools.writing = isFirstResponder
    }

    // MARK: Scrolling while words are chosen

    private lazy var drift = NoteDrift(self)

    /// A finger pulls the selection. The strip of text under it is moved by the system's own recognisers, not by the scrolling one.
    private var choosing: Bool {
        selectedRange.length > 0 && !isTracking
            && (gestureRecognizers ?? []).contains { $0 !== panGestureRecognizer && $0 !== tap && ($0.state == .began || $0.state == .changed) }
    }

    /// At the edge the system asks again and again to go to the end of the text, faster and faster. It goes there at the chosen pace.
    override func setContentOffset(_ to: CGPoint, animated: Bool) {
        if animated, choosing { drift.go(to: to.y) } else { super.setContentOffset(to, animated: animated) }
    }

    // MARK: Typing

    func textView(_ view: UITextView, shouldChangeTextIn r: NSRange, replacementText text: String) -> Bool { writer.mayChange(r, to: text) }
    func textViewDidChange(_ view: UITextView) { writer.changed() }
    func textViewDidChangeSelection(_ view: UITextView) { writer.moved() }
    func textViewDidBeginEditing(_ view: UITextView) { writer.tools.writing = true; writer.leaveCells() }
    func textViewDidEndEditing(_ view: UITextView) { writer.tools.writing = false; formatsShown = false }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) && isEditable && UIPasteboard.general.hasImages { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func copy(_ sender: Any?) { if !writer.copyChosen() { super.copy(sender) } }
    override func cut(_ sender: Any?) { if !isEditable || !writer.cutChosen() { super.cut(sender) } }

    override func paste(_ sender: Any?) {
        if isEditable, writer.pasteRich() { return }
        guard !UIPasteboard.general.hasStrings, let image = UIPasteboard.general.image, let data = image.jpegData(compressionQuality: 0.9) else { return super.paste(sender) }
        Task { if let line = await NotePictures.add(data, locked: writer.locked) { writer.insert([line]) } }
    }

    // MARK: The menu over chosen words

    func textView(_ view: UITextView, editMenuForTextIn r: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard isEditable else { return UIMenu(children: suggestedActions) }
        guard r.length > 0 || writer.linkRange != nil else { return UIMenu(children: suggestedActions) }
        return NoteMenuItem.menu(writer, suggestedActions)
    }

    // MARK: The circles and the links

    private func spot(_ g: UIGestureRecognizer) -> CGPoint {
        let p = g.location(in: self)
        return CGPoint(x: p.x - textContainerInset.left, y: p.y - textContainerInset.top)
    }

    private func link(at p: CGPoint) -> String? {
        guard writer.storage.length > 0 else { return nil }
        let glyph = writer.layout.glyphIndex(for: p, in: writer.container)
        guard writer.layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: writer.container).insetBy(dx: -4, dy: -4).contains(p) else { return nil }
        return writer.storage.attribute(.noteLink, at: writer.layout.characterIndexForGlyph(at: glyph), effectiveRange: nil) as? String
    }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === tap { return writer.layout.check(at: spot(g)) != nil || writer.layout.fold(at: spot(g)) != nil || link(at: spot(g)) != nil }
        // A table, a picture or a drawing takes its own touches; only scrolling goes on over them.
        if !(g is UIPanGestureRecognizer), writer.blocks.contains(g.location(in: self)) { return false }
        return super.gestureRecognizerShouldBegin(g)
    }

    /// A touch on a circle does not put the cursor there, nor bring the keyboard up.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool { g === tap && other is UITapGestureRecognizer }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        if let p = writer.layout.check(at: spot(g)) {
            Haptics.play(.selection)
            writer.check(p)
        } else if let p = writer.layout.fold(at: spot(g)) {
            Haptics.play(.selection)
            writer.flip(heading: p)
        } else if let to = link(at: spot(g)) { onLink?(to) }
    }

    // MARK: A keyboard on the iPad

    override var keyCommands: [UIKeyCommand]? {
        func key(_ input: String, _ flags: UIKeyModifierFlags, _ action: Selector) -> UIKeyCommand {
            let k = UIKeyCommand(input: input, modifierFlags: flags, action: action)
            k.wantsPriorityOverSystemBehavior = true
            return k
        }
        return [key("b", .command, #selector(keyBold)), key("i", .command, #selector(keyItalic)), key("u", .command, #selector(keyUnder)),
                key("t", [.command, .shift], #selector(keyTitle)), key("h", [.command, .shift], #selector(keyHeading)),
                key("j", [.command, .shift], #selector(keySubheading)), key("b", [.command, .shift], #selector(keyBody)),
                key("m", [.command, .shift], #selector(keyMono)), key("l", [.command, .shift], #selector(keyChecklist)),
                key("u", [.command, .shift], #selector(keyCheck)), key("k", .command, #selector(keyLink)),
                key("7", [.command, .shift], #selector(keyBullet)), key("8", [.command, .shift], #selector(keyDash)), key("9", [.command, .shift], #selector(keyNumber)),
                key("'", .command, #selector(keyQuote)), key("t", [.command, .alternate], #selector(keyTable)),
                key("\t", [], #selector(keyIn)), key("\t", .shift, #selector(keyOut))]
    }

    @objc private func keyBold() { writer.toggle(.bold) }
    @objc private func keyItalic() { writer.toggle(.italic) }
    @objc private func keyUnder() { writer.toggle(.under) }
    @objc private func keyTitle() { writer.set(.title) }
    @objc private func keyHeading() { writer.set(.heading) }
    @objc private func keySubheading() { writer.set(.subheading) }
    @objc private func keyBody() { writer.set(.body) }
    @objc private func keyMono() { writer.set(.mono) }
    @objc private func keyChecklist() { writer.set(.check) }
    @objc private func keyCheck() { writer.checkHere() }
    @objc private func keyLink() { writer.onLink?() }
    @objc private func keyBullet() { writer.set(.bullet) }
    @objc private func keyDash() { writer.set(.dash) }
    @objc private func keyNumber() { writer.set(.number) }
    @objc private func keyQuote() { writer.set(.quote) }
    @objc private func keyTable() { if !writer.plain { writer.insert(table: 2, 2) } }
    @objc private func keyIn() { writer.indent(by: 1) }
    @objc private func keyOut() { writer.indent(by: -1) }
}

/// Lines or squares, drawn as a small tile that repeats.
final class NotePaperView: UIView {
    var paper: NotePaper? { didSet { lay() } }
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (me: NotePaperView, _) in me.lay() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not from a nib") }

    private func lay() {
        guard let paper else { return }
        let step = paper.step, tile = UIGraphicsImageRenderer(size: CGSize(width: step, height: step)).image { c in
            UIColor.label.resolvedColor(with: traitCollection).withAlphaComponent(0.13).setFill()
            c.fill(CGRect(x: 0, y: step - 0.7, width: step, height: 0.7))
            if paper.isGrid { c.fill(CGRect(x: step - 0.7, y: 0, width: 0.7, height: step)) }
        }
        backgroundColor = UIColor(patternImage: tile)
    }
}

struct NoteTextArea: UIViewRepresentable {
    let view: NoteTextView
    let date: String
    let paper: NotePaper?
    let light: Bool

    private func show(_ view: NoteTextView) { (view.date, view.paper, view.light) = (date, paper, light) }

    func makeUIView(context: Context) -> NoteTextView { view }
    func updateUIView(_ view: NoteTextView, context: Context) { show(view) }
}

#else
import AppKit

/// The text of a note on the Mac.
final class NoteTextView: NSTextView, NSTextViewDelegate {
    private(set) var writer: NoteWriter!
    var onLink: ((String) -> Void)?
    var date = "" { didSet { if date != oldValue { needsDisplay = true } } }

    convenience init(_ writer: NoteWriter) {
        self.init(frame: NSRect(x: 0, y: 0, width: 400, height: 400), textContainer: writer.container)
        self.writer = writer
        writer.view = self
        delegate = self
        drawsBackground = false
        isRichText = false
        allowsUndo = true
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textContainerInset = NSSize(width: 28, height: 34)
        insertionPointColor = NoteLook.tint
        isAutomaticLinkDetectionEnabled = false
        usesFindBar = true
        setAccessibilityIdentifier("note.text")
    }

    var paper: NotePaper? { didSet { if paper != oldValue { needsDisplay = true } } }
    var light = false {
        didSet {
            guard light != oldValue else { return }
            appearance = light ? NSAppearance(named: .aqua) : nil
            (drawsBackground, backgroundColor) = (light, .white)
        }
    }
    var textStart: CGPoint { textContainerOrigin }

    /// Where the first line that is seen begins; 0 at the top.
    var topLine: Int {
        let y = visibleRect.minY - textContainerOrigin.y
        guard y > 8, writer.storage.length > 0 else { return 0 }
        return writer.layout.characterIndexForGlyph(at: writer.layout.glyphIndex(for: CGPoint(x: 0, y: y), in: writer.container))
    }
    /// The line to go to once the page has its size.
    var returnTo: Int? { didSet { needsLayout = true } }

    private func comeBack() {
        guard let at = returnTo, window != nil, let clip = enclosingScrollView?.contentView, clip.bounds.height > 0 else { return }
        returnTo = nil
        guard at > 0, at < writer.storage.length else { return }
        writer.layout.ensureLayout(for: writer.container)
        let line = writer.layout.lineFragmentRect(forGlyphAt: writer.layout.glyphIndexForCharacter(at: at), effectiveRange: nil)
        DispatchQueue.main.async { [weak self] in self?.scroll(CGPoint(x: 0, y: line.minY + (self?.textContainerOrigin.y ?? 0))) }
    }

    override func layout() {
        super.layout()
        writer?.blocks.place()
        if writer != nil { comeBack() }
    }

    override func draw(_ dirty: NSRect) {
        if let paper {
            NSColor.separatorColor.withAlphaComponent(0.12).setFill()
            for y in stride(from: (dirty.minY / paper.step).rounded(.down) * paper.step, to: dirty.maxY, by: paper.step) { NSRect(x: dirty.minX, y: y, width: dirty.width, height: 0.7).fill() }
            if paper.isGrid { for x in stride(from: (dirty.minX / paper.step).rounded(.down) * paper.step, to: dirty.maxX, by: paper.step) { NSRect(x: x, y: dirty.minY, width: 0.7, height: dirty.height).fill() } }
        }
        super.draw(dirty)
        guard !date.isEmpty else { return }
        let s = NSAttributedString(string: date, attributes: [.font: NSFont.preferredFont(forTextStyle: .subheadline), .foregroundColor: NSColor.secondaryLabelColor])
        s.draw(at: NSPoint(x: (bounds.width - s.size().width) / 2, y: 10))
    }

    // MARK: For the writer

    var selected: NSRange { get { selectedRange() } set { if selectedRange() != newValue { setSelectedRange(newValue) } } }
    var composing: Bool { hasMarkedText() }
    var typingLook: [NSAttributedString.Key: Any] { get { typingAttributes } set { typingAttributes = newValue } }
    func insert(_ text: String) { insertText(text, replacementRange: selectedRange()) }
    func told(_ change: () -> Void) { change() }
    var hasCursor: Bool { window?.firstResponder === self }
    func redraw(scroll: Bool) { needsDisplay = true; if scroll { scrollRangeToVisible(selectedRange()) } }
    func print(_ title: String) {
        let job = NSPrintOperation(view: self)
        job.jobTitle = title
        job.run()
    }

    func find() {
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        performTextFinderAction(item)
    }

    // MARK: The menu over chosen words

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let menu = super.menu(for: event), isEditable else { return super.menu(for: event) }
        if !menu.items.contains(where: { $0.identifier == NSMenuItem.importFromDeviceIdentifier }) {
            menu.addItem(.separator())
            menu.addItem(Self.devices())
        }
        guard selectedRange().length > 0 || writer.linkRange != nil else { return menu }
        for group in NoteMenuItem.groups(writer) {
            menu.addItem(.separator())
            group.forEach { menu.addItem($0.element) }
        }
        return menu
    }

    // MARK: Scrolling while words are chosen

    private var driftedAt: TimeInterval = 0

    /// No further at once than the chosen pace allows.
    override func autoscroll(with event: NSEvent) -> Bool {
        guard let scroll = enclosingScrollView else { return super.autoscroll(with: event) }
        let clip = scroll.contentView, was = clip.bounds.origin, now = ProcessInfo.processInfo.systemUptime
        let did = super.autoscroll(with: event)
        let most = NoteScrollPace.now * CGFloat(min(max(now - driftedAt, 1.0 / 120), 0.1)), way = clip.bounds.origin.y - was.y
        driftedAt = now
        if did, abs(way) > most {
            clip.scroll(to: CGPoint(x: clip.bounds.origin.x, y: was.y + (way > 0 ? most : -most)))
            scroll.reflectScrolledClipView(clip)
        }
        return did
    }

    // MARK: Typing

    func textView(_ view: NSTextView, shouldChangeTextIn r: NSRange, replacementString text: String?) -> Bool {
        guard let text else { return true }
        return writer.mayChange(r, to: text)
    }
    func textDidChange(_ note: Notification) { writer.changed() }
    func textViewDidChangeSelection(_ note: Notification) { writer?.moved() }
    override func becomeFirstResponder() -> Bool {
        let did = super.becomeFirstResponder()
        writer.tools.writing = did
        return did
    }
    override func resignFirstResponder() -> Bool {
        let did = super.resignFirstResponder()
        if did { writer.tools.writing = false }
        return did
    }
    override func insertTab(_ sender: Any?) { writer.indent(by: 1) }
    override func insertBacktab(_ sender: Any?) { writer.indent(by: -1) }

    override func copy(_ sender: Any?) { if !writer.copyChosen() { super.copy(sender) } }
    override func cut(_ sender: Any?) { if !isEditable || !writer.cutChosen() { super.cut(sender) } }

    override func paste(_ sender: Any?) {
        if isEditable, writer.pasteRich() { return }
        let board = NSPasteboard.general
        guard board.string(forType: .string) == nil, let data = board.data(forType: .png) ?? board.data(forType: .tiff) else { return pasteAsPlainText(sender) }
        Task { if let line = await NotePictures.add(data, locked: writer.locked) { writer.insert([line]) } }
    }

    // MARK: The camera of an iPhone or iPad near by (Apple's own menu: photo, scan, sketch)

    /// A picture, or the pages of a scan as one PDF.
    var onTaken: ((Data, _ isScan: Bool) -> Void)?

    private static let pictures: [NSPasteboard.PasteboardType] = [.png, .init("public.jpeg"), .init("public.heic"), .tiff]

    override func validRequestor(forSendType send: NSPasteboard.PasteboardType?, returnType back: NSPasteboard.PasteboardType?) -> Any? {
        if isEditable, onTaken != nil, let back, Self.pictures.contains(back) || back == .pdf && !writer.plain { return self }
        return super.validRequestor(forSendType: send, returnType: back)
    }

    override func readSelection(from board: NSPasteboard) -> Bool {
        if !writer.plain, let pages = board.data(forType: .pdf) { onTaken?(pages, true); return true }
        if let data = Self.pictures.lazy.compactMap({ board.data(forType: $0) }).first { onTaken?(data, false); return true }
        return super.readSelection(from: board)
    }

    private static func devices() -> NSMenuItem {
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.identifier = NSMenuItem.importFromDeviceIdentifier
        return item
    }

    /// The system fills the menu with the devices it finds, for the view that has the cursor.
    func askDevices() {
        window?.makeFirstResponder(self)
        let menu = NSMenu()
        menu.addItem(Self.devices())
        let place = visibleRect
        guard let window, let e = NSEvent.mouseEvent(with: .rightMouseDown, location: convert(NSPoint(x: place.midX, y: place.minY + 20), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
        NSMenu.popUpContextMenu(menu, with: e, for: self)
    }

    // MARK: The circles and the links

    private func spot(_ e: NSEvent) -> NSPoint {
        let p = convert(e.locationInWindow, from: nil)
        return NSPoint(x: p.x - textContainerOrigin.x, y: p.y - textContainerOrigin.y)
    }

    override func mouseDown(with e: NSEvent) {
        // Beside the drawing: it is done.
        writer.tools.drawing?.drawing = false
        let p = spot(e)
        if let line = writer.layout.check(at: p) { return writer.check(line) }
        if let heading = writer.layout.fold(at: p) { return writer.flip(heading: heading) }
        if e.clickCount == 1, writer.storage.length > 0 {
            let glyph = writer.layout.glyphIndex(for: p, in: writer.container)
            if writer.layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: writer.container).contains(p),
               let to = writer.storage.attribute(.noteLink, at: writer.layout.characterIndexForGlyph(at: glyph), effectiveRange: nil) as? String { onLink?(to); return }
        }
        super.mouseDown(with: e)
    }
}

struct NoteTextArea: NSViewRepresentable {
    let view: NoteTextView
    let date: String
    let paper: NotePaper?
    let light: Bool

    private func show(_ view: NoteTextView) { (view.date, view.paper, view.light) = (date, paper, light) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.documentView = view
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) { show(view) }
}
#endif
