#if os(macOS)
import AppKit
import SwiftUI

extension EnvironmentValues {
    /// Whether the section (Mail, Calendar, Reminders) this view belongs to is the one shown in the
    /// window. The others stay as they are behind it, without their toolbar and without the keys.
    @Entry var sectionShown: Bool = true
}

/// Mail, the calendar and the reminders in one window, standing next to each other like pages. A
/// section is built once and then kept: building it again at every change held the window for up to a
/// second. The change is drawn by the window server, so it stays even while the
/// app is still laying something out.
struct MacSections: View {
    @Binding var section: String

    static var order: [String] { ["mail", "calendar", "reminders", "notes", "contacts"] }

    /// One width for the sidebars of all sections: the switch stands right of the sidebar's edge, and with
    /// sidebars of their own it either jumped or lay across the edge.
    static let sidebar: (min: CGFloat, ideal: CGFloat, max: CGFloat) = (230, 260, 380)
    /// And one for the lists beside them: the bar of the sections is as wide as the list under it.
    static let list: (min: CGFloat, ideal: CGFloat, max: CGFloat) = (320, 360, 520)

    @Environment(MailStore.self) private var store
    /// The section whose toolbar and keys are in force: it follows `shown` when the movement is over.
    /// AppKit needs up to half a second for the new buttons, and laid out during the movement they
    /// jumped in the middle of it and made it stutter.
    @State private var settled: String?
    @State private var calendarQuery = ""
    /// The sections that AppKit hides by itself, standing at their place at their full size.
    ///
    /// Mail is made in the first pass whichever section the window opens with: AppKit lays the toolbar out
    /// for good along the sidebar of the first columns the window got. Opened with the reminders, Mail's
    /// buttons began where the wider sidebar of the reminders ends.
    @State private var parked: Set<String> = ["mail"]
    let slide: SectionSlide
    @Binding var built: Set<String>

    private var shown: String { Self.order.contains(section) ? section : "mail" }

    private var bar: String { settled ?? shown }

    var body: some View {
        ZStack {
            page("mail") { MailColumns() }
            page("calendar") { MacCalendarRoot(query: $calendarQuery) }
            page("reminders") { RemindersScreen(embedded: true) }
            page("notes") { NotesScreen() }
            page("contacts") { PeopleScreen() }
        }
        // One search field for the window, on a view of its own: around the sections every one of them
        // would put a field into the toolbar, and AppKit ends the app over the second.
        .background {
            Color.clear
                .searchable(text: search, placement: .toolbar, prompt: prompt)
                .modifier(MailScopes(on: bar == "mail" && store.scope != .files, store: store))
        }
        .background(WindowFinder(slide: slide))
        .onChange(of: shown) { old, now in
            built.formUnion([old, now])
            park([old, now])
            slide.run(from: old, to: now) {
                guard settled != shown else { return }
                slide.fadeToolbar()
                settled = shown
            }
        }
        .task {
            if settled == nil { settled = shown }
            built.formUnion([shown, "mail"])
            park([shown])
            // The other sections are made ready at once, behind the one shown: built, laid out and drawn,
            // so the first change is as quick as the twentieth.
            for name in Self.order where name != shown && TabBarLayout.shows(name) {
                try? await Task.sleep(for: .milliseconds(350))
                if Task.isCancelled { return }
                built.insert(name)
                try? await Task.sleep(for: .milliseconds(50))
                park([name])
                await slide.warm(name, shown: { shown }, built: { built })
            }
            // Once more when the calendar, the letters and the reminders have been read.
            for wait in [2.0, 6.0] {
                try? await Task.sleep(for: .seconds(wait))
                if Task.isCancelled { return }
                for name in Self.order where name != shown && built.contains(name) {
                    await slide.warm(name, shown: { shown }, built: { built })
                }
            }
        }
    }

    /// Hands the sections over to AppKit's hiding. Where the views are not found as expected, the ones
    /// not shown stand below the window instead.
    private func park(_ names: Set<String>) {
        if slide.hideOthers(shown: shown, built: built) { parked.formUnion(names) } else { parked = [] }
    }

