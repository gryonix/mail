import SwiftUI

/// People under "To:", as in the system Mail: names from Contacts and those written to before, while a name or an
/// address is typed. One for the whole letter, whichever of its three fields is typed in.
@MainActor @Observable
final class PeopleSearch {
    fileprivate(set) var found: [ContactSuggestions.Item] = []
    fileprivate(set) var query = ""
    fileprivate(set) var frame: CGRect = .zero
    /// Names for the capsules, by the address in lower case.
    private(set) var names: [String: String] = [:]
    @ObservationIgnored private var take: (String) -> Void = { _ in }
    @ObservationIgnored private var search: Task<Void, Never>?

    /// Called with every letter; an address already in the field is not offered again.
    func typed(_ text: String, except taken: [String], frame: CGRect, take: @escaping (String) -> Void) {
        self.take = take
        self.frame = frame
        search?.cancel()
        let asked = text.trimmingCharacters(in: .whitespaces)
        guard !asked.isEmpty else { stop(); return }
        let own = Set(taken.map { $0.lowercased() })
        search = Task {
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            let all = await ContactSuggestions.shared.find(asked, limit: 30)
            guard !Task.isCancelled else { return }
            query = asked
            found = all.filter { !own.contains($0.id) && $0.address.caseInsensitiveCompare(asked) != .orderedSame }
        }
    }

    func moved(to frame: CGRect) { if !found.isEmpty { self.frame = frame } }

    func stop() {
        search?.cancel()
        if !found.isEmpty { found = [] }
    }

    func pick(_ item: ContactSuggestions.Item) {
        Haptics.play(.selection)
        if !item.name.isEmpty { names[item.id] = item.name }
        stop()
        take(item.address)
    }

    /// What Return does with a name: takes the first one found. False leaves the text as it is.
    func pickFirst(for text: String) -> Bool {
        guard !text.contains("@"), let first = found.first else { return false }
        pick(first)
        return true
    }

    /// Names for addresses that were there already: from Contacts, else as people sign themselves.
    func learn(_ addresses: [String]) async {
        let wanted = Set(addresses.map { $0.lowercased() }).subtracting(names.keys)
        guard !wanted.isEmpty else { return }
        let engine = MailStore.shared.engine
        let signed = await Task.detached(priority: .userInitiated) { (try? engine.senderNames(addresses: Array(wanted))) ?? [:] }.value
        let book = await ContactSuggestions.shared.names(of: wanted)
        for (address, name) in signed.merging(book, uniquingKeysWith: { $1 }) where !name.isEmpty { names[address] = name }
    }

    /// Reads who the letters already sent went to.
    static func readWritten() async {
        let store = MailStore.shared, engine = store.engine, accounts = store.accounts.map(\.id)
        let people = await Task.detached(priority: .utility) { () -> [ContactSuggestions.Item] in
            var last: [String: (address: String, date: Int64)] = [:]
            for account in accounts {
                guard let box = (try? engine.mailboxForRole(accountId: account, role: .sent)) ?? nil else { continue }
                for letter in (try? engine.cachedMessages(accountId: account, mailbox: box, limit: 600, offset: 0, sort: .dateNewest)) ?? [] {
                    for part in (letter.toAddrs + "," + letter.ccAddrs).split(separator: ",") {
                        let address = part.trimmingCharacters(in: .whitespaces)
                        guard address.contains("@"), (last[address.lowercased()]?.date ?? .min) < letter.dateUnix else { continue }
                        last[address.lowercased()] = (address, letter.dateUnix)
                    }
                }
            }
            let names = (try? engine.senderNames(addresses: Array(last.keys))) ?? [:]
            return last.sorted { $0.value.date > $1.value.date }.map { .init(name: names[$0.key] ?? "", address: $0.value.address) }
        }.value
        await ContactSuggestions.shared.know(written: people)
    }
}

extension View {
    func peopleList(_ search: PeopleSearch) -> some View { overlay(alignment: .top) { PeopleList(search: search) } }
}

/// Over the letter from under the field down to the keyboard on the phone; a card under the field on the Mac.
private struct PeopleList: View {
    let search: PeopleSearch

    var body: some View {
        GeometryReader { geo in
            let top = max(search.frame.maxY - geo.frame(in: .global).minY + 11, 0)
            if !search.found.isEmpty {
                rows
                    #if os(iOS)
                    .frame(height: max(geo.size.height - top, 120))
                    .background(Color(uiColor: .systemBackground))
                    .overlay(alignment: .top) { Divider() }
                    #else
                    .frame(width: min(380, geo.size.width - 32), height: min(CGFloat(search.found.count) * 44 + 12, 280))
                    .glassEffect(.regular, in: .rect(cornerRadius: 14, style: .continuous))
                    .padding(.leading, 16)
                    #endif
                    .offset(y: top)
                    .transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.2), value: search.found.isEmpty)
    }

    private var rows: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(search.found) { item in
                    Button { search.pick(item) } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            if !item.name.isEmpty { marked(item.name).lineLimit(1) }
                            marked(item.address)
                                .font(item.name.isEmpty ? .body : .subheadline)
                                .foregroundStyle(item.name.isEmpty ? .primary : .secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                        .padding(.horizontal, 16)
                        #if os(iOS)
                        .padding(.vertical, 8)
                        #else
                        .padding(.vertical, 4)
                        #endif
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    #if os(iOS)
                    Divider().padding(.leading, 16)
                    #endif
                }
            }
            #if os(macOS)
            .padding(.vertical, 6)
            #endif
        }
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
    }

    /// The letters typed are bold where a word begins with them.
    private func marked(_ whole: String) -> Text {
        var text = AttributedString(whole)
        if let r = text.range(of: search.query, options: [.caseInsensitive, .diacriticInsensitive]) {
            text[r].inlinePresentationIntent = .stronglyEmphasized
        }
        return Text(text)
    }
}
