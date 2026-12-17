import Foundation

/// A raw `(name, json)` event emitted by a pi-durable runtime (matching `PiRuntime.EventHandler`
/// in `PiDeviceKit`).
struct DeviceRuntimeEvent: Sendable, Equatable {
    let sessionId: String
    let name: String
    let json: String
}

/// Workspace and store locations passed when opening an on-device runtime.
struct DeviceRuntimeWorkspaceConfig: Sendable, Equatable {
    let workspaceId: String
    /// Confined workspace folder visible in Files (On My iPhone › Oppi/<workspace>).
    let workspaceURL: URL
    /// Per-workspace directory holding `sessions.json` and one per-session SQLite store
    /// folder (`<sessionId>/session.sqlite`), strictly outside the workspace folder.
    let sessionsDirectoryURL: URL
    /// The workspace's instructions (Workspace Settings › Instructions), appended to every
    /// session's system prompt.
    var systemPrompt: String?
}

/// Lightweight per-session metadata returned by list/summary calls without materializing
/// full conversation transcripts or opening idle SQLite stores.
struct DeviceRuntimeSessionSummary: Sendable, Equatable {
    let id: String
    let workspaceId: String
    let conversationId: Int
    var name: String?
    var status: SessionStatus
    var model: String?
    var thinkingLevel: String?
    var createdAt: Date
    var lastActivity: Date
    var messageCount: Int
    var tokens: TokenUsage
    var cost: Double
    /// The context's size and the model's window, as the runtime last reported them.
    var contextTokens: Int?
    var contextWindow: Int?
    var firstMessage: String?
    var lastMessage: String?

    /// No name yet, or an empty one: what `auto-name` may title.
    var isUnnamed: Bool { name?.isEmpty ?? true }

    func makeSession(workspaceName: String) -> Session {
        Session(
            id: id,
            workspaceId: workspaceId,
            workspaceName: workspaceName,
            name: name,
            status: status,
            createdAt: createdAt,
            lastActivity: lastActivity,
            model: model,
            messageCount: messageCount,
            tokens: tokens,
            cost: cost,
            contextTokens: contextTokens,
            contextWindow: contextWindow,
            firstMessage: firstMessage,
            lastMessage: lastMessage,
            thinkingLevel: thinkingLevel,
            runtime: .oppi,
            engine: .durable
        )
    }

    func makeSummary(workspaceName: String) -> SessionSummary {
        SessionSummary(from: makeSession(workspaceName: workspaceName))
    }
}

/// Full projected transcript and live documents for one attached/inspected session.
struct DeviceRuntimeSessionTranscript: Sendable, Equatable {
    var summary: DeviceRuntimeSessionSummary
    var head: Int
    var entries: [ConversationEntryView]
    var liveDoc: JSONValue
    var inboxDoc: JSONValue
}

/// Thread-safe multi-consumer fan-out for `DeviceRuntimeEvent` streams.
/// Registers continuations synchronously so callers of `events()` never miss early events.
final class DeviceRuntimeEventHub: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<DeviceRuntimeEvent>.Continuation] = [:]
    private var closed = false

    func makeStream() -> AsyncStream<DeviceRuntimeEvent> {
        AsyncStream { continuation in
            let id = UUID()
            let alreadyClosed = lock.withLock { () -> Bool in
                if closed { return true }
                continuations[id] = continuation
                return false
            }
            if alreadyClosed {
                continuation.finish()
                return
            }
            continuation.onTermination = { [weak self] _ in
                self?.remove(id: id)
            }
        }
    }

    func yield(_ event: DeviceRuntimeEvent) {
        let targets = lock.withLock { Array(continuations.values) }
        for continuation in targets {
            continuation.yield(event)
        }
    }

    func finish() {
        let targets = lock.withLock { () -> [AsyncStream<DeviceRuntimeEvent>.Continuation] in
            closed = true
            let all = Array(continuations.values)
            continuations.removeAll()
            return all
        }
        for continuation in targets {
            continuation.finish()
        }
    }

    private func remove(id: UUID) {
        lock.withLock {
            _ = continuations.removeValue(forKey: id)
        }
    }
}

