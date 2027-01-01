import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// "This message is from a mailing list" with a way out, read from the letter's own
/// `List-Unsubscribe` headers. Nothing is sent until the person asks and confirms.
struct MailingListBanner: View {
    @Environment(MailStore.self) private var store
    let message: MessageHeader

    @State private var info: UnsubscribeInfo?
    @State private var confirming = false
    @State private var working = false
    @State private var result: String?
    @AppStorage("dismissedListBanners") private var dismissed = ""

    private var dismissedSenders: Set<String> { Set(dismissed.split(separator: ",").map(String.init)) }
    private var sender: String { message.fromAddr.lowercased() }

    var body: some View {
        Group {
            if let info, !dismissedSenders.contains(sender) {
                HStack(spacing: 12) {
                    Image(systemName: "envelope.badge.minus")
                        .font(.title2)
                        .foregroundStyle(.tint)
                    Text(result ?? String(localized: "Это письмо из рассылки."))
                        .font(.callout.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if result == nil {
                        Button {
                            confirming = true
                        } label: {
                            if working { ProgressView().controlSize(.small) } else { Text("Отписаться") }
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .tint(.blue.opacity(0.18))
                        .foregroundStyle(.blue)
                        .disabled(working)
                    }
                    Button {
                        Motion.run(Motion.smooth) {
                            var set = dismissedSenders
                            set.insert(sender)
                            dismissed = set.sorted().joined(separator: ",")
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.footnote.weight(.bold))
                            .frame(width: 30, height: 30)
                            .background(.quaternary, in: Circle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 14)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 22))
                .transition(.opacity.combined(with: .move(edge: .top)))
                .alert("Отписаться от рассылки?", isPresented: $confirming) {
                    Button("Отписаться", role: .destructive) { Task { await unsubscribe(info) } }
                    Button("Отмена", role: .cancel) {}
                } message: {
                    Text(explanation(info))
                }
            }
        }
        .task(id: "\(message.accountId)|\(message.mailbox)|\(message.uid)") {
            result = nil
            info = (try? await store.engine.unsubscribeInfo(
                accountId: message.accountId, mailbox: message.mailbox, uid: message.uid)) ?? nil
        }
    }

    /// What is about to happen, in words — and to which address.
    private func explanation(_ info: UnsubscribeInfo) -> String {
        if info.oneClick, let host = URL(string: info.httpsUrl)?.host {
            return String(localized: "Приложение отправит запрос на отписку на \(host).")
        }
        if !info.mailto.isEmpty {
            return String(localized: "Откроется письмо с просьбой отписать вас. Вы увидите его и сами отправите.")
        }
        if let host = URL(string: info.httpsUrl)?.host {
            return String(localized: "Откроется страница отписки на \(host) в браузере.")
        }
        return ""
    }

    private func unsubscribe(_ info: UnsubscribeInfo) async {
        if info.oneClick, URL(string: info.httpsUrl) != nil {
            working = true
            defer { working = false }
            if await Self.oneClick(info) {
                LeftLists.add(message.fromAddr, message.accountId)
                Haptics.play(.success)
                result = String(localized: "Вы отписаны от рассылки.")
            } else {
                Haptics.play(.failure)
                store.report(message: String(localized: "Не удалось отписаться: сервер рассылки не ответил."))
            }
            return
        }
        Self.byHand(info, account: message.accountId, store: store)
    }

    /// One click: a single POST, as RFC 8058 describes; nothing else is sent.
    static func oneClick(_ info: UnsubscribeInfo) async -> Bool {
        guard info.oneClick, let url = URL(string: info.httpsUrl), url.scheme?.lowercased() == "https" else { return false }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("List-Unsubscribe=One-Click".utf8)
        guard let (_, response) = try? await URLSession(configuration: .ephemeral).data(for: request),
              let code = (response as? HTTPURLResponse)?.statusCode else { return false }
        return (200..<400).contains(code)
    }

    /// A list that cannot be left with one request: a letter or a page the person finishes.
    static func byHand(_ info: UnsubscribeInfo, account: String, store: MailStore) {
        // By mail: the message is written for the person to read and send.
        if let draft = draft(fromMailto: info.mailto) {
            store.composeAccountID = account
            store.composing = ComposeRequest(message: draft)
            return
        }
        // By a page: the browser, where the person can see what they are agreeing to.
        if let url = URL(string: info.httpsUrl) {
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #else
            UIApplication.shared.open(url)
            #endif
        }
    }

    static func draft(fromMailto link: String) -> OutgoingMessage? {
        guard !link.isEmpty, let parts = URLComponents(string: link), !parts.path.isEmpty else { return nil }
        let subject = parts.queryItems?.first { $0.name.lowercased() == "subject" }?.value ?? "unsubscribe"
        let body = parts.queryItems?.first { $0.name.lowercased() == "body" }?.value ?? ""
        return OutgoingMessage(
            to: [parts.path], cc: [], bcc: [], subject: subject, bodyText: body, attachments: [],
            inReplyTo: "", references: "", quotePlain: "", quotedHtml: "", linkCardsHtml: "")
    }
}
