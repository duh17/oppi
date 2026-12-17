import Foundation
import Security

/// Secure storage for server credentials in the iOS Keychain.
///
/// Items are stored in the shared App Group keychain access group so
/// the widget extension can read them for Live Activity intent actions.
///
/// Reads fail closed through `PairedServerKeychain`: only `errSecItemNotFound`
/// means a server is absent.
enum KeychainService {
    /// Namespace and protection policy for a family of generic-password Keychain items.
    struct GenericPasswordScope {
        let service: String
        /// Nil stores items in the app's own default access group rather than a shared group.
        let accessGroup: String?
        let accessibility: CFString
    }

    /// Non-secret metadata read from `kSecReturnAttributes` (never requests `kSecValueData`).
    struct GenericPasswordMetadataRecord: Sendable, Equatable {
        let account: String
        let generic: Data?
    }

    private static let service = SharedConstants.keychainService
    private static let accessGroup = SharedConstants.keychainAccessGroup
    private static let serverAccountPrefix = SharedConstants.serverAccountPrefix
    private static var pairedServerScope: GenericPasswordScope {
        GenericPasswordScope(
            service: SharedConstants.keychainService,
            accessGroup: SharedConstants.keychainAccessGroup,
            accessibility: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        )
    }

    // MARK: - Generic Password Helpers

