import CryptoKit
import Foundation

/// The device's own calendars, lists and contacts in iCloud, each behind its own switch. The notes
/// have a way of their own (`NotesCloud`). Every event, reminder and person is one file in the app's folder there, with
/// the time it was changed: the later change stays, and what was deleted leaves a file that says so. A switch turned off
/// only stops this: nothing is deleted, neither here nor there.
@MainActor
final class OwnCloud {
    static let shared = OwnCloud()

    enum Part: String, CaseIterable {
        case calendars, reminders, contacts
        @MainActor var on: Bool { ICloudSync.active && OwnPart(rawValue: rawValue)?.carried == true }
    }

    /// One thing as it lies in iCloud.
    fileprivate struct Item: Codable, Sendable {
        /// "calendar", "event", "list", "reminder", "person", "group".
        var kind: String
        var id: String
        /// The calendar or list it is in.
        var home = ""
        /// An .ics, a .vcf, or the name of what has a name only.
        var text = ""
        var color = ""
        var members: [String] = []
        var changed = Date.distantPast
        var gone = false

        var name: String { OwnCloud.hash([kind, home, id]) + ".json" }
        var print: String { gone ? "" : OwnCloud.hash([text, color] + members.sorted()) }
        var part: Part {
            switch kind {
            case "calendar", "event": .calendars
            case "list", "reminder": .reminders
            default: .contacts
            }
        }
        var holds: Bool { kind == "calendar" || kind == "list" || kind == "group" }

        /// The same for two things that differ in nothing but the number they were given: one event imported on two devices.
        var likeness: String {
            let own = ["UID", "DTSTAMP", "CREATED", "LAST-MODIFIED", "PRODID", "SEQUENCE", "REV", "X-GRYONIX"]
            let lines = text.split(whereSeparator: \.isNewline).filter { l in !own.contains { l.hasPrefix($0) } }.map(String.init).sorted()
            return OwnCloud.hash([kind] + lines)
        }
    }

    /// What this device knows of a thing: how it looked last, when it was changed, and which change lies in iCloud.
    private struct Known: Codable, Sendable {
        var kind, id, home, print: String
        var changed: Date
        var sent: Date?
        var gone = false
    }

    nonisolated static func hash(_ parts: [String]) -> String {
        SHA256.hash(data: Data(parts.joined(separator: "\u{1}").utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static let file = URL.applicationSupportDirectory.appending(path: "own-cloud.json")
    private var known: [String: Known] = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Known].self, from: $0) } ?? [:]
    private var disk: NotesCloudDisk?
    /// Whether that is iCloud, or a folder of this device alone, from which devices connected by QR code are told.
    private var inCloud = false
    private var place = ""
    private var query: NSMetadataQuery?
    private var seen: [String: Date] = [:]
    private var reading: Set<Part> = []
    private var started = false, connecting = false, running = false, again = false
    private var waiting: Task<Void, Never>?
    /// A file and where it is from: a device near by its id, or the folder.
    private struct Came: Sendable { var file: NotesCloudDisk.Found; var from: String?; var cloudy = true }
    /// What a device near brought directly, and the names of it: when it has iCloud too, that device puts them there.
    private var direct: [Came] = [], brought: Set<String> = []
    /// Of a calendar that has not come yet.
    private var early: [String: Came] = [:]
    /// What the devices near said they have.
    private var theirs: [String: Set<String>] = [:]

    /// `cloudy`: that device has iCloud itself.
    func came(_ files: [String: Data], from id: String, cloudy: Bool) {
        #if DEBUG
        if LinkTest.port != nil {
            DebugLog.write("LINKTEST came \(files.count) at \(Int(Date.now.timeIntervalSince1970 * 1000))")
            Task { try? await Task.sleep(for: .milliseconds(700)); DebugLog.write("LINKTEST events here \(LinkTest.here())") }
        }
        #endif
        direct += files.map { Came(file: .init(name: $0.key, date: .distantPast, versions: [$0.value]), from: id, cloudy: cloudy) }
        Task { await sync() }
    }

