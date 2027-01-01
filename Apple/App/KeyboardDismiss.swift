#if os(iOS)
import UIKit

/// A round button that floats above the keyboard, in every window of the app, and puts the
/// keyboard away. The system does not always understand that the keyboard should go, so the
/// person is given the means. It comes and goes with the keyboard.
@MainActor
enum KeyboardDismissButton {
    private static var installed = false
    private static var button: UIButton?
    private static var searching = false
    /// A note has a bar over the whole width there and its own check mark at the top.
    /// The field for the model has its own way out too, and its button lay under this one.
    static var unwanted = false { didSet { UIView.animate(withDuration: 0.2) { button?.alpha = up && !unwanted ? 1 : 0 } } }
    /// The keyboard is there, and the button has its place over it.
    private static var up = false

    static func install() {
        guard !installed else { return }
        installed = true
        let center = NotificationCenter.default
        center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated { move(note) }
        }
        center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated { hide(note) }
        }
        // The keyboard may be announced before the search field is known to be the one written in.
        center.addObserver(forName: UITextField.textDidBeginEditingNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                searching = note.object is UISearchTextField
                if searching { hide(note) }
            }
        }
        center.addObserver(forName: UITextField.textDidEndEditingNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated { if note.object is UISearchTextField { searching = false } }
        }
    }

    private static var window: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return active?.windows.first { $0.isKeyWindow } ?? active?.windows.first
    }

    private static func make() -> UIButton {
        var config = if #available(iOS 26.0, *) { UIButton.Configuration.glass() } else { UIButton.Configuration.gray() }
        config.image = UIImage(systemName: "keyboard.chevron.compact.down")
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 11, leading: 14, bottom: 11, trailing: 14)
        let b = UIButton(configuration: config, primaryAction: UIAction { _ in
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        })
        b.accessibilityLabel = String(localized: "Опустить клавиатуру")
        b.alpha = 0
        return b
    }

    private static func move(_ note: Notification) {
        guard let window,
              let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        let frame = window.convert(end, from: nil)
        // A keyboard that is off the bottom of the screen is not there.
        // A search field has its own way out, at the very place of this button: it lay on the cross.
        guard frame.minY < window.bounds.height - 40, !searching else { hide(note); return }
        up = true
        let b = button ?? make()
        button = b
        if b.superview !== window { window.addSubview(b) }
        window.bringSubviewToFront(b)
        let size = b.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let target = CGRect(x: window.bounds.width - size.width - 14, y: frame.minY - size.height - 8, width: size.width, height: size.height)
        let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        if b.alpha == 0 { b.frame = target.offsetBy(dx: 0, dy: 20) }
        UIView.animate(withDuration: duration) {
            b.frame = target
            b.alpha = unwanted ? 0 : 1
        }
    }

    private static func hide(_ note: Notification) {
        up = false
        guard let b = button else { return }
        let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        UIView.animate(withDuration: duration) { b.alpha = 0 } completion: { _ in
            if b.alpha == 0 { b.removeFromSuperview() }
        }
    }
}
#endif
