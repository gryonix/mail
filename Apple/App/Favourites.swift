import SwiftUI

/// The "Favourites" of the Mailboxes screen: which entries are there and in
/// what order. An entry is a built-in view over every mailbox
/// (`scope:allInboxes`, …) or one folder of one mailbox (`folder:<mailbox>␟<folder>`).
/// The choice is kept as a JSON list; empty means the four built-in ones.
enum Favourites {
    static let key = "favouriteItems"
    static let builtIn = ["scope:allInboxes", "scope:myDay", "scope:needsAnswer", "scope:upcoming", "scope:parcels", "scope:vip", "scope:flagged", "scope:files", "scope:allDrafts", "scope:allSent", "scope:allTrash"]
    /// Everything the screen can show as a ready-made view, in the order the editor offers it.
    static let catalogue = [
        "scope:allInboxes", "scope:myDay", "scope:needsAnswer", "scope:upcoming", "scope:parcels", "scope:vip", "scope:flagged", "scope:files", "scope:unread", "scope:toOrCc", "scope:attachments",
        "scope:remind", "scope:followUp", "scope:today", "scope:allDrafts", "scope:allSent", "scope:allTrash",
    ]
    /// The editor's whole list, ticked or not, in the order the person left it.
    static let orderKey = "favouriteOrder"

    static func fullOrder(enabled: [String], saved: String) -> [String] {
        let savedIDs = (try? JSONDecoder().decode([String].self, from: Data(saved.utf8))) ?? []
        var out: [String] = []
        for id in savedIDs where (catalogue.contains(id) || enabled.contains(id)) && !out.contains(id) { out.append(id) }
        for id in enabled where !out.contains(id) { out.append(id) }
        for id in catalogue where !out.contains(id) { out.append(id) }
        return out
    }

