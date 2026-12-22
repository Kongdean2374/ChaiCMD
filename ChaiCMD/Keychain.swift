import Foundation
import Security

/// Stores the agent password in the iOS Keychain.
///
/// Design (1.2.0): after the first successful manual verification the
/// password is kept here so reconnects can authenticate automatically.
/// The item is device-only and readable only while the device is
/// unlocked (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`); the app
/// itself is additionally gated by the Face ID / passcode app lock
/// (see AppLock.swift), and the password is never written to
/// UserDefaults or any file.
enum KeychainHelper {
    private static var service: String {
        Bundle.main.bundleIdentifier ?? "cc.chaihome.cmd"
    }
    private static let account = "agent-password"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// The stored password, or nil when none has been saved.
    static func loadPassword() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let password = String(data: data, encoding: .utf8)
        else { return nil }
        return password
    }

    static var hasPassword: Bool { loadPassword() != nil }

    /// Insert or overwrite the stored password.
    static func savePassword(_ password: String) {
        let data = Data(password.utf8)
        let status = SecItemUpdate(
            baseQuery as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if status == errSecItemNotFound {
            var query = baseQuery
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            SecItemAdd(query as CFDictionary, nil)
        }
    }

    /// Remove the stored password (back to manual-entry mode).
    static func deletePassword() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}
