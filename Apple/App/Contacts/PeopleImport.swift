import Contacts
import SwiftUI
import UniformTypeIdentifiers

/// What can lie over the section "Contacts".
enum PeopleAsk: Identifiable {
    case read(URL), apple, export(PeoplePlace), copy
    var id: String {
        switch self {
        case .read(let url): url.absoluteString
        case .apple: "apple"
        case .export: "export"
        case .copy: "copy"
        }
    }

    @MainActor static func open(_ url: URL) { PeopleStore.shared.asking = .read(url) }
}

/// The button with the three dots: people from a file and into one, and the copy that makes itself.
struct PeopleMenu: View {
    let place: PeoplePlace
    @State private var store = PeopleStore.shared
    @State private var picking = false

    var body: some View {
        #if os(macOS)
        // Room enough in the window: a button for each.
        Group { parts }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.vCard]) { if case .success(let url) = $0 { PeopleAsk.open(url) } }
        #else
        Menu { parts } label: { Label("Ещё", systemImage: "ellipsis") }
            .accessibilityIdentifier("contacts.more")
            .fileImporter(isPresented: $picking, allowedContentTypes: [.vCard]) { if case .success(let url) = $0 { PeopleAsk.open(url) } }
        #endif
    }

    @ViewBuilder private var parts: some View {
        Button { picking = true } label: { Label("Импортировать из файла", systemImage: "square.and.arrow.down") }
            .help("Импортировать из файла").disabled(store.homes.isEmpty)
        Button { store.asking = .export(place) } label: { Label("Экспортировать", systemImage: "square.and.arrow.up") }
            .help("Экспортировать").disabled(store.count(place) == 0)
        #if os(iOS)
        Divider()
        #endif
        Button { store.asking = .copy } label: { Label("Автоматическая копия", systemImage: "arrow.triangle.2.circlepath") }
            .help("Автоматическая копия")
    }
}

struct PeopleAskPage: View {
    let ask: PeopleAsk

    var body: some View {
        switch ask {
        case .read(let url): PeopleImport(url: url)
        case .apple: PeopleImport(url: nil)
        case .export(let place): PeopleExport(people: PeopleStore.shared.list(place).map(\.id), name: PeopleStore.shared.title(place))
        case .copy: AccountCopyPage(copy: PeopleCopy.shared)
        }
    }
}

/// The people of a file, and where they are to go. Those who are there already are not ticked.
private struct PeopleImport: View {
    /// Nil: once out of Apple's Contacts. The access is asked for here, and nothing of it is kept but the copies.
    let url: URL?
    private struct Found: Identifiable, Sendable { let id: Int; let card: CNContact; let item: PersonItem }

