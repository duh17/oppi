import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// The key this device signs approvals with, and nothing else. The device key (`DeviceKeyStore`) signs without asking
/// anybody, so it proves the device and not its owner; this one is made in the Secure Enclave so that iOS releases it only
/// for a face, a fingerprint or the passcode, each time anew. One for all servers: what is signed names its server.
///
/// A device without a Secure Enclave or a passcode has none: there is no weaker one to fall back to. The simulator keeps a
/// key in software and asks all the same.
@MainActor
struct ApprovalKeyStore {
    enum Failure: Error, Equatable {
        case cancelled
        /// The person wasn't recognized, or the system refused.
        case notConfirmed
        case noPasscode
        /// The key that was here is gone for good, and none may be made in its place.
        case gone
        /// The key can't be made, or read, here.
        case unavailable
    }

    /// How a key is made and brought back, with what is kept of it.
    struct Maker {
        var make: @MainActor (LAContext) throws -> (any DeviceKey, Data)
        var restore: @MainActor (Data, LAContext) throws -> any DeviceKey

        #if targetEnvironment(simulator)
        static let device = Self(
            make: { _ in
                let key = P256.Signing.PrivateKey()
                return (FallbackP256DeviceKey(privateKey: key), key.rawRepresentation)
            },
            restore: { kept, _ in FallbackP256DeviceKey(privateKey: try P256.Signing.PrivateKey(rawRepresentation: kept)) }
        )
        #else
        static let device = Self(
            make: { context in
                guard SecureEnclave.isAvailable, let access = SecAccessControlCreateWithFlags(
                    nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, [.privateKeyUsage, .userPresence], nil
                ) else { throw Failure.unavailable }
                let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access, authenticationContext: context)
                return (EnclaveP256DeviceKey(privateKey: key), key.dataRepresentation)
            },
            restore: { kept, context in
                EnclaveP256DeviceKey(privateKey: try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: kept, authenticationContext: context))
            }
        )
        #endif
    }

    private static let account = "key.v1"

    /// Of this app alone, not of its extensions.
    var keychain: any SSHCredentialStoring = SSHKeychain(service: "\(AppIdentifiers.subsystem).approvals.private.v1")
    var maker = Maker.device
    /// Whether the device has a passcode at all: without one iOS keeps no such key.
    var hasPasscode: @MainActor () -> Bool = { DeviceOwnerAuthentication.availability() != .noPasscode }
    var ask: @MainActor (String, LAContext) async -> DeviceOwnerAuthentication.Outcome = {
        await AppLockService.shared.confirmOwner(reason: $0, context: $1)
    }

    /// The thumbprint of the key that is here, without asking anybody; nil when there is none, or its passcode is gone.
    func thumbprint() throws -> String? {
        let context = LAContext()
        context.interactionNotAllowed = true
        return try key(using: context)?.publicKey.thumbprint
    }

    /// Asks for the person with `reason`, then lends `use` the key, which signs without asking again until `use` returns. No later
    /// call takes over that yes. `creating`: makes the key when there is none; else having none is `gone`.
    func released<Value>(for reason: String, creating: Bool, _ use: (any DeviceKey) async throws -> Value) async throws -> Value {
        let context = LAContext()
        defer { context.invalidate() }
        let outcome = await withTaskCancellationHandler { await ask(reason, context) } onCancel: { context.invalidate() }
        switch outcome {
        case .success: break
        case .cancelled: throw Failure.cancelled
        case .failed: throw Failure.notConfirmed
        case .unavailable: throw Failure.noPasscode
        }
        try Task.checkCancellation()
        // Nothing below asks a second time: what this yes doesn't release fails.
        context.interactionNotAllowed = true
        if let key = try key(using: context), try works(key) { return try await use(key) }
        guard creating else { throw Failure.gone }
        let (key, sealed): (any DeviceKey, Data)
        do { (key, sealed) = try maker.make(context) } catch { throw Failure.unavailable }
        try keep(sealed)
        return try await use(key)
    }

    /// Whether `key` signs; false when it is gone for good, which only a signature may tell.
    private func works(_ key: any DeviceKey) throws -> Bool {
        do {
            _ = try key.sign(Data("oppi-approval-key-check".utf8))
            return true
        } catch { return try gone(error) != nil }
    }

    /// The key that is here; nil when there is none, or it is gone for good.
    private func key(using context: LAContext) throws -> (any DeviceKey)? {
        guard let kept = try kept() else { return nil }
        do { return try maker.restore(kept, context) } catch { return try gone(error) }
    }

    /// Nil when `error` says that the key is gone for good, with the passcode it was made under. Any other fault may pass, and
    /// must not cost the key, which other servers know too.
    private func gone(_ error: any Error) throws -> (any DeviceKey)? {
        guard SSHIdentityKeyStoreError.securityStatus(error) == errSecItemNotFound else { throw Failure.unavailable }
        return nil
    }

    private func kept() throws -> Data? {
        do { return try keychain.load(account: Self.account, requirePresence: false, authenticationContext: nil) } catch { throw Failure.unavailable }
    }

    private func keep(_ data: Data) throws {
        do { try keychain.save(data, account: Self.account, requirePresence: false) } catch { throw Failure.unavailable }
    }
}
