import Contacts
import CryptoKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// The contacts of one account, mostly iCloud, copied by themselves into the address books of mailboxes. It goes one way: new people are added there, a changed card changes its
/// copy, and nothing is ever deleted there. Whoever stood there before is left as he is. Which copy belongs to whom is
/// kept on this device only: one device is enough for it.
@MainActor @Observable
final class PeopleCopy {
    static let shared = PeopleCopy()
    private static let fromKey = "contactsCopyFrom", toKey = "contactsCopyTo"

    /// `copy` nil: he was there before, or his copy was deleted there.
    struct Mark: Codable { var print: String; var copy: String? }
    struct Refused: Codable, Identifiable { var id: String { name + why }; let name: String; let why: String; let print: String }
    struct Box: Codable {
        var marks: [String: Mark] = [:]
        var refused: [String: Refused] = [:]
        var there = 0, total = 0
        var date: Date?
    }

    private(set) var to = Set(UserDefaults.standard.stringArray(forKey: toKey) ?? [])
    private(set) var boxes: [String: Box] = [:]
    private(set) var problem: [String: String] = [:]
    private(set) var working: Set<String> = []
    private var chosen = UserDefaults.standard.string(forKey: fromKey)
    @ObservationIgnored private var running: Task<Void, Never>?
    /// Asked for meanwhile, and whether for all.
    @ObservationIgnored private var next: Bool?
    @ObservationIgnored private var waiting: Task<Void, Never>?
    @ObservationIgnored private var watch: (any NSObjectProtocol)?
    private static let file = URL.applicationSupportDirectory.appending(path: "contacts-copy.json")

    private init() {
        if let data = try? Data(contentsOf: Self.file), let all = try? JSONDecoder().decode([String: Box].self, from: data) { boxes = all }
    }

    // MARK: Choosing

    /// Where the people come from; without a choice, where the system puts new ones.
    var from: String {
        get {
            if let chosen { return chosen }
            #if DEBUG
            if PeopleBook.madeUp != nil { return "a1" }
            #endif
            return PeopleStore.shared.allowed ? PeopleStore.shared.book.defaultContainerIdentifier() : ContactsMail.own
        }
        set {
            chosen = newValue
            UserDefaults.standard.set(newValue, forKey: Self.fromKey)
            // Nobody is copied into himself.
            if to.contains(newValue) { set(off: newValue) }
            soon(after: .zero)
        }
    }

    /// The mailboxes whose server can hold contacts.
    var places: [AccountConfig] {
        let mail = MailStore.shared
        return mail.allAccounts.filter { (!mail.isOAuth($0.id) || mail.isMicrosoft($0.id)) && $0.id != from }
    }

    func set(_ account: String, _ on: Bool) async {
        problem[account] = nil
        guard on else { set(off: account); return }
        working.insert(account)
        defer { working.remove(account) }
        if !ContactsMail.shared.on.contains(account), let why = await ContactsMail.shared.set(account, true) { problem[account] = why; return }
        guard ContactsMail.shared.takesNew(account) else { problem[account] = String(localized: "Контакты на сервере не открылись."); return }
        to.insert(account)
        UserDefaults.standard.set(to.sorted(), forKey: Self.toKey)
        soon(after: .zero)
    }

    private func set(off account: String) {
        to.remove(account)
        UserDefaults.standard.set(to.sorted(), forKey: Self.toKey)
    }

    /// The mailbox is gone, or shows its contacts no more. Switched on again, whoever is there already is recognised.
    func forget(_ account: String) {
        if to.contains(account) { set(off: account) }
        if boxes.removeValue(forKey: account) != nil { keep() }
        problem[account] = nil
    }

    // MARK: Copying