    @State private var store = PeopleStore.shared
    @State private var found: [Found]?
    @State private var picked: Set<Int> = []
    @State private var there: Set<Int> = []
    @State private var home = ""
    @State private var notes = false
    @State private var closed = false
    @State private var done: Int?
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if closed {
                    ContentUnavailableView("Нет доступа к контактам", systemImage: "person.crop.circle.badge.xmark", description: Text("Разрешите доступ в Настройках или сохраните контакты файлом .vcf и импортируйте его."))
                } else if let found, !found.isEmpty { form(found) } else if found != nil {
                    ContentUnavailableView("В файле нет контактов", systemImage: "person.crop.circle.badge.questionmark", description: Text("Подходят файлы vCard (.vcf): так сохраняют контакты Apple, Google и Outlook."))
                } else { ProgressView() }
            }
            .navigationTitle("Импорт контактов")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { CancelButton { dismiss() }.disabled(done != nil) }
                ToolbarItem(placement: .confirmationAction) {
                    if done != nil { ProgressView().controlSize(.small) } else {
                        ConfirmButton { Task { await add() } }.disabled(picked.isEmpty || home.isEmpty).accessibilityIdentifier("contacts.import")
                    }
                }
            }
        }
        .interactiveDismissDisabled(done != nil)
        .task { await read() }
        .onChange(of: home) { compare() }
        .onChange(of: store.revision) { if done == nil { compare() } }
        #if os(macOS)
        .frame(width: 440, height: 560)
        #endif
    }

    private func form(_ found: [Found]) -> some View {
        Form {
            Section {
                Picker("Куда", selection: $home) { ForEach(store.homes) { Text($0.name).tag($0.id) } }
                if let done { ProgressView(value: Double(done), total: Double(max(picked.count, 1))) }
                if let problem { Label(problem, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.red) }
            } footer: { if notes { Text("В файле есть заметки к контактам. iOS не даёт приложениям их записывать, поэтому они не попадут в контакты.") } }
            Section {
                ForEach(found) { f in
                    Button {
                        Haptics.play(.selection)
                        picked.formSymmetricDifference([f.id])
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: picked.contains(f.id) ? "checkmark.circle.fill" : "circle").font(.title2)
                                .foregroundStyle(picked.contains(f.id) ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                                .contentTransition(.symbolEffect(.replace))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.item.title)
                                let detail = f.item.phones.first?.text ?? f.item.emails.first?.text ?? ""
                                if there.contains(f.id) { Text("Уже есть").font(.subheadline).foregroundStyle(.secondary) } else if !detail.isEmpty { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                HStack {
                    Text("Выбрано: \(picked.count)").monospacedDigit().contentTransition(.numericText())
                    Spacer()
                    if picked.count < found.count { Button("Выбрать все") { withAnimation(Motion.smooth) { picked = Set(found.map(\.id)) } }.font(.subheadline) }
                }
                .textCase(nil)
            }
        }
        .formStyle(.grouped)
        .disabled(done != nil)
    }

    private func read() async {
        guard found == nil else { return }
        await store.load()
        if url == nil {
            let book = CNContactStore()
            if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined { _ = try? await book.requestAccess(for: .contacts) }
            let status = CNContactStore.authorizationStatus(for: .contacts)
            guard status != .denied, status != .restricted, status != .notDetermined else { closed = true; return }
        }
        let url = url
        let (all, notes) = await Task.detached(priority: .userInitiated) { () -> ([Found], Bool) in
            guard let url else {
                var cards: [CNContact] = []
                let request = CNContactFetchRequest(keysToFetch: PeopleBook.whole)
                request.unifyResults = true
                try? CNContactStore().enumerateContacts(with: request) { c, _ in cards.append(c) }
                return (cards.enumerated().map { Found(id: $0, card: $1, item: PersonItem($1, id: "file|\($0)")) }.filter { !$0.item.words.trimmed.isEmpty }, false)
            }
            let open = url.startAccessingSecurityScopedResource()
            defer { if open { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url), let cards = try? CNContactVCardSerialization.contacts(with: data) else { return ([], false) }
            let list = cards.enumerated().map { Found(id: $0, card: $1, item: PersonItem($1, id: "file|\($0)")) }.filter { !$0.item.words.trimmed.isEmpty }
            return (list, cards.contains { $0.isKeyAvailable(CNContactNoteKey) && !$0.note.isEmpty })
        }.value
        self.notes = notes
        if home.isEmpty { home = store.homes.first { $0.id == ContactsMail.own }?.id ?? store.usualHome ?? "" }
        found = all.sorted { $0.item.sortKey.localizedStandardCompare($1.item.sortKey) == .orderedAscending }
        compare()
    }

    /// Who stands in the chosen account already.
    private func compare() {
        guard let found else { return }
        let here = Dictionary(grouping: store.list(.account(home)), by: \.sameName)
        there = Set(found.filter { f in here[f.item.sameName]?.contains { PersonItem.same($0.signs, f.item.signs) } == true }.map(\.id))
        picked = Set(found.map(\.id)).subtracting(there)
    }

    private func add() async {
        guard let found else { return }
        let some = found.filter { picked.contains($0.id) }
        problem = nil
        done = 0
        defer { done = nil }
        var refused = 0, why = ""
        if store.isMailbox(home) {
            for start in stride(from: 0, to: some.count, by: 10) {
                let part = Array(some[start..<min(start + 10, some.count)])
                let ready = await Task.detached(priority: .userInitiated) { part.map { ContactsMail.Write(card: $0.card, id: nil, photo: PeopleCopy.photo($0.card)) } }.value
                do {
                    try await ContactsMail.shared.write(ready, account: home) { n, what in
                        switch what {
                        case .done: picked.remove(part[n].id); there.insert(part[n].id)
                        case .refused(let text): refused += 1; why = text
                        }
                    }
                } catch {
                    problem = MailStore.shared.message(for: error)
                    Haptics.play(.failure)
                    return
                }
                withAnimation(Motion.smooth) { done = start + part.count }
            }
        } else if let text = store.add(some.map(\.card), to: home) {
            problem = text
            return
        }
        guard refused == 0 else {
            problem = String(localized: "Не добавлено: \(refused).") + " " + why
            Haptics.play(.failure)
            return
        }
        Haptics.play(.success)
        dismiss()
    }
}
