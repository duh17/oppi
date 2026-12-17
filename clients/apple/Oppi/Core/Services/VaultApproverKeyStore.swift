import CryptoKit
import Foundation
import LocalAuthentication
import Security
import Synchronization

/// Persisted approver key record pinned to one vault broker id.
/// Stored in the app-private Keychain (`WhenPasscodeSetThisDeviceOnly`, outside the shared
/// extension access group). The phone NEVER accepts a new broker public key for an existing key.
struct VaultApproverRecord: Codable, Equatable, Sendable {
    let brokerKeyId: String
    let brokerPublicKeyB64: String
    let approverId: String
    let publicKeyX963B64: String
    /// Secure Enclave `dataRepresentation` bound to `.privateKeyUsage + .biometryCurrentSet`.
    let sealedPrivateKeyData: Data
    /// `LAContext.evaluatedPolicyDomainState` captured at key creation to detect Face ID changes.
    let biometryDomainState: Data?
    let label: String
    let createdAt: Date
    var invalidated: Bool
}

/// Current local approver state for a paired server.
enum VaultApproverKeyHealth: Equatable, Sendable {
    case unsupportedPlatform
    case notEnrolled
    case active(VaultApproverRecord)
    case invalidated(VaultApproverRecord, reason: String)
}

/// Output of generating a new enrollment key `P` bound to a fetched broker key `B`.
/// Kept strictly separate from active approver records until the owner confirms on the phone
/// that the Mac printed `Approver enrolled: <approverId>`.
struct VaultEnrollmentCandidate: Codable, Equatable, Sendable {
    let record: VaultApproverRecord
    let enrollmentCode: String
    let adminCommand: String
}

/// Typed result of probing biometric policy availability without prompting the user.
/// Distinguishes temporary/recoverable states (`.lockedOut`, `.unavailable`) from permanent
/// biometry-set changes or unenrollment so transient lockouts never invalidate an approver key.
enum VaultBiometryProbe: Equatable, Sendable {
    case available(Data?)
    case lockedOut
    case unavailable
    case unenrolled
}

/// Signed approval response ready for `POST /vault/approvals/approve`.
struct VaultApprovalSignature: Equatable, Sendable {
    let id: String
    let approverId: String
    let signatureB64: String
}

enum VaultApproverKeyError: Error, Equatable, LocalizedError, Sendable {
    case unsupportedPlatform
    case secureEnclaveUnavailable
    case biometryUnavailable
    case biometryLockedOut
    case accessControlFailed
    case keychain(OSStatus)
    case notEnrolled
    case noPendingEnrollment
    case keyInvalidated
    case foreignBrokerKey
    case signingCancelled
    case signingFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            "Vault approver enrollment is only available on iPhone and iPad."
        case .secureEnclaveUnavailable:
            "This device does not have a Secure Enclave available for a vault approver key."
        case .biometryUnavailable:
            "Face ID or Touch ID is currently unavailable. Check Face ID permissions in Settings and try again."
        case .biometryLockedOut:
            "Face ID or Touch ID is temporarily locked out. Unlock this device with your passcode and try again."
        case .accessControlFailed:
            "Could not create biometric Secure Enclave access control."
        case .keychain(let status):
            "Keychain error (\(status)) while accessing the vault approver key."
        case .notEnrolled:
            "This device is not enrolled as a vault approver for this server."
        case .noPendingEnrollment:
            "No matching pending enrollment candidate was found. Generate a new enrollment code to continue."
        case .keyInvalidated:
            "Face ID changed and invalidated this device's approver key. Re-enroll on your Mac."
        case .foreignBrokerKey:
            "Refusing to sign: the request's broker id does not match this device's pinned broker key."
        case .signingCancelled:
            "Face ID authentication was cancelled."
        case .signingFailed(let detail):
            "Could not sign approval: \(detail)"
        }
    }
}

