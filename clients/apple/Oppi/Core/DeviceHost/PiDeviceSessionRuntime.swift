import Foundation
import OSLog
import PiDeviceKit

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "PiDeviceRuntime")

/// On-device runtime backed by `PiDeviceKit.PiRuntime`: one per-session SQLite store
/// (`<sessionsDirectoryURL>/<sessionId>/session.sqlite`) opened lazily on attach, prompt,
/// configure, or interrupted-turn resume, and closed when idle and detached.
///
/// Session list metadata lives in `<sessionsDirectoryURL>/sessions.json` written atomically
/// (errors propagated, never swallowed). Deleting a session aborts any active turn, stops
/// its watch, closes its runtime, removes its store directory wholesale (`session.sqlite`,
/// `-wal`, `-shm`), and removes its index entry.
actor PiDeviceSessionRuntime: DeviceSessionRuntime {
    struct Configuration: Sendable {
        /// Shared with the provider host and every other session, so OAuth refreshes once per provider.
        var credentials: PiCredentialStore
        /// Returns currently enabled custom model endpoints (non-secret config only).
        var customEndpointsProvider: (@Sendable () -> [StoredModelEndpoint])?
        /// Optional per-host proxy route provider (e.g. embedded Tailscale SOCKS5 proxy).
        var proxyRouteProvider: (@Sendable (_ host: String) -> PiRuntimeProxyRoute?)?
        /// Overrides the API base URL for every built-in provider registered in the runtime
        /// (tests point this at a local stub server).
        var baseURL: String?
        var partialIntervalMs: Int?
        /// Tests only: awaited before a session runtime's `open`, `configure`, `attach`, `close` and
        /// `tearDown` calls so a test can hold a session mid-open, mid-configure, mid-attach, mid-close or
        /// mid-tearDown and race other calls against it; also before `openWorkspace` (with the workspace
        /// id), to hold the host's prepare there.
        var beforeRuntimeCallForTesting: (@Sendable (_ sessionId: String, _ call: String) async -> Void)?
        /// Codemode limits for every session's runtime; nil leaves the `codemode` tool out.
        var codemodeLimits: CodemodeLimits?
        /// DEBUG demos only: scripted model steps (PiDeviceKit's `faux` open config, JSON) that every session runs
        /// on the faux provider instead of its model, so a simulator shows real tool calls with no key or network.
        var fauxStepsJSON: String?
        /// What the system prompt calls this device: "iPhone" or "iPad" (`DeviceHostIdentity.deviceKind`).
        var deviceKind: String
        /// The MCP servers the app runs in process, read as each session opens; nil offers none
        /// (`PhoneToolsService.inProcessMCPServers`).
        var mcpServers: (@Sendable () async -> [PiMCPServer])?
        /// The network MCP servers the owner added, read as each session opens; nil offers none
        /// (`DeviceMcpService.remoteServers`).
        var remoteMCPServers: (@Sendable () async -> [PiRemoteMCPServer])?

        init(
            credentials: PiCredentialStore = .app,
            customEndpointsProvider: (@Sendable () -> [StoredModelEndpoint])? = nil,
            proxyRouteProvider: (@Sendable (_ host: String) -> PiRuntimeProxyRoute?)? = nil,
            baseURL: String? = nil,
            partialIntervalMs: Int? = nil,
            beforeRuntimeCallForTesting: (@Sendable (_ sessionId: String, _ call: String) async -> Void)? = nil,
            codemodeLimits: CodemodeLimits? = nil,
            fauxStepsJSON: String? = nil,
            deviceKind: String = "iPhone",
            mcpServers: (@Sendable () async -> [PiMCPServer])? = nil,
            remoteMCPServers: (@Sendable () async -> [PiRemoteMCPServer])? = nil
        ) {
            self.mcpServers = mcpServers
            self.remoteMCPServers = remoteMCPServers
            self.credentials = credentials
            self.customEndpointsProvider = customEndpointsProvider
            self.proxyRouteProvider = proxyRouteProvider
            self.baseURL = baseURL
            self.partialIntervalMs = partialIntervalMs
            self.beforeRuntimeCallForTesting = beforeRuntimeCallForTesting
            self.codemodeLimits = codemodeLimits
            self.fauxStepsJSON = fauxStepsJSON
            self.deviceKind = deviceKind
        }
    }

    private struct ModelRef: Codable, Sendable, Equatable {
        let provider: String
        let modelId: String

        var canonical: String { "\(provider)/\(modelId)" }
    }

    private struct OpenRequest: Codable {
        let model: ModelRef
        let providers: [String]
        let customEndpoints: [StoredModelEndpoint]?
        let thinkingLevel: String?
        let baseUrl: String?
        let partialIntervalMs: Int?
        let workspacePrompt: String?
        let faux: JSONValue?
        let sessionId: String
        let device: String
    }

    /// The session record's facts, as `PiDevice` reports them with a snapshot and whenever they change (`facts`).
    private struct Facts: Decodable {
        struct Tokens: Decodable {
            let input: Int
            let output: Int
            let cacheRead: Int
            let cacheWrite: Int
        }

        /// The context's size, and the model's window when known.
        struct Context: Decodable {
            let tokens: Int
            let window: Int?
        }

        let tokens: Tokens
        let cost: Double
        let context: Context
        let model: String?
        let thinkingLevel: String?
        let messageCount: Int
        let firstMessage: String?
        let lastMessage: String?
        let running: Bool
    }

    /// A run started, or settled (`answered`: it ended without a failure or a stop).
    private struct RunEvent: Decodable {
        let state: String
        let answered: Bool?
    }

    private struct ConfigureRequest: Codable {
        let model: ModelRef?
        let thinkingLevel: String?
    }

    /// The `snapshot` frame a fresh attach gets, and the record's facts.
    private struct SnapshotPayload: Decodable {
        let frame: ConversationStreamSnapshot
        let facts: Facts
    }

    /// Every entry of the conversation, oldest first, and the record's facts.
    private struct EntriesPayload: Decodable {
        let entries: [ConversationEntryView]
        let facts: Facts
    }

    private struct PersistedSessionMetadata: Codable, Sendable {
        var id: String
        var conversationId: Int
        var name: String?
        var model: String?
        var thinkingLevel: String?
        var createdAt: Double
        var lastActivity: Double
        var messageCount: Int
        var tokens: TokenUsage
        var cost: Double
        var contextTokens: Int?
        var contextWindow: Int?
        var firstMessage: String?
        var lastMessage: String?
        /// True while a turn is in flight so an uncheckpointed kill resumes on next launch.
        var wasRunning: Bool?
    }

    private struct WorkspaceSessionsFile: Codable, Sendable {
        var sessions: [PersistedSessionMetadata] = []
    }

    private struct RawEvent: Sendable {
        let name: String
        let json: String
    }

    private struct WorkspaceState {
        var config: DeviceRuntimeWorkspaceConfig
        let indexURL: URL
        let defaultModel: ModelRef
    }

    private struct OpenSessionHandle {
        let runtime: PiRuntime
        let internalContinuation: AsyncStream<RawEvent>.Continuation
        let eventConsumer: Task<Void, Never>
    }

    static let defaultModelCanonical = "anthropic/\(PiDeviceCatalog.defaultAnthropicModelId)"
    private static let defaultModel = ModelRef(
        provider: "anthropic",
        modelId: PiDeviceCatalog.defaultAnthropicModelId
    )

    private let configuration: Configuration
    private let eventHub = DeviceRuntimeEventHub()

    private var workspaces: [String: WorkspaceState] = [:]
    private var summaries: [String: DeviceRuntimeSessionSummary] = [:]
    private var sessionWasRunning: [String: Bool] = [:]
    private var openSessions: [String: OpenSessionHandle] = [:]
    private var openingSessionTasks: [String: Task<OpenSessionHandle, Error>] = [:]
    /// Idle closes still checkpointing and closing their store; an open or delete of the same
    /// session waits for them so two connections never share one `session.sqlite`.
    private var closingSessionTasks: [String: Task<Void, Never>] = [:]
    /// Sockets attached to each session's conversation stream; a session with any stays open.
    private var attachedSockets: [String: Set<String>] = [:]
    private var deletedSessions: Set<String> = []
    private var activeOperations: [String: Int] = [:]
    /// Sessions stopped in the background while a codemode script ran; reopened and resumed on return.
    private var suspendedSessions: Set<String> = []

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    nonisolated func events() -> AsyncStream<DeviceRuntimeEvent> {
        eventHub.makeStream()
    }

    nonisolated var runtimeCommands: Set<String> { PiDeviceSessionCommands.forwarded }

    // MARK: - DeviceSessionRuntime

    func openWorkspace(_ config: DeviceRuntimeWorkspaceConfig) async throws {
        await configuration.beforeRuntimeCallForTesting?(config.workspaceId, "openWorkspace")
        if workspaces[config.workspaceId] != nil { return }

        let fileManager = FileManager.default
        try fileManager.createDirectory(at: config.workspaceURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: config.sessionsDirectoryURL, withIntermediateDirectories: true)

        let indexURL = config.sessionsDirectoryURL.appendingPathComponent("sessions.json", isDirectory: false)
        let persisted = try Self.loadWorkspaceSessions(from: indexURL)

        workspaces[config.workspaceId] = WorkspaceState(
            config: config,
            indexURL: indexURL,
            defaultModel: Self.defaultModel
        )

        var seenIds: Set<String> = []
        var mutatedIndex = false
        for item in persisted.sessions {
            let storeFile = Self.storeFileURL(in: config.sessionsDirectoryURL, sessionId: item.id)
            // Keep metadata even if the lazy store file has not been created yet (brand-new idle session),
            // unless its store directory was explicitly deleted outside the app after creation.
            let summary = DeviceRuntimeSessionSummary(
                id: item.id,
                workspaceId: config.workspaceId,
                conversationId: item.conversationId,
                name: item.name,
                status: (item.wasRunning == true && fileManager.fileExists(atPath: storeFile.path)) ? .busy : .ready,
                model: item.model ?? Self.defaultModel.canonical,
                thinkingLevel: item.thinkingLevel,
                createdAt: Date(timeIntervalSince1970: item.createdAt),
                lastActivity: Date(timeIntervalSince1970: item.lastActivity),
                messageCount: item.messageCount,
                tokens: item.tokens,
                cost: item.cost,
                contextTokens: item.contextTokens,
                contextWindow: item.contextWindow,
                firstMessage: item.firstMessage,
                lastMessage: item.lastMessage
            )
            summaries[item.id] = summary
            sessionWasRunning[item.id] = item.wasRunning == true
            seenIds.insert(item.id)
        }

        // Reconcile any store directory present on disk that wasn't recorded in `sessions.json`.
        if let entries = try? fileManager.contentsOfDirectory(
            at: config.sessionsDirectoryURL,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for dirURL in entries {
                let isDir = (try? dirURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }
                let sessionId = dirURL.lastPathComponent
                guard !seenIds.contains(sessionId) else { continue }
                let sqliteURL = dirURL.appendingPathComponent("session.sqlite", isDirectory: false)
                guard fileManager.fileExists(atPath: sqliteURL.path) else { continue }
                let mtime = (try? dirURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                summaries[sessionId] = DeviceRuntimeSessionSummary(
                    id: sessionId,
                    workspaceId: config.workspaceId,
                    conversationId: 1,
                    name: nil,
                    status: .ready,
                    model: Self.defaultModel.canonical,
                    thinkingLevel: nil,
                    createdAt: mtime,
                    lastActivity: mtime,
                    messageCount: 0,
                    tokens: TokenUsage(input: 0, output: 0),
                    cost: 0,
                    firstMessage: nil,
                    lastMessage: nil
                )
                sessionWasRunning[sessionId] = false
                mutatedIndex = true
            }
        }

        if mutatedIndex {
            try persistWorkspaceIndex(workspaceId: config.workspaceId)
        }
    }

    func closeWorkspace(workspaceId: String) async {
        workspaces.removeValue(forKey: workspaceId)
        for summary in summaries.values where summary.workspaceId == workspaceId {
            summaries.removeValue(forKey: summary.id)
            sessionWasRunning.removeValue(forKey: summary.id)
        }
    }

    func setWorkspaceSystemPrompt(workspaceId: String, systemPrompt: String?) async {
        guard workspaces[workspaceId] != nil else { return }
        workspaces[workspaceId]?.config.systemPrompt = systemPrompt
        // An open in flight may have read the old text: let it finish, then update every open session.
        for (sessionId, opening) in openingSessionTasks where summaries[sessionId]?.workspaceId == workspaceId {
            _ = try? await opening.value
        }
        for (sessionId, handle) in openSessions where summaries[sessionId]?.workspaceId == workspaceId {
            do {
                _ = try await handle.runtime.call("setWorkspacePrompt", systemPrompt ?? "")
            } catch {
                logger.error(
                    "Failed to update instructions of session \(sessionId, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    func setCustomEndpoints(_ endpoints: [StoredModelEndpoint]) async {
        guard let encoded = try? JSONEncoder().encode(endpoints) else { return }
        let json = String(decoding: encoded, as: UTF8.self)
        for (_, opening) in openingSessionTasks {
            _ = try? await opening.value
        }
        for (sessionId, handle) in openSessions {
            do {
                _ = try await handle.runtime.call("setCustomEndpoints", json)
            } catch {
                logger.error(
                    "Failed to update custom endpoints of session \(sessionId, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    func resumeInterruptedSessions(workspaceId: String) async throws {
        guard workspaces[workspaceId] != nil else { return }
        let candidates = summaries.values
            .filter { $0.workspaceId == workspaceId && sessionWasRunning[$0.id] == true }
            .map(\.id)
        for sessionId in candidates {
            pinOperation(sessionId: sessionId)
            do {
                let handle = try await ensureOpenSession(sessionId: sessionId)
                _ = try await handle.runtime.call("resume")
                // If the turn had already finished before kill, sync idle state and close if detached.
                let snap = try await snapshot(of: handle)
                applyMetadata(snap.facts, entries: snap.frame.entries, sessionId: sessionId)
                if summaries[sessionId]?.status.isRunning == false {
                    sessionWasRunning[sessionId] = false
                    try? persistWorkspaceIndex(workspaceId: workspaceId)
                }
                unpinOperation(sessionId: sessionId)
                await closeSessionIfIdleAndDetached(sessionId: sessionId)
            } catch {
                logger.error(
                    "Failed to resume interrupted session \(sessionId, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                sessionWasRunning[sessionId] = false
                if var summary = summaries[sessionId], summary.status.isRunning {
                    summary.status = .ready
                    summaries[sessionId] = summary
                }
                try? persistWorkspaceIndex(workspaceId: workspaceId)
                unpinOperation(sessionId: sessionId)
                await closeSessionIfIdleAndDetached(sessionId: sessionId)
            }
        }
    }

    func listSessions(workspaceId: String?) async throws -> [DeviceRuntimeSessionSummary] {
        summaries.values
            .filter { workspaceId == nil || $0.workspaceId == workspaceId }
            .sorted { lhs, rhs in
                if lhs.lastActivity != rhs.lastActivity { return lhs.lastActivity > rhs.lastActivity }
                return lhs.id < rhs.id
            }
    }

    func sessionSummary(id: String) async throws -> DeviceRuntimeSessionSummary? {
        summaries[id]
    }

    func sessionTranscript(id: String) async throws -> DeviceRuntimeSessionTranscript? {
        guard summaries[id] != nil else { return nil }
        pinOperation(sessionId: id)
        do {
            let handle = try await ensureOpenSession(sessionId: id)
            let raw = try await handle.runtime.call("entries")
            let payload = try JSONDecoder().decode(EntriesPayload.self, from: Data(raw.utf8))
            applyMetadata(payload.facts, entries: payload.entries, sessionId: id)
            let transcript = summaries[id].map { DeviceRuntimeSessionTranscript(summary: $0, entries: payload.entries) }
            unpinOperation(sessionId: id)
            await closeSessionIfIdleAndDetached(sessionId: id)
            return transcript
        } catch {
            unpinOperation(sessionId: id)
            await closeSessionIfIdleAndDetached(sessionId: id)
            throw error
        }
    }

    func queue(sessionId: String) async throws -> JSONValue? {
        guard summaries[sessionId] != nil else { return nil }
        pinOperation(sessionId: sessionId)
        do {
            let handle = try await ensureOpenSession(sessionId: sessionId)
            let raw = try await handle.runtime.call("queue")
            unpinOperation(sessionId: sessionId)
            await closeSessionIfIdleAndDetached(sessionId: sessionId)
            return try JSONDecoder().decode(JSONValue.self, from: Data(raw.utf8))
        } catch {
            unpinOperation(sessionId: sessionId)
            await closeSessionIfIdleAndDetached(sessionId: sessionId)
            throw error
        }
    }

    func createSession(
        workspaceId: String,
        name: String?,
        model: String?
    ) async throws -> DeviceRuntimeSessionSummary {
        guard let workspace = workspaces[workspaceId] else {
            throw DeviceRuntimeError.workspaceNotOpen(workspaceId)
        }
        let modelRef = Self.parseModel(model, default: workspace.defaultModel)
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (trimmedName?.isEmpty == false) ? trimmedName : nil
        let sessionId = "\(workspaceId)-\(UUID().uuidString.lowercased().prefix(8))"
        let now = Date()

        let summary = DeviceRuntimeSessionSummary(
            id: sessionId,
            workspaceId: workspaceId,
            conversationId: 1,
            name: resolvedName,
            status: .ready,
            model: modelRef.canonical,
            thinkingLevel: nil,
            createdAt: now,
            lastActivity: now,
            messageCount: 0,
            tokens: TokenUsage(input: 0, output: 0),
            cost: 0,
            firstMessage: nil,
            lastMessage: nil
        )
        summaries[sessionId] = summary
        sessionWasRunning[sessionId] = false
        deletedSessions.remove(sessionId)

        do {
            try persistWorkspaceIndex(workspaceId: workspaceId)
        } catch {
            summaries.removeValue(forKey: sessionId)
            sessionWasRunning.removeValue(forKey: sessionId)
            throw error
        }
        return summary
    }

    func renameSession(id: String, name: String) async throws -> DeviceRuntimeSessionSummary? {
        guard var summary = summaries[id] else { return nil }
        let previous = summary
        summary.name = name
        summary.lastActivity = Date()
        summaries[id] = summary
        do {
            try persistWorkspaceIndex(workspaceId: summary.workspaceId)
        } catch {
            summaries[id] = previous
            throw error
        }
        return summary
    }

    func nameSessionIfUnnamed(id: String, name: String) async throws -> DeviceRuntimeSessionSummary? {
        guard summaries[id]?.isUnnamed == true else { return nil }
        return try await renameSession(id: id, name: name)
    }

    func setModel(sessionId: String, model: String) async throws -> DeviceRuntimeSessionSummary? {
        guard let summary = summaries[sessionId],
              let workspace = workspaces[summary.workspaceId] else { return nil }
        let modelRef = Self.parseModel(model, default: workspace.defaultModel)
        try await configurePersistedStoreIfNeeded(
            sessionId: sessionId,
            workspace: workspace,
            request: ConfigureRequest(model: modelRef, thinkingLevel: nil)
        )
        guard var current = summaries[sessionId] else { return nil }
        let previous = current
        current.model = modelRef.canonical
        current.lastActivity = Date()
        summaries[sessionId] = current
        do {
            try persistWorkspaceIndex(workspaceId: current.workspaceId)
        } catch {
            summaries[sessionId] = previous
            throw error
        }
        return current
    }

    func setThinkingLevel(sessionId: String, level: String) async throws -> DeviceRuntimeSessionSummary? {
        guard let summary = summaries[sessionId],
              let workspace = workspaces[summary.workspaceId] else { return nil }
        try await configurePersistedStoreIfNeeded(
            sessionId: sessionId,
            workspace: workspace,
            request: ConfigureRequest(model: nil, thinkingLevel: level)
        )
        guard var current = summaries[sessionId] else { return nil }
        let previous = current
        current.thinkingLevel = level
        current.lastActivity = Date()
        summaries[sessionId] = current
        do {
            try persistWorkspaceIndex(workspaceId: current.workspaceId)
        } catch {
            summaries[sessionId] = previous
            throw error
        }
        return current
    }

    private func configurePersistedStoreIfNeeded(
        sessionId: String,
        workspace: WorkspaceState,
        request: ConfigureRequest
    ) async throws {
        let storeFile = Self.storeFileURL(in: workspace.config.sessionsDirectoryURL, sessionId: sessionId)
        // A store being opened right now applies stale open settings unless configured too.
        guard openSessions[sessionId] != nil
            || openingSessionTasks[sessionId] != nil
            || FileManager.default.fileExists(atPath: storeFile.path) else {
            return
        }
        pinOperation(sessionId: sessionId)
        do {
            let handle = try await ensureOpenSession(sessionId: sessionId)
            let body = try JSONEncoder().encode(request)
            await configuration.beforeRuntimeCallForTesting?(sessionId, "configure")
            _ = try await handle.runtime.call("configure", String(decoding: body, as: UTF8.self))
            unpinOperation(sessionId: sessionId)
            await closeSessionIfIdleAndDetached(sessionId: sessionId)
        } catch {
            unpinOperation(sessionId: sessionId)
            await closeSessionIfIdleAndDetached(sessionId: sessionId)
            throw error
        }
    }

    func deleteSession(id: String) async throws -> Bool {
        guard let summary = summaries[id],
              let workspace = workspaces[summary.workspaceId] else { return false }

        let previousWasRunning = sessionWasRunning[id]

        // Mark deleted first so any in-flight open or event immediately discards itself.
        deletedSessions.insert(id)
        attachedSockets.removeValue(forKey: id)

        // Wait for any in-flight open or idle close to finish before closing cleanly.
        await awaitClosing(sessionId: id)
        if let opening = openingSessionTasks.removeValue(forKey: id) {
            if let handle = try? await opening.value {
                openSessions.removeValue(forKey: id)
                await tearDownSessionHandle(handle, sessionId: id, abortFirst: true)
            }
        }
        if let handle = openSessions.removeValue(forKey: id) {
            await tearDownSessionHandle(handle, sessionId: id, abortFirst: true)
        }

        // Delete the per-session store directory outright (session.sqlite, -wal, -shm).
        let storeDir = Self.storeDirectoryURL(in: workspace.config.sessionsDirectoryURL, sessionId: id)
        if FileManager.default.fileExists(atPath: storeDir.path) {
            try FileManager.default.removeItem(at: storeDir)
        }

        summaries.removeValue(forKey: id)
        sessionWasRunning.removeValue(forKey: id)
        do {
            try persistWorkspaceIndex(workspaceId: summary.workspaceId)
        } catch {
            // Restore summary so a retry can rewrite sessions.json without waiting for relaunch.
            summaries[id] = summary
            if let previousWasRunning {
                sessionWasRunning[id] = previousWasRunning
            }
            deletedSessions.remove(id)
            throw error
        }
        return true
    }

    func prompt(sessionId: String, text: String, requestId: String, whenBusy: String? = nil) async throws {
        guard let existing = summaries[sessionId] else {
            throw DeviceRuntimeError.sessionNotFound(sessionId)
        }
        pinOperation(sessionId: sessionId)
        do {
            let handle = try await ensureOpenSession(sessionId: sessionId)
            // Persist `wasRunning = true` before submitting so an immediate mid-turn kill resumes on relaunch.
            sessionWasRunning[sessionId] = true
            if var summary = summaries[sessionId] {
                summary.lastActivity = Date()
                if summary.firstMessage == nil { summary.firstMessage = text }
                summaries[sessionId] = summary
                try persistWorkspaceIndex(workspaceId: existing.workspaceId)
            }
            if let whenBusy, !whenBusy.isEmpty {
                _ = try await handle.runtime.call("submit", text, requestId, whenBusy)
            } else {
                _ = try await handle.runtime.call("submit", text, requestId)
            }
            unpinOperation(sessionId: sessionId)
            await closeSessionIfIdleAndDetached(sessionId: sessionId)
        } catch {
            sessionWasRunning[sessionId] = summaries[sessionId]?.status.isRunning ?? false
            try? persistWorkspaceIndex(workspaceId: existing.workspaceId)
            unpinOperation(sessionId: sessionId)
            await closeSessionIfIdleAndDetached(sessionId: sessionId)
            throw error
        }
    }

    func runCommand(sessionId: String, frame: String) async throws -> JSONValue {
        guard summaries[sessionId] != nil else {
            throw DeviceRuntimeError.sessionNotFound(sessionId)
        }
        pinOperation(sessionId: sessionId)
        do {
            let handle = try await ensureOpenSession(sessionId: sessionId)
            let raw = try await handle.runtime.call("command", frame, sessionId)
            unpinOperation(sessionId: sessionId)
            await closeSessionIfIdleAndDetached(sessionId: sessionId)
            return try JSONDecoder().decode(JSONValue.self, from: Data(raw.utf8))
        } catch {
            unpinOperation(sessionId: sessionId)
            await closeSessionIfIdleAndDetached(sessionId: sessionId)
            throw Self.commandError(error)
        }
    }

    /// A handler's own message, without the script's stack.
    private static func commandError(_ error: any Error) -> any Error {
        if case let PiRuntime.Failure.script(message) = error {
            return DeviceRuntimeError.command(message.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? message)
        }
        return error
    }

    func abort(sessionId: String) async throws {
        guard summaries[sessionId] != nil else {
            throw DeviceRuntimeError.sessionNotFound(sessionId)
        }
        guard let handle = openSessions[sessionId] else { return }
        _ = try await handle.runtime.call("abort")
    }

    func attach(sessionId: String, socketId: String, generation: Int, frame: String) async throws -> JSONValue? {
        guard summaries[sessionId] != nil, !deletedSessions.contains(sessionId) else { return nil }
        // Attached only once its stream started: a failed attach is never detached by its socket.
        pinOperation(sessionId: sessionId)
        let first: String
        do {
            let handle = try await ensureOpenSession(sessionId: sessionId)
            await configuration.beforeRuntimeCallForTesting?(sessionId, "attach")
            first = try await handle.runtime.call("attach", socketId, String(generation), frame)
            // A suspend that stopped this runtime during the call took its streams: the socket must reconnect.
            guard openSessions[sessionId]?.runtime === handle.runtime else {
                yieldLost(sessionId: sessionId, sockets: [socketId])
                throw DeviceRuntimeError.command("The session stopped while attaching")
            }
        } catch {
            unpinOperation(sessionId: sessionId)
            await closeSessionIfIdleAndDetached(sessionId: sessionId)
            throw Self.commandError(error)
        }
        unpinOperation(sessionId: sessionId)
        guard summaries[sessionId] != nil, !deletedSessions.contains(sessionId) else {
            await closeSessionIfIdleAndDetached(sessionId: sessionId)
            return nil
        }
        attachedSockets[sessionId, default: []].insert(socketId)
        return try JSONDecoder().decode(JSONValue.self, from: Data(first.utf8))
    }

    func detach(sessionId: String, socketId: String) async {
        attachedSockets[sessionId]?.remove(socketId)
        if attachedSockets[sessionId]?.isEmpty == true { attachedSockets.removeValue(forKey: sessionId) }
        if let handle = openSessions[sessionId] {
            _ = try? await handle.runtime.call("detach", socketId)
        }
        await closeSessionIfIdleAndDetached(sessionId: sessionId)
    }

    func older(sessionId: String, socketId: String, frame: String) async throws -> JSONValue {
        // Only an attached socket asks for pages, and it keeps the runtime open.
        guard attachedSockets[sessionId]?.contains(socketId) == true, let handle = openSessions[sessionId] else {
            throw DeviceRuntimeError.command("Send attach before older")
        }
        do {
            let raw = try await handle.runtime.call("older", socketId, frame)
            return try JSONDecoder().decode(JSONValue.self, from: Data(raw.utf8))
        } catch {
            throw Self.commandError(error)
        }
    }

    func suggest(sessionId: String, items: [String], after: Int) async throws -> Bool {
        // Only a chat that is still attached shows them; a closed session is not reopened for them.
        guard let handle = openSessions[sessionId] else { return false }
        let body = try JSONEncoder().encode(items.map { ["text": $0] })
        let raw = try await handle.runtime.call("suggest", String(decoding: body, as: UTF8.self), String(after))
        struct Shown: Decodable { let shown: Bool }
        return try JSONDecoder().decode(Shown.self, from: Data(raw.utf8)).shown
    }

    /// Cleanly closes every open session runtime and finishes all event streams.
    func close() async {
        let opening = openingSessionTasks
        openingSessionTasks.removeAll()
        for task in opening.values {
            task.cancel()
        }
        let active = openSessions
        openSessions.removeAll()
        attachedSockets.removeAll()
        for (sessionId, handle) in active {
            await tearDownSessionHandle(handle, sessionId: sessionId, abortFirst: false)
        }
        for closing in closingSessionTasks.values {
            await closing.value
        }
        closingSessionTasks.removeAll()
        workspaces.removeAll()
        summaries.removeAll()
        sessionWasRunning.removeAll()
        activeOperations.removeAll()
        eventHub.finish()
    }

    /// Test helper: ids of sessions whose store is open right now.
    func openSessionIdsForTesting() -> Set<String> {
        Set(openSessions.keys)
    }

    // MARK: - Background

    /// The app is about to be suspended while codemode scripts run: stops every open session that runs one, as a
    /// kill would. Its store keeps the turn and the script's journal (pi-durable's codemode journal), so
    /// `resumeSuspendedSessions` replays finished nested calls without running them again. The sockets attached to a
    /// stopped session lose their streams with its runtime: a `lost` event names them, and the host closes them so
    /// each client reconnects and attaches again from its cursor. Returns how many stopped.
    @discardableResult
    func suspendCodemodeSessions() async -> Int {
        var stoppedIds: [String] = []
        let candidates = Array(openSessions)
        for (sessionId, handle) in candidates where await handle.runtime.runningCodemodeScripts() > 0 {
            guard openSessions[sessionId]?.runtime === handle.runtime else { continue }
            openSessions.removeValue(forKey: sessionId)
            suspendedSessions.insert(sessionId)
            if let sockets = attachedSockets.removeValue(forKey: sessionId) {
                yieldLost(sessionId: sessionId, sockets: sockets.sorted())
            }
            handle.eventConsumer.cancel()
            handle.internalContinuation.finish()
            closingSessionTasks[sessionId] = Task {
                await self.configuration.beforeRuntimeCallForTesting?(sessionId, "tearDown")
                await handle.runtime.tearDown(retainDatabase: false)
            }
            stoppedIds.append(sessionId)
        }
        for sessionId in stoppedIds {
            await awaitClosing(sessionId: sessionId)
        }
        return stoppedIds.count
    }

    /// Tells the host that `sockets` lost their streams with a stopped runtime, so it closes them.
    private func yieldLost(sessionId: String, sockets: [String]) {
        guard let lost = try? JSONEncoder().encode(["sockets": sockets]) else { return }
        eventHub.yield(DeviceRuntimeEvent(sessionId: sessionId, name: "lost", json: String(decoding: lost, as: UTF8.self)))
    }

    /// Back from the background: reopens the sessions `suspendCodemodeSessions` stopped and resumes their turns.
    func resumeSuspendedSessions() async {
        let suspended = suspendedSessions
        suspendedSessions.removeAll()
        for sessionId in suspended where summaries[sessionId] != nil && !deletedSessions.contains(sessionId) {
            pinOperation(sessionId: sessionId)
            do {
                let handle = try await ensureOpenSession(sessionId: sessionId)
                _ = try await handle.runtime.call("resume")
            } catch {
                logger.error(
                    "Failed to resume session \(sessionId, privacy: .public) after the background: \(error.localizedDescription, privacy: .public)"
                )
            }
            unpinOperation(sessionId: sessionId)
            await closeSessionIfIdleAndDetached(sessionId: sessionId)
        }
    }

    /// Test helper: abruptly tears down open runtimes without calling `close` or checkpointing
    /// SQLite, simulating an OS kill mid-turn so a fresh runtime can prove durable resume.
    func simulateProcessKillForTesting() async {
        let opening = openingSessionTasks
        openingSessionTasks.removeAll()
        for task in opening.values {
            task.cancel()
        }
        let active = openSessions
        openSessions.removeAll()
        attachedSockets.removeAll()
        for handle in active.values {
            handle.eventConsumer.cancel()
            handle.internalContinuation.finish()
            await handle.runtime.tearDown()
        }
        eventHub.finish()
    }

    /// The session's name as the list shows it, for an MCP call's `oppi/caller`: its name, else its first message.
    private func sessionName(_ sessionId: String) -> String? {
        guard let summary = summaries[sessionId] else { return nil }
        return summary.name ?? summary.firstMessage
    }

    // MARK: - Lazy per-session runtime lifecycle

    private func pinOperation(sessionId: String) {
        activeOperations[sessionId, default: 0] += 1
    }

    private func unpinOperation(sessionId: String) {
        let next = (activeOperations[sessionId] ?? 0) - 1
        if next <= 0 {
            activeOperations.removeValue(forKey: sessionId)
        } else {
            activeOperations[sessionId] = next
        }
    }

    private func ensureOpenSession(sessionId: String) async throws -> OpenSessionHandle {
        await awaitClosing(sessionId: sessionId)
        guard !deletedSessions.contains(sessionId) else {
            throw DeviceRuntimeError.sessionNotFound(sessionId)
        }
        if let existing = openSessions[sessionId] {
            return existing
        }
        if let inFlight = openingSessionTasks[sessionId] {
            return try await inFlight.value
        }
        guard let summary = summaries[sessionId],
              let workspace = workspaces[summary.workspaceId] else {
            throw DeviceRuntimeError.sessionNotFound(sessionId)
        }

        let storeURL = Self.storeFileURL(in: workspace.config.sessionsDirectoryURL, sessionId: sessionId)
        let modelRef = Self.parseModel(summary.model, default: workspace.defaultModel)
        let thinkingLevel = summary.thinkingLevel
        let config = configuration

        let task = Task<OpenSessionHandle, Error> {
            let mcpServers = await config.mcpServers?() ?? []
            let remoteMCPServers = await config.remoteMCPServers?() ?? []
            let fileManager = FileManager.default
            try fileManager.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            let (internalStream, internalContinuation) = AsyncStream<RawEvent>.makeStream()

            let runtime = try await PiRuntime(
                configuration: PiRuntime.Configuration(
                    workspace: workspace.config.workspaceURL,
                    store: storeURL,
                    credentials: config.credentials,
                    proxyRouteProvider: config.proxyRouteProvider,
                    codemode: config.codemodeLimits,
                    mcpServers: mcpServers,
                    remoteMCPServers: remoteMCPServers,
                    sessionName: { [weak runtimeSelf = self] in await runtimeSelf?.sessionName(sessionId) }
                ),
                onLog: Self.logHandler,
                onEvent: { name, json in
                    internalContinuation.yield(RawEvent(name: name, json: json))
                }
            )

            do {
                let customEndpoints = config.customEndpointsProvider?() ?? []
                let faux: JSONValue? = config.fauxStepsJSON.flatMap {
                    try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
                }
                let openRequest = OpenRequest(
                    model: faux == nil ? modelRef : ModelRef(provider: "faux", modelId: modelRef.modelId),
                    providers: PiDeviceCatalog.builtInProviderIds,
                    customEndpoints: customEndpoints.isEmpty ? nil : customEndpoints,
                    thinkingLevel: thinkingLevel,
                    baseUrl: config.baseURL,
                    partialIntervalMs: config.partialIntervalMs,
                    workspacePrompt: workspaces[workspace.config.workspaceId]?.config.systemPrompt,
                    faux: faux,
                    sessionId: sessionId,
                    device: config.deviceKind
                )
                let openData = try JSONEncoder().encode(openRequest)
                await config.beforeRuntimeCallForTesting?(sessionId, "open")
                _ = try await runtime.call("open", String(decoding: openData, as: UTF8.self))

                let rawSnap = try await runtime.call("snapshot")
                let snap = try JSONDecoder().decode(SnapshotPayload.self, from: Data(rawSnap.utf8))

                // A `close()` that cancelled this open has already torn down every handle.
                guard !Task.isCancelled, !deletedSessions.contains(sessionId), summaries[sessionId] != nil else {
                    throw DeviceRuntimeError.sessionNotFound(sessionId)
                }

                // Install `openSessions[sessionId]` and apply snapshot metadata BEFORE starting
                // `eventConsumer` so buffered runtime events always see an installed handle and
                // never get overwritten by snapshot state.
                let consumer = Task { [weak runtimeSelf = self] in
                    for await event in internalStream {
                        guard let runtimeSelf else { break }
                        await runtimeSelf.consumeRuntimeEvent(sessionId: sessionId, name: event.name, json: event.json)
                    }
                }
                let handle = OpenSessionHandle(
                    runtime: runtime,
                    internalContinuation: internalContinuation,
                    eventConsumer: consumer
                )
                openSessions[sessionId] = handle
                applyMetadata(snap.facts, entries: snap.frame.entries, sessionId: sessionId)
                return openSessions[sessionId] ?? handle
            } catch {
                internalContinuation.finish()
                _ = try? await runtime.call("close")
                await runtime.tearDown(retainDatabase: false)
                throw error
            }
        }

        openingSessionTasks[sessionId] = task
        do {
            let handle = try await task.value
            openingSessionTasks.removeValue(forKey: sessionId)
            return handle
        } catch {
            openingSessionTasks.removeValue(forKey: sessionId)
            throw error
        }
    }

    private func closeSessionIfIdleAndDetached(sessionId: String) async {
        guard attachedSockets[sessionId] == nil else { return }
        guard (activeOperations[sessionId] ?? 0) == 0 else { return }
        guard sessionWasRunning[sessionId] != true else { return }
        guard let summary = summaries[sessionId], !summary.status.isRunning else { return }
        guard let handle = openSessions.removeValue(forKey: sessionId) else { return }
        closingSessionTasks[sessionId] = Task {
            await self.tearDownSessionHandle(handle, sessionId: sessionId, abortFirst: false)
        }
        await awaitClosing(sessionId: sessionId)
    }

    /// Waits until no idle close of `sessionId` is still tearing down its store connection.
    private func awaitClosing(sessionId: String) async {
        while let closing = closingSessionTasks[sessionId] {
            await closing.value
            if closingSessionTasks[sessionId] == closing {
                closingSessionTasks.removeValue(forKey: sessionId)
            }
        }
    }

    private func tearDownSessionHandle(_ handle: OpenSessionHandle, sessionId: String, abortFirst: Bool) async {
        if abortFirst {
            _ = try? await handle.runtime.call("abort")
        }
        handle.eventConsumer.cancel()
        handle.internalContinuation.finish()
        await configuration.beforeRuntimeCallForTesting?(sessionId, "close")
        _ = try? await handle.runtime.call("close")
        await handle.runtime.tearDown(retainDatabase: false)
    }

    // MARK: - Event handling

    private func consumeRuntimeEvent(sessionId: String, name: String, json: String) {
        guard !deletedSessions.contains(sessionId), var summary = summaries[sessionId] else { return }
        switch name {
        case "facts":
            guard let facts = try? JSONDecoder().decode(Facts.self, from: Data(json.utf8)) else { return }
            if facts.messageCount != summary.messageCount { summary.lastActivity = Date() }
            Self.apply(facts, to: &summary)
            summaries[sessionId] = summary
            // The record's status follows run starts and settlements (`run`), not the facts.
            return

        case "run":
            guard let run = try? JSONDecoder().decode(RunEvent.self, from: Data(json.utf8)) else { return }
            let running = run.state == "started"
            summary.status = running ? .busy : .ready
            summary.lastActivity = Date()
            summaries[sessionId] = summary
            // Persist `wasRunning` so a kill mid-turn resumes on the next launch.
            if running != (sessionWasRunning[sessionId] == true) || !running {
                sessionWasRunning[sessionId] = running
                try? persistWorkspaceIndex(workspaceId: summary.workspaceId)
            }
            eventHub.yield(DeviceRuntimeEvent(sessionId: sessionId, name: name, json: json))
            if !running, attachedSockets[sessionId] == nil {
                Task { [weak self] in
                    await self?.closeSessionIfIdleAndDetached(sessionId: sessionId)
                }
            }

        default:
            eventHub.yield(DeviceRuntimeEvent(sessionId: sessionId, name: name, json: json))
        }
    }

    private func snapshot(of handle: OpenSessionHandle) async throws -> SnapshotPayload {
        let raw = try await handle.runtime.call("snapshot")
        return try JSONDecoder().decode(SnapshotPayload.self, from: Data(raw.utf8))
    }

    private func applyMetadata(_ facts: Facts, entries: [ConversationEntryView], sessionId: String) {
        guard var summary = summaries[sessionId] else { return }
        Self.apply(facts, to: &summary)
        summary.status = facts.running ? .busy : .ready
        if let latest = Self.lastActivity(entries: entries) {
            summary.lastActivity = max(summary.lastActivity, latest)
        }
        summaries[sessionId] = summary
    }

    /// The facts the runtime reports into the session record. `pi.agent`'s model in SQLite wins over `sessions.json`.
    private static func apply(_ facts: Facts, to summary: inout DeviceRuntimeSessionSummary) {
        summary.tokens = TokenUsage(
            input: facts.tokens.input,
            output: facts.tokens.output,
            cacheRead: facts.tokens.cacheRead > 0 ? facts.tokens.cacheRead : nil,
            cacheWrite: facts.tokens.cacheWrite > 0 ? facts.tokens.cacheWrite : nil
        )
        summary.cost = facts.cost
        summary.contextTokens = facts.context.tokens
        summary.contextWindow = facts.context.window
        if let model = facts.model { summary.model = model }
        if let thinkingLevel = facts.thinkingLevel { summary.thinkingLevel = thinkingLevel }
        summary.messageCount = facts.messageCount
        if let first = facts.firstMessage { summary.firstMessage = first }
        if let last = facts.lastMessage { summary.lastMessage = last }
    }

    // MARK: - Workspace session index persistence (atomic, errors propagated)

    private func persistWorkspaceIndex(workspaceId: String) throws {
        guard let workspace = workspaces[workspaceId] else {
            throw DeviceRuntimeError.workspaceNotOpen(workspaceId)
        }
        let items: [PersistedSessionMetadata] = summaries.values
            .filter { $0.workspaceId == workspaceId }
            .sorted { $0.createdAt < $1.createdAt }
            .map { summary in
                PersistedSessionMetadata(
                    id: summary.id,
                    conversationId: summary.conversationId,
                    name: summary.name,
                    model: summary.model,
                    thinkingLevel: summary.thinkingLevel,
                    createdAt: summary.createdAt.timeIntervalSince1970,
                    lastActivity: summary.lastActivity.timeIntervalSince1970,
                    messageCount: summary.messageCount,
                    tokens: summary.tokens,
                    cost: summary.cost,
                    contextTokens: summary.contextTokens,
                    contextWindow: summary.contextWindow,
                    firstMessage: summary.firstMessage,
                    lastMessage: summary.lastMessage,
                    wasRunning: sessionWasRunning[summary.id] == true ? true : nil
                )
            }
        let file = WorkspaceSessionsFile(sessions: items)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(file)
        try FileManager.default.createDirectory(
            at: workspace.indexURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: workspace.indexURL, options: .atomic)
    }

    private static func loadWorkspaceSessions(from url: URL) throws -> WorkspaceSessionsFile {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return WorkspaceSessionsFile()
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(WorkspaceSessionsFile.self, from: data)
    }

    // MARK: - Helpers

    private static func storeDirectoryURL(in sessionsDirectoryURL: URL, sessionId: String) -> URL {
        let safe = DeviceHostStorage.sanitizedFolderName(sessionId)
        return sessionsDirectoryURL.appendingPathComponent(safe, isDirectory: true).standardizedFileURL
    }

    private static func storeFileURL(in sessionsDirectoryURL: URL, sessionId: String) -> URL {
        storeDirectoryURL(in: sessionsDirectoryURL, sessionId: sessionId)
            .appendingPathComponent("session.sqlite", isDirectory: false)
            .standardizedFileURL
    }

    private static let logHandler: PiRuntime.LogHandler = { level, message in
        if level >= 3 {
            logger.error("\(message, privacy: .private)")
        } else {
            logger.debug("\(message, privacy: .private)")
        }
    }

    private static func parseModel(_ raw: String?, default fallback: ModelRef) -> ModelRef {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return fallback
        }
        guard let slash = raw.firstIndex(of: "/") else {
            return ModelRef(provider: fallback.provider, modelId: raw)
        }
        let provider = String(raw[..<slash])
        let modelId = String(raw[raw.index(after: slash)...])
        guard !provider.isEmpty, !modelId.isEmpty else { return fallback }
        return ModelRef(provider: provider, modelId: modelId)
    }

    private static func lastActivity(entries: [ConversationEntryView]) -> Date? {
        var newest: Double?
        for entry in entries {
            guard let message = entry.model?.first?.objectValue,
                  let timestamp = message["timestamp"]?.numberValue else { continue }
            newest = max(newest ?? timestamp, timestamp)
        }
        guard let newest else { return nil }
        return Date(timeIntervalSince1970: newest / 1000)
    }
}

private enum DeviceRuntimeError: LocalizedError, Sendable {
    case workspaceNotOpen(String)
    case sessionNotFound(String)
    case command(String)

    var errorDescription: String? {
        switch self {
        case .workspaceNotOpen(let id): "Workspace is not open on this device: \(id)"
        case .sessionNotFound(let id): "Session not found: \(id)"
        case .command(let message): message
        }
    }
}