    /// A list the person saved before the bin, VIP, the files and "Waiting for Your Answer" were Favourites gets each once, at its usual place;
    /// after that the person's own choice (including taking it out again) stands.
    static func addNewOnce() {
        for (flag, id, before) in [("favouriteTrashAdded", "scope:allTrash", nil), ("favouriteVIPAdded", "scope:vip", "scope:allInboxes"),
                                   ("favouriteFilesAdded", "scope:files", "scope:flagged"), ("favouriteNeedsAnswerAdded", "scope:needsAnswer", "scope:allInboxes"),
                                   ("favouriteUpcomingAdded", "scope:upcoming", "scope:needsAnswer"),
                                   ("favouriteMyDayAdded", "scope:myDay", "scope:allInboxes"), ("favouriteParcelsAdded", "scope:parcels", "scope:upcoming")] as [(String, String, String?)] {
            guard !UserDefaults.standard.bool(forKey: flag) else { continue }
            UserDefaults.standard.set(true, forKey: flag)
            let raw = UserDefaults.standard.string(forKey: key) ?? ""
            guard !raw.isEmpty, var list = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)), !list.contains(id) else { continue }
            list.insert(id, at: before.map { b in list.firstIndex(of: b).map { $0 + 1 } ?? 0 } ?? list.count)
            UserDefaults.standard.set(Self.raw(list), forKey: key)
        }
    }

    static func ids(_ raw: String) -> [String] {
        guard !raw.isEmpty, let list = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)) else { return builtIn }
        return list
    }

    /// What the screens list: the person's choice, and the letters put off while there are any, so that they
    /// can be found again.
    @MainActor static func shown(_ raw: String) -> [String] {
        let list = ids(raw).filter { !hasTab($0) }, later = "scope:remind"
        guard MailStore.shared.snoozedCount > 0, !list.contains(later) else { return list }
        let at = list.firstIndex(of: "scope:allInboxes").map { $0 + 1 } ?? 0
        return Array(list[..<at]) + [later] + Array(list[at...])
    }

    /// "My Day" is not listed where it has a tab of its own.
    static func hasTab(_ id: String) -> Bool {
        #if os(iOS)
        id == "scope:myDay" && TabBarLayout.shows("day")
        #else
        false
        #endif
    }

    static func raw(_ ids: [String]) -> String {
        String(data: (try? JSONEncoder().encode(ids)) ?? Data("[]".utf8), encoding: .utf8) ?? ""
    }

    static func folderID(_ account: String, _ mailbox: String) -> String { "folder:" + account + "\u{1F}" + mailbox }

    /// `(account, folder)` of a `folder:` entry.
    static func folder(_ id: String) -> (account: String, mailbox: String)? {
        guard id.hasPrefix("folder:") else { return nil }
        let parts = String(id.dropFirst(7)).components(separatedBy: "\u{1F}")
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }

    static func scope(_ id: String) -> ListScope? {
        id.hasPrefix("scope:") ? ListScope(rawValue: String(id.dropFirst(6))) : nil
    }

    static func title(of scope: ListScope) -> String {
        switch scope {
        case .allInboxes: String(localized: "Все входящие")
        case .flagged: String(localized: "Помеченные")
        case .vip: String(localized: "VIP")
        case .allDrafts: String(localized: "Все черновики")
        case .allSent: String(localized: "Все отправленные")
        case .allTrash: String(localized: "Вся корзина")
        case .unread: String(localized: "Непрочитанные")
        case .toOrCc: String(localized: "Мне или в копии")
        case .attachments: String(localized: "С вложениями")
        case .today: String(localized: "Сегодня")
        case .remind: String(localized: "Отложенные")
        case .followUp: String(localized: "Без ответа")
        case .needsAnswer: String(localized: "Ждут вашего ответа")
        case .files: String(localized: "Файлы")
        case .upcoming: String(localized: "Предстоящее")
        case .myDay: String(localized: "Мой день")
        case .parcels: String(localized: "Посылки")
        case .folder: ""
        }
    }

    static func symbol(of scope: ListScope) -> String {
        switch scope {
        case .allInboxes: "tray.2"
        case .flagged: "flag"
        case .vip: "star"
        case .allDrafts: "doc"
        case .allSent: "paperplane"
        case .allTrash: "trash"
        case .unread: "envelope.badge"
        case .toOrCc: "at"
        case .attachments: "paperclip"
        case .today: "calendar"
        case .remind: "clock"
        case .followUp: "arrowshape.turn.up.left.circle"
        case .needsAnswer: "bubble.left.and.exclamationmark.bubble.right"
        case .files: "doc.on.doc"
        case .upcoming: "ticket"
        case .myDay: "sun.max"
        case .parcels: "shippingbox"
        case .folder: "folder"
        }
    }
}

/// The Mailboxes screen's "Edit": every ready-made view with a round tick (shown
/// on the screen or not) and a handle to drag it up or down, then the mailboxes
/// themselves with a handle each.
struct FavouritesEditor: View {
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage(Favourites.key) private var raw = ""
    @AppStorage(Favourites.orderKey) private var orderRaw = ""

    private var enabled: [String] { Favourites.ids(raw) }

    /// Ticked or not, in the person's order; a folder that is gone is not listed.
    private var all: [String] {
        Favourites.fullOrder(enabled: enabled, saved: orderRaw).filter { label($0) != nil }
    }

    private func label(_ id: String) -> (title: String, symbol: String)? {
        if let scope = Favourites.scope(id) { return (Favourites.title(of: scope), Favourites.symbol(of: scope)) }
        guard let f = Favourites.folder(id),
              let account = store.accounts.first(where: { $0.id == f.account }),
              let box = store.folders(of: account.id).first(where: { $0.name == f.mailbox }) else { return nil }
        return (store.accounts.count > 1 ? "\(box.displayName) · \(store.name(of: account))" : box.displayName, "folder")
    }

