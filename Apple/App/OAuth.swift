import Foundation
import AuthenticationServices
import CryptoKit
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Signing in to Microsoft with the provider's own page instead of a
/// password (OAuth 2.0, authorization code with PKCE — the flow for apps that
/// cannot keep a secret). The app gets a short-lived access token, which the
/// mail core uses in place of a password, and a refresh token, which stays in
/// the Keychain and gets a new access token when the old one runs out.
///
/// The app's **Client IDs** are not in the code: they are registered by whoever
/// builds the app (see `Docs/microsoft-sign-in.md`) and written into
/// `Info.plist` through `project.yml` (`GMMicrosoftClientID`). Gmail is not here on
/// purpose: it is signed in to with an app password.
enum OAuthProvider: String, CaseIterable, Codable {
    /// Outlook.com / Hotmail through IMAP and SMTP.
    case microsoft
    /// Microsoft 365 / Exchange Online through Microsoft Graph.
    case microsoftGraph
    /// The calendar and the To Do lists of either kind of mailbox, allowed apart from its mail.
    case microsoftCalendar
    /// Its contacts, apart from both: asked for with the calendar they would end what was allowed before them.
    case microsoftContacts
    /// To be told by Microsoft that a letter came (`Bells`): for a mailbox read over IMAP, which that right does not cover.
    case microsoftNotices

    var title: String { self == .microsoft ? "Microsoft" : "Microsoft 365" }

