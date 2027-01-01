#if os(iOS)
import SwiftUI
import UIKit

/// Holding a tab opens its menu — the same gesture gryonixNexus uses. The menu
/// carries what that tab can do, and at the bottom the bar's own settings:
/// which tabs are shown, and the round search button.
///
/// SwiftUI has no hook for a long press on a tab, so the gesture goes on the
/// UITabBar underneath, found in the window once the bar exists.
struct TabBarLongPressMenu: ViewModifier {
    let store: MailStore
    @State private var installer = MenuInstaller()
    @Environment(\.scenePhase) private var phase

    /// Every time the app comes to the front, not once: a push starts the app in the background, where it
    /// has no window yet, and opened from that push it had neither this menu nor the tabs' movement.
    func body(content: Content) -> some View {
        content.task(id: phase) {
            guard phase != .background else { return }
            for _ in 0..<40 {
                if installer.install(store: store) { return }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }
}

@MainActor
final class MenuInstaller {
    private enum Key { nonisolated(unsafe) static var presenter: UInt8 = 0 }

    func install(store: MailStore) -> Bool {
        guard let bar = Self.tabBar() else { return false }
        // Coming up from the island or a notification: only the system's own opening is to be seen.
        if let tabs = bar.delegate as? UITabBarController {
            TabSlide.install(on: tabs) { [weak store] in
                defer { store?.tabSetArriving = false }
                return Motion.reduces || store?.tabSetArriving == true
            }
        }
        if objc_getAssociatedObject(bar, &Key.presenter) is TabBarMenuPresenter { return true }
        let presenter = TabBarMenuPresenter(store: store)
        objc_setAssociatedObject(bar, &Key.presenter, presenter, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        presenter.attach(of: bar)
        return true
    }

    static func tabBar() -> UITabBar? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        // While the app starts no window is the key one yet.
        return (windows.first { $0.isKeyWindow } ?? windows.first).flatMap { firstTabBar(in: $0) }
    }

    private static func firstTabBar(in root: UIView) -> UITabBar? {
        var queue: [UIView] = [root]
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if let bar = view as? UITabBar { return bar }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }
}

@MainActor
final class TabBarMenuPresenter: NSObject, UIGestureRecognizerDelegate {
    private let store: MailStore
    private var anchor: AnchorButton?
    private weak var bar: UITabBar?

    init(store: MailStore) { self.store = store }

    /// `view`: what is touched, where that is not the bar itself.
    @discardableResult
    func attach(to view: UIView? = nil, of bar: UITabBar) -> UIGestureRecognizer {
        self.bar = bar
        let press = UILongPressGestureRecognizer(target: self, action: #selector(handlePress))
        press.minimumPressDuration = 0.35
        press.delegate = self
        (view ?? bar).addGestureRecognizer(press)
        return press
    }

    @objc private func handlePress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, let bar else { return }
        present(in: bar, at: gesture.location(in: bar))
    }

    nonisolated func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }

    private struct Slot {
        let frame: CGRect
        let title: String?
    }

    private func present(in bar: UITabBar, at point: CGPoint) {
        if let plain = PlainSectionBar.shown(in: bar), !plain.isHidden {
            if let held = plain.held(at: point) { open(held.name, over: held.box, in: bar) }
            return
        }
        if #available(iOS 26.0, *), let strip = bar.subviews.lazy.compactMap({ $0 as? SectionBar }).first(where: { !$0.isHidden }) {
            if let held = strip.held(at: point) { open(held.name, over: held.box, in: bar) }
            return
        }
        let slots = Self.slots(in: bar)
        guard let index = slots.indices.min(by: {
            abs(slots[$0].frame.midX - point.x) < abs(slots[$1].frame.midX - point.x)
        }) else { return }
        let slot = slots[index]
        // The round search button has no label; every other slot does.
        let tab = slot.title.flatMap { title in
            TabBarLayout.all.first { TabBarLayout.title[$0] == title }
        } ?? "search"
        open(tab, over: slot.frame, in: bar)
    }

