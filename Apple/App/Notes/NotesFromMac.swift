#if os(macOS)
import AppKit
import UniformTypeIdentifiers

/// Everything out of Apple's Notes at once, with pictures, dates and folders. Shortcuts hands over words only; on the Mac Notes answers other programs, once the person has allowed it.
/// It is asked when the button is pressed and never again; nothing in Notes is changed. The iPhone gets the notes from here.
@MainActor
enum NotesFromMac {
    struct Result: Equatable { var added = 0, filled = 0, there = 0, locked = 0, failed = 0, left = 0 }
    enum Problem: Error { case refused, silent }

    /// Which of ours came from which of theirs: a note changed here since is not brought a second time.
    static let takenKey = "notesTakenFromMac"

    static func run(step: (Int, Int) -> Void) async throws -> Result {
        let store = NotesStore.shared
        await store.load()
        let app = try await AppleNotes.open()
        let found = try await app.list()
        store.setOwn(true)
        var out = Result(), taken = UserDefaults.standard.dictionary(forKey: takenKey) as? [String: String] ?? [:], homes: [String: String] = [:]
        defer { UserDefaults.standard.set(taken, forKey: takenKey) }
        for (n, there) in found.enumerated() {
            if Task.isCancelled { break }
            defer { step(n + 1, found.count) }
            if there.locked { out.locked += 1; continue }
            if let id = taken[there.id], let ours = store.notes[id], !ours.gone, ours.deleted == nil { out.there += 1; continue }
            guard let full = try? await app.read(there) else { out.failed += 1; continue }
            out.left += full.left
            var pictures: [Data] = []
            var lines = NoteHTML.read(full.html) { data, _ in pictures.append(data); return "\(pictures.count - 1)" }
            var files: [String] = []
            for i in lines.indices.reversed() where lines[i].kind == .picture {
                if let n = lines[i].file.flatMap(Int.init), pictures.indices.contains(n), let line = await NotePictures.add(pictures[n]), let file = line.file {
                    files.append(file)
                    lines[i] = line
                } else { lines.remove(at: i) }
            }
            while let last = lines.last, last.text.isEmpty, !last.kind.isBlock { lines.removeLast() }
            while let first = lines.first, first.text.isEmpty, !first.kind.isBlock { lines.removeFirst() }
            if lines.first?.kind == .body { lines[0].kind = .title } else if lines.first?.kind.isBlock == true { lines.insert(NoteLine(.title, full.name), at: 0) }
            var note = Note(lines: lines)
            // Empty in Notes as well.
            guard !note.isEmpty else { out.failed += full.left == 0 ? 0 : 1; store.dropFiles(files); continue }
            // The one that Shortcuts brought without its pictures gets them; its words stay as they are.
            let words = same(lines)
            if !words.isEmpty, let old = store.alive.first(where: { $0.account == nil && !$0.isLocked && !taken.values.contains($0.id) && same($0.lines) == words }) {
                taken[there.id] = old.id
                if files.isEmpty || old.lines.contains(where: { $0.kind == .picture }) { out.there += 1; store.dropFiles(files) } else {
                    let whole = filled(old.lines, from: lines)
                    store.change([old.id]) { $0.lines = whole }
                    out.filled += 1
                }
                continue
            }
            if homes[there.folder] == nil {
                let name = there.folderName
                homes[there.folder] = there.isFirst || name.isEmpty ? NoteFolder.first
                    : (store.shownFolders.first { $0.filter == nil && $0.parent == nil && $0.name.caseInsensitiveCompare(name) == .orderedSame } ?? store.addFolder(name)).id
            }
            note.folder = homes[there.folder]!
            note.created = full.created
            note.modified = full.modified
            store.add(note)
            taken[there.id] = note.id
            out.added += 1
        }
        await store.written()
        DebugLog.write("notes from the Mac: \(out.added) added, \(out.filled) filled, \(out.there) there, \(out.locked) locked, \(out.failed) failed, \(out.left) files left")
        return out
    }

