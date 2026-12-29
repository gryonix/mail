#if os(macOS)
import SwiftUI
import AppKit
import WebKit

/// Space on a letter or an event, as on a file in Finder: the letter opens in a small floating
/// window beside the list (and follows the list while the arrows move through it); space or
/// Escape closes it. On an event of the calendar the same key opens the event's popover,
/// which is what a double click does.
@MainActor
enum QuickLookPanel {
    private static var panel: NSPanel?
    private static var monitor: Any?

    static var isOpen: Bool { panel?.isVisible ?? false }

    static func toggle() { isOpen ? close() : open() }

    static func close() {
        panel?.orderOut(nil)
    }

    static func open() {
        let store = MailStore.shared
        guard store.selectedMessage != nil else { return }
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel, .fullSizeContentView],
                            backing: .buffered, defer: false)
            p.isFloatingPanel = true
            p.hidesOnDeactivate = true
            p.becomesKeyOnlyIfNeeded = true
            p.titleVisibility = .hidden
            p.titlebarAppearsTransparent = true
            p.isMovableByWindowBackground = true
            p.isReleasedWhenClosed = false
            p.setFrameAutosaveName("gmQuickLook")
            p.contentView = NSHostingView(rootView: MailQuickLookView().environment(store))
            panel = p
        }
        guard let p = panel else { return }
        if !p.isVisible {
            // Beside the main window, on the side with room, as Finder puts its preview in the middle of the screen.
            if let main = NSApp.mainWindow ?? NSApp.keyWindow {
                let area = main.screen?.visibleFrame ?? main.frame
                var frame = p.frame
                frame.origin.x = min(main.frame.midX - frame.width / 2 + 80, area.maxX - frame.width - 12)
                frame.origin.y = max(area.minY + 12, min(main.frame.maxY - frame.height - 60, area.maxY - frame.height - 12))
                p.setFrame(frame, display: false)
            }
            p.orderFrontRegardless()
        }
    }

    // MARK: The keys

    /// Once, at launch: space opens and closes the preview, Escape closes it. Left alone
    /// whenever the key belongs to something else: a text being typed, a letter being read
    /// (space scrolls it), a sheet.
    static func installKeys() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return event }
            let space = event.keyCode == 49 && event.modifierFlags.intersection(.shift).isEmpty
            let escape = event.keyCode == 53
            guard space || escape else { return event }
            if escape {
                guard isOpen else { return event }
                close()
                return nil
            }
            // The event's popover is open and nothing is written in it: Space closes it again.
            if space, MacCalState.shared.popover != nil, let w = event.window, w.parent != nil, !w.isSheet, keyBelongsToTheApp(w.firstResponder) {
                MacCalState.shared.togglePickedPopover()
                return nil
            }
            guard let window = event.window, !(window is NSPanel), !window.isSheet, window.sheetParent == nil,
                  window.attachedSheet == nil, keyBelongsToTheApp(window.firstResponder) else { return event }
            let section = UserDefaults.standard.string(forKey: "desktopSection") ?? "mail"
            if section == "calendar" {
                guard MacCalState.shared.pickedEvent != nil else { return event }
                MacCalState.shared.togglePickedPopover()
            } else {
                guard section != "reminders" else { return event }
                if !isOpen, MailStore.shared.selectedMessage == nil { return event }
                toggle()
            }
            return nil
        }
    }

    /// False when the first responder is a text being edited or a web page (a letter being read).
    private static func keyBelongsToTheApp(_ responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        if responder is NSText { return false }
        while let v = view {
            if v is WKWebView || v is NSTextField || v is NSTextView || v is NSSearchField { return false }
            view = v.superview
        }
        return true
    }
}

/// The letter in the preview: who, what, when, and the page or the text.
private struct MailQuickLookView: View {
    @Environment(MailStore.self) private var store
    @State private var body_: MessageBody?
    @State private var htmlHeight: CGFloat = 60

    var body: some View {
        if let message = store.selectedMessage {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(message.subject.isEmpty ? String(localized: "(без темы)") : message.subject)
                            .font(.title3.bold())
                            .textSelection(.enabled)
                        HStack(alignment: .firstTextBaseline) {
                            Text(message.fromName.isEmpty ? message.fromAddr : message.fromName).font(.callout.weight(.medium))
                            if !message.fromName.isEmpty {
                                Text(message.fromAddr).font(.callout).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Text(Date(timeIntervalSince1970: TimeInterval(message.dateUnix)).formatted(date: .abbreviated, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                    }
                    .padding(.horizontal, 18).padding(.top, 34).padding(.bottom, 12)
                    Divider()
                    if body_ == nil {
                        ProgressView().frame(maxWidth: .infinity).padding(40)
                    } else if let html = body_?.html, !html.isEmpty {
                        HTMLBodyView(html: html, showRemoteContent: RemoteContent.allowed(for: message.accountId),
                                     height: $htmlHeight)
                            .frame(height: max(htmlHeight, 60))
                    } else {
                        Text(body_?.text ?? "")
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(18)
                    }
                }
            }
            .background(.regularMaterial)
            .task(id: "\(message.accountId)|\(message.mailbox)|\(message.uid)") {
                body_ = nil
                htmlHeight = 60
                body_ = await store.body(for: message)
            }
        } else {
            ContentUnavailableView("Письмо не выбрано", systemImage: "envelope")
        }
    }
}
#endif
