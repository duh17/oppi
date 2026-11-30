import Foundation
#if canImport(ServiceManagement)
import ServiceManagement
#endif

/// Where the login item stands with macOS (`SMAppService.Status`).
enum LoginAgentStatus: Equatable, Sendable {
    case notRegistered, enabled, requiresApproval, notFound
}

/// A login item the app registers: `SMAppService` on the Mac, a fake in tests.
@MainActor
protocol LoginAgentRegistration {
    var status: LoginAgentStatus { get }
    func register() throws
    func unregister() throws
}

/// The Mac app's own server: Bun in `Contents/Helpers` running the server in
/// `Contents/Resources/server`, started by the login item `dev.chaosdonkey.oppi.server`,
/// whose plist is in `Contents/Library/LaunchAgents` (all put there by
/// `clients/apple/scripts/bundle-mac-server-bun.ts`). The item runs the server in the
/// background, after the app quits, and at every login.
///
/// One server runs per Mac (`server/src/launchd.ts`): while `oppi server install` has
/// installed its LaunchAgent, that agent runs the server, the app uses it, and the app
/// never registers its own. Turning the app's item off stays possible then, so an item
/// registered before the CLI's install can still be removed.
@MainActor
final class BundledServerAgent {
    static let label = "dev.chaosdonkey.oppi.server"
    /// `oppi server install`'s LaunchAgent (server/src/launchd.ts `LABEL`).
    static let cliLabel = "dev.chaosdonkey.oppi"

    enum State: Equatable {
        case off
        case on
        /// Registered but off in System Settings › General › Login Items.
        case requiresApproval
        /// The CLI's LaunchAgent runs this Mac's server; the app uses it.
        case cliInstalled
    }

    enum Failure: LocalizedError, Equatable {
        case cliInstalled

        var errorDescription: String? {
            String(localized: "The server that “oppi server install” set up runs on this Mac. Run “oppi server uninstall” first.")
        }
    }

    private let registration: LoginAgentRegistration
    private let cliInstalled: () -> Bool

    init(registration: LoginAgentRegistration, cliInstalled: @escaping () -> Bool) {
        self.registration = registration
        self.cliInstalled = cliInstalled
    }

    /// The agent of the running app; nil where the app carries no server (iOS, a Mac
    /// build made without its helpers).
    static let current: BundledServerAgent? = {
        #if canImport(ServiceManagement)
        let plistName = "\(label).plist"
        let plist = Bundle.main.bundleURL.appending(path: "Contents/Library/LaunchAgents/\(plistName)")
        guard FileManager.default.fileExists(atPath: plist.path) else { return nil }
        let cliPlist = "\(homeDirectory())/Library/LaunchAgents/\(cliLabel).plist"
        return BundledServerAgent(
            registration: SystemLoginAgent(plistName: plistName),
            cliInstalled: { FileManager.default.fileExists(atPath: cliPlist) }
        )
        #else
        return nil
        #endif
    }()

    var state: State { Self.state(status: registration.status, cliInstalled: cliInstalled()) }

    /// Whether the app's own item is registered, whatever runs the server.
    var isRegistered: Bool {
        let status = registration.status
        return status == .enabled || status == .requiresApproval
    }

    /// The CLI's agent owns the server whenever its plist exists (`getServiceStatus`).
    static func state(status: LoginAgentStatus, cliInstalled: Bool) -> State {
        if cliInstalled { return .cliInstalled }
        switch status {
        case .enabled: return .on
        case .requiresApproval: return .requiresApproval
        case .notRegistered, .notFound: return .off
        }
    }

    func turnOn() throws {
        guard !cliInstalled() else { throw Failure.cliInstalled }
        try registration.register()
    }

    func turnOff() throws {
        try registration.unregister()
    }

    static func openLoginItemsSettings() {
        #if canImport(ServiceManagement)
        SMAppService.openSystemSettingsLoginItems()
        #endif
    }

    /// The user's own home, not a container: the Mac build is not sandboxed.
    private static func homeDirectory() -> String {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir { return String(cString: dir) }
        return NSHomeDirectory()
    }
}

#if canImport(ServiceManagement)
@MainActor
private struct SystemLoginAgent: LoginAgentRegistration {
    let service: SMAppService

    init(plistName: String) {
        service = SMAppService.agent(plistName: plistName)
    }

    var status: LoginAgentStatus {
        switch service.status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notRegistered: .notRegistered
        case .notFound: .notFound
        @unknown default: .notFound
        }
    }

    func register() throws { try service.register() }
    func unregister() throws { try service.unregister() }
}
#endif
