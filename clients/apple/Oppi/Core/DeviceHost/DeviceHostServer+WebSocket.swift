import Foundation

/// WebSocket session/app-event streams, session command dispatch, and runtime event broadcast
/// for `DeviceHostServer`.
extension DeviceHostServer {
    // MARK: - WebSocket Routing

    /// Connect an in-process WebSocket. Returns false when the path is unknown/refused or
    /// the host is stopped. `close` ends the socket from the host's side, as a server going away
    /// does, so its client reconnects.
    func connectWebSocket(
        id: UUID,
        url: URL,
        send: @escaping FrameSink,
        close: @escaping @Sendable () -> Void = {}
    ) async -> Bool {
        await prepareIfNeeded()
        guard !isStopped else { return false }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let path = components?.percentEncodedPath ?? url.path
        let encodedSegments = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let segments = encodedSegments.map { $0.removingPercentEncoding ?? $0 }

        guard let route = Self.matchRoute(transport: .webSocket, method: nil, segments: encodedSegments) else {
            return false
        }

        switch route.handler {
        case .appEventsStream:
            appEventSockets[id] = AppEventSocket(id: id, send: send)
            sendJSON(.object([
                "type": .string("app_events_connected"),
                "serverTime": .number(Double(Date.nowMs())),
                "snapshotRequired": .bool(false),
            ]), to: send)
            return true

        case .sessionStream:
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
                send: send,
                close: close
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
                "session": Self.jsonValue(session) ?? .object([:]),
                "currentSeq": .number(0),
                "runtimeEpoch": .string(runtimeEpoch),
            ]), sessionId: sessionId), to: send)
            return true

        default:
            return false
        }
    }

    func disconnectWebSocket(id: UUID) async {
        let removed = sessionSockets.removeValue(forKey: id)
        appEventSockets.removeValue(forKey: id)
        if let removed, removed.attached {
            await runtime.detach(sessionId: removed.sessionId, socketId: id.uuidString)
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
        // The conversation stream is the runtime's, per socket (the server's `durable-conversation-stream.ts`);
        // like a server's, it is socket-only and answers with a result only for a request id.
        case "attach", "detach", "older":
            guard let socketId else {
                return Self.streamReply(command: type, requestId: requestId, error: "The conversation stream is socket-only")
            }
            let socket = socketId.uuidString
            switch type {
            case "attach":
                // Frames the stream sends before its first one is answered wait behind it; frames of the
                // socket's earlier attach still on their way carry its generation and are dropped.
                guard var current = sessionSockets[socketId] else { return [] }
                current.generation += 1
                current.attaching = []
                sessionSockets[socketId] = current
                let first: JSONValue?
                do {
                    first = try await runtime.attach(
                        sessionId: sessionId,
                        socketId: socket,
                        generation: current.generation,
                        frame: text
                    )
                } catch {
                    // A failed attach keeps the socket's earlier stream, so its frames still count.
                    sessionSockets[socketId]?.attaching = nil
                    if sessionSockets[socketId]?.generation == current.generation {
                        sessionSockets[socketId]?.generation = current.generation - 1
                    }
                    return Self.streamReply(command: type, requestId: requestId, error: error.localizedDescription)
                }
                let waiting = sessionSockets[socketId]?.attaching ?? []
                sessionSockets[socketId]?.attaching = nil
                guard let first else {
                    return Self.streamReply(command: type, requestId: requestId, error: "Session not found")
                }
                sessionSockets[socketId]?.attached = true
                return [first] + waiting + Self.streamReply(command: type, requestId: requestId)
            case "detach":
                sessionSockets[socketId]?.attached = false
                await runtime.detach(sessionId: sessionId, socketId: socket)
                return Self.streamReply(command: type, requestId: requestId)
            default:
                do {
                    let page = try await runtime.older(sessionId: sessionId, socketId: socket, frame: text)
                    return [page] + Self.streamReply(command: type, requestId: requestId)
                } catch {
                    return Self.streamReply(command: type, requestId: requestId, error: error.localizedDescription)
                }
            }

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
                Self.stateFrame(session: session),
                Self.commandResultFrame(command: "get_state", requestId: requestId, success: true),
            ]

        case "get_queue":
            let queue = (try? await runtime.queue(sessionId: sessionId))?.objectValue
            let steering = queue?["steering"] ?? .array([])
            let followUp = queue?["followUp"] ?? .array([])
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
                Self.stateFrame(session: session),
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
                broadcastAppEvent(Self.appSessionSummaryFrame(
                    session: session,
                    emittedAt: Date.nowMs()
                ))
                return [
                    Self.stateFrame(session: session),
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
                broadcastAppEvent(Self.appSessionSummaryFrame(
                    session: session,
                    emittedAt: Date.nowMs()
                ))
                return [
                    Self.stateFrame(session: session),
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

    /// One runtime event: classic frames for every socket of the session, a conversation frame for
    /// one socket's current attach, a run start or settlement, which the session record (`state`,
    /// `session_summary`) follows, or sockets whose streams the runtime lost, which the host closes
    /// so each client reconnects and attaches again from its cursor.
    func handleRuntimeEvent(_ event: DeviceRuntimeEvent) async {
        let data = Data(event.json.utf8)
        switch event.name {
        case "frames":
            struct Frames: Decodable { let frames: [JSONValue] }
            guard let payload = try? JSONDecoder().decode(Frames.self, from: data) else { return }
            for frame in payload.frames {
                broadcastSessionFrame(frame, sessionId: event.sessionId)
            }

        case "conversation":
            struct Conversation: Decodable {
                let socket: String
                let generation: Int
                let frame: JSONValue
            }
            guard let payload = try? JSONDecoder().decode(Conversation.self, from: data),
                  let id = UUID(uuidString: payload.socket),
                  let socket = sessionSockets[id], socket.sessionId == event.sessionId,
                  payload.generation == socket.generation else { return }
            if socket.attaching != nil {
                sessionSockets[id]?.attaching?.append(payload.frame)
                return
            }
            guard socket.attached,
                  let encoded = encodeJSON(addingSessionId(payload.frame, sessionId: event.sessionId)) else { return }
            socket.send(encoded)

        case "lost":
            struct Lost: Decodable { let sockets: [String] }
            guard let payload = try? JSONDecoder().decode(Lost.self, from: data) else { return }
            for socketId in payload.sockets {
                guard let id = UUID(uuidString: socketId),
                      sessionSockets[id]?.sessionId == event.sessionId,
                      let socket = sessionSockets.removeValue(forKey: id) else { continue }
                socket.close()
                // Drops whatever the runtime still holds for it, so an idle session can close.
                await runtime.detach(sessionId: event.sessionId, socketId: socketId)
            }

        case "run":
            struct Run: Decodable {
                let state: String
                let answered: Bool?
            }
            guard let run = try? JSONDecoder().decode(Run.self, from: data),
                  let record = try? await runtime.sessionSummary(id: event.sessionId) else { return }
            let session = record.makeSession(workspaceName: workspaceName(for: record.workspaceId))
            broadcastSessionFrame(Self.stateFrame(session: session), sessionId: event.sessionId)
            broadcastAppEvent(Self.appSessionSummaryFrame(session: session, emittedAt: Date.nowMs()))
            if run.state == "settled", run.answered == true {
                suggestAfterRun(session: session)
            }

        default:
            return
        }
    }

    /// Classic frames go to every socket of the session, attached or not, as a server's do.
    func broadcastSessionFrame(_ frame: JSONValue, sessionId: String) {
        guard let encoded = encodeJSON(addingSessionId(frame, sessionId: sessionId)) else { return }
        for socket in sessionSockets.values where socket.sessionId == sessionId {
            socket.send(encoded)
        }
    }

    /// Forgets a deleted session's sockets and side calls.
    func forgetSession(_ sessionId: String) {
        localAssist.forget(sessionId: sessionId)
        for socketId in Array(sessionSockets.keys) where sessionSockets[socketId]?.sessionId == sessionId {
            sessionSockets.removeValue(forKey: socketId)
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

    func encodeJSON(_ value: JSONValue) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Frames

    static func stateFrame(session: Session) -> JSONValue {
        .object(["type": .string("state"), "session": jsonValue(session) ?? .object([:])])
    }

    /// An app event stream's `session_summary` (or `session_created`) of `session`.
    static func appSessionSummaryFrame(
        type: String = "session_summary",
        session: Session,
        emittedAt: Int64
    ) -> JSONValue {
        var frame: [String: JSONValue] = [
            "type": .string(type),
            "sessionId": .string(session.id),
            "emittedAt": .number(Double(emittedAt)),
            "summary": jsonValue(SessionSummary(from: session)) ?? .object([:]),
        ]
        if let workspaceId = session.workspaceId {
            frame["workspaceId"] = .string(workspaceId)
        }
        return .object(frame)
    }

    static func jsonValue<T: Encodable>(_ value: T) -> JSONValue? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// A conversation stream command's reply as a server sends it: a result only for a request id,
    /// and an `error` frame for a failure without one.
    private static func streamReply(command: String, requestId: String?, error: String? = nil) -> [JSONValue] {
        if let requestId {
            return [commandResultFrame(command: command, requestId: requestId, success: error == nil, error: error)]
        }
        return error.map { [.object(["type": .string("error"), "error": .string($0)])] } ?? []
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