    /// The app is there, or a switch was touched.
    func returned() {
        if !started {
            started = true
            NotificationCenter.default.addObserver(forName: .NSUbiquityIdentityDidChange, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { OwnCloud.shared.anotherPerson() }
            }
        }
        let on = Set(Part.allCases.filter(\.on))
        // What came while a switch was off has to be read now.
        if !on.isSubset(of: reading) { seen = [:] }
        reading = on
        if disk != nil, place != ICloudSync.place { disconnect() }
        if on.isEmpty { disconnect() } else if disk == nil { Task { await connect() } } else { changed() }
    }

    /// Something of the device's own was changed, or something came.
    func changed() {
        guard disk != nil else { return }
        waiting?.cancel()
        waiting = Task {
            try? await Task.sleep(for: InstantLink.shared.near.isEmpty ? .seconds(1) : .milliseconds(60))
            if !Task.isCancelled { await sync() }
        }
    }

    private func connect() async {
        guard !connecting else { return }
        connecting = true
        defer { connecting = false }
        let cloud = ICloudSync.cloud, place = ICloudSync.place, box = cloud ? CloudSeal.shared.box : nil
        guard let root = await Self.root(), !reading.isEmpty else { return }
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
                MainActor.assumeIsolated { OwnCloud.shared.changed() }
            }
        }
        q.start()
        query = q
        await sync()
        // The key came meanwhile.
        if self.place != ICloudSync.place { returned() }
    }

    private func disconnect() {
        query?.stop()
        query = nil
        disk = nil
        seen = [:]
    }

    /// Another Apple Account: with that one nothing has been agreed yet.
    private func anotherPerson() {
        known = [:]
        Task { await keep() }
        disconnect()
        returned()
    }

    private static func root() async -> URL? {
        #if DEBUG
        if let at = UserDefaults.standard.string(forKey: "gmOwnCloud") { return URL(fileURLWithPath: at, isDirectory: true) }
        #endif
        let alone = ICloudSync.linked ? URL.applicationSupportDirectory.appending(path: "Link/Own", directoryHint: .isDirectory) : nil
        guard ICloudSync.cloud, Bundle.main.bundleIdentifier?.hasPrefix("com.example.") != true else { return alone }
        let id = ICloudSync.containerID
        return await Task.detached(priority: .utility) {
            FileManager.default.url(forUbiquityContainerIdentifier: id)?.appending(path: "Own", directoryHint: .isDirectory)
        }.value ?? alone
    }

    // MARK: Both ways

    /// Everything there is here, of the parts that are on, by its file's name, and how it looks. Nil when it could not be
    /// read: that is not "nothing". Thousands of files: never on the main thread, where every change made the app stand
    /// still.
    private struct Mine: Sendable { var items: [String: Item] = [:], prints: [String: String] = [:] }

    private func here(_ all: Set<Part>? = nil) async -> Mine? {
        let parts = all ?? reading, engine = MailStore.shared.engine
        let cards = parts.contains(.contacts) ? ContactsMail.shared.ownCards : [:], groups = parts.contains(.contacts) ? ContactsMail.shared.ownLists : [:]
        return await Task.detached(priority: .userInitiated) { () -> Mine? in
            var out = Mine()
            func add(_ i: Item) { let name = i.name; out.items[name] = i; out.prints[name] = i.print }
            do {
                for list in try engine.ownLists() where parts.contains(list.todos ? .reminders : .calendars) {
                    add(Item(kind: list.todos ? "list" : "calendar", id: list.id, text: list.name, color: list.color))
                    for f in try engine.ownFiles(list: list.id) { add(Item(kind: list.todos ? "reminder" : "event", id: f.href, home: list.id, text: f.ics)) }
                }
            } catch {
                DebugLog.write("own cloud: not read: \(error)")
                return nil
            }
            for (id, card) in cards { add(Item(kind: "person", id: id, text: card)) }
            for (id, g) in groups { add(Item(kind: "group", id: id, text: g.name, members: Array(g.members))) }
            return out
        }.value
    }

    /// What there is here and when it was changed, for a device that comes near.
    func index() async -> [String: Date] {
        await sync()
        return known.filter { reading.contains(Item(kind: $0.value.kind, id: "").part) }.mapValues(\.changed)
    }

    /// Of theirs, what is newer than here.
    func wanted(_ index: [String: Date], of id: String) -> [String] {
        theirs[id] = Set(index.keys)
        return disk == nil ? [] : index.filter { $0.value.timeIntervalSince(known[$0.key]?.changed ?? .distantPast) > 0.002 }.map(\.key)
    }

    func files(_ names: [String]) async -> [String: Data] {
        guard !names.isEmpty, let mine = await here() else { return [:] }
        return await encoded(names, mine)
    }

    private func encoded(_ names: [String], _ mine: Mine) async -> [String: Data] {
        let some = names.compactMap { n in known[n].map { (n, $0) } }
        return await Task.detached(priority: .userInitiated) {
            var out: [String: Data] = [:]
            for (name, k) in some {
                var i = mine.items[name] ?? Item(kind: k.kind, id: k.id, home: k.home, gone: true)
                guard k.gone == i.gone else { continue }
                i.changed = k.changed
                out[name] = try? JSONEncoder().encode(i)
            }
            return out
        }.value
    }

    /// What is to be done, thought out away from the main thread.
    private struct Plan: Sendable {
        var known: [String: Known]
        var take: [(item: Item, came: Came)] = []
        /// Things here that came in from the other side under another number: by the name of that one.
        var twins: [String: String] = [:]
        var seen: [String: Date] = [:], forget: [String] = []
        var again = false
    }

    nonisolated private static func plan(_ mine: Mine, _ was: [String: Known], _ parts: Set<Part>, _ read: [Came], theirs: [String: Set<String>]) -> Plan {
        var plan = Plan(known: was), now = Date.now
        // Whole milliseconds, as they are written.
        now = Date(timeIntervalSince1970: (now.timeIntervalSince1970 * 1000).rounded() / 1000)
        // A database that is suddenly empty was lost, not emptied: everything comes down again.
        for part in parts {
            let had = plan.known.filter { !$0.value.gone && Item(kind: $0.value.kind, id: "").part == part }
            if had.count > 5, !mine.items.values.contains(where: { $0.part == part && !$0.holds }), had.contains(where: { !Item(kind: $0.value.kind, id: "").holds }) {
                DebugLog.write("own cloud: \(part.rawValue) is empty here, read again")
                had.keys.forEach { plan.known[$0] = nil; plan.forget.append($0) }
                plan.again = true
            }
        }
        for (name, i) in mine.items {
            guard let k = plan.known[name], let print = mine.prints[name] else { continue }
            if k.print != print || k.gone { plan.known[name] = Known(kind: i.kind, id: i.id, home: i.home, print: print, changed: max(now, k.changed.addingTimeInterval(0.003)), sent: k.sent) }
        }
        for (name, k) in plan.known where !k.gone && mine.items[name] == nil && parts.contains(Item(kind: k.kind, id: "").part) {
            plan.known[name] = Known(kind: k.kind, id: k.id, home: k.home, print: "", changed: max(now, k.changed.addingTimeInterval(0.003)), sent: k.sent, gone: true)
        }
        // Of several versions of one thing the last is enough.
        var best: [String: (item: Item, came: Came)] = [:]
        for c in read {
            for i in c.file.versions.compactMap({ try? JSONDecoder().decode(Item.self, from: $0) }) where i.name == c.file.name {
                // Of a part that is off: read when it is on again.
                guard parts.contains(i.part) else { continue }
                if c.file.date != .distantPast { plan.seen[c.file.name] = c.file.date }
                if let b = best[c.file.name], b.item.changed > i.changed || b.item.changed == i.changed && b.item.print >= i.print { continue }
                best[c.file.name] = (i, c)
            }
        }
        for (name, b) in best {
            let k = plan.known[name], later = k.map { $0.changed.timeIntervalSince(b.item.changed) } ?? -.infinity
            if abs(later) <= 0.002, let k {
                // The same moment on both: the same thing, else both choose the same one. Two devices that met told each other for ever.
                let print = b.item.print
                if print > k.print { plan.take.append(b) } else if b.came.from == nil || b.came.cloudy { plan.known[name]!.sent = print == k.print ? k.changed : b.item.changed }
            } else if later > 0 { if b.came.from == nil { plan.known[name]?.sent = b.item.changed } } else { plan.take.append(b) }
        }
        plan.take.sort { ($0.item.holds ? 0 : 1, $0.item.changed) < ($1.item.holds ? 0 : 1, $1.item.changed) }

        // New to this device, and the very same is here under another number that the other side does not know: imported on
        // both. One of the two goes, on each device its own and only when it is the one to go, so that both agree.
        let new = plan.take.filter { b in !b.item.gone && was[b.item.name] == nil && mine.items[b.item.name] == nil && theirs[b.came.from ?? ""] != nil }
        guard !new.isEmpty else { return plan }
        // The names of these two are the same in every language of the app, so what differs is the look: by the name alone.
        func look(_ i: Item) -> String { i.holds ? hash([i.kind, i.text]) : i.likeness }
        let fixed = ["main", "reminders"]
        func first(_ a: Item, _ b: Item) -> Bool { (fixed.contains(a.id) ? 0 : 1, a.name) < (fixed.contains(b.id) ? 0 : 1, b.name) }
        var alike = Dictionary(grouping: mine.items.values.filter { !$0.gone }, by: look)
        for b in new {
            let l = look(b.item)
            guard let i = alike[l]?.firstIndex(where: { theirs[b.came.from ?? ""]?.contains($0.name) == false && !($0.holds && fixed.contains($0.id)) }) else { continue }
            let own = alike[l]!.remove(at: i)
            if first(b.item, own) { plan.twins[own.name] = b.item.name }
        }
        return plan
    }

    private func sync() async {
        guard let disk, !reading.isEmpty else { direct = []; return }
        if running { again = true; return }
        running = true
        defer {
            running = false
            if again { again = false; changed() }
        }
        await ContactsMail.shared.load()
        let there = await disk.look(seen: seen)
        let came = direct, cloud = inCloud
        direct = []
        let read = there.read.map { Came(file: $0, from: nil) } + early.values + came
        early = [:]
        guard var mine = await here(), self.disk === disk else { direct = came + direct; return }
        let was = known, parts = reading, base = mine
        var theirs = theirs
        if cloud { theirs[""] = there.names }
        let others = theirs
        let plan = await Task.detached(priority: .userInitiated) { Self.plan(base, was, parts, read, theirs: others) }.value
        guard self.disk === disk else { direct = came + direct; return }
        known = plan.known
        for name in plan.forget { seen[name] = nil }
        seen.merge(plan.seen) { $1 }
        if plan.again { again = true }
        for c in came { if let id = c.from { self.theirs[id]?.insert(c.file.name) }; if c.cloudy { brought.insert(c.file.name) } }

        let (taken, put) = await adopt(plan.take, &mine)
        let dropped = await drop(plan.twins.filter { put.contains($0.value) }, &mine)

        for (name, i) in mine.items where known[name] == nil {
            // It lies there, and has not come down yet: that is read first.
            if there.names.contains(name) { continue }
            known[name] = Known(kind: i.kind, id: i.id, home: i.home, print: mine.prints[name] ?? i.print, changed: Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 * 1000).rounded() / 1000))
        }
        // Brought by a device that has no iCloud: this one passes it on there.
        let pass = Set(taken.filter { $0.from != nil && !$0.cloudy }.map(\.file.name))
        let up = known.filter { name, k in
            parts.contains(Item(kind: k.kind, id: "").part) && (k.sent != k.changed || !there.names.contains(name) && !brought.contains(name))
                && !(k.gone && !there.names.contains(name) && k.sent == nil && !pass.contains(name) && !dropped.contains(name))
        }.map(\.key)
        let files = await encoded(up, mine)
        InstantLink.shared.say(own: files.filter { !pass.contains($0.key) })
        // And what iCloud brought goes on to the devices without it, what one near brought to those that cannot hear it.
        let on = await encoded(taken.map(\.file.name), mine)
        for c in taken { if let data = on[c.file.name] { relay[c.from ?? "", default: [:]][c.file.name] = data } }
        for (from, files) in relay { InstantLink.shared.say(own: files, from: from.isEmpty ? nil : from) }
        relay = [:]
        for (name, date) in await disk.write(files) {
            seen[name] = date
            if let changed = known[name]?.changed { known[name]?.sent = changed }
        }
        if cloud { for (name, date) in await disk.sealOpen() { seen[name] = date } }
        await keep()
        if !taken.isEmpty || !files.isEmpty || !dropped.isEmpty { DebugLog.write("own cloud: \(taken.count) came, \(files.count) went, \(dropped.count) twins") }
    }

    private var relay: [String: [String: Data]] = [:]

    // MARK: Copies from before

    /// What was taken out as a copy, to be brought back.
    nonisolated private static let bin = URL.applicationSupportDirectory.appending(path: "own-copies.json")
    static var canBringBack: Bool { FileManager.default.fileExists(atPath: bin.path) }

    /// Events, reminders and people that are here twice and differ in nothing: each with the one that stays. In two
    /// calendars only when it is one and the same event, for one may be written into two on purpose.
    func copies() async -> [String: String] {
        await ContactsMail.shared.load()
        guard let mine = await here(Set(Part.allCases)) else { return [:] }
        return await Task.detached(priority: .userInitiated) { Self.copies(mine) }.value
    }

    nonisolated private static func copies(_ mine: Mine) -> [String: String] {
        func line(_ i: Item, _ key: String) -> String { i.text.split(whereSeparator: \.isNewline).first { $0.hasPrefix(key) }.map(String.init) ?? "" }
        func place(_ i: Item) -> String { line(i, "UID:").replacingOccurrences(of: "UID:apple-", with: "UID:") }
        var out: [String: String] = [:]
        for group in Dictionary(grouping: mine.items.values.filter { !$0.holds }, by: \.likeness).values where group.count > 1 {
            var stay: [Item] = []
            for i in group.sorted(by: { $0.name < $1.name }) {
                // "Milk" written down twice without a day is two bottles.
                let same = stay.first { s in
                    (s.home == i.home || place(s) == place(i)) && (i.kind != "reminder" || !line(i, "DUE").isEmpty || line(s, "CREATED") == line(i, "CREATED") && !line(i, "CREATED").isEmpty || place(s) == place(i))
                }
                if let same { out[i.name] = same.name } else { stay.append(i) }
            }
        }
        return out
    }

    /// How many went.
    func removeCopies(_ twins: [String: String]) async -> Int {
        while running { try? await Task.sleep(for: .milliseconds(100)) }
        running = true
        defer { running = false; changed() }
        guard var mine = await here(Set(Part.allCases)) else { return 0 }
        let still = Self.copies(mine).filter { twins[$0.key] != nil }, items = still.keys.compactMap { mine.items[$0] }
        guard !items.isEmpty, let data = try? JSONEncoder().encode(items), (try? data.write(to: Self.bin, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil else { return 0 }
        let gone = await drop(still, &mine)
        await keep()
        return gone.count
    }

    func bringBack() async {
        guard let items = (try? Data(contentsOf: Self.bin)).flatMap({ try? JSONDecoder().decode([Item].self, from: $0) }) else { return }
        let engine = MailStore.shared.engine
        let changes = items.filter { $0.kind != "person" }.map { OwnChange(list: $0.home, href: $0.id, was: nil, now: $0.text) }
        _ = await Task.detached { try? engine.ownChange(all: changes) }.value
        await ContactsMail.shared.adopt(cards: Dictionary(uniqueKeysWithValues: items.filter { $0.kind == "person" }.map { ($0.id, Optional($0.text)) }), lists: [:])
        try? FileManager.default.removeItem(at: Self.bin)
        show(items)
        changed()
    }

    /// Puts in what came. The calendars and lists first, for the others lie in them. What came of it, and the names.
    private func adopt(_ take: [(item: Item, came: Came)], _ mine: inout Mine) async -> (taken: [Came], put: Set<String>) {
        guard !take.isEmpty else { return ([], []) }
        let engine = MailStore.shared.engine
        var cards: [String: String?] = [:], groups: [String: ContactsMail.Group?] = [:], changes: [OwnChange] = [], files: [(item: Item, came: Came)] = []
        var done: [(item: Item, came: Came)] = []
        for t in take {
            let i = t.item
            switch i.kind {
            case "calendar", "list":
                do {
                    if i.gone { try engine.ownDropList(id: i.id) } else { try engine.ownPutList(list: OwnList(id: i.id, name: i.text, color: i.color, todos: i.kind == "list")) }
                    done.append(t)
                } catch {
                    DebugLog.write("own cloud: not put in: \(error)")
                    seen[i.name] = nil
                }
            case "event", "reminder":
                changes.append(OwnChange(list: i.home, href: i.id, was: mine.items[i.name]?.text, now: i.gone ? nil : i.text))
                files.append(t)
            case "person":
                // Changed here since it was read: looked at once more.
                guard ContactsMail.shared.ownCards[i.id] == mine.items[i.name]?.text else { again = true; seen[i.name] = nil; if t.came.from != nil { direct.append(t.came) }; continue }
                cards.updateValue(i.gone ? nil : i.text, forKey: i.id)
                done.append(t)
            case "group":
                groups.updateValue(i.gone ? nil : .init(name: i.text, members: Set(i.members)), forKey: i.id)
                done.append(t)
            // Of a newer version of the app.
            default: continue
            }
        }
        if !changes.isEmpty {
            let all = changes
            let out = await Task.detached(priority: .userInitiated) { Result { try engine.ownChange(all: all) } }.value
            switch out {
            case .success(let what):
                for (t, w) in zip(files, what) {
                    switch w {
                    case .done: done.append(t)
                    case .noList: early[t.item.name] = t.came
                    case .other:
                        again = true
                        seen[t.item.name] = nil
                        if t.came.from != nil { direct.append(t.came) }
                    }
                }
            case .failure(let error):
                DebugLog.write("own cloud: not put in: \(error)")
                for t in files { seen[t.item.name] = nil; if t.came.from != nil { direct.append(t.came) } }
            }
        }
        for (i, came) in done {
            let print = i.print
            known[i.name] = Known(kind: i.kind, id: i.id, home: i.home, print: print, changed: i.changed, sent: came.from == nil || came.cloudy || !inCloud ? i.changed : nil, gone: i.gone)
            mine.items[i.name] = i.gone ? nil : i
            mine.prints[i.name] = i.gone ? nil : print
        }
        await ContactsMail.shared.adopt(cards: cards, lists: groups)
        show(done.map(\.item))
        return (done.map(\.came), Set(done.filter { !$0.item.gone }.map(\.item.name)))
    }

    /// Only what is here is read again: asking all the servers for every event that came made it slow.
    private func show(_ items: [Item]) {
        if items.contains(where: { $0.part == .calendars }) { CalendarStore.shared.ownCame() }
        if items.contains(where: { $0.part == .reminders }) { RemindersStore.shared.reloadSoon(told: false) }
    }

    /// Takes out what is here twice now, by the names of both: ours, and the one that stays.
    private func drop(_ twins: [String: String], _ mine: inout Mine) async -> Set<String> {
        guard !twins.isEmpty else { return [] }
        let engine = MailStore.shared.engine
        var changes: [OwnChange] = [], cards: [String: String?] = [:], groups = ContactsMail.shared.ownLists, lists: [Item] = [], gone: [Item] = [], moved: [Item] = []
        for (ours, other) in twins {
            guard let i = mine.items[ours], let stays = mine.items[other] else { continue }
            switch i.kind {
            case "event", "reminder": changes.append(OwnChange(list: i.home, href: i.id, was: i.text, now: nil)); gone.append(i)
            case "person":
                cards.updateValue(nil, forKey: i.id); gone.append(i)
                for (id, g) in groups where g.members.contains(i.id) { groups[id] = .init(name: g.name, members: g.members.subtracting([i.id]).union([stays.id])) }
            case "group":
                groups[stays.id] = .init(name: stays.text, members: Set(stays.members).union(i.members))
                groups[i.id] = nil; gone.append(i)
            default:
                // What lies in it moves over first.
                for f in mine.items.values where !f.holds && f.home == i.id && twins[f.name] == nil {
                    var there = f
                    there.home = stays.id
                    if mine.items[there.name] == nil { changes.append(OwnChange(list: stays.id, href: f.id, was: nil, now: f.text)); moved.append(there) }
                    changes.append(OwnChange(list: i.id, href: f.id, was: f.text, now: nil)); gone.append(f)
                }
                lists.append(i); gone.append(i)
            }
        }
        let all = changes, drops = lists.map(\.id)
        let fine = await Task.detached(priority: .userInitiated) { () -> Bool in
            do {
                // Something was changed in the meantime: nothing more is taken out, it is looked at again.
                if try engine.ownChange(all: all).contains(where: { $0 != .done }) { return false }
                for id in drops { try engine.ownDropList(id: id) }
                return true
            } catch { DebugLog.write("own cloud: twins stay: \(error)"); return false }
        }.value
        guard fine else { again = true; return [] }
        if !cards.isEmpty || gone.contains(where: { $0.kind == "group" }) {
            var to = groups.mapValues { Optional($0) }
            for i in gone where i.kind == "group" { to.updateValue(nil, forKey: i.id) }
            await ContactsMail.shared.adopt(cards: cards, lists: to)
        }
        let now = Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 * 1000).rounded() / 1000)
        for i in gone {
            known[i.name] = Known(kind: i.kind, id: i.id, home: i.home, print: "", changed: now, sent: known[i.name]?.sent, gone: true)
            mine.items[i.name] = nil
            mine.prints[i.name] = nil
        }
        // Very old: one of the same name from the other side is the one that counts.
        for i in moved {
            known[i.name] = Known(kind: i.kind, id: i.id, home: i.home, print: i.print, changed: Date(timeIntervalSince1970: 1))
            mine.items[i.name] = i
            mine.prints[i.name] = i.print
        }
        show(gone)
        return Set(gone.map(\.name))
    }

    private func keep() async {
        let all = known
        await Task.detached(priority: .utility) {
            do { try JSONEncoder().encode(all).write(to: Self.file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) } catch { DebugLog.write("own cloud: not kept: \(error)") }
        }.value
    }
}

