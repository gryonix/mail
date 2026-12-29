import Contacts
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// What can be done with a person's numbers and addresses.
@MainActor
enum PersonDo {
    static func call(_ number: String) { open("tel:" + bare(number)) }
    static func video(_ to: String) { open("facetime:" + (to.contains("@") ? to : bare(to))) }
    static func message(_ to: [String]) {
        let all = to.map { $0.contains("@") ? $0 : bare($0) }.filter { !$0.isEmpty }
        guard !all.isEmpty else { return }
        open(all.count == 1 ? "sms:" + all[0] : "sms:/open?addresses=" + all.joined(separator: ","))
    }

    static func copy(_ p: PersonItem) {
        Pasteboard.copy(([p.title, p.detail] + p.phones.map(\.text) + p.emails.map(\.text)).filter { !$0.isEmpty }.joined(separator: "\n"))
        Haptics.play(.success)
    }

    private static func bare(_ number: String) -> String { number.filter { $0.isNumber || "+*#,;".contains($0) } }

    private static func open(_ text: String) {
        guard let url = URL(string: text) ?? text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init(string:)) else { return }
        #if os(iOS)
        UIApplication.shared.open(url)
        #else
        NSWorkspace.shared.open(url)
        #endif
    }
}

struct PersonShare: Identifiable {
    let id = UUID()
    let ids: [String]
    let name: String
}

/// What of a card leaves with it, as the fields Apple's app lets one choose before sharing.
enum PersonPart: String, CaseIterable, Identifiable {
    case phones, emails, addresses, sites, dates, relations, profiles, work, photo
    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .phones: "Телефоны"
        case .emails: "Адреса почты"
        case .addresses: "Адреса"
        case .sites: "Сайты"
        case .dates: "День рождения и даты"
        case .relations: "Связанные имена"
        case .profiles: "Профили"
        case .work: "Компания"
        case .photo: "Фото"
        }
    }
}

enum PersonVCard {
    /// What the cards have at all: an empty field is not offered.
    static func parts(of ids: [String]) -> Set<PersonPart> {
        let store = CNContactStore()
        var out: Set<PersonPart> = []
        for id in ids {
            guard let c = MailPeople.whole(id, from: store) else { continue }
            let has: [(PersonPart, Bool)] = [
                (.phones, !c.phoneNumbers.isEmpty), (.emails, !c.emailAddresses.isEmpty), (.addresses, !c.postalAddresses.isEmpty), (.sites, !c.urlAddresses.isEmpty),
                (.dates, c.birthday != nil || !c.dates.isEmpty), (.relations, !c.contactRelations.isEmpty), (.profiles, !c.socialProfiles.isEmpty || !c.instantMessageAddresses.isEmpty),
                (.work, c.contactType == .person && !(c.organizationName + c.departmentName + c.jobTitle).isEmpty), (.photo, c.imageDataAvailable),
            ]
            out.formUnion(has.filter(\.1).map(\.0))
            if out.count == PersonPart.allCases.count { break }
        }
        return out
    }

    static func data(_ ids: [String], parts: Set<PersonPart> = Set(PersonPart.allCases)) -> Data {
        let store = CNContactStore()
        let cards = ids.compactMap { id -> CNContact? in
            guard let c = MailPeople.whole(id, from: store) else { return nil }
            guard parts.count < PersonPart.allCases.count, let m = c.mutableCopy() as? CNMutableContact else { return c }
            if !parts.contains(.phones) { m.phoneNumbers = [] }
            if !parts.contains(.emails) { m.emailAddresses = [] }
            if !parts.contains(.addresses) { m.postalAddresses = [] }
            if !parts.contains(.sites) { m.urlAddresses = [] }
            if !parts.contains(.dates) { m.birthday = nil; m.nonGregorianBirthday = nil; m.dates = [] }
            if !parts.contains(.relations) { m.contactRelations = [] }
            if !parts.contains(.profiles) { m.socialProfiles = []; m.instantMessageAddresses = [] }
            if !parts.contains(.work) && m.contactType == .person { m.organizationName = ""; m.departmentName = ""; m.jobTitle = "" }
            if !parts.contains(.photo) { m.imageData = nil }
            return m
        }
        return (try? CNContactVCardSerialization.data(with: cards)) ?? Data()
    }
}

/// Which fields go along, then the system's sharing.
struct PeopleExport: View {
    let people: [String]
    let name: String
    @State private var parts = Set(PersonPart.allCases)
    @State private var there: Set<PersonPart> = []
    @State private var file: URL?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(PersonPart.allCases.filter(there.contains)) { p in
                        Button { Haptics.play(.selection); parts.formSymmetricDifference([p]) } label: {
                            HStack {
                                Text(p.title)
                                Spacer()
                                Image(systemName: parts.contains(p) ? "checkmark.circle.fill" : "circle").font(.title3)
                                    .foregroundStyle(parts.contains(p) ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                                    .contentTransition(.symbolEffect(.replace))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } footer: { Text("Имя передаётся всегда.") }
            }
            .formStyle(.grouped)
            .navigationTitle("Поля")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if let file {
                        ShareLink(item: file, preview: SharePreview(name)) { Label("Поделиться", systemImage: "square.and.arrow.up") }
                    } else { ProgressView().controlSize(.small) }
                }
            }
        }
        .task { [people] in there = await Task.detached(priority: .userInitiated) { PersonVCard.parts(of: people) }.value }
        .task(id: parts) {
            let (ids, parts, name) = (people, parts, name)
            file = await Task.detached(priority: .userInitiated) { () -> URL? in
                let clean = name.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: " ").trimmed.nonEmpty ?? "Contacts"
                let folder = FileManager.default.temporaryDirectory.appending(path: "contacts", directoryHint: .isDirectory)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = folder.appending(path: clean + ".vcf")
                do { try PersonVCard.data(ids, parts: parts).write(to: url, options: .atomic); return url } catch { return nil }
            }.value
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(width: 340, height: 420)
        #endif
    }
}
