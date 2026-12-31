import Foundation
import Security

enum KeychainError: Error, LocalizedError {
    case unexpectedStatus(OSStatus)
    case emptyPassword

    var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            let msg = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
            return "Keychain 错误: \(msg) (\(status))"
        case .emptyPassword:
            return "密码不能为空"
        }
    }
}

/// Ordinary software-protected macOS Keychain storage.
/// Intentionally avoids Secure Enclave / Biometry ACLs because OnePlus Pad 2 Pro has no SEP.
final class PasswordKeychain {
    static let service = "com.erhai.face-unlock"
    static var account: String { NSUserName() }

    private static func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    static func save(password: String) throws {
        guard !password.isEmpty else {
            throw KeychainError.emptyPassword
        }
        var data = Data(password.utf8)
        defer {
            data.resetBytes(in: 0..<data.count)
        }

        // Remove any previous item first
        SecItemDelete(baseQuery() as CFDictionary)

        var query = baseQuery()
        query[kSecValueData as String] = data
        query[kSecAttrLabel as String] = "Erhai Face Unlock Password"
        // Readable while screen is locked (after first login since boot), no SEP required
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    static func load() -> String? {
        return loadWithStatus().0
    }

    static func loadWithStatus() -> (String?, OSStatus) {
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, var data = result as? Data else {
            return (nil, status)
        }
        defer {
            data.resetBytes(in: 0..<data.count)
        }
        return (String(data: data, encoding: .utf8), status)
    }

    static func exists() -> Bool {
        var query = baseQuery()
        query[kSecReturnAttributes as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }

    static func delete() -> Bool {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
