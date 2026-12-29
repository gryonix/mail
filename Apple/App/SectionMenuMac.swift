#if os(macOS)
import AppKit

/// The menu of a section under the right button, over the bar of the sections: what holding a tab opens on the iPhone
/// (`TabBarMenuPresenter`).
@MainActor
enum SectionMenuMac {
    private final class Item: NSMenuItem {
        private var run: () -> Void = {}
        convenience init(_ title: String, _ symbol: String, on: Bool = false, _ run: @escaping () -> Void) {
            self.init(title: title, action: #selector(go), keyEquivalent: "")
            self.run = run
            target = self
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            state = on ? .on : .off
        }
        @objc private func go() { run() }
    }

    static func menu(for section: String) -> NSMenu {
        let menu = NSMenu(), store = MailStore.shared
        menu.autoenablesItems = false
        for (n, group) in groups(section, store).filter({ !$0.isEmpty }).enumerated() {
            if n > 0 { menu.addItem(.separator()) }
            group.forEach(menu.addItem)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        // What the bar shows, as in the iPhone's menu.
        let hidden = TabBarLayout.hidden(UserDefaults.standard.string(forKey: TabBarLayout.hiddenKey) ?? ""), show = NSMenu()
        show.autoenablesItems = false
        for name in TabBarLayout.order(UserDefaults.standard.string(forKey: TabBarLayout.orderKey) ?? "") where name != "search" {
            let on = !hidden.contains(name)
            let item = Item(TabBarLayout.title[name] ?? name, TabBarLayout.symbol[name] ?? "circle", on: on) { TabBarLayout.set(name, shown: !on) }
            item.isEnabled = !on || TabBarLayout.canHide(name, in: hidden)
            show.addItem(item)
        }
        let bar = NSMenuItem(title: String(localized: "Показывать на панели"), action: nil, keyEquivalent: "")
        bar.image = NSImage(systemSymbolName: "rectangle.topthird.inset.filled", accessibilityDescription: nil)
        bar.submenu = show
        menu.addItem(bar)
        menu.addItem(Item(String(localized: "Порядок разделов"), "arrow.up.arrow.down") { store.openSettings(.sections) })
        return menu
    }

    private static func groups(_ section: String, _ store: MailStore) -> [[NSMenuItem]] {
        func new(_ what: QuickNew, _ title: String, _ symbol: String) -> NSMenuItem { Item(title, symbol) { Task { await store.quickNew(what) } } }
        let letter = Item(String(localized: "Новое письмо"), "square.and.pencil") { store.compose() }
        let event = new(.event, String(localized: "Новое событие"), "calendar.badge.plus"), reminder = new(.reminder, String(localized: "Новое напоминание"), "checklist")
        switch section {
        case "day":
            return [[letter, event, reminder],
                    [Item(String(localized: "Предстоящее"), "calendar.day.timeline.right") { DayBrief.open(.upcoming) }, Item(String(localized: "Посылки"), "shippingbox") { DayBrief.open(.parcels) }]]
        case "mail":
            let boxes = store.accounts.map { account in
                let item = NSMenuItem(title: store.name(of: account), action: nil, keyEquivalent: ""), folders = NSMenu()
                item.image = NSImage(systemSymbolName: "person.crop.circle", accessibilityDescription: nil)
                for box in store.folders(of: account.id) {
                    folders.addItem(Item(box.unread > 0 ? "\(box.displayName) · \(box.unread)" : box.displayName, symbol(box.role)) {
                        store.show(MailSelection(scope: .folder, account: account.id, mailbox: box.name))
                        store.requestedTab = "mail"
                    })
                }
                item.submenu = folders
                return item
            }
            return [[letter], boxes, [Item(String(localized: "Добавить ящик"), "plus") { store.isAddingAccount = true }]]
        case "calendar":
            return [[event], [Item(String(localized: "Сегодня"), "calendar.circle") {
                store.requestedTab = "calendar"
                Task {
                    // The section may be opened for the first time.
                    try? await Task.sleep(for: .milliseconds(300))
                    NotificationCenter.default.post(name: .gmCalendarCommand, object: CalendarCommand.today.rawValue)
                }
            }]]
        case "reminders":
            func go(_ wish: RemindersStore.Wish) { store.requestedTab = "reminders"; RemindersStore.shared.wish = wish }
            return [[reminder, Item(String(localized: "Новый список"), "text.badge.plus") { go(.newList) }],
                    RemindersStore.shared.visibleSmart.prefix(4).map { smart in Item(smart.title, smart.symbol) { go(.show(smart)) } }]
        case "notes":
            func go(_ wish: NotesStore.Wish) { store.requestedTab = "notes"; NotesStore.shared.wish = wish }
            return [[Item(String(localized: "Новая заметка"), "square.and.pencil") { store.requestedTab = "notes"; NotesStore.shared.wantsNew = true }, Item(String(localized: "Новая папка"), "folder.badge.plus") { go(.newFolder) }],
                    [Item(String(localized: "Все заметки"), "tray.full") { go(.show(.all)) }, Item(String(localized: "Импортировать заметки"), "square.and.arrow.down") { go(.importFiles) }]]
        case "contacts":
            return [[Item(String(localized: "Новый контакт"), "person.crop.circle.badge.plus") { store.requestedTab = "contacts"; PeopleStore.shared.wantsNew = true }]]
        default: return []
        }
    }

    private static func symbol(_ role: MailboxRole) -> String {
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
}
#endif