    /// Update a generic-password item in place, adding it only when absent.
    ///
    /// Never uses delete-before-add so concurrent readers never observe a missing
    /// window and a failed add cannot lose an existing secret.
    static func upsertGenericPassword(
        _ data: Data,
        account: String,
        genericMetadata: Data? = nil,
        in scope: GenericPasswordScope
    ) throws {
        let query = genericPasswordQuery(account: account, in: scope)
        var updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: scope.accessibility,
        ]
        if let genericMetadata {
            updateAttributes[kSecAttrGeneric as String] = genericMetadata
        }
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw KeychainError.saveFailed(updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = scope.accessibility
        if let genericMetadata {
            addQuery[kSecAttrGeneric as String] = genericMetadata
        }

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.saveFailed(addStatus)
        }
    }

    /// Read one generic-password item's payload. Fails closed: only `errSecItemNotFound`
    /// returns `nil`; any other non-success status throws `KeychainError.readFailed`.
    static func readGenericPassword(
        account: String,
        in scope: GenericPasswordScope
    ) throws -> Data? {
        var query = genericPasswordQuery(account: account, in: scope)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.readFailed(status)
        }
        guard let data = result as? Data else {
            throw KeychainError.readFailed(errSecDecode)
        }
        return data
    }

    /// List account names and `kSecAttrGeneric` metadata for all items in `scope`.
    /// Never sets `kSecReturnData`, so secret payloads never leave the Keychain.
    static func listGenericPasswordMetadata(
        in scope: GenericPasswordScope
    ) throws -> [GenericPasswordMetadataRecord] {
        var query = genericPasswordBaseQuery(in: scope)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return []
        }
        guard status == errSecSuccess else {
            throw KeychainError.readFailed(status)
        }
        guard let items = result as? [[String: Any]] else {
            throw KeychainError.readFailed(errSecDecode)
        }
        return items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String else { return nil }
            let generic = item[kSecAttrGeneric as String] as? Data
            return GenericPasswordMetadataRecord(account: account, generic: generic)
        }
    }

    /// Delete one generic-password item. Deleting a missing item succeeds.
    static func deleteGenericPassword(
        account: String,
        in scope: GenericPasswordScope
    ) throws {
        let status = SecItemDelete(genericPasswordQuery(account: account, in: scope) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.deleteFailed(status)
        }
    }

    private static func genericPasswordBaseQuery(in scope: GenericPasswordScope) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: scope.service,
            kSecAttrSynchronizable as String: false,
        ]
        if let accessGroup = scope.accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private static func genericPasswordQuery(
        account: String,
        in scope: GenericPasswordScope
    ) -> [String: Any] {
        var query = genericPasswordBaseQuery(in: scope)
        query[kSecAttrAccount as String] = account
        return query
    }

    // MARK: - Save / Delete

    /// Save a paired server to Keychain (shared access group).
    ///
    /// Update-in-place: the existing item is replaced via `SecItemUpdate`;
    /// `SecItemAdd` runs only when the item is genuinely absent. The
    /// delete-before-add pattern is avoided so a concurrent process never
    /// observes a window where the only stored record is missing.
    ///
    /// The write is serialized across processes with an advisory `flock` and
    /// merges the incoming `deviceCredential` against the latest stored record
    /// (freshest per-transport token wins), so a stale full-record writer in
    /// another process cannot roll back a token it never observed.
    static func saveServer(
        _ server: PairedServer,
        replacingStoredDeviceCredential: Bool = false
    ) throws {
        let container = try CrossProcessFileLock.appGroupContainer(
            identifier: SharedConstants.appGroupIdentifier
        )
        try CrossProcessFileLock.withLock(serverId: server.id, container: container) {
            try saveServerLocked(
                server,
                replacingStoredDeviceCredential: replacingStoredDeviceCredential
            )
        }
    }

    private static func saveServerLocked(
        _ server: PairedServer,
        replacingStoredDeviceCredential: Bool = false
    ) throws {
        var toWrite = server
        let account = serverAccount(for: server.id)
        if let latest = try loadServer(id: server.id),
           let stored = latest.deviceCredential {
            if let incoming = toWrite.deviceCredential {
                let merged = incoming.freshestMerge(with: stored)
                toWrite.deviceCredential = merged
                if !merged.accessToken.isEmpty {
                    toWrite.token = ""
                }
            } else if replacingStoredDeviceCredential {
                // User-initiated pair: persist the incoming token and drop the
                // stored at_ so a fresh dt_ is not pinned to a dead credential.
                toWrite.deviceCredential = nil
            } else {
                // A leftover dt_ writer must not wipe a replacement already
                // persisted by migrate. Keep the stored at_ and clear dt_.
                toWrite.deviceCredential = stored
                toWrite.token = ""
            }
        }

        let data = try JSONEncoder().encode(toWrite)
        try upsertGenericPassword(data, account: account, in: pairedServerScope)
    }

    /// Delete a paired server from Keychain (shared group).
    static func deleteServer(id: String) {
        let account = serverAccount(for: id)
        SecItemDelete(sharedQuery(account: account) as CFDictionary)
    }

    // periphery:ignore - used by ConnectionCoordinatorTests via @testable import
    /// Delete ALL server entries. Test use only.
    static func deleteAllServers() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: accessGroup,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - Load

    /// Load the paired servers named by the UserDefaults id index, one query
    /// per id. An id whose item is not found is skipped; the Keychain is never
    /// scanned for servers the index does not name, so a reinstall (index
    /// wiped, Keychain kept) pairs again.
    ///
    /// Throws `PairedServerKeychain.ReadFailed` when the device is locked or
    /// no item can be read. Another item's read failure skips that item and
    /// names it in `unreadableIds`.
    static func loadServers() throws -> PairedServerKeychain.Read<PairedServer> {
        syncUserDefaultsIndex()

        let ids = SharedConstants.sharedDefaults.stringArray(forKey: SharedConstants.pairedServerIdsKey)
            ?? UserDefaults.standard.stringArray(forKey: SharedConstants.pairedServerIdsKey)
            ?? []
        return try PairedServerKeychain.read(PairedServer.self, ids: ids)
    }

    /// Load a single server by fingerprint ID; nil only when it is not stored.
    static func loadServer(id: String) throws -> PairedServer? {
        try PairedServerKeychain.record(PairedServer.self, id: id)
    }

    // MARK: - Private Helpers

    /// Ensure the shared UserDefaults suite has the server ID index.
    /// Copies from standard defaults if missing.
    private static func syncUserDefaultsIndex() {
        let sharedDefaults = SharedConstants.sharedDefaults
        if sharedDefaults.stringArray(forKey: SharedConstants.pairedServerIdsKey) == nil,
           let legacyIds = UserDefaults.standard.stringArray(forKey: SharedConstants.pairedServerIdsKey) {
            sharedDefaults.set(legacyIds, forKey: SharedConstants.pairedServerIdsKey)
        }
    }

    private static func serverAccount(for id: String) -> String {
        "\(serverAccountPrefix)\(id)"
    }

    private static func sharedQuery(account: String) -> [String: Any] {
        genericPasswordQuery(account: account, in: pairedServerScope)
    }
}

enum KeychainError: LocalizedError, Equatable, Sendable {
    case saveFailed(OSStatus)
    case readFailed(OSStatus)
    case deleteFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .saveFailed(let status):
            return "Keychain save failed: \(status)"
        case .readFailed(let status):
            return "Keychain read failed: \(status)"
        case .deleteFailed(let status):
            return "Keychain delete failed: \(status)"
        }
    }
}
