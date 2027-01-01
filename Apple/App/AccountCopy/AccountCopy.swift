import SwiftUI

/// The copy of calendars, reminders or notes. How one kind of thing is written there is in `CopyWork`; here is what is
/// chosen, when it runs, and what is remembered. That stays on this device: one device is enough for a copy.
@MainActor @Observable
final class AccountCopy: AccountCopying {
    static let calendars = AccountCopy(.calendar, FilesCopyWork(todos: false))
    static let reminders = AccountCopy(.reminders, FilesCopyWork(todos: true))
    static let notes = AccountCopy(.notes, NotesCopyWork())

    /// What is known of a copy in one account.
    struct Box: Codable, Equatable {
        struct Part: Codable, Equatable {
            /// The calendar or list it goes into. Empty: it was deleted there, and stays away.
            var place = ""
            var marks: [String: Mark] = [:]
            var missed: [String: Missed] = [:]
            var there = 0, total = 0
        }
        struct Mark: Codable, Equatable { var print: String; var href: String }
        struct Missed: Codable, Equatable { var title: String; var why: String; var print: String }
        /// By the calendar or list of the original; for notes there is one.
        var parts: [String: Part] = [:]
        /// Everything was read once, not only the years on the screen.
        var whole = false
    }

    let use: MailboxUse
    private let work: any CopyWork
    private(set) var to: Set<String>
    private(set) var boxes: [String: Box] = [:]
    private(set) var problem: [String: String] = [:]
    private(set) var working: Set<String> = []
    private var chosen: String?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var next: Bool?
    @ObservationIgnored private var waiting: Task<Void, Never>?
    @ObservationIgnored private var ran = Date.distantPast
    private let fromKey: String, toKey: String, file: URL

    private init(_ use: MailboxUse, _ work: any CopyWork) {
        (self.use, self.work) = (use, work)
        let name = use.part?.rawValue ?? ""
        (fromKey, toKey, file) = (name + "CopyFrom", name + "CopyTo", URL.applicationSupportDirectory.appending(path: name + "-copy.json"))
        to = Set(UserDefaults.standard.stringArray(forKey: toKey) ?? [])
        chosen = UserDefaults.standard.string(forKey: fromKey)
        if let data = try? Data(contentsOf: file), let all = try? JSONDecoder().decode([String: Box].self, from: data) { boxes = all }
    }

    // MARK: Choosing

    var from: String {
        get { chosen ?? sources.first?.id ?? CopyPlace.own }
        set {
            let was = from
            guard newValue != was else { return }
            chosen = newValue
            UserDefaults.standard.set(newValue, forKey: fromKey)
            // Nothing is copied into itself.
            if to.contains(newValue) { off(newValue) }
            work.close(was)
            guard !to.isEmpty else { return }
            Task {
                let all = to
                working.formUnion(all)
                let why = await work.open(newValue)
                working.subtract(all)
                if let why { for a in to { problem[a] = why } } else { soon(after: .zero) }
            }
        }
    }

    /// Whether a copy comes from this mailbox or goes there.
    func needs(_ account: String) -> Bool { to.contains(account) || !to.isEmpty && from == account }

    var sources: [CopyPlace] { work.sources }
    var targets: [CopyPlace] { work.targets.filter { $0.id != from } }

    func count(_ account: String) -> (there: Int, total: Int)? {
        boxes[account].map { b in b.parts.filter { ours($0.key) }.values.reduce((0, 0)) { ($0.0 + $1.there, $0.1 + $1.total) } }
    }
    var missed: [CopyMissed] {
        to.sorted().flatMap { a in (boxes[a]?.parts ?? [:]).filter { ours($0.key) }.values.flatMap(\.missed.values) }
            .map { CopyMissed(name: $0.title, why: $0.why) }.sorted { $0.name < $1.name }
    }

