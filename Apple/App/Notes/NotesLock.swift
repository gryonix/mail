import CommonCrypto
import CryptoKit
import LocalAuthentication
import SwiftUI

/// Locked notes. Their words are encrypted in the file and in iCloud; only the title can be read, as in Apple's
/// Notes. One key opens all of them. It lies in the keychain, which iCloud Keychain carries to the other devices,
/// and is given out after Face ID, Touch ID or the passcode; with a password of one's own it also lies beside the
/// notes, wrapped in that password, so that a device without the keychain can open them too.
@MainActor @Observable
final class NotesLock {
    static let shared = NotesLock()
    static let wayKey = "notesLockWay", faceKey = "notesFaceID"

    enum Prompt: Identifiable {
        /// The first locked note: with what is it to be locked?
        case choose, create, enter, change, reset
        var id: Self { self }
    }
    /// Which page asks: the notes and the settings can both be there, and only one of them shows the question.
    enum Place { case notes, settings }

    /// One opened note opens all of them, as in Apple's Notes: until the padlock on top is touched, the screen of the
    /// device is locked, or nothing was read or written in them for a while.
    private(set) var isOpen = false
    static let restKey = "notesLockRest", rests = [0, 1, 5, 15, 60, -1]
    /// Minutes without a touch until they close, as chosen in the settings. 0: on leaving the app, -1: with the screen only.
    static var minutes: Int { UserDefaults.standard.object(forKey: restKey) as? Int ?? 5 }
    static func restName(_ m: Int) -> String {
        switch m {
        case 0: String(localized: "При выходе из приложения")
        case -1: String(localized: "Только при блокировке экрана")
        default: Duration.seconds(m * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide))
        }
    }
    @ObservationIgnored private(set) var place = Place.notes
    @ObservationIgnored private var used = Date.now
    @ObservationIgnored private var watch: Task<Void, Never>?
    /// The key of the note that is to be opened by a password.
    @ObservationIgnored private var wanted: String?
    /// The question on the screen, and who waits for its answer.
    var prompt: Prompt? { didSet { if prompt == nil, oldValue != nil { finish(false) } } }
    private(set) var problem: String?
    private(set) var wraps: [String: NoteKeyWrap] = [:]

    @ObservationIgnored private var keys: [String: SymmetricKey] = [:]
    @ObservationIgnored private var read: [String: (sealed: Data, lines: [NoteLine])] = [:]
    @ObservationIgnored private var answer: CheckedContinuation<Bool, Never>?

    private init() {
        #if os(iOS)
        NotificationCenter.default.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { NotesLock.shared.close() }
        }
        #else
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { NotesLock.shared.left() }
        }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { NotesLock.shared.close() }
        }
        #endif
    }

    static var hasPassword: Bool {
        get { UserDefaults.standard.string(forKey: wayKey) == "password" }
        set { UserDefaults.standard.set(newValue ? "password" : "device", forKey: wayKey) }
    }
    static var usesFace: Bool { UserDefaults.standard.object(forKey: faceKey) == nil || UserDefaults.standard.bool(forKey: faceKey) }

    /// What this device calls it.
    static var deviceCode: String {
        #if os(iOS)
        String(localized: UIDevice.current.userInterfaceIdiom == .pad ? "Код-пароль iPad" : "Код-пароль iPhone")
        #else
        String(localized: "Пароль для входа в Mac")
        #endif
    }

    // MARK: Opening

    /// True when the locked notes can be read now; asks if they cannot yet.
    func open(_ note: Note? = nil) async -> Bool {
        let need = note?.sealed.map(Self.keyID)
        func has(_ all: [String: SymmetricKey]) -> Bool { need.map { all[$0] != nil } ?? true }
        if isOpen && has(keys) { used = .now; return true }
        problem = nil
        let chain = NoteKeychain.all()
        // A password chosen in Settings but not made up yet opens nothing.
        let own = Self.hasPassword && !wraps.isEmpty
        if !chain.isEmpty && has(chain) && (!own || Self.usesFace) {
            switch await Self.ask(biometryOnly: own) {
            case .yes: return unlocked(chain)
            case .no where !own: return false
            default: break
            }
        }
        guard !wraps.isEmpty else {
            problem = chain.isEmpty
                ? String(localized: "Ключ к защищённым заметкам ещё не пришёл на это устройство. Он приходит через «Связку ключей iCloud».")
                : String(localized: "Чтобы использовать код-пароль для защищённых заметок, задайте его в Настройках.")
            return false
        }
        wanted = need
        return await put(.enter)
    }

    private func unlocked(_ all: [String: SymmetricKey]) -> Bool {
        keys.merge(all) { $1 }
        isOpen = true
        used = .now
        watch?.cancel()
        watch = Task { [weak self] in
            while let self, !Task.isCancelled, isOpen {
                // Looked at anew at least once a minute: another time may be chosen meanwhile.
                try? await Task.sleep(for: .seconds(min(60, max(1, Double(Self.minutes) * 60 - Date.now.timeIntervalSince(used)))))
                if !Task.isCancelled { closeWhenIdle() }
            }
        }
        return true
    }

    /// Asked again when the app comes back: no time passes for it while it is away.
    func closeWhenIdle() {
        let m = Self.minutes
        if isOpen, m > 0, Date.now.timeIntervalSince(used) >= Double(m) * 60 { close() }
    }

    /// The app is left.
    func left() { if Self.minutes == 0 { close() } }

    /// What new things are locked with: the key of the password made last.
    private var main: (key: String, value: SymmetricKey)? {
        keys.max { (wraps[$0.key]?.changed ?? .distantPast, $0.key) < (wraps[$1.key]?.changed ?? .distantPast, $1.key) }
    }

    /// Everything locked again.
    func close() {
        guard isOpen || !keys.isEmpty else { return }
        NotesStore.shared.saveAll()
        watch?.cancel()
        keys = [:]
        read = [:]
        isOpen = false
        NotePictures.forget()
        try? FileManager.default.removeItem(at: NoteFileAccess.shown)
    }

    private enum Said { case yes, no, cannot }
    private static func ask(biometryOnly: Bool) async -> Said {
        let context = LAContext(), policy: LAPolicy = biometryOnly ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication
        if biometryOnly { context.localizedFallbackTitle = String(localized: "Ввести пароль") }
        guard context.canEvaluatePolicy(policy, error: nil) else { return .cannot }
        let ok = (try? await context.evaluatePolicy(policy, localizedReason: String(localized: "Чтобы открыть защищённые заметки."))) ?? false
        return ok ? .yes : .no
    }

    // MARK: The questions

    private func put(_ p: Prompt) async -> Bool {
        problem = nil
        let asks = place
        finish(false)
        place = asks
        return await withCheckedContinuation { answer = $0; prompt = p }
    }

    private func finish(_ ok: Bool) {
        let who = answer
        answer = nil
        if ok { prompt = nil }
        if prompt == nil { place = .notes }
        who?.resume(returning: ok)
    }

    func chooseDevice() async {
        guard await Self.ask(biometryOnly: false) == .yes else {
            problem = String(localized: "Чтобы использовать код-пароль для защищённых заметок, задайте его в Настройках.")
            return
        }
        Self.hasPassword = false
        makeKey()
        finish(true)
    }

    private func makeKey() {
        if !keys.isEmpty { return }
        let chain = NoteKeychain.all()
        if !chain.isEmpty { _ = unlocked(chain); return }
        _ = unlocked(newKey())
    }

    private func newKey() -> [String: SymmetricKey] {
        let key = SymmetricKey(size: .bits256), id = String(UUID().uuidString.prefix(8))
        NoteKeychain.save(id, key)
        return [id: key]
    }

    /// Deriving a key takes a moment, on purpose.
    func create(_ password: String, hint: String, reset: Bool = false) async {
        var mine = keys
        // A forgotten password: the notes locked with it keep their key, only what is locked from now on has the new one.
        if reset { mine = newKey(); _ = unlocked(mine) } else if !isOpen { makeKey(); mine = keys }
        for (id, key) in mine {
            let wrap = await Task.detached(priority: .userInitiated) { NoteKeyWrap(id: id, key: key, password: password, hint: hint) }.value
            guard let wrap else { continue }
            wraps[id] = wrap
            await NotesStore.shared.keep(wrap)
        }
        Self.hasPassword = true
        finish(true)
    }

    /// False: that is not the password.
    func enter(_ password: String) async -> Bool {
        let all = wraps.values.map(\.self)
        let found = await Task.detached(priority: .userInitiated) {
            all.reduce(into: [String: SymmetricKey]()) { $0[$1.id] = $1.key(password) }
        }.value
        guard wanted.map({ found[$0] != nil }) ?? !found.isEmpty else { return false }
        // From now on Face ID is enough on this device.
        let chain = NoteKeychain.all()
        for (id, key) in found where chain[id] == nil { NoteKeychain.save(id, key) }
        // What has another password is not opened by this one.
        _ = unlocked(chain.filter { wraps[$0.key] == nil }.merging(found) { $1 })
        finish(true)
        return true
    }

    var hint: String { wanted.flatMap { wraps[$0]?.hint } ?? wraps.values.max { $0.changed < $1.changed }?.hint ?? "" }

    /// "Change Password", "Use Device Passcode": only for who can open the notes.
    func startChange(from page: Place = .notes) async { place = page; if await open() { _ = await put(!Self.hasPassword ? .choose : wraps.isEmpty ? .create : .change) } }

    /// "Reset Password": for who has forgotten it, after the passcode of the device.
    func startReset() async {
        guard await Self.ask(biometryOnly: false) == .yes else { return }
        place = .settings
        _ = await put(.reset)
    }

    func arrived(_ wrap: NoteKeyWrap) {
        #if DEBUG
        // A test begins without the keys of earlier ones.
        if NoteKeychain.memory != nil { return }
        #endif
        if wraps[wrap.id].map({ $0.changed < wrap.changed }) ?? true { wraps[wrap.id] = wrap }
    }

    // MARK: Notes

    enum Refusal { case tags, mailbox, problem(String) }

    static func refuses(_ note: Note) -> Refusal? {
        if note.account != nil { return .mailbox }
        return NotesStore.shared.tags(of: note).isEmpty ? nil : .tags
    }

    /// Locks a note, or takes its lock away.
    func set(_ id: String, locked: Bool) async -> Bool {
        let store = NotesStore.shared
        guard let note = store.notes[id], note.isLocked != locked else { return false }
        if locked && NoteKeychain.all().isEmpty && wraps.isEmpty {
            guard await put(.choose) else { return false }
        } else { guard await open(locked ? nil : note) else { return false } }
        if locked && Self.hasPassword && wraps.isEmpty { guard await put(.create) else { return false } }
        guard let now = store.notes[id], let lines = locked ? now.lines : lines(of: now), let key = main else { return false }
        // The files change their form too, and with it their name.
        var new = lines
        for i in new.indices {
            guard let file = new[i].file, let data = NoteFileAccess.data(file) else { continue }
            let name = UUID().uuidString + (locked ? "." + (file as NSString).pathExtension + NoteFileAccess.sealed : "." + NoteFileAccess.plainExtension(file))
            guard let out = locked ? Self.seal(data, key.key, key.value) : data else { continue }
            await store.disk.addPicture(out, name)
            new[i].file = name
        }
        let old = now.files
        store.change([id]) { n in
            if locked {
                n.sealed = seal(new, id)
                n.sealedFiles = new.compactMap(\.file)
                n.lines = Self.shown(new)
            } else { (n.sealed, n.sealedFiles, n.lines) = (nil, nil, new) }
        }
        store.dropFiles(old)
        return true
    }

    /// Several at once: asked for once. Those that cannot be locked (`refuses`) stay as they are, and are counted.
    func set(_ ids: [String], locked: Bool) async -> (done: Int, left: Int) {
        let notes = ids.compactMap { NotesStore.shared.notes[$0] }.filter { $0.isLocked != locked && !$0.gone }
        let able = locked ? notes.filter { Self.refuses($0) == nil } : notes
        var done = 0, first = true
        for n in able {
            if await set(n.id, locked: locked) { done += 1 } else if first || !isOpen { break }
            first = false
        }
        return (done, notes.count - able.count)
    }

    /// What anyone may see of a locked note.
    static func shown(_ lines: [NoteLine]) -> [NoteLine] { [NoteLine(.title, lines.lazy.map(\.text).first { !$0.isEmpty } ?? "")] }

    func lines(of note: Note) -> [NoteLine]? {
        guard let sealed = note.sealed else { return note.lines }
        used = .now
        if let known = read[note.id], known.sealed == sealed { return known.lines }
        guard let data = unseal(sealed), let lines = NoteFiles.decode([NoteLine].self, data) else { return nil }
        read[note.id] = (sealed, lines)
        return lines
    }

    func seal(_ lines: [NoteLine], _ id: String) -> Data? {
        // With the key the note already has.
        let old = NotesStore.shared.notes[id]?.sealed.map(Self.keyID)
        guard let data = NoteFiles.encode(lines), let key = old.flatMap({ o in keys.first { $0.key == o } }) ?? main,
              let out = Self.seal(data, key.key, key.value) else { return nil }
        read[id] = (out, lines)
        return out
    }

    /// A file of a note, encrypted when the note is.
    func sealed(_ data: Data, _ locked: Bool) -> Data? { locked ? main.flatMap { Self.seal(data, $0.key, $0.value) } : data }

    private static func keyID(_ data: Data) -> String { String(decoding: data.prefix(8), as: UTF8.self) }
    private static func seal(_ data: Data, _ id: String, _ key: SymmetricKey) -> Data? {
        (try? AES.GCM.seal(data, using: key))?.combined.map { Data(id.utf8.prefix(8)) + $0 }
    }
    func unseal(_ data: Data) -> Data? {
        guard let key = keys[Self.keyID(data)], let box = try? AES.GCM.SealedBox(combined: data.dropFirst(8)) else { return nil }
        return try? AES.GCM.open(box, using: key)
    }
}