    /// Something may have changed. A burst of notices is one copying.
    func soon(after pause: Duration = .seconds(3)) {
        guard !to.isEmpty else { return }
        if watch == nil {
            watch = NotificationCenter.default.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { PeopleCopy.shared.soon() }
            }
        }
        waiting?.cancel()
        waiting = Task {
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled else { return }
            await run()
        }
    }

    /// `all`: also those the server refused before, and those whose copy was deleted there.
    func run(all: Bool = false) async {
        guard !to.isEmpty else { return }
        if let running { next = all || next == true; await running.value; return }
        let task = Task {
            await work(all)
            while let more = next { next = nil; await work(more) }
        }
        running = task
        await task.value
        running = nil
    }

    private struct Person: Sendable { let id: String; let name: String; let print: String; let card: CNContact? }

    private func work(_ all: Bool) async {
        await ContactsMail.shared.load()
        let from = from
        let boxed = PeopleStore.shared.isMailbox(from)
        if !boxed && !PeopleStore.shared.allowed {
            for a in to { problem[a] = String(localized: "Нет доступа к контактам") }
            return
        }
        let known = to.map { a in (boxes[a]?.marks ?? [:]).mapValues(\.print) }
        let people = await Task.detached(priority: .utility) { () -> [Person]? in
            var out: [Person] = []
            func take(_ c: CNContact, _ id: String) {
                let print = Self.print(c)
                let needed = all || known.contains { $0[id] != print }
                out.append(Person(id: id, name: CNContactFormatter.string(from: c, style: .fullName) ?? c.organizationName, print: print, card: needed ? c : nil))
            }
            if boxed { for p in MailPeople.shared.everyone where p.account == from { take(p.card, p.id) }; return out }
            return PeopleBook.cards(in: from) { take($0, $0.identifier) } ? out : nil
        }.value
        // Not read is not empty.
        guard let people else { return }
        for a in to.sorted() where ContactsMail.shared.on.contains(a) {
            working.insert(a)
            do { try await copy(people, to: a, all: all); problem[a] = nil } catch {
                DebugLog.write("contacts not copied: \(error)")
                problem[a] = MailStore.shared.message(for: error)
            }
            working.remove(a)
        }
        keep()
    }

    private func copy(_ people: [Person], to account: String, all: Bool) async throws {
        var box = boxes[account] ?? Box()
        let new = people.filter { p in p.card != nil && (all || box.marks[p.id]?.print != p.print && box.refused[p.id]?.print != p.print) }
        let alive = Set(people.map(\.id))
        func count() {
            box.refused = box.refused.filter { alive.contains($0.key) }
            box.there = people.count { box.marks[$0.id] != nil }
            box.total = people.count
            boxes[account] = box
        }
        count()
        if !new.isEmpty {
            try await ContactsMail.shared.look(account)
            var there: [String: [(id: String, signs: Set<String>, look: String)]] = [:]
            for p in MailPeople.shared.all where p.account == account {
                let item = PersonItem(p.card, id: p.id)
                there[item.sameName, default: []].append((p.id, item.signs, Self.look(p.card)))
            }
            var todo: [(Person, ContactsMail.Write)] = []
            for p in new {
                guard let card = p.card else { continue }
                if let mark = box.marks[p.id], !(all && mark.copy == nil) {
                    if let id = mark.copy, MailPeople.shared.card(id) != nil {
                        if mark.print != p.print { todo.append((p, .init(card: card, id: id, photo: nil))) }
                        continue
                    }
                    if !all { box.marks[p.id] = Mark(print: p.print, copy: nil); continue }
                }
                let item = PersonItem(card)
                if let twin = there[item.sameName]?.first(where: { PersonItem.same($0.signs, item.signs) }) {
                    // Exactly the same card: a copy of ours from before, which goes on being one.
                    box.marks[p.id] = Mark(print: p.print, copy: twin.look == Self.look(card) ? twin.id : nil)
                    continue
                }
                there[item.sameName, default: []].append(("", item.signs, ""))
                todo.append((p, .init(card: card, id: nil, photo: nil)))
            }
            count()
            // Little by little: what is there is known even when the app is put to sleep in between.
            for start in stride(from: 0, to: todo.count, by: 10) {
                guard to.contains(account) else { return }
                let some = Array(todo[start..<min(start + 10, todo.count)])
                let ready = await Task.detached(priority: .utility) { some.map { p, w in ContactsMail.Write(card: w.card, id: w.id, photo: p.card.flatMap(Self.photo)) } }.value
                defer { count(); keep() }
                try await ContactsMail.shared.write(ready, account: account) { n, what in
                    let p = some[n].0
                    switch what {
                    case .done(let id): box.marks[p.id] = Mark(print: p.print, copy: id); box.refused[p.id] = nil
                    case .refused(let why): box.refused[p.id] = Refused(name: p.name, why: why, print: p.print)
                    }
                }
            }
        }
        box.date = .now
        count()
    }

    private func keep() {
        do { try JSONEncoder().encode(boxes).write(to: Self.file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) } catch { DebugLog.write("contacts: the copies not kept: \(error)") }
    }

    /// Changes with anything on the card.
    private nonisolated static func print(_ c: CNContact) -> String {
        var h = SHA256()
        if let d = try? CNContactVCardSerialization.data(with: [c]) { h.update(data: d) }
        if c.isKeyAvailable(CNContactImageDataKey), let d = c.imageData { h.update(data: d) }
        return h.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// What two cards are compared by when one of them has been through a server, which writes it down in its own way.
    private nonisolated static func look(_ c: CNContact) -> String {
        let p = PersonItem(c)
        return ([p.sameName, c.middleName, c.organizationName, c.jobTitle, c.birthday.map { "\($0.month ?? 0)-\($0.day ?? 0)" } ?? ""] + p.signs.sorted()
            + [c.phoneNumbers.count, c.emailAddresses.count, c.postalAddresses.count, c.urlAddresses.count, c.dates.count, c.contactRelations.count].map(String.init)).joined(separator: "|")
    }

    /// Small enough for every server.
    nonisolated static func photo(_ c: CNContact) -> Data? {
        guard c.isKeyAvailable(CNContactImageDataKey), let data = c.imageData, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                                          kCGImageSourceThumbnailMaxPixelSize: 600] as CFDictionary) else { return nil }
        return PersonFaceView.jpeg(small)
    }
}