/// App-private Keychain storage seam (in-memory in tests, private app Keychain in production).
protocol VaultApproverRecordStorage: Sendable {
    func loadRecord(forBrokerKeyId brokerKeyId: String) throws -> VaultApproverRecord?
    func saveRecord(_ record: VaultApproverRecord) throws
    func deleteRecord(forBrokerKeyId brokerKeyId: String) throws
    func loadBrokerKeyId(forServerId serverId: String) throws -> String?
    func saveBrokerKeyId(_ brokerKeyId: String, forServerId serverId: String) throws
    func deleteBrokerKeyId(forServerId serverId: String) throws
    func loadPendingCandidate(forServerId serverId: String) throws -> VaultEnrollmentCandidate?
    func savePendingCandidate(_ candidate: VaultEnrollmentCandidate, forServerId serverId: String) throws
    func deletePendingCandidate(forServerId serverId: String) throws
}

/// App-private Keychain storage: `kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly` and explicitly
/// OUTSIDE `SharedConstants.keychainAccessGroup` so extensions cannot reach the approver key.
struct KeychainVaultApproverStorage: VaultApproverRecordStorage {
    private static let recordPrefix = "oppi.vault-approver.v1."
    private static let serverLinkPrefix = "oppi.vault-approver.server.v1."
    private static let pendingCandidatePrefix = "oppi.vault-approver.pending.v1."

    func loadRecord(forBrokerKeyId brokerKeyId: String) throws -> VaultApproverRecord? {
        guard let data = try loadRaw(account: "\(Self.recordPrefix)\(brokerKeyId)") else { return nil }
        return try JSONDecoder().decode(VaultApproverRecord.self, from: data)
    }

    func saveRecord(_ record: VaultApproverRecord) throws {
        let data = try JSONEncoder().encode(record)
        try saveRaw(data, account: "\(Self.recordPrefix)\(record.brokerKeyId)")
    }

    func deleteRecord(forBrokerKeyId brokerKeyId: String) throws {
        try deleteRaw(account: "\(Self.recordPrefix)\(brokerKeyId)")
    }

    func loadBrokerKeyId(forServerId serverId: String) throws -> String? {
        guard let data = try loadRaw(account: "\(Self.serverLinkPrefix)\(serverId)") else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func saveBrokerKeyId(_ brokerKeyId: String, forServerId serverId: String) throws {
        try saveRaw(Data(brokerKeyId.utf8), account: "\(Self.serverLinkPrefix)\(serverId)")
    }

    func deleteBrokerKeyId(forServerId serverId: String) throws {
        try deleteRaw(account: "\(Self.serverLinkPrefix)\(serverId)")
    }

    func loadPendingCandidate(forServerId serverId: String) throws -> VaultEnrollmentCandidate? {
        guard let data = try loadRaw(account: "\(Self.pendingCandidatePrefix)\(serverId)") else { return nil }
        return try JSONDecoder().decode(VaultEnrollmentCandidate.self, from: data)
    }

    func savePendingCandidate(_ candidate: VaultEnrollmentCandidate, forServerId serverId: String) throws {
        let data = try JSONEncoder().encode(candidate)
        try saveRaw(data, account: "\(Self.pendingCandidatePrefix)\(serverId)")
    }

    func deletePendingCandidate(forServerId serverId: String) throws {
        try deleteRaw(account: "\(Self.pendingCandidatePrefix)\(serverId)")
    }

    private func deleteRaw(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw VaultApproverKeyError.keychain(status)
        }
    }

    private func baseQuery(account: String) -> [String: Any] {
        // Deliberately omit kSecAttrAccessGroup so items stay private to the main app target.
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SharedConstants.keychainService,
            kSecAttrAccount as String: account,
        ]
    }

    private func loadRaw(account: String) throws -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw VaultApproverKeyError.keychain(status)
        }
        return result as? Data
    }

    private func saveRaw(_ data: Data, account: String) throws {
        let updateStatus = SecItemUpdate(
            baseQuery(account: account) as CFDictionary,
            [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
            ] as CFDictionary
        )
        if updateStatus == errSecSuccess { return }
        if updateStatus == errSecItemNotFound {
            var add = baseQuery(account: account)
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw VaultApproverKeyError.keychain(addStatus)
            }
            return
        }
        throw VaultApproverKeyError.keychain(updateStatus)
    }
}

