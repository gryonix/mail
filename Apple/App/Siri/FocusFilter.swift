import AppIntents
import SwiftUI
import WidgetKit

// "Focus Filters" of the system's Settings: which mailboxes and calendars are seen while a Focus is on. What is
// not chosen there is out of sight in the app, its widgets and its number, and its notices are silent; it is
// still fetched, and everything is back when the Focus ends.

/// Any calendar the app shows, also one that can only be read.
struct FocusCalendarEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Календарь")
    static let defaultQuery = FocusCalendarQuery()

    var id: String
    var title: String
    var account: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)", subtitle: "\(account)") }
}

struct FocusCalendarQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [FocusCalendarEntity] {
        let all = await all()
        // One that is not there for the moment (its account is being read) stays chosen.
        return identifiers.map { id in all.first { $0.id == id } ?? FocusCalendarEntity(id: id, title: "…", account: "") }
    }
    func suggestedEntities() async throws -> [FocusCalendarEntity] { await all() }
    func entities(matching string: String) async throws -> [FocusCalendarEntity] {
        await all().filter { $0.title.localizedCaseInsensitiveContains(string) }
    }

    @MainActor
    private func all() async -> [FocusCalendarEntity] {
        let model = CalendarStore.shared
        if model.sources.isEmpty {
            await model.prepare()
            model.refreshCalendars()
        }
        return model.sources.flatMap { s in s.calendars.map { FocusCalendarEntity(id: $0.id, title: $0.title, account: s.title) } }
    }
}

struct MailFocusFilter: SetFocusFilterIntent {
    static let title: LocalizedStringResource = "Ящики и календари"
    static let description: IntentDescription? = IntentDescription("Какие ящики и календари видны, пока включено это фокусирование. Остальные скрыты и не звенят.")

    @Parameter(title: "Ящики") var mailboxes: [MailAccountEntity]?
    @Parameter(title: "Календари") var calendars: [FocusCalendarEntity]?

    var displayRepresentation: DisplayRepresentation {
        let boxes = (mailboxes ?? []).map(\.name), shown = (calendars ?? []).map(\.title)
        guard !boxes.isEmpty || !shown.isEmpty else { return DisplayRepresentation(title: "Всё видно") }
        return DisplayRepresentation(title: "\((boxes + shown).formatted(.list(type: .and)))")
    }

    /// Notices of what is out of sight make no sound and light no screen.
    var appContext: FocusFilterAppContext {
        var silent: [String] = []
        if let on = mailboxes.map({ Set($0.map(\.id)) }), !on.isEmpty {
            silent += ((try? MailData.engine.accounts()) ?? []).map(\.id).filter { !on.contains($0) }.map(NoticeOwner.mailbox)
        }
        if let on = calendars.map({ Set($0.map(\.id)) }), !on.isEmpty {
            silent += (UserDefaults.standard.stringArray(forKey: FocusView.knownCalendars) ?? []).filter { !on.contains($0) }.map(NoticeOwner.calendar)
        }
        return FocusFilterAppContext(notificationFilterPredicate: silent.isEmpty ? nil : NSPredicate(format: "NOT (SELF IN %@)", silent))
    }

    /// Called when the Focus begins, when it ends (then with nothing chosen), and when the choice is changed.
    @MainActor
    func perform() async throws -> some IntentResult {
        FocusView.apply(mailboxes: mailboxes?.map(\.id), calendars: calendars?.map(\.id))
        #if os(iOS)
        await LiveEvents.told()
        #endif
        return .result()
    }

    /// A Focus can end while the app is not told (it was being updated, the device was off).
    @MainActor
    static func catchUp() async {
        #if DEBUG
        if UITest.server != nil { return }
        #endif
        do {
            let now = try await Self.current
            FocusView.apply(mailboxes: now.mailboxes?.map(\.id), calendars: now.calendars?.map(\.id))
        } catch SetFocusFilterIntentError.notFound {
            FocusView.apply(mailboxes: nil, calendars: nil)
        } catch { DebugLog.write("focus: \(error)") }
    }
}