    /// Letters and digits alone: Markdown and HTML tell the same note with other marks.
    static func same(_ lines: [NoteLine]) -> String {
        lines.map { l in l.kind == .table ? l.cells?.joined().joined() ?? "" : l.kind.isBlock ? "" : l.text }.joined()
            .replacingOccurrences(of: "!\\[[^\\]]*\\]\\([^)]*\\)", with: "", options: .regularExpression)
            .lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// The pictures of `full`, each put after as many words as stand before it there.
    static func filled(_ old: [NoteLine], from full: [NoteLine]) -> [NoteLine] {
        var out: [NoteLine] = [], at = 0, before = 0, pictures: [(Int, NoteLine)] = []
        for l in full { if l.kind == .picture { pictures.append((before, l)) } else { before += same([l]).count } }
        for l in old {
            let now = at + same([l]).count
            while let p = pictures.first, p.0 <= at, !out.isEmpty { out.append(p.1); pictures.removeFirst() }
            out.append(l)
            at = now
        }
        return out + pictures.map(\.1)
    }
}

/// Apple's Notes, asked with Apple events: the words are those of its own dictionary (`sdef Notes.app`).
actor AppleNotes {
    struct There: Sendable { var id, folder, folderName: String; var isFirst, locked: Bool }
    struct Full: Sendable { var html, name: String; var created, modified: Date; var left: Int }

    private let target: NSAppleEventDescriptor
    private init(_ target: NSAppleEventDescriptor) { self.target = target }

    @MainActor static func open() async throws -> AppleNotes {
        #if DEBUG
        if FakeNotes.on { FakeNotes.start(); return AppleNotes(NSAppleEventDescriptor.currentProcess()) }
        #endif
        let id = "com.apple.Notes"
        if NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { throw NotesFromMac.Problem.silent }
            let how = NSWorkspace.OpenConfiguration()
            (how.activates, how.hides, how.addsToRecentItems) = (false, true, false)
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: how)
        }
        return AppleNotes(NSAppleEventDescriptor(bundleIdentifier: id))
    }

    // MARK: What is there

    func list() throws -> [There] {
        let first = Set(try strings(property("ID  ", of: every("acct", of: nil))).compactMap { try? get(property("ID  ", of: property("dfol", of: one("acct", $0)))).stringValue })
        let ids = try strings(property("ID  ", of: every("cfol", of: nil))), names = try strings(property("pnam", of: every("cfol", of: nil)))
        var out: [There] = [], known: Set<String> = []
        for (folder, name) in zip(ids, names) where !Self.bins.contains(Self.plain(name)) {
            // An empty folder may answer with an error.
            guard let notes = try? strings(property("ID  ", of: every("note", of: one("cfol", folder)))), !notes.isEmpty else { continue }
            let locked = (try? items(get(property("pwpr", of: every("note", of: one("cfol", folder))))).map(\.booleanValue)) ?? []
            for (n, id) in notes.enumerated() where known.insert(id).inserted {
                out.append(There(id: id, folder: folder, folderName: name, isFirst: first.contains(folder), locked: locked.indices.contains(n) && locked[n]))
            }
        }
        return out
    }

    func read(_ t: There) throws -> Full {
        let note = one("note", t.id)
        let html = try get(property("body", of: note)).stringValue ?? ""
        let made = (try? get(property("ascd", of: note)).dateValue) ?? .now, changed = (try? get(property("asmo", of: note)).dateValue) ?? made
        // Pictures stand in the text itself; a PDF, a sound or a film does not.
        let files = (try? strings(property("pnam", of: every("atts", of: note)))) ?? []
        let left = files.count { n in
            guard let type = UTType(filenameExtension: (n as NSString).pathExtension), !(n as NSString).pathExtension.isEmpty else { return false }
            return !type.conforms(to: .image)
        }
        return Full(html: html, name: (try? get(property("pnam", of: note)).stringValue) ?? "", created: made, modified: changed, left: left)
    }

    /// "Recently Deleted" in every language of the app: what was thrown away there is not wanted here.
    private static let bins: Set<String> = Set(Bundle.main.localizations.compactMap { l in
        Bundle.main.path(forResource: l, ofType: "lproj").flatMap(Bundle.init(path:))?.localizedString(forKey: "Недавно удалённые", value: nil, table: nil)
    }.map(plain) + ["Recently Deleted", "Недавно удалённые"].map(plain))
    private static func plain(_ s: String) -> String { s.lowercased().replacingOccurrences(of: "ё", with: "е").trimmingCharacters(in: .whitespaces) }

    // MARK: The events

    private static func code(_ s: String) -> FourCharCode { s.utf8.reduce(0) { $0 << 8 | FourCharCode($1) } }

    private func specifier(_ want: String, _ from: NSAppleEventDescriptor?, _ form: String, _ data: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let r = NSAppleEventDescriptor.record()
        r.setDescriptor(NSAppleEventDescriptor(typeCode: Self.code(want)), forKeyword: Self.code("want"))
        r.setDescriptor(from ?? .null(), forKeyword: Self.code("from"))
        r.setDescriptor(NSAppleEventDescriptor(enumCode: Self.code(form)), forKeyword: Self.code("form"))
        r.setDescriptor(data, forKeyword: Self.code("seld"))
        return r.coerce(toDescriptorType: Self.code("obj ")) ?? r
    }
    private func every(_ kind: String, of: NSAppleEventDescriptor?) -> NSAppleEventDescriptor {
        var all = Self.code("all ")
        return specifier(kind, of, "indx", NSAppleEventDescriptor(descriptorType: Self.code("abso"), bytes: &all, length: 4)!)
    }
    private func one(_ kind: String, _ id: String) -> NSAppleEventDescriptor { specifier(kind, nil, "ID  ", NSAppleEventDescriptor(string: id)) }
    private func property(_ p: String, of: NSAppleEventDescriptor) -> NSAppleEventDescriptor { specifier("prop", of, "prop", NSAppleEventDescriptor(typeCode: Self.code(p))) }

    private func get(_ what: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        let e = NSAppleEventDescriptor(eventClass: Self.code("core"), eventID: Self.code("getd"), targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        e.setParam(what, forKeyword: Self.code("----"))
        let reply: NSAppleEventDescriptor
        // A note with many pictures takes its time, and so does the person who is asked for permission.
        do { reply = try e.sendEvent(options: [.waitForReply, .canInteract], timeout: 180) } catch {
            throw (error as NSError).code == Int(errAEEventNotPermitted) ? NotesFromMac.Problem.refused : NotesFromMac.Problem.silent
        }
        if let n = reply.paramDescriptor(forKeyword: Self.code("errn"))?.int32Value, n != 0 { throw n == errAEEventNotPermitted ? NotesFromMac.Problem.refused : NotesFromMac.Problem.silent }
        guard let out = reply.paramDescriptor(forKeyword: Self.code("----")) else { throw NotesFromMac.Problem.silent }
        return out
    }
    private func items(_ d: NSAppleEventDescriptor) -> [NSAppleEventDescriptor] {
        guard d.descriptorType == Self.code("list") else { return [d] }
        return d.numberOfItems == 0 ? [] : (1...d.numberOfItems).compactMap { d.atIndex($0) }
    }
    private func strings(_ s: NSAppleEventDescriptor) throws -> [String] { items(try get(s)).map { $0.stringValue ?? "" } }
}