    private var search: Binding<String> {
        switch bar {
        case "mail": Binding(get: { store.searchText }, set: { store.searchText = $0 })
        case "reminders": Binding(get: { MacReminderSearch.shared.text }, set: { MacReminderSearch.shared.text = $0 })
        case "notes": Binding(get: { NotesStore.shared.query }, set: { NotesStore.shared.query = $0 })
        case "contacts": Binding(get: { PeopleStore.shared.query }, set: { PeopleStore.shared.query = $0 })
        default: $calendarQuery
        }
    }

    private var prompt: Text {
        switch bar {
        case "mail": Text("Поиск в почте")
        case "reminders": Text("Поиск в напоминаниях")
        case "notes": Text("Поиск в заметках")
        case "contacts": Text("Поиск в контактах")
        default: Text("Поиск в календаре")
        }
    }

    @ViewBuilder
    private func page(_ name: String, @ViewBuilder _ content: () -> some View) -> some View {
        let on = shown == name
        if on || name == "mail" || built.contains(name) {
            Kept(content: content())
                .equatable()
                .environment(\.sectionShown, (settled ?? shown) == name)
                // A section stays where it is and AppKit hides it. Moved out of the window it lost the
                // part under the toolbar, so every change resized it and laid all of it out again
                // (2026-12-23). Only until its views exist does it stand below the window. Not made
                // transparent: SwiftUI puts a transparent view into another parent.
                .offset(y: on || parked.contains(name) ? 0 : SectionSlide.aside)
        }
    }
}

/// A section's screen as it was first made. Nothing is handed to it from outside, so a change of section
/// need not go through its lists again.
private struct Kept<Content: View>: View, Equatable {
    let content: Content
    var body: some View { content }
    nonisolated static func == (a: Self, b: Self) -> Bool { true }
}

private struct MailScopes: ViewModifier {
    let on: Bool
    let store: MailStore

    func body(content: Content) -> some View {
        content.searchScopes(Binding(get: { store.searchScope }, set: { store.searchScope = $0 })) {
            if on {
                Text("Вся почта").tag(SearchScope.everything)
                Text("Этот ящик").tag(SearchScope.account)
                Text("Эта папка").tag(SearchScope.folder)
            }
        }
    }
}

/// Whether the sidebar is folded away, for all sections alike.
@MainActor @Observable
final class MacSidebar {
    static let shared = MacSidebar()
    var folded = false

    /// `three`: Mail, whose columns without the sidebar are still two.
    func visibility(three: Bool = false) -> Binding<NavigationSplitViewVisibility> {
        Binding(get: { self.folded ? (three ? .doubleColumn : .detailOnly) : .all },
                set: { self.folded = $0 == .detailOnly || (three && $0 == .doubleColumn) })
    }
}

/// The movement between two sections, over the whole content of the window.
@MainActor
final class SectionSlide: NSObject, CAAnimationDelegate {
    weak var window: NSWindow? {
        didSet {
            guard window !== oldValue else { return }
            holdToolbar()
            if let window { SharedSearch.shared.attach(to: window) }
        }
    }
    private var arrived: (() -> Void)?
    /// The movement under way, by number; a newer one takes the place of an older.
    private var turn = 0
    private var moving = false
    #if DEBUG
    /// When the last movement was handed to the window server and when it was over, for the stopwatch.
    static var lastStart = 0.0
    static var lastEnd = 0.0
    #endif

    /// How far below the window the sections not shown stand. Below and not beside: AppKit lays the
    /// toolbar out along the columns of the split views it finds, and beside the window it took the
    /// buttons with them.
    static let aside: CGFloat = 20_000

    /// Shows the one section, hides the other and hands the movement over at once, before SwiftUI goes
    /// through the change: that takes longer than a frame. Where the views are not found as expected
    /// nothing is lost but the head start.
    func start(from old: String, to now: String, built: Set<String>) {
        guard old != now, built.contains(now), let content = window?.contentView else { return }
        guard let pages = pages(built.union([old]), in: content), let a = pages[old], let b = pages[now],
              a.frame == b.frame else { return }
        matchSidebar(of: b, to: a)
        began = now
        move(from: old, to: now)
        a.isHidden = true
        b.isHidden = false
        CATransaction.flush()
        #if DEBUG
        Self.lastStart = CACurrentMediaTime()
        #endif
    }