    /// The one typed in the app wins over the one built in.
    var clientID: String {
        let typed = MicrosoftClientID.custom
        if !typed.isEmpty { return typed }
        return (Bundle.main.object(forInfoDictionaryKey: "GMMicrosoftClientID") as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
    }

    var isConfigured: Bool { !clientID.isEmpty && !clientID.hasPrefix("$(") && !MicrosoftClientID.isMicrosoftOwn(clientID) }

    var authorizeURL: URL { URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize")! }
    var tokenURL: URL { URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")! }

    var scope: String {
        switch self {
        case .microsoft:
            "https://outlook.office.com/IMAP.AccessAsUser.All https://outlook.office.com/SMTP.Send offline_access openid email profile"
        case .microsoftGraph:
            "https://graph.microsoft.com/Mail.ReadWrite https://graph.microsoft.com/Mail.Send offline_access openid email profile"
        case .microsoftCalendar:
            "https://graph.microsoft.com/Calendars.ReadWrite https://graph.microsoft.com/Tasks.ReadWrite offline_access openid email profile"
        case .microsoftNotices:
            "https://graph.microsoft.com/Mail.Read offline_access openid email profile"
        case .microsoftContacts:
            "https://graph.microsoft.com/Contacts.ReadWrite offline_access openid email profile"
        }
    }

    /// Where Microsoft sends the person back to; registered by hand in Azure.
    var callbackScheme: String { "msauth.com.skaymer.gryonixmail" }
    var redirectURI: String { callbackScheme + "://auth" }
}

/// The Client ID the person typed in the app (`MicrosoftSetupView`). Kept in
/// the app's defaults: it names the registration and is not a secret.
enum MicrosoftClientID {
    static let key = "microsoftClientID"

    static var custom: String { (UserDefaults.standard.string(forKey: key) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The IDs of Microsoft's own apps (the Azure portal, its command-line tools,
    /// Graph, Office…). They turn up when the wrong ID is copied from Azure; a
    /// sign-in with one of them asks for the tenant's guests, never for this app.
    static let microsoftOwn: Set<String> = [
        "c44b4083-3bb0-49c1-b47d-974e53cbdf3c", // Azure portal
        "04b07795-8ddb-461a-bbee-02f9e1bf7b46", // Azure CLI
        "1950a258-227b-4e31-a9cf-717495945fc2", // Azure PowerShell
        "14d82eec-204b-4c2f-b7e8-296a70dab67e", // Microsoft Graph command-line tools
        "d3590ed6-52b3-4102-aeff-aad2292ab01c", // Microsoft Office
        "1fec8e78-bce4-4aaf-ab1b-5451cc387264", // Teams desktop
        "872cd9fa-d31f-45e0-9eab-6e460a02d1f1", // Visual Studio
        "00000003-0000-0000-c000-000000000000", // Microsoft Graph
        "00000002-0000-0ff1-ce00-000000000000", // Exchange Online
        "00000000-0000-0000-0000-000000000000", // the all-zero example
    ]

    static func isMicrosoftOwn(_ text: String) -> Bool {
        microsoftOwn.contains(text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// A GUID, as Azure shows it.
    static func isValid(_ text: String) -> Bool { UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines)) != nil }

    static func save(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if clean.isEmpty { UserDefaults.standard.removeObject(forKey: key) } else { UserDefaults.standard.set(clean, forKey: key) }
    }
}

struct OAuthTokens: Codable {
    var provider: OAuthProvider
    var refresh: String
    var access: String
    var expires: Date

    /// Marks a Keychain value as tokens rather than a password.
    static let prefix = "oauth-json:"

    var keychainValue: String {
        Self.prefix + ((try? String(data: JSONEncoder().encode(self), encoding: .utf8)) ?? "")
    }

    static func parse(_ value: String) -> OAuthTokens? {
        guard value.hasPrefix(prefix) else { return nil }
        let json = String(value.dropFirst(prefix.count))
        return try? JSONDecoder().decode(OAuthTokens.self, from: Data(json.utf8))
    }

    static func load(for accountID: String) -> OAuthTokens? {
        Keychain.password(for: accountID).flatMap(parse)
    }

    /// Valid for at least this much longer.
    func isValid(for seconds: TimeInterval = 120) -> Bool { expires.timeIntervalSinceNow > seconds }
}

struct OAuthError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum OAuthClient {
    // MARK: Sign in

    /// Open the provider's sign-in page, and return who signed in and the tokens.
    @MainActor
    static func signIn(with provider: OAuthProvider, hint: String = "") async throws -> (email: String, tokens: OAuthTokens) {
        guard provider.isConfigured else {
            throw OAuthError(message: String(localized: "Вход через \(provider.title) не настроен: в приложение не вписан Client ID."))
        }
        let verifier = randomString(64)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = randomString(24)

        var parts = URLComponents(url: provider.authorizeURL, resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = [
            .init(name: "client_id", value: provider.clientID),
            .init(name: "redirect_uri", value: provider.redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: provider.scope),
            .init(name: "state", value: state),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
        ]
        // Whose mailbox it is about: Microsoft offers that account first.
        if !hint.isEmpty { items.append(.init(name: "login_hint", value: hint)) }
        parts.queryItems = items

        let callback = try await Presenter().present(url: parts.url!, scheme: provider.callbackScheme)
        guard let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems else {
            throw OAuthError(message: String(localized: "Вход не завершён."))
        }
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        if let reason = value("error_description") ?? value("error") { throw OAuthError(message: reason) }
        // The state ties the answer to the request this app made.
        guard value("state") == state, let code = value("code") else {
            throw OAuthError(message: String(localized: "Ответ провайдера не совпал с запросом. Попробуйте ещё раз."))
        }

        let reply = try await post(provider.tokenURL, [
            "grant_type": "authorization_code", "code": code, "client_id": provider.clientID,
            "redirect_uri": provider.redirectURI, "code_verifier": verifier,
        ])
        guard let access = reply["access_token"] as? String, let refresh = reply["refresh_token"] as? String else {
            throw OAuthError(message: String(localized: "Провайдер не выдал доступ на постоянной основе. Попробуйте ещё раз."))
        }
        let seconds = (reply["expires_in"] as? Double) ?? 3600
        guard let email = email(fromIDToken: reply["id_token"] as? String) else {
            throw OAuthError(message: String(localized: "Не удалось узнать адрес почты."))
        }
        return (email, OAuthTokens(provider: provider, refresh: refresh, access: access, expires: Date().addingTimeInterval(seconds)))
    }

    // MARK: Refresh

    static func refresh(_ tokens: OAuthTokens) async throws -> OAuthTokens {
        let reply = try await post(tokens.provider.tokenURL, [
            "grant_type": "refresh_token", "refresh_token": tokens.refresh, "client_id": tokens.provider.clientID,
        ])
        guard let access = reply["access_token"] as? String else {
            throw OAuthError(message: String(localized: "Не удалось обновить доступ — войдите заново."))
        }
        var fresh = tokens
        fresh.access = access
        // Providers may rotate the refresh token; when they do, the new one counts.
        if let rotated = reply["refresh_token"] as? String { fresh.refresh = rotated }
        fresh.expires = Date().addingTimeInterval((reply["expires_in"] as? Double) ?? 3600)
        return fresh
    }

    // MARK: Plumbing

    private static func post(_ url: URL, _ form: [String: String]) async throws -> [String: Any] {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&").data(using: .utf8)
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        let object = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if let code = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(code) {
            let reason = (object["error_description"] as? String) ?? (object["error"] as? String) ?? "HTTP \(code)"
            throw OAuthError(message: reason)
        }
        return object
    }

    private static func randomString(_ length: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: length)
        _ = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
        return Data(bytes).base64URL.prefix(length).description
    }

    /// The address inside the OpenID token. It is read, not trusted for anything
    /// but a label: the mail server decides what the access token is good for.
    static func email(fromIDToken token: String?) -> String? {
        guard let parts = token?.split(separator: "."), parts.count >= 2,
              let data = Data(base64URL: String(parts[1])),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let candidate = (claims["email"] as? String) ?? (claims["preferred_username"] as? String)
        return candidate?.contains("@") == true ? candidate?.lowercased() : nil
    }

    /// The system's sign-in sheet, kept alive until it answers.
    @MainActor
    private final class Presenter: NSObject, ASWebAuthenticationPresentationContextProviding {
        private var session: ASWebAuthenticationSession?

        func present(url: URL, scheme: String) async throws -> URL {
            try await withCheckedThrowingContinuation { continuation in
                let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callback, error in
                    if let callback {
                        continuation.resume(returning: callback)
                    } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                        continuation.resume(throwing: OAuthError(message: String(localized: "Вход отменён.")))
                    } else {
                        continuation.resume(throwing: error ?? OAuthError(message: String(localized: "Вход не завершён.")))
                    }
                }
                session.presentationContextProvider = self
                self.session = session
                if !session.start() {
                    continuation.resume(throwing: OAuthError(message: String(localized: "Не удалось открыть страницу входа.")))
                }
            }
        }

        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
            #if os(iOS)
            return UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor()
            #else
            return NSApplication.shared.keyWindow ?? ASPresentationAnchor()
            #endif
        }
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL string: String) {
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        self.init(base64Encoded: s)
    }
}
