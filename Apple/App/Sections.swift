import SwiftUI

/// Which sections the app has and in what order: the iPhone's and iPad's tabs, the Mac's switch.
enum TabBarLayout {
    static let orderKey = "tabOrder"
    static let hiddenKey = "tabHidden"
    static let detachedKey = "detachedSearch"
    /// "inbox" is the iPhone's Mail tab, the list of letters; "mail" the mailboxes with their folders. The iPad and
    /// the Mac have both beside each other, in one section.
    static let all = (hasInbox ? ["day", "inbox"] : ["day"]) + ["mail", "calendar", "reminders", "notes", "contacts"] + (hasSettings ? ["settings"] : []) + ["search"]
    /// The Mac has its settings in a window of their own (⌘,), as every app there.
    #if os(iOS)
    static let hasSettings = true
    static let hasInbox = MainActor.assumeIsolated { UIDevice.current.userInterfaceIdiom == .phone }
    #else
    static let hasSettings = false
    static let hasInbox = false
    #endif

    /// Up to 2026-12-25 the mailboxes had a tab of their own. Mail is that tab now, at its place, and it is
    /// hidden only where both were.
    static func moveOld() {
        let d = UserDefaults.standard
        if let raw = d.string(forKey: orderKey), raw.contains("boxes") {
            d.set(raw.split(separator: ",").filter { $0 != "mail" }.map { $0 == "boxes" ? "mail" : String($0) }.joined(separator: ","), forKey: orderKey)
        }
        if !d.bool(forKey: "mailboxesTabMoved") {
            d.set(true, forKey: "mailboxesTabMoved")
            if let raw = d.string(forKey: hiddenKey), !raw.isEmpty {
                let old = raw.split(separator: ",").map(String.init)
                d.set(old.filter { $0 != "boxes" && ($0 != "mail" || old.contains("boxes")) }.joined(separator: ","), forKey: hiddenKey)
            }
        }
    }

    /// Whether the bar has this tab.
    static func shows(_ name: String) -> Bool { !hidden(UserDefaults.standard.string(forKey: hiddenKey) ?? "").contains(name) }

    static func order(_ raw: String) -> [String] {
        var seen: [String] = []
        for name in raw.split(separator: ",").map(String.init) where all.contains(name) && !seen.contains(name) {
            seen.append(name)
        }
        // A tab added later goes in after the one before it in `all`, not at the end
        // (Reminders comes right after Calendar in an order saved before it existed).
        for (i, name) in all.enumerated() where !seen.contains(name) {
            if i == 0 { seen.insert(name, at: 0) } else if let after = seen.firstIndex(of: all[i - 1]) { seen.insert(name, at: after + 1) } else { seen.append(name) }
        }
        return seen
    }

    static func hidden(_ raw: String) -> Set<String> {
        var out = Set(raw.split(separator: ",").map(String.init).filter(all.contains))
        // Whoever wrote it: without a single section there is no app.
        if out.isSuperset(of: sections) { out.remove("mail") }
        // It is the only way to them.
        out.remove("settings")
        return out
    }

    /// All but the search and the settings, which alone are nothing to live in.
    static let sections = all.filter { $0 != "search" && $0 != "settings" }

    /// The last section that is shown stays.
    static func canHide(_ name: String, in hidden: Set<String>) -> Bool {
        name != "settings" && (!sections.contains(name) || !hidden.union([name]).isSuperset(of: sections))
    }

    static func set(_ name: String, shown: Bool) {
        var now = hidden(UserDefaults.standard.string(forKey: hiddenKey) ?? "")
        if shown { now.remove(name) } else if canHide(name, in: now) { now.insert(name) } else { return }
        UserDefaults.standard.set(now.sorted().joined(separator: ","), forKey: hiddenKey)
    }

    static var title: [String: String] {
        ["day": String(localized: "Мой день"), "inbox": String(localized: "Почта"), "mail": hasInbox ? String(localized: "Ящики") : String(localized: "Почта"), "calendar": String(localized: "Календарь"), "reminders": String(localized: "Напоминания"), "notes": String(localized: "Заметки"), "contacts": String(localized: "Контакты"), "settings": String(localized: "Настройки"), "search": String(localized: "Поиск")]
    }
    static var symbol: [String: String] = [
        "day": "sun.max", "inbox": "tray.full", "mail": hasInbox ? "folder" : "tray.full", "calendar": "calendar", "reminders": "checklist", "notes": "note.text", "contacts": "person.crop.circle", "settings": "gearshape", "search": "magnifyingglass",
    ]
}

/// The sections with their switches and their order, as in gryonixNexus.
struct SectionsList: View {
    @AppStorage(TabBarLayout.orderKey) private var orderRaw = ""
    @AppStorage(TabBarLayout.hiddenKey) private var hiddenRaw = ""
    @AppStorage(TabBarLayout.detachedKey) private var detachedSearch = true

    private var hidden: Set<String> { TabBarLayout.hidden(hiddenRaw) }

    private var names: [String] {
        #if os(iOS)
        // The round button always stands at the end.
        TabBarLayout.order(orderRaw).filter { !(detachedSearch && $0 == "search") }
        #else
        TabBarLayout.order(orderRaw).filter { $0 != "search" }
        #endif
    }

    var body: some View {
        Section {
            ForEach(names, id: \.self) { row($0) }
                .onMove { from, to in
                    var next = names
                    next.move(fromOffsets: from, toOffset: to)
                    save(next)
                }
        } header: {
            #if os(macOS)
            Text("Разделы")
            #endif
        } footer: {
            Text("Один раздел остаётся всегда.")
        }
        #if os(iOS)
        Section {
            Toggle(isOn: $detachedSearch) { Label("Поиск — круглая кнопка", systemImage: "magnifyingglass.circle") }
        }
        #endif
    }

    private func row(_ name: String) -> some View {
        HStack(spacing: 12) {
            Toggle(isOn: Binding(get: { !hidden.contains(name) }, set: { on in
                Haptics.play(.selection)
                Motion.run(Motion.smooth) { TabBarLayout.set(name, shown: on) }
            })) {
                Label(TabBarLayout.title[name] ?? name, systemImage: TabBarLayout.symbol[name] ?? "circle")
            }
            .disabled(!hidden.contains(name) && !TabBarLayout.canHide(name, in: hidden))
            #if os(macOS)
            HStack(spacing: 4) {
                arrow(name, by: -1, "Выше", "chevron.up")
                arrow(name, by: 1, "Ниже", "chevron.down")
            }
            .buttonStyle(.borderless)
            .fixedSize()
            #endif
        }
    }

    #if os(macOS)
    private func arrow(_ name: String, by step: Int, _ title: LocalizedStringKey, _ symbol: String) -> some View {
        let at = names.firstIndex(of: name) ?? 0
        return Button {
            var next = names
            next.swapAt(at, at + step)
            Motion.run(Motion.smooth) { save(next) }
        } label: { Label(title, systemImage: symbol).labelStyle(.iconOnly) }
            .disabled(!names.indices.contains(at + step))
    }
    #endif

    private func save(_ next: [String]) {
        orderRaw = (next + (next.contains("search") ? [] : ["search"])).joined(separator: ",")
    }
}