/// The key of the locked notes, wrapped in a password: what lies beside the notes.
struct NoteKeyWrap: Codable, Sendable {
    let id: String
    var salt: Data
    var rounds: Int
    var box: Data
    var hint: String
    var changed = Date.now

    init?(id: String, key: SymmetricKey, password: String, hint: String) {
        self.id = id
        self.hint = hint
        salt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        rounds = 310_000
        guard let outer = Self.derive(password, salt, rounds),
              let sealed = try? AES.GCM.seal(key.withUnsafeBytes { Data($0) }, using: outer).combined else { return nil }
        box = sealed
    }

    func key(_ password: String) -> SymmetricKey? {
        guard let outer = Self.derive(password, salt, rounds), let sealed = try? AES.GCM.SealedBox(combined: box) else { return nil }
        return (try? AES.GCM.open(sealed, using: outer)).map { SymmetricKey(data: $0) }
    }

    private static func derive(_ password: String, _ salt: Data, _ rounds: Int) -> SymmetricKey? {
        let secret = Data(password.precomposedStringWithCanonicalMapping.utf8)
        var out = Data(count: 32)
        let status = out.withUnsafeMutableBytes { o in salt.withUnsafeBytes { s in secret.withUnsafeBytes { p in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), p.bindMemory(to: CChar.self).baseAddress, secret.count, s.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(rounds), o.bindMemory(to: UInt8.self).baseAddress, 32)
        } } }
        return status == kCCSuccess ? SymmetricKey(data: out) : nil
    }

    var fileName: String { "k-\(id).json" }
}

