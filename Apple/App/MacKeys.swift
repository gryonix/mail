#if os(macOS)
import AppKit
import SwiftUI
import WebKit

/// The keys of the whole app, the same in every section. SwiftUI gives a key only to the list that has the focus, and the menu knew the letters alone: with all notes
/// chosen neither Delete nor Command-Delete did anything. Each section says here what it can do; a text that is being
/// written keeps its keys, and a sheet or another window never reaches what lies under it.
@MainActor @Observable
final class MacKeys {
    static let shared = MacKeys()

    struct Actions {
        /// Nil: nothing is chosen.
        var delete: (() -> Void)?
        var selectAll: (() -> Void)?
        var print: (() -> Void)?
        var undo: (() -> Void)?
        var new: (() -> Void)?
    }

    fileprivate(set) var sections: [String: Actions] = [:]
    /// The window of the sections; letters are written in windows of their own.
    @ObservationIgnored weak var window: NSWindow?
    /// A view that takes the keys and does nothing with them.
    @ObservationIgnored weak var quiet: NSView?
    @ObservationIgnored private var monitor: Any?

    private var section: String { UserDefaults.standard.string(forKey: "desktopSection") ?? "mail" }

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { MacKeys.shared.took(event) } ? nil : event
        }
    }

    /// The text being written, a field of one line included.
    private static func text(_ w: NSWindow) -> NSTextView? { (w.firstResponder as? NSTextView).flatMap { $0.isEditable ? $0 : nil } }

    /// True: the key was for us and is done with.
    private func took(_ event: NSEvent) -> Bool {
        guard let w = event.window else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let deletes = event.keyCode == 51 || event.keyCode == 117
        if let text = Self.text(w) {
            // The menu would take Command-Delete for the letter in the list behind.
            if deletes && flags == .command { text.deleteToBeginningOfLine(nil); return true }
            return (text as? NoteTextView).map { note($0, event, flags) } ?? false
        }
        guard w === window, w.attachedSheet == nil else { return deletes && flags == .command }
        let now = sections[section] ?? Actions(), mail = MailStore.shared
        if deletes, flags.isEmpty || flags == .command {
            if section == "mail" { return Self.deleteLetters() }
            now.delete?()
            return now.delete != nil
        }
        // With Command every keyboard layout gives its Latin letter, the Russian one too.
        guard flags == .command, let key = event.characters(byApplyingModifiers: .command)?.lowercased() else { return false }
        switch key {
        case "a":
            // In a letter being read it is the text of the letter.
            if Self.isWeb(w.firstResponder) || w.firstResponder is NSTextView { return false }
            if let all = now.selectAll { all(); return true }
            guard section == "mail", let list = Self.list(w.contentView) else { return false }
            w.makeFirstResponder(list)
            list.selectAll(nil)
            return true
        case "z":
            if section == "mail", mail.canUndo { Task { await mail.performUndo() }; return true }
            now.undo?()
            return now.undo != nil
        case "f":
            guard let field = w.toolbar?.items.lazy.compactMap({ $0 as? NSSearchToolbarItem }).first else { return false }
            field.beginSearchInteraction()
            return true
        default: return false
        }
    }

    /// A window whose keys nobody has gives them to the search field as soon as it is in front again: when the window
    /// beside an event closed, the search opened for a moment and everything jumped. So somebody has them.
    func rest() {
        guard let w = window, let quiet, quiet.window === w else { return }
        let now = w.firstResponder
        guard now == nil || now === w || (now as? NSTextView).map({ $0.isFieldEditor && $0.string.isEmpty && Self.inSearch($0) }) == true else { return }
        w.makeFirstResponder(quiet)
    }

    /// AppKit gives the keys to the search field when nobody else has them, after a popover for one: an empty search that
    /// was not clicked on gives them back, or Space would write there instead of opening the event.
    func leaveSearch() {
        rest()
        let e = NSApp.currentEvent
        if let w = window, let e, e.type == .leftMouseDown, e.window === w, e.locationInWindow.y > w.contentLayoutRect.maxY { return }
        for wait in [0.0, 0.1, 0.4] {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let t = self?.window?.firstResponder as? NSTextView, t.isFieldEditor, t.string.isEmpty, Self.inSearch(t) else { return }
                self?.rest()
            }
        }
    }

    static func inSearch(_ v: NSView) -> Bool {
        var at: NSView? = v
        while let one = at { if one is NSSearchField { return true }; at = one.superview }
        return false
    }

    static func deleteLetters() -> Bool {
        let mail = MailStore.shared
        if mail.macSelection.count > 1 { mail.requestBatchDelete(); return true }
        guard let m = mail.selectedMessage else { return false }
        mail.requestDelete(m)
        return true
    }

    private static func isWeb(_ r: NSResponder?) -> Bool {
        var v = r as? NSView
        while let one = v { if one is WKWebView { return true }; v = one.superview }
        return false
    }

    private static func list(_ v: NSView?) -> NSTableView? {
        guard let v, !v.isHidden else { return nil }
        if let t = v as? NSTableView { return t.allowsMultipleSelection ? t : nil }
        return v.subviews.lazy.compactMap { list($0) }.first
    }

    /// In a note: the looks and the lines, with the keys of Apple's Notes and of our iPad.
    private func note(_ v: NoteTextView, _ event: NSEvent, _ flags: NSEvent.ModifierFlags) -> Bool {
        guard flags.contains(.command), let writer = v.writer, let key = event.characters(byApplyingModifiers: .command)?.lowercased() else { return false }
        switch (key, flags) {
        case ("b", .command): writer.toggle(.bold)
        case ("i", .command): writer.toggle(.italic)
        case ("u", .command): writer.toggle(.under)
        case ("k", .command): writer.onLink?()
        case ("f", .command): v.find()
        case ("'", .command): writer.set(.quote)
        case ("t", [.command, .shift]): writer.set(.title)
        case ("h", [.command, .shift]): writer.set(.heading)
        case ("j", [.command, .shift]): writer.set(.subheading)
        case ("b", [.command, .shift]): writer.set(.body)
        case ("m", [.command, .shift]): writer.set(.mono)
        case ("l", [.command, .shift]): writer.set(.check)
        case ("u", [.command, .shift]): writer.checkHere()
        case ("7", [.command, .shift]): writer.set(.bullet)
        case ("8", [.command, .shift]): writer.set(.dash)
        case ("9", [.command, .shift]): writer.set(.number)
        case ("t", [.command, .option]): if !writer.plain { writer.insert(table: 2, 2) }
        default: return false
        }
        return true
    }
}

extension View {
    /// What the keys and the menu do while `section` is shown; made anew whenever `value` changes.
    func macKeys(_ section: String, _ value: some Equatable, _ make: @escaping () -> MacKeys.Actions) -> some View {
        onChange(of: value, initial: true) { MacKeys.shared.sections[section] = make() }
    }
}
#endif