/// Manages the Secure Enclave–only, Face ID–gated vault approver key.
///
/// Security invariants:
/// - Secure Enclave ONLY: never falls back to a software key.
/// - Access control: `.privateKeyUsage + .biometryCurrentSet` with `WhenPasscodeSetThisDeviceOnly`
///   (no passcode fallback, outside the shared extension access group).
/// - Fresh `LAContext` per signature, invalidated immediately after use; never uses
///   `SSHApprovalCache` or `AppLockService`.
/// - Hidden and refused on Mac Catalyst.
final class VaultApproverKeyStore: Sendable {
    static let shared = VaultApproverKeyStore()

    private static let recentSealedDigestTTL: TimeInterval = 15 * 60
    private static let maxRecentSealedDigestsPerServer = 32

    private struct LocalSealedDigestEntry: Sendable {
        let digest: String
        let recordedAt: Date
    }

    private let storage: any VaultApproverRecordStorage
    private let biometryProbe: @Sendable () -> VaultBiometryProbe
    private let isEnclaveAvailable: @Sendable () -> Bool
    private let recentSealedDigests = Mutex<[String: [LocalSealedDigestEntry]]>([:])

    init(
        storage: any VaultApproverRecordStorage = KeychainVaultApproverStorage(),
        isEnclaveAvailable: @escaping @Sendable () -> Bool = { SecureEnclave.isAvailable },
        biometryProbe: @escaping @Sendable () -> VaultBiometryProbe = {
            VaultApproverKeyStore.probeBiometry()
        }
    ) {
        self.storage = storage
        self.isEnclaveAvailable = isEnclaveAvailable
        self.biometryProbe = biometryProbe
    }

    static var isPlatformSupported: Bool {
        PlatformCapabilities.vaultPhoneApprover
    }

    /// Inspect local confirmed approver health without prompting Face ID. Detects real biometry
    /// set changes proactively via `LAContext.evaluatedPolicyDomainState` without invalidating on
    /// transient states such as `.biometryLockout` or temporarily disabled Face ID permission.
    ///
    /// Never returns an unconfirmed pending enrollment candidate.
    func keyHealth(forServerId serverId: String) -> VaultApproverKeyHealth {
        guard Self.isPlatformSupported else { return .unsupportedPlatform }
        guard let brokerKeyId = try? storage.loadBrokerKeyId(forServerId: serverId),
              let record = try? storage.loadRecord(forBrokerKeyId: brokerKeyId) else {
            return .notEnrolled
        }
        if record.invalidated {
            return .invalidated(
                record,
                reason: "Face ID changed and invalidated this key. Re-enroll on your Mac."
            )
        }
        switch biometryProbe() {
        case .unenrolled:
            return .invalidated(
                record,
                reason: "Face ID or passcode is no longer set up on this device. Re-enroll on your Mac."
            )
        case .available(let currentState):
            if let savedState = record.biometryDomainState,
               let currentState,
               currentState != savedState {
                return .invalidated(
                    record,
                    reason: "Face ID changed on this device. Re-enroll on your Mac."
                )
            }
            return .active(record)
        case .lockedOut, .unavailable:
            // Temporary lockout or toggled permission does NOT invalidate a Secure Enclave key.
            return .active(record)
        }
    }

    /// Load an unconfirmed enrollment candidate for `serverId`, if one is waiting for Mac confirmation.
    func pendingEnrollmentCandidate(forServerId serverId: String) -> VaultEnrollmentCandidate? {
        guard Self.isPlatformSupported else { return nil }
        return try? storage.loadPendingCandidate(forServerId: serverId)
    }

