import Foundation
#if os(iOS)
import UIKit
#endif
import UserNotifications
import Observation

/// One opening of the composer. It exists only to be `Identifiable`: a sheet
/// bound to an item gets rebuilt for each new draft, which is what makes
/// "Reply" on a second message replace the form instead of reusing the first.
/// What the list shows: one folder of one mailbox, or — as in Apple Mail's
/// "Favourites" — the same kind of folder from every mailbox at once.
enum ListScope: String, Hashable {
    case folder, allInboxes, allDrafts, allSent, allTrash, flagged, vip
    /// Views over every mailbox that are made of a rule, not of one folder.
    case unread, toOrCc, attachments, today, remind, followUp, needsAnswer
    /// Not letters but what came with them (`FilesView`).
    case files
    case upcoming
    /// "My Day": no letters of its own either.
    case myDay
    /// Parcels on their way, from the letters.
    case parcels

    var role: MailboxRole? {
        switch self {
        case .allInboxes: .inbox
        case .allDrafts: .drafts
        case .allSent: .sent
        case .allTrash: .trash
        default: nil
        }
    }
}

/// How far a search reaches.
enum SearchScope: String, CaseIterable, Hashable {
    case everything, account, folder
}

/// The quick filters over the list (the round buttons under the title).
enum RowFilter: String, CaseIterable, Identifiable {
    case all, unread, flagged, attachments, toMe
    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: String(localized: "Все письма")
        case .unread: String(localized: "Непрочитанные")
        case .flagged: String(localized: "С флажком")
        case .attachments: String(localized: "С вложениями")
        case .toMe: String(localized: "Мне лично")
        }
    }

    var symbol: String {
        switch self {
        case .all: "tray.full"
        case .unread: "envelope.badge"
        case .flagged: "flag"
        case .attachments: "paperclip"
        case .toMe: "person"
        }
    }
}

struct ComposeRequest: Identifiable {
    let id = UUID()
    var message: OutgoingMessage
    /// The message being answered, for what a reply may carry from it.
    var original: MessageHeader?
    /// Opened again from the bar of set-aside letters.
    var restored = false
    /// The mailbox it goes out from, and its place in the outbox, for a letter set aside.
    var accountID: String?
    var outboxID: UUID?
    /// "Wait for an Answer", as it was chosen before.
    var wait: AnswerWait?
}

/// One line of the message list. Threading turns a flat list of messages into
/// a mix of three kinds of row, and the view should not have to work out which
/// it is looking at.
enum MessageRowItem: Identifiable {
    /// A single message: threading off, a search, or a conversation of one.
    case message(MessageHeader)
    /// A conversation of two or more, collapsed or not.
    case thread(MessageThread)
    /// One message inside an opened conversation.
    case child(MessageHeader, String, place: ChildPlace)
    /// Where it stands in its conversation: the rows share one line on the left, and only the last has a separator.
    struct ChildPlace: Equatable { let index: Int; let last: Bool }

    /// The mailbox is part of it: two mailboxes with a folder of the same name ("Gesendete Elemente" on
    /// every German Exchange) number their letters alike, and a list drops rows whose ids repeat.
    var id: String {
        switch self {
        case .message(let m): "m:\(m.accountId):\(m.mailbox):\(m.uid)"
        case .thread(let t): "t:\(t.rowKey)"
        case .child(let m, let thread, _): "c:\(thread):\(m.accountId):\(m.mailbox):\(m.uid)"
        }
    }

    var isChild: Bool { if case .child = self { true } else { false } }

    /// The message a row stands for when it is selected: for a conversation,
    /// the newest one, which is what the user is looking for.
    var message: MessageHeader? {
        switch self {
        case .message(let m), .child(let m, _, _): m
        case .thread(let t): t.messages.first
        }
    }
}

/// The only object that talks to the Rust core. Views read its properties and
/// call its methods; nothing else touches `MailEngine`.
///
/// Every read paints from the cache first and refreshes behind it, which is
/// what makes the list feel instant on launch and work on a train.
/// What the Mail list shows: a view over every mailbox (`scope`) or one folder
/// of one mailbox. The only thing the list's contents depend on, kept as one
/// value so it is changed in one place (`MailStore.show`) and saved in one place.
struct MailSelection: Codable, Equatable {
    var scope: ListScope = .folder
    var account: String?
    var mailbox: String?
    /// In a view over every mailbox: the one mailbox it is cut down to.
    var only: String?

    static let key = "mailSelection"

    static func restored() -> MailSelection {
        UserDefaults.standard.data(forKey: key)
            .flatMap { try? JSONDecoder().decode(MailSelection.self, from: $0) } ?? MailSelection()
    }

    func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    #if os(iOS)
    /// What the Mail tab shows: only what was chosen for it (holding the tab), never the folder last
    /// opened in the Mailboxes tab. Every Inbox together until something is chosen.
    static var mailTab: MailSelection? {
        get { UserDefaults.standard.data(forKey: "mailTabSelection").flatMap { try? JSONDecoder().decode(MailSelection.self, from: $0) } }
        set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "mailTabSelection") }
    }
    #endif
}

extension ListScope: Codable {}

@MainActor
@Observable
final class MailStore {
    /// The accounts whose mail is used.
    private(set) var accounts: [AccountConfig] = []
    /// Every account, also those used only for their calendar and reminders.
    private(set) var allAccounts: [AccountConfig] = []
    private(set) var mailboxes: [MailboxInfo] = [] { didSet { hasRole = [:] } }
    private(set) var messages: [MessageHeader] = []
    private(set) var threads: [MessageThread] = []
    private(set) var recipientNames: [String: String] = [:]
    @ObservationIgnored private var askedNames = Set<String>()
    /// Sent and Drafts of every mailbox, `mailbox id|folder`.
    @ObservationIgnored private var ownBoxes = Set<String>()

