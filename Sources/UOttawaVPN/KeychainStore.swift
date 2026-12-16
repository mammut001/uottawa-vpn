import Foundation
import LocalAuthentication
import Security
import VPNCore

/// One generic-password item in the login Keychain. Reading the password is gated by
/// `LAContext` (Touch ID, or the Mac password).
struct KeychainStore: CredentialStore {
    private let service = "io.github.mammut001.uottawavpn"

    private var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
    }

    func savedUsername() -> String? {
        // Attributes only: this does not touch the secret and never prompts.
        var query = baseQuery
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnAttributes as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let attributes = item as? [String: Any] else { return nil }
        return attributes[kSecAttrAccount as String] as? String
    }

    func load(reason: String) async throws -> Credential {
        let context = LAContext()
        do {
            let ok = try await withTaskCancellationHandler {
                try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            } onCancel: {
                context.invalidate()
            }
            guard ok else { throw CredentialError.cancelled }
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel: throw CredentialError.cancelled
            default: throw CredentialError.unavailable
            }
        }

        var query = baseQuery
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecUserCanceled { throw CredentialError.cancelled }
        guard status == errSecSuccess,
              let attributes = item as? [String: Any],
              let username = attributes[kSecAttrAccount as String] as? String,
              let data = attributes[kSecValueData as String] as? Data,
              let password = String(data: data, encoding: .utf8)
        else { throw CredentialError.unavailable }
        let server = (attributes[kSecAttrComment as String] as? String).flatMap(VPNServer.init(rawValue:))
        return Credential(server: server ?? .students, username: username, password: password)
    }

    func save(_ credential: Credential) throws {
        try delete()
        var query = baseQuery
        query[kSecAttrAccount as String] = credential.username
        query[kSecAttrLabel as String] = "uOttawa VPN"
        query[kSecAttrComment as String] = credential.server.rawValue
        query[kSecValueData as String] = Data(credential.password.utf8)
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw CredentialError.unavailable }
    }

    func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialError.unavailable }
    }
}
