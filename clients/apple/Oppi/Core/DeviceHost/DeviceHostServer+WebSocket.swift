import Foundation

/// WebSocket session/app-event streams, session command dispatch, and runtime event broadcast
/// for `DeviceHostServer`.
extension DeviceHostServer {
    // MARK: - WebSocket Routing

    /// Connect an in-process WebSocket. Returns false when the path is unknown/refused or
    /// the host is stopped.
    func connectWebSocket(
        id: UUID,
        url: URL,
        send: @escaping FrameSink
    ) async -> Bool {
        await prepareIfNeeded()
        guard !isStopped else { return false }
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? url.path
        let segments = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

        if segments == ["app", "events", "stream"] {
            appEventSockets[id] = AppEventSocket(id: id, send: send)
            sendJSON(.object([
                "type": .string("app_events_connected"),
                "serverTime": .number(Double(Date.nowMs())),
                "snapshotRequired": .bool(false),
            ]), to: send)
            return true
        }

        if segments.count == 5,
           segments[0] == "workspaces",
           segments[2] == "sessions",
           segments[4] == "stream" {
            let workspaceId = segments[1]
            let sessionId = segments[3]
            guard let local = workspaces[workspaceId],
                  let record = try? await runtime.sessionSummary(id: sessionId),
                  record.workspaceId == workspaceId else {
                return false
            }

            sessionSockets[id] = SessionSocket(
                id: id,
                sessionId: sessionId,
                workspaceId: workspaceId,
                send: send
            )
            mapper.seedSession(
                sessionId: record.id,
                conversationId: record.conversationId,
                isRunning: record.status.isRunning
            )

            // Match the server's exact focused-stream handshake: `stream_connected` then `connected`.
            sendJSON(.object([
                "type": .string("stream_connected"),
                "userName": .string(displayName),
                "serverDictationAvailable": .bool(false),
            ]), to: send)

            let session = record.makeSession(workspaceName: local.workspace.name)
            sendJSON(addingSessionId(.object([
                "type": .string("connected"),
                "session": DeviceHostEventMapper.encodeToJSONValue(session) ?? .object([:]),
                "currentSeq": .number(0),
                "runtimeEpoch": .string(runtimeEpoch),
            ]), sessionId: sessionId), to: send)
            return true
        }

        return false
    }

    func disconnectWebSocket(id: UUID) async {
        let removed = sessionSockets.removeValue(forKey: id)
        appEventSockets.removeValue(forKey: id)
        if let removed, removed.attached {
            let stillAttached = sessionSockets.values.contains {
                $0.sessionId == removed.sessionId && $0.attached
            }
            if !stillAttached {
                await runtime.detach(sessionId: removed.sessionId)
            }
        }
    }

    func receiveWebSocketText(id: UUID, text: String) async {
        guard let socket = sessionSockets[id] else { return }
        let frames = await processSessionCommand(
            text: text,
            workspaceId: socket.workspaceId,
            sessionId: socket.sessionId,
            socketId: id
        )
        for frame in frames {
            sendJSON(addingSessionId(frame, sessionId: socket.sessionId), to: socket.send)
        }
    }

