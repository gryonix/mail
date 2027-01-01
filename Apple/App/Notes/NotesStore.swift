import Foundation
import Observation
import SwiftUI

/// The notes of the app. They live on the device, one file each, and in iCloud beside it (`NotesCloud`), so that a
/// note opens at once and without a network. Apple's own Notes lets no other app in; these are notes of our own.
@MainActor @Observable
final class NotesStore {
    static let shared = NotesStore()

    private(set) var notes: [String: Note] = [:]
    private(set) var folders: [NoteFolder] = []
    private(set) var loaded = false
    /// The head over the app's own folders. Never "iCloud" alone: a mailbox may be called so.
    var homeName: String { OwnPart.notes.name }
    /// Whether the app's own notes are shown, as those of a mailbox are. Off, they stay where they are, iCloud too.
    private(set) var ownOn = UserDefaults.standard.object(forKey: "ownNotesOn") as? Bool ?? true
    func setOwn(_ on: Bool) {
        guard on != ownOn else { return }
        UserDefaults.standard.set(on, forKey: "ownNotesOn")
        ownOn = on
    }
    /// A note asked for from outside: the search, a letter, a banner.
    var pendingOpen: String?
    /// The words of `pendingOpen` are to be written at once, with the keyboard up.
    var pendingWrite = false
    /// A new note was asked for: the menu bar, a long touch on the tab.
    var wantsNew = false
    /// What the menu of the tab asked for.
    enum Wish: Equatable { case newFolder, importFiles, show(NotePlace) }
    var wish: Wish?
    /// What is typed into the search field; on the Mac it belongs to the window.
    var query = ""
    /// The mailboxes whose notes are shown.
    var mailAccounts: [AccountConfig] { NotesMail.shared.accounts }

    enum Order: String, CaseIterable {
        case edited, created, title
        var name: LocalizedStringKey {
            switch self {
            case .edited: "Дата изменения"
            case .created: "Дата создания"
            case .title: "По названию"
            }
        }
    }

    /// For how long a deleted note can be brought back, as in Apple's Notes.
    static let keptDeleted = 30
    @ObservationIgnored private var saving: [String: Task<Void, Never>] = [:]
    @ObservationIgnored let disk = NoteDisk()

    private init() {}

    // MARK: Reading

    func load() async {
        guard !loaded else { return }
        let found = await disk.read()
        // Something may have been written while the files were read.
        notes = found.notes.merging(notes) { _, mine in mine }
        folders = found.folders.filter { f in !folders.contains { $0.id == f.id } } + folders
        for wrap in found.wraps { NotesLock.shared.arrived(wrap) }
        loaded = true
        await clearOut()
        NotesCloud.shared.start()
        await NotesMail.shared.syncAll()
    }

    private var here: [Note] {
        let boxes = Set(mailAccounts.map(\.id))
        return notes.values.filter { n in !n.gone && n.account.map(boxes.contains) ?? ownOn }
    }
    var alive: [Note] { here.filter { $0.deleted == nil } }
    /// Without the copies kept of them in other accounts: those stand in their own place only.
    private var originals: [Note] { alive.filter { !$0.isCopy } }
    var deleted: [Note] { here.filter { $0.deleted != nil }.sorted { $0.deleted! > $1.deleted! } }
    var shownFolders: [NoteFolder] { !ownOn ? [] : folders.filter { !$0.gone }.sorted { $0.order < $1.order } }

