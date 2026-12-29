import SwiftUI

/// Copying or moving mail from one mailbox to another, whatever provider each
/// one is with. The message travels as the raw bytes it arrived as, so nothing
/// in it changes; the two servers never talk to each other, the phone is the
/// go-between.
@MainActor
@Observable
final class TransferJob {
    private(set) var total = 0
    private(set) var done = 0
    private(set) var copied = 0
    private(set) var alreadyThere = 0
    private(set) var failed = 0
    private(set) var folder = ""
    private(set) var running = false
    private(set) var finished = false
    private(set) var stoppedEarly = false
    private(set) var firstError: String?
    private var task: Task<Void, Never>?

    var fraction: Double { total == 0 ? 0 : Double(done) / Double(total) }

    func cancel() { task?.cancel() }

    /// A few messages the person picked.
    func start(_ messages: [MessageHeader], to account: String, mailbox: String, remove: Bool, store: MailStore) {
        run(store: store) { job in
            job.total = messages.count
            await job.copy(messages, to: account, mailbox: mailbox, remove: remove, store: store)
        }
    }

    /// Whole folders: `pairs` is source folder → destination folder, which is
    /// made first when `to` is nil.
    func migrate(from source: String, to target: String, pairs: [FolderPair],
                 remove: Bool, store: MailStore) {
        run(store: store) { job in
            for pair in pairs {
                if Task.isCancelled { break }
                job.folder = pair.title
                var destination = pair.to
                if destination == nil {
                    do {
                        destination = try await store.engine.createMailbox(accountId: target, name: pair.createAs).name
                    } catch {
                        job.failed += 1
                        if job.firstError == nil { job.firstError = store.message(for: error) }
                        continue
                    }
                }
                guard let destinationName = destination else { continue }
                let pair = (from: pair.from, to: destinationName)
                // What the destination has is known before anything goes in,
                // so a second run adds only what is missing.
                _ = try? await store.engine.syncMessages(accountId: target, mailbox: pair.to, window: 0)
                let all = await job.everything(in: pair.from, of: source, store: store)
                job.total += all.count
                await job.copy(all, to: target, mailbox: pair.to, remove: remove, store: store)
                _ = try? await store.engine.syncMessages(accountId: target, mailbox: pair.to, window: 0)
            }
        }
    }

    private func run(store: MailStore, _ work: @escaping (TransferJob) async -> Void) {
        guard !running else { return }
        total = 0; done = 0; copied = 0; alreadyThere = 0; failed = 0
        firstError = nil; stoppedEarly = false; finished = false; running = true
        task = Task { [self] in
            await work(self)
            running = false
            finished = true
            store.reloadMessagesFromCache()
            store.refreshMailboxCounts()
        }
    }

    /// Every message of a folder, oldest first, fetched from the server as far
    /// back as it goes. A snapshot: moving messages out changes the folder.
    private func everything(in mailbox: String, of account: String, store: MailStore) async -> [MessageHeader] {
        let engine = store.engine
        _ = try? await engine.syncMessages(accountId: account, mailbox: mailbox, window: 0)
        for _ in 0..<400 {
            if Task.isCancelled { return [] }
            let got = (try? await engine.loadOlderMessages(accountId: account, mailbox: mailbox, count: 500)) ?? 0
            if got == 0 { break }
        }
        var out: [MessageHeader] = []
        while true {
            let page = (try? engine.cachedMessages(
                accountId: account, mailbox: mailbox, limit: 500, offset: UInt32(out.count), sort: .dateOldest)) ?? []
            if page.isEmpty { break }
            out += page
        }
        return out
    }

    private func copy(_ messages: [MessageHeader], to account: String, mailbox: String, remove: Bool, store: MailStore) async {
        var inARow = 0
        for message in messages {
            if Task.isCancelled { stoppedEarly = true; return }
            do {
                let outcome = try await store.engine.transferMessage(
                    fromAccount: message.accountId, fromMailbox: message.mailbox, uid: message.uid,
                    toAccount: account, toMailbox: mailbox, removeOriginal: remove)
                if outcome == .copied { copied += 1 } else { alreadyThere += 1 }
                inARow = 0
            } catch {
                failed += 1
                inARow += 1
                if firstError == nil { firstError = store.message(for: error) }
                // A dead connection fails every message the same way; do not
                // go through ten thousand of them to say so.
                if inARow >= 5 { stoppedEarly = true; done += 1; return }
            }
            done += 1
        }
    }
}