    func processSessionCommand(
        text: String,
        workspaceId: String,
        sessionId: String,
        socketId: UUID?
    ) async -> [JSONValue] {
        guard let data = text.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(JSONValue.self, from: data),
              let object = decoded.objectValue,
              let type = object["type"]?.stringValue else {
            return [Self.commandResultFrame(command: "unknown", requestId: nil, success: false, error: "Invalid JSON frame")]
        }

        let requestId = object["requestId"]?.stringValue

        switch type {
        case "attach":
            guard let transcript = try? await runtime.attach(sessionId: sessionId) else {
                return [Self.commandResultFrame(command: "attach", requestId: requestId, success: false, error: "Session not found")]
            }
            if let socketId { sessionSockets[socketId]?.attached = true }
            mapper.seedSession(
                sessionId: transcript.summary.id,
                conversationId: transcript.summary.conversationId,
                entries: transcript.entries,
                isRunning: transcript.summary.status.isRunning,
                liveDoc: transcript.liveDoc
            )
            let snapshot = DeviceHostEventMapper.snapshotFrame(
                conversationId: transcript.summary.conversationId,
                head: transcript.head,
                entries: transcript.entries,
                liveDoc: transcript.liveDoc,
                inboxDoc: transcript.inboxDoc,
                extensionUIDoc: mapper.extensionUIDoc(sessionId: transcript.summary.id),
                hasOlder: false
            )
            var frames = [snapshot]
            if let requestId {
                frames.append(Self.commandResultFrame(command: "attach", requestId: requestId, success: true))
            }
            return frames

        case "detach":
            if let socketId { sessionSockets[socketId]?.attached = false }
            let stillAttached = sessionSockets.values.contains {
                $0.sessionId == sessionId && $0.attached
            }
            if !stillAttached {
                await runtime.detach(sessionId: sessionId)
            }
            if let requestId {
                return [Self.commandResultFrame(command: "detach", requestId: requestId, success: true)]
            }
            return []

        case "older":
            guard let summary = try? await runtime.sessionSummary(id: sessionId) else {
                return [Self.commandResultFrame(command: "older", requestId: requestId, success: false, error: "Session not found")]
            }
            let older = JSONValue.object([
                "type": .string("older"),
                "conversationId": .number(Double(summary.conversationId)),
                "entries": .array([]),
                "hasOlder": .bool(false),
            ])
            var frames = [older]
            if let requestId {
                frames.append(Self.commandResultFrame(command: "older", requestId: requestId, success: true))
            }
            return frames

        case "prompt":
            guard let message = object["message"]?.stringValue else {
                return [Self.commandResultFrame(command: "prompt", requestId: requestId, success: false, error: "Missing message")]
            }
            let clientTurnId = object["clientTurnId"]?.stringValue
            let streamingBehavior = object["streamingBehavior"]?.stringValue
            var frames: [JSONValue] = []
            if let clientTurnId {
                frames.append(Self.turnAckFrame(command: "prompt", clientTurnId: clientTurnId, stage: "accepted", requestId: requestId))
            }
            do {
                try await submitPrompt(
                    sessionId: sessionId,
                    text: message,
                    requestId: requestId ?? UUID().uuidString,
                    whenBusy: streamingBehavior
                )
                if let clientTurnId {
                    frames.append(Self.turnAckFrame(command: "prompt", clientTurnId: clientTurnId, stage: "dispatched", requestId: requestId))
                }
                frames.append(Self.commandResultFrame(command: "prompt", requestId: requestId, success: true))
                return frames
            } catch {
                frames.append(Self.commandResultFrame(command: "prompt", requestId: requestId, success: false, error: error.localizedDescription))
                return frames
            }

        case "stop", "stop_session":
            var frames: [JSONValue] = [
                .object([
                    "type": .string("stop_requested"),
                    "source": .string("user"),
                ]),
            ]
            do {
                try await runtime.abort(sessionId: sessionId)
                frames.append(.object([
                    "type": .string("stop_confirmed"),
                    "source": .string("user"),
                ]))
                frames.append(Self.commandResultFrame(command: type, requestId: requestId, success: true))
                return frames
            } catch {
                frames.append(.object([
                    "type": .string("stop_failed"),
                    "source": .string("user"),
                    "reason": .string(error.localizedDescription),
                ]))
                frames.append(Self.commandResultFrame(command: type, requestId: requestId, success: false, error: error.localizedDescription))
                return frames
            }

        case "get_state":
            guard let record = try? await runtime.sessionSummary(id: sessionId) else {
                return [Self.commandResultFrame(command: "get_state", requestId: requestId, success: false, error: "Session not found")]
            }
            let session = record.makeSession(workspaceName: workspaceName(for: workspaceId))
            return [
                DeviceHostEventMapper.stateFrame(session: session),
                Self.commandResultFrame(command: "get_state", requestId: requestId, success: true),
            ]

        case "get_queue":
            let inbox = (try? await runtime.sessionTranscript(id: sessionId))?.inboxDoc
                ?? .object(["steering": .array([]), "followUp": .array([])])
            let steering = inbox.objectValue?["steering"] ?? .array([])
            let followUp = inbox.objectValue?["followUp"] ?? .array([])
            return [
                .object([
                    "type": .string("queue_state"),
                    "queue": .object([
                        "version": .number(1),
                        "steering": steering,
                        "followUp": followUp,
                    ]),
                ]),
                Self.commandResultFrame(command: "get_queue", requestId: requestId, success: true),
            ]

        case "get_commands":
            return [
                Self.commandResultFrame(
                    command: "get_commands",
                    requestId: requestId,
                    success: true,
                    data: .object(["commands": .array([])])
                ),
            ]

        case "set_session_name":
            let name = object["name"]?.stringValue ?? ""
            guard let session = await applySessionName(sessionId: sessionId, name: name) else {
                return [Self.commandResultFrame(command: "set_session_name", requestId: requestId, success: false, error: "Session not found")]
            }
            return [
                DeviceHostEventMapper.stateFrame(session: session),
                Self.commandResultFrame(command: "set_session_name", requestId: requestId, success: true),
            ]

        case "set_model":
            let resolvedModel: String?
            if let provider = object["provider"]?.stringValue,
               let modelId = object["modelId"]?.stringValue,
               !provider.isEmpty, !modelId.isEmpty {
                resolvedModel = "\(provider)/\(modelId)"
            } else {
                resolvedModel = object["model"]?.stringValue
            }
            guard let model = resolvedModel, !model.isEmpty else {
                return [Self.commandResultFrame(command: "set_model", requestId: requestId, success: false, error: "Missing model")]
            }
            do {
                guard let updated = try await runtime.setModel(sessionId: sessionId, model: model) else {
                    return [Self.commandResultFrame(command: "set_model", requestId: requestId, success: false, error: "Session not found")]
                }
                let session = updated.makeSession(workspaceName: workspaceName(for: workspaceId))
                broadcastAppEvent(DeviceHostEventMapper.appSessionSummaryFrame(
                    session: session,
                    emittedAt: Date.nowMs()
                ))
                return [
                    DeviceHostEventMapper.stateFrame(session: session),
                    Self.commandResultFrame(command: "set_model", requestId: requestId, success: true),
                ]
            } catch {
                return [Self.commandResultFrame(command: "set_model", requestId: requestId, success: false, error: error.localizedDescription)]
            }

        case "set_thinking_level":
            guard let level = object["level"]?.stringValue, !level.isEmpty else {
                return [Self.commandResultFrame(command: "set_thinking_level", requestId: requestId, success: false, error: "Missing thinking level")]
            }
            do {
                guard let updated = try await runtime.setThinkingLevel(sessionId: sessionId, level: level) else {
                    return [Self.commandResultFrame(command: "set_thinking_level", requestId: requestId, success: false, error: "Session not found")]
                }
                let session = updated.makeSession(workspaceName: workspaceName(for: workspaceId))
                broadcastAppEvent(DeviceHostEventMapper.appSessionSummaryFrame(
                    session: session,
                    emittedAt: Date.nowMs()
                ))
                return [
                    DeviceHostEventMapper.stateFrame(session: session),
                    Self.commandResultFrame(command: "set_thinking_level", requestId: requestId, success: true),
                ]
            } catch {
                return [Self.commandResultFrame(command: "set_thinking_level", requestId: requestId, success: false, error: error.localizedDescription)]
            }

        default:
            // Every other command the runtime runs is the server's own handler in the device bundle.
            guard runtime.runtimeCommands.contains(type) else {
                return [Self.commandResultFrame(
                    command: type,
                    requestId: requestId,
                    success: false,
                    error: "Command not supported on this device"
                )]
            }
            do {
                let data = try await runtime.runCommand(sessionId: sessionId, frame: text)
                return [Self.commandResultFrame(command: type, requestId: requestId, success: true, data: data)]
            } catch {
                return [Self.commandResultFrame(command: type, requestId: requestId, success: false, error: error.localizedDescription)]
            }
        }
    }