    private func commit(_ list: [String], on: Set<String>) {
        orderRaw = Favourites.raw(list)
        raw = Favourites.raw(list.filter { on.contains($0) })
    }

    private func toggle(_ id: String) {
        var on = Set(enabled)
        var list = all
        if on.contains(id) {
            on.remove(id)
            // A folder that is switched off is simply gone; "Добавить папку…" brings it back.
            if Favourites.folder(id) != nil { list.removeAll { $0 == id } }
        } else {
            on.insert(id)
        }
        Haptics.play(.selection)
        Motion.run(Motion.smooth) { commit(list, on: on) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(all, id: \.self) { id in
                        if !Favourites.hasTab(id), let item = label(id) {
                            let on = enabled.contains(id)
                            Button { toggle(id) } label: {
                                HStack(spacing: 14) {
                                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                        .font(.title2)
                                        .foregroundStyle(on ? Color.accentColor : Color.secondary)
                                    Image(systemName: item.symbol)
                                        .font(.title3)
                                        .foregroundStyle(.tint)
                                        .frame(width: 30)
                                    Text(item.title)
                                        .foregroundStyle(.primary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }
                    .onMove { from, to in
                        var list = all
                        list.move(fromOffsets: from, toOffset: to)
                        Haptics.play(.selection)
                        commit(list, on: Set(enabled))
                    }
                    NavigationLink {
                        FolderPicker(onPick: { id in
                            var list = all
                            if !list.contains(id) { list.append(id) }
                            commit(list, on: Set(enabled).union([id]))
                        })
                    } label: {
                        Label("Добавить папку…", systemImage: "plus.circle")
                            .foregroundStyle(.tint)
                    }
                } header: {
                    Text("Избранное")
                }

                if store.accounts.count > 1 {
                    Section("Ящики") {
                        ForEach(store.accounts, id: \.id) { account in
                            Label {
                                Text(store.name(of: account))
                            } icon: {
                                Image(systemName: "tray.2").foregroundStyle(.tint)
                            }
                        }
                        .onMove { from, to in
                            Haptics.play(.selection)
                            store.moveAccounts(from: from, to: to)
                        }
                    }
                }

                Section {
                    Button("Вернуть как было", role: .destructive) { raw = ""; orderRaw = "" }
                }
            }
            #if os(iOS)
            .environment(\.editMode, .constant(.active))
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationTitle("Избранное")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
            .onAppear {
                for account in store.accounts where account.id != store.selectedAccountID {
                    Task { await store.refreshFolders(of: account.id) }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #endif
    }
}

/// Every folder of every mailbox that is not in the favourites yet: one tap puts it there.
private struct FolderPicker: View {
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage(Favourites.key) private var raw = ""
    let onPick: (String) -> Void

    var body: some View {
        List {
            ForEach(store.accounts, id: \.id) { account in
                let taken = Set(Favourites.ids(raw))
                let free = store.folders(of: account.id).filter { !taken.contains(Favourites.folderID(account.id, $0.name)) }
                if !free.isEmpty {
                    Section(store.name(of: account)) {
                        ForEach(free, id: \.name) { box in
                            Button {
                                Haptics.play(.selection)
                                onPick(Favourites.folderID(account.id, box.name))
                                dismiss()
                            } label: {
                                Label(box.displayName, systemImage: "folder").foregroundStyle(.primary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Добавить папку…")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

extension MailStore {
    /// The one favourite that is the list now, if any: a chooser puts a tick on
    /// this one and on nothing else, even when a folder is a favourite twice.
    func currentFavourite(_ raw: String, of chosen: MailSelection? = nil) -> String? {
        let shown = chosen ?? selection
        return Favourites.ids(raw).first { id in
            if let s = Favourites.scope(id) { return shown.scope == s }
            if let f = Favourites.folder(id) {
                return shown.scope == .folder && shown.account == f.account && shown.mailbox == f.mailbox
            }
            return false
        }
    }
}
