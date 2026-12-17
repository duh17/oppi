import Foundation
import Security

/// This installation's random id, made on first use and kept in the Keychain (this device only, never synced).
/// Sign in with ChatGPT sends it as OpenAI's agent host id (`ext_agent_host_id`), which must stay the same for
/// every sign-in from this install.
enum DeviceHostInstallationID {
    private static var scope: KeychainService.GenericPasswordScope {
        KeychainService.GenericPasswordScope(
            service: "\(SharedConstants.keychainService).device-host-installation",
            accessGroup: nil,
            accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )
    }
    private static let account = "agent-host-id"
    private static let lock = NSLock()

    /// The stored id, or a new random UUID stored now.
    static func current() throws -> String {
        try lock.withLock {
            if let data = try KeychainService.readGenericPassword(account: account, in: scope),
               let stored = UUID(uuidString: String(decoding: data, as: UTF8.self)) {
                return stored.uuidString.lowercased()
            }
            let created = UUID().uuidString.lowercased()
            try KeychainService.upsertGenericPassword(Data(created.utf8), account: account, in: scope)
            return created
        }
    }
}
