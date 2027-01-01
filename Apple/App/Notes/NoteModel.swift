import Foundation

/// A note as it is kept: paragraphs with their kind, and the words of each with their look. Written as JSON, one
/// file per note, so that two devices never write into the same file unless they change the same note.
struct Note: Codable, Identifiable, Hashable, Sendable {
    var id = UUID().uuidString
    var folder = NoteFolder.first
    /// The mailbox it lies in; nil for a note of the app's own, which goes to iCloud.
    var account: String?
    var lines: [NoteLine] = []
    var created = Date.now
    /// The last change of the words: what the lists show and sort by.
    var modified = Date.now
    /// The last change of anything, the folder and the pin too: what decides between two devices.
    var changed = Date.now
    var pinned = false
    /// In "Recently Deleted" since then.
    var deleted: Date?
    /// Deleted for good. The file stays for a while without its words, so that the other devices learn of it.
    var gone = false
    /// Lines or squares behind the text.
    var paper: NotePaper?
    /// A light page although the device is dark.
    var light: Bool?
    /// The words of a locked note, encrypted (`NotesLock`); `lines` then holds the title alone, as in Apple's Notes.
    var sealed: Data?
    /// The files that belong to the encrypted words: named here, so that they are kept and go to iCloud.
    var sealedFiles: [String]?
    /// The last change of each device that is in this version, in milliseconds. It tells an old version that comes late
    /// from one that was written without knowing ours; by the time alone every late one became a copy.
    var marks: [String: Double]?

    /// The marks of a version from before there were any: it is where they all began.
    var known: [String: Double] { marks ?? ["": (changed.timeIntervalSince1970 * 1000).rounded()] }

    mutating func touch(by device: String) {
        var m = known
        // The clock may have been put back.
        let now = max(Date.now.timeIntervalSince1970 * 1000, (m.values.max() ?? 0) + 3).rounded()
        m[device] = now
        marks = m
        changed = Date(timeIntervalSince1970: now / 1000)
    }

    var isLocked: Bool { sealed != nil }

    /// The first words of the note, as in Apple's Notes.
    var title: String {
        lines.lazy.map(\.text).first { !$0.isEmpty } ?? ""
    }

    /// What stands under the title in a list.
    var preview: String {
        var seenTitle = false
        for line in lines {
            let words = line.kind == .table ? line.cells?.joined().first { !$0.isEmpty } ?? "" : line.text
            if words.isEmpty { continue }
            if seenTitle { return words }
            seenTitle = true
        }
        return ""
    }

    var isEmpty: Bool { sealed == nil && lines.allSatisfy { $0.text.isEmpty && !$0.kind.isBlock } }
    var plainText: String { lines.map(\.marked).joined(separator: "\n") }
    var files: [String] { lines.compactMap(\.file) + (sealedFiles ?? []) }
    var hasChecks: Bool { lines.contains { $0.kind == .check } }
    /// Something is still to be ticked.
    var hasOpenChecks: Bool { lines.contains { $0.kind == .check && !$0.done && !$0.text.isEmpty } }

    /// Every word asked for is somewhere in the note, whatever the case and the accents.
    func has(_ words: [String]) -> Bool {
        let text = lines.map(\.words).joined(separator: "\n")
        return words.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}

struct NoteFolder: Codable, Identifiable, Hashable, Sendable {
    /// The folder that is always there.
    static let first = "notes"
    /// The place of a mailbox's notes in the lists; not a folder that is kept anywhere.
    static func mail(_ account: String) -> String { "mail|" + account }
    static func account(_ folder: String) -> String? { folder.hasPrefix("mail|") ? String(folder.dropFirst(5)) : nil }

    var id = UUID().uuidString
    var name = ""
    var order = Date.now
    var changed = Date.now
    var gone = false
    /// The folder it lies in; nil at the top.
    var parent: String?
    /// A smart folder: it holds no notes, it finds them.
    var filter: NoteFilter?
    /// Groups by date in this folder; nil is as the settings say.
    var byDate: Bool?
    var sort: String?
    /// The other way round: the oldest first, or from Z to A.
    var turned: Bool?

    private enum CodingKeys: String, CodingKey { case id, name, order, changed, gone, parent, filter, byDate, sort, turned }
}

/// What a smart folder looks for, as in Apple's Notes.
struct NoteFilter: Codable, Hashable, Sendable {
    enum When: String, Codable, CaseIterable, Sendable { case today, yesterday, week, month, months3, year }
    enum Checks: String, Codable, CaseIterable, Sendable { case any, open, done }
    enum Things: String, Codable, CaseIterable, Sendable { case any, pictures, scans, drawings, files, audio, tables, links }