    /// `nil` is every note there is.
    func list(_ folder: String?, order: Order, turned: Bool = false) -> [Note] {
        let filter = folder.flatMap(self.folder)?.filter
        let here = folder == nil ? originals : filter.map { f in originals.filter { fits($0, f) } } ?? alive.filter { home(of: $0) == folder }
        let all = switch order {
        case .edited: here.sorted { $0.modified > $1.modified }
        case .created: here.sorted { $0.created > $1.created }
        case .title: here.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
        return turned ? all.reversed() : all
    }

    /// A note whose folder is not there (deleted on another device) is in the first one.
    func home(of note: Note) -> String {
        if let account = note.account { return NoteFolder.mail(account) }
        return note.folder == NoteFolder.first || folders.contains { $0.id == note.folder && !$0.gone } ? note.folder : NoteFolder.first
    }

    /// Asked for by every row and count: found once for each change of a note.
    func tags(of note: Note) -> [String] {
        if let known = tagsKnown[note.id], known.at == note.changed { return known.tags }
        let tags = NoteTags.all(in: note)
        tagsKnown[note.id] = (note.changed, tags)
        return tags
    }
    @ObservationIgnored private var tagsKnown: [String: (at: Date, tags: [String])] = [:]

    var allTags: [String] { Set(originals.flatMap(tags(of:))).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    func notes(_ tags: Set<String>, any: Bool, order: Order, turned: Bool = false) -> [Note] {
        list(nil, order: order, turned: turned).filter { n in
            let has = self.tags(of: n)
            return tags.isEmpty ? !has.isEmpty : any ? tags.contains(where: has.contains) : tags.allSatisfy(has.contains)
        }
    }

    func count(_ folder: String?) -> Int {
        if let filter = folder.flatMap(self.folder)?.filter { return originals.count { fits($0, filter) } }
        return folder == nil ? originals.count : alive.count { home(of: $0) == folder }
    }

    func folder(_ id: String) -> NoteFolder? { folders.first { $0.id == id && !$0.gone } }
    func fits(_ n: Note, _ filter: NoteFilter) -> Bool { filter.fits(n, tags: tags(of: n), home: home(of: n)) }
    /// The folders in this one; a folder whose parent is not there stands at the top.
    func children(_ of: String?) -> [NoteFolder] {
        shownFolders.filter { f in (f.parent.flatMap(folder)?.id) == of }
    }
    /// A folder and everything in it.
    func branch(_ id: String) -> [NoteFolder] { (folder(id).map { [$0] } ?? []) + children(id).flatMap { branch($0.id) } }

    func name(of folder: String?) -> String {
        guard let folder else { return String(localized: "Все заметки") }
        if let account = NoteFolder.account(folder) {
            return MailStore.shared.allAccounts.first { $0.id == account }.map(MailStore.shared.name(of:)) ?? String(localized: "Заметки")
        }
        return folders.first { $0.id == folder && !$0.gone }?.name ?? String(localized: "Заметки")
    }

    func search(_ text: String, in folder: String? = nil) -> [Note] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        return list(folder, order: .edited).filter { $0.has(words) }
    }

    // MARK: Writing

    @discardableResult
    func new(in folder: String? = nil, lines: [NoteLine]? = nil) -> Note {
        var lines = lines ?? [NoteLine(NoteLine.Kind(rawValue: UserDefaults.standard.string(forKey: "notesStart") ?? "") ?? .title)]
        var home = folder ?? defaultHome
        if let filter = folder.flatMap(self.folder)?.filter {
            // A smart folder holds nothing: the note lies elsewhere, with the tags that bring it here.
            home = filter.folders?.first ?? NoteFolder.first
            if let tags = filter.tags, !tags.isEmpty { lines += [NoteLine(), NoteLine(.body, (filter.anyTag == true ? [tags[0]] : tags).map { "#" + $0 }.joined(separator: " "))] }
        }
        // Nowhere else to go: the device's own notes are back.
        if NoteFolder.account(home) == nil { setOwn(true) }
        var note = Note(folder: home, lines: lines)
        note.paper = NotePaper(rawValue: UserDefaults.standard.string(forKey: "notesPaper") ?? "")
        note.account = NoteFolder.account(note.folder)
        notes[note.id] = note
        if !note.isEmpty { save(note.id) }
        return note
    }

    /// A note that comes from elsewhere, with dates of its own.
    func add(_ note: Note) {
        notes[note.id] = note
        save(note.id)
    }

    func add(_ folder: NoteFolder) {
        folders.append(folder)
        save(folder)
    }

    /// Until every note is on the disk: an action of Shortcuts may be the only reason why the app runs.
    func written() async {
        for task in Array(saving.values) { await task.value }
        // Those already on their way were asked for before this.
        await disk.settled()
    }

    /// The mailbox whose notes come first, when one was chosen in its settings.
    private var defaultHome: String {
        let id = UserDefaults.standard.string(forKey: "notesDefaultAccount") ?? ""
        if mailAccounts.contains(where: { $0.id == id }) { return NoteFolder.mail(id) }
        return ownOn ? NoteFolder.first : mailAccounts.first.map { NoteFolder.mail($0.id) } ?? NoteFolder.first
    }

    /// The words of a note, as they are being written.
    func write(_ id: String, _ lines: [NoteLine]) {
        guard var note = notes[id] else { return }
        var looked = false
        if note.isLocked {
            let old = NotesLock.shared.lines(of: note)
            guard NotesLock.shared.isOpen, old != lines, let sealed = NotesLock.shared.seal(lines, id) else { return }
            looked = old?.map(\.unfolded) == lines.map(\.unfolded)
            note.sealed = sealed
            note.sealedFiles = lines.compactMap(\.file)
            note.lines = NotesLock.shown(lines)
        } else {
            guard note.lines != lines else { return }
            // Folding a heading is looking, not writing.
            looked = note.lines.map(\.unfolded) == lines.map(\.unfolded)
            note.lines = lines
        }
        if !looked { note.modified = .now }
        note.touch(by: DeviceSync.shared.mine)
        notes[id] = note
        save(id, after: .milliseconds(700))
    }

    func change(_ ids: some Sequence<String>, _ edit: (inout Note) -> Void) {
        for id in ids {
            guard var note = notes[id] else { continue }
            edit(&note)
            note.touch(by: DeviceSync.shared.mine)
            notes[id] = note
            save(id)
        }
    }

    /// The words of a note, a locked one's too while it is open.
    func lines(of note: Note) -> [NoteLine] { NotesLock.shared.lines(of: note) ?? note.lines }

    /// The same note once more. A locked one stays locked.
    @discardableResult
    func duplicate(_ id: String) -> Note? {
        guard var copy = notes[id] else { return nil }
        copy.id = UUID().uuidString
        (copy.created, copy.modified, copy.changed, copy.pinned, copy.deleted) = (.now, .now, .now, false, nil)
        notes[copy.id] = copy
        save(copy.id)
        return copy
    }

    func rename(tag: String, to new: String) {
        let new = new.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).replacingOccurrences(of: " ", with: "-")
        replace(tag: tag, with: new.isEmpty ? nil : "#" + new)
    }
    func add(tag: String, to ids: some Sequence<String>) {
        let tag = tag.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).replacingOccurrences(of: " ", with: "-")
        guard !tag.isEmpty else { return }
        change(ids) { n in
            guard !n.isLocked, !NoteTags.all(in: n).contains(tag.lowercased()) else { return }
            if let last = n.lines.indices.last, n.lines[last].kind == .body, !n.lines[last].text.isEmpty, NoteTags.ranges(in: n.lines[last].text).first?.location == 0 {
                n.lines[last].runs.append(NoteRun(text: " #" + tag))
            } else { n.lines.append(NoteLine(.body, "#" + tag)) }
        }
    }

    /// The word stays in the notes, without its sign.
    func delete(tag: String) { replace(tag: tag, with: nil) }

    /// Taken from these notes only: a line of nothing but tags goes with its last one.
    func take(tag: String, from ids: some Sequence<String>) {
        change(ids) { n in
            guard !n.isLocked else { return }
            for i in n.lines.indices.reversed() {
                let bare = NoteTags.ranges(in: n.lines[i].text)
                guard bare.contains(where: { (n.lines[i].text as NSString).substring(with: $0).lowercased() == "#" + tag }) else { continue }
                let rest = NSMutableString(string: n.lines[i].text)
                for r in bare.reversed() { rest.deleteCharacters(in: r) }
                let onlyTags = (rest as String).trimmingCharacters(in: .whitespaces).isEmpty
                for j in n.lines[i].runs.indices {
                    let s = NSMutableString(string: n.lines[i].runs[j].text)
                    for r in NoteTags.ranges(in: s as String).reversed() where s.substring(with: r).lowercased() == "#" + tag {
                        s.replaceCharacters(in: r, with: onlyTags ? "" : String(s.substring(with: r).dropFirst()))
                    }
                    n.lines[i].runs[j].text = s as String
                }
                if onlyTags {
                    n.lines[i].runs.removeAll { $0.text.trimmingCharacters(in: .whitespaces).isEmpty }
                    if n.lines[i].runs.isEmpty, n.lines.count > 1 { n.lines.remove(at: i) }
                }
            }
        }
    }

    private func replace(tag: String, with new: String?) {
        change(alive.filter { tags(of: $0).contains(tag) }.map(\.id)) { n in
            for i in n.lines.indices {
                for j in n.lines[i].runs.indices {
                    let s = NSMutableString(string: n.lines[i].runs[j].text)
                    for r in NoteTags.ranges(in: s as String).reversed() where s.substring(with: r).lowercased() == "#" + tag {
                        s.replaceCharacters(in: r, with: new ?? String(s.substring(with: r).dropFirst()))
                    }
                    n.lines[i].runs[j].text = s as String
                }
            }
        }
        for f in folders { if let had = f.filter?.tags, had.contains(tag) { change(f.id) { $0.filter?.tags = had.compactMap { $0 == tag ? new.map { String($0.dropFirst()).lowercased() } : $0 } } } }
    }

    func pin(_ note: Note) { change([note.id]) { $0.pinned.toggle() } }

    /// Between iCloud and a mailbox a note cannot simply change its folder: it is written there anew, and goes here.
    func move(_ ids: some Sequence<String>, to folder: String) {
        let there = NoteFolder.account(folder)
        for id in ids {
            guard let note = notes[id] else { continue }
            if note.account == there { change([id]) { $0.folder = folder; $0.deleted = nil }; continue }
            var new = note
            new.id = UUID().uuidString
            (new.folder, new.account, new.deleted, new.changed) = (folder, there, nil, .now)
            notes[new.id] = new
            save(new.id)
            deleteForGood([id])
        }
    }

    func delete(_ ids: some Sequence<String>) { change(ids) { $0.deleted = .now; $0.pinned = false } }
    func restore(_ ids: some Sequence<String>) { change(ids) { $0.deleted = nil } }

    func deleteForGood(_ ids: some Sequence<String>) {
        let ids = Array(ids)
        let files = ids.compactMap { notes[$0]?.files }.flatMap(\.self)
        change(ids) { $0.gone = true; $0.lines = []; $0.sealed = nil; $0.sealedFiles = nil; $0.deleted = $0.deleted ?? .now }
        dropFiles(files)
    }

    /// Files no note needs any more.
    func dropFiles(_ files: [String]) {
        let used = Set(notes.values.flatMap(\.files))
        for f in files where !used.contains(f) { Task { await disk.removeFile(f) }; NotesCloud.shared.removeFile(f) }
    }

    /// A note left without a word was never one.
    func leave(_ id: String) {
        guard let note = notes[id], note.sealed == nil, note.deleted == nil,
              note.lines.allSatisfy({ !$0.kind.isBlock && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return saveNow(id) }
        saving[id]?.cancel()
        // It may already have been written, and be in iCloud.
        withAnimation(Motion.smooth) {
            if disk.has(NoteFiles.name(of: note)) { deleteForGood([id]) } else { notes[id] = nil }
        }
    }

    /// A mailbox's notes leave this device; on the server they stay.
    func forget(account: String) {
        for note in notes.values where note.account == account {
            saving[note.id]?.cancel()
            saving[note.id] = nil
            notes[note.id] = nil
            Task { await disk.remove(NoteFiles.name(of: note)); for f in note.files { await disk.removeFile(f) } }
        }
    }

    // MARK: Folders

    @discardableResult
    func addFolder(_ name: String, in parent: String? = nil, filter: NoteFilter? = nil) -> NoteFolder {
        setOwn(true)
        var f = NoteFolder(name: name)
        f.parent = parent
        f.filter = filter
        folders.append(f)
        save(f)
        return f
    }

    func rename(_ id: String, _ name: String) { change(id) { $0.name = name } }

    /// The notes of a deleted folder and of the folders in it go to "Recently Deleted".
    func deleteFolder(_ id: String) {
        for f in branch(id) {
            if f.filter == nil { delete(alive.filter { home(of: $0) == f.id }.map(\.id)) }
            change(f.id) { $0.gone = true }
        }
    }

    /// After another folder in the tree, or before all of them.
    func place(folder id: String, in parent: String?, after other: String?) {
        guard !branch(id).contains(where: { $0.id == parent }) else { return }
        var ids = children(parent).map(\.id).filter { $0 != id }
        ids.insert(id, at: other.flatMap(ids.firstIndex(of:)).map { $0 + 1 } ?? 0)
        change(id) { $0.parent = parent }
        for (i, f) in ids.enumerated() { change(f) { $0.order = Date(timeIntervalSince1970: Double(i)) } }
    }

    /// As Apple's Notes does it: the notes get the folder's name as their tag, and lie among the others.
    func makeSmart(_ id: String) {
        guard let f = folder(id) else { return }
        let tag = f.name.trimmingCharacters(in: .whitespaces).components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: "-")
        guard !tag.isEmpty else { return }
        let mine = alive.filter { home(of: $0) == id && !$0.isLocked }.map(\.id)
        add(tag: tag, to: mine)
        move(alive.filter { home(of: $0) == id }.map(\.id), to: NoteFolder.first)
        change(id) { $0.filter = NoteFilter(tags: [tag.lowercased()]) }
    }

    func order(in folder: String?) -> Order {
        folder.flatMap(self.folder)?.sort.flatMap(Order.init) ?? Order(rawValue: UserDefaults.standard.string(forKey: "notesOrder") ?? "") ?? .edited
    }

    /// Not into itself, nor into one of its own.
    func move(folder id: String, into parent: String?) {
        if let parent, branch(id).contains(where: { $0.id == parent }) { return }
        change(id) { $0.parent = parent; $0.order = .now }
    }

    func change(_ folder: String, _ edit: (inout NoteFolder) -> Void) {
        guard let at = folders.firstIndex(where: { $0.id == folder }) else { return }
        edit(&folders[at])
        folders[at].changed = .now
        save(folders[at])
    }

    // MARK: Files

    func keep(_ wrap: NoteKeyWrap) async {
        guard let data = NoteFiles.encode(wrap) else { return }
        await disk.write(data, wrap.fileName)
        NotesCloud.shared.changed()
    }

    private func save(_ folder: NoteFolder) {
        guard let data = NoteFiles.encode(folder) else { return }
        Task { await disk.write(data, NoteFiles.name(of: folder)); NotesCloud.shared.changed() }
    }

    private func save(_ id: String, after wait: Duration = .zero) {
        SpotlightIndex.changed()
        saving[id]?.cancel()
        saving[id] = Task {
            if wait > .zero { try? await Task.sleep(for: wait) }
            if Task.isCancelled { return }
            saving[id] = nil
            guard let note = notes[id], let data = NoteFiles.encode(note) else { return }
            await disk.write(data, NoteFiles.name(of: note))
            if let account = note.account { NotesMail.shared.changed(account) } else { NotesCloud.shared.changed() }
            if !note.isCopy { AccountCopy.notes.soon() }
        }
    }

    func saveNow(_ id: String) { if saving[id] != nil { save(id) } }
    /// The app goes to the background: nothing waits any longer.
    func saveAll() { for id in saving.keys { save(id) } }

    /// What another device wrote.
    func take(_ note: Note) {
        saving[note.id]?.cancel()
        saving[note.id] = nil
        notes[note.id] = note
        guard let data = NoteFiles.encode(note) else { return }
        Task { await disk.write(data, NoteFiles.name(of: note)) }
        if !note.isCopy { AccountCopy.notes.soon() }
    }

    func take(_ folder: NoteFolder) {
        if let at = folders.firstIndex(where: { $0.id == folder.id }) { folders[at] = folder } else { folders.append(folder) }
        guard let data = NoteFiles.encode(folder) else { return }
        Task { await disk.write(data, NoteFiles.name(of: folder)) }
    }

    /// For the transfer to another device: every note of the app's own as its file, and the pictures as far as they fit.
    func carried(files limit: Int) async -> (texts: [String: Data], files: [String: Data], left: Int) {
        await written()
        let own = notes.values.filter { !$0.gone && $0.account == nil && !$0.isEmpty }
        var texts = Dictionary(own.compactMap { n in NoteFiles.encode(n).map { (NoteFiles.name(of: n), $0) } }) { a, _ in a }
        for f in folders where !f.gone { texts[NoteFiles.name(of: f)] = NoteFiles.encode(f) }
        for w in NotesLock.shared.wraps.values { texts[w.fileName] = NoteFiles.encode(w) }
        let names = own.sorted { $0.modified > $1.modified }.flatMap(\.files)
        let (files, left) = await Task.detached { [disk] () -> ([String: Data], Int) in
            var out: [String: Data] = [:], size = 0, left = 0
            for name in Set(names).sorted(by: { names.firstIndex(of: $0)! < names.firstIndex(of: $1)! }) {
                guard let data = try? Data(contentsOf: disk.picture(name)) else { continue }
                if size + data.count > limit { left += 1 } else { out[name] = data; size += data.count }
            }
            return (out, left)
        }.value
        return (texts, files, left)
    }

    /// Notes that are here twice: the same words in the same folder, or an older version that two devices once kept beside
    /// the note itself (`NoteMerge`). They go to "Recently Deleted", from where each can be taken back.
    var copies: [String] {
        let own = notes.values.filter { $0.account == nil && !$0.gone && $0.deleted == nil }
        var out: Set<String> = []
        for n in own {
            // "<id of the note>-<milliseconds>"
            guard let cut = n.id.lastIndex(of: "-"), n.id.distance(from: cut, to: n.id.endIndex) >= 13, Double(n.id[n.id.index(after: cut)...]) != nil else { continue }
            let first = String(n.id[..<cut])
            if let whole = own.first(where: { $0.id == first || $0.id.prefix(36) == first }), whole.id != n.id { out.insert(n.id) }
        }
        for same in Dictionary(grouping: own.filter { !$0.isLocked && !$0.isEmpty && !out.contains($0.id) }, by: { "\($0.folder)|\($0.plainText)|\($0.files.count)" }).values where same.count > 1 {
            out.formUnion(same.sorted { ($0.created, $0.id) < ($1.created, $1.id) }.dropFirst().map(\.id))
        }
        return Array(out)
    }

    /// What came with a transfer: the later change of a note stays. How many notes are new or newer.
    func adopt(_ texts: [String: Data], files: [String: Data]) async -> Int {
        await load()
        // A name leads nowhere but into the folder of the files.
        for (name, data) in files where !name.contains("/") && !name.hasPrefix(".") && !FileManager.default.fileExists(atPath: disk.picture(name).path) { await disk.addPicture(data, name) }
        var count = 0
        for (name, data) in texts {
            if name.hasPrefix("k-"), let w = NoteFiles.decode(NoteKeyWrap.self, data) {
                NotesLock.shared.arrived(w)
                if NotesLock.shared.wraps[w.id]?.changed == w.changed, !w.fileName.contains("/") { await disk.write(data, w.fileName) }
            } else if name.hasPrefix("f-"), let f = NoteFiles.decode(NoteFolder.self, data) {
                if folders.first(where: { $0.id == f.id }).map({ $0.changed < f.changed }) ?? true { take(f) }
            } else if let n = NoteFiles.decode(Note.self, data), n.account == nil, notes[n.id].map({ $0.changed < n.changed }) ?? true {
                take(n)
                count += 1
            }
        }
        if !files.isEmpty { NotePictures.arrived() }
        NotesCloud.shared.changed()
        return count
    }

    /// From a backup: what is missing here or was deleted since comes back, also on the other devices; a note that is still
    /// here stays as it is. How many came back.
    func bringBack(_ texts: [String: Data], files: [String: Data]) async -> Int {
        await load()
        for (name, data) in files where !name.contains("/") && !name.hasPrefix(".") && !FileManager.default.fileExists(atPath: disk.picture(name).path) { await disk.addPicture(data, name) }
        for (name, data) in texts where name.hasPrefix("k-") {
            guard let w = NoteFiles.decode(NoteKeyWrap.self, data), NotesLock.shared.wraps[w.id] == nil, !w.fileName.contains("/") else { continue }
            NotesLock.shared.arrived(w)
            await disk.write(data, w.fileName)
        }
        for (name, data) in texts where name.hasPrefix("f-") {
            guard var f = NoteFiles.decode(NoteFolder.self, data), folders.first(where: { $0.id == f.id })?.gone ?? true else { continue }
            f.changed = .now
            take(f)
        }
        var count = 0
        for (name, data) in texts where !name.hasPrefix("k-") && !name.hasPrefix("f-") {
            guard var n = NoteFiles.decode(Note.self, data), n.account == nil, !n.gone, n.deleted == nil else { continue }
            let here = notes[n.id]
            if let here, !here.gone, here.deleted == nil { continue }
            // It is the newest version there is: the news that it was deleted must not win over it.
            if let here { n.marks = n.known.merging(here.known) { max($0, $1) } }
            n.touch(by: DeviceSync.shared.mine)
            take(n)
            count += 1
        }
        if count > 0 { setOwn(true) }
        if !files.isEmpty { NotePictures.arrived() }
        NotesCloud.shared.changed()
        return count
    }

    /// The thirty days are over; and what is left of a note deleted for good goes after two more months, when every
    /// device has heard of it.
    private func clearOut() async {
        let day = 86_400.0
        deleteForGood(notes.values.filter { !$0.gone && ($0.deleted ?? .now) < .now - day * Double(Self.keptDeleted) }.map(\.id))
        for note in notes.values where note.gone && note.changed < .now - day * 60 {
            notes[note.id] = nil
            await disk.remove(NoteFiles.name(of: note))
            NotesCloud.shared.remove(NoteFiles.name(of: note))
        }
    }
}

