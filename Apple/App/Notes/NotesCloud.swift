import Foundation

/// The notes in iCloud: the same files as on the device, in the app's own folder there (not shown in the Files app).
/// Every device writes only the notes it changed itself and reads what the others wrote; `NoteMerge` says which
/// version stays when both changed one. Without iCloud the notes stay on the device, and go up as soon as it is there.
@MainActor
final class NotesCloud {
    static let shared = NotesCloud()
    private static let agreedKey = "notesAgreed"

    private var disk: NotesCloudDisk?
    /// Whether that is iCloud, or a folder of this device alone, from which devices connected by QR code are told.
    private var inCloud = false
    private var place = ""
    private var query: NSMetadataQuery?
    private var started = false
    private var running = false, again = false
    private var waiting: Task<Void, Never>?
    /// What a device near brought directly (`InstantLink`), and the names of it: when it has iCloud too, it puts them there.
    private struct Came: Sendable { var file: NotesCloudDisk.Found; var from: String?; var cloudy = true }
    private var direct: [Came] = [], brought: Set<String> = []
    /// Brought by a device without iCloud: this one puts them there.
    private var owed: Set<String> = []
    /// Pictures already given to the devices near.
    private var given: Set<String> = []

    func came(_ files: [String: Data], from id: String, cloudy: Bool) {
        direct += files.map { Came(file: .init(name: $0.key, date: .distantPast, versions: [$0.value]), from: id, cloudy: cloudy) }
        Task { await sync() }
    }

    func came(file name: String, _ data: Data, from id: String) {
        guard disk != nil else { return }
        given.insert(name)
        let place = NotesStore.shared.disk.picture(name)
        Task {
            let new = await Task.detached { !FileManager.default.fileExists(atPath: place.path) && (try? data.write(to: place, options: .atomic)) != nil }.value
            guard new else { return }
            NotePictures.arrived()
            InstantLink.shared.say(noteFile: name, data, from: id)
            changed()
        }
    }
    /// What this device and iCloud last had in common, by file: the note's `changed`.
    private var agreed: [String: Double] = UserDefaults.standard.dictionary(forKey: agreedKey) as? [String: Double] ?? [:]
    /// The date a file had there when it was last read.
    private var seen: [String: Date] = [:]

