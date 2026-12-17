import Foundation
import Security

/// Keychain-backed store for on-device Pi model-provider credentials.
///
/// Storage invariants:
/// - Generic password items (`kSecClassGenericPassword`), one item per `providerId`.
/// - `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and `kSecAttrSynchronizable = false`
///   so keys never sync via iCloud Keychain or migrate to another device.
/// - Stored in the app's own default Keychain access group (never the share-extension group).
/// - Uses `KeychainService`'s update-in-place and fail-closed read conventions.
/// - Non-secret metadata (`kind`, optional `expiresAt`) is stored in `kSecAttrGeneric` so
///   `list()` reads attributes only and never pulls `kSecValueData` out of the Keychain.
/// - Never logs, prints, or includes credential secrets in errors.
struct KeychainDeviceProviderCredentialStore: DeviceProviderCredentialStoring, Sendable {
    static let defaultService = "\(SharedConstants.keychainService).device-provider-credentials"

    /// The app's production store. Tests pass a unique `service`.
    static let app = Self(service: defaultService)

    let service: String

    private var scope: KeychainService.GenericPasswordScope {
        KeychainService.GenericPasswordScope(
            service: service,
            accessGroup: nil,
            accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )
    }

    init(service: String = defaultService) {
        self.service = service
    }

    func save(_ credential: DeviceProviderCredential, for providerId: String) throws {
        let normalizedId = try Self.normalizedProviderId(providerId)
        guard !credential.isEmpty else {
            throw DeviceCredentialStoreError.emptyCredential(providerId: normalizedId)
        }

        let secretData: Data
        let metadataData: Data
        do {
            let encoder = JSONEncoder()
            secretData = try encoder.encode(credential)
            let storedMetadata = StoredItemMetadata(
                kind: credential.kind,
                expiresAt: credential.metadata(providerId: normalizedId).expiresAt
            )
            metadataData = try encoder.encode(storedMetadata)
        } catch {
            throw DeviceCredentialStoreError.saveFailed(providerId: normalizedId, status: errSecParam)
        }

        do {
            try KeychainService.upsertGenericPassword(
                secretData,
                account: normalizedId,
                genericMetadata: metadataData,
                in: scope
            )
        } catch KeychainError.saveFailed(let status) {
            throw DeviceCredentialStoreError.saveFailed(providerId: normalizedId, status: status)
        } catch {
            throw DeviceCredentialStoreError.saveFailed(providerId: normalizedId, status: errSecInternalError)
        }
    }

    func read(for providerId: String) throws -> DeviceProviderCredential? {
        let normalizedId = try Self.normalizedProviderId(providerId)
        let data: Data?
        do {
            data = try KeychainService.readGenericPassword(account: normalizedId, in: scope)
        } catch KeychainError.readFailed(let status) {
            throw DeviceCredentialStoreError.readFailed(providerId: normalizedId, status: status)
        } catch {
            throw DeviceCredentialStoreError.readFailed(providerId: normalizedId, status: errSecInternalError)
        }

        guard let data else {
            return nil
        }
        guard let credential = try? JSONDecoder().decode(DeviceProviderCredential.self, from: data) else {
            throw DeviceCredentialStoreError.corruptCredential(providerId: normalizedId)
        }
        return credential
    }

    func delete(for providerId: String) throws {
        let normalizedId = try Self.normalizedProviderId(providerId)
        do {
            try KeychainService.deleteGenericPassword(account: normalizedId, in: scope)
        } catch KeychainError.deleteFailed(let status) {
            throw DeviceCredentialStoreError.deleteFailed(providerId: normalizedId, status: status)
        } catch {
            throw DeviceCredentialStoreError.deleteFailed(providerId: normalizedId, status: errSecInternalError)
        }
    }

    /// Returns metadata for all stored providers sorted by `providerId`.
    /// Reads Keychain attributes only (`kSecReturnAttributes`); never reads `kSecValueData`.
    func list() throws -> [DeviceProviderCredentialMetadata] {
        let records: [KeychainService.GenericPasswordMetadataRecord]
        do {
            records = try KeychainService.listGenericPasswordMetadata(in: scope)
        } catch KeychainError.readFailed(let status) {
            throw DeviceCredentialStoreError.listFailed(status: status)
        } catch {
            throw DeviceCredentialStoreError.listFailed(status: errSecInternalError)
        }

        let decoder = JSONDecoder()
        return records
            .map { record in
                guard let generic = record.generic,
                      let decoded = try? decoder.decode(StoredItemMetadata.self, from: generic) else {
                    // Keep undecodable entries visible to status/delete; reading the
                    // secret stays fail-closed in `read(for:)`.
                    return DeviceProviderCredentialMetadata(
                        providerId: record.account,
                        kind: .unknown,
                        expiresAt: nil
                    )
                }
                return DeviceProviderCredentialMetadata(
                    providerId: record.account,
                    kind: decoded.kind,
                    expiresAt: decoded.expiresAt
                )
            }
            .sorted { $0.providerId.localizedStandardCompare($1.providerId) == .orderedAscending }
    }

    private static func normalizedProviderId(_ providerId: String) throws -> String {
        let trimmed = providerId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DeviceCredentialStoreError.invalidProviderId
        }
        return trimmed
    }

    /// Non-secret payload stored in `kSecAttrGeneric`.
    private struct StoredItemMetadata: Codable {
        let kind: DeviceProviderCredentialKind
        let expiresAt: Int64?
    }
}
