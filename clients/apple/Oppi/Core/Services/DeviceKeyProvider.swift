import CryptoKit
import Foundation

/// Loads or creates the device signing key exactly once per process.
///
/// The private key material is non-exportable when the Secure Enclave is
/// available and otherwise Keychain-sealed. It is never persisted alongside the
/// server credential — `DeviceKeyStore` owns it solely.
final class DeviceKeyProvider: @unchecked Sendable {
    static let shared = DeviceKeyProvider()

    private let lock = NSLock()
    private let localStorageFactory: (@Sendable (String) -> any DeviceKeySealedStorage)?
    private let useEnclaveProvider: @Sendable () -> Bool
    private var cached: (any DeviceKey)?
    private var cachedLocal: [String: any DeviceKey] = [:]

    init(
        localStorageFactory: (@Sendable (String) -> any DeviceKeySealedStorage)? = nil,
        useEnclave: @escaping @Sendable () -> Bool = { SecureEnclave.isAvailable }
    ) {
        self.localStorageFactory = localStorageFactory
        self.useEnclaveProvider = useEnclave
    }

    func loadOrCreate() throws -> any DeviceKey {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let container = try CrossProcessFileLock.appGroupContainer(
            identifier: SharedConstants.appGroupIdentifier
        )
        let key = try DeviceKeyStore.loadOrCreateShared(
            storage: KeychainDeviceKeyStorage(account: KeychainDeviceKeyStorage.defaultAccount),
            useEnclave: { SecureEnclave.isAvailable },
            lockContainer: container,
            lockId: "device-key-v1"
        )
        cached = key
        return key
    }

    /// Load or create the per-server local Secure Enclave / Keychain key
    /// (`oppi.device-key.local.<serverFingerprint>`). Never shares the
    /// install-wide key used for remote servers.
    func loadOrCreateLocal(serverFingerprint: String) throws -> any DeviceKey {
        let normalized = serverFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw DeviceKeyStoreError.sealedDataCorrupt
        }
        lock.lock()
        defer { lock.unlock() }
        if let existing = cachedLocal[normalized] { return existing }
        if let localStorageFactory {
            let key = try DeviceKeyStore.loadOrCreate(
                storage: localStorageFactory(normalized),
                useEnclave: useEnclaveProvider
            )
            cachedLocal[normalized] = key
            return key
        }
        #if DEBUG
        if UnixSocketURL.debugDataDirOverride() != nil {
            let key = DeviceKeyStore.generateCandidate(useEnclave: { false }).key
            cachedLocal[normalized] = key
            return key
        }
        #endif
        let container = try CrossProcessFileLock.appGroupContainer(
            identifier: SharedConstants.appGroupIdentifier
        )
        let key = try DeviceKeyStore.loadOrCreateShared(
            storage: KeychainDeviceKeyStorage(
                account: KeychainDeviceKeyStorage.localAccount(for: normalized)
            ),
            useEnclave: useEnclaveProvider,
            lockContainer: container,
            lockId: Self.localLockId(for: normalized)
        )
        cachedLocal[normalized] = key
        return key
    }

    func loadOrCreate(serverId: String?, isLocalUnix: Bool) throws -> any DeviceKey {
        if isLocalUnix {
            guard let serverId, !serverId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DeviceKeyStoreError.sealedDataCorrupt
            }
            return try loadOrCreateLocal(serverFingerprint: serverId)
        }
        return try loadOrCreate()
    }

    /// Generate a candidate replacement local key WITHOUT writing it to Keychain
    /// or replacing the cached active key yet. Commit it with `commitRotatedLocalKey`
    /// only after `/auth/local-enroll` succeeds.
    func prepareRotatedLocalKey(serverFingerprint: String) throws -> DeviceKeyStore.PendingDeviceKey {
        let normalized = serverFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw DeviceKeyStoreError.sealedDataCorrupt
        }
        #if DEBUG
        if localStorageFactory == nil, UnixSocketURL.debugDataDirOverride() != nil {
            return DeviceKeyStore.generateCandidate(useEnclave: { false })
        }
        #endif
        return DeviceKeyStore.generateCandidate(useEnclave: useEnclaveProvider)
    }

    /// Commit a previously prepared candidate local key to Keychain and cache.
    func commitRotatedLocalKey(
        _ candidate: DeviceKeyStore.PendingDeviceKey,
        serverFingerprint: String
    ) throws {
        let normalized = serverFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw DeviceKeyStoreError.sealedDataCorrupt
        }
        lock.lock()
        defer { lock.unlock() }
        if let localStorageFactory {
            try DeviceKeyStore.commitCandidate(candidate, storage: localStorageFactory(normalized))
            cachedLocal[normalized] = candidate.key
            return
        }
        #if DEBUG
        if UnixSocketURL.debugDataDirOverride() != nil {
            cachedLocal[normalized] = candidate.key
            return
        }
        #endif
        let container = try CrossProcessFileLock.appGroupContainer(
            identifier: SharedConstants.appGroupIdentifier
        )
        try DeviceKeyStore.commitCandidateShared(
            candidate,
            storage: KeychainDeviceKeyStorage(
                account: KeychainDeviceKeyStorage.localAccount(for: normalized)
            ),
            lockContainer: container,
            lockId: Self.localLockId(for: normalized)
        )
        cachedLocal[normalized] = candidate.key
    }

    private static func localLockId(for serverFingerprint: String) -> String {
        let digest = SHA256.hash(data: Data(serverFingerprint.utf8))
        let hexPrefix = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return "local-device-key-\(hexPrefix)"
    }
}
