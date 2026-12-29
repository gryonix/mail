import Foundation
import Security

/// Passwords live here and nowhere else. The Rust core is handed one at
/// unlock time and keeps it in memory; the database on disk never sees it.
enum Keychain {
    private static let service = "com.skaymer.gryonixmail"

    static func save(password: String, for accountID: String) throws {
        let data = Data(password.utf8)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID,
        ]
        SecItemDelete(query as CFDictionary)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    static func password(for accountID: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        let text = String(data: data, encoding: .utf8)
        #if os(macOS)
        // An item made by an older build (another signature) asks again for every new build.
        // Read once under the signature this build has, it is written again, so the Mac's
        // keychain then knows this app by that signature and stops asking.
        let mark = "keychainResigned.\(accountID)"
        if let text, UserDefaults.standard.string(forKey: mark) != Self.identity {
            try? save(password: text, for: accountID)
            UserDefaults.standard.set(Self.identity, forKey: mark)
        }
        #endif
        return text
    }

    #if os(macOS)
    /// Which signature this build carries: the team it is signed by, or "adhoc".
    private static let identity: String = {
        var code: SecCode?
        var staticCode: SecStaticCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return "unknown" }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return "unknown" }
        return (dict[kSecCodeInfoTeamIdentifier as String] as? String) ?? "adhoc"
    }()
    #endif

    static func delete(accountID: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID,
        ]
        SecItemDelete(query as CFDictionary)
    }

    enum KeychainError: Error, LocalizedError {
        case status(OSStatus)

        var errorDescription: String? {
            switch self {
            case .status(let s):
                let message = SecCopyErrorMessageString(s, nil) as String? ?? "\(s)"
                return String(localized: "Связка ключей: \(message)")
            }
        }
    }
}