    /// Any of the filters is enough; otherwise all of them must fit.
    var any: Bool?
    var tags: [String]?
    var anyTag: Bool?
    var created: When?
    var edited: When?
    var checks: Checks?
    var things: Things?
    var folders: [String]?
    var pinned: Bool?
    var locked: Bool?

    init(tags: [String]? = nil) { self.tags = tags }

    var isEmpty: Bool { tags?.isEmpty != false && created == nil && edited == nil && checks == nil && things == nil && folders?.isEmpty != false && pinned == nil && locked == nil }

    func fits(_ n: Note, tags has: [String], home: String, now: Date = .now) -> Bool {
        var said: [Bool] = []
        if let tags, !tags.isEmpty { said.append(anyTag == true ? tags.contains { has.contains($0) } : tags.allSatisfy { has.contains($0) }) }
        if let created { said.append(created.has(n.created, now)) }
        if let edited { said.append(edited.has(n.modified, now)) }
        if let checks {
            let ok = switch checks {
            case .any: n.hasChecks
            case .open: n.hasOpenChecks
            case .done: n.lines.contains { $0.kind == .check && $0.done }
            }
            said.append(ok)
        }
        if let things { said.append(n.lines.contains { things.has($0) }) }
        if let folders, !folders.isEmpty { said.append(folders.contains(home)) }
        if let pinned { said.append(n.pinned == pinned) }
        if let locked { said.append(n.isLocked == locked) }
        if said.isEmpty { return false }
        return any == true ? said.contains(true) : !said.contains(false)
    }
}

/// What the empty search field offers, as in Apple's app: the notes of one kind.
enum NoteKind: String, CaseIterable, Identifiable {
    case locked, checks, tags, drawings, scans, attachments
    var id: String { rawValue }

    var title: String {
        switch self {
        case .locked: String(localized: "Защищённые заметки")
        case .checks: String(localized: "Заметки с контрольными списками")
        case .tags: String(localized: "Заметки с тегами")
        case .drawings: String(localized: "Заметки с рисунками")
        case .scans: String(localized: "Заметки с отсканированными документами")
        case .attachments: String(localized: "Заметки с вложениями")
        }
    }
    /// In the search field there is room for a word.
    var short: String {
        switch self {
        case .locked: String(localized: "Защищённые")
        case .checks: String(localized: "Перечни")
        case .tags: String(localized: "Теги")
        case .drawings: String(localized: "Рисунки")
        case .scans: String(localized: "Сканы")
        case .attachments: String(localized: "Вложения")
        }
    }
    var symbol: String {
        switch self {
        case .locked: "lock"
        case .checks: "checklist"
        case .tags: "number"
        case .drawings: "pencil.tip.crop.circle"
        case .scans: "document.viewfinder"
        case .attachments: "paperclip"
        }
    }
    @MainActor func has(_ n: Note) -> Bool {
        switch self {
        case .locked: n.isLocked
        case .checks: n.hasChecks
        case .tags: !NotesStore.shared.tags(of: n).isEmpty
        case .drawings: n.lines.contains { NoteFilter.Things.drawings.has($0) }
        case .scans: n.lines.contains { NoteFilter.Things.scans.has($0) }
        case .attachments: n.lines.contains { NoteFilter.Things.any.has($0) }
        }
    }
}

extension NoteFilter.When {
    func has(_ d: Date, _ now: Date) -> Bool {
        let cal = Calendar.current, today = cal.startOfDay(for: now)
        switch self {
        case .today: return d >= today
        case .yesterday: return cal.date(byAdding: .day, value: -1, to: today).map { d >= $0 && d < today } ?? false
        case .week: return d >= cal.date(byAdding: .day, value: -7, to: today) ?? today
        case .month: return d >= cal.date(byAdding: .day, value: -30, to: today) ?? today
        case .months3: return d >= cal.date(byAdding: .month, value: -3, to: today) ?? today
        case .year: return d >= cal.date(byAdding: .year, value: -1, to: today) ?? today
        }
    }
}

extension NoteFilter.Things {
    func has(_ l: NoteLine) -> Bool {
        switch self {
        case .any: l.kind.isBlock && l.kind != .divider
        case .pictures: l.kind == .picture
        case .scans: l.kind == .file && l.scan == true
        case .drawings: l.kind == .drawing
        case .files: l.kind == .file && l.scan != true
        case .audio: l.kind == .audio
        case .tables: l.kind == .table
        case .links: l.runs.contains { $0.link?.hasPrefix("http") == true }
        }
    }
}

enum NotePaper: String, Codable, CaseIterable, Sendable {
    case narrow, medium, wide, small, middle, large

