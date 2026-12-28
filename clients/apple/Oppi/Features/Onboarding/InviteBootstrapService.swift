import Foundation
import OSLog

private let pairingLogger = Logger(subsystem: AppIdentifiers.subsystem, category: "Pairing")

/// A pairing the server committed and Oppi saved.
struct InviteEnrollment {
    /// What the caller shows and refreshes the server by: another may become active meanwhile.
    let serverId: String
    let name: String
    /// False when a newer pairing attempt or server pick took the selection.
    let selected: Bool
}

/// What the person can do after pairing failed.
enum PairingRecovery: Equatable, Sendable {
    /// The pairing code was used, expired, refused, or unsigned, or it may
    /// have been used (its response was lost). Only a new code helps.
    case newCode
    /// The server did not answer before the code was sent, so the same code
    /// still works once the server is reachable.
    case reachability
    /// The address or certificate cannot work from this device. The server's
    /// setup must change first.
    case serverSetup
    /// Nothing reached the server. The same code works again.
    case retry
    /// The person did not confirm trust, so nothing was sent. The same code
    /// works again, and Retry asks again.
    case confirmTrust
}

/// Why a code cannot be used again, for a screen that words it with its own
/// next step (onboarding). Other screens show `InviteBootstrapError.message`.
enum PairingCodeProblem: Equatable, Sendable {
    case expiredOrUsed
    case tooManyAttempts
    case denied
    /// The approval request expired or the server no longer knows it.
    case approvalEnded
    case lostContactDuringApproval
    case cancelled
    /// The server may have paired this device, but its answer never arrived.
    case responseLost
    /// No signed server identity, so Oppi cannot tell which server this is.
    case unsigned
    /// The server answered pairing with something Oppi cannot use.
    case invalidResponse
    /// Pairing failed without a reason to show.
    case unexplained
}

/// A pairing failure: the message to show and what the person can do next.
struct InviteBootstrapError: LocalizedError, Equatable {
    let message: String
    let recovery: PairingRecovery
    var codeProblem: PairingCodeProblem?

    init(message: String, recovery: PairingRecovery, codeProblem: PairingCodeProblem? = nil) {
        self.message = message
        self.recovery = recovery
        self.codeProblem = codeProblem
    }

    var errorDescription: String? { message }
}

protocol InviteBootstrapAPI: Sendable {
    func startPairDevice(
        pairingToken: String,
        deviceName: String?,
        devicePublicKey: DevicePublicKey
    ) async throws -> PairDeviceStart
    func pollPairingApprovalStatus(
        approvalId: String,
        pendingToken: String
    ) async throws -> PairingApprovalPoll
    func withdrawPairingApproval(approvalId: String, pendingToken: String) async throws
    func health() async throws -> Bool
    func me() async throws -> User
    func revokeAuthDevice(id: String) async throws
}

extension APIClient: InviteBootstrapAPI {}

@MainActor
enum InviteBootstrapService {
    static func credentials(from inviteURL: URL) -> ServerCredentials? {
        ServerCredentials.decodeInviteURL(inviteURL)
    }

