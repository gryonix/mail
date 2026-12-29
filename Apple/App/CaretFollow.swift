#if os(iOS)
import UIKit

/// Keeps the place where one is writing in sight. The letter's text field is as tall as what is
/// written and lies in the page's scroll view: the field sees its cursor "in view" also when that
/// part of it is under the keyboard, and nobody moved the page.
///
/// Only typing (or a moved cursor) moves the page; a page the person is scrolling is left alone.
@MainActor
enum CaretFollow {
    /// After the change has been laid out: the field has grown by then.
    static func show() {
        DispatchQueue.main.async { DispatchQueue.main.async { reveal() } }
    }

    private static func reveal() {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard let field = windows.lazy.compactMap({ focusedField(in: $0) }).first,
              let caret = field.selectedTextRange?.end,
              let page = pageScroll(around: field),
              !page.isTracking, !page.isDecelerating else { return }
        page.layoutIfNeeded()
        let rect = field.caretRect(for: caret)
        guard rect.minY.isFinite, rect.height.isFinite, rect.height > 0 else { return }
        let line = field.convert(rect, to: page).insetBy(dx: 0, dy: -10)
        let seen = page.bounds.inset(by: page.adjustedContentInset)
        guard seen.height > line.height else { return }
        var y = page.contentOffset.y
        if line.maxY > seen.maxY { y += line.maxY - seen.maxY } else if line.minY < seen.minY { y -= seen.minY - line.minY }
        guard abs(y - page.contentOffset.y) > 0.5 else { return }
        page.setContentOffset(CGPoint(x: page.contentOffset.x, y: max(y, -page.adjustedContentInset.top)), animated: false)
    }

    private static func focusedField(in view: UIView) -> UITextView? {
        if let field = view as? UITextView, field.isFirstResponder { return field }
        for child in view.subviews { if let found = focusedField(in: child) { return found } }
        return nil
    }

    private static func pageScroll(around field: UIView) -> UIScrollView? {
        var view = field.superview
        while let now = view {
            if let scroll = now as? UIScrollView, scroll.isScrollEnabled { return scroll }
            view = now.superview
        }
        return nil
    }
}
#endif
