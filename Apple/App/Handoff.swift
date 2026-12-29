import SwiftUI

/// Handoff: what is open here — a letter being read, a letter being written, a day of the
/// calendar — can be picked up on another of the person's devices (the Mac's Dock, the iPhone's
/// App Switcher). The payload names things by what is the same on every device: the address of
/// the mailbox (its id differs per device) and the letter's Message-ID (its UID does too).
enum Handoff {
    static let message = "com.skaymer.gryonixmail.message"
    static let compose = "com.skaymer.gryonixmail.compose"
    static let calendar = "com.skaymer.gryonixmail.calendar"

    /// Handoff carries about 4 KB; a long draft is cut to what fits.
    static let bodyLimit = 2_500

    /// Set in the iOS Settings app ("Handoff"); on unless switched off.
    static var isOn: Bool { UserDefaults.standard.object(forKey: "handoffOn") as? Bool ?? true }

    static func messageInfo(_ m: MessageHeader, accountEmail: String) -> [String: Any] {
        ["accountEmail": accountEmail, "account": m.accountId, "mailbox": m.mailbox, "uid": NSNumber(value: m.uid),
         "mid": m.messageId, "subj": String(m.subject.prefix(200))]
    }

    static func composeInfo(to: String, cc: String, subject: String, body: String) -> [String: Any] {
        ["to": String(to.prefix(600)), "cc": String(cc.prefix(600)), "subject": String(subject.prefix(300)), "body": String(body.prefix(bodyLimit))]
    }
}

private struct HandoffMessage: ViewModifier {
    @Environment(MailStore.self) private var store
    @AppStorage("handoffOn") private var on = true
    let message: MessageHeader
    func body(content: Content) -> some View {
        content.userActivity(Handoff.message, isActive: on) { activity in
            let email = store.accounts.first { $0.id == message.accountId }?.email ?? ""
            activity.title = message.subject
            activity.isEligibleForHandoff = true
            activity.isEligibleForSearch = false
            activity.userInfo = Handoff.messageInfo(message, accountEmail: email)
            activity.requiredUserInfoKeys = ["mailbox", "uid", "mid"]
        }
    }
}

private struct HandoffCompose: ViewModifier {
    @AppStorage("handoffOn") private var on = true
    let to: String, cc: String, subject: String, text: String
    func body(content: Content) -> some View {
        content.userActivity(Handoff.compose, isActive: on) { activity in
            activity.title = subject.isEmpty ? String(localized: "Новое письмо") : subject
            activity.isEligibleForHandoff = true
            activity.isEligibleForSearch = false
            activity.userInfo = Handoff.composeInfo(to: to, cc: cc, subject: subject, body: text)
            activity.requiredUserInfoKeys = ["to", "subject", "body"]
        }
    }
}

private struct HandoffDay: ViewModifier {
    @AppStorage("handoffOn") private var on = true
    let day: Date
    func body(content: Content) -> some View {
        content.userActivity(Handoff.calendar, isActive: on) { activity in
            activity.title = day.formatted(date: .complete, time: .omitted)
            activity.isEligibleForHandoff = true
            activity.isEligibleForSearch = false
            activity.userInfo = ["day": day.timeIntervalSince1970]
            activity.requiredUserInfoKeys = ["day"]
        }
    }
}

extension View {
    /// The letter on screen can be continued on another device.
    func handoff(message: MessageHeader) -> some View { modifier(HandoffMessage(message: message)) }
    /// The letter being written can be continued on another device.
    func handoffCompose(to: String, cc: String, subject: String, text: String) -> some View {
        modifier(HandoffCompose(to: to, cc: cc, subject: subject, text: text))
    }
    /// The day on screen in the calendar can be continued on another device.
    func handoff(day: Date) -> some View { modifier(HandoffDay(day: day)) }

    /// Picks up what another device handed over.
    func continuesHandoff(store: MailStore) -> some View {
        self
            .onContinueUserActivity(Handoff.message) { activity in
                guard Handoff.isOn else { return }
                guard var info = activity.userInfo else { return }
                let email = (info["accountEmail"] as? String)?.lowercased() ?? ""
                // The mailbox is the same one by its address, not by its id on this device.
                if let mine = store.accounts.first(where: { $0.email.lowercased() == email }) { info["account"] = mine.id }
                NotificationRouter.open(info)
            }
            .onContinueUserActivity(Handoff.compose) { activity in
                guard Handoff.isOn else { return }
                guard let info = activity.userInfo else { return }
                func list(_ k: String) -> [String] {
                    ((info[k] as? String) ?? "").split(whereSeparator: { ",;".contains($0) })
                        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                }
                store.composeHandoff(to: list("to"), cc: list("cc"), subject: (info["subject"] as? String) ?? "", body: (info["body"] as? String) ?? "")
            }
            .onContinueUserActivity(Handoff.calendar) { activity in
                guard Handoff.isOn else { return }
                guard let t = activity.userInfo?["day"] as? Double else { return }
                CalendarStore.shared.requestedDay = Date(timeIntervalSince1970: t)
                store.requestedTab = "calendar"
            }
    }
}

extension MailStore {
    /// A letter that was being written on another device.
    func composeHandoff(to: [String], cc: [String], subject: String, body: String) {
        composeAccountID = defaultSendAccountID
        composing = ComposeRequest(message: OutgoingMessage(
            to: to, cc: cc, bcc: [], subject: subject, bodyText: body,
            attachments: [], inReplyTo: "", references: "", quotePlain: "", quotedHtml: "", linkCardsHtml: ""))
    }
}