    /// The credentials to save. The server hands a new device's out once, so nothing is asked with them
    /// before that.
    static func validateAndBootstrap(
        credentials: ServerCredentials,
        existingCredentials: ServerCredentials?,
        confirmTrust: @MainActor (ServerTrustRequest) async -> Bool,
        apiFactory: @MainActor (URL, String, String?) -> any InviteBootstrapAPI = { baseURL, token, tlsCertFingerprint in
            APIClient(baseURL: baseURL, token: token, tlsCertFingerprint: tlsCertFingerprint)
        },
        deviceName: String? = PairingDeviceName.current(),
        deviceKeyProvider: @MainActor () throws -> any DeviceKey = {
            try DeviceKeyProvider.shared.loadOrCreate()
        },
        /// The approval wait while another device must approve, then `nil`
        /// once the server enrolled this device: the wait and its Cancel end there.
        onWaitingForApproval: (@MainActor (PairingWait?) -> Void)? = nil,
        /// The wait between approval polls; tests skip the real two-second interval.
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> ServerCredentials {
        // A server is saved under its signed identity. Without one Oppi cannot
        // tell which server it pairs or warn when a known one changed, so an
        // unsigned payload (QR, link, or paste) is refused before anything is sent.
        guard let inviteFingerprint = credentials.normalizedServerFingerprint else {
            throw unsignedFailure
        }
        guard credentials.resolvedScheme == .https, let baseURL = credentials.baseURL else {
            throw InviteBootstrapError(
                message: "HTTPS is required. Ask the server owner for an HTTPS or Tailscale link.",
                recovery: .serverSetup
            )
        }
        if credentials.normalizedTLSCertFingerprint != nil,
           !ServerTLSTrustPolicy.allowsPinnedLeaf(forHost: credentials.host) {
            throw InviteBootstrapError(
                message: "\(credentials.host) uses a self-signed certificate, which iOS does not allow on Tailscale names. "
                    + "On the server, run `oppi config set tls.mode tailscale`, restart, and make a new code.",
                recovery: .serverSetup
            )
        }
        let existingFingerprint = existingCredentials?.normalizedServerFingerprint
        let identityChanged = existingFingerprint != nil && existingFingerprint != inviteFingerprint
        let reason = identityChanged
            ? "Server identity changed for \(displayTarget(credentials)). Confirm trust reset."
            : "Trust \(displayTarget(credentials)) (\(shortFingerprint(inviteFingerprint)))"
        guard await confirmTrust(ServerTrustRequest(reason: reason, resetsIdentity: identityChanged)) else {
            throw InviteBootstrapError(
                message: "Trust was not confirmed, so nothing was sent.",
                recovery: .confirmTrust
            )
        }

        if let pairingToken = credentials.pairingToken, !pairingToken.isEmpty {
            let bootstrapAPI = apiFactory(baseURL, credentials.token, credentials.normalizedTLSCertFingerprint)
            try await requireReachable(bootstrapAPI, host: displayTarget(credentials))
            // Cancelled meanwhile: nothing was sent, and the code is still good.
            try Task.checkCancellation()
            let pairResult: PairDeviceResponse
            var didRequireApproval = false
            do {
                let publicKey = try deviceKeyProvider().publicKey
                // Its own task: a cancel must not lose the answer, which names the request to
                // take back, or the device to revoke.
                let start = try await Task {
                    try await bootstrapAPI.startPairDevice(
                        pairingToken: pairingToken,
                        deviceName: PairingDeviceName.resolved(deviceName),
                        devicePublicKey: publicKey
                    )
                }.value
                if case .approvalRequired = start { didRequireApproval = true }
                pairResult = try await PairingEnrollment.complete(
                    at: baseURL,
                    start: start,
                    poll: { approvalId, pendingToken in
                        try await bootstrapAPI.pollPairingApprovalStatus(
                            approvalId: approvalId,
                            pendingToken: pendingToken
                        )
                    },
                    withdraw: { approvalId, pendingToken in
                        try await bootstrapAPI.withdrawPairingApproval(
                            approvalId: approvalId,
                            pendingToken: pendingToken
                        )
                    },
                    onWaiting: { wait in
                        onWaitingForApproval?(wait)
                    },
                    sleep: sleep
                )
                if Task.isCancelled {
                    if let deviceCredential = pairResult.deviceCredential {
                        await revokeAbandonedEnrollment(
                            deviceId: deviceCredential.deviceId,
                            using: apiFactory(
                                baseURL,
                                deviceCredential.accessToken,
                                credentials.normalizedTLSCertFingerprint
                            )
                        )
                    }
                    throw PairingEnrollment.Failure.cancelled
                }
                if didRequireApproval { onWaitingForApproval?(nil) }
            } catch {
                throw pairingMutationFailure(
                    for: error,
                    host: displayTarget(credentials),
                    didRequireApproval: didRequireApproval
                )
            }
            guard let deviceCredential = pairResult.deviceCredential else {
                throw invalidResponseFailure
            }
            return credentials.withDeviceCredential(deviceCredential)
        }

        // A token the invite carries is checked before it is saved: a later try still has it.
        let api = apiFactory(baseURL, credentials.effectiveAccessToken, credentials.normalizedTLSCertFingerprint)
        guard try await api.health() else {
            throw InviteBootstrapError(message: "Server is not healthy", recovery: .newCode)
        }
        _ = try await api.me()
        return credentials
    }

    static let unsignedFailure = InviteBootstrapError(
        message: "This pairing code is not signed by an Oppi server, so Oppi cannot verify it. Get a new one in Pi Roam under Settings, Oppi, or with `oppi pair` on an Oppi server.",
        recovery: .newCode,
        codeProblem: .unsigned
    )

    static let invalidResponseFailure = Self.failure(PairingEnrollment.Failure.invalidResponse)

    static let unexplainedFailure = InviteBootstrapError(
        message: "Pairing failed. Get a new code and try again.",
        recovery: .newCode,
        codeProblem: .unexplained
    )

    /// Reaches the server before the single-use code goes out, so a network
    /// or certificate failure leaves the code usable and says so.
    private static func requireReachable(_ api: any InviteBootstrapAPI, host: String) async throws {
        let healthy: Bool
        do {
            healthy = try await api.health()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let failure = pairingFailure(for: error, host: host)
            // Nothing was sent, so no failure here spends the code.
            throw InviteBootstrapError(
                message: failure.message,
                recovery: failure.recovery == .newCode ? .retry : failure.recovery
            )
        }
        guard healthy else {
            throw InviteBootstrapError(
                message: "\(host) answered, but not as an Oppi server. Check the address and port.",
                recovery: .serverSetup
            )
        }
    }

    /// Cancel landed as the server enrolled this device, so the phone keeps no
    /// credential. Revoke the device with its own just-issued bearer so it does
    /// not stay in Paired Devices. Best effort: runs outside the cancelled task,
    /// and a failure is only logged. Awaited, since the caller's route (a
    /// WireGuard tunnel) lasts only until the pairing returns. A Cancel while
    /// the poll request is in flight never sees the credential: there the
    /// withdrawal ends the device (`PairingEnrollment.complete`), except on a
    /// server from before it.
    static func revokeAbandonedEnrollment(deviceId: String, using api: any InviteBootstrapAPI) async {
        await Task {
            do {
                try await api.revokeAuthDevice(id: deviceId)
                pairingLogger.notice("Revoked the device enrolled as pairing was cancelled")
            } catch {
                pairingLogger.error(
                    "Revoking the device enrolled as pairing was cancelled failed: \(String(describing: type(of: error)), privacy: .public)"
                )
            }
        }.value
    }

    /// A failure while the server held the code: after `requireReachable`, so
    /// a lost response may mean the server already took it.
    private static func pairingMutationFailure(
        for error: Error,
        host: String,
        didRequireApproval: Bool = false
    ) -> InviteBootstrapError {
        if didRequireApproval {
            return failure(PairingEnrollment.Failure.classify(error))
        }
        if APIClientAvailabilityFailure(error: error) != nil {
            return InviteBootstrapError(
                message: "Pairing may have completed, but its response was lost. Open Oppi to check, or get a new code before trying again.",
                recovery: .newCode,
                codeProblem: .responseLost
            )
        }
        return pairingFailure(for: error, host: host)
    }

    /// An enrollment failure after the server took the code. A server error
    /// with no text says nothing, so it is the unexplained failure.
    static func failure(_ failure: PairingEnrollment.Failure) -> InviteBootstrapError {
        let problem: PairingCodeProblem?
        switch failure {
        case .denied: problem = .denied
        case .expired, .unknownApproval: problem = .approvalEnded
        case .disconnected: problem = .lostContactDuringApproval
        case .cancelled: problem = .cancelled
        case .invalidResponse: problem = .invalidResponse
        case .server(let message):
            guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return unexplainedFailure }
            problem = nil
        }
        return InviteBootstrapError(
            message: failure.errorDescription ?? unexplainedFailure.message,
            recovery: .newCode,
            codeProblem: problem
        )
    }