@MainActor
enum NoteKeychain {
    private static let service = "com.skaymer.gryonixmail.notes"
    #if DEBUG
    /// A test keeps its keys here and leaves the keychain alone.
    static var memory: [String: SymmetricKey]? = UITest.server == nil ? nil : [:]
    #endif

    static func all() -> [String: SymmetricKey] {
        #if DEBUG
        if let memory { return memory }
        #endif
        var found: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrSynchronizable: kSecAttrSynchronizableAny,
            kSecReturnAttributes: true, kSecReturnData: true, kSecMatchLimit: kSecMatchLimitAll,
        ] as CFDictionary, &found)
        guard status == errSecSuccess, let items = found as? [[CFString: Any]] else { return [:] }
        return items.reduce(into: [:]) { out, i in
            if let id = i[kSecAttrAccount] as? String, let data = i[kSecValueData] as? Data { out[id] = SymmetricKey(data: data) }
        }
    }

    static func save(_ id: String, _ key: SymmetricKey) {
        #if DEBUG
        if memory != nil { memory?[id] = key; return }
        #endif
        let item: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id,
            kSecValueData: key.withUnsafeBytes { Data($0) }, kSecAttrAccessible: kSecAttrAccessibleWhenUnlocked,
        ]
        // iCloud Keychain needs an entitlement a Mac app outside the App Store may not have.
        if SecItemAdd(item.merging([kSecAttrSynchronizable: true]) { $1 } as CFDictionary, nil) != errSecSuccess {
            let status = SecItemAdd(item as CFDictionary, nil)
            if status != errSecSuccess { DebugLog.write("notes: the key was not kept: \(status)") }
        }
    }
}

