import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Where the person types the Client ID of the Microsoft app registration, so
/// signing in with Microsoft needs no rebuilt app: the ID is not a secret, it is
/// the public name of the registration, and it is kept on this device.
struct MicrosoftSetupView: View {
    let onSaved: () -> Void
    @State private var clientID = MicrosoftClientID.custom

    private var valid: Bool { MicrosoftClientID.isValid(clientID) && !MicrosoftClientID.isMicrosoftOwn(clientID) }

    var body: some View {
        Form {
            Section {
                Text("Чтобы войти в ящик Microsoft 365, Exchange Online или Outlook.com без пароля, Microsoft требует зарегистрировать приложение (бесплатно, на портале Microsoft Entra). Его Client ID вписывается сюда один раз.")
                    .font(.callout)
                Link("Открыть портал Microsoft Entra", destination: URL(string: "https://entra.microsoft.com/#view/Microsoft_AAD_RegisteredApps/ApplicationsListBlade")!)
            }
            Section {
                TextField("Application (client) ID", text: $clientID)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                if MicrosoftClientID.isMicrosoftOwn(clientID) {
                    Label("Это идентификатор самого Microsoft, а не вашего приложения. Нужен Application (client) ID из вашей регистрации в Entra: App registrations → ваше приложение → Overview.", systemImage: "xmark.octagon")
                        .font(.footnote)
                        .foregroundStyle(.red)
                } else if !clientID.isEmpty && !valid {
                    Label("Это не похоже на Client ID: ожидается вид 00000000-0000-0000-0000-000000000000.", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("Client ID")
            } footer: {
                Text("Не секрет: это открытое имя регистрации. Хранится на этом устройстве.")
            }
            Section {
                copyRow(label: "Тип платформы", value: "Mobile and desktop applications")
                copyRow(label: "Redirect URI", value: OAuthProvider.microsoftGraph.redirectURI)
                copyRow(label: "Права (Microsoft Graph)", value: "Mail.ReadWrite, Mail.Send, Calendars.ReadWrite, Tasks.ReadWrite, Contacts.ReadWrite, offline_access")
                copyRow(label: "Права для Outlook.com (IMAP)", value: "IMAP.AccessAsUser.All, SMTP.Send")
                Text("И включите «Allow public client flows» на вкладке Authentication.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Что указать при регистрации")
            } footer: {
                Text("Типы учётных записей: любые каталоги Entra и личные аккаунты Microsoft. Для рабочего ящика администратор организации может потребовать своё согласие на права.")
            }
            if !MicrosoftClientID.custom.isEmpty {
                Section {
                    Button("Убрать Client ID", role: .destructive) {
                        MicrosoftClientID.save("")
                        clientID = ""
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Вход через Microsoft")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Сохранить") {
                    MicrosoftClientID.save(clientID)
                    onSaved()
                }
                .disabled(!valid)
            }
        }
    }

    private func copyRow(label: LocalizedStringKey, value: String) -> some View {
        LabeledContent {
            Button {
                copy(value)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Скопировать")
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.footnote).foregroundStyle(.secondary)
                Text(value).font(.callout).textSelection(.enabled)
            }
        }
    }

    private func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