    static func pairingFailureMessage(for error: Error, host: String) -> String {
        pairingFailure(for: error, host: host).message
    }

    static func pairingFailure(for error: Error, host: String) -> InviteBootstrapError {
        if let failure = error as? InviteBootstrapError {
            return failure
        }
        if let enrollmentFailure = error as? PairingEnrollment.Failure {
            return failure(enrollmentFailure)
        }
        if let apiError = error as? APIError {
            switch apiError {
            case .invalidResponse:
                return invalidResponseFailure
            case .server(401, let message) where message.localizedCaseInsensitiveContains("invalid or expired pairing token"):
                return InviteBootstrapError(
                    message: "This code or link expired or was already used. Get a new one.",
                    recovery: .newCode,
                    codeProblem: .expiredOrUsed
                )
            case .server(429, _):
                return InviteBootstrapError(
                    message: "Too many invalid pairing attempts. Wait a moment, get a new code, and try again.",
                    recovery: .newCode,
                    codeProblem: .tooManyAttempts
                )
            case .server(let status, let message), .codedServer(let status, let message, _):
                return InviteBootstrapError(
                    message: "Pairing failed with server error (\(status)): \(message)",
                    recovery: .newCode
                )
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .dnsLookupFailed, .cannotLoadFromNetwork:
                return InviteBootstrapError(
                    message: "Could not reach \(host). Check the address, VPN, or network and try again.",
                    recovery: .reachability
                )
            case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .serverCertificateUntrusted, .clientCertificateRejected, .clientCertificateRequired:
                return InviteBootstrapError(
                    message: "Secure connection to \(host) failed. Check the address and certificate, then try again.",
                    recovery: .serverSetup
                )
            default: break
            }
        }
        let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return unexplainedFailure }
        return InviteBootstrapError(message: "Pairing failed: \(message)", recovery: .newCode)
    }

    private static func displayTarget(_ credentials: ServerCredentials) -> String {
        credentials.host.isEmpty ? credentials.name : credentials.host
    }

    private static func shortFingerprint(_ fingerprint: String) -> String {
        fingerprint.count > 24 ? String(fingerprint.prefix(24)) + "…" : fingerprint
    }

    /// Turns an already-minted invite URL into a selected paired server.
    /// Tailscale same-user pairing and SSH pairing both stop here. Sends one
    /// `/pair`. Does not log the invite.
    @MainActor
    static func enroll(
        inviteURL: String,
        serverStore: ServerStore,
        coordinator: ConnectionCoordinator,
        onWaitingForApproval: (@MainActor (PairingWait?) -> Void)? = nil,
        confirmFullTunnel: ConnectionCoordinator.ConfirmFullTunnelPairing? = nil,
        confirmTrust: @MainActor (ServerTrustRequest) async -> Bool
    ) async throws -> InviteEnrollment {
        guard let credentials = ServerCredentials.decodeInviteURLString(inviteURL) else {
            throw InviteBootstrapError(
                message: "The pairing link was not usable. Get a new one and try again.",
                recovery: .newCode
            )
        }
        return try await enroll(
            credentials: credentials,
            serverStore: serverStore,
            coordinator: coordinator,
            onWaitingForApproval: onWaitingForApproval,
            confirmFullTunnel: confirmFullTunnel,
            confirmTrust: confirmTrust
        )
    }

    /// The one pair-then-save path: QR, pasted links, `oppi://` invite links,
    /// Tailscale, and SSH all pair here, so each one warns when a known
    /// server's identity changed. The seams exist for tests.
    @MainActor
    static func enroll(
        credentials: ServerCredentials,
        serverStore: ServerStore,
        coordinator: ConnectionCoordinator,
        onWaitingForApproval: (@MainActor (PairingWait?) -> Void)? = nil,
        confirmFullTunnel: ConnectionCoordinator.ConfirmFullTunnelPairing? = nil,
        confirmTrust: @MainActor (ServerTrustRequest) async -> Bool,
        /// nil builds `APIClient`s on the pairing's route (its WireGuard tunnel, if any).
        apiFactory: (@MainActor (URL, String, String?) -> any InviteBootstrapAPI)? = nil,
        deviceKeyProvider: @MainActor () throws -> any DeviceKey = {
            try DeviceKeyProvider.shared.loadOrCreate()
        },
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> InviteEnrollment {
        try await save(
            credentials: credentials,
            serverStore: serverStore,
            coordinator: coordinator,
            confirmFullTunnel: confirmFullTunnel
        ) { existing, route in
            try await validateAndBootstrap(
                credentials: credentials,
                existingCredentials: existing,
                confirmTrust: confirmTrust,
                apiFactory: apiFactory ?? { baseURL, token, tlsCertFingerprint in
                    APIClient(baseURL: baseURL, token: token, tlsCertFingerprint: tlsCertFingerprint, tunnelRoute: route)
                },
                deviceKeyProvider: deviceKeyProvider,
                onWaitingForApproval: onWaitingForApproval,
                sleep: sleep
            )
        }
    }

    /// Pairs through `bootstrap`, given the saved credentials for this server
    /// (by fingerprint, else host and port), then saves the result. Cancelling
    /// the task before the save keeps the pairing out of the store. It asks the
    /// server nothing after the save: the caller refreshes the server it shows.
    ///
    /// A server bound to WireGuard pairs through its tunnel; so does a new
    /// server whose address is inside one configuration's AllowedIPs, which is
    /// then saved bound to it (`ConnectionCoordinator.beginWireGuardPairing`).
    /// `bootstrap` gets that route; nil is the host's usual one.
    @MainActor
    fileprivate static func save(
        credentials: ServerCredentials,
        serverStore: ServerStore,
        coordinator: ConnectionCoordinator,
        confirmFullTunnel: ConnectionCoordinator.ConfirmFullTunnelPairing? = nil,
        bootstrap: @MainActor (_ existing: ServerCredentials?, _ route: TunnelRoute.Snapshot?) async throws -> ServerCredentials
    ) async throws -> InviteEnrollment {
        let existingServer = credentials.normalizedServerFingerprint.flatMap {
            serverStore.server(for: $0)
        } ?? serverStore.server(forHost: credentials.host, port: credentials.port)
        let attempt = coordinator.beginPairingAttempt()
        let wireGuardProfileId: String?
        if credentials.normalizedServerFingerprint != nil, credentials.resolvedScheme == .https {
            do {
                wireGuardProfileId = try await coordinator.beginWireGuardPairing(
                    host: credentials.host,
                    existing: existingServer,
                    confirmFullTunnel: confirmFullTunnel
                )
            } catch is CancellationError {
                // Nothing was sent to the server yet (e.g., Cancel on the
                // full-tunnel prompt), so stop quietly without spending the code.
                throw CancellationError()
            } catch {
                // Nothing was sent, so the code is still good.
                throw InviteBootstrapError(message: error.localizedDescription, recovery: .retry)
            }
        } else {
            wireGuardProfileId = nil
        }
        defer { if let wireGuardProfileId { coordinator.endWireGuardPairing(profileId: wireGuardProfileId) } }
        let paired = try await bootstrap(
            existingServer?.credentials,
            wireGuardProfileId.map { TunnelRoute.Snapshot.wireGuard(profileId: $0) }
        )
        if Task.isCancelled { throw PairingEnrollment.Failure.cancelled }
        guard var pairedServer = PairedServer(
            from: paired,
            sortOrder: serverStore.servers.count
        ) else {
            throw InviteBootstrapError(message: "Missing server fingerprint", recovery: .newCode)
        }
        // A re-pair keeps the stored binding (`ServerStore.persistServer`).
        if existingServer == nil { pairedServer.wireGuardProfileId = wireGuardProfileId }
        // Committed: the server enrolled this device and the wait (with its
        // Cancel) has ended. A newer attempt only takes the selection.
        let outcome = await coordinator.addEnrolledServer(pairedServer, attempt: attempt)
        switch outcome {
        case .failed:
            throw InviteBootstrapError(message: "Connection blocked by server transport policy", recovery: .serverSetup)
        case .notSaved:
            throw InviteBootstrapError(
                message: "This device could not save the pairing. Get a new code and try again.", recovery: .newCode
            )
        case .selected, .pairedWithoutSelection:
            // The saved record: a new pairing keeps the name this device gave the server.
            let name = serverStore.server(for: pairedServer.id)?.name ?? pairedServer.name
            return InviteEnrollment(serverId: pairedServer.id, name: name, selected: outcome == .selected)
        }
    }
}

