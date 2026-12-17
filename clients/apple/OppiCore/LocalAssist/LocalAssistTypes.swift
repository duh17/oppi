import Foundation

/// Why the on-device helper model cannot run.
enum LocalAssistUnavailableReason: Equatable, Sendable {
    case appleIntelligenceOff
    case deviceNotSupported
    case modelDownloading

    var displayText: String {
        switch self {
        case .appleIntelligenceOff:
            String(localized: "Apple Intelligence is off")
        case .deviceNotSupported:
            String(localized: "Not supported on this device")
        case .modelDownloading:
            String(localized: "Apple Intelligence model is downloading")
        }
    }
}

/// Whether the on-device helper model can run a request now.
enum LocalAssistAvailability: Equatable, Sendable {
    case ready
    case unavailable(LocalAssistUnavailableReason)

    var isReady: Bool { self == .ready }

    var unavailableReason: LocalAssistUnavailableReason? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

/// One single-turn request to an on-device model: fixed instructions, a short prompt, and a cap
/// on the reply. The reply is plain text the caller parses.
struct LocalAssistRequest: Equatable, Sendable {
    var instructions: String
    var prompt: String
    var maximumResponseTokens: Int
}

/// A model's reply: its plain text, and whether it stopped at the request's token cap, which
/// means it ran on (answered the message, say) instead of doing the short task.
struct LocalAssistReply: Equatable, Sendable {
    var text: String
    var hitTokenLimit: Bool = false
}

/// An on-device model family (Apple Foundation Models now). Runs on the device only and never
/// falls back to a server or cloud model.
protocol LocalAssistBackend: Sendable {
    var availability: LocalAssistAvailability { get }
    /// The model's reply to `request`. Throws when the model is unavailable or fails, and stops
    /// when its task is cancelled.
    func respond(to request: LocalAssistRequest) async throws -> LocalAssistReply
}

enum LocalAssistError: Error, Equatable, Sendable {
    case unavailable(LocalAssistUnavailableReason)
    case timedOut
}

/// The backend on an SDK or platform without an on-device model.
struct LocalAssistUnsupportedBackend: LocalAssistBackend {
    var availability: LocalAssistAvailability { .unavailable(.deviceNotSupported) }

    func respond(to request: LocalAssistRequest) async throws -> LocalAssistReply {
        throw LocalAssistError.unavailable(.deviceNotSupported)
    }
}

enum LocalAssist {
    /// How long one side call may run, as the server plugins' `GENERATION_TIMEOUT_MS`.
    static let timeout: Duration = .seconds(15)

    /// This device's on-device model: Apple Foundation Models where the SDK has it.
    static func systemBackend() -> any LocalAssistBackend {
        #if canImport(FoundationModels)
        AppleFoundationModelsBackend()
        #else
        LocalAssistUnsupportedBackend()
        #endif
    }

    /// `backend`'s reply to `request`, or `LocalAssistError.timedOut` once `timeout` passes, which
    /// also cancels the model call.
    static func respond(
        using backend: any LocalAssistBackend,
        to request: LocalAssistRequest,
        timeout: Duration = timeout
    ) async throws -> LocalAssistReply {
        try await withThrowingTaskGroup(of: LocalAssistReply.self) { group in
            group.addTask { try await backend.respond(to: request) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw LocalAssistError.timedOut
            }
            defer { group.cancelAll() }
            // Two children: the first to finish, a reply or the timeout, decides.
            return try await group.next()!
        }
    }
}