/// The bytes of a note's file, whether it is encrypted or not.
@MainActor
enum NoteFileAccess {
    static let sealed = "-sealed"
    /// Copies of encrypted files, for as long as they are looked at.
    static let shown = URL.temporaryDirectory.appending(path: "NotesShown", directoryHint: .isDirectory)

    static func plainExtension(_ file: String) -> String {
        let e = (file as NSString).pathExtension
        return e.hasSuffix(sealed) ? String(e.dropLast(sealed.count)) : e
    }

    static func data(_ file: String) -> Data? {
        guard let data = try? Data(contentsOf: NotesStore.shared.disk.picture(file)) else { return nil }
        return file.hasSuffix(sealed) ? NotesLock.shared.unseal(data) : data
    }

    /// A file another program or a viewer can open, under the name the person gave it.
    static func url(_ line: NoteLine) -> URL? {
        guard let file = line.file, let data = data(file) else { return nil }
        var name = (line.name ?? "").replacingOccurrences(of: "/", with: "-")
        let ext = plainExtension(file)
        if name.isEmpty { name = String(localized: "Вложение") }
        if (name as NSString).pathExtension.lowercased() != ext.lowercased() { name += "." + ext }
        let dir = shown.appending(path: String(file.prefix(36)), directoryHint: .isDirectory), to = dir.appending(path: name)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do { try data.write(to: to, options: .atomic) } catch { return nil }
        return to
    }
}

