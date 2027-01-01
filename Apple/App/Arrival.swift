import SwiftUI
#if os(iOS)
import UserNotifications

/// What the app is opened for: a notification, an island, a widget. The system tells it before the first picture is
/// drawn, and only then is it of use: told later, the list was seen first and the letter came over it (2026-12-31).
@MainActor
enum Arrival {
    /// Taken before the first picture; the system says the same again a moment later.
    private static var notice: String?
    private static var link: (url: URL, at: Date)?

    static func take(_ options: UIScene.ConnectionOptions) {
        if let response = options.notificationResponse, response.actionIdentifier == UNNotificationDefaultActionIdentifier, aim(response.notification.request.content) {
            notice = response.notification.request.identifier
        } else if let url = options.urlContexts.first?.url, open(url) {
            link = (url, .now)
        }
    }

    static func wasTaken(_ response: UNNotificationResponse) -> Bool {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier, let id = notice, id == response.notification.request.identifier else { return false }
        notice = nil
        return true
    }

    static func wasTaken(_ url: URL) -> Bool {
        guard let taken = link, taken.url == url else { return false }
        link = nil
        return taken.at.timeIntervalSinceNow > -5
    }

    /// A letter, an event or a reminder; everything else waits for the usual way.
    private static func aim(_ content: UNNotificationContent) -> Bool {
        let info = content.userInfo
        if let key = info["skipKey"] as? String {
            CalendarStore.shared.pendingEventID = key
            MailStore.shared.requestedTab = "calendar"
            return true
        }
        if let id = info["reminderID"] as? String {
            RemindersStore.shared.pendingOpen = id
            MailStore.shared.requestedTab = CalendarScreen.remindersTab ? "reminders" : "calendar"
            return true
        }
        guard info["birthday"] == nil, info["screen"] == nil, content.categoryIdentifier != LetterNotices.ticket,
              info["uid"] != nil, (info["account"] ?? info["acct"]) != nil else { return false }
        NotificationRouter.open(NotificationRouter.said(content))
        return true
    }

    /// The links of the islands and the widgets that lead to one thing.
    static func open(_ url: URL) -> Bool {
        if let id = NoteLink.id(in: url) {
            NotesStore.shared.pendingOpen = id
            MailStore.shared.requestedTab = "notes"
            return true
        }
        guard url.scheme?.lowercased() == "gryonixmail" else { return false }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func v(_ n: String) -> String? { items.first(where: { $0.name == n })?.value }
        switch url.host?.lowercased() {
        case "message":
            guard let acct = v("acct"), let box = v("mailbox"), let uid = v("uid").flatMap(UInt32.init) else { return false }
            // The number alone is not enough: the relay counts some mailboxes otherwise than the app
            // does, and a wrong letter opened, or none. Subject and sender settle it.
            var info: [AnyHashable: Any] = ["account": acct, "mailbox": box, "uid": NSNumber(value: uid)]
            for name in ["subj", "from", "mid"] { if let s = v(name) { info[name] = s } }
            NotificationRouter.open(info)
        case "event":
            guard let id = v("id") else { return false }
            CalendarStore.shared.pendingEventID = id
            LiveEvents.entered(id)
            MailStore.shared.requestedTab = "calendar"
        // A calendar widget: the calendar as it was left, on the event that was touched if it was one.
        case CalendarLink.host:
            CalendarStore.shared.open(link: url)
            MailStore.shared.requestedTab = "calendar"
        // The widget "My Day".
        case "day": DayBrief.open()
        default: return false
        }
        return true
    }

    private static var stillness = 0
    /// What is put in place while the app comes up does not slide there. A page pushed onto a stack moves by UIKit's
    /// own animation, which asks nobody's transaction.
    static func still() {
        stillness += 1
        let mine = stillness
        UIView.setAnimationsEnabled(false)
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            if stillness == mine { UIView.setAnimationsEnabled(true) }
        }
    }
}

/// The page of a letter that is still on its way to the phone: what its notice said, instead of the whole list.
struct ArrivingLetter: ViewModifier {
    @Environment(MailStore.self) private var store

    func body(content: Content) -> some View {
        content.overlay {
            if let letter = store.expected {
                VStack(alignment: .leading, spacing: 0) {
                    Button { store.expected = nil; store.stoppedWaiting = true } label: {
                        Image(systemName: "chevron.backward").font(.title3.weight(.medium)).frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .frosted(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Назад")
                    .padding(.leading, 16)
                    HStack(spacing: 12) {
                        AvatarCircle(address: "", name: letter.sender ?? "", diameter: 40)
                        Text(letter.sender ?? "").font(.headline).lineLimit(1)
                    }
                    .padding(.horizontal, 16).padding(.top, 20)
                    Text(letter.subject ?? "").font(.title3.bold()).padding(16)
                    Divider()
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(uiColor: .systemBackground).ignoresSafeArea())
                .accessibilityIdentifier("arriving.letter")
            }
        }
    }
}
#endif
