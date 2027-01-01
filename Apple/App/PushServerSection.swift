import SwiftUI

/// The address of the person's own push server; empty, there is none, and nothing is offered in its place. A server gets the
/// passwords of the mailboxes pushed through it, so naming one is agreed to in words first.
struct PushServerSection: View {
    @Environment(MailStore.self) private var store
    @AppStorage(PushRelay.urlKey) private var saved = ""
    @State private var text = ""
    @State private var check = Check.idle

    private enum Check { case idle, working, found, notAPushServer, unreachable }

    private var typed: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var valid: Bool {
        guard let url = URL(string: typed), let scheme = url.scheme?.lowercased(), url.host != nil else { return false }
        return scheme == "https" || scheme == "http"
    }
    /// Unencrypted only at home: the passwords go there.
    private var safe: Bool { addressIsSafe(url: typed) }
    private var changed: Bool { typed != PushRelay.serverURL }
    /// The mailboxes that use the server now, and the most their push says.
    private var pushed: [AccountConfig] { store.accounts.filter { Delivery.get($0.id).push } }
    private var strongest: DeliveryDetail {
        pushed.map { Delivery.get($0.id).detail }.max { $0.rank < $1.rank } ?? .wake
    }

    var body: some View {
        Section {
            TextField("Адрес", text: $text, prompt: Text(verbatim: "https://push.example.com"))
                .urlField()
                .onSubmit { Task { await verify() } }
            if !typed.isEmpty, !valid {
                Label("Адрес должен начинаться с http:// или https://", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            } else if !typed.isEmpty, !safe {
                Label("Без шифрования (http://) можно только в домашней сети. Для адреса в интернете нужен https://", systemImage: "lock.open")
                    .font(.footnote).foregroundStyle(.orange)
            }
            HStack {
                Button("Проверить") { Task { await verify() } }
                    .disabled(check == .working || !valid || !safe)
                switch check {
                case .idle: EmptyView()
                case .working: ProgressView().controlSize(.small)
                case .found: Label("Сервер отвечает", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .notAPushServer: Label("Это не push-сервер gryonixMail", systemImage: "questionmark.circle.fill").foregroundStyle(.orange)
                case .unreachable: Label("Сервер не отвечает", systemImage: "xmark.circle.fill").foregroundStyle(.red)
                }
                Spacer()
                if !typed.isEmpty {
                    Button("Убрать сервер") { text = "" }.buttonStyle(.borderless)
                }
            }
            .font(.callout)
            if changed {
                Button("Применить") {
                    if !typed.isEmpty, !pushed.isEmpty, !PushRelay.hasConsented(to: typed) {
                        DeliveryDesk.shared.ask(typed, detail: strongest, microsoft: pushed.contains { store.isOAuth($0.id) }) { apply() }
                    } else { apply() }
                }
                .disabled(!typed.isEmpty && (!valid || !safe))
            }
        } header: {
            InfoHeader(String(localized: "Свой push-сервер"), note: String(localized: "Не обязательно. Адрес вашего сервера, который следит за ящиками, например http://192.168.178.100:8490. Пусто: сервера нет, и о письмах сообщают почтовый сервис или ваш Mac."))
        }
        .onAppear { text = PushRelay.serverURL }
        .onChange(of: text) { _, _ in check = .idle }
    }

    /// Asks the server who it is: a gryonixMail push relay answers /v1/status with `ok`.
    private func verify() async {
        check = .working
        let root = typed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: root + "/v1/status") else { check = .unreachable; return }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("gryonixMail", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let ok = (response as? HTTPURLResponse)?.statusCode == 200
                && ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["ok"] as? Bool == true
            check = ok ? .found : .notAPushServer
        } catch {
            check = .unreachable
        }
    }

    private func apply() {
        saved = typed
        Task { await PushRelay.sync(store: store) }
    }
}
