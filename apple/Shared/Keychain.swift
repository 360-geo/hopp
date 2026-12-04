import Foundation
import Security

/// The sign-in token, kept in the Keychain (this device only).
enum Keychain {
    /// The Mac's development build signs in on its own, so signing it out
    /// doesn't sign out the installed Hopp.
    #if os(macOS) && DEBUG
    private static let service = "nl.360geo.hopp.dev"
    #else
    private static let service = "nl.360geo.hopp"
    #endif

    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: "token",
    ]

    static var token: String? {
        get {
            var item: CFTypeRef?
            var lookup = query
            lookup[kSecReturnData as String] = true
            lookup[kSecMatchLimit as String] = kSecMatchLimitOne
            guard SecItemCopyMatching(lookup as CFDictionary, &item) == errSecSuccess,
                  let data = item as? Data
            else { return nil }
            return String(data: data, encoding: .utf8)
        }
        set {
            SecItemDelete(query as CFDictionary)
            guard let newValue else { return }
            var item = query
            item[kSecValueData as String] = Data(newValue.utf8)
            #if os(iOS)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            #endif
            SecItemAdd(item as CFDictionary, nil)
        }
    }
}
