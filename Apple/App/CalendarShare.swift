#if os(macOS)
import AppKit
import CryptoKit
import SwiftUI

/// The app's own calendars as `.ics` files in a folder the person chose, for other apps of this Mac (an island, a menu
/// bar clock) that cannot read them otherwise. Off until it is switched on. Calendars of the system are left out:
/// other apps read those themselves. A file is written only when what it says has changed.
@MainActor @Observable
final class CalendarShare {
    static let shared = CalendarShare()

    private static let folderKey = "calendarShareFolder", filesKey = "calendarShareFiles"
    private(set) var folder: URL?
    private(set) var failed = false
    @ObservationIgnored private let writer = Writer()

    private init() {
        guard let mark = UserDefaults.standard.data(forKey: Self.folderKey) else { return }
        var stale = false
        folder = try? URL(resolvingBookmarkData: mark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale)
        if folder == nil { failed = true }
        if stale, let folder { remember(folder) }
    }

    var isOn: Bool { folder != nil || failed }

    /// Asks for the folder and begins; nothing changes when no folder is chosen.
    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Выбрать")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if folder != nil, folder != url { stop() }
        guard remember(url) else { failed = true; return }
        folder = url
        failed = false
        CalendarStore.shared.shareWithOthers()
    }

    /// Takes away the files the app wrote, and no others.
    func stop() {
        let names = UserDefaults.standard.stringArray(forKey: Self.filesKey) ?? []
        if let folder { Task { await writer.remove(names, in: folder) } }
        UserDefaults.standard.removeObject(forKey: Self.folderKey)
        UserDefaults.standard.removeObject(forKey: Self.filesKey)
        folder = nil
        failed = false
    }

    @discardableResult private func remember(_ url: URL) -> Bool {
        let open = url.startAccessingSecurityScopedResource()
        defer { if open { url.stopAccessingSecurityScopedResource() } }
        guard let mark = try? url.bookmarkData(options: .withSecurityScope) else { return false }
        UserDefaults.standard.set(mark, forKey: Self.folderKey)
        return true
    }

    /// `calendars`: all that are shown, those without an event too, so that a file goes only with its calendar.
    func write(_ calendars: [CalInfo], _ events: [CalEvent]) {
        guard let folder else { return }
        let old = UserDefaults.standard.stringArray(forKey: Self.filesKey) ?? []
        Task {
            let result = await writer.write(calendars, events, to: folder, old: old)
            // Switched off, or another folder, while it was written: what was just put there goes too.
            guard self.folder == folder else { return await writer.remove(result.names, in: folder) }
            UserDefaults.standard.set(result.names, forKey: Self.filesKey)
            failed = !result.ok
        }
    }

    #if DEBUG
    /// Into a folder of the test copy's own, without the question for one.
    func test(in folder: URL?) { self.folder = folder }
    #endif

    /// One write after the other, off the main thread.
    private actor Writer {
        func write(_ calendars: [CalInfo], _ events: [CalEvent], to folder: URL, old: [String]) -> (names: [String], ok: Bool) {
            let open = folder.startAccessingSecurityScopedResource()
            defer { if open { folder.stopAccessingSecurityScopedResource() } }
            let by = Dictionary(grouping: events, by: \.calendarID)
            var names: [String] = [], ok = true
            for c in calendars {
                let name = CalendarFile.name(c.id), to = folder.appending(path: name)
                let data = Data(CalendarFile.text(title: c.title, rgb: c.rgb, events: by[c.id] ?? []).utf8)
                names.append(name)
                guard (try? Data(contentsOf: to)) != data else { continue }
                // Readable by this person alone from the first byte, and put in place whole.
                let part = folder.appending(path: "." + name + ".part")
                try? FileManager.default.removeItem(at: part)
                guard FileManager.default.createFile(atPath: part.path(percentEncoded: false), contents: data, attributes: [.posixPermissions: 0o600]),
                      rename(part.path(percentEncoded: false), to.path(percentEncoded: false)) == 0 else {
                    try? FileManager.default.removeItem(at: part)
                    ok = false
                    continue
                }
            }
            delete(old.filter { !names.contains($0) }, in: folder)
            return (names, ok)
        }

        func remove(_ names: [String], in folder: URL) {
            let open = folder.startAccessingSecurityScopedResource()
            defer { if open { folder.stopAccessingSecurityScopedResource() } }
            delete(names, in: folder)
        }

        private func delete(_ names: [String], in folder: URL) {
            for n in names where CalendarFile.isOurs(n) { try? FileManager.default.removeItem(at: folder.appending(path: n)) }
        }
    }
}

