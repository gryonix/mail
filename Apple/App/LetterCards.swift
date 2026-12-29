import SwiftUI

/// What the cards above a letter show, worked out before the letter is on screen and kept while the app runs.
/// Looked for anew at every opening, a card slid in over the text each time.
@MainActor
enum LetterCards {
    struct Shown {
        var events: [DetectedEvent] = []
        var tickets: [WalletTicket] = []
        var links: [WalletLink] = []
        /// Invitations from this letter as the calendar keeps them.
        var kept: [String: CalEvent] = [:]
        var calendar = LetterReader.Compared()
        var languages: [String] = []
        /// Everything slow has been asked: the titles the model thinks up, the languages.
        var finished = false
    }

    private static var ready: [String: Shown] = [:]
    private static var order: [String] = []
    private static var working: [String: Task<Shown, Never>] = [:]

    /// The same letter read otherwise (its certificate came, its files were fetched) is another entry.
    static func key(_ m: MessageHeader, _ b: MessageBody) -> String {
        "\(m.accountId)|\(m.mailbox)|\(m.uid)|\(b.attachments.count)|\(b.html?.utf8.count ?? 0)|\(b.text?.utf8.count ?? 0)"
    }

    static func known(_ m: MessageHeader, _ b: MessageBody) -> Shown? { ready[key(m, b)] }

    static func keep(_ shown: Shown, for m: MessageHeader, _ b: MessageBody) {
        let k = key(m, b)
        if ready.updateValue(shown, forKey: k) == nil { order.append(k) }
        if order.count > 60 { ready[order.removeFirst()] = nil }
    }

    /// What there is to show; asked for twice at once, it is worked out once.
    static func find(_ m: MessageHeader, _ b: MessageBody, store: MailStore) async -> Shown {
        if let shown = known(m, b) { return shown }
        let k = key(m, b)
        if let task = working[k] { return await task.value }
        let task = Task { () -> Shown in
            let reader = LetterReader(message: m, letter: b, store: store)
            var out = Shown()
            let got = await reader.read()
            (out.events, out.tickets, out.links) = (got.events, got.tickets, got.links)
            // An invitation goes into the calendar as soon as it is seen (not answered yet),
            // and a cancellation marks the kept one, as the system calendar does.
            let me = CalendarStore.myAddresses
            for e in out.events where e.source == .invitation && (e.asks(me) || e.method == "CANCEL" || e.cancelled) {
                if let held = await MailInvitations.keep(e, me: me, account: m.accountId) { out.kept[e.id] = held }
            }
            // A title thought up before is there from the start.
            if out.events.allSatisfy({ $0.source == .text }), MailEventLinks.find(keys: reader.keys(out.events)) == nil {
                for i in out.events.indices { if let title = reader.knownTitle(of: out.events[i]) { out.events[i].title = title } }
            }
            out.calendar = await reader.compare(out.events)
            return out
        }
        working[k] = task
        let shown = await task.value
        working[k] = nil
        if known(m, b) == nil { keep(shown, for: m, b) }
        return shown
    }

    /// The result of a piece of work if it is there in time; the work goes on either way.
    static func soon<T: Sendable>(_ work: Task<T, Never>, within limit: Duration) async -> T? {
        await withCheckedContinuation { (go: CheckedContinuation<T?, Never>) in
            var gone = false
            func answer(_ value: T?) { if !gone { gone = true; go.resume(returning: value) } }
            Task { @MainActor in answer(await work.value) }
            Task { @MainActor in try? await Task.sleep(for: limit); answer(nil) }
        }
    }
}

/// Cards the person closed. By the letter's own `Message-ID`, which stays when the letter moves, and by what the
/// card was about: the next letter of the same conversation does not bring the same card again.
enum ClosedCards {
    static let key = "dismissedMailEvents"

    static func marks(_ m: MessageHeader, ticket: Bool, events: [DetectedEvent]) -> [String] {
        func bare(_ s: String) -> String { s.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")) }
        let own = bare(m.messageId), letter = own.isEmpty ? "\(m.accountId)|\(m.mailbox)|\(m.uid)" : "id:" + own
        if ticket { return ["wallet " + letter] }
        let root = bare(m.references.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? (m.inReplyTo.isEmpty ? m.messageId : m.inReplyTo))
        return [letter] + (root.isEmpty ? [] : events.map { "about:\(root) \(Int($0.start.timeIntervalSince1970))" })
    }

    static func isClosed(_ m: MessageHeader, ticket: Bool = false, events: [DetectedEvent] = [], in raw: String) -> Bool {
        let closed = Set(raw.split(separator: "\n").map(String.init))
        // Up to 2026-12-25 only the place of the letter was written down.
        if !ticket, closed.contains("\(m.accountId)|\(m.mailbox)|\(m.uid)") { return true }
        let marks = marks(m, ticket: ticket, events: events)
        return closed.contains(marks[0]) || marks.count > 1 && marks.dropFirst().allSatisfy(closed.contains)
    }

    static func close(_ m: MessageHeader, ticket: Bool = false, events: [DetectedEvent] = [], in raw: String) -> String {
        let new = marks(m, ticket: ticket, events: events)
        return (raw.split(separator: "\n").map(String.init).filter { !new.contains($0) } + new).suffix(1000).joined(separator: "\n")
    }
}