/// What the Focus leaves in sight on this device.
@Observable @MainActor
final class FocusView {
    static let shared = FocusView()
    nonisolated static let knownCalendars = "focusKnownCalendars"

    private(set) var mailboxes: Set<String>?
    private(set) var calendars: Set<String>?
    /// "Show All", until the Focus changes.
    private(set) var ignored: Bool

    private init() {
        let d = UserDefaults.standard
        mailboxes = d.stringArray(forKey: "focusMailboxes").map(Set.init)
        calendars = d.stringArray(forKey: "focusCalendars").map(Set.init)
        ignored = d.bool(forKey: "focusIgnored")
    }

    static func apply(mailboxes: [String]?, calendars: [String]?) {
        let new = (mailboxes.flatMap { $0.isEmpty ? nil : Set($0) }, calendars.flatMap { $0.isEmpty ? nil : Set($0) })
        let v = shared
        guard v.mailboxes != new.0 || v.calendars != new.1 else { return }
        (v.mailboxes, v.calendars, v.ignored) = (new.0, new.1, false)
        v.changed()
    }

    var hidesMailboxes: Bool { mailboxes != nil && !ignored }
    func shows(mailbox id: String) -> Bool { !hidesMailboxes || mailboxes?.contains(id) == true }

    func setIgnored(_ on: Bool) {
        ignored = on
        changed()
    }

    private func changed() {
        let d = UserDefaults.standard
        d.set(mailboxes?.sorted(), forKey: "focusMailboxes")
        d.set(calendars?.sorted(), forKey: "focusCalendars")
        d.set(ignored, forKey: "focusIgnored")
        DebugLog.write("focus: mailboxes \(mailboxes?.count ?? -1), calendars \(calendars?.count ?? -1), ignored \(ignored)")
        MailStore.shared.focusChanged()
        CalendarStore.shared.focusChanged()
        #if os(iOS)
        // The relay is told at once whose letters may stand on the island now.
        LiveEvents.scheduleSync(after: .zero)
        #endif
    }
}

extension MailStore {
    /// The mailboxes in sight: all of them, unless a Focus leaves only some.
    var shownAccounts: [AccountConfig] {
        let focus = FocusView.shared
        guard let on = focus.mailboxes, !focus.ignored else { return accounts }
        let some = accounts.filter { on.contains($0.id) }
        // The chosen ones are gone since: better all than an empty app.
        return some.isEmpty ? accounts : some
    }

    var focusHidesMailboxes: Bool { shownAccounts.count < accounts.count }

    func focusChanged() {
        Motion.run(Motion.smooth) {
            objectWillChangeTick += 1
            let shown = Set(shownAccounts.map(\.id))
            if scope == .folder, let id = selectedAccountID, !shown.contains(id) {
                show(MailSelection(scope: .allInboxes, account: shownAccounts.first?.id, mailbox: nil))
            } else {
                reloadMessagesFromCache()
            }
        }
        MailWidgetShare.changed(self)
        BackgroundMail.updateBadge(store: self)
    }
}

/// Says that something is out of sight, and shows it on a tap: what is missing must not look lost.
struct FocusNote: View {
    enum Kind { case mailboxes, calendars }
    let kind: Kind
    /// Over a list, with a margin of its own.
    var stands = false
    @Environment(MailStore.self) private var store

    var body: some View {
        let focus = FocusView.shared
        let some = kind == .mailboxes ? focus.mailboxes != nil && (focus.ignored || store.focusHidesMailboxes) : focus.calendars != nil
        if some {
            Button {
                Haptics.play(.selection)
                focus.setIgnored(!focus.ignored)
            } label: {
                HStack(spacing: 8) {
                    Label(focus.ignored ? "Показано всё" : "Отфильтровано фокусированием", systemImage: "moon.fill").foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text(focus.ignored ? "Фильтровать" : "Показать всё").foregroundStyle(.tint)
                }
                .font(.subheadline)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, stands ? 16 : 0)
            .padding(.vertical, stands ? 6 : 0)
            .accessibilityIdentifier("focus-note")
        }
    }
}
