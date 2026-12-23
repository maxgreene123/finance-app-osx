// Keychain storage for the SimpleFIN access URL, the same item as the desktop app, and the
// Nextcloud app password.

import Foundation
import Security

enum Keychain {
    static let service = "finance-app"
    static let accessURLKey = "simplefin_access_url"
    static let nextcloudKey = "nextcloud_app_password"

    struct Failure: Error, LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            "Keychain error: \(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")"
        }
    }

    private static func base(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key]
    }

    static func get(_ key: String) throws -> String? {
        var query = base(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw Failure(status: status) }
        return String(data: data, encoding: .utf8)
    }

    /// Checks without reading the secret, so macOS doesn't prompt.
    static func exists(_ key: String) -> Bool {
        var query = base(key)
        query[kSecReturnAttributes as String] = true
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        // A locked Keychain still has the item.
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    /// Throws if `key` can't be saved. For use before a step that can't be repeated.
    /// Tries with an item of its own: macOS may prompt before it reads one that is already there.
    static func checkWritable(_ key: String) throws {
        let probe = key + "_check"
        try set(probe, "check")
        try delete(probe)
    }

    static func set(_ key: String, _ value: String) throws {
        let data = Data(value.utf8)
        let update = [kSecValueData as String: data]
        var status = SecItemUpdate(base(key) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = base(key)
            add[kSecValueData as String] = data
            #if os(iOS)
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            #endif
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    static func delete(_ key: String) throws {
        let status = SecItemDelete(base(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}
