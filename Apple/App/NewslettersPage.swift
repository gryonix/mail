import SwiftUI

/// The lists that were left from this app, so that they are not offered again. A letter that comes later says it is one still.
enum LeftLists {
    private static let key = "leftNewsletters"
    static func name(_ address: String, _ account: String) -> String { account + "|" + address.lowercased() }
    static var all: [String: Double] { UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:] }
    static func add(_ address: String, _ account: String) {
        var now = all
        now[name(address, account)] = Date.now.timeIntervalSince1970
        UserDefaults.standard.set(now, forKey: key)
    }
}

/// Everybody who sends newsletters, those who write most first, and a way out of several at once. Read from the letters
/// on this device; nothing is sent before the person has confirmed it.
struct NewslettersPage: View {
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var found: [Newsletter]?
    @State private var chosen: Set<String> = []
    @State private var state: [String: Leaving] = [:]
    @State private var asking = false
    @State private var working = false

    private enum Leaving: Equatable { case going, left, failed }
    private static let days = 90

    private var list: [Newsletter] { found ?? [] }
    private var quick: [Newsletter] { list.filter { $0.leave.oneClick && !$0.leave.httpsUrl.isEmpty } }
    private var slow: [Newsletter] { list.filter { !($0.leave.oneClick && !$0.leave.httpsUrl.isEmpty) } }
    private var open: [Newsletter] { quick.filter { state[id($0)] != .left } }
    private var picked: [Newsletter] { open.filter { chosen.contains(id($0)) } }

    private func id(_ n: Newsletter) -> String { LeftLists.name(n.fromAddr, n.accountId) }

    var body: some View {
        Form {
            if found == nil {
                Section { HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Ищу рассылки…").foregroundStyle(.secondary) } }
            } else if list.isEmpty {
                ContentUnavailableView("Рассылок не нашлось", systemImage: "newspaper", description: Text("Здесь появятся отправители рассылок, чьи письма уже загружены на это устройство."))
            }
            if !quick.isEmpty {
                Section {
                    ForEach(quick, id: \.self.fromAddrAndAccount) { row($0) }
                } header: {
                    HStack {
                        Text("Отписка одним нажатием")
                        Spacer()
                        Button(picked.count == open.count ? "Снять выбор" : "Выбрать все") {
                            chosen = picked.count == open.count ? [] : Set(open.map(id))
                        }
                        .font(.footnote).textCase(nil).disabled(open.isEmpty || working)
                    }
                } footer: { Text("Число показывает письма за последние 90 дней.") }
            }
            if !slow.isEmpty {
                Section {
                    ForEach(slow, id: \.self.fromAddrAndAccount) { byHand($0) }
                } header: { Text("Отписка вручную") } footer: { Text("Откроется страница рассылки или готовое письмо с просьбой отписать вас.") }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Все рассылки")
        .inlineNavigationTitle()
        .safeAreaInset(edge: .bottom) {
            if !picked.isEmpty {
                Button { asking = true } label: {
                    Group { if working { ProgressView().controlSize(.small) } else { Text("Отписаться: \(picked.count)") } }
                        .frame(maxWidth: .infinity, minHeight: 28)
                }
                .glassButton(prominent: true).controlSize(.large)
                .disabled(working)
                .padding(.horizontal, 20).padding(.bottom, 8)
                .accessibilityIdentifier("newsletters.leave")
            }
        }
        .confirmationDialog("Отписаться от рассылок: \(picked.count)?", isPresented: $asking, titleVisibility: .visible) {
            Button("Отписаться", role: .destructive) { Task { await leave(picked) } }
            Button("Отмена", role: .cancel) {}
        } message: { Text("Каждому отправителю уйдёт один запрос на отписку. Письма, которые уже пришли, останутся.") }
        .task { await read() }
    }

    private func words(_ n: Newsletter) -> some View {
        HStack(spacing: 12) {
            AvatarCircle(address: n.fromAddr, name: n.fromName, diameter: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text(n.fromName.isEmpty ? n.fromAddr : n.fromName).lineLimit(1)
                Text(n.fromAddr).font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                if store.accounts.count > 1, let a = store.allAccounts.first(where: { $0.id == n.accountId }) {
                    Text(store.name(of: a)).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Text(n.count, format: .number).monospacedDigit().foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }

    private func row(_ n: Newsletter) -> some View {
        let key = id(n), how = state[key], on = chosen.contains(key)
        return Button {
            Haptics.play(.selection)
            if on { chosen.remove(key) } else { chosen.insert(key) }
        } label: {
            HStack(spacing: 12) {
                switch how {
                case .going: ProgressView().controlSize(.small).frame(width: 22)
                case .left: Image(systemName: "checkmark.circle").foregroundStyle(.green).frame(width: 22)
                default: Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary)).frame(width: 22)
                }
                VStack(alignment: .leading, spacing: 2) {
                    words(n)
                    if how == .left { Text("Вы отписаны от рассылки.").font(.footnote).foregroundStyle(.secondary) }
                    if how == .failed { Text("Сервер рассылки не принял отписку.").font(.footnote).foregroundStyle(.orange) }
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(working || how == .left)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func byHand(_ n: Newsletter) -> some View {
        Button {
            // The composer lies over the main window, not over this page.
            #if os(iOS)
            if n.leave.httpsUrl.isEmpty { dismiss() }
            #endif
            MailingListBanner.byHand(n.leave, account: n.accountId, store: store)
        } label: { words(n) }
            .buttonStyle(.plain)
    }

    private func read() async {
        guard found == nil else { return }
        let engine = store.engine, accounts = store.accounts.map(\.id)
        let since = Int64(Date.now.timeIntervalSince1970) - Int64(Self.days * 86_400)
        let all = await Task.detached(priority: .userInitiated) { accounts.flatMap { (try? engine.newsletters(accountId: $0, since: since)) ?? [] } }.value
        let left = LeftLists.all
        // Left already, and nothing has come since: not shown. A day of grace for what was on its way.
        found = all.filter { n in left[id(n)].map { Double(n.lastUnix) > $0 + 86_400 } ?? true }
            .sorted { ($0.count, $0.lastUnix) > ($1.count, $1.lastUnix) }
    }

    private func leave(_ lists: [Newsletter]) async {
        working = true
        defer { working = false }
        for n in lists {
            let key = id(n)
            state[key] = .going
            let ok = await MailingListBanner.oneClick(n.leave)
            state[key] = ok ? .left : .failed
            if ok { chosen.remove(key); LeftLists.add(n.fromAddr, n.accountId) }
        }
        Haptics.play(state.values.contains(.failed) ? .failure : .success)
    }
}

private extension Newsletter { var fromAddrAndAccount: String { accountId + "|" + fromAddr } }