    private func open(_ tab: String, over place: CGRect, in bar: UITabBar) {
        anchor?.removeFromSuperview()
        let button = AnchorButton(type: .custom)
        button.backgroundColor = .clear
        button.showsMenuAsPrimaryAction = true
        button.preferredMenuElementOrder = .fixed
        // Over the bar; beside it where it stands at the side.
        button.frame = bar.bounds.height > bar.bounds.width ? place
            : CGRect(x: place.minX, y: bar.bounds.minY - 14, width: place.width, height: 1)
        bar.addSubview(button)
        anchor = button
        button.menu = menu(for: tab)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        button.performPrimaryAction()
    }

    // MARK: Menu

    private func menu(for tab: String) -> UIMenu {
        UIMenu(title: TabBarLayout.title[tab] ?? "",
               children: actions(for: tab) + [barSettings()])
    }

    private func item(_ title: String.LocalizationValue, _ symbol: String, _ run: @escaping (MailStore) -> Void) -> UIAction {
        UIAction(title: String(localized: title), image: UIImage(systemName: symbol)) { [store] _ in MainActor.assumeIsolated { run(store) } }
    }

    private func group(_ items: [UIMenuElement]) -> UIMenu { UIMenu(title: "", options: .displayInline, children: items) }

    /// What a section is held for most.
    private func actions(for tab: String) -> [UIMenuElement] {
        switch tab {
        case "inbox":
            // Which account and which folder the list shows.
            return folders(ticked: true)
        case "mail":
            // Straight into a folder.
            return folders(ticked: false) + [UIMenu(title: "", options: .displayInline, children: [
                UIAction(title: String(localized: "Добавить ящик"), image: UIImage(systemName: "plus")) { [store] _ in
                    MainActor.assumeIsolated { store.isAddingAccount = true }
                },
                UIAction(title: String(localized: "Управление ящиками"), image: UIImage(systemName: "person.crop.circle")) { [store] _ in
                    MainActor.assumeIsolated { store.openSettings() }
                },
            ])]
        case "day":
            return [group([
                item("Новое письмо", "square.and.pencil") { $0.compose() },
                item("Новое событие", "calendar.badge.plus") { store in Task { await store.quickNew(.event) } },
                item("Новое напоминание", "checklist") { store in Task { await store.quickNew(.reminder) } },
            ]), group([
                item("Предстоящее", "calendar.day.timeline.right") { _ in DayBrief.open(.upcoming) },
                item("Посылки", "shippingbox") { _ in DayBrief.open(.parcels) },
            ])]
        case "calendar":
            func go(_ wish: CalendarStore.Wish) -> (MailStore) -> Void { { $0.requestedTab = "calendar"; CalendarStore.shared.wish = wish } }
            return [group([item("Новое событие", "calendar.badge.plus") { store in Task { await store.quickNew(.event) } }]), group([
                item("Сегодня", "calendar.circle", go(.today)),
                item("Календари", "checkmark.circle", go(.calendars)),
                item("Приглашения", "tray", go(.invitations)),
            ])]
        case "reminders":
            func go(_ wish: RemindersStore.Wish) -> (MailStore) -> Void { { $0.requestedTab = "reminders"; RemindersStore.shared.wish = wish } }
            return [group([
                item("Новое напоминание", "plus.circle") { store in Task { await store.quickNew(.reminder) } },
                item("Новый список", "text.badge.plus", go(.newList)),
            ]), group(RemindersStore.shared.visibleSmart.prefix(4).map { smart in
                UIAction(title: smart.title, image: UIImage(systemName: smart.symbol)) { [store] _ in MainActor.assumeIsolated { go(.show(smart))(store) } }
            })]
        case "notes":
            func go(_ wish: NotesStore.Wish) -> (MailStore) -> Void { { $0.requestedTab = "notes"; NotesStore.shared.wish = wish } }
            return [group([
                item("Новая заметка", "square.and.pencil") { $0.requestedTab = "notes"; NotesStore.shared.wantsNew = true },
                item("Новая папка", "folder.badge.plus", go(.newFolder)),
            ]), group([
                item("Все заметки", "tray.full", go(.show(.all))),
                item("Импортировать заметки", "square.and.arrow.down", go(.importFiles)),
            ])]
        case "contacts":
            return [item("Новый контакт", "person.crop.circle.badge.plus") { $0.requestedTab = "contacts"; PeopleStore.shared.wantsNew = true }]
        case "settings":
            func go(_ place: SettingsPlace) -> UIAction {
                UIAction(title: place.title, image: UIImage(systemName: place.symbol)) { [store] _ in MainActor.assumeIsolated { store.openSettings(place) } }
            }
            return [group([go(.delivery), go(.list), go(.intelligence), go(.sync)]),
                    group([item("Добавить ящик", "plus") { $0.isAddingAccount = true }])]
        case "search":
            return [item("Поиск", "magnifyingglass") { $0.requestedTab = "search" }]
        default:
            return []
        }
    }

