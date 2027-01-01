import SwiftUI

/// The notes of the mailboxes whose switch "Notes" is on: letters in their folder "Notes", the way Apple's Notes
/// keeps them. A mailbox has no "changed" to ask for, so what was last seen of it is remembered here.
@MainActor @Observable
final class NotesMail {
    static let shared = NotesMail()
    static let key = "notesMailboxes"

    private struct Seen: Codable { let note: String; let at: Double }

    private(set) var on = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    /// Read and written for a copy between accounts, while the switch "Notes" of the mailbox is off: shown nowhere.
    private var quiet = Set(UserDefaults.standard.stringArray(forKey: quietKey) ?? []).subtracting(UserDefaults.standard.stringArray(forKey: key) ?? [])
    private static let quietKey = "notesCopyMailboxes"
    private func holds(_ account: String) -> Bool { on.contains(account) || quiet.contains(account) }
    private func remember() {
        UserDefaults.standard.set(on.sorted(), forKey: Self.key)
        UserDefaults.standard.set(quiet.sorted(), forKey: Self.quietKey)
    }
    /// Why a mailbox did not answer, for its settings.
    private(set) var problem: [String: String] = [:]
    @ObservationIgnored private var busy: Set<String> = []
    @ObservationIgnored private var again: Set<String> = []
    @ObservationIgnored private var waiting: [String: Task<Void, Never>] = [:]

    /// Exchange and Outlook keep notes in a folder of another kind, where no letter can lie.
    static func can(_ account: AccountConfig) -> Bool { account.protocol == .imap || account.protocol == .jmap }

    var accounts: [AccountConfig] { MailStore.shared.allAccounts.filter { on.contains($0.id) && Self.can($0) } }

    func set(_ account: String, _ shown: Bool) {
        if shown { on.insert(account); quiet.remove(account) } else {
            on.remove(account)
            // A copy goes on without being shown.
            if AccountCopy.notes.needs(account) { quiet.insert(account) }
        }
        remember()
        problem[account] = nil
        Task {
            await NotesStore.shared.load()
            await sync(account)
            // Off: the server keeps them, this device does not.
            if !holds(account) { forget(account) }
        }
    }

    /// For a copy: read and written from now on, and shown only if it is already. What is wrong, or nil.
    func reach(_ account: String) async -> String? {
        guard !holds(account) else { return nil }
        quiet.insert(account)
        await NotesStore.shared.load()
        await sync(account)
        if let why = problem[account] { quiet.remove(account); forget(account); return why }
        remember()
        return nil
    }

    /// No copy needs it any more.
    func release(_ account: String) { if quiet.contains(account), !AccountCopy.notes.needs(account) { forget(account) } }

    /// The mailbox is gone from the app, or its notes are not wanted here.
    func forget(_ account: String) {
        NotesStore.shared.forget(account: account)
        waiting.removeValue(forKey: account)?.cancel()
        on.remove(account)
        quiet.remove(account)
        remember()
        UserDefaults.standard.removeObject(forKey: Self.seenKey(account))
    }

    func changed(_ account: String) {
        waiting[account]?.cancel()
        waiting[account] = Task {
            // While someone writes, a letter for every pause would be too many.
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { await sync(account) }
        }
    }

    func syncAll() async {
        guard NotesStore.shared.loaded else { return }
        await withTaskGroup(of: Void.self) { group in
            for a in MailStore.shared.allAccounts where holds(a.id) && Self.can(a) { group.addTask { await self.sync(a.id) } }
        }
    }

    // MARK: One mailbox

    /// Before a letter that was written and has not been seen there yet: what is typed meanwhile is no conflict.
    private static let sent = "sent:"
    private static func seenKey(_ account: String) -> String { "notesMail." + account }

    private func sync(_ account: String) async {
        guard MailStore.shared.allAccounts.contains(where: { $0.id == account && Self.can($0) }) else { return }
        guard busy.insert(account).inserted else { again.insert(account); return }
        defer {
            busy.remove(account)
            if again.remove(account) != nil { changed(account) }
        }
        do {
            // What was written has its place on the server only when it is asked once more.
            if try await pass(account) { _ = try await pass(account) }
            problem[account] = nil
        } catch {
            DebugLog.write("notes of a mailbox: \(error)")
            problem[account] = error.localizedDescription
        }
    }

