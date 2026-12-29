import Foundation

/// Connect a mailbox and everything comes in: every folder, all the way back,
/// and a line of text for each message so the list is not a column of subjects.
/// It runs behind whatever the person is doing — the folder they are looking at
/// was already brought up to date first — and starts again from where the cache
/// stands, so a second run costs little.
extension MailStore {
    /// How far back one folder is followed. Ten thousand letters is a lot of
    /// mail; a folder bigger than that keeps loading as it is scrolled.
    private static let fullSyncPages = 50
    private static let page: UInt32 = 200
    /// Letters bigger than this are not downloaded just to write a preview.
    private static let previewSizeLimit: UInt32 = 400_000
    private static let previewsPerFolder = 150

    func fullSync() async {
        guard !backgroundSyncing, !accounts.isEmpty else { return }
        backgroundSyncing = true
        defer { backgroundSyncing = false }

        for account in accounts {
            guard engine.isUnlocked(accountId: account.id),
                  let folders = try? await askFolders(account.id) else { continue }
            // Mail people read first goes first.
            func rank(_ r: MailboxRole) -> Int {
                switch r { case .inbox: 0; case .sent: 1; case .drafts: 2; case .archive: 3; case .other: 4; case .junk: 5; case .trash: 6 }
            }
            for folder in folders.sorted(by: { rank($0.role) < rank($1.role) }) {
                if Task.isCancelled { return }
                _ = try? await engine.syncMessages(accountId: account.id, mailbox: folder.name, window: Self.page)
                for _ in 0..<Self.fullSyncPages {
                    let got = (try? await engine.loadOlderMessages(
                        accountId: account.id, mailbox: folder.name, count: Self.page)) ?? 0
                    if got == 0 { break }
                }
                refreshShown(account.id, folder.name, folder.role)
                await fillPreviews(accountID: account.id, mailbox: folder.name, role: folder.role)
                refreshShown(account.id, folder.name, folder.role)
            }
            // Which letters carry something: some at a time, the screen "Files" asks for the rest.
            _ = try? await engine.lookForFiles(accountId: account.id, count: 500)
        }
        await refreshMailboxCountsInBackground()
    }

    /// The first lines of the newest letters that have none yet. Reading a body
    /// stores its preview, so this is only "open the letter, quietly".
    private func fillPreviews(accountID: String, mailbox: String, role: MailboxRole) async {
        let engine = engine
        let limit = UInt32(Self.previewsPerFolder)
        // Unpacking the newest letters of a folder is not work for the main thread.
        let rows = await Task.detached(priority: .utility) {
            (try? engine.cachedMessages(accountId: accountID, mailbox: mailbox, limit: limit, offset: 0, sort: .dateNewest)) ?? []
        }.value
        var done = 0
        for message in rows where message.preview.isEmpty && message.size < Self.previewSizeLimit {
            if Task.isCancelled { return }
            _ = try? await engine.messageBody(accountId: accountID, mailbox: mailbox, uid: message.uid)
            done += 1
            if done % 15 == 0 { refreshShown(accountID, mailbox, role) }
        }
    }

    /// Repaint the list if it is the folder that just changed.
    /// A folder changed: the list on screen is read again only if that folder is part of it, and then
    /// once for a run of them (`scheduleListReload`).
    private func refreshShown(_ accountID: String, _ mailbox: String, _ role: MailboxRole) {
        let relevant: Bool
        if scope == .folder {
            relevant = selectedAccountID == accountID && selectedMailbox == mailbox
        } else if let wanted = scope.role {
            relevant = role == wanted
        } else {
            relevant = role != .trash && role != .junk
        }
        if relevant { scheduleListReload() }
    }
}