    /// The favourites, and every mailbox with its folders. `ticked`: a choice for the Mail tab, kept; else a way there.
    private func folders(ticked: Bool) -> [UIMenuElement] {
        var groups: [UIMenuElement] = []
        let raw = UserDefaults.standard.string(forKey: Favourites.key) ?? ""
        let own = store.mailTabSelection
        let current = ticked ? store.currentFavourite(raw, of: own) : nil
        func item(_ title: String, _ symbol: String, on: Bool, _ selection: MailSelection) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: symbol), state: on ? .on : .off) { [store] _ in
                MainActor.assumeIsolated {
                    if ticked { store.showInMailTab(selection) } else {
                        store.show(selection)
                        store.requestedTab = "mail"
                    }
                }
            }
        }
        let favourites: [UIMenuElement] = Favourites.shown(raw).compactMap { id in
            if let scope = Favourites.scope(id) {
                // These tabs list letters.
                return scope.hasOwnScreen ? nil : item(Favourites.title(of: scope), Favourites.symbol(of: scope), on: id == current, MailSelection(scope: scope))
            }
            guard let f = Favourites.folder(id), let account = store.accounts.first(where: { $0.id == f.account }),
                  let box = store.folders(of: account.id).first(where: { $0.name == f.mailbox }) else { return nil }
            return item(store.accounts.count > 1 ? "\(box.displayName) · \(store.name(of: account))" : box.displayName, Self.symbol(for: box.role), on: id == current,
                        MailSelection(scope: .folder, account: f.account, mailbox: f.mailbox))
        }
        if !favourites.isEmpty { groups.append(UIMenu(title: String(localized: "Избранное"), options: .displayInline, children: favourites)) }
        // An account opens a second menu with its own folders. A folder already ticked above is not ticked twice.
        let accounts: [UIMenuElement] = store.accounts.map { account in
            let folders = store.folders(of: account.id).map { box in
                item(box.unread > 0 ? "\(box.displayName) · \(box.unread)" : box.displayName, Self.symbol(for: box.role),
                     on: ticked && current == nil && own.scope == .folder && account.id == own.account && box.name == own.mailbox,
                     MailSelection(scope: .folder, account: account.id, mailbox: box.name))
            }
            return UIMenu(title: store.name(of: account), image: UIImage(systemName: "person.crop.circle"), children: folders)
        }
        if !accounts.isEmpty { groups.append(UIMenu(title: String(localized: "Ящики"), options: .displayInline, children: accounts)) }
        groups.append(UIMenu(title: "", options: .displayInline, children: [
            UIAction(title: String(localized: "Новое письмо"), image: UIImage(systemName: "square.and.pencil")) { [store] _ in
                MainActor.assumeIsolated { store.compose() }
            },
        ]))
        return groups
    }

    /// The bottom of every menu: what the bar shows. The order is dragged in the settings.
    private func barSettings() -> UIMenuElement {
        let defaults = UserDefaults.standard
        let order = TabBarLayout.order(defaults.string(forKey: TabBarLayout.orderKey) ?? "")
        let hidden = TabBarLayout.hidden(defaults.string(forKey: TabBarLayout.hiddenKey) ?? "")
        let detached = defaults.object(forKey: TabBarLayout.detachedKey) as? Bool ?? true

        // Search is offered twice, as a tab and as the round button, and the
        // two exclude each other: one `search` slot cannot be both.
        let searchOn = !hidden.contains("search")
        let asButton = searchOn && detached
        let asTab = searchOn && !detached

        func setHidden(_ name: String, _ on: Bool) { TabBarLayout.set(name, shown: !on) }
        func entry(_ title: String, _ symbol: String, on: Bool, _ run: @escaping () -> Void) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: symbol), state: on ? .on : .off) { _ in run() }
        }
        func section(_ name: String) -> UIAction {
            let on = !hidden.contains(name)
            let item = entry(TabBarLayout.title[name] ?? name, TabBarLayout.symbol[name] ?? "circle", on: on) { setHidden(name, on) }
            // The last section cannot be turned off.
            if on && !TabBarLayout.canHide(name, in: hidden) { item.attributes = [.disabled] }
            return item
        }
        let show: [UIMenuElement] = order.filter { $0 != "search" }.map(section) + [
            entry(String(localized: "Поиск — вкладка"), "magnifyingglass", on: asTab) {
                if asTab { setHidden("search", true) } else {
                    defaults.set(false, forKey: TabBarLayout.detachedKey)
                    setHidden("search", false)
                }
            },
            entry(String(localized: "Поиск — круглая кнопка"), "magnifyingglass.circle", on: asButton) {
                if asButton { setHidden("search", true) } else {
                    defaults.set(true, forKey: TabBarLayout.detachedKey)
                    setHidden("search", false)
                }
            },
        ]
        let children: [UIMenuElement] = [
            UIMenu(title: String(localized: "Показывать на панели"),
                   image: UIImage(systemName: "rectangle.bottomthird.inset.filled"),
                   children: show),
            UIAction(title: String(localized: "Порядок разделов"), image: UIImage(systemName: "arrow.up.arrow.down")) { [store] _ in
                MainActor.assumeIsolated { store.openSettings(.sections) }
            },
        ]

        return UIMenu(title: "", options: .displayInline, children: children)
    }

    private static func symbol(for role: MailboxRole) -> String {
        switch role {
        case .inbox: "tray"
        case .sent: "paperplane"
        case .drafts: "doc"
        case .trash: "trash"
        case .junk: "xmark.bin"
        case .archive: "archivebox"
        case .other: "folder"
        }
    }

    // MARK: Finding the buttons

    /// SwiftUI's bar keeps its buttons in private views; the ones named
    /// `TabButton`, grouped by parent, are the tabs.
    private static func slots(in bar: UITabBar) -> [Slot] {
        var groups: [ObjectIdentifier: [UIView]] = [:]
        var order: [ObjectIdentifier] = []
        var queue: [UIView] = bar.subviews
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if String(describing: type(of: view)).contains("TabButton"), !view.isHidden,
               view.alpha > 0, let parent = view.superview {
                let key = ObjectIdentifier(parent)
                if groups[key] == nil { order.append(key) }
                groups[key, default: []].append(view)
                continue
            }
            queue.append(contentsOf: view.subviews)
        }
        let best = order.max(by: { (groups[$0]?.count ?? 0) < (groups[$1]?.count ?? 0) })
        return (best.flatMap { groups[$0] } ?? [])
            .map { Slot(frame: $0.convert($0.bounds, to: bar), title: label(in: $0)) }
            .sorted { $0.frame.midX < $1.frame.midX }
    }

    private static func label(in button: UIView) -> String? {
        var queue: [UIView] = button.subviews
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if let l = view as? UILabel, let text = l.text, !text.isEmpty { return text }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }
}

private final class AnchorButton: UIButton {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
}

extension View {
    func tabBarLongPressMenu(store: MailStore) -> some View { modifier(TabBarLongPressMenu(store: store)) }
}
#endif
