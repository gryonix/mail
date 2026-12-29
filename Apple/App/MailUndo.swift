import SwiftUI
#if os(iOS)
import UIKit
#endif

/// One thing the person did that can be taken back: a move or a delete, a
/// read mark, a flag. A batch (a whole conversation, a selection) is one entry,
/// so one shake takes back everything one tap did.
struct UndoEntry: Identifiable {
    let id = UUID()
    var title: String
    var steps: [UndoStep]
}

enum UndoStep {
    /// Moved (or deleted: that is a move to Trash) from `from` to `to`. The
    /// message is found again in `to` by its `Message-ID`, because a move
    /// gives it a new uid.
    case moved(account: String, from: String, to: String, messageID: String)
    case seen(MessageHeader, was: Bool)
    case flagged(MessageHeader, was: Bool)
    /// Taken out of the letters that wait for an answer.
    case settled([MessageHeader])
}

extension MailStore {
    /// What a shake would take back, for the question.
    var undoTitle: String { undoStack.last?.title ?? "" }
    var canUndo: Bool { !undoStack.isEmpty }

    func recordUndo(_ title: String, _ step: UndoStep) {
        if openUndoGroup != nil {
            openUndoGroup?.steps.append(step)
            return
        }
        pushUndo(UndoEntry(title: title, steps: [step]))
    }

    /// Everything recorded while `body` runs is one undo.
    func undoGroup(_ title: String, _ body: () async -> Void) async {
        guard openUndoGroup == nil else { await body(); return }
        openUndoGroup = UndoEntry(title: title, steps: [])
        await body()
        if let group = openUndoGroup, !group.steps.isEmpty { pushUndo(group) }
        openUndoGroup = nil
    }

    private func pushUndo(_ entry: UndoEntry) {
        undoStack.append(entry)
        if undoStack.count > 20 { undoStack.removeFirst(undoStack.count - 20) }
    }

    /// The phone was shaken (or Cmd-Z pressed): ask whether to take back the
    /// last thing, as the system does for typing.
    func shaken() {
        guard canUndo, composing == nil, !isAddingAccount, pendingDelete == nil else { return }
        Haptics.play(.selection)
        askingUndo = true
    }

    func performUndo() async {
        askingUndo = false
        guard let entry = undoStack.popLast() else { return }
        Haptics.play(.tap)
        var failed = false
        var touched = Set<String>()
        for step in entry.steps.reversed() {
            switch step {
            case .moved(let account, let from, let to, let messageID):
                do {
                    try await engine.restoreMessage(
                        accountId: account, mailbox: to, messageId: messageID, destination: from)
                    touched.insert(account + "\n" + from)
                } catch { failed = true }
            case .seen(let header, let was):
                patchLocal(header) { $0.seen = was }
                do {
                    try await engine.setSeen(
                        accountId: header.accountId, mailbox: header.mailbox, uid: header.uid, seen: was)
                } catch { failed = true }
            case .settled(let letters):
                letters.forEach(NeedsAnswer.unsettle)
                checkAskedSoon()
            case .flagged(let header, let was):
                patchLocal(header) { $0.flagged = was }
                do {
                    try await engine.setFlagged(
                        accountId: header.accountId, mailbox: header.mailbox, uid: header.uid, flagged: was)
                } catch { failed = true }
            }
        }
        for key in touched {
            let parts = key.components(separatedBy: "\n")
            _ = try? await engine.syncMessages(accountId: parts[0], mailbox: parts[1], window: 0)
            tellNear(folders: [parts[1]], of: parts[0])
        }
        reloadMessagesFromCache()
        if failed {
            report(message: String(localized: "Не получилось отменить: письма уже нет там, куда оно попало."))
        } else {
            Haptics.play(.success)
        }
    }
}

#if os(iOS)
/// Hears the shake. UIKit sends motion events to the first responder, so this
/// sits in the background of the window and keeps asking to be it; text fields
/// that take the role (the composer) keep their own system undo.
struct ShakeCatcher: UIViewControllerRepresentable {
    let onShake: () -> Void

    func makeUIViewController(context: Context) -> Catcher {
        let vc = Catcher()
        vc.onShake = onShake
        return vc
    }

    func updateUIViewController(_ vc: Catcher, context: Context) { vc.onShake = onShake }

    final class Catcher: UIViewController {
        var onShake: () -> Void = {}
        private var timer: Timer?

        override var canBecomeFirstResponder: Bool { true }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            claim()
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.claim() }
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            timer?.invalidate()
        }

        /// Take the role back only when nobody has it: a text field, the search
        /// field or the composer that is being typed into is never pushed aside,
        /// whether or not the keyboard window can be seen.
        private func claim() {
            guard !isFirstResponder, view.window != nil, UIResponder.currentFirstResponder() == nil else { return }
            becomeFirstResponder()
        }

        override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
            if motion == .motionShake { onShake() } else { super.motionEnded(motion, with: event) }
        }
    }
}

private extension UIResponder {
    private static weak var found: UIResponder?

    /// Whoever is the first responder now, or nil. UIKit has no call for it;
    /// sending an action to "whoever is first" and letting that one answer is the
    /// known way.
    static func currentFirstResponder() -> UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(gmReportFirstResponder), to: nil, from: nil, for: nil)
        return found
    }

    @objc func gmReportFirstResponder() { Self.found = self }
}
#endif