    /// Conversations or a flat list. A preference, not a per-folder setting —
    /// Apple Mail has taught everyone it is one switch for the whole app.
    var isThreaded: Bool = UserDefaults.standard.object(forKey: threadingKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(isThreaded, forKey: Self.threadingKey)
            expanded = []
            reloadMessages()
        }
    }

    /// Which conversations the user has opened up. Ids, not indexes: the list
    /// refreshes underneath them.
    private(set) var expanded: Set<String> = []

    /// What the list shows. Remembered between launches; every change goes
    /// through `show(_:)`, which is also where it is saved.
    private(set) var selection = MailSelection.restored() {
        didSet { if selection != oldValue { selection.save() } }
    }
    var selectedAccountID: String? {
        get { selection.account }
        set { selection.account = newValue }
    }
    var selectedMailbox: String? {
        get { selection.mailbox }
        set { selection.mailbox = newValue }
    }
    /// The letter whose page is really on screen (set by the page
    /// itself): a tapped push checks it, because a push into a list still being built is lost.
    @ObservationIgnored var detailOnScreen: MessageHeader?
    /// The page that said so: an older one still fading out must not take it back.
    @ObservationIgnored var detailPage: UUID?
    /// When the app last came to the front.
    @ObservationIgnored var cameToFront = Date.distantPast
    /// The app is still coming up (a touch on the island or a notification opened it): what it was
    /// opened for is put in place at once, and the system's own opening is the only movement seen.
    /// The tab was changed for that: `TabSlide` leaves this one change without movement. A tab the person
    /// touches moves always, also right after the app has come up.
    @ObservationIgnored var tabSetArriving = false
    var isArriving: Bool { !BackgroundMail.appIsActive || Date.now.timeIntervalSince(cameToFront) < 0.7 }

    var selectedMessage: MessageHeader? {
        didSet {
            UsedLetters.left(for: selectedMessage, store: self)
            #if os(macOS)
            // The letter that was open is open again at the next start (the Mac's reading pane).
            if let m = selectedMessage {
                UserDefaults.standard.set("\(m.accountId)\u{1}\(m.mailbox)\u{1}\(m.uid)", forKey: "lastOpenedMessage")
            }
            #endif
        }
    }

    var searchText: String = "" {
        // The files have a search of their own.
        didSet { if !scope.hasOwnScreen { searchServer(); reloadMessages() } }
    }
    /// Where a search looks: all mail, the mailbox in use, or its open folder.
    var searchScope: SearchScope = .folder {
        didSet { if !searchText.isEmpty, !scope.hasOwnScreen { searchServer(); reloadMessages() } }
    }
    /// Not remembered: the Mail tab has no chips to show that one is on, and a
    /// forgotten "Мне лично" hides most of the mailbox.
    var rowFilter: RowFilter = RowFilter(rawValue: UserDefaults.standard.string(forKey: "rowFilter") ?? "") ?? .all {
        didSet { UserDefaults.standard.set(rowFilter.rawValue, forKey: "rowFilter") }
    }
    /// The kind chosen for each list, by list; what was never chosen is the
    /// default (Primary in an inbox, everything elsewhere).
    /// Kept across launches: what was tapped stays tapped after the app is left.
    private var categoryChoice: [String: MailCategory] = MailCategory.loadChoices()

    private(set) var isSyncing = false
    /// While every folder of every mailbox is being brought in the background.
    var backgroundSyncing = false
    private(set) var lastError: String?
    var accountLabels: [String: String] = [:]
    var undoStack: [UndoEntry] = []
    var openUndoGroup: UndoEntry?
    var askingUndo = false
    var transferring: TransferRequest?
    var isAddingAccount = false
    /// The favourites' editor asked for in the Mac's menu bar.
    var isEditingFavourites = false
    /// A page of the settings asked for from elsewhere.
    var requestedSettings: SettingsPlace?

    func openSettings(_ place: SettingsPlace? = nil) {
        requestedSettings = place ?? .home
        requestedTab = "settings"
    }
    #if os(macOS)
    @ObservationIgnored var beforeDay: MailSelection?
    #endif
    /// A tab asked for from elsewhere ("day", "mail", "calendar", "reminders", "search").
    var requestedTab: String?
    /// Words said to Siri, for the search to begin with.
    var spokenSearch: String?
    /// iPhone: a page of the Mail tab asked for from outside.
    var requestedPage: ListScope?
    /// A letter asked for by a link is being looked for, maybe on the servers.
    var openingLetter = false
    /// How many letters are put off (`Snoozed`); their list is offered while there are any.
    var snoozedCount = 0
    /// Letters that ask the person something and have no answer yet (`NeedsAnswer`).
    var askedOfMe: [MessageHeader] = [] {
        didSet {
            DayBrief.changed()
            MailWidgetShare.changed(self)
        }
    }
    /// Before that `askedOfMe` says nothing.
    @ObservationIgnored var askedRead = false
    @ObservationIgnored var askedCheckPlanned = false
    @ObservationIgnored var checkingAsked = false
    /// Tickets and bookings still to come (`Upcoming`).
    var upcoming: [UpcomingItem] = []
    /// Parcels on their way (`Parcels`).
    var parcels: [ParcelItem] = []
    var upcomingRead = false
    @ObservationIgnored var letterReadingPlanned = false
    @ObservationIgnored var readingLetters = false
    var choosingSnooze: SnoozeRequest?
    /// Letters sent with "wait for an answer", by their `Message-ID` (`Awaited`).
    var awaited: [String: Awaited.Letter] = [:]
    @ObservationIgnored var awaitedTimer: Task<Void, Never>?
    @ObservationIgnored var awaitedCheckPlanned = false
    @ObservationIgnored var checkingAwaited = false
    /// A sent letter whose day to wait for is being chosen.
    var choosingWait: ChosenLetter?
    /// A new event asked for from Control Center or the Lock Screen.
    var quickEvent: QuickEvent?
    /// A reminder being made from a letter.
    var remindingOf: LetterReminder?
    @ObservationIgnored var snoozeTimer: Task<Void, Never>?
    /// What the servers found for the search of the open list, and for which search that was.
    private var foundOnServer: [MessageHeader] = []
    @ObservationIgnored private var foundFor = ""
    @ObservationIgnored private var serverSearch: Task<Void, Never>?
    /// The mail servers are still looking.
    private(set) var searchingServer = false
    /// Set once `start()` has loaded the accounts; a notification tap waits for it.
    var hasStarted = false
    var pendingNotification: NotificationTarget?
    /// A letter somebody touched the notice of, while it is being fetched (`ArrivingLetter`).
    var expected: NotificationTarget?
    /// The person did not want to wait for it.
    @ObservationIgnored var stoppedWaiting = false
    private(set) var pushError: String?

    /// What the "Ask Before Deleting" setting is waiting for an answer about.
    enum PendingDelete: Identifiable {
        case message(MessageHeader)
        case thread(MessageThread)
        var id: String {
            switch self {
            case .message(let m): "m\(m.accountId)\(m.mailbox)\(m.uid)"
            case .thread(let t): "t\(t.id)"
            }
        }
    }
    var pendingDelete: PendingDelete?
    /// Bumped when the letters kept on this device were read anew: an open conversation reads itself again.
    private(set) var cacheTick = 0 { didSet { hasRole = [:]; SpotlightIndex.changed() } }
    /// Bumped when a rule list (blocked, muted, reminders) changes, so rows that
    /// read them draw again.
    var objectWillChangeTick = 0 { didSet { hasRole = [:] } }
    /// Folder of the open mailbox (the usual), or a "Favourites" view over all of them.
    private(set) var scope: ListScope {
        get { selection.scope }
        set { selection.scope = newValue }
    }
    /// Flagged messages across all mailboxes, for the sidebar's count.
    private(set) var flaggedTotal = 0
    /// Which mailbox a reply is written from (a message of another mailbox may be open).
    var composeAccountID: String?
    private var oauthTimer: Task<Void, Never>?
    /// "mailbox|uid" of sent letters nobody answered, for the Sent folder's rows.
    private(set) var followUpKeys: Set<String> = []
    var applyingRules = false

    /// A sent message that is still within its "Undo Send" delay.
    struct PendingSend {
        let letter: Outbox.Letter
        let deadline: Date
        let task: Task<Void, Never>
    }
    private(set) var pendingSend: PendingSend?
    /// "Send Later": the letters waiting for their time, soonest first (`SendLater.swift`).
    var scheduled: [Outbox.Letter] = []
    var showsScheduled = false
    /// The one just planned, for the bar that says so and can take it back.
    var justScheduled: Outbox.Letter?
    @ObservationIgnored var laterTimer: Task<Void, Never>?
    @ObservationIgnored var sendingLater = Set<UUID>()
    private var outboxRecovered = false
    #if DEBUG
    /// `-gmSentTest <seconds>`: as if a letter had just been sent with "Undo Send" on, and the
    /// calendar opened while it waits. Nothing is sent.
    func sentTest(_ seconds: Double, draft: Bool) async {
        nonisolated(unsafe) var beat = Date.now
        Thread.detachNewThread {
            while true {
                Thread.sleep(forTimeInterval: 0.2)
                if Date.now.timeIntervalSince(beat) > 1 { DebugLog.write("sent test: main thread held \(Date.now.timeIntervalSince(beat))") }
            }
        }
        Task { while true { beat = .now; try? await Task.sleep(for: .milliseconds(50)) } }
        let empty = OutgoingMessage(to: ["anna@example.com"], cc: [], bcc: [], subject: "Test", bodyText: "Test", attachments: [],
                                    inReplyTo: "", references: "", quotePlain: "", quotedHtml: "", linkCardsHtml: "")
        if ProcessInfo.processInfo.arguments.contains("stress") {
            // Every look of the day, on days with different rows of all-day events, with and without the bar.
            for style in ["day", "multi", "week", "list"] {
                UserDefaults.standard.set(style, forKey: "calendarDayStyle")
                for offset in [-2, 0, 1, 2] {
                    for bar in [false, true] {
                        requestedTab = "calendar"
                        CalendarStore.shared.requestedDay = Calendar.current.date(byAdding: .day, value: offset, to: .now)
                        try? await Task.sleep(for: .milliseconds(700))
                        requestedTab = "mail"
                        try? await Task.sleep(for: .milliseconds(500))
                        DebugLog.write("sent test: \(style) \(offset) bar \(bar)")
                        if bar {
                            let task = Task { try? await Task.sleep(for: .seconds(1.6)); pendingSend = nil }
                            pendingSend = PendingSend(letter: .init(empty, accountID: ""), deadline: Date.now.addingTimeInterval(1.6), task: task)
                        }
                        try? await Task.sleep(for: .milliseconds(400))
                        requestedTab = "calendar"
                        try? await Task.sleep(for: .milliseconds(1700))
                    }
                }
            }
            DebugLog.write("sent test: done")
            return
        }
        for tab in ["calendar", "mail"] { requestedTab = tab; try? await Task.sleep(for: .seconds(2)) }
        if draft { minimized.append(ComposeRequest(message: empty)) }
        let task = Task { try? await Task.sleep(for: .seconds(seconds)); pendingSend = nil }
        pendingSend = PendingSend(letter: .init(empty, accountID: ""), deadline: Date.now.addingTimeInterval(seconds), task: task)
        try? await Task.sleep(for: .seconds(1.5))
        requestedTab = "calendar"
        DebugLog.write("sent test: calendar opened")
        try? await Task.sleep(for: .seconds(seconds + 3))
        DebugLog.write("sent test: done")
    }
    #endif

    /// The toggles the Settings app owns, read again when the app comes back.
    func syncSettingsFromSystem() {
        let threaded = UserDefaults.standard.object(forKey: "threading") as? Bool ?? true
        if threaded != isThreaded { isThreaded = threaded }
        #if os(iOS)
        SettingsMirror.sync()
        #endif
        // The hour of the overview may be another one now.
        DayBrief.changed()
        // The tickets' notices may have been switched.
        if upcomingRead { Task { await LetterNotices.plan(upcoming) } }
    }

    func reportPush(_ error: Error) { pushError = message(for: error) }
    func dismissPushError() { pushError = nil }

    /// What the composer opens with. Setting it is what opens the composer —
    /// a reply and a blank message differ only in this value.
    var composing: ComposeRequest?
    /// Letters chosen together on the Mac (two or more); one chosen letter is `selectedMessage`.
    var macSelection: [MessageHeader] = []
    /// Asks "delete these?" over the batch pane (the Delete key, or its button, with asking turned on).
    var askBatchDelete = false
    /// Letters swiped down while being written: they wait in a bar above the tabs
    /// and open again where they were left.
    var minimized: [ComposeRequest] = []
    /// The pages on screen that hid the tab bar for buttons of their own.
    var tabPages: [(id: UUID, tab: String, away: Bool)] = []
    /// The section on screen. Only its own pages decide: one left while it was still appearing (a start that goes on to
    /// another section) never said that it was gone, and the bar stayed away there.
    var shownTab = ""
    var tabBarIsAway: Bool { tabPages.last { $0.tab == shownTab || $0.tab.isEmpty }?.away ?? false }

    /// How many cached rows the current folder has, so the list knows whether
    /// scrolling further is worth another page.
    private(set) var cachedCount: UInt32 = 0
    private(set) var isLoadingMore = false

    /// Folders the server has already answered "nothing older" for. Per
    /// folder, because it is a fact about one folder and the user switches
    /// between them constantly; forgotten only when the user asks again
    /// (`refreshRequested()`), never when new mail merely arrives.
    private var exhausted: Set<String> = []
    var poller: Task<Void, Never>?

    let engine: MailEngine

    /// The running IDLE loops: one for a folder, one per mailbox for "All Inboxes" and
    /// the other lists that gather several mailboxes. Restarted whenever the list changes.
    private var watchers: [Task<Void, Never>] = []

    /// One page of the list. Big enough that scrolling rarely reaches the end,
    /// small enough that the first paint is instant on a cold cache.
    private static let pageSize: UInt32 = 100

    private static let threadingKey = "threading"
    private static let sortKey = "messageSort"

    /// How the list is ordered, remembered between launches. Changing it
    /// rebuilds what is on screen from the cache; nothing is re-fetched.
    var sort: MessageSort = MessageSort.stored() {
        didSet {
            UserDefaults.standard.set(sort.storageName, forKey: Self.sortKey)
            reloadMessages()
        }
    }

    /// One key for an account-and-folder pair. A NUL between the halves rather
    /// than a slash or a dot: folder names are the server's, and IMAP
    /// hierarchy delimiters are among the characters they legitimately carry.
    private static func folderKey(_ accountID: String, _ mailbox: String) -> String {
        "\(accountID)\u{0}\(mailbox)"
    }

    /// One store for the whole process: the background task and the window
    /// must be talking to the same engine, or each would sync on its own.
    static let shared = MailStore()

    init() {
        engine = SharedEngine.instance
        restoreSelection()
    }

    // MARK: - Launch

    /// Hand every saved password from the Keychain to the engine. Safe to call
    /// again: an account that is already unlocked is left alone.
    func unlockAll() {
        // Mailboxes used for their calendar only are signed in too.
        for account in allAccounts where !engine.isUnlocked(accountId: account.id) {
            if let own = Keychain.password(for: "cal:\(account.id)") {
                if let tokens = OAuthTokens.parse(own) {
                    if tokens.isValid() { engine.calendarUnlock(accountId: account.id, password: oauthSecret(accessToken: tokens.access)) }
                } else {
                    engine.calendarUnlock(accountId: account.id, password: own)
                }
            }
            guard let stored = Keychain.password(for: account.id) else { continue }
            if let tokens = OAuthTokens.parse(stored) {
                // Signed in with Google or Microsoft: the engine gets the access
                // token while it lasts; `refreshOAuth` renews it.
                if tokens.isValid() { engine.unlock(accountId: account.id, password: oauthSecret(accessToken: tokens.access)) }
            } else {
                engine.unlock(accountId: account.id, password: stored)
            }
        }
    }

    /// Exchange (EWS) mailboxes are fetched, never pushed through the relay; Microsoft sign-ins are pushed with their refresh token.
    func pushUnavailable(_ accountID: String) -> Bool {
        accounts.first { $0.id == accountID }.map { PushRoute.of($0, self) == .none } ?? false
    }

    /// Whether an own push server could sign in to it: not to Exchange, and to Microsoft with the refresh token only.
    func serverCanPush(_ a: AccountConfig) -> Bool {
        if a.protocol == .ews { return false }
        if let tokens = OAuthTokens.load(for: a.id) { return tokens.provider.isConfigured }
        return a.protocol != .graph
    }

    /// Somebody says when something comes to it, so that it need not be looked into on a schedule. The Mac may sleep:
    /// a mailbox it speaks for is looked into as well.
    func isPushed(_ a: AccountConfig) -> Bool {
        guard Delivery.get(a.id).push else { return false }
        switch PushRoute.of(a, self) {
        case .server: return true
        case .graph, .jmap: return Bells.alive(a.id)
        case .mac, .none: return false
        }
    }

    func isOAuth(_ accountID: String) -> Bool {
        Keychain.password(for: accountID).flatMap(OAuthTokens.parse) != nil
    }

    /// New access tokens for the mailboxes signed in with Google or Microsoft whose
    /// token is about to run out (or is not loaded yet). Cheap when nothing needs it.
    func refreshOAuth() async {
        await refreshMicrosoftCalendars()
        for account in allAccounts {
            guard let tokens = Keychain.password(for: account.id).flatMap(OAuthTokens.parse) else { continue }
            if tokens.isValid(for: 300), engine.isUnlocked(accountId: account.id) { continue }
            if tokens.isValid(for: 300) {
                engine.unlock(accountId: account.id, password: oauthSecret(accessToken: tokens.access))
                continue
            }
            do {
                let fresh = try await OAuthClient.refresh(tokens)
                try? Keychain.save(password: fresh.keychainValue, for: account.id)
                engine.unlock(accountId: account.id, password: oauthSecret(accessToken: fresh.access))
            } catch {
                // A refused refresh means the person must sign in again; a network
                // failure is simply tried again at the next call.
                if (error as? OAuthError) != nil {
                    let why = String(localized: "Нужно войти в \(account.email) заново: \(error.localizedDescription)")
                    AccountHealth.shared.failed(account.id, why)
                    report(message: why)
                }
            }
        }
    }

    /// The mailbox signs in at Microsoft: its calendar and reminders are allowed there too.
    func isMicrosoft(_ accountID: String) -> Bool {
        allAccounts.first { $0.id == accountID }?.protocol == .graph || isOAuth(accountID)
    }

    /// The calendar's own Microsoft tokens (`cal:<mailbox>`), renewed like the mail ones. When one had
    /// run out the calendar was asked in vain, so it is read again.
    private func refreshMicrosoftCalendars() async {
        var renewed = false
        for account in allAccounts where account.useCalendar || account.useReminders || AccountCopies.needsCalendars(account.id) {
            let key = "cal:\(account.id)"
            guard var tokens = OAuthTokens.load(for: key) else { continue }
            if !tokens.isValid(for: 300) {
                do {
                    tokens = try await OAuthClient.refresh(tokens)
                    try? Keychain.save(password: tokens.keychainValue, for: key)
                    renewed = true
                } catch {
                    if (error as? OAuthError) != nil { report(message: String(localized: "Нужно войти в \(account.email) заново: \(error.localizedDescription)")) }
                    continue
                }
            }
            engine.calendarUnlock(accountId: account.id, password: oauthSecret(accessToken: tokens.access))
        }
        guard renewed else { return }
        Task {
            await CalendarStore.shared.reload()
            await RemindersStore.shared.reload()
        }
    }

    /// Microsoft's leave for the calendar or the lists of a mailbox. The first time its own page asks the person to
    /// allow them. Nil when there is one, else what to tell the person.
    func allowMicrosoft(_ accountID: String, calendar: Bool, reminders: Bool) async -> String? {
        guard let config = allAccounts.first(where: { $0.id == accountID }) else { return nil }
        let key = "cal:\(accountID)"
        do {
            var tokens = OAuthTokens.load(for: key)
            if let held = tokens, !held.isValid(for: 300) { tokens = try? await OAuthClient.refresh(held) }
            let allowed: OAuthTokens
            if let tokens { allowed = tokens } else { allowed = try await OAuthClient.signIn(with: .microsoftCalendar, hint: config.email).tokens }
            engine.calendarUnlock(accountId: accountID, password: oauthSecret(accessToken: allowed.access))
            let found = try await engine.calendarDiscover(accountId: accountID, server: "")
            // One of the two may be closed by the organisation while the other is open.
            if calendar, !config.useCalendar, !found.contains(where: \.events) { throw OAuthError(message: String(localized: "Microsoft не даёт доступ к календарю этого ящика.")) }
            if reminders, !config.useReminders, !found.contains(where: \.todos) { throw OAuthError(message: String(localized: "Microsoft не даёт доступ к задачам этого ящика.")) }
            try Keychain.save(password: allowed.keychainValue, for: key)
            return nil
        } catch {
            closeMicrosoft(accountID)
            return (error as? OAuthError)?.message ?? message(for: error)
        }
    }

    /// The leave is given back when nothing uses it: neither the calendar, nor the reminders, nor a copy between accounts.
    func closeMicrosoft(_ accountID: String) {
        guard isMicrosoft(accountID), let a = allAccounts.first(where: { $0.id == accountID }), !a.useCalendar, !a.useReminders, !AccountCopies.needsCalendars(accountID) else { return }
        Keychain.delete(accountID: "cal:\(accountID)")
        engine.calendarUnlock(accountId: accountID, password: "")
    }

    /// Turns the calendar or the reminders of a Microsoft mailbox on or off. Nil when it worked, else what to tell the person.
    func setMicrosoft(_ accountID: String, calendar: Bool, reminders: Bool) async -> String? {
        if calendar || reminders, let why = await allowMicrosoft(accountID, calendar: calendar, reminders: reminders) { return why }
        guard var config = allAccounts.first(where: { $0.id == accountID }) else { return nil }
        config.useCalendar = calendar
        config.useReminders = reminders
        if let failure = await updateAccount(config: config, password: nil) { return failure }
        closeMicrosoft(accountID)
        await CalendarStore.shared.reload()
        await RemindersStore.shared.reload()
        return nil
    }

    /// Accounts, the remembered choice and the cached list, all read from the
    /// local database. Runs in `init`, so the very first frame already has its
    /// rows and nothing slides in afterwards.
    private func restoreSelection() {
        loadAccounts()
        if accounts.isEmpty, selection.account != nil { selection = MailSelection(scope: selection.scope) }
        // A mailbox or folder that is gone since gives way to the first mailbox's Inbox.
        if let account = accounts.first(where: { $0.id == selectedAccountID }) ?? accounts.first {
            let boxes = (try? engine.cachedMailboxes(accountId: account.id)) ?? []
            var fixed = selection
            fixed.account = account.id
            if boxes.isEmpty == false, !boxes.contains(where: { $0.name == fixed.mailbox }) {
                fixed.mailbox = boxes.first(where: { $0.role == .inbox })?.name ?? boxes.first?.name
            }
            if account.id != selection.account { fixed.scope = .folder; fixed.mailbox = boxes.first(where: { $0.role == .inbox })?.name ?? boxes.first?.name }
            // The Mail screen opens on every mailbox's Inbox together, so new mail from any
            // of them is in front of the person without a visit to the mailbox list. Once:
            // after that the person's own choice of a folder is kept.
            if !UserDefaults.standard.bool(forKey: "mailOpensOnAllInboxes") {
                UserDefaults.standard.set(true, forKey: "mailOpensOnAllInboxes")
                fixed.scope = .allInboxes
            }
            // Told not to stay where it was: from its beginning.
            if !KeptPlace.keeps("mail") { fixed.scope = .allInboxes; fixed.only = nil }
            selection = fixed
            mailboxes = boxes
            #if os(iOS)
            // The app opens on the Mail tab: its own list, not what the Mailboxes tab showed last.
            if TabBarLayout.hasInbox, (UserDefaults.standard.string(forKey: "lastTab") ?? "inbox") == "inbox" {
                selection = mailTabSelection
                if let id = selectedAccountID, id != account.id { mailboxes = (try? engine.cachedMailboxes(accountId: id)) ?? [] }
            }
            #endif
            reloadMessages()
            #if os(iOS)
            // The letter that was open is part of the first picture. `TabsRoot` looks after it from there.
            if let tab = UserDefaults.standard.string(forKey: "lastTab") ?? Optional("inbox"), ["day", "inbox", "mail"].contains(tab),
               let ref = KeptPlace.read(tab, KeptLetter.self)?.letter { selectedMessage = letter(ref) }
            #endif
            #if os(macOS)
            let last = (UserDefaults.standard.string(forKey: "lastOpenedMessage") ?? "").components(separatedBy: "\u{1}")
            if last.count == 3, KeptPlace.keeps("mail") {
                selectedMessage = messages.first { $0.accountId == last[0] && $0.mailbox == last[1] && "\($0.uid)" == last[2] }
            }
            #endif
        }
    }

    func start() async {
        // The reply attribution line is part of the mail that goes out, so it is
        // worded in the person's language.
        engine.setAttributionTemplate(template: String(localized: "{date}, {who} писал(а):"))
        loadAccounts()
        unlockAll()
        hasStarted = true
        wakeSnoozed()
        if !Awaited.all.isEmpty { awaitedChanged() }
        followPendingNotification()
        await refreshOAuth()
        BackgroundMail.requestNotificationPermissionIfNeeded(hasAccounts: !accounts.isEmpty)
        recoverOutbox()
        startPolling()
        // Access tokens live about an hour: renew them while the app is open.
        oauthTimer?.cancel()
        oauthTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(600))
                await self?.refreshOAuth()
            }
        }
        #if os(iOS)
        await PushRelay.sync(store: self)
        #endif
        guard selectedAccountID != nil else { return }
        await syncEverything()
        startWatching()
        await MailInvitations.scanRecent(store: self)
        Task { await fullSync() }
    }

    func loadAccounts() {
        do {
            allAccounts = AccountOrder.apply(to: try engine.accounts())
            accounts = allAccounts.filter(\.useMail)
            accountLabels = Dictionary(
                uniqueKeysWithValues: try engine.accountLabels().map { ($0.accountId, $0.label) })
        } catch { report(error) }
    }

    /// What a mailbox is called on screen: the name its owner gave it, or its
    /// address when it has none.
    func name(of account: AccountConfig) -> String { accountLabels[account.id] ?? account.email }

    func name(ofAccount id: String) -> String {
        accounts.first { $0.id == id }.map { name(of: $0) } ?? ""
    }

    /// Whether this mailbox has a name of its own, as opposed to showing its address.
    func hasName(_ id: String) -> Bool { accountLabels[id] != nil }

    func renameAccount(_ id: String, to name: String) {
        do {
            try engine.setAccountLabel(accountId: id, label: name)
            loadAccounts()
            // The name follows the mailbox everywhere it appears, calendars and reminders included.
            Task { await CalendarStore.shared.reload(); await RemindersStore.shared.reload(network: false) }
        } catch { report(error) }
    }

    // MARK: - Accounts

    func addAccount(config: AccountConfig, password: String, keychainValue: String? = nil) async -> Bool {
        do {
            try await engine.addAccount(config: config, password: password)
            try Keychain.save(password: keychainValue ?? password, for: config.id)
            loadAccounts()
            selectedAccountID = config.id
            await syncEverything()
            Task { await fullSync() }
            #if os(iOS)
            await PushRelay.sync(store: self)
            #endif
            return true
        } catch {
            report(error)
            return false
        }
    }

    /// Mailboxes and settings came from another device: shown and read as if they had always been here.
    func adoptTransfer() async {
        isThreaded = UserDefaults.standard.object(forKey: Self.threadingKey) as? Bool ?? true
        sort = MessageSort.stored()
        loadAccounts()
        unlockAll()
        if selectedAccountID == nil { selectedAccountID = accounts.first?.id }
        await refreshOAuth()
        BackgroundMail.requestNotificationPermissionIfNeeded(hasAccounts: !accounts.isEmpty)
        await syncEverything()
        Task { await fullSync() }
        #if os(iOS)
        await PushRelay.sync(store: self)
        #endif
    }

    func verify(config: AccountConfig, password: String) async -> String? {
        do {
            try await engine.verifyAccount(config: config, password: password)
            return nil
        } catch {
            return message(for: error)
        }
    }

    /// Change how an account connects. nil: it worked and is saved (the password
    /// too, when one was given); otherwise the words for the person.
    func updateAccount(config: AccountConfig, password: String?) async -> String? {
        do {
            try await engine.updateAccount(config: config, password: password)
            if let password, !password.isEmpty { try Keychain.save(password: password, for: config.id) }
            loadAccounts()
            // A new server has other folders and other ids: read them again.
            if selectedAccountID == config.id {
                await syncEverything()
            }
            Task { await fullSync() }
            #if os(iOS)
            await PushRelay.sync(store: self)
            #endif
            return nil
        } catch {
            return message(for: error)
        }
    }

    /// One more address a mailbox may send as, or a switched-off one on again. nil: it is saved.
    func addAlias(_ address: String, name: String, to accountID: String) async -> String? {
        guard var config = allAccounts.first(where: { $0.id == accountID }) else { return nil }
        if let i = config.aliases.firstIndex(where: { $0.email.caseInsensitiveCompare(address) == .orderedSame }) {
            config.aliases[i].enabled = true
            if !name.isEmpty { config.aliases[i].name = name }
        } else {
            config.aliases.append(SenderAlias(email: address, name: name, enabled: true))
        }
        do {
            try await engine.updateAccount(config: config, password: nil)
            loadAccounts()
            return nil
        } catch { return message(for: error) }
    }

    /// The certificate one of the account's servers shows, or the words for why not.
    func serverCertificate(config: AccountConfig, service: CertificateService) async -> (CertificateInfo?, String?) {
        do {
            return (try await engine.serverCertificate(config: config, service: service), nil)
        } catch {
            return (nil, message(for: error))
        }
    }

    func removeAccount(_ id: String) {
        do {
            try engine.deleteAccount(accountId: id)
            Keychain.delete(accountID: id)
            Keychain.delete(accountID: "cal:\(id)")
            Keychain.delete(accountID: Bells.signInKey(id))
            Delivery.forget(id)
            NotesMail.shared.forget(id)
            ContactsMail.shared.forget(id)
            AccountCopies.forget(id)
            loadAccounts()
            // Its letters leave the icon's number and the widget too.
            BackgroundMail.updateBadge(store: self)
            MailWidgetShare.changed(self)
            #if os(iOS)
            Task { await PushRelay.sync(store: self) }
            #endif
            if selectedAccountID == id {
                stopWatching()
                selectedAccountID = accounts.first?.id
                mailboxes = []
                messages = []
                selectedMailbox = nil
                selectedMessage = nil
            }
        } catch { report(error) }
    }

    // MARK: - Sync

    func selectAccount(_ id: String) {
        let boxes = (try? engine.cachedMailboxes(accountId: id)) ?? []
        show(MailSelection(scope: .folder, account: id,
                           mailbox: boxes.first(where: { $0.role == .inbox })?.name ?? boxes.first?.name))
    }

    /// The one way to change what the list shows. Asking for what is already
    /// shown does nothing — no reload, no scroll back to the top — which is what
    /// makes it safe to call from a view that appears again.
    func show(_ new: MailSelection) {
        guard new != selection else { return }
        let otherAccount = new.account != selection.account
        stopWatching()
        #if os(macOS)
        if new.scope == .myDay, scope != .myDay { beforeDay = selection }
        #endif
        selection = new
        selectedMessage = nil
        if otherAccount, let id = new.account {
            mailboxes = (try? engine.cachedMailboxes(accountId: id)) ?? []
            Task { [weak self] in
                guard let self, let fresh = try? await askFolders(id), selectedAccountID == id else { return }
                mailboxes = fresh
            }
        }
        reloadMessages()
        // Every list is kept live, not only a folder: "All Inboxes" was watched by no one,
        // and new mail showed in its own mailbox but there only after a pull to refresh.
        // Before the start nobody is signed in: `start` sees to both.
        guard hasStarted else { return }
        startWatching()
        Task { await refreshSelectedMailbox() }
    }

    #if os(iOS)
    /// The Mail tab's list; every Inbox when its folder or mailbox is gone.
    var mailTabSelection: MailSelection {
        let all = MailSelection(scope: .allInboxes, account: selectedAccountID, mailbox: selectedMailbox)
        guard var own = MailSelection.mailTab else { return all }
        // A view over every mailbox does not depend on the open one: that stays what it is.
        if own.scope != .folder { own.account = all.account; own.mailbox = all.mailbox; return own }
        guard let id = own.account, accounts.contains(where: { $0.id == id }),
              (try? engine.cachedMailboxes(accountId: id))?.contains(where: { $0.name == own.mailbox }) == true else { return all }
        return own
    }

    /// Chosen for the Mail tab: kept until another choice.
    func showInMailTab(_ new: MailSelection) {
        MailSelection.mailTab = new
        show(mailTabSelection)
        requestedTab = "inbox"
    }
    #endif

    #if os(macOS)
    /// From "My Day" back to the letters: the list that was there before it.
    func leaveDay() {
        guard scope == .myDay else { return }
        show(beforeDay ?? MailSelection(scope: .allInboxes, account: selectedAccountID, mailbox: selectedMailbox))
    }
    #endif

    /// A letter by where it lies, if it is still there.
    func letter(_ ref: LetterRef) -> MessageHeader? {
        guard accounts.contains(where: { $0.id == ref.account }) else { return nil }
        return try? engine.cachedMessage(accountId: ref.account, mailbox: ref.mailbox, uid: ref.uid)
    }

    /// Mail from its beginning: every inbox, no letter open.
    func startOver() {
        show(MailSelection(scope: .allInboxes, account: selectedAccountID, mailbox: selectedMailbox))
        selectedMessage = nil
    }

    /// "All Inboxes", "Flagged" and the like.
    func selectScope(_ new: ListScope) {
        guard new != .folder else { return }
        var next = selection
        next.scope = new
        next.only = nil
        show(next)
    }

    /// The one mailbox a view over every mailbox shows now; nil for all of them.
    var onlyAccount: AccountConfig? {
        guard scope != .folder, let id = selection.only else { return nil }
        return accounts.first { $0.id == id }
    }

    func showOnly(_ account: AccountConfig?) {
        var next = selection
        next.only = account?.id
        show(next)
    }

    /// How many letters of this mailbox the open view over every mailbox could show.
    func lettersInScope(of account: AccountConfig) -> Int {
        guard let role = scope.role, let box = (try? engine.mailboxForRole(accountId: account.id, role: role)) ?? nil else { return 0 }
        return Int((try? engine.cachedMessageCount(accountId: account.id, mailbox: box)) ?? 0)
    }

    /// The mailboxes the list on screen is read from, and how many letters of each.
    private var listed: [AccountConfig] { onlyAccount.map { [$0] } ?? shownAccounts }
    private var listedLimit: UInt32 { onlyAccount == nil ? 200 : 2000 }

    /// "All Sent", "All Drafts", "All Trash" with more than one mailbox. Unlike in the inboxes, the newest
    /// letters there are often all from one mailbox, and another seemed to be missing altogether: these
    /// lists offer the mailboxes above and name one on every row.
    var tellsMailboxesApart: Bool { [.allSent, .allDrafts, .allTrash].contains(scope) && shownAccounts.count > 1 }

    /// Changes whenever the list is a different list (not just different rows).
    var listIdentity: String { "\(scope.rawValue)|\(selectedAccountID ?? "")|\(selectedMailbox ?? "")|\(selection.only ?? "")" }

    /// The heading above the list.
    var listTitle: String {
        switch scope {
        case .allInboxes: String(localized: "Все входящие")
        case .allDrafts: String(localized: "Все черновики")
        case .allSent: String(localized: "Все отправленные")
        case .allTrash: String(localized: "Вся корзина")
        case .flagged: String(localized: "Помеченные")
        case .vip: String(localized: "VIP")
        case .unread: String(localized: "Непрочитанные")
        case .toOrCc: String(localized: "Мне или в копии")
        case .attachments: String(localized: "С вложениями")
        case .today: String(localized: "Сегодня")
        case .remind: String(localized: "Отложенные")
        case .followUp: String(localized: "Без ответа")
        case .needsAnswer: String(localized: "Ждут вашего ответа")
        case .files: String(localized: "Файлы")
        case .upcoming: String(localized: "Предстоящее")
        case .myDay: String(localized: "Мой день")
        case .parcels: String(localized: "Посылки")
        case .folder:
            (mailboxes.first { $0.name == selectedMailbox }?.displayName ?? String(localized: "Почта"))
                + (accounts.count > 1 ? " — " + (currentAccount.map { name(of: $0) } ?? "") : "")
        }
    }

    /// The cached messages of a Favourites view, newest (or as sorted) first; from what it needs and
    /// nothing else, so that it can run away from the main thread:
    /// reading and unpacking hundreds of headers for every mailbox is slow enough to stall the screen.
    nonisolated private static func loadScope(engine: MailEngine, accounts: [AccountConfig], limit: UInt32, scope: ListScope,
                                              sort: MessageSort, followUps: Set<String>, asked: [MessageHeader]) -> [MessageHeader] {
        if scope.hasOwnScreen { return [] }
        if scope == .needsAnswer {
            // As they are now: read or flagged since.
            let ids = Set(accounts.map(\.id))
            return asked.filter { ids.contains($0.accountId) }.compactMap { m in ((try? engine.cachedMessage(accountId: m.accountId, mailbox: m.mailbox, uid: m.uid)) ?? nil) }
        }
        if scope == .remind {
            // The soonest first, whatever the order of the other lists.
            let ids = Set(accounts.map(\.id))
            return ((try? engine.snoozedLetters()) ?? []).filter { ids.contains($0.accountId) }
        }
        var all: [MessageHeader] = []
        for account in accounts {
            if let role = scope.role {
                if let box = (try? engine.mailboxForRole(accountId: account.id, role: role)) ?? nil {
                    all += (try? engine.cachedMessages(accountId: account.id, mailbox: box, limit: limit, offset: 0, sort: .dateNewest)) ?? []
                }
            } else if scope != .folder {
                // A rule over every folder but the bin and the junk. The sort
                // brings what the rule wants to the front of each 200.
                let order: MessageSort = switch scope {
                case .flagged: .flaggedFirst
                case .unread: .unreadFirst
                case .attachments: .attachmentsFirst
                default: .dateNewest
                }
                for box in (try? engine.cachedMailboxes(accountId: account.id)) ?? [] where box.role != .trash && box.role != .junk {
                    all += ((try? engine.cachedMessages(accountId: account.id, mailbox: box.name, limit: 200, offset: 0, sort: order)) ?? [])
                        .filter { matches($0, scope: scope, myAddress: account.email.lowercased(), followUps: followUps) }
                }
            }
        }
        switch sort {
        case .dateNewest:
            let back = Snoozed.raw
            return all.sorted { Snoozed.listed($0, back) > Snoozed.listed($1, back) }
        case .dateOldest: return all.sorted { $0.dateUnix < $1.dateUnix }
        case .sender:
            return all.sorted { ($0.fromName.isEmpty ? $0.fromAddr : $0.fromName).lowercased() < ($1.fromName.isEmpty ? $1.fromAddr : $1.fromName).lowercased() }
        case .subject: return all.sorted { $0.subject.lowercased() < $1.subject.lowercased() }
        case .unreadFirst: return all.sorted { ($0.seen ? 1 : 0, -$0.dateUnix) < ($1.seen ? 1 : 0, -$1.dateUnix) }
        case .flaggedFirst: return all.sorted { ($0.flagged ? 0 : 1, -$0.dateUnix) < ($1.flagged ? 0 : 1, -$1.dateUnix) }
        case .attachmentsFirst: return all.sorted { ($0.hasAttachments ? 0 : 1, -$0.dateUnix) < ($1.hasAttachments ? 0 : 1, -$1.dateUnix) }
        }
    }

    nonisolated private static func matches(_ m: MessageHeader, scope: ListScope, myAddress: String, followUps: Set<String>) -> Bool {
        func has(_ csv: String) -> Bool { csv.lowercased().split(separator: ",").contains { $0.contains(myAddress) } }
        switch scope {
        case .flagged: return m.flagged
        case .vip: return VIP.contains(m.fromAddr)
        case .unread: return !m.seen
        case .toOrCc: return has(m.toAddrs) || has(m.ccAddrs)
        case .attachments: return m.hasAttachments
        case .today: return Calendar.current.isDateInToday(Date(timeIntervalSince1970: TimeInterval(m.dateUnix)))
        case .remind: return Snoozed.until(m) != nil
        case .followUp: return followUps.contains("\(m.accountId)|\(m.mailbox)|\(m.uid)")
        default: return true
        }
    }

    /// What a Favourites view lists: conversations or single letters; the other one is empty.
    struct ScopeList: Sendable {
        var messages: [MessageHeader] = []
        var threads: [MessageThread] = []
        var count: UInt32 { UInt32(max(messages.count, threads.count)) }
    }

    /// The lists where every letter stands for itself: unfinished ones, and those put aside one by one.
    nonisolated private static func isFlat(_ scope: ListScope) -> Bool { [.allDrafts, .remind, .followUp, .needsAnswer].contains(scope) }

    /// The same view as conversations, when they are on. "All Inboxes" used to be flat whatever the switch
    /// said, and one exchange of letters was as many rows.
    nonisolated private static func loadScopeList(engine: MailEngine, accounts: [AccountConfig], limit: UInt32, scope: ListScope,
                                                  sort: MessageSort, followUps: Set<String>, asked: [MessageHeader], threaded: Bool) -> ScopeList {
        guard threaded, !isFlat(scope) else {
            return ScopeList(messages: loadScope(engine: engine, accounts: accounts, limit: limit, scope: scope, sort: sort, followUps: followUps, asked: asked))
        }
        if let role = scope.role {
            // The bin holds what was thrown away, not the rest of its conversations.
            let complete = Prefs.completeThreads && role != .trash
            return ScopeList(threads: (try? engine.cachedThreadsAcross(accountIds: accounts.map(\.id), role: role, limit: limit, complete: complete, sort: sort)) ?? [])
        }
        let letters = loadScope(engine: engine, accounts: accounts, limit: limit, scope: scope, sort: sort, followUps: followUps, asked: asked)
        return ScopeList(threads: engine.groupLetters(letters: letters, sort: sort))
    }

    private func show(_ list: ScopeList) {
        let (fresh, conversations) = (staying(list.messages), staying(list.threads))
        if fresh != messages { messages = fresh }
        if conversations != threads { threads = conversations }
        cachedCount = list.count
    }

    /// Ask every mailbox about the folder the view is made of; a view made of a
    /// rule asks about the inboxes, where new mail arrives.
    private func syncScope() async {
        isSyncing = true
        defer { isSyncing = false }
        let ruleRole: MailboxRole? = [.unread, .toOrCc, .today, .attachments, .vip, .needsAnswer].contains(scope) ? .inbox : nil
        for account in accounts {
            if let role = scope.role ?? ruleRole, let box = (try? engine.mailboxForRole(accountId: account.id, role: role)) ?? nil {
                try? await syncFolder(account.id, box)
            }
        }
        reloadMessages()
        Task { await freshenSent(accounts.map(\.id)) }
    }

    // MARK: Previous / next letter

    /// The letters of the list, in the order they are listed: a conversation is one page, opened by its
    /// newest letter.
    private var listedMessages: [MessageHeader] {
        threads.isEmpty ? messages : threads.compactMap(\.messages.first)
    }

    private func neighbour(of message: MessageHeader, by step: Int) -> MessageHeader? {
        let list = listedMessages
        // Any letter of a conversation stands at its place.
        guard let at = threads.isEmpty ? list.firstIndex(where: { $0.isSame(as: message) })
            : threads.firstIndex(where: { $0.messages.contains { $0.isSame(as: message) } }) else { return nil }
        let next = at + step
        return list.indices.contains(next) ? list[next] : nil
    }

    func hasAdjacent(to message: MessageHeader, by step: Int) -> Bool { neighbour(of: message, by: step) != nil }

    func openAdjacent(to message: MessageHeader, by step: Int) {
        guard let next = neighbour(of: message, by: step) else { return }
        Haptics.play(.selection)
        selectedMessage = next
    }

    /// The folders of any mailbox: live for the one that is open, from the cache
    /// for the others (`refreshFolders` asks the server for those).
    func folders(of accountID: String) -> [MailboxInfo] {
        _ = objectWillChangeTick
        if accountID == selectedAccountID { return mailboxes }
        return (try? engine.cachedMailboxes(accountId: accountID)) ?? []
    }

    /// Fetch the folder list of a mailbox that is not the open one, so its
    /// disclosure shows something the first time it is opened.
    /// Pull-to-refresh on the Mailboxes screen: every mailbox's folders and
    /// their unread counts asked again, all mailboxes at once. The spinner waits
    /// for that; the letters themselves keep coming behind it (`fullSync`).
    func refreshMailboxesScreen() async {
        Haptics.play(.tap)
        let ids = accounts.map(\.id).filter { engine.isUnlocked(accountId: $0) }
        let fresh = await withTaskGroup(of: (String, [MailboxInfo]?).self) { group in
            for id in ids {
                group.addTask { (id, try? await self.askFolders(id)) }
            }
            var out: [String: [MailboxInfo]] = [:]
            for await (id, folders) in group { if let folders { out[id] = folders } }
            return out
        }
        if let id = selectedAccountID, let folders = fresh[id] { mailboxes = folders }
        refreshMailboxCounts()
        objectWillChangeTick += 1
        Task { await fullSync() }
    }

    func refreshFolders(of accountID: String) async {
        guard accountID != selectedAccountID else { return }
        _ = try? await askFolders(accountID)
        objectWillChangeTick += 1
    }

    /// Go to one folder of one mailbox, whichever mailbox is open now.
    func open(accountID: String, mailbox: String) {
        show(MailSelection(scope: .folder, account: accountID, mailbox: mailbox))
    }

    func selectMailbox(_ name: String) {
        show(MailSelection(scope: .folder, account: selectedAccountID, mailbox: name))
    }

    func syncEverything() async {
        guard let accountID = selectedAccountID else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            mailboxes = try await askFolders(accountID)
            if selectedMailbox == nil || !mailboxes.contains(where: { $0.name == selectedMailbox }) {
                selectedMailbox = mailboxes.first(where: { $0.role == .inbox })?.name ?? mailboxes.first?.name
            }
            await refreshSelectedMailbox()
        } catch { report(error) }
    }

    /// The pull-to-refresh and the toolbar button — the user asking again.
    ///
    /// Separate from `refreshSelectedMailbox()`, which IDLE also calls,
    /// because asking again is the one event that should un-remember "the
    /// server has nothing older". New mail arriving says nothing about the far
    /// end of the folder, and forgetting on every arrival would put a round
    /// trip behind every message that lands while the list is at the bottom.
    func refreshRequested() async {
        Haptics.play(.tap)
        if let accountID = selectedAccountID, let mailbox = selectedMailbox {
            exhausted.remove(Self.folderKey(accountID, mailbox))
        }
        await refreshSelectedMailbox()
        Task { await fullSync() }
    }

    func refreshSelectedMailbox() async {
        if scope != .folder { await syncScope(); return }
        guard let accountID = selectedAccountID, let mailbox = selectedMailbox else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            try await syncFolder(accountID, mailbox)
            reloadMessages()
            applyMailRules()
            Task { await freshenSent([accountID]) }
        } catch { report(error) }
    }

    /// "Follow Up": in the Sent folder, which letters still wait for an answer.
    private func refreshFollowUps() {
        guard Prefs.followUpDays > 0, let accountID = selectedAccountID, let mailbox = selectedMailbox,
              mailboxes.first(where: { $0.name == mailbox })?.role == .sent else {
            if !followUpKeys.isEmpty { followUpKeys = [] }
            return
        }
        let found = (try? engine.unansweredSent(accountId: accountID, minDays: UInt32(Prefs.followUpDays), limit: 50)) ?? []
        followUpKeys = Set(found.map { "\($0.accountId)|\($0.mailbox)|\($0.uid)" })
    }

    func needsFollowUp(_ message: MessageHeader) -> Bool { followUpKeys.contains("\(message.accountId)|\(message.mailbox)|\(message.uid)") }

    /// Repaint from the cache after something else (a background check) wrote to it.
    func reloadMessagesFromCache() { reloadMessages(); refreshMailboxCounts(); applyMailRules(); checkAwaitedSoon(); checkAskedSoon(); readLettersSoon() }

    private var listReloadPending = false

    /// Repaint from the cache soon, and once for however many folders finished meanwhile. A sync that goes
    /// through every folder of every mailbox asked for this after each one, and each time the main thread
    /// read and unpacked the whole list: the screen stuttered whatever the person was doing.
    func scheduleListReload() {
        guard !listReloadPending else { return }
        listReloadPending = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self else { return }
            listReloadPending = false
            await reloadMessagesFromCacheInBackground()
        }
    }

    /// Like `reloadMessagesFromCache`, but a list over every mailbox is read away from the main thread.
    func reloadMessagesFromCacheInBackground() async {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard scope != .folder, query.isEmpty, selectedAccountID != nil else {
            reloadMessagesFromCache()
            return
        }
        let (engine, accounts, limit, scope, sort, followUps, asked, identity) = (engine, listed, listedLimit, scope, sort, followUpKeys, askedOfMe, listIdentity)
        let threaded = isThreaded
        let fresh = await Task.detached(priority: .utility) {
            Self.loadScopeList(engine: engine, accounts: accounts, limit: limit, scope: scope, sort: sort, followUps: followUps, asked: asked, threaded: threaded)
        }.value
        // The person went somewhere else while it was being read: this list is not the one on screen.
        guard identity == listIdentity, searchText.isEmpty, threaded == isThreaded else { return }
        show(fresh)
        cacheTick += 1
        learnRecipients()
        await refreshMailboxCountsInBackground()
        applyMailRules()
        checkAwaitedSoon()
        checkAskedSoon()
        readLettersSoon()
    }

    func refreshMailboxCountsInBackground() async {
        guard let accountID = selectedAccountID else { return }
        let (engine, ids) = (engine, accounts.map(\.id))
        let (boxes, flagged) = await Task.detached(priority: .utility) {
            ((try? engine.cachedMailboxes(accountId: accountID)), ids.reduce(0) { $0 + Int((try? engine.cachedFlaggedCount(accountId: $1)) ?? 0) })
        }.value
        if let boxes { mailboxes = boxes }
        flaggedTotal = flagged
        MailWidgetShare.changed(self)
    }

    func reloadMessages() {
        cacheTick += 1
        defer { learnRecipients() }
        refreshFollowUps()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty, !scope.hasOwnScreen {
            // Search results are matches, not conversations: grouping them
            // would hide the very message the user searched for behind a
            // row that says "3 сообщения".
            do {
                let (account, folder) = searchPlace
                let here = try engine.searchScoped(accountId: account, mailbox: folder, query: query, limit: 200)
                messages = staying(foundFor == searchIdentity ? SearchEverything.merged(here, foundOnServer) : here)
            } catch { report(error); messages = [] }
            threads = []
            cachedCount = UInt32(messages.count)
            return
        }
        guard let accountID = selectedAccountID else { clearList(); return }
        do {
            if scope != .folder {
                show(Self.loadScopeList(engine: engine, accounts: listed, limit: listedLimit, scope: scope, sort: sort,
                                        followUps: followUpKeys, asked: askedOfMe, threaded: isThreaded))
                return
            }
            guard let mailbox = selectedMailbox else { clearList(); return }
            // Keep however many pages are already on screen: a background sync
            // must not scroll the user back to the top.
            if isThreaded {
                let shown = max(UInt32(threads.count), Self.pageSize)
                let fresh = staying(try cachedThreads(accountID, mailbox, limit: shown, offset: 0))
                if fresh != threads { threads = fresh }
                if !messages.isEmpty { messages = [] }
                cachedCount = try engine.cachedThreadCount(accountId: accountID, mailbox: mailbox)
            } else {
                let shown = max(UInt32(messages.count), Self.pageSize)
                let fresh = staying(try engine.cachedMessages(
                    accountId: accountID, mailbox: mailbox, limit: shown, offset: 0, sort: sort))
                if fresh != messages { messages = fresh }
                if !threads.isEmpty { threads = [] }
                cachedCount = try engine.cachedMessageCount(accountId: accountID, mailbox: mailbox)
            }
        } catch { report(error) }
    }

    /// The mailbox and the folder a search of the list is kept to.
    private var searchPlace: (account: String?, folder: String?) {
        (searchScope == .everything ? nil : selectedAccountID, searchScope == .folder && scope == .folder ? selectedMailbox : nil)
    }

    private var searchIdentity: String {
        let place = searchPlace
        return [place.account ?? "", place.folder ?? "", searchText.trimmingCharacters(in: .whitespacesAndNewlines)].joined(separator: "\u{1F}")
    }

    /// The same search on the mail servers, once typing pauses: this device knows only subjects, senders and
    /// the first words of letters never opened, and only the letters it has fetched.
    private func searchServer() {
        serverSearch?.cancel()
        let identity = searchIdentity, place = searchPlace
        if foundFor != identity { foundOnServer = []; foundFor = identity }
        let text = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        searchingServer = SearchEverything.asksServer(text)
        guard searchingServer else { return }
        serverSearch = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, !Task.isCancelled else { return }
            for await found in SearchEverything.onServers(text, accounts: place.account.map { [$0] } ?? accounts.map(\.id), folder: place.folder, engine: engine) {
                guard !Task.isCancelled else { return }
                foundOnServer = SearchEverything.merged(foundOnServer, found)
                reloadMessages()
            }
            if !Task.isCancelled { searchingServer = false }
        }
    }

    /// Whether the list is of letters the person wrote: Sent or Drafts, of one mailbox or of all.
    var listsOwnLetters: Bool {
        let role = scope == .folder ? mailboxes.first { $0.name == selectedMailbox }?.role : scope.role
        return role == .sent || role == .drafts
    }

    /// The people the person's own letters went to; nil in lists of other kinds and for letters of others.
    /// What lies in Sent or Drafts is the person's own whatever address it went out from (an alias, an old
    /// address), and somebody on the same domain is still somebody else.
    func recipients(_ letters: [MessageHeader]) -> [AvatarCluster.Person]? {
        // One nobody answered stands in the inbox by itself: there, too, it is for whom that tells.
        let back = letters.filter { awaitedLetter($0)?.back != nil }
        guard listsOwnLetters || !back.isEmpty && back.count == letters.count else { return nil }
        let own = listsOwnLetters ? letters.filter { ownBoxes.contains("\($0.accountId)|\($0.mailbox)") } : back
        guard !own.isEmpty else { return nil }
        var all: [AvatarCluster.Person] = []
        var seen = Set<String>()
        for m in own {
            for part in (m.toAddrs + "," + m.ccAddrs).split(separator: ",") {
                let address = part.trimmingCharacters(in: .whitespaces)
                guard !address.isEmpty, seen.insert(address.lowercased()).inserted else { continue }
                all.append(.init(address: address, name: recipientNames[address.lowercased()] ?? ""))
            }
        }
        // A copy to oneself says nothing, unless there was nobody else.
        let me = Set(own.map { $0.fromAddr.lowercased() } + accounts.map { $0.email.lowercased() })
        let others = all.filter { !me.contains($0.address.lowercased()) }
        return others.isEmpty ? all : others
    }

    /// Who the letters went to, as Apple Mail titles the rows of Sent: with the person's own name on every
    /// row nobody could tell one letter, or one mailbox, from another.
    func recipientsTitle(_ letters: [MessageHeader]) -> String? {
        guard let people = recipients(letters) else { return nil }
        if people.isEmpty { return String(localized: "Нет получателя") }
        return people.map { $0.name.isEmpty ? $0.address : $0.name }.joined(separator: ", ")
    }

    /// Sent letters are kept with bare addresses: the names come from the address book, or from the
    /// letters these people sent.
    private func learnRecipients() {
        guard listsOwnLetters || awaited.values.contains(where: { $0.back != nil }) else { return }
        ownBoxes = Set(accounts.flatMap { account in
            [MailboxRole.sent, .drafts].compactMap { role in
                ((try? engine.mailboxForRole(accountId: account.id, role: role)) ?? nil).map { "\(account.id)|\($0)" }
            }
        })
        let listed = threads.isEmpty ? messages : threads.flatMap(\.messages)
        let letters = listsOwnLetters ? listed : listed.filter { awaitedLetter($0)?.back != nil }
        let wanted = Set(letters.flatMap { ($0.toAddrs + "," + $0.ccAddrs).split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }).subtracting(askedNames)
        guard !wanted.isEmpty else { return }
        askedNames.formUnion(wanted)
        let engine = engine
        Task {
            let signed = await Task.detached(priority: .utility) { (try? engine.senderNames(addresses: Array(wanted))) ?? [:] }.value
            let book = await ContactSuggestions.shared.names(of: wanted)
            let found = signed.merging(book) { _, own in own }
            if !found.isEmpty { recipientNames.merge(found) { _, new in new } }
        }
    }

    private func clearList() {
        messages = []
        threads = []
        cachedCount = 0
    }

    /// Conversations from the cache — completed with what was sent from the
    /// other folders when "Complete Threads" is on.
    private func cachedThreads(_ accountID: String, _ mailbox: String, limit: UInt32, offset: UInt32) throws -> [MessageThread] {
        if Prefs.completeThreads {
            return try engine.cachedThreadsComplete(accountId: accountID, mailbox: mailbox, limit: limit, offset: offset, sort: sort)
        }
        return try engine.cachedThreads(accountId: accountID, mailbox: mailbox, limit: limit, offset: offset, sort: sort)
    }

    /// Rows the list draws: one per conversation when threading is on, one per
    /// message when it is off or a search is running.
    var rows: [MessageRowItem] { rows(byKind: false) }

    /// The same, cut down to the chosen kind when `byKind` — only for a list that
    /// shows the buttons for it: a list without them must show everything, or
    /// letters would vanish with nothing to say why.
    func rows(byKind: Bool) -> [MessageRowItem] {
        let sortsByKind = byKind && self.sortsByKind
        guard rowFilter != .all else {
            guard sortsByKind else { return allRows }
            // A conversation has the kind of its newest letter from somebody else: an own answer has none.
            let own = ownAddresses
            return allRows(of: threads.filter { inKind(Self.face(of: $0, own: own)) }, flat: messages.filter(inKind))
        }
        // A filter looks at letters: a conversation is listed with those of it that match, still as one row.
        if threads.isEmpty { return messages.filter { passesFilter($0) && (!sortsByKind || inKind($0)) }.map { .message($0) } }
        return allRows(of: threads.compactMap { thread in
            guard !sortsByKind || inKind(Self.face(of: thread, own: ownAddresses)) else { return nil }
            return thread.only(passesFilter)
        }, flat: [])
    }

    /// The letter a conversation is known by: the newest one somebody else wrote.
    static func face(of thread: MessageThread, own: Set<String>) -> MessageHeader {
        thread.messages.first { !own.contains($0.fromAddr.lowercased()) } ?? thread.messages.first ?? .placeholder
    }

    /// The addresses letters of the person's own go out from.
    var ownAddresses: Set<String> {
        Set(accounts.flatMap { [$0.email] + $0.aliases.map(\.email) }.map { $0.lowercased() })
    }

    /// The conversation whose row stands for this letter, as the list shows it now.
    func listedThread(headedBy message: MessageHeader) -> MessageThread? {
        for row in rows { if case .thread(let t) = row, t.messages.first == message { return t } }
        return nil
    }

    /// What deleting, archiving or moving a conversation takes along: what the person sent stays in Sent,
    /// as in Apple Mail, unless there is nothing else in it.
    func movable(_ thread: MessageThread) -> [MessageHeader] {
        var sent: [String: String] = [:]
        for id in Set(thread.messages.map(\.accountId)) { sent[id] = (try? engine.mailboxForRole(accountId: id, role: .sent)) ?? nil }
        let got = thread.messages.filter { sent[$0.accountId] != $0.mailbox }
        return got.isEmpty ? thread.messages : got
    }

    // MARK: Categories

    private var categoryKey: String { "\(scope.rawValue)|\(selectedAccountID ?? "")|\(selectedMailbox ?? "")" }

    /// Which kind the list shows now.
    var category: MailCategory {
        if let chosen = categoryChoice[categoryKey] { return chosen }
        let inbox = scope == .allInboxes
            || (scope == .folder && mailboxes.first { $0.name == selectedMailbox }?.role == .inbox)
        return inbox ? .primary : .all
    }

    func setCategory(_ kind: MailCategory) {
        categoryChoice[categoryKey] = kind
        MailCategory.saveChoices(categoryChoice)
    }

    /// Whether the list is cut down to one kind: not while searching, and not
    /// for "Вся почта".
    private var sortsByKind: Bool { category != .all && searchText.isEmpty }

    private func inKind(_ m: MessageHeader) -> Bool {
        MailCategorizer.shared.category(for: m, store: self) == category
    }

    private func passesFilter(_ m: MessageHeader) -> Bool {
        switch rowFilter {
        case .all: true
        case .unread: !m.seen
        case .flagged: m.flagged
        case .attachments: m.hasAttachments
        case .toMe:
            if let mine = accounts.first(where: { $0.id == m.accountId })?.email.lowercased() {
                m.toAddrs.lowercased().contains(mine)
            } else { false }
        }
    }

    private var allRows: [MessageRowItem] { allRows(of: threads, flat: messages) }

    private func allRows(of threads: [MessageThread], flat: [MessageHeader]) -> [MessageRowItem] {
        if self.threads.isEmpty { return flat.map { .message($0) } }
        return threads.flatMap { thread -> [MessageRowItem] in
            // A conversation of one is just a message; giving it a disclosure
            // triangle would be noise.
            guard thread.count > 1 else {
                return thread.messages.first.map { [.message($0)] } ?? []
            }
            let head: [MessageRowItem] = [.thread(thread)]
            guard expanded.contains(thread.rowKey) else { return head }
            // Newest first, as the list itself is.
            return head + thread.messages.enumerated().map { .child($1, thread.id, place: .init(index: $0, last: $0 == thread.messages.count - 1)) }
        }
    }

    func toggleExpanded(_ thread: MessageThread) {
        Haptics.play(.selection)
        Motion.run(Motion.smooth) {
            if expanded.contains(thread.rowKey) {
                expanded.remove(thread.rowKey)
            } else {
                expanded.insert(thread.rowKey)
                unfoldedAt = .now
            }
        }
    }

    /// When a conversation was last opened up: its letters come out from under it one after another. Those that
    /// are only scrolled into sight are simply there.
    @ObservationIgnored private(set) var unfoldedAt = Date.distantPast

    func isExpanded(_ thread: MessageThread) -> Bool {
        expanded.contains(thread.rowKey)
    }

    // MARK: - Whole conversations

    /// Acting on a collapsed conversation means acting on all of it — that is
    /// what the row stands for.
    func markThreadRead(_ thread: MessageThread, seen: Bool) async {
        await undoGroup(seen ? String(localized: "Отметка «Прочитано»") : String(localized: "Отметка «Непрочитано»")) {
            for message in thread.messages where message.seen != seen {
                recordUndo("", .seen(message, was: message.seen))
                await setSeen(message, seen)
            }
        }
        reloadMessages()
    }

    func deleteThread(_ thread: MessageThread) async {
        let letters = movable(thread)
        leave(thread)
        stopWaiting(thread.messages)
        await undoGroup(String(localized: "Удаление")) {
            await deleteAll(letters)
        }
        reloadMessages()
    }

    func archiveThread(_ thread: MessageThread) async {
        let letters = movable(thread).filter { ((try? engine.mailboxForRole(accountId: $0.accountId, role: .archive)) ?? nil) != $0.mailbox }
        leave(thread)
        // Nobody answered, and it is only in the inbox for that: it leaves the inbox and stays in Sent.
        let waited = thread.messages.contains { awaitedLetter($0)?.back != nil }
        stopWaiting(thread.messages)
        if waited, letters.allSatisfy(isSent) { return reloadMessages() }
        await undoGroup(String(localized: "Архивирование")) {
            await archiveAll(letters)
        }
        reloadMessages()
    }

    func moveThread(_ thread: MessageThread, to target: MoveTarget) async {
        let letters = movable(thread)
        leave(thread)
        await move(letters, to: target)
        reloadMessages()
    }

    func junkThread(_ thread: MessageThread) async {
        let letters = movable(thread)
        leave(thread)
        await undoGroup(String(localized: "Перемещение в спам")) { await junkAll(letters) }
        reloadMessages()
    }

    /// The open conversation is about to go: on to the next one in the list, or back to the list.
    private func leave(_ thread: MessageThread) {
        guard let open = selectedMessage, thread.messages.contains(where: { $0.isSame(as: open) }) else { return }
        let next = Prefs.showsNextAfterRemoval ? neighbour(of: open, by: 1) ?? neighbour(of: open, by: -1) : nil
        selectedMessage = next.flatMap { n in thread.messages.contains { $0.isSame(as: n) } ? nil : n }
    }

    /// The same for letters that are put off.
    func leave(_ letters: [MessageHeader]) {
        guard let open = selectedMessage else { return }
        let thread = threads.first { $0.messages.contains { $0.isSame(as: open) } }
        let going = thread.map { t in t.messages.contains { m in letters.contains { $0.isSame(as: m) } } } ?? letters.contains { $0.isSame(as: open) }
        guard going else { return }
        // One letter of a conversation goes, others of it are still in the Inbox: the page stays.
        if let thread, thread.messages.contains(where: { m in isInInbox(m) && !letters.contains { $0.isSame(as: m) } }) { return }
        if let thread { leave(thread); return }
        selectedMessage = Prefs.showsNextAfterRemoval ? neighbour(of: open, by: 1) ?? neighbour(of: open, by: -1) : nil
    }

    /// Letters deleted or moved here that the server has not been told about yet, and since when: the cache still has them.
    /// Read again meanwhile, the list showed them once more until the server had answered (2026-12-31).
    @ObservationIgnored private var leaving: [String: Date] = [:]

    /// Should nobody say how it ended, a letter does not stay hidden for good.
    private func isLeaving(_ m: MessageHeader) -> Bool { leaving[m.key].map { $0.timeIntervalSinceNow > -120 } ?? false }

    private func staying(_ letters: [MessageHeader]) -> [MessageHeader] {
        leaving.isEmpty ? letters : letters.filter { !isLeaving($0) }
    }

    /// A conversation of which only one's own answers are left is not in this list any more.
    private func staying(_ list: [MessageThread]) -> [MessageThread] {
        guard !leaving.isEmpty else { return list }
        return list.compactMap { t in
            guard t.messages.contains(where: isLeaving) else { return t }
            guard let rest = t.only({ !isLeaving($0) }) else { return nil }
            if scope == .allSent || scope == .folder && selectedMailbox.map({ box in rest.messages.contains { $0.mailbox == box } }) == true { return rest }
            return rest.messages.allSatisfy(isSent) ? nil : rest
        }
    }

    /// Several letters go from the screen in one movement; the server hears of them one after another.
    private func vanish(_ letters: [MessageHeader]) {
        let going = letters.filter { !isLeaving($0) }
        guard !going.isEmpty else { return }
        Haptics.play(.weighty)
        for m in going { tellNear(m, gone: true) }
        Motion.run(Motion.snappy) {
            let keys = Set(going.map(\.key))
            if let open = selectedMessage, keys.contains(open.key) {
                var next: MessageHeader?
                if Prefs.showsNextAfterRemoval {
                    for step in [1, -1] where next == nil {
                        var by = step
                        while let n = neighbour(of: open, by: by) { if !keys.contains(n.key) { next = n; break }; by += step }
                    }
                }
                selectedMessage = next
            }
            for m in going { leaving[m.key] = .now }
            let before = messages.count + threads.count
            messages = staying(messages)
            threads = staying(threads)
            cacheTick += 1
            cachedCount -= min(cachedCount, UInt32(max(before - messages.count - threads.count, 0)))
        }
    }

    func deleteAll(_ letters: [MessageHeader]) async {
        vanish(letters)
        for m in letters { await delete(m) }
    }

    func archiveAll(_ letters: [MessageHeader]) async {
        vanish(letters.filter { m in
            guard let to = (try? engine.mailboxForRole(accountId: m.accountId, role: .archive)) ?? nil, to != m.mailbox else { return false }
            return !(awaitedLetter(m)?.back != nil && isSent(m))
        })
        for m in letters { await archive(m) }
    }

    func junkAll(_ letters: [MessageHeader]) async {
        vanish(letters.filter { m in ((try? engine.mailboxForRole(accountId: m.accountId, role: .junk)) ?? nil).map { $0 != m.mailbox } ?? false })
        for m in letters { await markJunk(m) }
    }

    /// One letter of an open conversation goes; the page stays with the rest of it.
    func requestDelete(_ message: MessageHeader, from conversation: [MessageHeader]) {
        stay(in: conversation, without: message)
        requestDelete(message)
    }

    /// The open letter leaves its conversation: the page goes on with another one of it.
    func stay(in conversation: [MessageHeader], without message: MessageHeader) {
        if let open = selectedMessage, open.isSame(as: message), let other = conversation.first(where: { !$0.isSame(as: message) }) {
            selectedMessage = other
        }
    }

    @ObservationIgnored private var sentRead: [String: Date] = [:]

    /// Answers belong to the conversation also when they were written in another app: the Sent folder is
    /// asked for along with what is on screen, not only when somebody opens it.
    private func freshenSent(_ accountIDs: [String]) async {
        guard isThreaded else { return }
        var came = false
        for id in accountIDs where Date.now.timeIntervalSince(sentRead[id] ?? .distantPast) > 120 {
            guard let box = (try? engine.mailboxForRole(accountId: id, role: .sent)) ?? nil else { continue }
            sentRead[id] = .now
            let before = try? engine.cachedMessages(accountId: id, mailbox: box, limit: 1, offset: 0, sort: .dateNewest).first?.uid
            do { _ = try await engine.syncMessages(accountId: id, mailbox: box, window: 200) } catch { sentRead[id] = nil; continue }
            if before != (try? engine.cachedMessages(accountId: id, mailbox: box, limit: 1, offset: 0, sort: .dateNewest).first?.uid) { came = true }
        }
        if came { scheduleListReload() }
    }

    /// The whole conversation of a letter, newest first, wherever its letters are kept.
    func conversation(of message: MessageHeader) async -> [MessageHeader] {
        guard isThreaded else { return [message] }
        let engine = engine
        let found = await Task.detached(priority: .userInitiated) {
            (try? engine.conversation(accountId: message.accountId, mailbox: message.mailbox, uid: message.uid)) ?? []
        }.value
        Task { await freshenSent([message.accountId]) }
        let there = staying(found)
        return there.isEmpty ? [message] : there
    }

    /// Another page. The cache answers first; when the cache runs out, the
    /// server does.
    ///
    /// **The sync window is not the mailbox.** `syncMessages` asks for the
    /// newest two hundred and nothing else — that is what makes the list open
    /// instantly — so until this reached past the cache, everything below that
    /// line was unreachable from the app: the list simply ended, and the mail
    /// was still on the server. `loadOlderMessages` is the other end of that
    /// rule, and it is asked only here, by somebody who scrolled to the
    /// bottom, never on a timer.
    func loadMore() {
        // "All Inboxes" and the other views over every mailbox are built whole
        // by `loadScopeList`. Paging belongs to one folder: here it would read
        // the remembered folder (the first mailbox's Inbox) and its page would
        // replace the view as soon as the bottom row came into sight.
        guard scope == .folder, !isLoadingMore, searchText.isEmpty,
              let accountID = selectedAccountID, let mailbox = selectedMailbox
        else { return }

        if showNextCachedPage(accountID: accountID, mailbox: mailbox) { return }

        // The cache is spent. Ask the server once per folder, and remember a
        // "no" — a folder whose oldest message is already on screen would
        // otherwise pay a round trip every time the bottom row reappears,
        // which on a short folder is every scroll.
        guard !exhausted.contains(Self.folderKey(accountID, mailbox)) else { return }
        isLoadingMore = true
        Task { [accountID, mailbox] in
            defer { isLoadingMore = false }
            do {
                let arrived = try await engine.loadOlderMessages(
                    accountId: accountID, mailbox: mailbox, count: Self.pageSize)
                // The folder may have changed under us while the fetch was in
                // flight; appending then would grow the wrong list.
                guard selectedAccountID == accountID, selectedMailbox == mailbox else { return }
                guard arrived > 0 else {
                    exhausted.insert(Self.folderKey(accountID, mailbox))
                    return
                }
                // Rebuild what is already on screen before extending it. In
                // threaded mode an older message usually joins a conversation
                // that is ALREADY drawn rather than starting a new row, so the
                // rows on screen are the ones that went stale — and the
                // conversation count may not have moved at all. `loadMore()`
                // then asks the server again on the next scroll, which is
                // right: it keeps walking down until new rows appear or the
                // server says there are none.
                reloadMessages()
                showNextCachedPage(accountID: accountID, mailbox: mailbox)
            } catch { report(error) }
        }
    }

    /// One page out of the local cache, or `false` when the cache has no more
    /// to give. Nothing here touches the network.
    @discardableResult
    private func showNextCachedPage(accountID: String, mailbox: String) -> Bool {
        guard scope == .folder else { return false }
        let shown = UInt32(isThreaded ? threads.count : messages.count)
        guard shown < cachedCount else { return false }
        do {
            if isThreaded {
                // Fewer than counted: an answer in Sent can join two conversations into one.
                let more = try cachedThreads(accountID, mailbox, limit: Self.pageSize, offset: shown)
                threads += staying(more)
                return !more.isEmpty
            } else {
                messages += staying(try engine.cachedMessages(
                    accountId: accountID, mailbox: mailbox,
                    limit: Self.pageSize, offset: shown, sort: sort))
            }
            return true
        } catch {
            report(error)
            return false
        }
    }

    // MARK: - Reading

    func body(for message: MessageHeader) async -> MessageBody? {
        do {
            let body = try await engine.messageBody(
                accountId: message.accountId, mailbox: message.mailbox, uid: message.uid)
            return await Smime.open(message, body, engine: engine)
        } catch {
            report(error)
            return nil
        }
    }

    /// Opening a message marks it read, the way every mail client does — but
    /// the row updates locally first so the list never waits on the server.
    func markRead(_ message: MessageHeader) async {
        guard !message.seen else { return }
        await setSeen(message, true)
    }

    func toggleFlag(_ message: MessageHeader) async {
        Haptics.play(.tap)
        let flagged = !message.flagged
        patchLocal(message) { $0.flagged = flagged }
        tellNear(message, flagged: flagged)
        do {
            try await engine.setFlagged(
                accountId: message.accountId, mailbox: message.mailbox, uid: message.uid,
                flagged: flagged)
            tellNear(folders: [message.mailbox], of: message.accountId)
            recordUndo(flagged ? String(localized: "Флажок") : String(localized: "Снятие флажка"),
                       .flagged(message, was: !flagged))
            cacheTick += 1
        } catch { report(error) }
    }

    func toggleUnread(_ message: MessageHeader) async {
        Haptics.play(.selection)
        recordUndo(message.seen ? String(localized: "Отметка «Непрочитано»") : String(localized: "Отметка «Прочитано»"),
                   .seen(message, was: message.seen))
        await setSeen(message, !message.seen)
    }

    /// Patch the row in place wherever it is showing — flat list or inside a
    /// conversation — so the change lands before the server answers.
    func patchLocal(_ target: MessageHeader, _ change: (inout MessageHeader) -> Void) {
        let uid = target.uid
        func same(_ m: MessageHeader) -> Bool {
            m.uid == uid && m.mailbox == target.mailbox && m.accountId == target.accountId
        }
        if let index = messages.firstIndex(where: same) {
            change(&messages[index])
            if let open = selectedMessage, same(open) { selectedMessage = messages[index] }
        }
        for t in threads.indices {
            guard let index = threads[t].messages.firstIndex(where: same) else {
                continue
            }
            change(&threads[t].messages[index])
            let patched = threads[t].messages[index]
            if let open = selectedMessage, same(open) { selectedMessage = patched }
            threads[t].unread = UInt32(threads[t].messages.filter { !$0.seen }.count)
            threads[t].flagged = threads[t].messages.contains { $0.flagged }
            break
        }
    }

    /// The flag-setting half of `markRead`/`toggleUnread`, without the local
    /// patch — a whole-conversation change repaints once at the end instead.
    private func setSeen(_ message: MessageHeader, _ seen: Bool) async {
        patchLocal(message) { $0.seen = seen }
        tellNear(message, seen: seen)
        do {
            try await engine.setSeen(
                accountId: message.accountId, mailbox: message.mailbox,
                uid: message.uid, seen: seen)
            tellNear(folders: [message.mailbox], of: message.accountId)
            cacheTick += 1
        } catch { report(error) }
        // The number on the app's icon follows what was just read, not what was true at the last fetch.
        BackgroundMail.updateBadge(store: self)
    }

    /// The bytes of one attachment, written to a temporary file so that Quick
    /// Look and the share sheet — both of which want a URL — can take it.
    func attachmentFile(for message: MessageHeader, _ attachment: AttachmentInfo) async -> URL? {
        do {
            let data = try await engine.attachmentData(
                accountId: message.accountId, mailbox: message.mailbox,
                uid: message.uid, index: attachment.index)
            // The message uid namespaces the folder, so two messages with a
            // file called "scan.pdf" do not overwrite each other.
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("gryonixMail/\(message.uid)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(Self.safeFilename(attachment.filename))
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            report(error)
            return nil
        }
    }

    /// A filename from a message is attacker-controlled: it may contain path
    /// separators, or be empty, and it is about to become a real path.
    private static func safeFilename(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = cleaned.hasPrefix(".") ? String(cleaned.dropFirst()) : cleaned
        return name.isEmpty ? String(localized: "вложение") : name
    }

    // MARK: - Moving and deleting

    /// Every "delete" button goes through here: straight to deleting, or, when
    /// the person asked to be asked, through a confirmation first.
    func requestDelete(_ message: MessageHeader) {
        if Prefs.askBeforeDeleting { pendingDelete = .message(message) } else { Task { await delete(message) } }
    }

    func requestDelete(_ thread: MessageThread) {
        if Prefs.askBeforeDeleting { pendingDelete = .thread(thread) } else { Task { await deleteThread(thread) } }
    }

    func confirmPendingDelete() {
        let what = pendingDelete
        pendingDelete = nil
        switch what {
        case .message(let m): Task { await delete(m) }
        case .thread(let t): Task { await deleteThread(t) }
        case nil: break
        }
    }

    func delete(_ message: MessageHeader) async {
        // To Trash, unless it already is there (or there is no Trash): that
        // one cannot be taken back.
        let trash = (try? engine.mailboxForRole(accountId: message.accountId, role: .trash)) ?? nil
        forgetLocally(message)
        do {
            try await engine.deleteMessage(
                accountId: message.accountId, mailbox: message.mailbox, uid: message.uid)
            leaving[message.key] = nil
            tellNear(folders: [message.mailbox, trash], of: message.accountId)
            if let trash, trash != message.mailbox, !message.messageId.isEmpty {
                recordUndo(String(localized: "Удаление"),
                           .moved(account: message.accountId, from: message.mailbox, to: trash, messageID: message.messageId))
            }
        } catch {
            report(error)
            leaving[message.key] = nil
            tellNear(message, gone: false)
            cacheTick += 1
            await refreshSelectedMailbox()
        }
        refreshMailboxCounts()
    }

    func archive(_ message: MessageHeader) async {
        if awaitedLetter(message)?.back != nil, isSent(message) {
            leave([message])
            stopWaiting([message])
            return
        }
        guard let destination = (try? engine.mailboxForRole(accountId: message.accountId, role: .archive)) ?? nil else { return }
        forgetLocally(message)
        do {
            try await engine.moveMessage(
                accountId: message.accountId, mailbox: message.mailbox,
                uid: message.uid, destination: destination)
            leaving[message.key] = nil
            tellNear(folders: [message.mailbox, destination], of: message.accountId)
            if !message.messageId.isEmpty {
                recordUndo(String(localized: "Архивирование"),
                           .moved(account: message.accountId, from: message.mailbox, to: destination, messageID: message.messageId))
            }
        } catch {
            report(error)
            leaving[message.key] = nil
            tellNear(message, gone: false)
            cacheTick += 1
            await refreshSelectedMailbox()
        }
        refreshMailboxCounts()
    }

    func move(_ message: MessageHeader, to destination: String, undoTitle: String? = nil) async {
        forgetLocally(message)
        do {
            try await engine.moveMessage(
                accountId: message.accountId, mailbox: message.mailbox,
                uid: message.uid, destination: destination)
            leaving[message.key] = nil
            tellNear(folders: [message.mailbox, destination], of: message.accountId)
            if !message.messageId.isEmpty {
                recordUndo(undoTitle ?? String(localized: "Перемещение"),
                           .moved(account: message.accountId, from: message.mailbox, to: destination, messageID: message.messageId))
            }
        } catch {
            report(error)
            leaving[message.key] = nil
            tellNear(message, gone: false)
            cacheTick += 1
            await refreshSelectedMailbox()
        }
        refreshMailboxCounts()
    }

    /// A folder letters can be moved to: what it is called in each letter's own mailbox. In a list over
    /// every mailbox ("All Trash") the letters are not the open mailbox's, and one mailbox's Inbox is
    /// "Inbox" where another's is "Posteingang".
    struct MoveTarget: Identifiable {
        let id: String
        let title: String
        /// Mailbox id → the folder's name there.
        let folder: [String: String]
    }

    /// Letters of one mailbox go to any of its folders; of several, to the folders each of them has by role.
    func moveTargets(for letters: [MessageHeader]) -> [MoveTarget] {
        let ids = Set(letters.map(\.accountId))
        guard let first = letters.first else { return [] }
        let from = Set(letters.map(\.mailbox))
        if ids.count == 1 {
            return folders(of: first.accountId).filter { from != [$0.name] }
                .map { MoveTarget(id: $0.name, title: $0.displayName, folder: [first.accountId: $0.name]) }
        }
        let boxes = Dictionary(uniqueKeysWithValues: ids.map { ($0, folders(of: $0)) })
        let roles: [MailboxRole] = [.inbox, .archive, .junk, .trash]
        return roles.compactMap { role in
            let found = boxes.compactMapValues { $0.first { $0.role == role } }
            guard found.count == ids.count, let title = found[first.accountId]?.displayName else { return nil }
            if letters.allSatisfy({ found[$0.accountId]?.name == $0.mailbox }) { return nil }
            return MoveTarget(id: "\(role)", title: title, folder: found.mapValues(\.name))
        }
    }

    func move(_ letters: [MessageHeader], to target: MoveTarget) async {
        vanish(letters.filter { m in target.folder[m.accountId].map { $0 != m.mailbox } ?? false })
        await undoGroup(String(localized: "Перемещение")) {
            for m in letters {
                guard let box = target.folder[m.accountId], box != m.mailbox else { continue }
                await move(m, to: box)
            }
        }
    }

    /// Whether a letter's own mailbox has such a folder.
    func has(_ role: MailboxRole, for message: MessageHeader?) -> Bool {
        guard let id = message?.accountId else { return false }
        let key = "\(role)|\(id)"
        if let known = hasRole[key] { return known }
        let has = ((try? engine.mailboxForRole(accountId: id, role: role)) ?? nil) != nil
        hasRole[key] = has
        return has
    }
    /// The swipes of every row ask for it: not read from the database for each of them. Forgotten when the folders,
    /// or the letters kept here, are read anew.
    @ObservationIgnored private var hasRole: [String: Bool] = [:]

    func markJunk(_ message: MessageHeader) async {
        guard let destination = (try? engine.mailboxForRole(accountId: message.accountId, role: .junk)) ?? nil else { return }
        await move(message, to: destination, undoTitle: String(localized: "Перемещение в спам"))
    }

    /// Whether this account has somewhere to archive to at all.
    var archiveMailbox: String? {
        guard let accountID = selectedAccountID else { return nil }
        return try? engine.mailboxForRole(accountId: accountID, role: .archive)
    }

    /// Take the row off screen before the server has answered. The engine only
    /// forgets it locally once the move succeeded, so a failure is repaired by
    /// the refresh in the catch above.
    // MARK: Devices near (`InstantLink`)

    private func tellNear(_ m: MessageHeader, seen: Bool? = nil, flagged: Bool? = nil, gone: Bool? = nil) {
        guard let address = allAccounts.first(where: { $0.id == m.accountId })?.email else { return }
        InstantLink.shared.say(.letter(.init(account: address, mailbox: m.mailbox, uid: m.uid, messageID: m.messageId, seen: seen, flagged: flagged, gone: gone)))
    }

    /// The server has it now: the others read these folders again.
    func tellNear(folders: [String?], of account: String) {
        guard let address = allAccounts.first(where: { $0.id == account })?.email else { return }
        InstantLink.shared.say(.folders(address, Array(Set(folders.compactMap { $0 }))))
    }

    /// Read, flagged or put away on a device near: the same here, on the screen only. The server is told there.
    func came(_ l: InstantLink.Letter, _ account: String) {
        let there = (messages + threads.flatMap(\.messages)).first {
            $0.accountId == account && $0.mailbox == l.mailbox && (l.messageID.isEmpty ? $0.uid == l.uid : $0.messageId == l.messageID)
        }
        if l.gone == false { came(back: l, account); reloadMessages(); return }
        guard let there else { return }
        if l.gone == true { Motion.run(Motion.snappy) { forgetLocallyNow(there) } } else {
            Motion.run(Motion.smooth) { patchLocal(there) { if let s = l.seen { $0.seen = s }; if let f = l.flagged { $0.flagged = f } } }
        }
    }

    func came(folders: [String], of account: String) async {
        for f in folders { try? await syncFolder(account, f) }
        // What the server has heard of over there is in the cache now as it is.
        for f in folders { leaving = leaving.filter { !$0.key.hasPrefix("\(account)|\(f)|") } }
        reloadMessagesFromCache()
    }

    /// It did not go after all. It is not in the list, so it is told by its place.
    private func came(back l: InstantLink.Letter, _ account: String) {
        leaving = leaving.filter { $0.key != "\(account)|\(l.mailbox)|\(l.uid)" }
    }

    private func forgetLocally(_ message: MessageHeader) {
        // Gone from the screen already, together with others.
        guard !isLeaving(message) else { return }
        Haptics.play(.weighty)
        tellNear(message, gone: true)
        Motion.run(Motion.snappy) { forgetLocallyNow(message) }
    }

    private func forgetLocallyNow(_ message: MessageHeader) {
        func same(_ m: MessageHeader) -> Bool {
            m.uid == message.uid && m.mailbox == message.mailbox && m.accountId == message.accountId
        }
        // "Delete or Move Message Action": show the letter below it in the list
        // (the one above when it was the last), or go back to the list.
        // Looked up in the list as it is drawn — conversations included: with
        // conversations on, `messages` is empty and the letter used to close.
        var next: MessageHeader?
        let wasOpen = selectedMessage.map(same) ?? false
        if wasOpen, Prefs.showsNextAfterRemoval {
            next = neighbour(of: message, by: 1) ?? neighbour(of: message, by: -1)
        }
        // Straight to the next letter, without closing the open one first: a
        // close and an open in the same moment could leave the screen on the list.
        if wasOpen { selectedMessage = next }
        messages.removeAll(where: same)
        leaving[message.key] = .now
        threads = staying(threads)
        cacheTick += 1
        cachedCount = cachedCount > 0 ? cachedCount - 1 : 0
    }

    func refreshMailboxCounts() {
        MailWidgetShare.changed(self)
        guard let accountID = selectedAccountID else { return }
        mailboxes = (try? engine.cachedMailboxes(accountId: accountID)) ?? mailboxes
        flaggedTotal = shownAccounts.reduce(0) { $0 + Int((try? engine.cachedFlaggedCount(accountId: $1.id)) ?? 0) }
    }

    // MARK: - Writing

    /// The mailbox new letters go out from when they answer nothing (chosen in "Mailboxes"). Nil: the
    /// mailbox being looked at, as before.
    var defaultSendAccountID: String? {
        get {
            let id = UserDefaults.standard.string(forKey: "defaultSendAccount")
            return accounts.contains { $0.id == id } ? id : nil
        }
        set { UserDefaults.standard.set(newValue, forKey: "defaultSendAccount") }
    }

    func compose() {
        composeAccountID = defaultSendAccountID
        composing = ComposeRequest(message: withSignature(OutgoingMessage(
            to: [], cc: [], bcc: [], subject: "", bodyText: "",
            attachments: [], inReplyTo: "", references: "", quotePlain: "", quotedHtml: "", linkCardsHtml: "")))
    }

    /// A new message to the given addresses (from a contact card).
    func compose(to addresses: [String]) {
        composeAccountID = defaultSendAccountID
        composing = ComposeRequest(message: withSignature(withRule(OutgoingMessage(
            to: addresses, cc: [], bcc: [], subject: "", bodyText: "",
            attachments: [], inReplyTo: "", references: "", quotePlain: "", quotedHtml: "", linkCardsHtml: ""))))
    }

    /// A `mailto:` link — from another app, from Safari, from a letter — opens a
    /// new message with what the link says already in it.
    func composeMailto(_ url: URL) {
        guard url.scheme?.lowercased() == "mailto",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        func addresses(_ text: String) -> [String] {
            text.split(whereSeparator: { ",;".contains($0) })
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.contains("@") }
        }
        func value(_ name: String) -> String {
            parts.queryItems?.first { $0.name.lowercased() == name }?.value ?? ""
        }
        composeAccountID = defaultSendAccountID
        composing = ComposeRequest(message: withSignature(withRule(OutgoingMessage(
            to: addresses(parts.path) + addresses(value("to")),
            cc: addresses(value("cc")), bcc: addresses(value("bcc")),
            subject: value("subject"), bodyText: value("body"),
            attachments: [], inReplyTo: "", references: "", quotePlain: "", quotedHtml: "", linkCardsHtml: ""))))
    }

    /// A new letter with what another app shared, over the signature.
    func letter(sharing words: String, subject: String, attachments: [OutgoingAttachment]) -> ComposeRequest {
        let account = defaultSendAccountID
        let signature = AccountSignatures.effective(account, answering: false)
        let body = [words, signature.isEmpty ? "" : "\n\n" + signature].joined()
        return ComposeRequest(message: OutgoingMessage(to: [], cc: [], bcc: [], subject: subject, bodyText: body, attachments: attachments,
                                                       inReplyTo: "", references: "", quotePlain: "", quotedHtml: "", linkCardsHtml: ""),
                              restored: true, accountID: account)
    }

    /// The signature of the mailbox, under the cursor's start — two blank
    /// lines first, as Apple Mail leaves them. Into an empty body, or between the answer and the
    /// letter it answers.
    func withSignature(_ draft: OutgoingMessage) -> OutgoingMessage {
        var out = draft
        let signature = AccountSignatures.effective(composeAccountID ?? selectedAccountID, answering: !out.inReplyTo.isEmpty)
        guard !signature.isEmpty else { return out }
        let parts = ComposeQuote.split(out.bodyText, quote: out.quotePlain)
        if parts.typed.isEmpty { out.bodyText = ComposeQuote.join("\n\n" + signature, quote: parts.quote) }
        return out
    }

    /// "Always for" these recipients another address was chosen: the letter starts from it.
    private func withRule(_ draft: OutgoingMessage) -> OutgoingMessage {
        guard let rule = SenderRules.match(draft.to)?.choice, accounts.contains(where: { $0.id == rule.accountID }) else { return draft }
        var out = draft
        composeAccountID = rule.accountID
        (out.from, out.fromName, out.fromOnce) = (rule.address, rule.name, rule.once)
        return out
    }

    /// Reply, Reply All and Forward all come back from the core already filled
    /// in — quoting and threading headers are the same on every platform.
    func compose(_ mode: ReplyMode, to message: MessageHeader) async {
        do {
            composeAccountID = message.accountId
            composing = ComposeRequest(message: withSignature(withRule(try await engine.replyDraft(
                accountId: message.accountId, mailbox: message.mailbox,
                uid: message.uid, mode: mode))), original: message)
        } catch { report(error) }
    }

    /// Hand a message over. With "Undo Send" on, it waits out its delay first and
    /// the composer is already gone — so this answers "accepted" at once.
    func send(_ message: OutgoingMessage, wait answer: AnswerWait? = nil) async -> Bool {
        guard let accountID = composeAccountID ?? selectedAccountID else { return false }
        let out = named(withOwnBcc(message, accountID: accountID), for: answer, accountID: accountID)
        let letter = Outbox.Letter(out, accountID: accountID, wait: answer)
        Outbox.keep(letter)
        let delay = Prefs.undoSendSeconds
        guard delay > 0 else {
            // Refused, it is still in the composer, so nothing has to be kept.
            let sent = await deliver(letter)
            if !sent { Outbox.drop(letter.id) }
            return sent
        }
        wait(with: letter, seconds: delay)
        return true
    }

    /// A letter whose answer is waited for gets its name before it goes, or nobody would know the answer.
    func named(_ message: OutgoingMessage, for wait: AnswerWait?, accountID: String) -> OutgoingMessage {
        guard wait != nil, message.messageId.isEmpty else { return message }
        var out = message
        out.messageId = newMessageId(email: message.from.isEmpty ? allAccounts.first { $0.id == accountID }?.email ?? "" : message.from)
        return out
    }

    /// "Always Bcc Myself".
    func withOwnBcc(_ message: OutgoingMessage, accountID: String) -> OutgoingMessage {
        var out = message
        if Prefs.alwaysBccMyself, let me = accounts.first(where: { $0.id == accountID })?.email,
           ![out.to, out.cc, out.bcc].contains(where: { $0.contains { $0.caseInsensitiveCompare(me) == .orderedSame } }) {
            out.bcc.append(me)
        }
        return out
    }

    /// Lets the letter wait out "Undo Send".
    private func wait(with letter: Outbox.Letter, seconds: Int) {
        // One still waiting goes now: a second letter used to push it out, and it was never sent.
        sendWaiting()
        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.pendingSend?.letter.id == letter.id else { return }
            self.sendWaiting()
        }
        pendingSend = PendingSend(letter: letter, deadline: Date().addingTimeInterval(Double(seconds)), task: task)
    }

    /// The waiting letter goes out at once: its time is up, another one comes, or the app leaves the
    /// screen, where iOS would stop the clock and the letter with it.
    func sendWaiting() {
        guard let pending = pendingSend else { return }
        pending.task.cancel()
        pendingSend = nil
        Task { if !(await deliver(pending.letter)) { setAside(pending.letter) } }
    }

    /// Speaks to the server, with the letter on the disk until it is taken.
    func deliver(_ letter: Outbox.Letter) async -> Bool {
        var letter = letter
        letter.sending = true
        Outbox.keep(letter)
        #if os(iOS)
        let time = BackgroundTime("send")
        defer { time.end() }
        #endif
        guard await sendNow(letter.message, accountID: letter.accountID) else {
            // The server said no, or could not be reached: that much is known.
            letter.sending = false
            letter.failed = true
            Outbox.keep(letter)
            return false
        }
        Outbox.drop(letter.id)
        beginWaiting(letter, sent: .now)
        settled(answering: letter.message.inReplyTo)
        return true
    }

    /// A letter that did not go out, back in the person's hands.
    func setAside(_ letter: Outbox.Letter) {
        let request = ComposeRequest(message: letter.message, restored: true, accountID: letter.accountID, outboxID: letter.id, wait: letter.wait)
        #if os(iOS)
        minimized.append(request)
        #else
        guard composing == nil else { return }   // stays on the disk and comes back at the next start
        reopen(request)
        #endif
    }

    /// Opens a letter that was set aside; from here on it is the composer's.
    func reopen(_ request: ComposeRequest) {
        minimized.removeAll { $0.id == request.id }
        Outbox.drop(request.outboxID)
        var back = request
        back.restored = true
        back.outboxID = nil
        if let account = request.accountID { composeAccountID = account }
        composing = back
    }

    func throwAway(_ request: ComposeRequest) {
        minimized.removeAll { $0.id == request.id }
        Outbox.drop(request.outboxID)
    }

    /// Letters the app was closed over: one that was waiting goes out now, one the server was being
    /// told about, or had refused, is given back.
    private func recoverOutbox() {
        guard !outboxRecovered else { return }
        outboxRecovered = true
        loadScheduled()
        Task { await sendDue() }
        for letter in Outbox.left() where pendingSend?.letter.id != letter.id && !letter.waitsForItsTime
            && !sendingLater.contains(letter.id) && !minimized.contains(where: { $0.outboxID == letter.id }) {
            guard allAccounts.contains(where: { $0.id == letter.accountID }) else { continue }
            DebugLog.write("outbox: found a letter, sending \(letter.sending), failed \(letter.failed)")
            if !letter.sending, !letter.failed, letter.date.timeIntervalSinceNow > -86_400 {
                wait(with: letter, seconds: max(Prefs.undoSendSeconds, 5))
            } else {
                setAside(letter)
                if letter.sending {
                    report(message: String(localized: "Приложение закрылось, пока отправлялось письмо «\(letter.subject)». Дошло ли оно, неизвестно. Оно сохранено: проверьте и при необходимости отправьте ещё раз."))
                }
            }
        }
    }

    /// "Undo Send": the message comes back into the composer, unsent.
    func undoSend() {
        guard let pending = pendingSend else { return }
        Haptics.play(.tap)
        pending.task.cancel()
        pendingSend = nil
        Outbox.drop(pending.letter.id)
        composeAccountID = pending.letter.accountID
        composing = ComposeRequest(message: pending.letter.message, wait: pending.letter.wait)
    }

    /// What a reply may carry over from the message it answers.
    func originalAttachments(of message: MessageHeader) async -> [OutgoingAttachment] {
        guard let body = await body(for: message) else { return [] }
        var out: [OutgoingAttachment] = []
        for item in body.attachments {
            if let data = try? await engine.attachmentData(
                accountId: message.accountId, mailbox: message.mailbox, uid: message.uid, index: item.index) {
                out.append(OutgoingAttachment(filename: item.filename, mimeType: item.mimeType, data: data))
            }
        }
        return out
    }

    private func sendNow(_ message: OutgoingMessage, accountID: String) async -> Bool {
        let result = await sendNowQuietly(message, accountID: accountID)
        Haptics.play(result ? .success : .failure)
        if result, Prefs.sentSound { SoundPreview.sent() }
        return result
    }

    private func sendNowQuietly(_ message: OutgoingMessage, accountID: String) async -> Bool {
        var message = message
        // The sites linked to in an encrypted letter are not asked about it.
        if Prefs.addLinkPreviews, !message.encrypt, message.linkCardsHtml.isEmpty {
            message.linkCardsHtml = await LinkPreviews.cards(for: message.bodyText)
        }
        do {
            try await engine.send(accountId: accountID, message: Smime.sealed(message, account: accountID, engine: engine))
            Task { await showSent(accountID) }
            return true
        } catch let problem as Smime.SendProblem {
            report(message: problem.localizedDescription)
            return false
        } catch {
            report(message: senderRefusal(error, message.from) ?? self.message(for: error))
            return false
        }
    }

    /// A letter from an alias the server does not let this mailbox send from: said so, not as "unexpected".
    private func senderRefusal(_ error: Error, _ from: String) -> String? {
        guard !from.isEmpty, !allAccounts.contains(where: { $0.email.caseInsensitiveCompare(from) == .orderedSame }),
              case .Protocol(let why)? = error as? MailError else { return nil }
        let signs = ["forbiddenfrom", "forbiddenmailfrom", "sender", "sendas", "send as", "on behalf of", "not owned"]
        guard signs.contains(where: why.lowercased().contains) else { return nil }
        return String(localized: "Сервер не разрешает этому ящику отправлять с адреса \(from). (\(why))")
    }

    /// The copy just filed in Sent, read at once: it belongs in the Sent list and in the conversation.
    func showSent(_ accountID: String) async {
        func sent() -> String? { (try? engine.cachedMailboxes(accountId: accountID))?.first { $0.role == .sent }?.name }
        if sent() == nil { _ = try? await engine.syncMailboxes(accountId: accountID) }
        guard let name = sent() else { return }
        _ = try? await engine.syncMessages(accountId: accountID, mailbox: name, window: 200)
        tellNear(folders: [name], of: accountID)
        reloadMessagesFromCache()
    }

    /// The answer to an invitation, mailed to its organiser as calendar
    /// programs expect it: a short text and the iTIP reply as `text/calendar`.
    /// Sent from the mailbox that was invited (the first one when none matches).
    func sendInvitationReply(from me: String, to organizer: String, title: String, answer: CalEvent.Reply, ics: String,
                             comment: String = "", proposed: (start: Date, end: Date)? = nil) async -> Bool {
        guard let account = allAccounts.first(where: { $0.email.caseInsensitiveCompare(me) == .orderedSame }) ?? allAccounts.first else { return false }
        let who = account.displayName.isEmpty ? account.email : account.displayName
        // The words calendar programs use, in English, so every one of them files it.
        var (prefix, line): (String, String) = switch answer {
        case .accepted: ("Accepted", "\(who) has accepted this invitation.")
        case .tentative: ("Tentative", "\(who) has tentatively accepted this invitation.")
        default: ("Declined", "\(who) has declined this invitation.")
        }
        if let proposed {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_GB")
            f.dateFormat = "EEEE d MMMM yyyy HH:mm zzz"
            (prefix, line) = ("New Time Proposed", "\(who) has proposed a new time: \(f.string(from: proposed.start)) – \(f.string(from: proposed.end)).")
        }
        if !comment.isEmpty { line += "\n\n" + comment }
        let message = OutgoingMessage(
            to: [organizer], cc: [], bcc: [], subject: "\(prefix): \(title)", bodyText: line,
            attachments: [OutgoingAttachment(filename: "reply.ics", mimeType: "text/calendar; method=\(proposed == nil ? "REPLY" : "COUNTER"); charset=utf-8", data: Data(ics.utf8))],
            inReplyTo: "", references: "", quotePlain: "", quotedHtml: "", linkCardsHtml: "")
        do {
            try await engine.send(accountId: account.id, message: message)
            return true
        } catch {
            return false
        }
    }

    /// Mails an event to the people asked to it, as a letter with the .ics calendars open. From the mailbox
    /// whose calendar holds the event, else the first one. It waits out "Undo Send" like any letter.
    /// False when there is no mailbox to send from.
    func sendInvitation(to d: EventDraft, guests: [ContactSuggestions.Item]) async -> Bool {
        let own = CalendarStore.parts(of: d.calendarID)?.account
        guard let account = allAccounts.first(where: { $0.id == own }) ?? allAccounts.first else { return false }
        let name = account.displayName.isEmpty ? account.email : account.displayName
        let ics = IcsTransfer.invitation(d, from: (name, account.email), to: guests.map { ($0.name, $0.address) })
        let f = DateIntervalFormatter()
        f.dateStyle = .full
        f.timeStyle = d.allDay ? .none : .short
        let lines = [d.title, f.string(from: d.start, to: d.end), d.location].filter { !$0.isEmpty }
        let message = OutgoingMessage(
            to: guests.map(\.address), cc: [], bcc: [], subject: String(localized: "Приглашение: \(d.title)"), bodyText: lines.joined(separator: "\n"),
            attachments: [OutgoingAttachment(filename: "invite.ics", mimeType: "text/calendar; method=REQUEST; charset=utf-8", data: Data(ics.utf8))],
            inReplyTo: "", references: "", quotePlain: "", quotedHtml: "", linkCardsHtml: "")
        let letter = Outbox.Letter(message, accountID: account.id)
        Outbox.keep(letter)
        wait(with: letter, seconds: Prefs.undoSendSeconds)
        return true
    }

    /// Returns the folder the draft landed in, or nil when it did not.
    func saveDraft(_ message: OutgoingMessage) async -> String? {
        guard let accountID = selectedAccountID else { return nil }
        do {
            return try await engine.saveDraft(accountId: accountID, message: Smime.sealed(message, account: accountID, engine: engine, draft: true))
        } catch let problem as Smime.SendProblem {
            report(message: problem.localizedDescription)
            return nil
        } catch {
            report(error)
            return nil
        }
    }

    // MARK: - Live updates

    /// Park on what the list shows with IMAP IDLE and refresh when the server says
    /// something changed: the open folder, or each mailbox's folder of a gathered list
    /// ("All Inboxes" watches every Inbox). A new list replaces the watchers.
    private func startWatching() {
        stopWatching()
        let key = listIdentity
        for (accountID, mailbox) in watchedFolders() {
            watchers.append(Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    let changed = await self.waitForChanges(accountID: accountID, mailbox: mailbox)
                    // The list may have changed under us while we were parked;
                    // acting on it then would refresh the wrong list.
                    guard !Task.isCancelled, self.listIdentity == key else { return }
                    if changed {
                        if self.scope == .folder {
                            await self.refreshSelectedMailbox()
                        } else {
                            try? await self.syncFolder(accountID, mailbox)
                            guard self.listIdentity == key else { return }
                            self.reloadMessagesFromCache()
                        }
                        await MailInvitations.scanRecent(store: self)
                        #if os(macOS)
                        await MacBell.changed(accountID, self)
                        #endif
                    } else {
                        // Timeout, or a server with no IDLE: back off rather than
                        // spin on a connection that is not going to tell us things.
                        try? await Task.sleep(for: .seconds(30))
                    }
                }
            })
        }
    }

    /// The window waits on one of its folders.
    func isWatched(_ accountID: String) -> Bool { !watchers.isEmpty && watchedFolders().contains { $0.0 == accountID } }

    /// The folders behind the list on screen, by account.
    private func watchedFolders() -> [(String, String)] {
        if scope == .folder {
            guard let accountID = selectedAccountID, let mailbox = selectedMailbox else { return [] }
            return [(accountID, mailbox)]
        }
        let ruleRole: MailboxRole? = [.unread, .toOrCc, .today, .attachments, .vip, .needsAnswer].contains(scope) ? .inbox : nil
        guard let role = scope.role ?? ruleRole else { return [] }
        return accounts.compactMap { account in
            ((try? engine.mailboxForRole(accountId: account.id, role: role)) ?? nil).map { (account.id, $0) }
        }
    }

    /// The app came to the front: what the list shows is read again, quietly (as Apple
    /// Mail does), so mail that came meanwhile is there without a pull to refresh.
    func refreshOnReturn() async {
        if scope != .folder { await syncScope(); refreshMailboxCounts(); return }
        guard let accountID = selectedAccountID, let mailbox = selectedMailbox else { return }
        try? await syncFolder(accountID, mailbox)
        reloadMessagesFromCache()
    }

    private func waitForChanges(accountID: String, mailbox: String) async -> Bool {
        do {
            return try await engine.watchMailbox(
                accountId: accountID, mailbox: mailbox, timeoutSecs: 300)
        } catch {
            // Errors here are not the user's problem — a dropped IDLE is a
            // normal event. Wait before trying again so a server that refuses
            // IDLE outright does not become a reconnect loop.
            try? await Task.sleep(for: .seconds(60))
            return false
        }
    }

    func stopWatching() {
        watchers.forEach { $0.cancel() }
        watchers = []
    }

    // MARK: - Errors

    var currentAccount: AccountConfig? {
        accounts.first { $0.id == selectedAccountID }
    }

    /// The mailbox a message being written goes out from.
    var composingAccount: AccountConfig? {
        accounts.first { $0.id == (composeAccountID ?? selectedAccountID) }
    }

    func dismissError() { lastError = nil }

    func report(message text: String) { Haptics.play(.failure); lastError = text }

    private func report(_ error: Error) {
        // Asked for a mailbox that was removed meanwhile: nothing the person has to know.
        if case .NotFound(let what)? = error as? MailError, what.hasPrefix("account "),
           !allAccounts.contains(where: { what.hasSuffix($0.id) }) {
            DebugLog.write("a removed mailbox was asked for")
            return
        }
        lastError = message(for: error)
    }

    /// The core's errors are already sorted by what the user can do about
    /// them, so this is the only place that turns them into sentences.
    func message(for error: Error) -> String { Self.text(for: error) }

    /// The same words without the store: Siri says them too.
    nonisolated static func text(for error: Error) -> String {
        guard let mailError = error as? MailError else { return error.localizedDescription }
        switch mailError {
        case .Network(let message):
            return String(localized: "Нет связи с сервером: \(message)")
        case .Auth(let message):
            return String(localized: "Сервер не принял логин или пароль. Многие сервисы требуют пароль приложения, а не пароль от аккаунта. (\(message))")
        case .Protocol(let message):
            return String(localized: "Сервер ответил неожиданно: \(message)")
        case .Storage(let message):
            return String(localized: "Локальная база: \(message)")
        case .Locked:
            return String(localized: "Пароль от ящика не найден в связке ключей — добавьте аккаунт заново.")
        case .NotFound(let what):
            return String(localized: "Не найдено: \(what)")
        }
    }
}