/// The files of the notes on this device.
actor NoteDisk {
    nonisolated let dir: URL
    nonisolated var pictures: URL { dir.appending(path: "Files", directoryHint: .isDirectory) }

    init() {
        dir = URL.applicationSupportDirectory.appending(path: "Notes", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir.appending(path: "Files"), withIntermediateDirectories: true)
    }

    func read() -> (notes: [String: Note], folders: [NoteFolder], wraps: [NoteKeyWrap]) {
        var notes: [String: Note] = [:], folders: [NoteFolder] = [], wraps: [NoteKeyWrap] = []
        for url in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url) else { continue }
            if url.lastPathComponent.hasPrefix("n-"), let n = NoteFiles.decode(Note.self, data) { notes[n.id] = n }
            if url.lastPathComponent.hasPrefix("f-"), let f = NoteFiles.decode(NoteFolder.self, data) { folders.append(f) }
            if url.lastPathComponent.hasPrefix("k-"), let k = NoteFiles.decode(NoteKeyWrap.self, data) { wraps.append(k) }
        }
        return (notes, folders, wraps)
    }

    func write(_ data: Data, _ name: String) {
        do { try data.write(to: dir.appending(path: name), options: .atomic) } catch { DebugLog.write("notes: \(name) not written: \(error)") }
    }

    func settled() {}
    func remove(_ name: String) { try? FileManager.default.removeItem(at: dir.appending(path: name)) }
    nonisolated func has(_ name: String) -> Bool { FileManager.default.fileExists(atPath: dir.appending(path: name).path) }

    nonisolated func picture(_ name: String) -> URL { pictures.appending(path: name) }
    func addPicture(_ data: Data, _ name: String) { try? data.write(to: picture(name), options: .atomic) }
    func removeFile(_ name: String) { try? FileManager.default.removeItem(at: picture(name)) }
}