    /// True when something was written there.
    private func pass(_ account: String) async throws -> Bool {
        let engine = MailStore.shared.engine, store = NotesStore.shared, key = Self.seenKey(account)
        var seen = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Seen].self, from: $0) } ?? [:]
        func remember() {
            // Removed while its server was being asked.
            guard MailStore.shared.allAccounts.contains(where: { $0.id == account }) else { return }
            UserDefaults.standard.set(try? JSONEncoder().encode(seen), forKey: key)
        }

        let there = try await engine.mailNotes(accountId: account, known: seen.keys.filter { !$0.hasPrefix(Self.sent) })
        for letter in there.fresh.sorted(by: { $0.modifiedUnixMs < $1.modifiedUnixMs }) {
            let theirs = await note(letter, account), ours = store.notes[theirs.id]
            let agreed = seen.values.filter { $0.note == theirs.id }.map(\.at).max().map(Date.init(timeIntervalSince1970:))
            seen[Self.sent + theirs.id] = nil
            seen[letter.place] = Seen(note: theirs.id, at: theirs.changed.timeIntervalSince1970)
            // Our own letter, come back.
            if let ours, NoteMerge.same(ours.changed, theirs.changed) { continue }
            // Deleted here since: that letter goes below.
            if let ours, ours.gone || ours.deleted != nil, ours.changed > theirs.changed { continue }
            switch NoteMerge.decide(ours: ours, theirs: theirs, agreed: agreed, marked: false) {
            case .take(let n): store.take(n)
            case .keep, .same: break
            case .both(let newer, let other):
                store.take(newer)
                store.take(other)
            }
        }
        let places = Set(there.places)
        for (place, was) in seen where !place.hasPrefix(Self.sent) && !places.contains(place) {
            seen[place] = nil
            // Deleted elsewhere. It can still be brought back here.
            if !seen.values.contains(where: { $0.note == was.note }), let n = store.notes[was.note], !n.gone, n.deleted == nil,
               NoteMerge.same(n.changed, Date(timeIntervalSince1970: was.at)) { store.delete([n.id]) }
        }
        remember()

        var wrote = false
        for n in store.notes.values where n.account == account {
            let mine = seen.filter { $0.value.note == n.id && !$0.key.hasPrefix(Self.sent) }
            let current = mine.first { NoteMerge.same(Date(timeIntervalSince1970: $0.value.at), n.changed) }?.key
            let wanted = !n.gone && n.deleted == nil && !n.isEmpty
            if wanted && current == nil {
                try await engine.putMailNote(accountId: account, note: await letter(n))
                seen[Self.sent + n.id] = Seen(note: n.id, at: n.changed.timeIntervalSince1970)
                remember()
                wrote = true
            }
            for place in mine.keys where !wanted || place != current {
                try await engine.dropMailNote(accountId: account, place: place)
                seen[place] = nil
                remember()
            }
        }
        return wrote
    }

    private func letter(_ n: Note) async -> MailNote {
        var pictures: [String: Data] = [:]
        for f in n.files { pictures[f] = try? Data(contentsOf: NotesStore.shared.disk.picture(f)) }
        return MailNote(place: "", noteId: n.id, subject: n.title, html: NoteHTML.write(n.lines) { pictures[$0] },
                        createdUnixMs: ms(n.created), modifiedUnixMs: ms(n.changed))
    }

    private func note(_ m: MailNote, _ account: String) async -> Note {
        var files: [(String, Data)] = []
        let lines = NoteHTML.read(m.html) { data, name in
            // Only a plain name: it becomes a file.
            let plain = name.flatMap { $0.count < 60 && $0.hasSuffix(".jpg") && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-.".contains($0)) } && !$0.contains("..") ? $0 : nil }
            let file = plain ?? UUID().uuidString + ".jpg"
            files.append((file, data))
            return file
        }
        for (name, data) in files where !FileManager.default.fileExists(atPath: NotesStore.shared.disk.picture(name).path) {
            await NotesStore.shared.disk.addPicture(data, name)
        }
        let changed = Date(timeIntervalSince1970: Double(m.modifiedUnixMs) / 1000)
        // The same note in two mailboxes (a copied letter) stays two.
        let taken = NotesStore.shared.notes[m.noteId].map { $0.account != account } ?? false
        var n = Note(folder: NoteFolder.mail(account), lines: lines)
        n.id = taken ? "\(m.noteId)-\(account.prefix(8))" : m.noteId
        n.account = account
        n.created = Date(timeIntervalSince1970: Double(m.createdUnixMs) / 1000)
        n.modified = changed
        n.changed = changed
        n.pinned = NotesStore.shared.notes[n.id]?.pinned ?? false
        return n
    }

    private func ms(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }
}
