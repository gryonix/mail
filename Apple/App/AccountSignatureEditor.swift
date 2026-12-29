import SwiftUI

/// The signatures of one mailbox: a list, and which of them stands in new letters and in answers. Kept on the device, per
/// mailbox; a JMAP mailbox also keeps the one of new letters on its server, so it is there on every device.
struct AccountSignatureEditor: View {
    @Environment(MailStore.self) private var store
    let accountID: String
    @State private var all = SignatureSet()
    @State private var loaded = false
    @State private var problem: String?
    @State private var opened: String?

    private var onServer: Bool { store.allAccounts.first { $0.id == accountID }?.protocol == .jmap }

    var body: some View {
        Form {
            signatures
            if !all.list.isEmpty { usual }
        }
        .formStyle(.grouped)
        .navigationTitle("Подписи")
        .inlineNavigationTitle()
        .navigationDestination(item: $opened) { id in
            if let one = all.list.first(where: { $0.id == id }) { SignaturePage(signature: binding(one)) { remove(one) } }
        }
        .onAppear { all = AccountSignatures.set(of: accountID) }
        // One that was begun and left without a word is not kept.
        .onChange(of: opened) { _, now in
            if now == nil, let blank = all.list.first(where: { $0.name.isEmpty && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) { remove(blank) }
        }
        .onChange(of: all) { _, now in AccountSignatures.save(now, for: accountID) }
        // The server's text comes in once, when the page opens.
        .task {
            guard !loaded else { return }
            await AccountSignatures.pull(accountID, store: store)
            all = AccountSignatures.set(of: accountID)
            loaded = true
        }
        // A change goes to the server a moment after typing stops.
        .task(id: all.usual(answering: false)?.text ?? "") {
            guard loaded, onServer else { return }
            try? await Task.sleep(for: .seconds(1))
            if Task.isCancelled { return }
            do {
                try await store.engine.setServerSignature(accountId: accountID, text: AccountSignatures.own(accountID))
                problem = nil
            } catch {
                problem = String(localized: "Не получилось сохранить подпись на сервере: \(store.message(for: error))")
            }
        }
    }

    private var signatures: some View {
        Section {
            ForEach(all.list) { one in
                NavigationLink { SignaturePage(signature: binding(one)) { remove(one) } } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(one.shownName).lineLimit(1)
                        if !one.name.isEmpty, !one.text.isEmpty { Text(one.text).font(.subheadline).foregroundStyle(.secondary).lineLimit(2) }
                    }
                }
                .contextMenu { Button("Удалить", systemImage: "trash", role: .destructive) { remove(one) } }
            }
            .onDelete { $0.map { all.list[$0] }.forEach(remove) }
            .onMove { all.list.move(fromOffsets: $0, toOffset: $1) }
            Button("Добавить подпись", systemImage: "plus", action: add).buttonStyle(.borderless)
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("В письме подпись меняется кнопкой с росчерком. Пока здесь нет ни одной, берётся общая подпись из «Настройки» → «Создание письма».")
                if onServer {
                    Text("Подпись для новых писем хранится и на сервере (JMAP): она появится на других ваших устройствах.")
                }
            }
        }
    }

    private var usual: some View {
        Section {
            picker("Для новых писем", $all.fresh, usual: all.list.first?.id)
            picker("Для ответов", $all.answer, usual: all.usual(answering: false)?.id ?? SignatureSet.none)
        } header: { Text("По умолчанию") }
    }

    private func picker(_ title: LocalizedStringKey, _ which: Binding<String?>, usual: String?) -> some View {
        Picker(title, selection: Binding(get: { which.wrappedValue ?? usual ?? SignatureSet.none }, set: { which.wrappedValue = $0 })) {
            ForEach(all.list) { Text($0.shownName).tag($0.id) }
            Divider()
            Text("Без подписи").tag(SignatureSet.none)
        }
    }

    private func binding(_ one: NamedSignature) -> Binding<NamedSignature> {
        Binding(get: { all.list.first { $0.id == one.id } ?? one }, set: { now in
            if let i = all.list.firstIndex(where: { $0.id == one.id }) { all.list[i] = now }
        })
    }

    private func add() {
        let new = NamedSignature()
        withAnimation(Motion.smooth) { all.list.append(new) }
        opened = new.id
    }

    private func remove(_ one: NamedSignature) {
        withAnimation(Motion.smooth) {
            all.list.removeAll { $0.id == one.id }
            if all.fresh == one.id { all.fresh = nil }
            if all.answer == one.id { all.answer = nil }
        }
    }
}

private struct SignaturePage: View {
    @Binding var signature: NamedSignature
    let remove: () -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var writing: Bool

    var body: some View {
        Form {
            Section("Название") {
                TextField("Название", text: $signature.name, prompt: Text("Название")).labelsHidden()
                if signature.name.isEmpty {
                    HStack {
                        ForEach([String(localized: "Официальная"), String(localized: "Дружеская"), String(localized: "Короткая")], id: \.self) { name in
                            Button(name) { withAnimation(Motion.smooth) { signature.name = name }; writing = true }
                        }
                    }
                    .font(.subheadline)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                }
            }
            Section("Текст") {
                TextEditor(text: $signature.text)
                    .font(.body)
                    .frame(minHeight: 140)
                    .scrollContentBackground(.hidden)
                    .focused($writing)
                    .accessibilityLabel("Текст")
                    .accessibilityIdentifier("signature.text")
            }
            Section {
                Button(role: .destructive) { dismiss(); remove() } label: { Text("Удалить подпись").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderless)
                    .tint(.red)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(signature.shownName)
        .inlineNavigationTitle()
    }
}
