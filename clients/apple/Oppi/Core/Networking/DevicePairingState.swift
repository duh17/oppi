import UIKit

/// Whether the server still accepts this device's pairing. The device-key
/// session learns it from the server's refusal of the device itself
/// (`DeviceAuthError.pairingRefused`: the server does not know the device, revoked
/// it, or no longer accepts its key), so nothing it signs works until this device
/// pairs again. It belongs to the connection, never to a screen: every screen
/// asks its connection.
enum DevicePairingState: Equatable, Sendable {
    case paired
    /// The server refused this device's pairing: only pairing again brings a token back.
    case rejected
}

extension DevicePairingState {
    /// The heading every surface gives the state: "Not Paired with Studio".
    static func unpairedTitle(serverName: String) -> String {
        let name = serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return String(localized: "Not Paired with This Server") }
        return String(localized: "Not Paired with \(name)")
    }

    /// What the person does about it, naming this device and the server: the new
    /// code Pair Again needs comes from that server.
    @MainActor
    static func unpairedMessage(serverName: String) -> String {
        let name = serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        // "iPhone" or "iPad", as the pairing flow names this device.
        let device = UIDevice.current.model
        guard !name.isEmpty else {
            return String(localized: "Pair this \(device) again with a new code from the server, or switch to another server.")
        }
        return String(localized: "Pair this \(device) again with a new code from \(name), or switch to another server.")
    }

}