    /// The parts of another account, chosen before this one, are kept: chosen again, it goes on where it was.
    private func ours(_ part: String) -> Bool { part.hasPrefix(from + "|") }

    func set(_ account: String, _ on: Bool) async {
        problem[account] = nil
        guard on else { off(account); return }
        working.insert(account)
        defer { working.remove(account) }
        // Both ends are only opened: what the app shows is the person's own choice.
        var why = await work.open(from)
        if why == nil { why = await work.open(account) }
        if let why {
            problem[account] = why
            for a in [from, account] { work.close(a) }
            return
        }
        to.insert(account)
        boxes[account]?.whole = false
        UserDefaults.standard.set(to.sorted(), forKey: toKey)
        soon(after: .zero)
    }

    private func off(_ account: String) {
        to.remove(account)
        UserDefaults.standard.set(to.sorted(), forKey: toKey)
        for a in [account, from] { work.close(a) }
    }

    func forget(_ account: String) {
        if to.contains(account) { off(account) }
        if chosen == account { chosen = nil; UserDefaults.standard.removeObject(forKey: fromKey) }
        if boxes.removeValue(forKey: account) != nil { keep() }
        problem[account] = nil
    }

    // MARK: Copying

    /// Something may have changed. A burst of notices is one copying, and a server is not asked more than every few minutes.
    func soon(after pause: Duration = .seconds(5)) {
        guard !to.isEmpty else { return }
        // What lies in the app itself costs no server a question.
        let rest = pause == .zero ? 0 : (from == CopyPlace.own ? min(work.rest, 20) : work.rest) - Date.now.timeIntervalSince(ran)
        waiting?.cancel()
        waiting = Task {
            try? await Task.sleep(for: max(pause, .seconds(rest)))
            guard !Task.isCancelled else { return }
            await run(all: false)
        }
    }

    func run(all: Bool) async {
        guard !to.isEmpty else { return }
        if let running { next = all || next == true; await running.value; return }
        let task = Task {
            await copy(all)
            while let more = next { next = nil; await copy(more) }
        }
        running = task
        await task.value
        running = nil
        ran = .now
    }

    private func copy(_ all: Bool) async {
        let from = from
        // Its account is gone: that is not an empty one.
        guard sources.contains(where: { $0.id == from }) else { return }
        var changed = false
        for a in to.sorted() where a != from && targets.contains(where: { $0.id == a && $0.never == nil }) {
            working.insert(a)
            do {
                let was = boxes[a] ?? Box()
                try await work.copy(from: from, to: a, box: was, all: all) { [self] box in
                    // Nothing new: nothing is written, and no screen reads anything again.
                    if box != boxes[a] {
                        changed = true
                        boxes[a] = box
                        keep()
                    }
                    // Switched off, or another original, while it was at work.
                    return to.contains(a) && self.from == from
                }
                problem[a] = nil
            } catch {
                DebugLog.write("\(use) not copied: \(error)")
                problem[a] = MailStore.shared.message(for: error)
            }
            working.remove(a)
        }
        if changed { await work.done() }
    }

    private func keep() {
        do { try JSONEncoder().encode(boxes).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) } catch { DebugLog.write("a copy was not kept: \(error)") }
    }
}

/// How one kind of thing goes from account to account.
@MainActor
protocol CopyWork {
    var sources: [CopyPlace] { get }
    var targets: [CopyPlace] { get }
    /// Seconds between two runs nobody asked for.
    var rest: Double { get }
    /// Makes sure that things of this kind can be read and written there, shown in the app or not; else what to tell the person.
    func open(_ account: String) async -> String?
    /// It may be that no copy needs this account any more.
    func close(_ account: String)
    /// `step` keeps what is done so far and says whether to go on.
    func copy(from: String, to: String, box: AccountCopy.Box, all: Bool, step: (AccountCopy.Box) -> Bool) async throws
    /// Something was looked at or written: the screens read it again.
    func done() async
}
