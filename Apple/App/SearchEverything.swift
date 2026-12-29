import SwiftUI

/// What the search over the whole app finds, for the phone's search screen and the Mac's search panel.
enum SearchEverything {
    enum Kind: String, CaseIterable, Hashable {
        case everything, mail, events, reminders, notes, contacts, folders

        var title: LocalizedStringKey {
            switch self {
            case .everything: "Всё"
            case .mail: "Письма"
            case .events: "События"
            case .reminders: "Напоминания"
            case .notes: "Заметки"
            case .contacts: "Контакты"
            case .folders: "Папки"
            }
        }
    }

    struct Folder: Identifiable, Hashable {
        let id: String
        let title: String
        let subtitle: String
        let symbol: String
        let unread: Int
        let account: String
        let mailbox: String
    }

    struct Person: Identifiable, Hashable {
        let id: String   // the address
        let name: String
    }

    static func letters(_ text: String, engine: MailEngine) async -> [MessageHeader] {
        await Task.detached(priority: .userInitiated) {
            (try? engine.searchScoped(accountId: nil, mailbox: nil, query: text, limit: 100)) ?? []
        }.value
    }

    /// A single letter would match half of the mailbox.
    static func asksServer(_ text: String) -> Bool { text.count { $0.isLetter || $0.isNumber } >= 2 }

    /// The letters the mail servers find for the same words, each mailbox's as soon as it answers. They
    /// know every letter there and every word in it.
    static func onServers(_ text: String, accounts: [String], folder: String? = nil, engine: MailEngine) -> AsyncStream<[MessageHeader]> {
        AsyncStream { out in
            let work = Task {
                await withTaskGroup(of: [MessageHeader].self) { group in
                    for id in accounts {
                        group.addTask {
                            do { return try await engine.searchServer(accountId: id, mailbox: folder, query: text, limit: 100) } catch {
                                DebugLog.write("server search: \(error)")
                                return []
                            }
                        }
                    }
                    for await found in group where !found.isEmpty { out.yield(found) }
                }
                out.finish()
            }
            out.onTermination = { _ in work.cancel() }
        }
    }

    /// Both, the newest first; a letter found twice, or in two folders of a mailbox, once.
    static func merged(_ a: [MessageHeader], _ b: [MessageHeader]) -> [MessageHeader] {
        var places = Set(a.map(\.key)), ids = Set(a.filter { !$0.messageId.isEmpty }.map { $0.accountId + $0.messageId })
        let new = b.filter { m in
            let first = places.insert(m.key).inserted
            return (m.messageId.isEmpty || ids.insert(m.accountId + m.messageId).inserted) && first
        }
        return new.isEmpty ? a : (a + new).sorted { $0.dateUnix > $1.dateUnix }
    }

    @MainActor static func events(_ text: String) async -> [CalEvent] {
        await CalendarStore.shared.prepare()
        return await CalendarStore.shared.search(text).filter { !$0.isReminder }
    }

    /// The people who wrote the letters found, the newest first.
    static func people(in letters: [MessageHeader]) -> [Person] {
        var seen = Set<String>()
        var out: [Person] = []
        for m in letters where !m.fromAddr.isEmpty && seen.insert(m.fromAddr.lowercased()).inserted {
            out.append(Person(id: m.fromAddr, name: m.fromName.isEmpty ? m.fromAddr : m.fromName))
            if out.count == 4 { break }
        }
        return out
    }

    /// Reminders whose title, notes or tags have the words; those still to do first.
    @MainActor static func notes(_ text: String) -> [Note] { NotesStore.shared.search(text) }

    @MainActor static func contacts(_ text: String) -> [PersonItem] { PeopleStore.shared.list(.all, words: text) }

    @MainActor static func reminders(_ text: String) -> [Reminder] {
        RemindersStore.shared.items.filter {
            $0.title.localizedCaseInsensitiveContains(text) || $0.notes.localizedCaseInsensitiveContains(text)
                || $0.tags.contains { $0.localizedCaseInsensitiveContains(text) }
        }
        .sorted { a, b in a.completed != b.completed ? !a.completed : (a.due ?? .distantFuture) < (b.due ?? .distantFuture) }
    }

    /// Folders and mailboxes whose name has what was typed.
    @MainActor static func folders(_ text: String, store: MailStore) -> [Folder] {
        var out: [Folder] = []
        for account in store.accounts {
            let name = store.name(of: account)
            let boxes = (try? store.engine.cachedMailboxes(accountId: account.id)) ?? []
            if name.localizedStandardContains(text) || account.email.localizedStandardContains(text),
               let inbox = boxes.first(where: { $0.role == .inbox }) {
                out.append(Folder(id: "a|" + account.id, title: name, subtitle: account.email, symbol: "tray.full",
                                  unread: Int(inbox.unread), account: account.id, mailbox: inbox.name))
            }
            for box in boxes where box.displayName.localizedStandardContains(text) {
                out.append(Folder(id: account.id + "|" + box.name, title: box.displayName, subtitle: name,
                                  symbol: box.role == .inbox ? "tray" : "folder", unread: Int(box.unread),
                                  account: account.id, mailbox: box.name))
            }
        }
        return out
    }
}

/// Under the letters found on the device while the mail servers are still looking.
struct ServerSearchRow: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Поиск на почтовом сервере…").font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .listRowSeparator(.hidden)
        .accessibilityIdentifier("server-search")
    }
}