    /// Save an unconfirmed candidate ONLY in the separate pending slot (after the broker accepted
    /// `enrollCandidate`). Never overwrites any existing confirmed active record.
    func savePendingEnrollmentCandidate(
        _ candidate: VaultEnrollmentCandidate,
        forServerId serverId: String
    ) throws {
        guard Self.isPlatformSupported else {
            throw VaultApproverKeyError.unsupportedPlatform
        }
        try storage.savePendingCandidate(candidate, forServerId: serverId)
    }

    /// Discard any unconfirmed pending candidate without touching the active record.
    func discardPendingEnrollmentCandidate(forServerId serverId: String) {
        try? storage.deletePendingCandidate(forServerId: serverId)
    }

    /// Forget only the local approver record and server link for `serverId`. Never touches the
    /// server or other servers' records.
    func forgetApproverKey(forServerId serverId: String) throws {
        guard Self.isPlatformSupported else {
            throw VaultApproverKeyError.unsupportedPlatform
        }
        if let brokerKeyId = try storage.loadBrokerKeyId(forServerId: serverId) {
            try storage.deleteRecord(forBrokerKeyId: brokerKeyId)
        }
        try storage.deleteBrokerKeyId(forServerId: serverId)
        try? storage.deletePendingCandidate(forServerId: serverId)
        recentSealedDigests.withLock { store in
            _ = store.removeValue(forKey: serverId)
        }
    }

    /// Remember a `sealedDigest` created by this device for `serverId` so the phone only signs
    /// `sealed_put` requests whose ciphertext it sealed itself.
    func recordLocalSealedDigest(_ digest: String, forServerId serverId: String, now: Date = Date()) {
        recentSealedDigests.withLock { store in
            let cutoff = now.addingTimeInterval(-Self.recentSealedDigestTTL)
            var entries = (store[serverId] ?? []).filter { $0.recordedAt >= cutoff && $0.digest != digest }
            entries.append(LocalSealedDigestEntry(digest: digest, recordedAt: now))
            if entries.count > Self.maxRecentSealedDigestsPerServer {
                entries.removeFirst(entries.count - Self.maxRecentSealedDigestsPerServer)
            }
            store[serverId] = entries
        }
    }

    /// Return the set of recent `sealedDigest` values sealed by this device for `serverId`.
    func localSealedDigests(forServerId serverId: String, now: Date = Date()) -> Set<String> {
        recentSealedDigests.withLock { store in
            let cutoff = now.addingTimeInterval(-Self.recentSealedDigestTTL)
            let fresh = (store[serverId] ?? []).filter { $0.recordedAt >= cutoff }
            store[serverId] = fresh
            return Set(fresh.map(\.digest))
        }
    }

    /// Remove a tracked `sealedDigest` once approved or failed before submission.
    func consumeLocalSealedDigest(_ digest: String, forServerId serverId: String) {
        recentSealedDigests.withLock { store in
            guard var entries = store[serverId] else { return }
            entries.removeAll { $0.digest == digest }
            store[serverId] = entries
        }
    }

    /// Promote the pending enrollment candidate to active ONLY after the owner confirms on the
    /// phone that the Mac printed `Approver enrolled: <approverId>`.
    @discardableResult
    func confirmEnrollmentCandidate(
        forServerId serverId: String,
        expectedApproverId: String
    ) throws -> VaultApproverRecord {
        guard Self.isPlatformSupported else {
            throw VaultApproverKeyError.unsupportedPlatform
        }
        guard let pending = try storage.loadPendingCandidate(forServerId: serverId),
              pending.record.approverId == expectedApproverId else {
            throw VaultApproverKeyError.noPendingEnrollment
        }
        try storage.saveRecord(pending.record)
        try storage.saveBrokerKeyId(pending.record.brokerKeyId, forServerId: serverId)
        try? storage.deletePendingCandidate(forServerId: serverId)
        return pending.record
    }