    /// Icons alone, and no menu to choose otherwise. The scene says the same
    /// (`windowToolbarLabelStyle`); this holds it whenever the window gets another toolbar or mode.
    private func holdToolbar() {
        watching = []
        guard let window else { return }
        watching.append(window.observe(\.toolbar, options: [.initial]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.holdMode() }
        })
    }

    private func holdMode() {
        watching.removeLast(max(0, watching.count - 1))
        guard let bar = window?.toolbar else { return }
        func hold(_ bar: NSToolbar) {
            if bar.allowsDisplayModeCustomization { bar.allowsDisplayModeCustomization = false }
            if bar.displayMode != .iconOnly { bar.displayMode = .iconOnly }
        }
        hold(bar)
        watching.append(bar.observe(\.displayMode) { bar, _ in MainActor.assumeIsolated { hold(bar) } })
        watching.append(bar.observe(\.allowsDisplayModeCustomization) { bar, _ in MainActor.assumeIsolated { hold(bar) } })
    }

    private var watching: [NSKeyValueObservation] = []

    /// The views SwiftUI made for the sections, by name; nil when they are not as expected. A view is known
    /// from when it appeared: SwiftUI does not keep them in the order the sections are written in, and
    /// taken by that order the calendar was shown for the reminders.
    private func pages(_ built: Set<String>, in content: NSView) -> [String: NSView]? {
        let views = content.subviews.filter { $0.subviews.first?.subviews.first is NSSplitView }
        known = known.filter { entry in built.contains(entry.key) && views.contains { $0 === entry.value } }
        let names = MacSections.order.filter { built.contains($0) && known[$0] == nil }
        let fresh = views.filter { view in !known.values.contains { $0 === view } }
        guard names.count == fresh.count else { return nil }
        for (name, view) in zip(names, fresh) { known[name] = view }
        return known
    }

    private var known: [String: NSView] = [:]

    /// Hides the sections not shown from AppKit as well: from the toolbar's layout, the Tab key, drags.
    /// False when the views are not as expected.
    func hideOthers(shown: String, built: Set<String>) -> Bool {
        guard let content = window?.contentView, let pages = pages(built, in: content) else {
            // Now they stand below the window instead: one still hidden from before would be shown as an empty page.
            for view in known.values where view.isHidden { view.isHidden = false }
            return false
        }
        for (name, view) in pages where view.isHidden != (name != shown) { view.isHidden = name != shown }
        if let page = pages[shown] {
            for (name, view) in pages where name != shown { matchSidebar(of: view, to: page) }
            follow(page)
        }
        return true
    }

    private func columns(_ page: NSView) -> NSSplitView? { page.subviews.first?.subviews.first as? NSSplitView }

    /// Gives a section's sidebar the width the other one has. One that is folded away stays so.
    private func matchSidebar(of page: NSView, to other: NSView) {
        guard let mine = columns(page), let theirs = columns(other),
              let a = mine.arrangedSubviews.first, let b = theirs.arrangedSubviews.first,
              !mine.isSubviewCollapsed(a), !theirs.isSubviewCollapsed(b), b.frame.width > 1,
              abs(a.frame.width - b.frame.width) > 0.5 else { return }
        mine.setPosition(b.frame.width, ofDividerAt: 0)
    }

    /// While the person drags the sidebar's edge the other sidebars go along: the toolbar's divider belongs
    /// to Mail's columns in every section. (Handed over to the columns shown, AppKit put the sidebar's
    /// button and a line of its own right of the switch.)
    private func follow(_ page: NSView) {
        guard let columns = columns(page), columns !== followed else { return }
        followed = columns
        if let following { NotificationCenter.default.removeObserver(following) }
        following = NotificationCenter.default.addObserver(forName: NSSplitView.didResizeSubviewsNotification, object: columns, queue: nil) { [weak self, weak page] _ in
            MainActor.assumeIsolated {
                guard let self, let page, !self.matching, !page.isHidden else { return }
                self.matching = true
                for other in self.known.values where other !== page { self.matchSidebar(of: other, to: page) }
                self.matching = false
            }
        }
    }

    private weak var followed: NSSplitView?
    private var following: NSObjectProtocol?
    private var matching = false

    /// Draws a hidden section once, unseen: AppKit neither lays out nor draws what is hidden, and all of
    /// that then fell into the first change to it.
    func warm(_ name: String, shown: () -> String, built: () -> Set<String>) async {
        guard !moving, name != shown(), let content = window?.contentView,
              let view = pages(built(), in: content)?[name], view.isHidden else { return }
        view.layer?.opacity = 0
        view.isHidden = false
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        CATransaction.flush()
        try? await Task.sleep(for: .milliseconds(60))
        view.layer?.opacity = 1
        // Chosen meanwhile: then it is the one shown.
        if name != shown(), !moving { view.isHidden = true }
    }

    /// The section `start` has already moved to.
    private var began: String?

    /// `arrived` is called once the movement is over (at once when there is none).
    func run(from old: String, to now: String, arrived: @escaping () -> Void) {
        let ahead = began == now
        began = nil
        // The keys belong to the section shown: Delete must not reach the letters behind the calendar.
        window?.makeFirstResponder(nil)
        self.arrived = arrived
        if ahead ? !moving : !move(from: old, to: now) { finish() }
    }

    /// The new section's buttons come softly in place of the old ones.
    func fadeToolbar() {
        func bar(_ v: NSView) -> NSView? { String(describing: type(of: v)) == "NSToolbarView" ? v : v.subviews.lazy.compactMap(bar).first }
        guard !Motion.reduces, let layer = window?.contentView?.superview.flatMap(bar)?.layer else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.18
        layer.add(fade, forKey: "section")
    }

    @discardableResult
    private func move(from old: String, to now: String) -> Bool {
        // The way the switch has them.
        let order = TabBarLayout.order(UserDefaults.standard.string(forKey: TabBarLayout.orderKey) ?? "")
        guard !Motion.reduces, let layer = window?.contentView?.layer,
              let a = order.firstIndex(of: old), let b = order.firstIndex(of: now), a != b else { return false }
        let rtl = window?.contentView?.userInterfaceLayoutDirection == .rightToLeft
        let move = CATransition()
        move.type = .push
        move.subtype = (b > a) != rtl ? .fromRight : .fromLeft
        move.duration = 0.4
        // No bounce, a soft start and a long end. The curve before this one was half way after three
        // frames, which looked like a jump and not like a movement.
        move.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0.2, 0.1, 1)
        move.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        move.delegate = self
        turn += 1
        moving = true
        let mine = turn
        move.setValue(mine, forKey: "turn")
        // A window that is not drawn (minimised) may never report the end.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            if let self, moving, turn == mine { finish() }
        }
        layer.add(move, forKey: "section")
        return true
    }

    nonisolated func animationDidStop(_ anim: CAAnimation, finished: Bool) {
        let ended = anim.value(forKey: "turn") as? Int
        MainActor.assumeIsolated { if ended == turn, moving { finish() } }
    }

    private func finish() {
        moving = false
        #if DEBUG
        Self.lastEnd = CACurrentMediaTime()
        #endif
        let done = arrived
        arrived = nil
        done?()
    }
}

private struct WindowFinder: NSViewRepresentable {
    let slide: SectionSlide

    final class Probe: NSView {
        var slide: SectionSlide?
        /// It holds the keys while nobody writes (`MacKeys.rest`). Not a stop for Tab.
        override var acceptsFirstResponder: Bool { true }
        override var canBecomeKeyView: Bool { false }
        override func keyDown(with event: NSEvent) { nextResponder?.keyDown(with: event) }
        override func viewDidMoveToWindow() {
            guard let window else { return }
            slide?.window = window
            MacKeys.shared.window = window
            MacKeys.shared.quiet = self
        }
    }

    func makeNSView(context: Context) -> Probe {
        let v = Probe()
        v.slide = slide
        return v
    }
    func updateNSView(_ v: Probe, context: Context) {}
}
#endif
