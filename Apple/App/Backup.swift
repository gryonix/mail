import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let gryonixBackup = UTType(exportedAs: "com.skaymer.gryonixmail.backup")
}

/// The file of a backup: a head anybody may read (what it is, how the key is made), and behind it everything encrypted
/// with a key made from the password. A changed byte anywhere, the head too, and it does not open.
enum BackupFile {
    enum Problem: Error, Equatable { case notABackup, newer, wrongPassword, failed }

    private static let mark = Data("gmbackup".utf8), version: UInt8 = 1
    private static let rounds: UInt32 = 600_000
    /// mark, version, rounds, salt
    private static let headLength = 8 + 1 + 4 + 16
    static let shortestPassword = 8

    static func seal(_ data: Data, password: String) throws -> Data {
        var head = mark
        head.append(version)
        withUnsafeBytes(of: rounds.bigEndian) { head.append(contentsOf: $0) }
        let salt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        head.append(salt)
        guard let key = NoteKeyWrap.derive(password, salt, Int(rounds)),
              let sealed = try AES.GCM.seal(data, using: key, authenticating: head).combined else { throw Problem.failed }
        return head + sealed
    }

    static func open(_ file: Data, password: String) throws -> Data {
        let file = Data(file)
        guard file.count > headLength, file.prefix(8) == mark else { throw Problem.notABackup }
        guard file[8] == version else { throw Problem.newer }
        let head = file.prefix(headLength)
        let rounds = file[9..<13].reduce(0) { $0 << 8 | Int($1) }
        // A file from elsewhere must not keep the device busy for hours.
        guard (100_000...5_000_000).contains(rounds) else { throw Problem.notABackup }
        guard let key = NoteKeyWrap.derive(password, Data(file[13..<headLength]), rounds) else { throw Problem.failed }
        guard let box = try? AES.GCM.SealedBox(combined: file.dropFirst(headLength)), let out = try? AES.GCM.open(box, using: key, authenticating: head) else { throw Problem.wrongPassword }
        return out
    }

    #if DEBUG
    /// GM_BACKUP_TEST=<file for the result>, only on the made-up mailboxes of a UI test: everything there and back.
    @MainActor static func test() async {
        guard UITest.server != nil, let at = ProcessInfo.processInfo.environment["GM_BACKUP_TEST"] else { return }
        var bad: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { bad.append(what) } }
        do {
            let words = Data("made up".utf8), file = try seal(words, password: "correct horse")
            func fails(_ f: Data, _ p: String, _ with: Problem) -> Bool { do { _ = try open(f, password: p); return false } catch { return error as? Problem == with } }
            var bent = file, other = file
            bent[10] ^= 1
            other[file.count - 1] ^= 1
            check(try open(file, password: "correct horse") == words, "opens")
            check(fails(file, "wrong horse", .wrongPassword), "wrong password")
            check(fails(other, "correct horse", .wrongPassword), "changed")
            check((try? open(bent, password: "correct horse")) == nil, "changed head")
            check(fails(Data(repeating: 7, count: 200), "x", .notABackup), "another file")
            check(file.range(of: words) == nil, "encrypted")

            let notes = NotesStore.shared, engine = MailStore.shared.engine, people = ContactsMail.shared
            await notes.load()
            await people.load()
            let lost = notes.new(lines: [NoteLine(.title, "Lost note")]).id, kept = notes.new(lines: [NoteLine(.title, "Kept note")]).id
            try engine.ownPutList(list: OwnList(id: "backup-test", name: "Backup test", color: "#ff0000", todos: true))
            func todo(_ title: String) -> String { "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VTODO\r\nUID:backup-1\r\nDTSTAMP:20261230T100000Z\r\nSUMMARY:\(title)\r\nEND:VTODO\r\nEND:VCALENDAR\r\n" }
            _ = try engine.ownChange(all: [OwnChange(list: "backup-test", href: "backup-1.ics", was: nil, now: todo("Buy bread"))])
            await people.adopt(cards: ["backup-1.vcf": "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Lost Person\r\nN:Person;Lost;;;\r\nEND:VCARD\r\n"], lists: [:])

            let bundle = try DeviceTransfer.read(backup: open(seal(await DeviceTransfer.backup(), password: "correct horse"), password: "correct horse"))
            check(bundle.accounts.isEmpty && bundle.certificates == nil, "no passwords in it")

            notes.deleteForGood([lost])
            notes.write(kept, [NoteLine(.title, "Kept note, written on")])
            let was = try engine.ownFiles(list: "backup-test").first?.ics
            _ = try engine.ownChange(all: [OwnChange(list: "backup-test", href: "backup-1.ics", was: was, now: nil)])
            await people.adopt(cards: ["backup-1.vcf": Optional<String>.none], lists: [:])
            check(try engine.ownFiles(list: "backup-test").isEmpty && people.ownCards["backup-1.vcf"] == nil && notes.notes[lost]?.gone == true, "deleted")

            let lines = try await DeviceTransfer.restore(bundle, settings: false)
            check(lines.count == 3, "says \(lines.count) lines")
            check(notes.notes[lost]?.gone == false && notes.notes[lost]?.title == "Lost note", "the note")
            check(notes.notes[kept]?.title == "Kept note, written on", "the newer note stays")
            check(try engine.ownFiles(list: "backup-test").count == 1, "the reminder")
            check(people.ownCards["backup-1.vcf"] != nil, "the person")
            check(try await DeviceTransfer.restore(bundle, settings: false).isEmpty, "a second time nothing")
        } catch { bad.append("\(error)") }
        try? (bad.isEmpty ? "ok" : "FAILED: " + bad.joined(separator: ", ")).write(toFile: at, atomically: true, encoding: .utf8)
    }
    #endif
}