#if DEBUG
/// Apple E2E must pair with a real P-256 DeviceAuthSession. The harness script
/// `at_` is for XCTest lab API only and cannot refresh inside the app.
@MainActor
enum E2EAppAuthBootstrap {
    /// Launch-invite pairing for E2E: reuses a matching pairing, else pairs
    /// without the trust prompt, then saves like every other path.
    static func enroll(
        credentials: ServerCredentials,
        serverStore: ServerStore,
        coordinator: ConnectionCoordinator
    ) async throws -> InviteEnrollment {
        try await InviteBootstrapService.save(
            credentials: credentials,
            serverStore: serverStore,
            coordinator: coordinator
        ) { existing, route in
            if shouldReuseExistingPairing(existing: existing, invite: credentials), let existing {
                return existing
            }
            return try await pairInvite(credentials: credentials, apiFactory: { baseURL, token, tlsCertFingerprint in
                APIClient(baseURL: baseURL, token: token, tlsCertFingerprint: tlsCertFingerprint, tunnelRoute: route)
            })
        }
    }

    static func shouldPreserveServer(_ server: PairedServer, matching invite: ServerCredentials) -> Bool {
        shouldReuseExistingPairing(existing: server.credentials, invite: invite)
    }

    static func shouldReuseExistingPairing(
        existing: ServerCredentials?,
        invite: ServerCredentials
    ) -> Bool {
        guard let existing,
              existing.deviceCredential != nil,
              let existingFingerprint = existing.normalizedServerFingerprint,
              let inviteFingerprint = invite.normalizedServerFingerprint,
              existingFingerprint == inviteFingerprint,
              existing.host == invite.host,
              existing.port == invite.port else {
            return false
        }
        return true
    }

