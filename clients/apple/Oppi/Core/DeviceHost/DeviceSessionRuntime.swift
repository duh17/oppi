import Foundation

/// A `(name, json)` event of a session's runtime (`PiRuntime.EventHandler` in `PiDeviceKit`): `frames`
/// (`{ frames }`, classic frames every socket of the session gets), `conversation` (`{ socket, generation,
/// frame }`, a frame of one socket's conversation stream for its attach `generation`), and `run`
/// (`{ state: "started" }` or `{ state: "settled", answered }`). The runtime's own `facts` update the session
/// record and stay inside it. `lost` (`{ sockets }`) comes from `PiDeviceSessionRuntime` itself: it stopped a
/// session's runtime under attached sockets, whose streams are gone; they are attached no longer.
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

/// A session's record and every entry of its conversation, oldest first, as the conversation stream shows them.
struct DeviceRuntimeSessionTranscript: Sendable, Equatable {
    var summary: DeviceRuntimeSessionSummary
    var entries: [ConversationEntryView]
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
/// store (lazily opened on attach/prompt/resume and closed when idle & detached); tests and
/// DEBUG demos run it on the faux provider.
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
    /// The session's record and all its entries (lazily opening its store if needed). Returns nil if unknown.
    func sessionTranscript(id: String) async throws -> DeviceRuntimeSessionTranscript?
    /// The session's queue as `get_queue` answers it: `{ steering, followUp }`; nil if unknown.
    func queue(sessionId: String) async throws -> JSONValue?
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
    /// Attaches socket `socketId` to the session's conversation stream with a client `attach` frame
    /// (JSON), keeping its runtime open while any socket is attached; returns the first frame, nil
    /// when the session is unknown. Later frames arrive as `conversation` events for the socket,
    /// tagged with `generation`.
    func attach(sessionId: String, socketId: String, generation: Int, frame: String) async throws -> JSONValue?
    /// Ends socket `socketId`'s conversation stream; closes the runtime when idle and no socket is attached.
    func detach(sessionId: String, socketId: String) async
    /// The `older` page of socket `socketId` for a client `older` frame (JSON).
    func older(sessionId: String, socketId: String, frame: String) async throws -> JSONValue
    /// Shows composer suggestions for the turn that ended with entry `after`; false when that turn
    /// is no longer the newest.
    func suggest(sessionId: String, items: [String], after: Int) async throws -> Bool
    /// Reopen and resume any sessions in `workspaceId` that were interrupted mid-turn before relaunch.
    func resumeInterruptedSessions(workspaceId: String) async throws
    /// Session command types the runtime runs itself (`runCommand`): the server's handlers in the device bundle.
    var runtimeCommands: Set<String> { get }
    /// Runs one client command frame (JSON) of `sessionId` in its runtime; returns the `command_result` data.
    func runCommand(sessionId: String, frame: String) async throws -> JSONValue
    /// The runtimes' `frames`, `conversation`, `run` and `lost` events across sessions.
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