// MARK: - On the screen

/// Asks for the password, or with what to lock: over whatever is there.
struct NotesLockQuestions: ViewModifier {
    var place = NotesLock.Place.notes
    @State private var lock = NotesLock.shared

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { lock.place == place ? lock.prompt : nil }, set: { if $0 == nil, lock.place == place { lock.prompt = nil } })) { p in
            NavigationStack {
                switch p {
                case .choose: NoteLockChoice()
                case .create, .change, .reset: NotePasswordForm(changing: p == .change, first: true, reset: p == .reset)
                case .enter: NotePasswordAsk()
                }
            }
            .tint(.notes)
            #if os(macOS)
            .frame(width: 420, height: p == .choose ? 460 : 380)
            #endif
        }
    }
}

private struct NoteLockChoice: View {
    @State private var lock = NotesLock.shared
    @State private var own = false

    var body: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 0)
            Image(systemName: "lock.fill").font(.system(size: 54, weight: .semibold)).foregroundStyle(Color.notes)
            #if os(iOS)
            Text(UIDevice.current.userInterfaceIdiom == .pad ? "Защитите заметки код-паролем iPad" : "Защитите заметки код-паролем iPhone").font(.title.bold()).multilineTextAlignment(.center)
            #else
            Text("Защитите заметки своим паролем входа").font(.title2.bold()).multilineTextAlignment(.center)
            #endif
            Text("Защищённые заметки шифруются. Открыть их можно с Face ID, Touch ID или код-паролем, а ключ к ним передаётся на другие ваши устройства через «Связку ключей iCloud».")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            if let problem = lock.problem { Text(problem).font(.callout).foregroundStyle(.red).multilineTextAlignment(.center) }
            Spacer(minLength: 0)
            Button { Task { await lock.chooseDevice() } } label: { Text(NotesLock.deviceCode).font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6) }
                .buttonStyle(.glassProminent).controlSize(.large)
            Button { own = true } label: { Text("Создать отдельный пароль").frame(maxWidth: .infinity).padding(.vertical, 6) }.buttonStyle(.borderless)
        }
        .padding(24)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { lock.prompt = nil }.tint(.primary) } }
        .navigationDestination(isPresented: $own) { NotePasswordForm(changing: false, first: false) }
    }
}