struct BackupDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.gryonixBackup]
    let data: Data
    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct BackupPage: View {
    @AppStorage("lastBackup") private var last = 0.0
    @State private var password = ""
    @State private var again = ""
    @State private var busy = false
    @State private var file: BackupDocument?
    @State private var left = 0
    @State private var saving = false
    @State private var choosing = false
    @State private var chosen: Chosen?
    @State private var said: String?

    private struct Chosen: Identifiable { let id = UUID(), data: Data }

    private var problem: String? {
        if password.isEmpty { return nil }
        if password.count < BackupFile.shortestPassword { return String(localized: "Пароль короче 8 знаков.") }
        return !again.isEmpty && again != password ? String(localized: "Пароли не совпадают.") : nil
    }

    var body: some View {
        Form {
            Section {
                SecureField("Пароль", text: $password).textContentType(.newPassword).accessibilityIdentifier("backup.password")
                SecureField("Подтвердите пароль", text: $again).textContentType(.newPassword).accessibilityIdentifier("backup.again")
                if let problem { Label(problem, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange) }
                Button { Task { await make() } } label: {
                    HStack(spacing: 10) { Label("Сохранить копию…", systemImage: "square.and.arrow.down"); if busy { Spacer(); ProgressView().controlSize(.small) } }
                }
                .disabled(busy || password.count < BackupFile.shortestPassword || password != again)
                .accessibilityIdentifier("backup.save")
                if last > 0 { LabeledContent("Последняя копия") { Text(Date(timeIntervalSince1970: last), format: .dateTime.day().month().year().hour().minute()) } }
            } header: { Text("Новая копия") } footer: {
                Text("В файл попадают заметки, напоминания, календари и контакты самого приложения и его настройки. Писем и паролей от почты в нём нет. Без пароля копию не открыть, и восстановить его нельзя.")
            }
            Section {
                Button { choosing = true } label: { Label("Восстановить из копии…", systemImage: "arrow.uturn.backward") }
                    .disabled(busy)
                    .accessibilityIdentifier("backup.restore")
            } footer: { Text("Вернётся то, чего здесь уже нет. То, что есть, останется как есть.") }
        }
        .formStyle(.grouped)
        .navigationTitle("Резервная копия")
        .inlineNavigationTitle()
        .fileExporter(isPresented: $saving, document: file, contentType: .gryonixBackup, defaultFilename: "gryonixMail \(Date.now.formatted(.iso8601.year().month().day()))") { r in
            file = nil
            switch r {
            case .success:
                last = Date.now.timeIntervalSince1970
                (password, again) = ("", "")
                Haptics.play(.success)
                if left > 0 { said = String(localized: "Копия сохранена. Вложений заметок не поместилось: \(left)") }
            case .failure(let error): said = error.localizedDescription
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.gryonixBackup, .data]) { r in
            switch r {
            case .success(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url) { chosen = Chosen(data: data) } else { said = String(localized: "Файл не читается.") }
            case .failure(let error): said = error.localizedDescription
            }
        }
        .sheet(item: $chosen) { RestoreSheet(file: $0.data) }
        .alert("Резервная копия", isPresented: Binding(get: { said != nil }, set: { if !$0 { said = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(said ?? "") }
    }

    private func make() async {
        busy = true
        defer { busy = false }
        do {
            let all = try await DeviceTransfer.backup(), password = password
            left = (try? DeviceTransfer.read(backup: all).notesLeft) ?? 0
            file = BackupDocument(try await Task.detached(priority: .userInitiated) { try BackupFile.seal(all, password: password) }.value)
            saving = true
        } catch {
            DebugLog.write("backup: not made: \(error)")
            said = String(localized: "Копию сделать не удалось.")
        }
    }
}

/// The password, what is in the file, and what came back.
private struct RestoreSheet: View {
    @Environment(\.dismiss) private var dismiss
    let file: Data
    @State private var password = ""
    @State private var bundle: CarriedBundle?
    @State private var settings = false
    @State private var busy = false
    @State private var problem: String?
    @State private var done: [CarriedLine]?

    var body: some View {
        NavigationStack {
            Form {
                if let done {
                    Section {
                        if done.isEmpty { Text("Всё, что есть в копии, здесь уже есть.") }
                        ForEach(done) { Label($0.text, systemImage: $0.symbol) }
                    } header: { if !done.isEmpty { Text("Вернулось") } }
                } else if let bundle {
                    Section {
                        if let made = bundle.made { LabeledContent("Сделана") { Text(made, format: .dateTime.day().month().year().hour().minute()) } }
                        LabeledContent("Заметки") { Text((bundle.notes ?? [:]).keys.count { !$0.hasPrefix("k-") && !$0.hasPrefix("f-") }, format: .number) }
                        LabeledContent("Контакты") { Text((bundle.people ?? [:]).count, format: .number) }
                    } footer: { Text("Вернётся то, чего здесь уже нет. То, что есть, останется как есть.") }
                    Section { Toggle("Вернуть и настройки", isOn: $settings) } footer: { Text("Настройки из копии заменят нынешние.") }
                } else {
                    Section {
                        SecureField("Пароль", text: $password).onSubmit { Task { await open() } }.accessibilityIdentifier("restore.password")
                    } footer: { Text("Пароль, с которым копия была сохранена.") }
                }
                if let problem { Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) } }
                if busy { Section { ProgressView().frame(maxWidth: .infinity) } }
            }
            .formStyle(.grouped)
            .navigationTitle("Восстановление")
            .inlineNavigationTitle()
            .toolbar {
                if done == nil { ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() }.disabled(busy) } }
                ToolbarItem(placement: .confirmationAction) {
                    if done != nil { Button("Готово") { dismiss() } }
                    else if bundle != nil { Button("Восстановить") { Task { await restore() } }.disabled(busy) }
                    else { Button("Открыть") { Task { await open() } }.disabled(busy || password.isEmpty) }
                }
            }
        }
        .interactiveDismissDisabled(busy)
        #if os(macOS)
        .frame(width: 460, height: 420)
        #endif
    }

    private func open() async {
        busy = true
        problem = nil
        defer { busy = false }
        let file = file, password = password
        do {
            let data = try await Task.detached(priority: .userInitiated) { try BackupFile.open(file, password: password) }.value
            bundle = try DeviceTransfer.read(backup: data)
        } catch {
            problem = switch error as? BackupFile.Problem {
            case .notABackup: String(localized: "Это не резервная копия этого приложения.")
            case .newer: String(localized: "Копия сделана более новой версией приложения.")
            case .wrongPassword: String(localized: "Неверный пароль, или файл повреждён.")
            default: String(localized: "Файл не читается.")
            }
        }
    }

    private func restore() async {
        guard let bundle else { return }
        busy = true
        problem = nil
        defer { busy = false }
        do {
            let lines = try await DeviceTransfer.restore(bundle, settings: settings)
            withAnimation(Motion.smooth) { done = lines }
            Haptics.play(.success)
        } catch {
            DebugLog.write("backup: not restored: \(error)")
            problem = String(localized: "Восстановить не удалось: \(error.localizedDescription)")
        }
    }
}
