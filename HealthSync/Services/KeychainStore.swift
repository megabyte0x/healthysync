import Foundation
import Security

protocol TokenProviding {
    func readUploadToken(id: UUID) throws -> String?
    func saveUploadToken(_ token: String, id: UUID) throws
    func deleteUploadToken(id: UUID) throws
    func readUploadAuthorizationKey() throws -> String?
    func saveUploadAuthorizationKey(_ key: String) throws
    func readHostedIngestToken() throws -> String?
    func readHostedAgentToken() throws -> String?
    func saveHostedAgentToken(_ token: String) throws
    func readPendingHostedWorkspace() throws -> HostedWorkspaceProvisioningResponse?
    func savePendingHostedWorkspace(_ workspace: HostedWorkspaceProvisioningResponse?) throws
}

enum KeychainError: LocalizedError {
    case unexpectedStatus(OSStatus)
    case invalidData

    var isDeviceLocked: Bool {
        guard case let .unexpectedStatus(status) = self else { return false }
        return status == errSecInteractionNotAllowed
    }

    var errorDescription: String? {
        switch self {
        case let .unexpectedStatus(status):
            "Keychain operation failed with status \(status)."
        case .invalidData:
            "Stored Keychain token is invalid."
        }
    }
}

/// Stores upload credentials in the Keychain as generic passwords of one service. The service
/// and account names are part of the stored data's contract and never change.
struct KeychainStore: TokenProviding {
    private let service = "com.megabyte0x.HealthSync"
    private let hostedIngestTokenAccount = "hostedIngestToken"
    private let hostedAgentTokenAccount = "hostedAgentToken"
    private let pendingHostedWorkspaceAccount = "pendingHostedWorkspace"

    func readUploadToken(id: UUID) throws -> String? {
        try readToken(account: "uploadToken.\(id.uuidString)")
    }

    func saveUploadToken(_ token: String, id: UUID) throws {
        try saveToken(token, account: "uploadToken.\(id.uuidString)")
    }

    func deleteUploadToken(id: UUID) throws {
        try deleteToken(account: "uploadToken.\(id.uuidString)")
    }

    func readUploadAuthorizationKey() throws -> String? {
        try readToken(account: "uploadAuthorizationKey")
    }

    func saveUploadAuthorizationKey(_ key: String) throws {
        try saveToken(key, account: "uploadAuthorizationKey")
    }

    func readHostedIngestToken() throws -> String? {
        try readToken(account: hostedIngestTokenAccount)
    }

    func readHostedAgentToken() throws -> String? {
        try readToken(account: hostedAgentTokenAccount)
    }

    func saveHostedAgentToken(_ token: String) throws {
        try saveToken(token, account: hostedAgentTokenAccount)
    }

    func readPendingHostedWorkspace() throws -> HostedWorkspaceProvisioningResponse? {
        guard let value = try readToken(account: pendingHostedWorkspaceAccount) else { return nil }
        return try JSONDecoder().decode(
            HostedWorkspaceProvisioningResponse.self, from: Data(value.utf8)
        )
    }

    func savePendingHostedWorkspace(_ workspace: HostedWorkspaceProvisioningResponse?) throws {
        guard let workspace else {
            try deleteToken(account: pendingHostedWorkspaceAccount)
            return
        }
        let data = try JSONEncoder().encode(workspace)
        try saveToken(String(decoding: data, as: UTF8.self), account: pendingHostedWorkspaceAccount)
    }

    /// Returns the stored token, or nil when the account has none. Every other Keychain status
    /// is an operating error, such as a locked device, and is thrown.
    private func readToken(account: String) throws -> String? {
        precondition(!account.isEmpty, "Every Keychain account name is non-empty")
        var query = baseQuery(account: account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        // The item's contents are external data: anything that is not UTF-8 text is rejected.
        guard let data = item as? Data else {
            throw KeychainError.invalidData
        }
        guard let token = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidData
        }
        return token
    }

    /// Adds the token, or replaces the stored one when the account already has a token.
    private func saveToken(_ token: String, account: String) throws {
        precondition(!account.isEmpty, "Every Keychain account name is non-empty")
        let data = Data(token.utf8)
        assert(data.count == token.utf8.count, "The stored bytes are the token's UTF-8 bytes")
        var attributes = baseQuery(account: account)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            try saveTokenUpdate(data, account: account)
            return
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    private func saveTokenUpdate(_ data: Data, account: String) throws {
        let query = baseQuery(account: account)
        let changes: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    /// Deletes the token. An account that has no token is already in the wanted state.
    private func deleteToken(account: String) throws {
        precondition(!account.isEmpty, "Every Keychain account name is non-empty")
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        if status == errSecItemNotFound {
            return
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    private func baseQuery(account: String) -> [String: Any] {
        assert(!service.isEmpty, "The Keychain service has a name")
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}
