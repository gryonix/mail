import SwiftUI

/// What the synchronisation page says of the encryption, and the ways to the key.
struct CloudSealSection: View {
    @State private var seal = CloudSeal.shared
    @State private var showing = false
    @State private var entering = false
    @State private var anew = false
    let pair: () -> Void

    var body: some View {
        Section {
            if seal.ready {
                Label("Всё в iCloud зашифровано", systemImage: "lock.shield")
                Button { Task { if await CloudSeal.mayShow() { showing = true } } } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Запасной ключ")
                            if !seal.saved { Text("Ещё не сохранён").font(.caption).foregroundStyle(.orange) }
                        }
                    } icon: { Image(systemName: "key") }
                }
                .accessibilityIdentifier("seal.spare")
            } else if seal.waiting {
                Label("На этом устройстве ещё нет ключа", systemImage: "lock.trianglebadge.exclamationmark").foregroundStyle(.orange)
                if Newer.system { Button(action: pair) { Label("Получить ключ по QR-коду", systemImage: "qrcode.viewfinder") } }
                Button { entering = true } label: { Label("Ввести запасной ключ", systemImage: "key") }.accessibilityIdentifier("seal.enter")
                Button(role: .destructive) { anew = true } label: { Label("Начать заново", systemImage: "arrow.counterclockwise") }.tint(.red)
            } else if seal.failed {
                Label("Связка ключей не приняла ключ. В iCloud ничего не отправляется.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        } header: {
            InfoHeader(String(localized: "Шифрование"), note: String(localized: "Заметки, календари, напоминания, контакты, настройки и подписи шифруются на устройстве (AES-256) до отправки в iCloud, и Apple не может их прочитать. На другое устройство ключ переходит по QR-коду, с квантово-устойчивым шифрованием, или его вводят как запасной. Открытыми остаются названия ваших устройств, размер файлов и время изменений."))
        }
        .sheet(isPresented: $showing) { SpareKeySheet() }
        .sheet(isPresented: $entering) { EnterKeySheet() }
        .confirmationDialog("Начать заново?", isPresented: $anew, titleVisibility: .visible) {
            Button("Удалить из iCloud и начать заново", role: .destructive) { seal.startAnew() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Только если ключа больше нет ни на одном устройстве. Всё, что нельзя прочитать без него, будет удалено из iCloud и записано заново с этого устройства. Другие устройства надо будет подключить ещё раз.")
        }
    }
}

/// Shows the spare key, to be written down.
private struct SpareKeySheet: View {
    @State private var seal = CloudSeal.shared
    @State private var copied = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(verbatim: seal.spare ?? "")
                        .font(.title3.monospaced())
                        .lineSpacing(8)
                        .textSelection(.enabled)
                        .privacySensitive()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    Button { copy() } label: { Label(copied ? "Скопировано" : "Скопировать", systemImage: copied ? "checkmark" : "doc.on.doc") }
                } footer: {
                    Text("Сохраните его в менеджере паролей или запишите на бумаге. Он нужен, если все ваши устройства потеряны: без него зашифрованное в iCloud не откроет никто. Кто его знает и войдёт в ваш iCloud, прочитает всё.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Запасной ключ")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { seal.noteSaved(); dismiss() } } }
        }
        #if os(macOS)
        .frame(width: 460, height: 360)
        #endif
    }

    private func copy() {
        guard let text = seal.spare else { return }
        #if os(iOS)
        // Not to the other devices, and not for long.
        UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(300)])
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        Haptics.play(.success)
        withAnimation(Motion.smooth) { copied = true }
    }
}

private struct EnterKeySheet: View {
    @State private var text = ""
    @State private var problem: LocalizedStringKey?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Запасной ключ", text: $text, axis: .vertical)
                        .labelsHidden()
                        .font(.body.monospaced())
                        .lineLimit(3...6)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.characters)
                        #endif
                        .accessibilityIdentifier("seal.text")
                } footer: {
                    if let problem { Text(problem).foregroundStyle(.red) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Запасной ключ")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") {
                        switch CloudSeal.shared.enter(text) {
                        case .opened: Haptics.play(.success); dismiss()
                        case .notAKey: problem = "В ключе ошибка. Проверьте буквы и цифры."
                        case .another: problem = "Это ключ от другого iCloud или прежний ключ."
                        }
                    }
                    .disabled(text.isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 260)
        #endif
    }
}

/// Said once: this device has to be given the key, else nothing comes from iCloud any more.
struct SealWaiting: ViewModifier {
    @State private var seal = CloudSeal.shared
    @State private var said = false
    @State private var pairing = false
    private static let key = "iCloudSealAsked"

    func body(content: Content) -> some View {
        content
            .onChange(of: seal.waiting, initial: true) { _, waiting in
                if waiting, !UserDefaults.standard.bool(forKey: Self.key) { said = true }
                if !waiting, seal.ready { UserDefaults.standard.removeObject(forKey: Self.key) }
            }
            .alert("iCloud теперь зашифрован", isPresented: $said) {
                Button(Newer.system ? "Получить ключ по QR-коду" : "Ввести запасной ключ") { asked(); pairing = true }
                Button("Позже", role: .cancel) { asked() }
            } message: {
                Text("Этому устройству нужен ключ с вашего другого устройства. Без него заметки, календари и настройки не синхронизируются через iCloud.")
            }
            // Before iOS 26 the devices do not speak to each other directly: the key is typed.
            .sheet(isPresented: $pairing) { if Newer.system { PairSheet() } else { EnterKeySheet() } }
    }

    private func asked() { UserDefaults.standard.set(true, forKey: Self.key) }
}
