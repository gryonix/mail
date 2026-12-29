import Network
import Observation
import SwiftUI

/// Whether each mailbox answers: known from the last time its server was asked for the folders, which every refresh does.
@MainActor @Observable
final class AccountHealth {
    static let shared = AccountHealth()

    enum State: Equatable { case unknown, works, offline, trouble(String) }

    private var last: [String: State] = [:]
    private var online = true
    @ObservationIgnored private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { path in
            let on = path.status != .unsatisfied
            Task { @MainActor in if AccountHealth.shared.online != on { AccountHealth.shared.online = on } }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    func state(of id: String) -> State { online ? last[id] ?? .unknown : .offline }

    func works(_ id: String) { note(id, .works) }
    /// Without a network it says nothing about the mailbox.
    func failed(_ id: String, _ why: String) { if online { note(id, .trouble(why)) } }
    private func note(_ id: String, _ s: State) { if last[id] != s { last[id] = s } }
}

extension MailStore {
    /// The folders of a mailbox from its server; what comes of it is what its mark shows.
    @discardableResult
    func askFolders(_ id: String) async throws -> [MailboxInfo] {
        do {
            let folders = try await engine.syncMailboxes(accountId: id)
            AccountHealth.shared.works(id)
            return folders
        } catch {
            if !(error is CancellationError) { AccountHealth.shared.failed(id, message(for: error)) }
            throw error
        }
    }
}

/// The mark beside a mailbox: green while it works, red when it does not. In the settings only.
struct HealthDot: View {
    let account: AccountConfig
    private var state: AccountHealth.State { AccountHealth.shared.state(of: account.id) }

    var body: some View {
        if account.useMail {
            Circle().fill(color).frame(width: 9, height: 9)
                .animation(Motion.smooth, value: state)
                .help(state.words)
                .accessibilityElement().accessibilityLabel(state.words).accessibilityIdentifier("mailbox.health")
        }
    }

    private var color: Color {
        switch state {
        case .works: .green
        case .trouble: .red
        case .unknown, .offline: .gray.opacity(0.5)
        }
    }
}

extension AccountHealth.State {
    var words: String {
        switch self {
        case .works: String(localized: "Работает")
        case .offline: String(localized: "Нет сети")
        case .unknown: String(localized: "Ещё не проверено")
        case .trouble(let why): why
        }
    }
}