    /// Only while iCloud is on for the whole app: its own switch alone used to be enough, and it is on from the start.
    static var enabled: Bool {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "gmNotesCloud") != nil { return true }
        #endif
        return ICloudSync.active && OwnPart.notes.carried
    }

    func start() {
        guard !started else { return changed() }
        started = true
        NotificationCenter.default.addObserver(forName: .NSUbiquityIdentityDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { NotesCloud.shared.anotherPerson() }
        }
        Task { await connect() }
    }

    /// The switch in the Settings app, or the app has come back.
    func returned() {
        guard started else { return }
        if disk != nil, place != ICloudSync.place {
            disconnect()
            seen = [:]
        }
        if Self.enabled && disk == nil { Task { await connect() } } else if !Self.enabled && disk != nil { disconnect() } else { changed() }
    }

    private func connect() async {
        let cloud = ICloudSync.cloud, place = ICloudSync.place, box = cloud ? CloudSeal.shared.box : nil
        guard Self.enabled, disk == nil, let root = await Self.root() else { return }
        inCloud = cloud
        self.place = place
        let disk = NotesCloudDisk(root: root, seal: box)
        await disk.prepare()
        self.disk = disk
        let q = NSMetadataQuery()
        q.searchScopes = [NSMetadataQueryUbiquitousDataScope]
        q.predicate = NSPredicate(format: "%K LIKE '*'", NSMetadataItemFSNameKey)
        q.notificationBatchingInterval = 1
        for name in [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate] {
            NotificationCenter.default.addObserver(forName: name, object: q, queue: .main) { _ in
                MainActor.assumeIsolated { NotesCloud.shared.changed() }
            }
        }
        q.start()
        query = q
        DebugLog.write("notes: \(cloud ? "iCloud is there" : "kept alike without iCloud")")
        await sync()
        // The key came meanwhile.
        if self.place != ICloudSync.place { returned() }
    }

    private func disconnect() {
        query?.stop()
        query = nil
        disk = nil
    }

    /// Another Apple Account: with that one nothing has been agreed yet.
    private func anotherPerson() {
        agreed = [:]
        seen = [:]
        UserDefaults.standard.removeObject(forKey: Self.agreedKey)
        disconnect()
        Task { await connect() }
    }

    private static func root() async -> URL? {
        #if DEBUG
        // Two copies of the app, or a script, can meet in an ordinary folder.
        if let at = UserDefaults.standard.string(forKey: "gmNotesCloud") { return URL(fileURLWithPath: at, isDirectory: true) }
        #endif
        let alone = ICloudSync.linked ? URL.applicationSupportDirectory.appending(path: "Link/Notes", directoryHint: .isDirectory) : nil
        guard ICloudSync.cloud, Bundle.main.bundleIdentifier?.hasPrefix("com.example.") != true else { return alone }
        let id = ICloudSync.containerID
        return await Task.detached(priority: .utility) {
            FileManager.default.url(forUbiquityContainerIdentifier: id)?.appending(path: "Notes", directoryHint: .isDirectory)
        }.value ?? alone
    }

    // MARK: Both ways

    /// Something was written here, or there.
    func changed() {
        guard disk != nil else { return }
        waiting?.cancel()
        waiting = Task {
            try? await Task.sleep(for: InstantLink.shared.near.isEmpty ? .seconds(1) : .milliseconds(60))
            if !Task.isCancelled { await sync() }
        }
    }

    /// What there is here and when it was changed, for a device that comes near.
    func index() -> [String: Date] {
        guard disk != nil, NotesStore.shared.loaded else { return [:] }
        let store = NotesStore.shared
        var out: [String: Date] = [:]
        for n in store.notes.values where n.account == nil && !(n.isEmpty && !n.gone) { out[NoteFiles.name(of: n)] = n.changed }
        for f in store.folders { out[NoteFiles.name(of: f)] = f.changed }
        for w in NotesLock.shared.wraps.values { out[w.fileName] = w.changed }
        return out
    }

    /// Of theirs, what is newer than here.
    func wanted(_ theirs: [String: Date]) -> [String] {
        guard disk != nil, NotesStore.shared.loaded else { return [] }
        let mine = index()
        return theirs.filter { $0.value > (mine[$0.key] ?? .distantPast) && !NoteMerge.same($0.value, mine[$0.key] ?? .distantPast) }.map(\.key)
    }

    /// With the names of the pictures that belong to them.
    func files(_ names: [String]) -> (files: [String: Data], pictures: [String]) {
        let store = NotesStore.shared, names = Set(names)
        var out: [String: Data] = [:], pictures: [String] = []
        for n in store.notes.values where n.account == nil && names.contains(NoteFiles.name(of: n)) {
            out[NoteFiles.name(of: n)] = NoteFiles.encode(n)
            if !n.gone { pictures += n.files }
        }
        for f in store.folders where names.contains(NoteFiles.name(of: f)) { out[NoteFiles.name(of: f)] = NoteFiles.encode(f) }
        for w in NotesLock.shared.wraps.values where names.contains(w.fileName) { out[w.fileName] = NoteFiles.encode(w) }
        return (out, pictures)
    }

    private func sync() async {
        guard let disk, NotesStore.shared.loaded else { if disk == nil { direct = [] }; return }
        if running { again = true; return }
        running = true
        defer {
            running = false
            if again { again = false; changed() }
        }
        let store = NotesStore.shared
        let there = await disk.look(seen: seen)
        let came = there.read.map { Came(file: $0, from: nil) } + direct
        for c in direct { if c.cloudy { brought.insert(c.file.name) } }
        direct = []
        enum Read: Sendable { case folder(NoteFolder), key(NoteKeyWrap, Data), note(Note) }
        let read = await Task.detached(priority: .userInitiated) {
            came.map { c in (c, c.file.versions.compactMap { data -> Read? in
                if c.file.name.hasPrefix("f-") { return NoteFiles.decode(NoteFolder.self, data).map { .folder($0) } }
                if c.file.name.hasPrefix("k-") { return NoteFiles.decode(NoteKeyWrap.self, data).map { .key($0, data) } }
                return c.file.name.hasPrefix("n-") ? NoteFiles.decode(Note.self, data).map { .note($0) } : nil
            }) }
        }.value
        guard self.disk === disk else { direct = came.filter { $0.from != nil } + direct; return }
        var up: [String: Data] = [:], names: [String: Double] = [:], relay: [String: [String: Data]] = [:]
        let before = agreed
        func send(_ name: String, _ value: some Encodable, _ changed: Date) {
            up[name] = NoteFiles.encode(value)
            names[name] = changed.timeIntervalSince1970
        }
        /// Something new to this device: whoever cannot hear of it otherwise is told.
        func pass(_ c: Came, _ value: some Encodable) {
            if c.from != nil, !c.cloudy, inCloud { owed.insert(c.file.name) }
            relay[c.from ?? "", default: [:]][c.file.name] = NoteFiles.encode(value)
        }
        for (c, versions) in read {
            let file = c.file
            if file.date != .distantPast { seen[file.name] = file.date }
            for what in versions {
                switch what {
                case .folder(let theirs):
                    let ours = store.folders.first { $0.id == theirs.id }
                    if ours == nil || theirs.changed > ours!.changed && !NoteMerge.same(theirs.changed, ours!.changed) { store.take(theirs); pass(c, theirs) }
                    agreed[file.name] = theirs.changed.timeIntervalSince1970
                case .key(let theirs, let data):
                    let was = NotesLock.shared.wraps[theirs.id]?.changed
                    NotesLock.shared.arrived(theirs)
                    if NotesLock.shared.wraps[theirs.id]?.changed == theirs.changed {
                        await store.disk.write(data, file.name)
                        if was != theirs.changed { pass(c, theirs) }
                    }
                    agreed[file.name] = theirs.changed.timeIntervalSince1970
                case .note(let theirs):
                    switch NoteMerge.decide(ours: store.notes[theirs.id], theirs: theirs, agreed: agreed[file.name].map(Date.init(timeIntervalSince1970:))) {
                    case .take(let note): store.take(note); pass(c, note)
                    case .keep, .same: break
                    case .both(let newer, let other):
                        DebugLog.write("notes: changed on two devices, both kept")
                        store.take(newer)
                        store.take(other)
                        pass(c, newer)
                    }
                    agreed[file.name] = theirs.changed.timeIntervalSince1970
                }
            }
        }
        for note in store.notes.values where note.account == nil {
            let name = NoteFiles.name(of: note), known = agreed[name]
            let missing = !there.names.contains(name) && !brought.contains(name)
            if missing && (note.gone || note.isEmpty) { continue }
            // Not read yet: it comes down first, and is compared then.
            if known == nil && !missing && !came.contains(where: { $0.file.name == name }) && seen[name] == nil { continue }
            if missing || known.map({ !NoteMerge.same(Date(timeIntervalSince1970: $0), note.changed) }) ?? true { send(name, note, note.changed) }
        }
        for folder in store.folders {
            let name = NoteFiles.name(of: folder), missing = !there.names.contains(name) && !brought.contains(name)
            if missing && folder.gone { continue }
            if missing || agreed[name].map({ !NoteMerge.same(Date(timeIntervalSince1970: $0), folder.changed) }) ?? true { send(name, folder, folder.changed) }
        }
        for wrap in NotesLock.shared.wraps.values where !there.names.contains(wrap.fileName) || (agreed[wrap.fileName] ?? 0) < wrap.changed.timeIntervalSince1970 - 0.002 {
            send(wrap.fileName, wrap, wrap.changed)
        }
        if !up.isEmpty {
            InstantLink.shared.say(notes: up)
            if !InstantLink.shared.near.isEmpty {
                for name in store.notes.values.filter({ up[NoteFiles.name(of: $0)] != nil }).flatMap(\.files) where given.insert(name).inserted {
                    if let data = try? Data(contentsOf: store.disk.picture(name)) { InstantLink.shared.say(.noteFile(name: name, data: data)) }
                }
            }
        }
        for (from, files) in relay { InstantLink.shared.say(notes: files.filter { up[$0.key] == nil }, from: from.isEmpty ? nil : from) }
        // Only into iCloud: the devices near have it from the one that wrote it.
        var all = up
        for name in owed where all[name] == nil {
            if let n = store.notes.values.first(where: { $0.account == nil && NoteFiles.name(of: $0) == name }) { all[name] = NoteFiles.encode(n) }
            else if let f = store.folders.first(where: { NoteFiles.name(of: $0) == name }) { all[name] = NoteFiles.encode(f) }
            else if let w = NotesLock.shared.wraps.values.first(where: { $0.fileName == name }) { all[name] = NoteFiles.encode(w) }
        }
        for (name, date) in await disk.write(all) {
            seen[name] = date
            owed.remove(name)
            guard names[name] != nil else { continue }
            // Without iCloud nobody has it yet as long as no device is near: changed there too, both are kept.
            if inCloud || !InstantLink.shared.near.isEmpty { agreed[name] = names[name] }
        }
        if agreed != before { UserDefaults.standard.set(agreed, forKey: Self.agreedKey) }
        let used = Set(store.notes.values.filter { !$0.gone && $0.account == nil }.flatMap(\.files))
        if inCloud, await disk.exchange(used, with: store.disk) { NotePictures.arrived() }
        if inCloud { for (name, date) in await disk.sealOpen() { seen[name] = date } }
    }

    func remove(_ name: String) {
        agreed[name] = nil
        seen[name] = nil
        Task { [disk] in await disk?.remove(name) }
    }

    func removeFile(_ name: String) { Task { [disk] in await disk?.remove("Files/" + name) } }
}