#if DEBUG
extension OwnCloud {
    /// `-gmSyncTest YES`: made-up things only, nothing of the device is touched.
    static func test() {
        guard UserDefaults.standard.bool(forKey: "gmSyncTest") else { return }
        func say(_ what: String, _ ok: Bool) { print("SYNC", ok ? "ok  " : "FAIL", what) }
        func event(_ uid: String, _ home: String, _ title: String, _ at: Double = 1000) -> Item {
            Item(kind: "event", id: "local/\(uid).ics", home: home, text: "BEGIN:VEVENT\r\nUID:\(uid)\r\nDTSTAMP:\(uid)\r\nSUMMARY:\(title)\r\nEND:VEVENT", changed: Date(timeIntervalSince1970: at))
        }
        func mine(_ all: [Item]) -> Mine { Mine(items: Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) }), prints: Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0.print) })) }
        func known(_ all: [Item]) -> [String: Known] { Dictionary(uniqueKeysWithValues: all.map { ($0.name, Known(kind: $0.kind, id: $0.id, home: $0.home, print: $0.print, changed: $0.changed, sent: $0.changed)) }) }
        func came(_ all: [Item]) -> [Came] { all.map { Came(file: .init(name: $0.name, date: .distantPast, versions: [try! JSONEncoder().encode($0)]), from: "b") } }
        func meet(_ here: [Item], _ there: [Item]) -> Plan { plan(mine(here), known(here), Set(Part.allCases), came(there), theirs: ["b": Set(there.map(\.name))]) }

        let a = event("A", "x", "Dentist"), b = event("B", "y", "Dentist"), other = event("C", "y", "Cinema")
        let one = meet([a], [b, other]), two = meet([b, other], [a])
        say("the same event imported on two devices: one of the two goes, on one side only", one.twins.count + two.twins.count == 1)
        say("and the other event stays", !one.twins.values.contains(other.name) && !two.twins.keys.contains(other.name))
        say("known to the other side, nothing goes", plan(mine([a]), known([a]), Set(Part.allCases), came([b]), theirs: ["b": [a.name, b.name]]).twins.isEmpty)
        let milk = (0..<3).map { event("m\($0)", "x", "Milk") }, bread = (0..<2).map { event("n\($0)", "y", "Milk") }
        say("three alike here and two there leave three", { let p = meet(milk, bread), q = meet(bread, milk); return p.twins.count + q.twins.count == 2 }())
        let cal = Item(kind: "calendar", id: "aa", text: "Home"), cal2 = Item(kind: "calendar", id: "bb", text: "Home"), main = Item(kind: "calendar", id: "main", text: "Home")
        say("two calendars of one name become one", meet([cal], [cal2]).twins.count + meet([cal2], [cal]).twins.count == 1)
        say("the app's first calendar never goes", meet([main], [cal]).twins.isEmpty && meet([cal], [main]).twins.count == 1)
        say("copies here: the same twice in one calendar, once is left", copies(mine([event("p", "x", "Lunch"), event("q", "x", "Lunch"), event("r", "x", "Tea")])).count == 1)
        say("copies here: in two calendars only the very same event", copies(mine([event("p", "x", "Lunch"), event("q", "y", "Lunch")])).isEmpty && copies(mine([event("p", "x", "Lunch"), event("p", "y", "Lunch")])).count == 1)
        var old = a, new = a
        old.text = "old"; old.changed = Date(timeIntervalSince1970: 500)
        new.text = "new"; new.changed = Date(timeIntervalSince1970: 2000)
        say("an old version that comes late changes nothing", meet([a], [old]).take.isEmpty)
        say("of several versions the last is taken, once", { let p = plan(mine([a]), known([a]), Set(Part.allCases), came([new]) + came([old]), theirs: [:]); return p.take.count == 1 && p.take[0].item.text == "new" }())

        // Notes: written on the Mac, seen on the phone, and an old version comes by way of iCloud.
        var n = Note(); n.lines = [NoteLine(.title, "One")]; n.changed = Date(timeIntervalSince1970: 1000)
        let first = n
        n.lines = [NoteLine(.title, "One two")]; n.touch(by: "mac"); let second = n
        n.lines = [NoteLine(.title, "One two three")]; n.touch(by: "mac"); let third = n
        func kept(_ o: NoteMerge.Outcome) -> Bool { if case .keep = o { true } else { false } }
        func taken(_ o: NoteMerge.Outcome) -> Bool { if case .take = o { true } else { false } }
        say("notes: a newer one is taken", taken(NoteMerge.decide(ours: first, theirs: third, agreed: first.changed)) && taken(NoteMerge.decide(ours: second, theirs: third, agreed: nil)))
        say("notes: an old one that comes late is left", kept(NoteMerge.decide(ours: third, theirs: second, agreed: third.changed)) && kept(NoteMerge.decide(ours: third, theirs: first, agreed: nil)))
        var typing = third; typing.lines = [NoteLine(.title, "One two three four")]; typing.touch(by: "phone")
        say("notes: also while it is being written: no copy", kept(NoteMerge.decide(ours: typing, theirs: second, agreed: third.changed)))
        var apart = second; apart.lines = [NoteLine(.title, "Else")]; apart.touch(by: "pad")
        let x = NoteMerge.decide(ours: typing, theirs: apart, agreed: nil), y = NoteMerge.decide(ours: apart, theirs: typing, agreed: nil)
        if case .both(let p, let q) = x, case .both(let r, let s) = y {
            say("notes: really written on both: one copy, the same on each", p == r && q == s)
            say("notes: and it is settled then", { if case .same = NoteMerge.decide(ours: p, theirs: r, agreed: nil) { true } else { false } }() && kept(NoteMerge.decide(ours: p, theirs: apart, agreed: nil)) && kept(NoteMerge.decide(ours: p, theirs: typing, agreed: nil)))
        } else { say("notes: really written on both are both kept", false) }
        exit(0)
    }
}
#endif