    /// Create a brand-new Secure Enclave key `P` (biometryCurrentSet, no passcode fallback)
    /// bound to the fetched broker key `B`. Restarting enrollment always generates a fresh `P`
    /// and never binds an existing `P` to a different broker key.
    ///
    /// Does NOT write to Keychain: callers must submit `enrollCandidate` first, save the result
    /// via `savePendingEnrollmentCandidate`, and promote it only via `confirmEnrollmentCandidate`
    /// once the owner verifies the Mac's `Approver enrolled: <approverId>` output.
    func createEnrollmentKey(
        serverId: String,
        brokerKey: VaultBrokerKeyResponse,
        label: String
    ) throws -> VaultEnrollmentCandidate {
        guard Self.isPlatformSupported else {
            throw VaultApproverKeyError.unsupportedPlatform
        }
        guard isEnclaveAvailable() else {
            throw VaultApproverKeyError.secureEnclaveUnavailable
        }
        guard let brokerPublicKey = Data(base64Encoded: brokerKey.publicKeyB64) else {
            throw VaultApprovalCryptoError.invalidBrokerPublicKey
        }
        let derivedBrokerId = try VaultApprovalCrypto.brokerKeyId(forPublicKey: brokerPublicKey)
        guard derivedBrokerId == brokerKey.brokerKeyId else {
            throw VaultApprovalCryptoError.brokerKeyIdMismatch
        }
        let domainState: Data
        switch biometryProbe() {
        case .available(let state):
            guard let state else {
                throw VaultApproverKeyError.biometryUnavailable
            }
            domainState = state
        case .lockedOut:
            throw VaultApproverKeyError.biometryLockedOut
        case .unavailable, .unenrolled:
            throw VaultApproverKeyError.biometryUnavailable
        }

        var accessError: Unmanaged<CFError>?
        guard let accessControl = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
            [.privateKeyUsage, .biometryCurrentSet],
            &accessError
        ) else {
            throw VaultApproverKeyError.accessControlFailed
        }

        let privateKey: SecureEnclave.P256.Signing.PrivateKey
        do {
            privateKey = try SecureEnclave.P256.Signing.PrivateKey(accessControl: accessControl)
        } catch {
            throw VaultApproverKeyError.signingFailed(error.localizedDescription)
        }

        let publicKeyX963 = privateKey.publicKey.x963Representation
        let approverId = try VaultApprovalCrypto.approverId(forPublicKeyX963: publicKeyX963)
        let code = try VaultApprovalCrypto.enrollmentCode(
            brokerPublicKey: brokerPublicKey,
            candidatePublicKeyX963: publicKeyX963
        )
        let sanitizedLabel = Self.sanitizeDeviceLabel(label)
        let record = VaultApproverRecord(
            brokerKeyId: brokerKey.brokerKeyId,
            brokerPublicKeyB64: brokerKey.publicKeyB64,
            approverId: approverId,
            publicKeyX963B64: publicKeyX963.base64EncodedString(),
            sealedPrivateKeyData: privateKey.dataRepresentation,
            biometryDomainState: domainState,
            label: sanitizedLabel,
            createdAt: Date(),
            invalidated: false
        )

