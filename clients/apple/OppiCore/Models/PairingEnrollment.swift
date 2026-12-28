import Foundation

/// Polls `POST /pair/approval-status` until enrollment, a terminal failure, or cancel.
enum PairingEnrollment {
    static let pollInterval: Duration = .seconds(2)

    enum Failure: Error, Equatable, LocalizedError {
        case denied
        case expired
        case unknownApproval
        case cancelled
        case disconnected
        /// The server answered pairing with something Oppi cannot use.
        case invalidResponse
        case server(String)

        var errorDescription: String? {
            switch self {
            case .denied:
                "Pairing was denied on your other device."
            case .expired:
                "The pairing request expired. Get a new code."
            case .unknownApproval:
                "This pairing request is no longer valid. Get a new code."
            case .cancelled:
                "Pairing cancelled."
            case .disconnected:
                "Lost contact while waiting for approval. Get a new code and try again."
            case .invalidResponse:
                "Server returned an invalid pairing response. Get a new code and try again."
            case .server(let message):
                message
            }
        }

        static func classify(_ error: Error) -> Failure {
            if error is CancellationError { return .cancelled }
            if let failure = error as? Failure { return failure }
            if let apiError = error as? APIError {
                switch apiError {
                case .server(let status, let message), .codedServer(let status, let message, _):
                    let code = message.trimmingCharacters(in: .whitespacesAndNewlines)
                    if status == 403, code.localizedCaseInsensitiveContains("pairing_denied") {
                        return .denied
                    }
                    if status == 410, code.localizedCaseInsensitiveContains("pairing_expired") {
                        return .expired
                    }
                    if status == 404, code.localizedCaseInsensitiveContains("unknown_approval") {
                        return .unknownApproval
                    }
                    return .server(UserFacingErrorText.normalize(message))
                case .invalidResponse:
                    return .invalidResponse
                }
            }
            if let urlError = error as? URLError {
                switch urlError.code {
                case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                     .notConnectedToInternet, .dnsLookupFailed, .cannotLoadFromNetwork:
                    return .disconnected
                default:
                    break
                }
            }
            let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            return message.isEmpty ? .disconnected : .server(message)
        }
    }

    /// Returns an enrolled credential even when the task was cancelled as the
    /// poll answered: the server already enrolled this device, so the caller
    /// must see the credential to revoke it before reporting the cancel.
    /// `server` is the address `start` and `poll` talk to.
    ///
    /// A wait that ends here before the server settled it (Cancel, a newer or
    /// broken link, lost contact) is taken back with `withdraw`, so the devices
    /// that can approve stop asking and a yes that crosses it pairs nothing.
    /// Best effort: a server from before the route refuses, and the request
    /// then runs out by itself.
    @MainActor
    static func complete(
        at server: URL,
        start: PairDeviceStart,
        poll: (String, String) async throws -> PairingApprovalPoll,
        withdraw: @escaping @Sendable (String, String) async throws -> Void,
        onWaiting: ((PairingWait) -> Void)? = nil,
        pollInterval: Duration = pollInterval,
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> PairDeviceResponse {
        switch start {
        case .enrolled(let response):
            return response
        case .approvalRequired(let required):
            do {
                return try await waitForApproval(
                    required, at: server, poll: poll, onWaiting: onWaiting, pollInterval: pollInterval, sleep: sleep
                )
            } catch {
                let failure = Task.isCancelled ? .cancelled : Failure.classify(error)
                switch failure {
                case .denied, .expired:
                    break // Settled: there is nothing to take back.
                case .cancelled, .disconnected, .invalidResponse, .server, .unknownApproval:
                    // Unknown too: that is what a server says once an answer that got lost has let
                    // this device in, and the withdrawal ends such a device.
                    // Its own task: this one may be cancelled, and a cancelled request is never sent.
                    let sent = Task { _ = try? await withdraw(required.approvalId, required.pendingToken) }
                    // The screen left already, and the caller's route (a WireGuard tunnel) lasts only until
                    // this returns. Any other failure is waiting to be shown.
                    if Task.isCancelled { await sent.value }
                }
                throw failure
            }
        }
    }

    @MainActor
    private static func waitForApproval(
        _ required: PairingApprovalRequired,
        at server: URL,
        poll: (String, String) async throws -> PairingApprovalPoll,
        onWaiting: ((PairingWait) -> Void)?,
        pollInterval: Duration,
        sleep: (Duration) async throws -> Void
    ) async throws -> PairDeviceResponse {
        guard required.status == "approval_required",
              !required.approvalId.isEmpty,
              !required.pendingToken.isEmpty,
              required.approvalCode.map(isApprovalCode) ?? true else {
            throw Failure.invalidResponse
        }
        try Task.checkCancellation()
        var wait = PairingWait(
            host: server.host() ?? server.absoluteString,
            expiresAt: required.expiresAt,
            approvalCode: required.approvalCode,
            approvalId: required.approvalId
        )
        onWaiting?(wait)
        while true {
            try await sleep(pollInterval)
            try Task.checkCancellation()
            switch try await poll(required.approvalId, required.pendingToken) {
            case .enrolled(let response):
                return response
            case .pending(let expiresAt):
                wait.expiresAt = expiresAt
                onWaiting?(wait)
            }
        }
    }

    /// The code is shown large, so it may be only a short run of ASCII digits
    /// (Pi Roam sends six), never words a server picks.
    private static func isApprovalCode(_ code: String) -> Bool {
        (4...8).contains(code.utf8.count) && code.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
    }
}
