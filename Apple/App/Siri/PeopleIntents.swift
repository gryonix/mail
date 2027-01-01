import AppIntents
import CoreTransferable
import Foundation

// The people of the Contacts section. Apple has no schema for them; they are given to Siri as persons, so that
// "write to Anna" finds the addresses that only this app knows.

struct PersonEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Контакт")
    static let defaultQuery = PersonQuery()

    let id: String
    @Property(title: "Имя") var name: String
    @Property(title: "Телефоны") var phones: [String]
    @Property(title: "Адреса") var emails: [String]

    @MainActor init(_ p: PersonItem) {
        id = p.id
        name = p.title
        phones = p.phones.map(\.text)
        emails = p.emails.map(\.text)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(phones.first ?? emails.first ?? "")", image: .init(systemName: "person.crop.circle"))
    }
}

struct PersonQuery: EntityStringQuery {
    func entities(for ids: [String]) async throws -> [PersonEntity] { await PeopleSiri.store().people.filter { ids.contains($0.id) }.entities() }
    func suggestedEntities() async throws -> [PersonEntity] { await Array(PeopleSiri.store().people.prefix(50)).entities() }
    func entities(matching string: String) async throws -> [PersonEntity] { await PeopleSiri.find(string) }
}

private extension [PersonItem] {
    @MainActor func entities() async -> [PersonEntity] { map(PersonEntity.init) }
}

@MainActor
enum PeopleSiri {
    /// Never asks for access: who it was not given for is simply not there.
    static func store() async -> PeopleStore {
        if MailStore.shared.allAccounts.isEmpty { MailStore.shared.loadAccounts() }
        await PeopleStore.shared.load()
        for _ in 0..<30 where !PeopleStore.shared.loaded { try? await Task.sleep(for: .milliseconds(100)) }
        return PeopleStore.shared
    }

    static func find(_ words: String) async -> [PersonEntity] { await store().list(.all, words: words).prefix(20).map(PersonEntity.init) }
}

@available(iOS 27.0, macOS 27.0, *)
extension PersonEntity: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        IntentValueRepresentation(exporting: { (p: PersonEntity) -> IntentPerson in
            IntentPerson(identifier: .applicationDefined(p.emails.first ?? p.id), name: .displayName(p.name),
                         handle: p.emails.first.map { .init(emailAddress: $0) } ?? p.phones.first.map { .init(phoneNumber: $0) })
        })
    }
}

struct PersonDetailsIntent: AppIntent {
    static let title: LocalizedStringResource = "Телефон и адрес контакта"

    @Parameter(title: "Контакт") var person: PersonEntity

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<PersonEntity> & ProvidesDialog {
        let known = person.phones + person.emails
        return .result(value: person, dialog: known.isEmpty ? "\(String(localized: "Ничего не найдено."))" : "\(person.name): \(known.joined(separator: ", "))")
    }
}

struct OpenPersonIntent: OpenIntent {
    static let title: LocalizedStringResource = "Открыть контакт"
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground }
    static let openAppWhenRun = true

    @Parameter(title: "Контакт") var target: PersonEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        MailStore.shared.requestedTab = "contacts"
        _ = await PeopleSiri.store()
        PeopleStore.shared.pendingOpen = target.id
        return .result()
    }
}
