import UIKit

/// Turning push on from a UIKit surface (the All Sessions discovery card). The
/// same path as Server Settings → Notifications: the relay disclosure alert
/// (`ServerNotificationsSection.Consent`, same title and words), then
/// `PushRegistration.enable`, which asks iOS for notification permission and
/// registers with the relay. Nothing is sent to the relay before the person
/// taps Turn On.
@MainActor
enum PushEnableFlow {
    enum Outcome: Equatable {
        /// The person closed the disclosure without turning anything on.
        case cancelled
        /// Registration is running.
        case working
        case enabled
        /// What went wrong, in the words Server Settings uses.
        case failed(String)
    }

    /// Shows the relay disclosure over `presenter`, then turns push on for `connection`'s
    /// server. `progress` hears each step; the relay is the one the disclosure named, so a
    /// connection that names another relay by the time the person agrees fails before any
    /// relay hears from this phone.
    static func start(
        connection: ServerConnection,
        presenter: UIViewController,
        openPrivacyPolicy: @escaping () -> Void,
        progress: @escaping (Outcome) -> Void
    ) {
        guard let relay = connection.pushRelay, let serverId = connection.currentServerId else {
            progress(.failed(failureMessage(.refused)))
            return
        }
        let consent = ServerNotificationsSection.Consent.push(
            relay: relay,
            withCounts: LiveActivitySettings.isEnabled(serverId: serverId)
        )
        consent.present(
            from: presenter,
            identifier: "push.enable.disclosure",
            onTurnOn: { [weak connection] in
                guard let connection else { return }
                turnOn(connection: connection, serverId: serverId, relay: relay, progress: progress)
            },
            onCancel: { progress(.cancelled) },
            onPrivacyPolicy: openPrivacyPolicy
        )
    }

    private static func turnOn(
        connection: ServerConnection,
        serverId: String,
        relay: URL,
        progress: @escaping (Outcome) -> Void
    ) {
        guard connection.pushRelay == relay, let api = connection.apiClient,
              let deviceId = connection.credentials?.deviceCredential?.deviceId else {
            progress(.failed(failureMessage(.refused)))
            return
        }
        progress(.working)
        Task {
            let failure = await PushRegistration.shared.enable(
                api: api,
                serverId: serverId,
                deviceId: deviceId,
                relay: relay,
                credentialVaultEnabled: connection.offersCredentialVault
            )
            progress(failure.map { .failed(failureMessage($0)) } ?? .enabled)
        }
    }

    private static func failureMessage(_ failure: PushRegistration.Failure) -> String {
        ServerNotificationsSection.message(for: failure)
    }
}