/// The order the person put the mailboxes in (the Mailboxes screen, "Edit"):
/// kept as a list of ids; a mailbox that is not in it yet goes to the end.
enum AccountOrder {
    private static let key = "accountOrder"

    static func apply(to accounts: [AccountConfig]) -> [AccountConfig] {
        let saved = UserDefaults.standard.stringArray(forKey: key) ?? []
        guard !saved.isEmpty else { return accounts }
        func rank(_ a: AccountConfig) -> Int { saved.firstIndex(of: a.id) ?? Int.max }
        // Stable: those with no place keep the order they came in.
        return accounts.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    static func save(_ ids: [String]) { UserDefaults.standard.set(ids, forKey: key) }
}

extension MailStore {
    /// One mailbox a step up (`-1`) or down (`1`), everywhere that lists them.
    func moveAccount(_ id: String, by step: Int) {
        var all = allAccounts
        guard let i = all.firstIndex(where: { $0.id == id }), all.indices.contains(i + step) else { return }
        all.swapAt(i, i + step)
        AccountOrder.save(all.map(\.id))
        allAccounts = all
        accounts = all.filter(\.useMail)
    }

    /// The mailboxes in exactly this order (from the Mac sidebar, which also holds "Избранное" among them).
    func setAccountOrder(_ ids: [String]) {
        // While a Focus hides some, their places are not known here.
        guard !focusHidesMailboxes else { return }
        AccountOrder.save(ids)
        allAccounts = AccountOrder.apply(to: allAccounts)
        accounts = allAccounts.filter(\.useMail)
    }

