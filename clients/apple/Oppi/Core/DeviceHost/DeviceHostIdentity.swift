import Foundation
import UIKit

/// Canonical identity for the in-process on-device Oppi host ("This iPhone" / "This iPad").
///
/// The record looks like an ordinary `PairedServer` so the existing server switcher,
/// navigation, stores, and protocol-driven views work unchanged. Its synthetic host
/// never touches DNS or the network: `ConnectionCoordinator` wires its `APIClient` and
/// WebSockets directly to `DeviceHostServer` in-process.
enum DeviceHostIdentity {
    /// Stable identifier for the local device host. Distinct from `sha256:` remote fingerprints
    /// and never persisted to Keychain or the shared paired-server index.
    static let serverId = "device-host-local"
    /// Synthetic hostname routed exclusively to the in-process device host transport.
    static let host = "device.oppi.local"
    static let port = 443
    static let scheme: ServerScheme = .https
    static let token = "device-host-local"
    static let defaultWorkspaceId = "local-workspace"
    static let defaultWorkspaceName = "Workspace"

    static func isDeviceHost(_ serverId: String) -> Bool {
        serverId == Self.serverId
    }

    static func isDeviceHost(host: String?) -> Bool {
        host?.lowercased() == Self.host
    }

    static func isDeviceHost(_ url: URL?) -> Bool {
        Self.isDeviceHost(host: url?.host)
    }

    static func displayName(deviceModel: String) -> String {
        if deviceModel.localizedCaseInsensitiveContains("ipad") {
            return String(localized: "This iPad")
        }
        return String(localized: "This iPhone")
    }

    /// The device's kind as its system prompt names it, matching `displayName`: "iPad" or "iPhone".
    static func deviceKind(deviceModel: String) -> String {
        deviceModel.localizedCaseInsensitiveContains("ipad") ? "iPad" : "iPhone"
    }

    static func badgeIcon(deviceModel: String) -> ServerBadgeIcon {
        if deviceModel.localizedCaseInsensitiveContains("ipad") {
            return .ipad
        }
        return .iphone
    }

    @MainActor
    static func currentDeviceModel() -> String {
        UIDevice.current.model
    }

    @MainActor
    static func pairedServer(deviceModel: String? = nil) -> PairedServer {
        let model = deviceModel ?? Self.currentDeviceModel()
        return Self.makePairedServer(
            name: Self.displayName(deviceModel: model),
            badgeIcon: Self.badgeIcon(deviceModel: model)
        )
    }

    static func makePairedServer(
        name: String = "This iPhone",
        badgeIcon: ServerBadgeIcon = .iphone
    ) -> PairedServer {
        let credentials = ServerCredentials(
            host: Self.host,
            port: Self.port,
            token: Self.token,
            name: name,
            scheme: Self.scheme,
            serverFingerprint: Self.serverId
        )
        guard var server = PairedServer(from: credentials, sortOrder: Int.max) else {
            preconditionFailure("Built-in device host credentials require a non-empty serverId")
        }
        server.badgeIcon = badgeIcon
        return server
    }
}