/// Narrow runtime boundary behind `DeviceHostServer`.
///
/// `PiDeviceSessionRuntime` backs each session with its own `PiDeviceKit.PiRuntime` + SQLite
/// store (lazily opened on attach/prompt/resume and closed when idle & detached), while
/// `ScriptedDeviceSessionRuntime` provides deterministic execution for unit tests and
/// DEBUG simulator demos.
protocol DeviceSessionRuntime: Sendable {
    /// Open (or verify open) the workspace metadata index and folder.
    func openWorkspace(_ config: DeviceRuntimeWorkspaceConfig) async throws
    /// Forget `workspaceId` and any session still listed in it, so nothing writes its index again.
    func closeWorkspace(workspaceId: String) async
    /// Replace the instructions of an open workspace; open sessions use them from their next model request.
    func setWorkspaceSystemPrompt(workspaceId: String, systemPrompt: String?) async
    /// Push updated custom endpoint registrations to any open session runtimes.
    func setCustomEndpoints(_ endpoints: [StoredModelEndpoint]) async
    /// List lightweight session summaries for `workspaceId` (or all open workspaces when nil).
    func listSessions(workspaceId: String?) async throws -> [DeviceRuntimeSessionSummary]
    /// Return lightweight metadata for a single session, or nil if unknown.
    func sessionSummary(id: String) async throws -> DeviceRuntimeSessionSummary?
    /// Load projected transcript and live documents for a single session (lazily opening its
    /// store if needed). Returns nil if unknown.
    func sessionTranscript(id: String) async throws -> DeviceRuntimeSessionTranscript?
    /// Create a new durable session in `workspaceId`.
    func createSession(workspaceId: String, name: String?, model: String?) async throws -> DeviceRuntimeSessionSummary
    /// Rename an existing session.
    func renameSession(id: String, name: String) async throws -> DeviceRuntimeSessionSummary?
    /// Name a session that has none yet, in one step so a rename meanwhile is never overwritten.
    /// Nil when the session is unknown or already named.
    func nameSessionIfUnnamed(id: String, name: String) async throws -> DeviceRuntimeSessionSummary?
    /// Update the model on an existing session.
    func setModel(sessionId: String, model: String) async throws -> DeviceRuntimeSessionSummary?
    /// Update the thinking level on an existing session.
    func setThinkingLevel(sessionId: String, level: String) async throws -> DeviceRuntimeSessionSummary?
    /// Delete an existing session, aborting any running turn and removing its store files.
    func deleteSession(id: String) async throws -> Bool
    /// Submit a user prompt to `sessionId` with optional busy behavior (`"steer"` / `"followUp"`).
    func prompt(sessionId: String, text: String, requestId: String, whenBusy: String?) async throws
    /// Abort an in-flight turn on `sessionId`.
    func abort(sessionId: String) async throws
    /// Mark `sessionId` as attached (keeps its runtime open while attached) and return its transcript.
    func attach(sessionId: String) async throws -> DeviceRuntimeSessionTranscript?
    /// Mark `sessionId` as detached; closes its runtime when idle.
    func detach(sessionId: String) async
    /// Reopen and resume any sessions in `workspaceId` that were interrupted mid-turn before relaunch.
    func resumeInterruptedSessions(workspaceId: String) async throws
    /// Session command types the runtime runs itself (`runCommand`): the server's handlers in the device bundle.
    var runtimeCommands: Set<String> { get }
    /// Runs one client command frame (JSON) of `sessionId` in its runtime; returns the `command_result` data.
    func runCommand(sessionId: String, frame: String) async throws -> JSONValue
    /// Raw `(name, json)` event stream emitted by pi-durable across sessions.
    func events() -> AsyncStream<DeviceRuntimeEvent>
    /// Cleanly close open runtimes and finish event streams.
    func close() async
}

extension DeviceSessionRuntime {
    func prompt(sessionId: String, text: String, requestId: String) async throws {
        try await prompt(sessionId: sessionId, text: text, requestId: requestId, whenBusy: nil)
    }

    func setCustomEndpoints(_ endpoints: [StoredModelEndpoint]) async {}
}