    /// A dragged mailbox dropped on another: it takes that one's place.
    func moveAccount(_ id: String, before target: String) {
        var all = allAccounts
        guard id != target, let from = all.firstIndex(where: { $0.id == id }),
              let to = all.firstIndex(where: { $0.id == target }) else { return }
        let moved = all.remove(at: from)
        all.insert(moved, at: from < to ? to : to)
        AccountOrder.save(all.map(\.id))
        allAccounts = all
        accounts = all.filter(\.useMail)
    }

    /// Move mailboxes up or down in the list (and everywhere that lists them).
    func moveAccounts(from: IndexSet, to: Int) {
        guard !focusHidesMailboxes else { return }
        var list = accounts
        list.move(fromOffsets: from, toOffset: to)
        AccountOrder.save(list.map(\.id))
        accounts = list
        allAccounts = AccountOrder.apply(to: allAccounts)
    }
}

/// The one engine of the app. It lives outside the store so that things which
/// cannot reach the main actor (the properties Siri reads off a message) read
/// the same cache as the screens do.
enum SharedEngine {
    /// Where the app keeps its mail; a run by the UI tests has a folder of its own, empty at every start.
    static let folder: URL = {
        #if DEBUG && targetEnvironment(simulator)
        if UITest.server != nil {
            let own = FileManager.default.temporaryDirectory.appendingPathComponent("uitest", isDirectory: true)
            if ProcessInfo.processInfo.environment["GM_UITEST_KEEP_MAIL"] == nil { try? FileManager.default.removeItem(at: own) }
            return own
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("gryonixMail", isDirectory: true)
    }()

    static let instance: MailEngine = {
        let support = folder
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let db = support.appendingPathComponent("mail.sqlite").path
        do {
            return try MailEngine(dbPath: db)
        } catch {
            // A database we cannot open is not something the UI can recover
            // from, and continuing would silently lose the user's accounts.
            fatalError("не открылась локальная база: \(error)")
        }
    }()
}