private struct NotePasswordForm: View {
    let changing: Bool
    /// Nothing lies under this page to go back to.
    let first: Bool
    var reset = false
    @State private var lock = NotesLock.shared
    @State private var password = ""
    @State private var again = ""
    @State private var hint = ""
    @State private var busy = false
    @FocusState private var here: Bool

    private var differs: Bool { !again.isEmpty && !password.hasPrefix(again) }

    var body: some View {
        Form {
            Section {
                SecureField("Новый пароль", text: $password).focused($here).textContentType(.newPassword)
                SecureField("Подтвердите пароль", text: $again).textContentType(.newPassword)
                TextField("Подсказка (рекомендуется)", text: $hint)
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if differs { Text("Пароли не совпадают.").foregroundStyle(.red) }
                    if reset { Text("Новый пароль откроет только те заметки, которые вы защитите после этого. Защищённые раньше по-прежнему открываются старым паролем, Face ID или Touch ID.") }
                    Text("Не забывайте этот пароль. Восстановить его нельзя, а без него защищённые заметки не открыть.")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(reset ? "Сбросить пароль" : changing ? "Сменить пароль" : "Выбор пароля")
        .inlineNavigationTitle()
        .toolbar {
            if first { ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { lock.prompt = nil }.tint(.primary) } }
            ToolbarItem(placement: .confirmationAction) {
                Button(role: .confirm) { busy = true; Task { await lock.create(password, hint: hint, reset: reset) } }.disabled(password.isEmpty || password != again || busy)
            }
        }
        .onAppear { here = true }
    }
}

private struct NotePasswordAsk: View {
    @State private var lock = NotesLock.shared
    @State private var password = ""
    @State private var wrong = 0
    @State private var busy = false
    @FocusState private var here: Bool

    var body: some View {
        Form {
            Section {
                SecureField("Пароль", text: $password).focused($here).textContentType(.password).onSubmit(go)
            } header: {
                VStack(spacing: 12) {
                    Image(systemName: "lock.fill").font(.system(size: 40, weight: .semibold)).foregroundStyle(Color.notes)
                    Text("Введите пароль своих заметок.").font(.body).foregroundStyle(.primary).textCase(nil).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 14)
            } footer: {
                if wrong > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Неверный пароль").foregroundStyle(.red)
                        if !lock.hint.isEmpty { Text("Подсказка: \(lock.hint)") }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sensoryFeedback(.error, trigger: wrong)
        .navigationTitle("Защищённая заметка")
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { lock.prompt = nil }.tint(.primary) }
            ToolbarItem(placement: .confirmationAction) { Button(role: .confirm, action: go).disabled(password.isEmpty || busy) }
        }
        .onAppear { here = true }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
    }