/// Reading and writing there, away from the screen: a file may have to come from the network first. With a `seal` (always
/// in iCloud) everything is encrypted on the way in and read on the way out.
actor NotesCloudDisk {
    struct Found: Sendable { let name: String; let date: Date; let versions: [Data] }

    private let root: URL
    private let seal: CloudBox?
    /// Read, but not encrypted with the key that is used now.
    private var open: Set<String> = []
    /// No key here opens them: they are left as they are. With the dates they had.
    private var locked: [String: Date] = [:]
    /// Pictures known to be encrypted.
    private var checked: Set<String> = []
    init(root: URL, seal: CloudBox? = nil) { (self.root, self.seal) = (root, seal) }

    func prepare() { try? FileManager.default.createDirectory(at: root.appending(path: "Files"), withIntermediateDirectories: true) }

    func look(seen: [String: Date]) -> (names: Set<String>, read: [Found]) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemHasUnresolvedConflictsKey]
        var names: Set<String> = [], read: [Found] = []
        for url in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: keys)) ?? [] {
            guard let name = arrived(url), name.hasSuffix(".json") else { continue }
            names.insert(name)
            guard url.lastPathComponent == name, let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if let status = v.ubiquitousItemDownloadingStatus, status != .current {
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                if status == .notDownloaded { continue }
            }
            let date = v.contentModificationDate ?? .distantPast
            let conflicts = v.ubiquitousItemHasUnresolvedConflicts == true ? NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [] : []
            guard seen[name] != date && locked[name] != date || !conflicts.isEmpty else { continue }
            var versions: [Data] = [], shut = false
            for data in [coordinatedRead(url)] + conflicts.map({ try? Data(contentsOf: $0.url) }) {
                guard let data else { continue }
                guard let seal else { versions.append(data); continue }
                switch seal.open(data, name) {
                case .plain(let d): versions.append(d); open.insert(name)
                case .sealed(let d, let current): versions.append(d); if !current { open.insert(name) }
                case .locked: shut = true
                }
            }
            if shut {
                if seal?.dropsLocked == true { remove(name); names.remove(name) } else { locked[name] = date; open.remove(name) }
                continue
            }
            locked[name] = nil
            for other in conflicts { other.isResolved = true }
            if !conflicts.isEmpty { try? NSFileVersion.removeOtherVersionsOfItem(at: url) }
            if !versions.isEmpty { read.append(Found(name: name, date: date, versions: versions)) }
        }
        return (names, read)
    }

    /// A file still up there may lie here as ".name.icloud": it is asked for.
    private func arrived(_ url: URL) -> String? {
        let name = url.lastPathComponent
        guard name.hasPrefix(".") else { return name }
        guard name.hasSuffix(".icloud") else { return nil }
        let real = String(name.dropFirst().dropLast(".icloud".count))
        try? FileManager.default.startDownloadingUbiquitousItem(at: url.deletingLastPathComponent().appending(path: real))
        return real
    }

    /// Says which were written, with the dates they have there now.
    func write(_ files: [String: Data]) -> [String: Date] {
        var done: [String: Date] = [:]
        for (name, plain) in files where locked[name] == nil {
            guard let data = seal == nil ? plain : seal!.seal(plain, name) else { continue }
            let url = root.appending(path: name)
            var problem: NSError?, failed: (any Error)?
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &problem) { u in
                do { try data.write(to: u, options: .atomic) } catch { failed = error }
            }
            if let e = problem ?? failed.map({ $0 as NSError }) { DebugLog.write("notes: not written to iCloud: \(e)"); continue }
            open.remove(name)
            done[name] = (try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .now
        }
        return done
    }

    func remove(_ name: String) {
        var problem: NSError?
        NSFileCoordinator().coordinate(writingItemAt: root.appending(path: name), options: .forDeleting, error: &problem) { try? FileManager.default.removeItem(at: $0) }
    }

    /// The pictures: up what is missing there, down what is missing here. True when one came down.
    func exchange(_ used: Set<String>, with here: NoteDisk) -> Bool {
        var came = false
        let fm = FileManager.default
        for name in used {
            let mine = here.picture(name), theirs = root.appending(path: "Files/" + name)
            let have = fm.fileExists(atPath: mine.path)
            if fm.fileExists(atPath: theirs.path) {
                guard !have else { continue }
                if let s = try? theirs.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus, s == .notDownloaded {
                    try? fm.startDownloadingUbiquitousItem(at: theirs)
                } else if let data = coordinatedRead(theirs).flatMap({ opened($0, "Files/" + name) }), (try? data.write(to: mine, options: .atomic)) != nil { came = true }
            } else if have {
                if let data = try? Data(contentsOf: mine) { _ = write(["Files/" + name: data]) }
            } else {
                try? fm.startDownloadingUbiquitousItem(at: theirs)
            }
        }
        return came
    }

    private func opened(_ data: Data, _ name: String) -> Data? {
        guard let seal else { return data }
        switch seal.open(data, name) {
        case .plain(let d), .sealed(let d, _): return d
        case .locked: return nil
        }
    }

    /// What was put there by an earlier version of the app, or under another key, is encrypted now, pictures too.
    func sealOpen() -> [String: Date] {
        guard let seal else { return [:] }
        var done: [String: Date] = [:]
        for name in open {
            guard let data = coordinatedRead(root.appending(path: name)), let plain = opened(data, name) else { continue }
            done.merge(write([name: plain])) { $1 }
        }
        let folder = root.appending(path: "Files"), fm = FileManager.default
        for url in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.ubiquitousItemDownloadingStatusKey])) ?? [] {
            guard let bare = arrived(url), !checked.contains(bare), url.lastPathComponent == bare else { continue }
            if let s = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus, s == .notDownloaded {
                try? fm.startDownloadingUbiquitousItem(at: url)
                continue
            }
            guard let file = try? FileHandle(forReadingFrom: url) else { continue }
            let start = try? file.read(upToCount: CloudBox.head)
            try? file.close()
            guard let start else { continue }
            let name = "Files/" + bare
            if !seal.isCurrent(start) {
                guard let data = coordinatedRead(url) else { continue }
                if let plain = opened(data, name) { guard write([name: plain])[name] != nil else { continue } } else if seal.dropsLocked { remove(name) }
            }
            checked.insert(bare)
        }
        if !done.isEmpty { DebugLog.write("seal: \(done.count) files encrypted") }
        return done
    }

    private func coordinatedRead(_ url: URL) -> Data? {
        var out: Data?, problem: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &problem) { out = try? Data(contentsOf: $0) }
        return out
    }
}
