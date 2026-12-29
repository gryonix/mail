import Foundation

/// Whole calendars of iCloud, or of another account, onto "On My Devices": each becomes a calendar of the app's own with
/// its name, its colour and all its events. The originals stay as they are.
@MainActor
enum CalendarMove {
    struct Source: Identifiable {
        /// The id the calendar has in the app.
        let id: String
        let title: String, account: String
        let rgb: [Double]
    }

    /// The calendars of the accounts in the app. Exchange gives no whole calendars, and a subscription has its file.
    static func fromAccounts() -> [Source] {
        return CalendarStore.shared.sources.flatMap { s in
            s.calendars.compactMap { c in
                guard let p = CalendarStore.parts(of: c.id), p.account != "local", p.account != "subs",
                      !CalendarStore.isExchange(account: p.account, calendar: p.calendar) else { return nil }
                return Source(id: c.id, title: c.title, account: s.title, rgb: c.rgb)
            }
        }
    }

    /// What makes its copy the same one on every device.
    static func mark(_ s: Source) -> [String] {
        let p = CalendarStore.parts(of: s.id), address = p.flatMap { p in MailStore.shared.allAccounts.first { $0.id == p.account }?.email.lowercased() }
        return ["copy", address ?? s.account, address == nil ? s.title : p?.calendar ?? s.title]
    }

    /// All of a calendar of an account into one that lies on a server: event by event, and what is there stays.
    private static func carry(account: String, calendar: String, to target: String, from: Int64, until: Int64) async throws -> IcsTransfer.Outcome {
        guard let t = CalendarStore.parts(of: target) else { return .init(failed: 1) }
        let engine = MailStore.shared.engine
        _ = try await engine.calendarSyncEvents(accountId: t.account, calendarIds: [t.calendar], fromUnix: from, toUnix: until)
        let (ics, there) = try await Task.detached(priority: .userInitiated) {
            (try engine.calendarExport(accountId: account, calendarId: calendar),
             Set(try engine.calendarCachedEvents(accountId: t.account, calendarIds: [t.calendar], fromUnix: from, toUnix: until).map(\.uid)))
        }.value
        return await IcsTransfer.importText(ics, calendarID: target, listKey: nil, only: .events, skip: there)
    }

    static func copy(_ s: Source, to: String) async throws -> IcsTransfer.Outcome {
        guard let p = CalendarStore.parts(of: s.id) else { return .init(failed: 1) }
        let engine = MailStore.shared.engine
        CalendarStore.shared.quiet()
        let from = Calendar.current.date(from: DateComponents(year: 1970, month: 1, day: 2))!, until = Calendar.current.date(byAdding: .year, value: 20, to: .now)!
        let a = Int64(from.timeIntervalSince1970), b = Int64(until.timeIntervalSince1970)
        // All of it, also what was never looked at here. Without the server nothing is copied by half.
        _ = try await engine.calendarSyncEvents(accountId: p.account, calendarIds: [p.calendar], fromUnix: a, toUnix: b)
        guard let t = CalendarStore.parts(of: to), t.account == "local" else { return try await carry(account: p.account, calendar: p.calendar, to: to, from: a, until: b) }
        let done = try await Task.detached(priority: .userInitiated) { try engine.calendarCopyToLocal(accountId: p.account, calendarId: p.calendar, toCalendarId: t.calendar) }.value
        return .init(events: Int(done.copied), already: Int(done.already))
    }
}
