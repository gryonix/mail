import CryptoKit
import Foundation

/// Notes. A copy has an id made of the original's, so that it is one and the same on every device, and the lists of all
/// notes know it by that and leave it out: it stands only among the notes of its own account.
struct NotesCopyWork: CopyWork {
    let rest = 0.0
    private var store: NotesStore { .shared }

    var sources: [CopyPlace] {
        [CopyPlace.own(.notes)] + MailStore.shared.allAccounts.filter(NotesMail.can).map { CopyPlace.mailbox($0) }
    }

    var targets: [CopyPlace] {
        [CopyPlace.own(.notes)] + MailStore.shared.allAccounts.map { a in
            CopyPlace.mailbox(a, never: NotesMail.can(a) ? nil : String(localized: "Exchange и Outlook не принимают заметки."))
        }
    }

    func open(_ account: String) async -> String? {
        await store.load()
        return account == CopyPlace.own ? nil : await NotesMail.shared.reach(account)
    }

    func close(_ account: String) { NotesMail.shared.release(account) }

    func copy(from: String, to: String, box: AccountCopy.Box, all: Bool, step: (AccountCopy.Box) -> Bool) async throws {
        await store.load()
        let key = from + "|notes"
        var box = box, part = box.parts[key] ?? .init()
        let account = from == CopyPlace.own ? nil : from, target = to == CopyPlace.own ? nil : to
        let originals = store.notes.values.filter { $0.account == account && $0.deleted == nil && !$0.gone && !$0.isEmpty && !$0.isCopy }.sorted { $0.created < $1.created }
        part.missed = [:]
        for n in originals {
            let print = "\(Int((n.changed.timeIntervalSince1970 * 1000).rounded()))", id = Self.id(n.id, in: to)
            if n.isLocked {
                part.missed[n.id] = .init(title: n.title, why: String(localized: "Заметка под замком."), print: print)
                continue
            }
            let there = store.notes[id].flatMap { $0.gone || $0.deleted != nil ? nil : $0 }
            if let mark = part.marks[n.id], !all, mark.print == print || there == nil {
                part.marks[n.id] = .init(print: print, href: id)
                continue
            }
            if there?.lines != n.lines {
                var copy = n
                (copy.id, copy.account, copy.pinned, copy.deleted, copy.marks) = (id, target, false, nil, store.notes[id]?.marks)
                copy.folder = target.map(NoteFolder.mail) ?? folder(of: from)
                copy.touch(by: DeviceSync.shared.mine)
                store.add(copy)
            }
            part.marks[n.id] = .init(print: print, href: id)
        }
        part.place = to
        (part.there, part.total) = (originals.count { part.marks[$0.id] != nil }, originals.count)
        box.parts[key] = part
        box.whole = true
        _ = step(box)
    }

    func done() async {}

    /// In the app's own space the notes of a mailbox lie in a folder of its name.
    private func folder(of account: String) -> String {
        let id = Self.id(account, in: CopyPlace.own)
        if store.folder(id) == nil {
            var f = NoteFolder(name: MailStore.shared.allAccounts.first { $0.id == account }.map(MailStore.shared.name(of:)) ?? String(localized: "Заметки"))
            f.id = id
            store.add(f)
        }
        return id
    }

    private static func id(_ original: String, in place: String) -> String {
        // The account's address, not its id: that one is another on every device.
        let address = MailStore.shared.allAccounts.first { $0.id == place }?.email.lowercased() ?? place
        let h = SHA256.hash(data: Data((address + "|" + original).utf8)).prefix(12).map { String(format: "%02X", $0) }.joined()
        func cut(_ a: Int, _ n: Int) -> Substring { h.dropFirst(a).prefix(n) }
        return Note.copyMark + "\(cut(0, 4))-\(cut(4, 4))-\(cut(8, 4))-\(cut(12, 12))"
    }
}

extension Note {
    /// No id made by chance begins so.
    static let copyMark = "C0B7C0B7-"
    var isCopy: Bool { id.hasPrefix(Self.copyMark) }
}