    static func pairInvite(
        credentials: ServerCredentials,
        deviceKeyProvider: () throws -> any DeviceKey = {
            try DeviceKeyProvider.shared.loadOrCreate()
        },
        apiFactory: (URL, String, String?) -> any InviteBootstrapAPI = { baseURL, token, tlsCertFingerprint in
            APIClient(baseURL: baseURL, token: token, tlsCertFingerprint: tlsCertFingerprint)
        }
    ) async throws -> ServerCredentials {
        // The same signed-identity rule as `validateAndBootstrap`, before anything is sent.
        guard credentials.normalizedServerFingerprint != nil else {
            throw InviteBootstrapService.unsignedFailure
        }
        guard let pairingToken = credentials.pairingToken, !pairingToken.isEmpty else {
            throw InviteBootstrapError(message: "E2E invite is missing a pairing token", recovery: .newCode)
        }
        guard let baseURL = credentials.baseURL else {
            throw InviteBootstrapError(message: "Invalid E2E invite URL", recovery: .serverSetup)
        }
        let pairingAPI = apiFactory(baseURL, "", credentials.normalizedTLSCertFingerprint)
        let pairResult: PairDeviceResponse
        do {
            let start = try await pairingAPI.startPairDevice(
                pairingToken: pairingToken,
                deviceName: PairingDeviceName.current(),
                devicePublicKey: try deviceKeyProvider().publicKey
            )
            pairResult = try await PairingEnrollment.complete(
                at: baseURL,
                start: start,
                poll: { approvalId, pendingToken in
                    try await pairingAPI.pollPairingApprovalStatus(
                        approvalId: approvalId,
                        pendingToken: pendingToken
                    )
                },
                withdraw: { approvalId, pendingToken in
                    try await pairingAPI.withdrawPairingApproval(
                        approvalId: approvalId,
                        pendingToken: pendingToken
                    )
                }
            )
            if Task.isCancelled {
                if let deviceCredential = pairResult.deviceCredential {
                    await InviteBootstrapService.revokeAbandonedEnrollment(
                        deviceId: deviceCredential.deviceId,
                        using: apiFactory(
                            baseURL,
                            deviceCredential.accessToken,
                            credentials.normalizedTLSCertFingerprint
                        )
                    )
                }
                throw PairingEnrollment.Failure.cancelled
            }
        } catch {
            throw InviteBootstrapService.pairingFailure(for: error, host: credentials.host)
        }
        guard let deviceCredential = pairResult.deviceCredential else {
            throw InviteBootstrapService.invalidResponseFailure
        }
        return credentials.withDeviceCredential(deviceCredential)
    }
}
#endif