#if DEBUG
/// `-gmFakeNotes YES`: the copy answers itself with made-up notes, so that no program is asked and no person either.
@MainActor
final class FakeNotes: NSObject {
    static var on: Bool { UserDefaults.standard.bool(forKey: "gmFakeNotes") }
    private static let shared = FakeNotes()
    private static let dot = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
    private static let folders = [("f1", "Notes"), ("f2", "Travel"), ("f3", "Recently Deleted")]
    private static let notes: [(id: String, folder: String, name: String, body: String, locked: Bool, files: [String])] = [
        ("n1", "f1", "Shopping", "<div><h1>Shopping</h1></div><div>Milk &amp; bread</div><div><img style=\"max-width: 100%\" src=\"data:image/png;base64,\n\(dot)\"><br></div><div>Eggs</div>", false, []),
        ("n2", "f2", "Picture", "<div><img src=\"data:image/png;base64,\(dot)\"/></div>", false, []),
        ("n3", "f2", "Train", "<div><b>Train</b></div><ul><li>Ticket</li><li>Seat</li></ul>", false, ["Ticket.pdf"]),
        ("n4", "f1", "Secret", "", true, []),
        ("n5", "f3", "Old", "<div>Old</div>", false, []),
    ]
    static func start() {
        NSAppleEventManager.shared().setEventHandler(shared, andSelector: #selector(answer(_:_:)), forEventClass: AEEventClass(kAECoreSuite), andEventID: AEEventID(kAEGetData))
    }
    private func text(_ c: FourCharCode) -> String { String(bytes: [24, 16, 8, 0].map { UInt8(c >> $0 & 255) }, encoding: .ascii) ?? "" }
    @objc private func answer(_ event: NSAppleEventDescriptor, _ reply: NSAppleEventDescriptor) {
        func part(_ d: NSAppleEventDescriptor, _ k: String) -> NSAppleEventDescriptor? { d.forKeyword(k.utf8.reduce(0) { $0 << 8 | FourCharCode($1) }) }
        func ids(_ d: NSAppleEventDescriptor) -> (String, [String]) {
            guard let want = part(d, "want").map({ text($0.typeCodeValue) }), let form = part(d, "form").map({ text($0.enumCodeValue) }) else { return ("", []) }
            if form == "ID  " { return (want, [part(d, "seld")?.stringValue ?? ""]) }
            if want == "prop" { return ("cfol", ["f1"]) }
            switch want {
            case "acct": return (want, ["a1"])
            case "cfol": return (want, Self.folders.map(\.0))
            case "note": let f = part(d, "from").map(ids)?.1.first; return (want, Self.notes.filter { $0.folder == f }.map(\.id))
            default: let n = part(d, "from").map(ids)?.1.first; return (want, Self.notes.first { $0.id == n }?.files ?? [])
            }
        }
        guard let what = event.paramDescriptor(forKeyword: keyDirectObject), let from = part(what, "from"), let p = part(what, "seld").map({ text($0.typeCodeValue) }) else { return }
        let (kind, all) = ids(from)
        let values: [NSAppleEventDescriptor] = all.map { id in
            let n = Self.notes.first { $0.id == id }
            return switch p {
            case "ID  ": NSAppleEventDescriptor(string: id)
            case "pnam": NSAppleEventDescriptor(string: n?.name ?? Self.folders.first { $0.0 == id }?.1 ?? id)
            case "body": NSAppleEventDescriptor(string: n?.body ?? "")
            case "pwpr": NSAppleEventDescriptor(boolean: n?.locked ?? false)
            default: NSAppleEventDescriptor(date: Date(timeIntervalSince1970: 1_600_000_000))
            }
        }
        let every = part(from, "form").map { text($0.enumCodeValue) } == "indx"
        if every { let l = NSAppleEventDescriptor.list(); values.forEach { l.insert($0, at: 0) }; reply.setParam(l, forKeyword: keyDirectObject) } else if let v = values.first, !kind.isEmpty { reply.setParam(v, forKeyword: keyDirectObject) }
    }

    static func test() async {
        guard on else { return }
        let store = NotesStore.shared
        await store.load()
        // As Shortcuts brought it: the words alone.
        store.add(Note(lines: NoteMarkdown.read("# Shopping\nMilk & bread\nEggs")))
        for turn in 1...2 {
            do { let r = try await NotesFromMac.run { _, _ in }; print("NOTES", turn, r) } catch { print("NOTES", turn, error) }
        }
        for n in store.alive { print("NOTES has", store.folders.first { $0.id == n.folder }?.name ?? n.folder, n.lines.map { "\($0.kind):\($0.text)" }, n.created.timeIntervalSince1970) }
        fflush(stdout)
        exit(0)
    }
}
#endif
#endif