    private func go() {
        busy = true
        Task {
            if await !lock.enter(password) { wrong += 1; password = ""; here = true }
            busy = false
        }
    }
}

/// "Close All Locked Notes": on top for as long as they are open.
struct NotesLockButton: View {
    var body: some View {
        Button { Haptics.play(.weighty); withAnimation(Motion.smooth) { NotesLock.shared.close() } } label: { Label("Заблокировать все защищённые заметки", systemImage: "lock.open") }
            .help("Заблокировать все защищённые заметки")
            .accessibilityIdentifier("notes.lock")
    }
}

#if DEBUG
/// `-gmLockTest YES`: keys, passwords and closing with made-up notes, without the keychain and without a question.
extension NotesLock {
    static func test() async {
        guard UserDefaults.standard.bool(forKey: "gmLockTest") else { return }
        NoteKeychain.memory = [:]
        let lock = shared, store = NotesStore.shared, way = UserDefaults.standard.string(forKey: wayKey)
        await store.load()
        // The wrapped keys of the last run still lie beside the notes: each run has its own passwords.
        let one = UUID().uuidString, two = UUID().uuidString
        func say(_ what: String, _ ok: Bool) { print("LOCK", ok ? "ok  " : "FAIL", what) }
        func read(_ id: String) -> String? { store.notes[id].flatMap { lock.isOpen ? lock.lines(of: $0) : nil }?.last?.text }
        let early = await lock.enter(two)
        say("no key of an earlier run opens with them", !early)
        let ids = (1...3).map { n in let note = Note(lines: [NoteLine(.title, "Test \(n)"), NoteLine(.body, "secret \(n)")]); store.add(note); return note.id }
        await lock.create(one, hint: "first")
        for id in ids.prefix(2) { _ = await lock.set(id, locked: true) }
        say("two are locked, no words in the open", ids.prefix(2).allSatisfy { store.notes[$0]?.isLocked == true && store.notes[$0]?.lines.count == 1 })
        lock.close()
        say("closed", !lock.isOpen && read(ids[0]) == nil)
        let wrong = await lock.enter(two), right = await lock.enter(one)
        say("a wrong password opens nothing", !wrong)
        say("one password opens both", right && read(ids[0]) == "secret 1" && read(ids[1]) == "secret 2")
        lock.close()
        await lock.create(two, hint: "second", reset: true)
        say("after a reset the old ones stay closed", read(ids[0]) == nil)
        _ = await lock.set(ids[2], locked: true)
        say("a new one is locked and read", read(ids[2]) == "secret 3")
        lock.close()
        _ = await lock.enter(two)
        say("the new password: only the new note", read(ids[2]) == "secret 3" && read(ids[0]) == nil)
        lock.wanted = store.notes[ids[0]]?.sealed.map(keyID)
        let no = await lock.enter(two), hint = lock.hint, yes = await lock.enter(one)
        say("the old note takes the old password, with its hint", !no && hint == "first" && yes && read(ids[0]) == "secret 1" && read(ids[2]) == "secret 3")
        let minutes = UserDefaults.standard.object(forKey: restKey)
        UserDefaults.standard.set(15, forKey: restKey)
        lock.used = .now - 14 * 60
        lock.closeWhenIdle()
        say("open before the time is up", lock.isOpen)
        lock.used = .now - 15 * 60
        UserDefaults.standard.set(-1, forKey: restKey)
        lock.closeWhenIdle()
        lock.left()
        say("with the screen only: time closes nothing", lock.isOpen)
        UserDefaults.standard.set(15, forKey: restKey)
        lock.closeWhenIdle()
        say("closed after it", !lock.isOpen)
        _ = await lock.enter(one)
        lock.left()
        say("leaving the app closes nothing", lock.isOpen)
        UserDefaults.standard.set(0, forKey: restKey)
        lock.left()
        say("on leaving, when so chosen", !lock.isOpen)
        UserDefaults.standard.set(minutes, forKey: restKey)
        _ = await lock.enter(two)
        let more = (1...4).map { n in let note = Note(lines: [NoteLine(.title, "Many \(n)"), NoteLine(.body, n == 4 ? "#tag" : "word \(n)")]); store.add(note); return note.id }
        let shut = await lock.set(more, locked: true)
        say("several at once, the one with a tag stays", shut.done == 3 && shut.left == 1 && more.prefix(3).allSatisfy { store.notes[$0]?.isLocked == true })
        let free = await lock.set(more, locked: false)
        say("and the lock is taken from all of them", free.done == 3 && more.allSatisfy { store.notes[$0]?.isLocked == false } && store.notes[more[1]]?.lines.last?.text == "word 2")
        store.deleteForGood(ids + more)
        UserDefaults.standard.set(way, forKey: wayKey)
        fflush(stdout)
        exit(0)
    }
}
#endif

/// In place of the words of a note that is locked.
struct NoteLockedPage: View {
    let note: Note
    @State private var lock = NotesLock.shared

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.fill").font(.system(size: 56, weight: .semibold)).foregroundStyle(Color.notes)
            Text("Эта заметка защищена паролем.").font(.title3.weight(.semibold))
            Text(lock.problem ?? (NotesLock.hasPassword ? String(localized: "Чтобы просмотреть эту заметку, введите пароль своих заметок.") : String(localized: "Чтобы просмотреть эту заметку, используйте Face ID, Touch ID или код-пароль.")))
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Показать заметку") { Task { _ = await lock.open(note) } }.buttonStyle(.glass).controlSize(.large).padding(.top, 8).accessibilityIdentifier("note.unlock")
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