/// One folder of a whole-mailbox transfer. `to` nil means "make it, called
/// `createAs`, on the other side".
struct FolderPair {
    let from: String
    let to: String?
    let title: String
    let createAs: String
}

/// What a folder picker's "new folder" entry is tagged with.
let newFolderTag = "\u{1}new"

struct TransferRequest: Identifiable {
    let id = UUID()
    let messages: [MessageHeader]
}

/// Copy or move the picked letters to a folder of another mailbox.
struct TransferSheet: View {
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let messages: [MessageHeader]

    @State private var account: String?
    @State private var mailbox: String?
    @State private var remove = false
    @State private var newName = ""
    @State private var job = TransferJob()

    private var sourceAccounts: Set<String> { Set(messages.map(\.accountId)) }
    /// Other mailboxes only: the same one is "move".
    private var targets: [AccountConfig] {
        store.accounts.filter { !(sourceAccounts.count == 1 && sourceAccounts.contains($0.id)) }
    }

    var body: some View {
        NavigationStack {
            Form {
                if targets.isEmpty {
                    Section { Text("Нужен ещё один ящик, чтобы переносить письма. Добавьте его в «Ящики».") }
                } else {
                    Section("Куда") {
                        Picker("Ящик", selection: $account) {
                            ForEach(targets, id: \.id) { Text(store.name(of: $0)).tag(Optional($0.id)) }
                        }
                        if let account {
                            Picker("Папка", selection: $mailbox) {
                                ForEach(store.folders(of: account), id: \.name) { Text($0.displayName).tag(Optional($0.name)) }
                                Text("Новая папка…").tag(Optional(newFolderTag))
                            }
                            if mailbox == newFolderTag {
                                TextField("Название папки", text: $newName)
                            }
                        }
                    }
                    Section {
                        Toggle("Убрать из исходного ящика", isOn: $remove)
                    } footer: {
                        Text(remove
                             ? "Письма окажутся в новом ящике, а в старом уйдут в «Корзину»: там их можно вернуть."
                             : "Письма останутся и в старом ящике: это копия.")
                    }
                    TransferProgress(job: job)
                }
            }
            .navigationTitle("Перенос \(messages.count)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(job.running ? "Остановить" : "Закрыть") {
                        if job.running { job.cancel() } else { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if !job.running && !job.finished {
                        Button("Перенести") { start() }.disabled(account == nil || mailbox == nil
                                || (mailbox == newFolderTag && newName.trimmingCharacters(in: .whitespaces).isEmpty))
                    } else if job.finished {
                        Button("Готово") { dismiss() }
                    }
                }
            }
            .onAppear { if account == nil { account = (targets.first { store.engine.isUnlocked(accountId: $0.id) } ?? targets.first)?.id } }
            .onChange(of: account) { _, new in
                guard let new else { return }
                mailbox = nil
                Task {
                    await store.refreshFolders(of: new)
                    mailbox = store.folders(of: new).first { $0.role == .inbox }?.name ?? store.folders(of: new).first?.name
                }
            }
            .interactiveDismissDisabled(job.running)
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
    }

    private func start() {
        guard let account, let mailbox else { return }
        guard mailbox == newFolderTag else {
            job.start(messages, to: account, mailbox: mailbox, remove: remove, store: store)
            return
        }
        Task {
            do {
                let made = try await store.engine.createMailbox(accountId: account, name: newName)
                self.mailbox = made.name
                job.start(messages, to: account, mailbox: made.name, remove: remove, store: store)
            } catch { store.report(message: store.message(for: error)) }
        }
    }
}

/// The counts and the bar of a running or finished transfer.
struct TransferProgress: View {
    let job: TransferJob

    var body: some View {
        if job.running || job.finished {
            Section {
                if job.running {
                    ProgressView(value: job.fraction) {
                        Text(job.folder.isEmpty ? String(localized: "Переношу…") : String(localized: "Переношу: \(job.folder)"))
                    } currentValueLabel: {
                        Text("\(job.done) из \(job.total)")
                    }
                }
                if job.finished {
                    Label(job.stoppedEarly ? "Остановлено" : "Готово",
                          systemImage: job.stoppedEarly ? "exclamationmark.circle" : "checkmark.circle")
                }
                LabeledContent("Перенесено", value: "\(job.copied)")
                if job.alreadyThere > 0 { LabeledContent("Уже были там", value: "\(job.alreadyThere)") }
                if job.failed > 0 { LabeledContent("Не удалось", value: "\(job.failed)") }
            } footer: {
                if let error = job.firstError, job.failed > 0 { Text(error) }
            }
        }
    }
}

/// Move a whole mailbox's mail to another mailbox, folder by folder.
struct MigrationView: View {
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let source: AccountConfig

