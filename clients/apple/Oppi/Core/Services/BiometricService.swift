import Foundation
import os.log
import UIKit

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "Biometric")

/// What confirming a new server asks for on this device.
enum ServerTrustConfirmation: Equatable, Sendable {
    /// Confirm New Servers is off, so Oppi trusts a server the person scanned or typed without asking.
    case allowed
    /// Face ID, Touch ID, or the device passcode.
    case deviceOwner
    /// No passcode: LocalAuthentication cannot prompt at all, so a plain
    /// in-app confirmation stands in.
    case inApp

    /// The one decision. A device with no passcode fails
    /// `.deviceOwnerAuthentication` with `passcodeNotSet` before any prompt, so
    /// the person gives the answer in Oppi itself. `fromLink`: a tap on a link
    /// asked for it, which anybody may have written, so Oppi asks whatever the
    /// setting says.
    static func decision(
        confirmNewServers: Bool,
        fromLink: Bool = false,
        availability: DeviceOwnerAuthentication.Availability
    ) -> Self {
        guard confirmNewServers else { return fromLink ? .inApp : .allowed }
        return availability == .noPasscode ? .inApp : .deviceOwner
    }
}

/// What Oppi asks the device owner to confirm before it trusts a server.
struct ServerTrustRequest: Equatable, Sendable {
    /// "Trust <host> (sha256:…)", or the reset wording for a changed identity.
    let reason: String
    /// A saved server answered with a different identity: trust is being reset,
    /// so the confirming button must not be the quick default one.
    let resetsIdentity: Bool
}

/// "Confirm New Servers": device authentication before trusting a new server
/// fingerprint or a changed server identity. Separate from App Lock.
@MainActor
final class BiometricService {
    static let shared = BiometricService()

    /// Whether Confirm New Servers is on.
    var isEnabled: Bool {
        get { AppPreferences.Biometric.isEnabled }
        set { AppPreferences.Biometric.setEnabled(newValue) }
    }

    private init() {}

    /// Authenticate via Face ID / Touch ID / device passcode when enabled.
    ///
    /// Returns `true` if Confirm New Servers is off or authentication
    /// succeeded, `false` if the user cancelled or it failed.
    func authenticate(reason: String) async -> Bool {
        guard isEnabled else {
            logger.info("Server trust confirmation skipped because local setting is disabled")
            return true
        }
        let outcome = await DeviceOwnerAuthentication.authenticate(reason: reason)
        logger.info("Server trust confirmation outcome: \(String(describing: outcome), privacy: .public)")
        return outcome == .success
    }

    /// Confirms trust for a new server, or a changed server identity, as this
    /// device allows. `presenter` shows the in-app confirmation that stands in
    /// on a device with no passcode, and for a link while Confirm New Servers is off.
    func confirmTrust(_ request: ServerTrustRequest, fromLink: Bool = false, from presenter: UIViewController?) async -> Bool {
        switch ServerTrustConfirmation.decision(
            confirmNewServers: isEnabled,
            fromLink: fromLink,
            availability: DeviceOwnerAuthentication.availability()
        ) {
        case .allowed:
            return true
        case .deviceOwner:
            return await authenticate(reason: request.reason)
        case .inApp:
            guard let presenter else { return false }
            let confirmation = Confirmation(
                title: String(localized: "Trust This Server?"),
                message: request.reason,
                actionTitle: String(localized: "Trust"),
                style: .alert,
                isDestructive: false,
                prefersAction: !request.resetsIdentity,
                actionIdentifier: "trust.confirm",
                cancelIdentifier: "trust.cancel",
                followsLocks: false
            )
            return await confirmation.askResult(from: presenter) == .confirmed
        }
    }
}