    /// The session commands `processSessionCommand` answers itself; with the runtime's own
    /// (`DeviceSessionRuntime.runtimeCommands`), what `capabilities.sessionCommands` lists.
    static let hostSessionCommands: Set<String> = [
        "attach", "detach", "older", "prompt", "stop", "stop_session", "get_state", "get_queue",
        "get_commands", "set_session_name", "set_model", "set_thinking_level",
    ]

    // MARK: - Runtime event pump

    func handleRuntimeEvent(_ event: DeviceRuntimeEvent) async {
        guard let record = try? await runtime.sessionSummary(id: event.sessionId) else { return }
        let wsName = workspaceName(for: record.workspaceId)
        let session = record.makeSession(workspaceName: wsName)
        let mapped = mapper.map(
            event,
            session: session,
            conversationId: record.conversationId,
            nowMs: Date.nowMs()
        )

        for frame in mapped.sessionFrames {
            broadcastSessionFrame(frame, sessionId: event.sessionId)
        }
        for appEvent in mapped.appEvents {
            broadcastAppEvent(appEvent)
        }
        if mapped.answeredRunEnded {
            suggestAfterRun(session: session)
        }
    }

    func broadcastSessionFrame(_ frame: JSONValue, sessionId: String) {
        let isConversationUpdate = frame.objectValue?["type"]?.stringValue == "update"
        guard let encoded = encodeJSON(addingSessionId(frame, sessionId: sessionId)) else { return }
        for socket in sessionSockets.values where socket.sessionId == sessionId {
            if isConversationUpdate, !socket.attached { continue }
            socket.send(encoded)
        }
    }