        return VaultEnrollmentCandidate(
            record: record,
            enrollmentCode: code,
            adminCommand: VaultApprovalCrypto.enrollmentAdminCommand(code: code)
        )
    }

    /// Sign the broker's exact approval payload bytes using a fresh `LAContext` evaluated with
    /// biometrics only (never `SSHApprovalCache`, never `appUnlock`, never passcode fallback).
    func signApproval(
        _ validated: ValidatedVaultApproval,
        forServerId serverId: String
    ) async throws -> VaultApprovalSignature {
        guard Self.isPlatformSupported else {
            throw VaultApproverKeyError.unsupportedPlatform
        }
        guard isEnclaveAvailable() else {
            throw VaultApproverKeyError.secureEnclaveUnavailable
        }
        guard let brokerKeyId = try storage.loadBrokerKeyId(forServerId: serverId),
              var record = try storage.loadRecord(forBrokerKeyId: brokerKeyId) else {
            throw VaultApproverKeyError.notEnrolled
        }
        guard validated.payload.broker == record.brokerKeyId else {
            throw VaultApproverKeyError.foreignBrokerKey
        }
        if record.invalidated {
            throw VaultApproverKeyError.keyInvalidated
        }
        switch biometryProbe() {
        case .lockedOut:
            throw VaultApproverKeyError.biometryLockedOut
        case .unavailable:
            throw VaultApproverKeyError.biometryUnavailable
        case .unenrolled:
            record.invalidated = true
            try? storage.saveRecord(record)
            throw VaultApproverKeyError.keyInvalidated
        case .available(let currentState):
            if let savedState = record.biometryDomainState,
               let currentState,
               currentState != savedState {
                record.invalidated = true
                try? storage.saveRecord(record)
                throw VaultApproverKeyError.keyInvalidated
            }
        }

        // Fresh LAContext per signature, zero reuse window, biometrics only, invalidated on exit.
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        context.localizedFallbackTitle = ""
        let reason = "Approve vault request: \(validated.title)"
        context.localizedReason = reason
        defer { context.invalidate() }

        do {
            try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)
        } catch let laError as LAError {
            switch laError.code {
            case .userCancel, .appCancel, .systemCancel:
                throw VaultApproverKeyError.signingCancelled
            case .biometryLockout:
                throw VaultApproverKeyError.biometryLockedOut
            case .biometryNotAvailable:
                throw VaultApproverKeyError.biometryUnavailable
            case .biometryNotEnrolled, .passcodeNotSet:
                record.invalidated = true
                try? storage.saveRecord(record)
                throw VaultApproverKeyError.keyInvalidated
            default:
                throw VaultApproverKeyError.signingFailed(laError.localizedDescription)
            }
        } catch {
            throw VaultApproverKeyError.signingFailed(error.localizedDescription)
        }

        do {
            let privateKey = try SecureEnclave.P256.Signing.PrivateKey(
                dataRepresentation: record.sealedPrivateKeyData,
                authenticationContext: context
            )
            // CryptoKit hashes payloadBytes with SHA-256 and returns raw 64-byte IEEE P1363 r||s.
            let signature = try privateKey.signature(for: validated.payloadBytes).rawRepresentation
            return VaultApprovalSignature(
                id: validated.id,
                approverId: record.approverId,
                signatureB64: signature.base64EncodedString()
            )
        } catch {
            if Self.looksLikeKeyInvalidation(error) {
                record.invalidated = true
                try? storage.saveRecord(record)
                throw VaultApproverKeyError.keyInvalidated
            }
            throw VaultApproverKeyError.signingFailed(error.localizedDescription)
        }
    }

    static func looksLikeKeyInvalidation(_ error: any Error) -> Bool {
        if let cryptoError = error as? CryptoKitError {
            if case .authenticationFailure = cryptoError { return true }
        }
        let nsError = error as NSError
        if nsError.domain == NSOSStatusErrorDomain {
            let status = OSStatus(nsError.code)
            return status == errSecItemNotFound
                || status == errSecAuthFailed
                || status == errSecInteractionNotAllowed
        }
        if nsError.domain == LAError.errorDomain {
            let code = LAError.Code(rawValue: nsError.code)
            return code == .biometryNotEnrolled
                || code == .passcodeNotSet
                || code == .invalidContext
        }
        return false
    }

    static func probeBiometry() -> VaultBiometryProbe {
        let context = LAContext()
        var error: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            return .available(context.domainState.biometry.stateHash)
        }
        guard let nsError = error,
              nsError.domain == LAError.errorDomain,
              let code = LAError.Code(rawValue: nsError.code) else {
            return .unavailable
        }
        switch code {
        case .biometryLockout:
            return .lockedOut
        case .biometryNotEnrolled, .passcodeNotSet:
            return .unenrolled
        default:
            return .unavailable
        }
    }

    private static func sanitizeDeviceLabel(_ raw: String) -> String {
        let ascii = raw.unicodeScalars.filter { $0.value >= 0x20 && $0.value <= 0x7E }
        let trimmed = String(String.UnicodeScalarView(ascii))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "iOS Approver" }
        return String(trimmed.prefix(64))
    }
}