    @State private var target: String?
    /// Source folder name → destination folder name; absent means "skip".
    @State private var mapping: [String: String] = [:]
    @State private var remove = false
    @State private var job = TransferJob()

    private var targets: [AccountConfig] { store.accounts.filter { $0.id != source.id } }
    private var sourceFolders: [MailboxInfo] { store.folders(of: source.id) }
    private var targetFolders: [MailboxInfo] { target.map { store.folders(of: $0) } ?? [] }
    private var chosen: Int { mapping.count }

    var body: some View {
        Form {
            if targets.isEmpty {
                Section { Text("Нужен ещё один ящик, чтобы переносить почту. Добавьте его в «Ящики».") }
            } else {
                Section {
                    Picker("В ящик", selection: $target) {
                        ForEach(targets, id: \.id) { Text(store.name(of: $0)).tag(Optional($0.id)) }
                    }
                } footer: {
                    Text("Почта может быть у разных поставщиков: письма читаются из одного ящика и кладутся в другой как есть, вместе с вложениями и пометками «прочитано» и «флажок», где ящик их принимает.")
                }

                if target != nil {
                    Section {
                        ForEach(sourceFolders, id: \.name) { box in
                            Picker(selection: binding(for: box.name)) {
                                Text("Не переносить").tag(String?.none)
                                ForEach(targetFolders, id: \.name) { Text($0.displayName).tag(Optional($0.name)) }
                                Text("Новая папка «\(createName(for: box))»").tag(Optional(newFolderTag))
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(box.displayName)
                                    Text("\(box.total)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    } header: {
                        Text("Папки")
                    } footer: {
                        Text("Папки, которых нет в новом ящике, будут созданы.")
                    }
                    Section {
                        Toggle("Убрать из старого ящика", isOn: $remove)
                    } footer: {
                        Text(remove
                             ? "Каждое письмо после переноса уходит в «Корзину» старого ящика. Сначала лучше сделать копию и проверить."
                             : "Копия: в старом ящике ничего не меняется. Повторный перенос добавляет только то, чего ещё нет.")
                    }
                    TransferProgress(job: job)
                    Section {
                        if job.running {
                            Button("Остановить", role: .destructive) { job.cancel() }
                        } else {
                            Button(job.finished ? "Перенести ещё раз" : "Начать перенос") { start() }
                                .disabled(chosen == 0)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Перенос почты")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear { if target == nil { target = (targets.first { store.engine.isUnlocked(accountId: $0.id) } ?? targets.first)?.id } }
        .onChange(of: target) { _, new in
            mapping = [:]
            guard let new else { return }
            Task {
                await store.refreshFolders(of: new)
                await store.refreshFolders(of: source.id)
                mapping = Self.suggest(from: sourceFolders, to: store.folders(of: new))
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 480)
        #endif
    }

    /// The name a folder gets when it is made on the other side: its own,
    /// unless another folder of this mailbox has the same, then the whole path.
    private func createName(for box: MailboxInfo) -> String {
        let clash = sourceFolders.filter { $0.displayName.caseInsensitiveCompare(box.displayName) == .orderedSame }.count > 1
        return clash ? box.name.replacingOccurrences(of: "/", with: " - ") : box.displayName
    }

    private func binding(for name: String) -> Binding<String?> {
        Binding(get: { mapping[name] }, set: { mapping[name] = $0 })
    }

    /// Same kind of folder to the same kind (Inbox to Inbox, Sent to Sent), the
    /// rest by name; what the other side lacks is to be made there. Trash and
    /// Junk are left out unless the person asks.
    static func suggest(from: [MailboxInfo], to: [MailboxInfo]) -> [String: String] {
        var out: [String: String] = [:]
        for box in from {
            switch box.role {
            case .trash, .junk: continue
            case .other:
                out[box.name] = to.first(where: { $0.role == .other && $0.displayName.caseInsensitiveCompare(box.displayName) == .orderedSame })?.name
                    ?? newFolderTag
            default:
                out[box.name] = to.first(where: { $0.role == box.role })?.name ?? newFolderTag
            }
        }
        return out
    }

    private func start() {
        guard let target else { return }
        let pairs = sourceFolders.compactMap { box in
            mapping[box.name].map {
                FolderPair(from: box.name, to: $0 == newFolderTag ? nil : $0, title: box.displayName, createAs: createName(for: box))
            }
        }
        job.migrate(from: source.id, to: target, pairs: pairs, remove: remove, store: store)
    }
}
