#if DEBUG
import Foundation

/// Deterministic scripted implementation of `DeviceSessionRuntime` used by unit tests
/// and, in DEBUG builds behind `-oppi.deviceHostScriptedRuntime YES`, for simulator demos.
///
/// Emits the same pi-durable `view` events (`conversationId`, `entries`, `docs["pi.live"]`)
/// that `PiDeviceKit` emits, so `DeviceHostEventMapper` has a single translation path.
actor ScriptedDeviceSessionRuntime: DeviceSessionRuntime {
    struct ScriptedTurn: Sendable {
        var thinkingChunks: [String]
        var toolCall: ScriptedToolCall?
        var textChunks: [String]
        var chunkDelay: Duration

        init(
            thinkingChunks: [String] = [],
            toolCall: ScriptedToolCall? = nil,
            textChunks: [String],
            chunkDelay: Duration = .milliseconds(30)
        ) {
            self.thinkingChunks = thinkingChunks
            self.toolCall = toolCall
            self.textChunks = textChunks
            self.chunkDelay = chunkDelay
        }
    }

    struct ScriptedToolCall: Sendable {
        var name: String
        var arguments: [String: JSONValue]
        var output: String
        var isError: Bool
        /// Optional relative file path + UTF-8 contents to write inside the workspace folder.
        var writeFile: (relativePath: String, contents: String)?

        init(
            name: String,
            arguments: [String: JSONValue],
            output: String,
            isError: Bool = false,
            writeFile: (relativePath: String, contents: String)? = nil
        ) {
            self.name = name
            self.arguments = arguments
            self.output = output
            self.isError = isError
            self.writeFile = writeFile
        }
    }

    static let defaultModelId = "on-device/pi"

    /// The scripted runtime runs no Pi, so it runs none of the forwarded commands.
    nonisolated let runtimeCommands: Set<String> = []

    func runCommand(sessionId: String, frame: String) async throws -> JSONValue {
        throw ScriptedRuntimeCommandError()
    }

    private struct ScriptedRuntimeCommandError: LocalizedError {
        var errorDescription: String? { "Command not supported on this device" }
    }

    private struct SessionNode: Sendable {
        var summary: DeviceRuntimeSessionSummary
        var entries: [ConversationEntryView]
        var liveDoc: JSONValue
        var nextEntryId: Int
        var nextRunTaskId: Int
        var nextInputId: Int
    }

    private struct Generation: Sendable {
        let taskId: Int
        let inputId: Int
        var timestampMs: Double
        var thinking = ""
        var text = ""
        var toolCall: ScriptedToolCall?
        var toolCallId: String?
    }

    private let defaultModel: String
    private let turnBuilder: @Sendable (String) -> ScriptedTurn
    private let eventHub = DeviceRuntimeEventHub()
    private var workspaces: [String: DeviceRuntimeWorkspaceConfig] = [:]
    private var sessions: [String: SessionNode] = [:]
    private var sessionOrder: [String] = []
    private var nextConversationId = 1
    private var generations: [String: Generation] = [:]
    private var activeTurnTasks: [String: Task<Void, Never>] = [:]
    private(set) var lastPromptWhenBusy: String?

    init(
        defaultModel: String = ScriptedDeviceSessionRuntime.defaultModelId,
        turnBuilder: (@Sendable (String) -> ScriptedTurn)? = nil
    ) {
        self.defaultModel = defaultModel
        self.turnBuilder = turnBuilder ?? Self.defaultDemoTurn(for:)
    }

    static func defaultDemoTurn(for prompt: String) -> ScriptedTurn {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return ScriptedTurn(
            thinkingChunks: ["Planning an on-device response for \"\(trimmed)\"..."],
            toolCall: ScriptedToolCall(
                name: "write",
                arguments: [
                    "path": .string("index.html"),
                    "content": .string("<!doctype html>\n<html><body><h1>On-Device Oppi</h1></body></html>\n"),
                ],
                output: "Wrote index.html (68 bytes) in Workspace",
                writeFile: (
                    relativePath: "index.html",
                    contents: "<!doctype html>\n<html><body><h1>On-Device Oppi</h1><p>Created from: \(trimmed)</p></body></html>\n"
                )
            ),
            textChunks: [
                "Running directly on this device with no paired server. ",
                "I wrote `index.html` into your local Workspace folder ",
                "so you can open it in the file viewer or Files app.",
            ],
            chunkDelay: .milliseconds(180)
        )
    }

    nonisolated func events() -> AsyncStream<DeviceRuntimeEvent> {
        eventHub.makeStream()
    }

    func openWorkspace(_ config: DeviceRuntimeWorkspaceConfig) async throws {
        workspaces[config.workspaceId] = config
        try FileManager.default.createDirectory(at: config.workspaceURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: config.sessionsDirectoryURL, withIntermediateDirectories: true)
    }

    func closeWorkspace(workspaceId: String) async {
        workspaces.removeValue(forKey: workspaceId)
    }

    func setWorkspaceSystemPrompt(workspaceId: String, systemPrompt: String?) async {
        workspaces[workspaceId]?.systemPrompt = systemPrompt
    }

    func listSessions(workspaceId: String?) async throws -> [DeviceRuntimeSessionSummary] {
        sessionOrder.compactMap { id in
            guard let node = sessions[id] else { return nil }
            if let workspaceId, node.summary.workspaceId != workspaceId { return nil }
            return node.summary
        }
    }

    func sessionSummary(id: String) async throws -> DeviceRuntimeSessionSummary? {
        sessions[id]?.summary
    }

    func sessionTranscript(id: String) async throws -> DeviceRuntimeSessionTranscript? {
        guard let node = sessions[id] else { return nil }
        return DeviceRuntimeSessionTranscript(
            summary: node.summary,
            head: 0,
            entries: node.entries,
            liveDoc: node.liveDoc,
            inboxDoc: .object(["steering": .array([]), "followUp": .array([])])
        )
    }

    func createSession(
        workspaceId: String,
        name: String?,
        model: String?
    ) async throws -> DeviceRuntimeSessionSummary {
        let now = Date()
        let id = "local-\(UUID().uuidString.lowercased().prefix(8))"
        let conversationId = nextConversationId
        nextConversationId += 1
        let resolvedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = DeviceRuntimeSessionSummary(
            id: id,
            workspaceId: workspaceId,
            conversationId: conversationId,
            name: (resolvedName?.isEmpty == false) ? resolvedName : nil,
            status: .ready,
            model: model ?? defaultModel,
            thinkingLevel: nil,
            createdAt: now,
            lastActivity: now,
            messageCount: 0,
            tokens: TokenUsage(input: 0, output: 0),
            cost: 0,
            firstMessage: nil,
            lastMessage: nil
        )
        sessions[id] = SessionNode(
            summary: summary,
            entries: [],
            liveDoc: .object([:]),
            nextEntryId: 1,
            nextRunTaskId: 1,
            nextInputId: 1
        )
        sessionOrder.insert(id, at: 0)
        return summary
    }

    func renameSession(id: String, name: String) async throws -> DeviceRuntimeSessionSummary? {
        guard var node = sessions[id] else { return nil }
        node.summary.name = name
        node.summary.lastActivity = Date()
        sessions[id] = node
        return node.summary
    }

    func nameSessionIfUnnamed(id: String, name: String) async throws -> DeviceRuntimeSessionSummary? {
        guard sessions[id]?.summary.isUnnamed == true else { return nil }
        return try await renameSession(id: id, name: name)
    }

    func setModel(sessionId: String, model: String) async throws -> DeviceRuntimeSessionSummary? {
        guard var node = sessions[sessionId] else { return nil }
        node.summary.model = model
        node.summary.lastActivity = Date()
        sessions[sessionId] = node
        return node.summary
    }

    func setThinkingLevel(sessionId: String, level: String) async throws -> DeviceRuntimeSessionSummary? {
        guard var node = sessions[sessionId] else { return nil }
        node.summary.thinkingLevel = level
        node.summary.lastActivity = Date()
        sessions[sessionId] = node
        return node.summary
    }

    func deleteSession(id: String) async throws -> Bool {
        activeTurnTasks.removeValue(forKey: id)?.cancel()
        sessionOrder.removeAll { $0 == id }
        generations.removeValue(forKey: id)
        return sessions.removeValue(forKey: id) != nil
    }

    func attach(sessionId: String) async throws -> DeviceRuntimeSessionTranscript? {
        try await sessionTranscript(id: sessionId)
    }

    func detach(sessionId: String) async {}

    func resumeInterruptedSessions(workspaceId: String) async throws {}

    func close() async {
        for task in activeTurnTasks.values {
            task.cancel()
        }
        activeTurnTasks.removeAll()
        generations.removeAll()
        eventHub.finish()
    }

    func prompt(sessionId: String, text: String, requestId: String, whenBusy: String? = nil) async throws {
        lastPromptWhenBusy = whenBusy
        guard var node = sessions[sessionId] else {
            throw NSError(domain: "ScriptedDeviceSessionRuntime", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "Session not found",
            ])
        }

        activeTurnTasks.removeValue(forKey: sessionId)?.cancel()

        let now = Date()
        let nowMs = Double((now.timeIntervalSince1970 * 1000).rounded())
        let userEntryId = node.nextEntryId
        node.nextEntryId += 1
        let taskId = node.nextRunTaskId
        node.nextRunTaskId += 1
        let inputId = node.nextInputId
        node.nextInputId += 1

        let userEntry = DeviceHostEventMapper.projectEntry(ConversationEntryView(
            id: userEntryId,
            kind: "pi.user",
            model: [
                .object([
                    "role": .string("user"),
                    "content": .array([
                        .object([
                            "type": .string("text"),
                            "text": .string(text),
                        ]),
                    ]),
                    "timestamp": .number(nowMs),
                ]),
            ]
        ))

        let generation = Generation(taskId: taskId, inputId: inputId, timestampMs: nowMs)
        let initialLive = Self.liveDocument(generation)
        node.summary.status = .busy
        node.summary.lastActivity = now
        if node.summary.firstMessage == nil { node.summary.firstMessage = text }
        node.summary.lastMessage = text
        node.summary.messageCount += 1
        node.entries.append(userEntry)
        node.liveDoc = initialLive
        sessions[sessionId] = node
        generations[sessionId] = generation

        emitView(
            sessionId: sessionId,
            conversationId: node.summary.conversationId,
            entries: [userEntry],
            liveDoc: initialLive
        )

        let turn = turnBuilder(text)
        let workspaceConfig = workspaces[node.summary.workspaceId]
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runScriptedTurn(
                sessionId: sessionId,
                turn: turn,
                workspaceURL: workspaceConfig?.workspaceURL
            )
        }
        activeTurnTasks[sessionId] = task
    }

    func abort(sessionId: String) async throws {
        guard var node = sessions[sessionId] else { return }
        if let task = activeTurnTasks.removeValue(forKey: sessionId) {
            task.cancel()
        }
        let generation = generations.removeValue(forKey: sessionId)
        let timestampMs = Double(Date.nowMs())
        var committed: [ConversationEntryView] = []
        if let generation, !(generation.thinking.isEmpty && generation.text.isEmpty) {
            let entryId = node.nextEntryId
            node.nextEntryId += 1
            let entry = Self.assistantEntry(
                id: entryId,
                thinking: generation.thinking,
                text: generation.text,
                stopReason: "aborted",
                timestampMs: timestampMs
            )
            node.entries.append(entry)
            node.summary.messageCount += 1
            committed.append(entry)
        }
        let abortedLive: JSONValue = .object([
            "runFailure": .object([
                "taskId": .number(Double(generation?.taskId ?? node.nextRunTaskId)),
                "reason": .string("aborted"),
            ]),
        ])
        node.summary.status = .ready
        node.summary.lastActivity = Date()
        node.liveDoc = abortedLive
        sessions[sessionId] = node
        emitView(
            sessionId: sessionId,
            conversationId: node.summary.conversationId,
            entries: committed,
            liveDoc: abortedLive
        )
    }

    // MARK: - Turn execution

    private func runScriptedTurn(
        sessionId: String,
        turn: ScriptedTurn,
        workspaceURL: URL?
    ) async {
        guard let initialNode = sessions[sessionId] else { return }
        let conversationId = initialNode.summary.conversationId

        for chunk in turn.thinkingChunks {
            if Task.isCancelled { return }
            if turn.chunkDelay > .zero {
                try? await Task.sleep(for: turn.chunkDelay)
            }
            if Task.isCancelled { return }
            guard var generation = generations[sessionId] else { return }
            generation.thinking += chunk
            generations[sessionId] = generation
            let live = Self.liveDocument(generation)
            updateNode(sessionId) { $0.liveDoc = live }
            emitView(sessionId: sessionId, conversationId: conversationId, entries: [], liveDoc: live)
        }

        if let toolCall = turn.toolCall {
            if Task.isCancelled { return }
            let callId = "call-\(UUID().uuidString.lowercased().prefix(8))"
            guard var generation = generations[sessionId] else { return }
            generation.toolCall = toolCall
            generation.toolCallId = callId
            generations[sessionId] = generation
            let toolLive = Self.liveDocument(generation)
            updateNode(sessionId) { $0.liveDoc = toolLive }
            emitView(sessionId: sessionId, conversationId: conversationId, entries: [], liveDoc: toolLive)

            if let writeFile = toolCall.writeFile, let workspaceURL {
                if let target = try? DeviceHostStorage.confinedURL(
                    relativePath: writeFile.relativePath,
                    within: workspaceURL
                ) {
                    try? FileManager.default.createDirectory(
                        at: target.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try? Data(writeFile.contents.utf8).write(to: target, options: .atomic)
                }
            }

            if turn.chunkDelay > .zero {
                try? await Task.sleep(for: turn.chunkDelay)
            }
            if Task.isCancelled { return }
            guard var postToolGeneration = generations[sessionId],
                  var node = sessions[sessionId] else { return }

            let assistantId = node.nextEntryId
            let resultId = node.nextEntryId + 1
            node.nextEntryId += 2
            let timestampMs = Double(Date.nowMs())
            let assistant = Self.assistantToolEntry(
                id: assistantId,
                thinking: postToolGeneration.thinking,
                text: postToolGeneration.text,
                callId: callId,
                toolName: toolCall.name,
                arguments: toolCall.arguments,
                timestampMs: timestampMs
            )
            let result = Self.toolResultEntry(
                id: resultId,
                callId: callId,
                toolName: toolCall.name,
                output: toolCall.output,
                isError: toolCall.isError,
                timestampMs: timestampMs
            )
            postToolGeneration.thinking = ""
            postToolGeneration.text = ""
            postToolGeneration.toolCall = nil
            postToolGeneration.toolCallId = nil
            generations[sessionId] = postToolGeneration
            let nextLive = Self.liveDocument(postToolGeneration)
            node.entries.append(assistant)
            node.entries.append(result)
            node.summary.messageCount += 1
            node.summary.lastActivity = Date()
            node.liveDoc = nextLive
            sessions[sessionId] = node
            emitView(
                sessionId: sessionId,
                conversationId: conversationId,
                entries: [assistant, result],
                liveDoc: nextLive
            )
        }

        for chunk in turn.textChunks {
            if Task.isCancelled { return }
            if turn.chunkDelay > .zero {
                try? await Task.sleep(for: turn.chunkDelay)
            }
            if Task.isCancelled { return }
            guard var generation = generations[sessionId] else { return }
            generation.text += chunk
            generations[sessionId] = generation
            let live = Self.liveDocument(generation)
            updateNode(sessionId) { $0.liveDoc = live }
            emitView(sessionId: sessionId, conversationId: conversationId, entries: [], liveDoc: live)
        }

        if Task.isCancelled { return }
        if turn.chunkDelay > .zero {
            try? await Task.sleep(for: turn.chunkDelay)
        }
        if Task.isCancelled { return }
        guard let finalGeneration = generations.removeValue(forKey: sessionId),
              var node = sessions[sessionId] else { return }

        var committed: [ConversationEntryView] = []
        if !(finalGeneration.thinking.isEmpty && finalGeneration.text.isEmpty) {
            let finalEntryId = node.nextEntryId
            node.nextEntryId += 1
            let entry = Self.assistantEntry(
                id: finalEntryId,
                thinking: finalGeneration.thinking,
                text: finalGeneration.text,
                stopReason: "stop",
                timestampMs: Double(Date.nowMs())
            )
            node.entries.append(entry)
            node.summary.messageCount += 1
            if !finalGeneration.text.isEmpty {
                node.summary.lastMessage = finalGeneration.text
            }
            committed.append(entry)
        }
        node.summary.status = .ready
        node.summary.lastActivity = Date()
        node.liveDoc = .object([:])
        sessions[sessionId] = node
        activeTurnTasks.removeValue(forKey: sessionId)

        emitView(
            sessionId: sessionId,
            conversationId: conversationId,
            entries: committed,
            liveDoc: .object([:])
        )
    }

    private func updateNode(_ sessionId: String, _ mutate: (inout SessionNode) -> Void) {
        guard var node = sessions[sessionId] else { return }
        mutate(&node)
        sessions[sessionId] = node
    }

    private func emitView(
        sessionId: String,
        conversationId: Int,
        entries: [ConversationEntryView],
        liveDoc: JSONValue
    ) {
        var payload: [String: JSONValue] = [
            "conversationId": .number(Double(conversationId)),
            "docs": .object(["pi.live": liveDoc]),
        ]
        if !entries.isEmpty, let encodedEntries = DeviceHostEventMapper.encodeToJSONValue(entries) {
            payload["entries"] = encodedEntries
        }
        guard let data = try? JSONEncoder().encode(JSONValue.object(payload)),
              let json = String(data: data, encoding: .utf8) else { return }
        eventHub.yield(DeviceRuntimeEvent(sessionId: sessionId, name: "view", json: json))
    }

    private static func liveDocument(_ generation: Generation) -> JSONValue {
        var content: [JSONValue] = []
        if !generation.thinking.isEmpty {
            content.append(.object([
                "type": .string("thinking"),
                "thinking": .string(generation.thinking),
            ]))
        }
        if !generation.text.isEmpty {
            content.append(.object([
                "type": .string("text"),
                "text": .string(generation.text),
            ]))
        }
        if let toolCall = generation.toolCall, let callId = generation.toolCallId {
            content.append(.object([
                "type": .string("toolCall"),
                "id": .string(callId),
                "name": .string(toolCall.name),
                "arguments": .object(toolCall.arguments),
            ]))
        }

        var live: [String: JSONValue] = [
            "run": .object([
                "taskId": .number(Double(generation.taskId)),
                "inputs": .array([.number(Double(generation.inputId))]),
            ]),
        ]
        if !content.isEmpty {
            live["generation"] = .object([
                "attempt": .number(1),
                "message": .object([
                    "role": .string("assistant"),
                    "content": .array(content),
                    "timestamp": .number(generation.timestampMs),
                    "stopReason": .string("pending"),
                ]),
            ])
        }
        if let toolCall = generation.toolCall, let callId = generation.toolCallId {
            live["tools"] = .array([
                .object([
                    "callId": .string(callId),
                    "name": .string(toolCall.name),
                    "status": .string("running"),
                    "output": .string(""),
                ]),
            ])
        }
        return DeviceHostEventMapper.projectLiveDoc(.object(live))
    }

    private static func assistantEntry(
        id: Int,
        thinking: String,
        text: String,
        stopReason: String,
        timestampMs: Double
    ) -> ConversationEntryView {
        var content: [JSONValue] = []
        if !thinking.isEmpty {
            content.append(.object(["type": .string("thinking"), "thinking": .string(thinking)]))
        }
        if !text.isEmpty {
            content.append(.object(["type": .string("text"), "text": .string(text)]))
        }
        return DeviceHostEventMapper.projectEntry(ConversationEntryView(
            id: id,
            kind: "pi.assistant",
            model: [
                .object([
                    "role": .string("assistant"),
                    "content": .array(content),
                    "stopReason": .string(stopReason),
                    "timestamp": .number(timestampMs),
                ]),
            ]
        ))
    }

    private static func assistantToolEntry(
        id: Int,
        thinking: String,
        text: String,
        callId: String,
        toolName: String,
        arguments: [String: JSONValue],
        timestampMs: Double
    ) -> ConversationEntryView {
        var content: [JSONValue] = []
        if !thinking.isEmpty {
            content.append(.object(["type": .string("thinking"), "thinking": .string(thinking)]))
        }
        if !text.isEmpty {
            content.append(.object(["type": .string("text"), "text": .string(text)]))
        }
        content.append(.object([
            "type": .string("toolCall"),
            "id": .string(callId),
            "name": .string(toolName),
            "arguments": .object(arguments),
        ]))
        return DeviceHostEventMapper.projectEntry(ConversationEntryView(
            id: id,
            kind: "pi.assistant",
            model: [
                .object([
                    "role": .string("assistant"),
                    "content": .array(content),
                    "stopReason": .string("toolUse"),
                    "timestamp": .number(timestampMs),
                ]),
            ]
        ))
    }

    private static func toolResultEntry(
        id: Int,
        callId: String,
        toolName: String,
        output: String,
        isError: Bool,
        timestampMs: Double
    ) -> ConversationEntryView {
        DeviceHostEventMapper.projectEntry(ConversationEntryView(
            id: id,
            kind: "pi.tool-result",
            model: [
                .object([
                    "role": .string("toolResult"),
                    "toolCallId": .string(callId),
                    "toolName": .string(toolName),
                    "content": .array([
                        .object([
                            "type": .string("text"),
                            "text": .string(output),
                        ]),
                    ]),
                    "isError": .bool(isError),
                    "timestamp": .number(timestampMs),
                ]),
            ]
        ))
    }
}
#endif
