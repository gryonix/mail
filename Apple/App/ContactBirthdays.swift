import Contacts
import Foundation

/// The birthdays of the people in Contacts, as a calendar of the app's own. Used where the system's own
/// birthdays calendar is not there (the app may read contacts but not calendars, or it is switched off).
/// Contacts are only read, never written, and only when the person has already allowed them.
struct ContactBirthday: Sendable {
    /// The one calendar all of them stand in.
    static let calendarID = "birthdays"
    static let eventPrefix = "birthday|"

    let id: String
    let name: String
    let month: Int
    let day: Int
    /// Nil when the card says only the day.
    let year: Int?

    static func read() async -> [ContactBirthday] {
        #if DEBUG
        if let people = PeopleBook.madeUp {
            return people.compactMap { c in c.birthday.flatMap { b in b.month.flatMap { m in b.day.map { ContactBirthday(id: c.identifier, name: c.givenName + " " + c.familyName, month: m, day: $0, year: b.year) } } } }
        }
        // Made-up people, to see the calendar without anybody's contacts.
        if ProcessInfo.processInfo.arguments.contains("-gmFakeBirthdays") {
            let now = Calendar.current.dateComponents([.month, .day], from: .now)
            return [ContactBirthday(id: "e", name: "Mia Today", month: now.month ?? 1, day: now.day ?? 1, year: 1990),
                    ContactBirthday(id: "a", name: "Anna Example", month: 12, day: 24, year: 1990),
                    ContactBirthday(id: "b", name: "Leap Example", month: 2, day: 29, year: 2000),
                    ContactBirthday(id: "c", name: "Yearless Example", month: 12, day: 23, year: nil),
                    ContactBirthday(id: "d", name: "Unborn Example", month: 12, day: 22, year: 2027)]
        }
        #endif
        let allowed = PeopleStore.readsSystem
        let boxed = MailPeople.shared.all
        guard allowed || !boxed.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            let keys: [any CNKeyDescriptor] = [
                CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                CNContactOrganizationNameKey as any CNKeyDescriptor, CNContactBirthdayKey as any CNKeyDescriptor,
            ]
            var out: [ContactBirthday] = []
            func take(_ c: CNContact, _ id: String) {
                guard let b = c.birthday, let month = b.month, let day = b.day else { return }
                let name = CNContactFormatter.string(from: c, style: .fullName) ?? c.organizationName
                guard !name.isEmpty else { return }
                // A card without a year may carry a stand-in (1604).
                guard !MailPeople.owns(id) || !out.contains(where: { $0.name == name && $0.month == month && $0.day == day }) else { return }
                out.append(ContactBirthday(id: id, name: name, month: month, day: day,
                                           year: b.year.flatMap { $0 > 1800 ? $0 : nil }))
            }
            if allowed { try? CNContactStore().enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { c, _ in take(c, c.identifier) } }
            for p in boxed { take(p.card, p.id) }
            return out
        }.value
    }

    /// The day in one year; nil before the person was born. 29 February is kept on the 28th in other years.
    func event(in year: Int, rgb: [Double]) -> CalEvent? {
        if let born = self.year, year < born { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        guard let first = cal.date(from: DateComponents(year: year, month: month, day: 1)),
              let length = cal.range(of: .day, in: .month, for: first)?.count,
              let start = cal.date(from: DateComponents(year: year, month: month, day: min(day, length))),
              let next = cal.date(byAdding: .day, value: 1, to: start) else { return nil }
        // The name first: a month's cell has room for a word or two.
        let age = self.year.map { year - $0 } ?? 0
        let who = age > 0 ? "\(name) (\(age))" : name
        var e = CalEvent(id: "\(Self.eventPrefix)\(id)|\(year)", eventID: Self.eventPrefix + id,
                         title: String(localized: "\(who) – день рождения"), start: start, end: next.addingTimeInterval(-1),
                         allDay: true, location: "", notes: "", organizer: "", calendarID: Self.calendarID, rgb: rgb,
                         reply: .none, isSpecial: true, editable: false, remote: nil)
        e.isBirthday = true
        e.showsFree = true
        return e
    }
}