/// A calendar as a file (RFC 5545): every turn of a repeating event is an event of its own.
enum CalendarFile {
    private static func hash(_ s: String, _ bytes: Int) -> String { SHA256.hash(data: Data(s.utf8)).prefix(bytes).map { String(format: "%02x", $0) }.joined() }

    /// The same for a calendar for ever, whatever it is called.
    static func name(_ id: String) -> String { "gryonixmail-\(hash(id, 8)).ics" }
    static func isOurs(_ name: String) -> Bool { name.range(of: #"^gryonixmail-[0-9a-f]{16}\.ics$"#, options: .regularExpression) != nil }

    static func text(title: String, rgb: [Double], events: [CalEvent]) -> String {
        let utc = DateFormatter(), day = DateFormatter()
        for f in [utc, day] { f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = Calendar(identifier: .gregorian) }
        utc.timeZone = TimeZone(identifier: "UTC")
        utc.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        day.dateFormat = "yyyyMMdd"
        let hex = rgb.prefix(3).map { String(format: "%02X", Int((min(max($0, 0), 1) * 255).rounded())) }.joined()
        var lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//gryonix//gryonixMail//EN", "CALSCALE:GREGORIAN", "METHOD:PUBLISH",
                     "X-WR-CALNAME:" + escape(title), "X-APPLE-CALENDAR-COLOR:#" + hex]
        var seen = Set<String>()
        for e in events.sorted(by: { ($0.start, $0.id) < ($1.start, $1.id) }) where seen.insert(e.id).inserted {
            // The stamp never moves by itself: a file that says the same is the same file.
            lines += ["BEGIN:VEVENT", "UID:\(hash(e.id, 16))@gryonixmail", "DTSTAMP:20260101T000000Z", "SUMMARY:" + escape(e.title)]
            if e.allDay {
                let cal = Calendar.current, last = cal.startOfDay(for: max(e.end.addingTimeInterval(-1), e.start))
                lines += ["DTSTART;VALUE=DATE:" + day.string(from: e.start), "DTEND;VALUE=DATE:" + day.string(from: cal.date(byAdding: .day, value: 1, to: last) ?? last)]
            } else {
                lines += ["DTSTART:" + utc.string(from: e.start), "DTEND:" + utc.string(from: max(e.end, e.start))]
            }
            if !e.location.isEmpty { lines.append("LOCATION:" + escape(e.location)) }
            if !e.notes.isEmpty { lines.append("DESCRIPTION:" + escape(e.notes)) }
            if let link = CalendarLink.event(e.id) { lines.append("URL:" + link.absoluteString) }
            if let call = MailEvents.meetingLink(in: [e.remote?.url ?? "", e.location, e.notes].joined(separator: "\n")) { lines.append("CONFERENCE;VALUE=URI:" + call) }
            if e.showsFree { lines.append("TRANSP:TRANSPARENT") }
            lines.append("END:VEVENT")
        }
        return (lines + ["END:VCALENDAR"]).map(fold).joined(separator: "\r\n") + "\r\n"
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ";", with: "\\;").replacingOccurrences(of: ",", with: "\\,")
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").replacingOccurrences(of: "\n", with: "\\n")
    }

    /// Lines of at most 75 bytes, cut between characters.
    private static func fold(_ line: String) -> String {
        guard line.utf8.count > 75 else { return line }
        var out = "", room = 75
        for c in line.unicodeScalars {
            let n = String(c).utf8.count
            if n > room { out += "\r\n "; room = 74 }
            out.unicodeScalars.append(c)
            room -= n
        }
        return out
    }
}

/// In the calendar settings: the switch, and which folder.
struct CalendarShareSection: View {
    @State private var share = CalendarShare.shared

    var body: some View {
        Section {
            Toggle("Отдавать календари другим программам", isOn: Binding(get: { share.isOn }, set: { $0 ? share.choose() : share.stop() }))
            if share.isOn {
                LabeledContent("Папка") {
                    HStack {
                        if let folder = share.folder {
                            Button(folder.lastPathComponent) { NSWorkspace.shared.open(folder) }.buttonStyle(.link)
                        }
                        Button("Выбрать…") { share.choose() }
                    }
                }
                if share.failed { Label("Не удалось записать в эту папку.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            }
        } footer: {
            Text("Ваши календари будут лежать в выбранной папке файлами .ics. Их прочтёт любая программа, у которой есть доступ к этой папке. Календарей Apple и напоминаний там нет.")
        }
    }
}
#endif
