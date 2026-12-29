import Contacts
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// A sender or a recipient of a letter: what the header names in blue and what
/// opens the contact card.
struct MailPerson: Identifiable, Hashable {
    var id: String { address.lowercased() }
    let name: String
    let address: String
    /// The letter this person sent, when they are its sender (blocking needs it).
    var message: MessageHeader?

    var title: String { name.isEmpty ? address : name }

    static func == (a: MailPerson, b: MailPerson) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// "Anna Berg <anna@x.org>", "anna@x.org" or "\"Berg, Anna\" <anna@x.org>".
    static func parse(_ raw: String) -> MailPerson {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = t.lastIndex(of: "<"), let close = t.lastIndex(of: ">"), open < close {
            let address = String(t[t.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
            let name = String(t[..<open]).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            return MailPerson(name: name, address: address)
        }
        return MailPerson(name: "", address: t)
    }
}

enum Pasteboard {
    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

/// The card of a person from a letter: write, copy the address, add to Contacts
/// or open the contact that already exists, block a sender.
struct ContactCardSheet: View {
    let person: MailPerson
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var existing: String?
    @State private var copied = false
    @State private var keep: KeepContact?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 10) {
                        AvatarCluster(people: [.init(address: person.address, name: person.name)], size: 96)
                        Text(person.title).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                        if !person.name.isEmpty {
                            Text(person.address).font(.callout).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 12) {
                            action("envelope.fill", "Написать") {
                                dismiss()
                                store.compose(to: [person.address])
                            }
                            action(copied ? "checkmark" : "doc.on.doc", "Скопировать") {
                                Pasteboard.copy(person.address)
                                copied = true
                            }
                            if let message = person.message {
                                action("hand.raised.fill", "Заблокировать") {
                                    Task { await store.blockSender(of: message); dismiss() }
                                }
                            }
                        }
                        .padding(.top, 6)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
                Section {
                    if let existing {
                        Button { open(existing) } label: { Label("Открыть контакт", systemImage: "person.crop.circle") }
                    } else {
                        Button { keep = KeepContact(name: person.name, address: person.address) } label: { Label("Создать контакт", systemImage: "person.crop.circle.badge.plus") }
                    }
                    Button { keep = KeepContact(address: person.address, way: .choose) } label: { Label("Добавить к контакту", systemImage: "person.crop.circle.badge.checkmark") }
                }
            }
            .navigationTitle("")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Text("Закрыть") }
                }
            }
            .task { await lookup() }
            #if os(macOS)
            // A sheet on the Mac has no size of its own: without one it shrinks to the toolbar.
            .frame(minWidth: 380, idealWidth: 380, minHeight: 330)
            #endif
            .modifier(KeepsContacts(asked: $keep) { open($0) })
        }
        .presentationDetents([.fraction(0.64), .large])
    }

    private func action(_ symbol: String, _ title: LocalizedStringKey, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.title3)
                Text(title).font(.caption)
            }
            .frame(width: 92, height: 62)
        }
        .buttonStyle(.glass)
    }

    private func lookup() async { existing = await KnownPeople.find(.mail, person.address)?.id }

    /// Its card in the section "Contacts".
    private func open(_ id: String) {
        dismiss()
        KnownPeople.open(id)
    }
}