    var isGrid: Bool { [.small, .middle, .large].contains(self) }
    var step: Double {
        switch self {
        case .narrow, .small: 18
        case .medium, .middle: 26
        case .wide, .large: 36
        }
    }
}

/// `#words` in a text. A tag has a letter in it: "#1" is a number.
enum NoteTags {
    static func ranges(in s: String) -> [NSRange] {
        guard s.contains("#"), let finder else { return [] }
        return finder.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length)).map(\.range)
    }
    static func all(in note: Note) -> [String] {
        var out: [String] = []
        for line in note.lines where !line.kind.isBlock {
            // Without the runs: a tag may be half bold.
            let s = line.runs.map(\.text).joined()
            for r in ranges(in: s) {
                let tag = String((s as NSString).substring(with: r).dropFirst()).lowercased()
                if !out.contains(tag) { out.append(tag) }
            }
        }
        return out
    }
    private static let finder = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}_#&/])#(?=[\\p{N}_-]*\\p{L})[\\p{L}\\p{M}\\p{N}_-]+")
}

struct NoteLine: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case title, heading, subheading, body, mono, bullet, dash, number, check, quote, picture, table, drawing, file, audio, divider

        var isList: Bool { [.bullet, .dash, .number, .check].contains(self) }
        /// No words, but one thing that stands on a line of its own.
        var isBlock: Bool { [.picture, .table, .drawing, .file, .audio, .divider].contains(self) }
        /// After a line of this kind, Return begins an ordinary one.
        var endsWithReturn: Bool { [.title, .heading, .subheading].contains(self) || isBlock }
        /// How far a folded heading reaches: up to the next of its own rank or above. Nil cannot be folded.
        var rank: Int? { switch self { case .title: 0; case .heading: 1; case .subheading: 2; default: nil } }
    }

    var kind = Kind.body
    var done = false
    /// How deep a point of a list lies; of any other line, how far its first row is moved in, as at the start of a paragraph.
    var indent = 0
    /// The line stands at the right edge; nil is the usual one. Not for lists, whose marks stand at the left.
    var right: Bool?
    var runs: [NoteRun] = []
    /// A picture, by its name among the files of the notes, and its size.
    var file: String?
    var width: Double?
    var height: Double?
    /// How large it stands in the note: "s", "m", or its full width.
    var size: String?
    /// The name of an attached file or a recording, and how long that is.
    var name: String?
    var seconds: Double?
    /// Pages from the camera, kept as a PDF.
    var scan: Bool?
    var cells: [[String]]?
    /// What lies under this heading is folded away.
    var folded: Bool?

    init(_ kind: Kind = .body, _ text: String = "", done: Bool = false) {
        self.kind = kind
        self.done = done
        runs = text.isEmpty ? [] : [NoteRun(text: text)]
    }

    var text: String { runs.map(\.text).joined().trimmingCharacters(in: .whitespaces) }

    /// Everything that can be found in it.
    var words: String { ([text] + (cells?.joined().map(\.self) ?? []) + [name ?? ""]).filter { !$0.isEmpty }.joined(separator: " ") }

    /// The line as plain text, for sharing and for a letter.
    var marked: String {
        let space = String(repeating: "    ", count: indent)
        switch kind {
        case .bullet: return space + "• " + text
        case .dash: return space + "– " + text
        case .number: return space + "· " + text
        case .check: return space + (done ? "☑ " : "☐ ") + text
        case .table: return (cells ?? []).map { $0.joined(separator: "\t") }.joined(separator: "\n")
        case .file, .audio: return name ?? ""
        case .divider: return "———"
        default: return text
        }
    }

    // Only what differs from an ordinary line is written; what is not there is ordinary.
    private enum Keys: String, CodingKey { case kind, done, indent, right, runs, file, width, height, size, name, seconds, scan, cells, folded }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        kind = (try? c.decodeIfPresent(Kind.self, forKey: .kind)) ?? .body
        done = try c.decodeIfPresent(Bool.self, forKey: .done) ?? false
        indent = try c.decodeIfPresent(Int.self, forKey: .indent) ?? 0
        right = try c.decodeIfPresent(Bool.self, forKey: .right)
        runs = try c.decodeIfPresent([NoteRun].self, forKey: .runs) ?? []
        file = try c.decodeIfPresent(String.self, forKey: .file)
        width = try c.decodeIfPresent(Double.self, forKey: .width)
        height = try c.decodeIfPresent(Double.self, forKey: .height)
        size = try c.decodeIfPresent(String.self, forKey: .size)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        seconds = try c.decodeIfPresent(Double.self, forKey: .seconds)
        scan = try c.decodeIfPresent(Bool.self, forKey: .scan)
        cells = try c.decodeIfPresent([[String]].self, forKey: .cells)
        folded = try c.decodeIfPresent(Bool.self, forKey: .folded)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        if kind != .body { try c.encode(kind, forKey: .kind) }
        if done { try c.encode(done, forKey: .done) }
        if indent > 0 { try c.encode(indent, forKey: .indent) }
        try c.encodeIfPresent(right, forKey: .right)
        if !runs.isEmpty { try c.encode(runs, forKey: .runs) }
        try c.encodeIfPresent(file, forKey: .file)
        try c.encodeIfPresent(width, forKey: .width)
        try c.encodeIfPresent(height, forKey: .height)
        try c.encodeIfPresent(size, forKey: .size)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(seconds, forKey: .seconds)
        try c.encodeIfPresent(scan, forKey: .scan)
        try c.encodeIfPresent(cells, forKey: .cells)
        try c.encodeIfPresent(folded, forKey: .folded)
    }
}

