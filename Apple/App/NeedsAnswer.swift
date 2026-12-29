import SwiftUI

/// "Waiting for your answer": letters that ask the person something and have not been answered, over every mailbox.
/// The engine knows the last word of each conversation (`last_words`); whether it asks for anything is read from its
/// text (`Asked`), and by the model on the device where the words alone do not tell. Answered, put away or marked
/// "no answer needed", a letter is not listed any more; the mark goes along to the person's other devices.
enum NeedsAnswer {
    /// ["Message-ID without brackets": when it was marked]
    static let key = "noAnswerNeeded"
    /// Older than this nobody waits any more.
    static let days = 30
    private static let keptFor: TimeInterval = 60 * 86_400

    private static var marks: [String: Double] { UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:] }
    static func isSettled(_ m: MessageHeader) -> Bool { !m.messageId.isEmpty && marks[Snoozed.bare(m.messageId)] != nil }

    static func settle(_ ids: [String]) {
        var all = marks.filter { $0.value > Date.now.timeIntervalSince1970 - keptFor }
        for id in ids.map(Snoozed.bare) where !id.isEmpty { all[id] = Date.now.timeIntervalSince1970 }
        UserDefaults.standard.set(all, forKey: key)
    }

    static func unsettle(_ m: MessageHeader) {
        var all = marks
        guard all.removeValue(forKey: Snoozed.bare(m.messageId)) != nil else { return }
        UserDefaults.standard.set(all, forKey: key)
    }

    /// How the verdict is kept beside the letter, so that no letter is read twice.
    static var verdictKey: String { "asked2" + AIGeneration.tag }
}

extension MailStore {
    func asksMe(_ m: MessageHeader) -> Bool { askedOfMe.contains { $0.isSame(as: m) } }

    /// Soon, and once for however many folders changed meanwhile.
    func checkAskedSoon() {
        guard !askedCheckPlanned else { return }
        askedCheckPlanned = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.askedCheckPlanned = false
            await self?.checkAsked()
        }
    }

    func checkAsked() async {
        // One that came meanwhile is not among those being looked at: again when they are done.
        guard !checkingAsked else { return checkAskedSoon() }
        checkingAsked = true
        defer { checkingAsked = false }
        let engine = engine, ids = accounts.map(\.id), since = Int64(Date.now.timeIntervalSince1970) - Int64(NeedsAnswer.days) * 86_400
        let last = await Task.detached(priority: .utility) { (try? engine.lastWords(accountIds: ids, since: since)) ?? [] }.value
        var found: [MessageHeader] = []
        for m in last where !NeedsAnswer.isSettled(m) && !Blocklist.contains(m.fromAddr) && Snoozed.until(m) == nil
            // Shops, notices and newsletters ask everybody and nobody.
            && MailCategorizer.shared.category(for: m, store: self) == .primary {
            guard await asks(m) else { continue }
            found.append(m)
            // The first time many have to be fetched: those found so far are shown already.
            if !askedRead { askedOfMe = found }
        }
        askedRead = true
        guard found != askedOfMe else { return }
        Motion.run(Motion.snappy) {
            askedOfMe = found
            objectWillChangeTick += 1
            if scope == .needsAnswer { reloadMessages() }
        }
    }

    /// A letter's words and whom it was written to. One of which only the head is here is fetched; nil when that fails
    /// now. A very large one is judged by its first lines.
    func wordsAndAudience(of m: MessageHeader, maxChars: UInt32) async -> (String, Audience)? {
        let engine = engine
        func here() -> (String, Audience)? {
            guard let text = (try? engine.cachedPlainText(accountId: m.accountId, mailbox: m.mailbox, uid: m.uid, maxChars: maxChars)) ?? nil,
                  let audience = (try? engine.audience(accountId: m.accountId, mailbox: m.mailbox, uid: m.uid)) ?? nil else { return nil }
            return (text, audience)
        }
        if let found = here() { return found }
        if m.size > 3_000_000 { return (m.preview, Audience(mass: false, answersMe: false)) }
        guard (try? await engine.messageBody(accountId: m.accountId, mailbox: m.mailbox, uid: m.uid)) != nil else { return nil }
        return here()
    }

    private func asks(_ m: MessageHeader) async -> Bool {
        let engine = engine, key = NeedsAnswer.verdictKey
        if let known = (try? engine.cachedTranslation(accountId: m.accountId, mailbox: m.mailbox, uid: m.uid, lang: key)) ?? nil { return known == "yes" }
        // Asked of everybody is asked of nobody: the headers and the greeting tell.
        guard let (whole, audience) = await wordsAndAudience(of: m, maxChars: 6000) else { return false }
        let names = [accounts.first { $0.id == m.accountId }?.displayName ?? ""] + accounts.map(\.displayName)
        let text = whole
        guard Addressed.toMe(m, text: text, audience: audience, myNames: names) else {
            try? engine.saveTranslation(accountId: m.accountId, mailbox: m.mailbox, uid: m.uid, lang: key, model: "asked", text: "no")
            return false
        }
        var verdict = await Task.detached(priority: .utility) { Asked.verdict(subject: m.subject, text: text) }.value
        if verdict == .unsure {
            guard AIAssistant.isReady else { return false }
            let ask = AIAssistant.wrap("Subject: \(m.subject)\n\n\(Asked.forModel(text).prefix(1500))")
            guard let said = try? await AIAssistant.complete(system: Asked.instructions, user: ask, store: self, maxTokens: 5, temperature: 0) else { return false }
            verdict = Asked.isYes(said) ? .yes : .no
        }
        try? engine.saveTranslation(accountId: m.accountId, mailbox: m.mailbox, uid: m.uid, lang: key, model: "asked", text: verdict == .yes ? "yes" : "no")
        return verdict == .yes
    }

    /// "No answer needed", or answered just now: gone before the server has the copy.
    func settle(_ letters: [MessageHeader]) {
        recordUndo(String(localized: "Ответ не нужен"), .settled(letters))
        NeedsAnswer.settle(letters.map(\.messageId))
        settledChanged()
    }

    func settled(answering id: String) {
        guard !id.isEmpty, askedOfMe.contains(where: { Snoozed.bare($0.messageId) == Snoozed.bare(id) }) else { return }
        NeedsAnswer.settle([id])
        settledChanged()
    }

    func settledChanged() {
        let left = askedOfMe.filter { !NeedsAnswer.isSettled($0) }
        if left.count != askedOfMe.count {
            Motion.run(Motion.snappy) {
                askedOfMe = left
                objectWillChangeTick += 1
                if scope == .needsAnswer { reloadMessages() }
            }
        }
        checkAskedSoon()
    }
}

/// "No answer needed" in the menus of a letter that is listed there.
struct NoAnswerButton: View {
    @Environment(MailStore.self) private var store
    let letters: [MessageHeader]

    var body: some View {
        let asked = letters.filter(store.asksMe)
        if !asked.isEmpty {
            Button("Ответ не нужен", systemImage: "checkmark.bubble") {
                Haptics.play(.success)
                store.settle(asked)
            }
        }
    }
}