/// "Automatic copy": from where, and into which mailboxes.
struct PeopleCopyPage: View {
    @State private var copy = PeopleCopy.shared
    @State private var store = PeopleStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Откуда", selection: Binding(get: { copy.from }, set: { copy.from = $0 })) {
                        ForEach(store.accounts) { Text($0.name).tag($0.id) }
                        if !store.accounts.contains(where: { $0.id == copy.from }) { Text(verbatim: "–").tag(copy.from) }
                    }
                }
                Section {
                    ForEach(copy.places, id: \.id) { place($0) }
                    if copy.places.isEmpty { Text("Нет ящиков").foregroundStyle(.secondary) }
                } header: { Text("Куда") } footer: {
                    Text("Новые контакты добавляются в выбранные ящики сами, изменённые меняются и там. Удалённые остаются в копии. Копия делается, когда приложение открыто, и время от времени в фоне. Включите её на одном устройстве, этого достаточно. Заметки к контактам iOS приложениям не отдаёт.")
                }
                let refused = copy.to.sorted().flatMap { copy.boxes[$0].map { Array($0.refused.values) } ?? [] }
                if !refused.isEmpty {
                    Section("Не скопированы") {
                        ForEach(refused.sorted { $0.name < $1.name }) { r in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(r.name)
                                Text(r.why).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if !copy.to.isEmpty {
                    Section {
                        Button("Скопировать сейчас") { Haptics.play(.tap); Task { await copy.run(all: true) } }.disabled(!copy.working.isEmpty)
                            .accessibilityIdentifier("contacts.copy.now")
                    } footer: { Text("Вернёт и те контакты, чью копию вы удалили в ящике.") }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Автоматическая копия")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(role: .confirm) { dismiss() } } }
        }
        #if os(macOS)
        .frame(width: 460, height: 520)
        #endif
    }

    private func place(_ a: AccountConfig) -> some View {
        let on = copy.to.contains(a.id), box = copy.boxes[a.id], busy = copy.working.contains(a.id)
        return Toggle(isOn: Binding(get: { on || busy }, set: { to in Haptics.play(.selection); Task { await copy.set(a.id, to) } })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(MailStore.shared.name(of: a))
                Group {
                    if let why = copy.problem[a.id] { Text(why).foregroundStyle(.red) } else if on, let box, box.total > 0 {
                        Text("Скопировано \(box.there) из \(box.total)").contentTransition(.numericText())
                    }
                }
                .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            .animation(Motion.smooth, value: box?.there)
        }
        .disabled(busy && !on)
        .accessibilityIdentifier("contacts.copy.\(a.email)")
    }
}