    func addingSessionId(_ frame: JSONValue, sessionId: String) -> JSONValue {
        guard var object = frame.objectValue else { return frame }
        if object["sessionId"] == nil {
            object["sessionId"] = .string(sessionId)
        }
        return .object(object)
    }

    func broadcastAppEvent(_ frame: JSONValue) {
        guard let encoded = encodeJSON(frame) else { return }
        for socket in appEventSockets.values {
            socket.send(encoded)
        }
    }

    private func sendJSON(_ frame: JSONValue, to sink: FrameSink) {
        guard let encoded = encodeJSON(frame) else { return }
        sink(encoded)
    }

    private func encodeJSON(_ value: JSONValue) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func turnAckFrame(
        command: String,
        clientTurnId: String,
        stage: String,
        requestId: String?
    ) -> JSONValue {
        var obj: [String: JSONValue] = [
            "type": .string("turn_ack"),
            "command": .string(command),
            "clientTurnId": .string(clientTurnId),
            "stage": .string(stage),
            "duplicate": .bool(false),
        ]
        if let requestId { obj["requestId"] = .string(requestId) }
        return .object(obj)
    }

    private static func commandResultFrame(
        command: String,
        requestId: String?,
        success: Bool,
        data: JSONValue? = nil,
        error: String? = nil
    ) -> JSONValue {
        var obj: [String: JSONValue] = [
            "type": .string("command_result"),
            "command": .string(command),
            "success": .bool(success),
        ]
        if let requestId { obj["requestId"] = .string(requestId) }
        if let data { obj["data"] = data }
        if let error { obj["error"] = .string(error) }
        return .object(obj)
    }
}
