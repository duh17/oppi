import Foundation

// MARK: - Turn Send Tracking

@MainActor
final class PendingTurnSend {
    let command: String
    let requestId: String
    let clientTurnId: String

    var latestStage: TurnAckStage?
    var waiter = SendAckWaiter()
    /// True once any attempt handed the frame to the socket.
    var didDispatchFrame = false

    init(
        command: String,
        requestId: String,
        clientTurnId: String
    ) {
        self.command = command
        self.requestId = requestId
        self.clientTurnId = clientTurnId
    }

    func resetWaiter() {
        waiter = SendAckWaiter()
    }
}

// MARK: - Send Ack Waiter

@MainActor
final class SendAckWaiter {
    private var continuation: CheckedContinuation<Void, Error>?
    private var pendingResult: Result<Void, Error>?

    func wait() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if let pendingResult {
                continuation.resume(with: pendingResult)
            } else {
                self.continuation = continuation
            }
        }
    }

    func resolve(_ result: Result<Void, Error>) {
        if let continuation {
            self.continuation = nil
            continuation.resume(with: result)
            return
        }

        pendingResult = result
    }
}

// MARK: - Send Ack Errors

/// A turn frame was sent but its acknowledgement never arrived, so the server
/// may or may not hold it. Distinct from a never-dispatched failure: a retry
/// must reuse `clientTurnId` so the server deduplicates instead of running twice.
struct TurnSendUnconfirmedError: LocalizedError {
    let command: String
    let clientTurnId: String
    let underlying: Error

    var errorDescription: String? {
        "\(command) delivery wasn't confirmed (\(underlying.localizedDescription))"
    }
}

enum SendAckError: LocalizedError {
    case timeout(command: String)
    /// `code` is the server's stable name for a refusal the app can act on
    /// (`command_result.code`, `TurnRefusalNotice`); `reason` is the runtime's own text.
    case rejected(command: String, reason: String?, code: String? = nil)

    var errorDescription: String? {
        switch self {
        case .timeout(let command):
            return "\(command) acknowledgement timed out"
        case .rejected(let command, let reason, _):
            if let reason, !reason.isEmpty {
                return "\(command) rejected: \(reason)"
            }
            return "\(command) rejected"
        }
    }
}

extension TurnRefusalNotice {
    /// The notice for a failed send, when the server refused it with a code this build knows.
    init?(sendError: Error) {
        guard case .rejected(_, _, let code)? = sendError as? SendAckError else { return nil }
        self.init(code: code)
    }
}
