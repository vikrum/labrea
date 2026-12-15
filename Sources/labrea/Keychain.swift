import Foundation
import Security

/// Thin wrapper over generic-password items in the login keychain. It stores
/// bytes only; values arrive here already encrypted by `Enclave`.
///
/// Items are created by the labrea binary, so the keychain ACL trusts that binary
/// by default. The menu bar app and the CLI are the same executable, which is why
/// the CLI can read items without a keychain prompt.
enum Keychain {
    static let service = "labrea"

    struct Failure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)"
        }
    }

    private static func query(_ account: String, service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func setData(_ data: Data, for account: String, service: String = service,
                        description: String = "labrea secret (Secure Enclave encrypted)") throws {
        let status = SecItemUpdate(
            query(account, service: service) as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if status == errSecItemNotFound {
            var add = query(account, service: service)
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "\(service): \(account)"
            add[kSecAttrDescription as String] = description
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw Failure(status: addStatus) }
        } else if status != errSecSuccess {
            throw Failure(status: status)
        }
    }

    static func getData(_ account: String, service: String = service) throws -> Data? {
        var q = query(account, service: service)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        return result as? Data
    }

    static func delete(_ account: String, service: String = service) throws {
        let status = SecItemDelete(query(account, service: service) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Failure(status: status)
        }
    }
}