struct NoteRun: Codable, Hashable, Sendable {
    var text = ""
    var bold: Bool?
    var italic: Bool?
    var under: Bool?
    var strike: Bool?
    var link: String?
    /// One of the five colours words can be marked with.
    var color: Mark?

    enum Mark: String, Codable, CaseIterable, Sendable { case purple, pink, orange, mint, blue }

    func sameLook(as o: NoteRun) -> Bool {
        bold == o.bold && italic == o.italic && under == o.under && strike == o.strike && link == o.link && color == o.color
    }
}

// MARK: - Two devices

enum NoteMerge {
    enum Outcome: Equatable {
        /// The other device's version is taken.
        case take(Note)
        /// Ours stays, and is written there.
        case keep
        case same
        /// Both were changed since they last agreed: the newer one stays, the other becomes a note of its own.
        case both(newer: Note, other: Note)
    }

    /// - Parameter agreed: when `changed` was the last time both had the same.
    static func decide(ours: Note?, theirs: Note, agreed: Date?, marked: Bool = true) -> Outcome {
        guard let ours else { return .take(theirs) }
        if ours == theirs { return .same }
        if marked, ours.marks != nil || theirs.marks != nil {
            let a = ours.known, b = theirs.known
            // Theirs holds nothing new: an old one that took the slow way. And the other way round.
            if b.allSatisfy({ (a[$0.key] ?? 0) >= $0.value - 1 }) { return .keep }
            if a.allSatisfy({ (b[$0.key] ?? 0) >= $0.value - 1 }) { return .take(theirs) }
            return apart(ours, theirs)
        }
        let weChanged = agreed.map { !same($0, ours.changed) } ?? true
        let theyChanged = agreed.map { !same($0, theirs.changed) } ?? true
        // Not the older one, which only comes late.
        if theyChanged && !weChanged { return isNewer(theirs, than: ours) ? .take(theirs) : .keep }
        if weChanged && !theyChanged { return .keep }
        return apart(ours, theirs)
    }

    /// Both were written without knowing the other.
    private static func apart(_ ours: Note, _ theirs: Note) -> Outcome {
        let both = ours.known.merging(theirs.known) { max($0, $1) }
        func knowing(_ n: Note) -> Note { var n = n; if ours.marks != nil || theirs.marks != nil { n.marks = both }; return n }
        let newer = isNewer(theirs, than: ours) ? theirs : ours, older = newer == ours ? theirs : ours
        // Only the folder, the pin or the bin differ: nothing written is lost by taking the newer one.
        if ours.lines == theirs.lines && ours.sealed == theirs.sealed || older.isEmpty || older.gone || older.deleted != nil { return newer == ours && ours.known == both ? .keep : .take(knowing(newer)) }
        var copy = older
        // The same name on every device that finds the two, so that there is one copy and not three.
        copy.id = "\(older.id.prefix(36))-\(Int(older.changed.timeIntervalSince1970 * 1000))"
        return .both(newer: knowing(newer), other: copy)
    }

    /// One millisecond is lost on the way through a file.
    static func same(_ a: Date, _ b: Date) -> Bool { abs(a.timeIntervalSince(b)) < 0.002 }

    private static func isNewer(_ a: Note, than b: Note) -> Bool {
        same(a.changed, b.changed) ? a.plainText > b.plainText : a.changed > b.changed
    }
}

enum NoteFiles {
    static func encode(_ value: some Encodable) -> Data? {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        e.outputFormatting = [.sortedKeys]
        return try? e.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) -> T? {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return try? d.decode(type, from: data)
    }

    static func name(of note: Note) -> String { "n-\(note.id).json" }
    static func name(of folder: NoteFolder) -> String { "f-\(folder.id).json" }
}

extension NoteRun.Mark {
    var name: String {
        switch self {
        case .purple: String(localized: "Лиловый")
        case .pink: String(localized: "Розовый")
        case .orange: String(localized: "Оранжевый")
        case .mint: String(localized: "Мятный")
        case .blue: String(localized: "Синий")
        }
    }
}

extension NoteLine {
    var unfolded: NoteLine { var l = self; l.folded = nil; return l }
}
