import Foundation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "MessageSender")

/// Encapsulates the send/ack/retry protocol for client-to-server messages.
///
/// Extracted from `ServerConnection` to isolate the transport send path
/// (message framing, turn ack correlation, command request/response, retry)
/// from session lifecycle, store orchestration, and stream routing.
///
/// Owned by `ServerConnection` as a `let` property. Higher-level code
/// calls convenience methods (sendPrompt, sendStop, etc.) which delegate
/// to the core `dispatchSend` → `wsClient.send` path.
@MainActor
final class MessageSender {

    // MARK: - Dependencies

    /// The command tracker for ack/result correlation.
    let commands: CommandTracker

    /// WebSocket client — set/cleared by ServerConnection on connect/disconnect.
    weak var wsClient: WebSocketClient?

    /// This device's permissions for the server, and the question when it refuses a send.
    var aiSharing: AISharingGate?

    /// Focused session context used for session envelope framing.
    var focusedSessionProvider: (() -> FocusedSessionContext?)?

    /// Current transport path for telemetry tagging.
    var transportPathProvider: (() -> ConnectionTransportPath)?

    /// Fences retries when ServerConnection replaces the underlying transport.
    /// A mutation started on one generation must never retry on another.
    private var transportGeneration: UInt64 = 0

    /// A message that takes this device's permissions and that nothing here waits for (an
    /// extension answer, a compact), to send again after a yes.
    private struct Unawaited {
        let requestId: String
        let message: ClientMessage
        let sessionId: String?
        /// The yes it was sent again after.
        let allowed: AISharingRequired?
    }

    /// The last of each kind.
    private var unawaited: [String: Unawaited] = [:]

    private var targetSessionId: String? {
        focusedSessionProvider?()?.sessionId
    }

    // MARK: - Constants

    static let sendAckTimeoutDefault: Duration = .seconds(4)
    static let turnSendRetryDelay: Duration = .milliseconds(250)
    static let turnSendMaxAttempts = 2
    static let turnSendRequiredStage: TurnAckStage = .dispatched

    /// Baseline request timeout for fast RPC-style commands.
    static let commandRequestTimeoutDefault: Duration = .seconds(8)

    /// Route-specific timeout presets for long-running commands.
    static let commandRequestTimeoutTreeNavigateSummarize: Duration = .seconds(60)
    static let commandRequestTimeoutCompact: Duration = .seconds(60)
    static let commandRequestTimeoutShareSessionPrepare: Duration = .seconds(45)
    static let commandRequestTimeoutShareSessionPublish: Duration = .seconds(90)

    static let stopRetryDelay: Duration = .milliseconds(250)
    static let stopMaxAttempts = 3
    static let stopCommandTimeout: Duration = .seconds(1)

    // MARK: - Test Hooks

    var _sendMessageForTesting: ((ClientMessage) async throws -> Void)?
    var _sendAckTimeoutForTesting: Duration?
    var _turnSendRetryDelayForTesting: Duration?
    var _onTurnRetryDelayForTesting: (() -> Void)?

    // MARK: - Init

    init(commands: CommandTracker = CommandTracker()) {
        self.commands = commands
    }

    // MARK: - Core Send

    func advanceTransportGeneration() {
        transportGeneration &+= 1
        let transitionError = CancellationError()
        commands.failAllTurnSends(error: transitionError)
        commands.failAllCommands(error: transitionError)
    }

    private func requireTransportGeneration(_ expected: UInt64) throws {
        guard transportGeneration == expected else { throw CancellationError() }
    }

    /// Send any client message through the WebSocket.
    func send(_ message: ClientMessage) async throws {
        try await dispatchSend(message)
    }

    func dispatchSend(
        _ message: ClientMessage,
        sessionIdOverride: String? = nil,
        allowed: AISharingRequired? = nil
    ) async throws {
        if let sendHook = _sendMessageForTesting {
            noteUnawaited(message, sessionId: sessionIdOverride ?? targetSessionId, allowed: allowed)
            try await sendHook(message)
            return
        }

        guard let wsClient else { throw WebSocketError.notConnected }

        let resolvedSessionId = sessionIdOverride ?? targetSessionId

        // Session-scoped messages require a valid session envelope.
        // During the reconnect gap (disconnectSession clears it, streamSession
        // re-sets it), messages sent without session scope reach the server but
        // can't be routed — the server silently drops them, no ack arrives,
        // and the user waits for the full ack timeout with no feedback.
        // Fail fast so the error handler can restore the text immediately.
        if resolvedSessionId == nil {
            logger.error("SEND blocked: targetSessionId is nil for session-scoped \(message.typeLabel, privacy: .public)")
            throw WebSocketError.notConnected
        }

        noteUnawaited(message, sessionId: resolvedSessionId, allowed: allowed)
        try await wsClient.send(message, sessionId: resolvedSessionId)
    }

    // MARK: - AI Sharing

    private func noteUnawaited(_ message: ClientMessage, sessionId: String?, allowed: AISharingRequired?) {
        switch message {
        case .extensionUIResponse(_, _, _, _, let requestId?) where message.takesSharing,
             .compact(_, let requestId?):
            unawaited[message.typeLabel] = Unawaited(
                requestId: requestId, message: message, sessionId: sessionId, allowed: allowed
            )
        default: break
        }
    }

    /// The server refused a send this device has not allowed. A send something waits for throws
    /// there, asks and goes again (`AISharingGate.sending`); any other asks here. `declined` runs
    /// when it stays refused.
    func sharingRefused(requestId: String, required: AISharingRequired, declined: @escaping @MainActor () -> Void) {
        let error = AISharingRequiredError(required: required)
        if commands.refuse(requestId: requestId, error: error) { return }
        guard let sent = unawaited.values.first(where: { $0.requestId == requestId }) else { return declined() }
        unawaited[sent.message.typeLabel] = nil
        Task {
            guard let aiSharing, await aiSharing.allows(required, after: sent.allowed),
                  (try? await dispatchSend(sent.message, sessionIdOverride: sent.sessionId, allowed: required)) != nil else {
                return declined()
            }
        }
    }

    /// Standard timeout policy for command requests.
    ///
    /// Keep short defaults for snappy RPCs and assign longer budgets to known
    /// long-running routes.
    static func defaultCommandTimeout(command: String, message: ClientMessage) -> Duration {
        switch command {
        case "navigate_tree":
            if case .navigateTree(_, let summarize, _, _, _, _) = message,
               summarize {
                return commandRequestTimeoutTreeNavigateSummarize
            }
            return commandRequestTimeoutDefault

        case "compact":
            return commandRequestTimeoutCompact

        case "share_session":
            if case .shareSession(let action, _, _) = message,
               action == .prepare {
                return commandRequestTimeoutShareSessionPrepare
            }
            return commandRequestTimeoutShareSessionPublish

        default:
            return commandRequestTimeoutDefault
        }
    }

    // MARK: - Turn Send with Ack

    /// Send a turn message (prompt/steer/follow_up) and await server ack.
    ///
    /// Retries on reconnectable send errors up to `turnSendMaxAttempts`.
    /// Uses request/response correlation (the `requestId` that `message` gets) plus
    /// `clientTurnId` idempotency so reconnect retries do not duplicate work.
    func sendTurnWithAck(
        clientTurnId: String,
        command: String,
        sessionIdOverride: String? = nil,
        message: (_ requestId: String) -> ClientMessage
    ) async throws {
        if _sendMessageForTesting == nil {
            guard wsClient != nil else { throw WebSocketError.notConnected }
            guard sessionIdOverride ?? targetSessionId != nil else {
                logger.error("SEND \(command, privacy: .public) blocked: no active session (reconnect gap)")
                throw WebSocketError.notConnected
            }
        }

        // The same turn goes again after a yes, on the stream of that moment. Its new request id
        // keeps a late refusal of the first send away from it.
        try await AISharingGate.sending(with: aiSharing) {
            let requestId = UUID().uuidString
            try await sendTurnOnce(
                requestId: requestId, clientTurnId: clientTurnId, command: command,
                sessionIdOverride: sessionIdOverride
            ) { message(requestId) }
        }
    }

    private func sendTurnOnce(
        requestId: String,
        clientTurnId: String,
        command: String,
        sessionIdOverride: String?,
        message: () -> ClientMessage
    ) async throws {
        let generation = transportGeneration
        let pending = PendingTurnSend(
            command: command,
            requestId: requestId,
            clientTurnId: clientTurnId
        )
        commands.registerTurnSend(pending)

        do {
            try await performTurnSendAttempts(
                pending: pending,
                generation: generation,
                sessionIdOverride: sessionIdOverride,
                message: message
            )
        } catch {
            // Once a frame reached the socket the server may hold this turn even
            // though no ack arrived. Callers must not treat that as never sent;
            // resending with the same clientTurnId is deduplicated server-side.
            guard pending.didDispatchFrame, !Self.isDefinitiveTurnRejection(error) else { throw error }
            throw TurnSendUnconfirmedError(command: command, clientTurnId: clientTurnId, underlying: error)
        }
    }

    private func performTurnSendAttempts(
        pending: PendingTurnSend,
        generation: UInt64,
        sessionIdOverride: String?,
        message: () -> ClientMessage
    ) async throws {
        let requestId = pending.requestId
        let clientTurnId = pending.clientTurnId
        let command = pending.command
        var lastError: Error?

        for attempt in 1...Self.turnSendMaxAttempts {
            try requireTransportGeneration(generation)
            if attempt > 1 {
                pending.resetWaiter()
                _onTurnRetryDelayForTesting?()
                try? await Task.sleep(for: _turnSendRetryDelayForTesting ?? Self.turnSendRetryDelay)
                try requireTransportGeneration(generation)

                // Re-check after sleep: focus may have been cleared by
                // disconnectSession() during the retry delay.
                if _sendMessageForTesting == nil, sessionIdOverride ?? targetSessionId == nil {
                    let error = WebSocketError.notConnected
                    pending.waiter.resolve(.failure(error))
                    commands.unregisterTurnSend(requestId: requestId, clientTurnId: clientTurnId)
                    throw error
                }
            }

            do {
                try await dispatchSend(message(), sessionIdOverride: sessionIdOverride)
                pending.didDispatchFrame = true
            } catch {
                lastError = error
                try requireTransportGeneration(generation)
                if attempt < Self.turnSendMaxAttempts, CommandTracker.isReconnectableSendError(error) {
                    continue
                }
                pending.waiter.resolve(.failure(error))
                commands.unregisterTurnSend(requestId: requestId, clientTurnId: clientTurnId)
                throw error
            }

            do {
                try await waitForSendAck(waiter: pending.waiter, command: command)

                commands.unregisterTurnSend(requestId: requestId, clientTurnId: clientTurnId)
                return
            } catch {
                lastError = error
                try requireTransportGeneration(generation)
                if attempt < Self.turnSendMaxAttempts, Self.isRetryableTurnSendError(error) {
                    continue
                }
                commands.unregisterTurnSend(requestId: requestId, clientTurnId: clientTurnId)
                throw error
            }
        }

        commands.unregisterTurnSend(requestId: requestId, clientTurnId: clientTurnId)
        throw lastError ?? SendAckError.timeout(command: command)
    }

    private func waitForSendAck(waiter: SendAckWaiter, command: String) async throws {
        let timeout = _sendAckTimeoutForTesting ?? Self.sendAckTimeoutDefault
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await waiter.wait()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw SendAckError.timeout(command: command)
            }

            do {
                try await group.next()
                group.cancelAll()
            } catch {
                // CRITICAL: resolve waiter on timeout so task group can drain.
                // waiter.wait() uses a CheckedContinuation that ignores task
                // cancellation. Without explicit resolve, the waiter task blocks
                // forever and the task group never finishes (2026-02-09 hang fix).
                if let sendAckError = error as? SendAckError,
                   case .timeout = sendAckError {
                    waiter.resolve(.failure(sendAckError))
                }
                group.cancelAll()
                throw error
            }
        }
    }

    // MARK: - Command Request/Response

    /// Send a command and await its result via CommandTracker correlation.
    ///
    /// Timeout defaults are chosen via `defaultCommandTimeout(command:message:)`
    /// so long-running command routes can opt into larger budgets centrally.
    func sendCommandAwaitingResult(
        command: String,
        timeout: Duration? = nil,
        sessionIdOverride: String? = nil,
        message: (String) -> ClientMessage
    ) async throws -> JSONValue? {
        try await AISharingGate.sending(with: aiSharing) {
            try await sendCommandOnce(
                command: command, timeout: timeout, sessionIdOverride: sessionIdOverride, message: message
            )
        }
    }

    private func sendCommandOnce(
        command: String,
        timeout: Duration?,
        sessionIdOverride: String?,
        message: (String) -> ClientMessage
    ) async throws -> JSONValue? {
        if _sendMessageForTesting == nil, wsClient == nil {
            throw WebSocketError.notConnected
        }

        let generation = transportGeneration
        let requestId = UUID().uuidString
        let outboundMessage = message(requestId)
        let effectiveTimeout = timeout ?? Self.defaultCommandTimeout(
            command: command,
            message: outboundMessage
        )

        let pending = PendingCommand(command: command, requestId: requestId)
        let transport = transportPathProvider?() ?? .paired
        let roundtripStart = ContinuousClock.now
        commands.registerCommand(pending)

        let sendStart = ContinuousClock.now
        do {
            try await dispatchSend(outboundMessage, sessionIdOverride: sessionIdOverride)
        } catch {
            let classification = commandFailureClassification(for: error, generation: generation)
            recordCommand(
                sendElapsed: ContinuousClock.now - roundtripStart,
                roundtripElapsed: nil,
                command: command,
                sessionIdOverride: sessionIdOverride,
                transport: transport,
                classification: classification
            )
            commands.unregisterCommand(requestId: requestId)
            pending.waiter.resolve(.failure(error))
            if transportGeneration != generation {
                throw CancellationError()
            }
            throw error
        }
        let sendElapsed = ContinuousClock.now - sendStart

        do {
            let response = try await waitForCommandResult(
                waiter: pending.waiter,
                command: command,
                timeout: effectiveTimeout
            )
            try requireTransportGeneration(generation)
            commands.unregisterCommand(requestId: requestId)
            recordCommand(
                sendElapsed: sendElapsed,
                roundtripElapsed: ContinuousClock.now - roundtripStart,
                command: command,
                sessionIdOverride: sessionIdOverride,
                transport: transport,
                classification: .success
            )
            return response.data
        } catch {
            let classification = commandFailureClassification(for: error, generation: generation)
            recordCommand(
                sendElapsed: sendElapsed,
                roundtripElapsed: ContinuousClock.now - roundtripStart,
                command: command,
                sessionIdOverride: sessionIdOverride,
                transport: transport,
                classification: classification
            )
            commands.unregisterCommand(requestId: requestId)
            if transportGeneration != generation {
                throw CancellationError()
            }
            throw error
        }
    }

    /// A transport replacement abandons the attempt. That is cancellation, not a
    /// user-visible command failure, even when the waiter already failed.
    private func commandFailureClassification(
        for error: Error,
        generation: UInt64
    ) -> CommandMetricClassification {
        if transportGeneration != generation {
            return CommandMetricClassification(outcome: .cancelled, errorKind: .cancelled)
        }
        return CommandMetricClassification.recorded(for: error)
    }

    /// One `app.command` event per command: send latency, and the round trip
    /// when the command got far enough to have one. The catalog emit policy
    /// drops fast successful `get_queue` polls.
    private func recordCommand(
        sendElapsed: Duration,
        roundtripElapsed: Duration?,
        command: String,
        sessionIdOverride: String?,
        transport: ConnectionTransportPath,
        classification: CommandMetricClassification
    ) {
        Telemetry.record(
            AppCommand(
                sendMs: Double(sendElapsed / .milliseconds(1)),
                roundtripMs: roundtripElapsed.map { Double($0 / .milliseconds(1)) },
                command: command,
                transport: transport.commandTransport,
                status: classification.outcome.commandStatus,
                errorKind: classification.errorKind
            ),
            sessionId: sessionIdOverride ?? targetSessionId
        )
    }

    private func waitForCommandResult(
        waiter: CommandResultWaiter,
        command: String,
        timeout: Duration
    ) async throws -> CommandResultPayload {
        try await withThrowingTaskGroup(of: CommandResultPayload.self) { group in
            group.addTask {
                try await waiter.wait()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw CommandRequestError.timeout(command: command)
            }

            do {
                guard let result = try await group.next() else {
                    throw CommandRequestError.timeout(command: command)
                }
                group.cancelAll()
                return result
            } catch {
                if let cmdError = error as? CommandRequestError,
                   case .timeout = cmdError {
                    waiter.resolve(.failure(cmdError))
                }
                group.cancelAll()
                throw error
            }
        }
    }

    // MARK: - Convenience: Turn Messages

    /// Send a prompt. A busy-time send passes `streamingBehavior`: the server
    /// steers or queues it while a turn streams and prompts it normally when the
    /// turn already ended, so a send that races the turn end is never refused.
    /// Either way the server acknowledges a `prompt`.
    func sendPrompt(
        _ text: String,
        attachments: [ChatAttachmentRef]? = nil,
        context: [PromptContextItem]? = nil,
        streamingBehavior: StreamingBehavior? = nil,
        clientTurnId providedClientTurnId: String? = nil,
        sessionIdOverride: String? = nil
    ) async throws {
        let clientTurnId = providedClientTurnId ?? UUID().uuidString
        let queueMetricIntent: TelemetryTag.Intent? = switch streamingBehavior {
        case .steer: .steer
        case .followUp: .followUp
        case nil: nil
        }
        let metricSessionId = sessionIdOverride ?? targetSessionId
        let metricTransport = transportPathProvider?() ?? .paired
        let startedAt = ContinuousClock.now

        do {
            try await sendTurnWithAck(
                clientTurnId: clientTurnId,
                command: "prompt",
                sessionIdOverride: sessionIdOverride
            ) { requestId in
                .prompt(
                    message: text,
                    attachments: attachments,
                    context: context,
                    streamingBehavior: streamingBehavior,
                    requestId: requestId,
                    clientTurnId: clientTurnId
                )
            }
        } catch {
            if let queueMetricIntent {
                Self.recordQueueAckMetric(
                    intent: queueMetricIntent, startedAt: startedAt, status: .error,
                    transport: metricTransport,
                    errorKind: TelemetryErrorKind.classify(error), sessionId: metricSessionId
                )
            }
            throw error
        }
        if let queueMetricIntent {
            Self.recordQueueAckMetric(
                intent: queueMetricIntent, startedAt: startedAt, status: .ok,
                transport: metricTransport, sessionId: metricSessionId
            )
        }
    }

    func sendStop(sessionIdOverride: String? = nil) async throws {
        let generation = transportGeneration
        var lastError: Error?

        for attempt in 1...Self.stopMaxAttempts {
            try requireTransportGeneration(generation)
            do {
                _ = try await sendCommandAwaitingResult(
                    command: "stop",
                    timeout: Self.stopCommandTimeout,
                    sessionIdOverride: sessionIdOverride
                ) { requestId in
                    .stop(requestId: requestId)
                }
                return
            } catch {
                lastError = error
                try requireTransportGeneration(generation)
                guard attempt < Self.stopMaxAttempts,
                      Self.isRetryableStopError(error) else {
                    throw error
                }
                try? await Task.sleep(for: Self.stopRetryDelay)
            }
        }

        throw lastError ?? WebSocketError.notConnected
    }

    // MARK: - Convenience: Commands

    func requestState() async throws {
        try await send(.getState())
    }

    func requestMessageQueue(
        timeout: Duration = MessageSender.commandRequestTimeoutDefault,
        sessionIdOverride: String? = nil
    ) async throws {
        _ = try await sendCommandAwaitingResult(command: "get_queue", timeout: timeout, sessionIdOverride: sessionIdOverride) { requestId in
            .getQueue(requestId: requestId)
        }
    }

    func removeQueuedMessage(itemId: String, sessionIdOverride: String? = nil) async throws {
        _ = try await sendCommandAwaitingResult(command: "remove_queued_message", sessionIdOverride: sessionIdOverride) { requestId in
            .removeQueuedMessage(itemId: itemId, requestId: requestId)
        }
    }

    func takeMessageQueue(sessionIdOverride: String? = nil) async throws -> MessageQueueState {
        let data = try await sendCommandAwaitingResult(command: "take_queue", sessionIdOverride: sessionIdOverride) { requestId in
            .takeQueue(requestId: requestId)
        }
        guard let withdrawn = ServerMessageEffects.decodeQueueStateFromCommandData(data) else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Missing withdrawn queue"))
        }
        return withdrawn
    }

    func getReturnedMessages(sessionIdOverride: String? = nil) async throws -> [MessageQueueItem] {
        let data = try await sendCommandAwaitingResult(command: "get_returned", sessionIdOverride: sessionIdOverride) { requestId in
            .getReturned(requestId: requestId)
        }
        // Queue items without the time they were queued, which only the queue sorts by.
        guard let items = data?.objectValue?["items"]?.arrayValue?.compactMap(\.objectValue) else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Missing returned items"))
        }
        let dated = items.map { $0.merging(["createdAt": .number(0)]) { own, _ in own } }
        return try JSONDecoder().decode([MessageQueueItem].self, from: JSONEncoder().encode(dated))
    }

    func takeReturnedMessage(itemId: String, sessionIdOverride: String? = nil) async throws -> Bool {
        let data = try await sendCommandAwaitingResult(command: "take_returned", sessionIdOverride: sessionIdOverride) { requestId in
            .takeReturned(itemId: itemId, requestId: requestId)
        }
        guard let taken = data?.objectValue?["taken"]?.boolValue else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Missing taken flag"))
        }
        return taken
    }

    func getForkMessages() async throws -> [ForkMessage] {
        let data = try await sendCommandAwaitingResult(command: "get_fork_messages") { requestId in
            .getForkMessages(requestId: requestId)
        }

        guard let values = data?.objectValue?["messages"]?.arrayValue else {
            return []
        }

        return values.compactMap { value in
            guard let object = value.objectValue else {
                return nil
            }

            let entryId =
                object["entryId"]?.stringValue
                ?? object["id"]?.stringValue
                ?? object["messageId"]?.stringValue

            guard let entryId,
                  !entryId.isEmpty else {
                return nil
            }

            return ForkMessage(
                entryId: entryId,
                text: object["text"]?.stringValue ?? object["content"]?.stringValue ?? ""
            )
        }
    }

    func getSessionTree(filterMode: SessionTreeFilterMode = .standard) async throws -> SessionTreeSnapshot {
        let data = try await sendCommandAwaitingResult(command: "get_session_tree") { requestId in
            .getSessionTree(filterMode: filterMode, requestId: requestId)
        }

        return try Self.parseSessionTreeSnapshot(from: data)
    }

    func navigateTree(
        targetId: String,
        summarize: Bool,
        customInstructions: String? = nil,
        replaceInstructions: Bool? = nil,
        label: String? = nil
    ) async throws -> NavigateTreeResult {
        let data = try await sendCommandAwaitingResult(command: "navigate_tree") { requestId in
            .navigateTree(
                targetId: targetId,
                summarize: summarize,
                customInstructions: customInstructions,
                replaceInstructions: replaceInstructions,
                label: label,
                requestId: requestId
            )
        }

        return try Self.parseNavigateTreeResult(from: data)
    }

    private static func parseSessionTreeSnapshot(from data: JSONValue?) throws -> SessionTreeSnapshot {
        let command = "get_session_tree"
        let root = try requireRootObject(data, command: command)

        let leafId = try readOptionalString(
            valueForAnyKey(["leafId", "leaf_id"], in: root),
            command: command,
            field: "leafId"
        )

        guard let rawNodes = root["nodes"]?.arrayValue else {
            throw invalidPayload(command: command, detail: "nodes must be an array")
        }

        let nodes = try rawNodes.enumerated().map { index, value in
            try parseSessionTreeNode(from: value, index: index)
        }

        return SessionTreeSnapshot(leafId: leafId, nodes: nodes)
    }

    private static func parseSessionTreeNode(
        from value: JSONValue,
        index: Int
    ) throws -> SessionTreeNodeSnapshot {
        let command = "get_session_tree"
        guard let object = value.objectValue else {
            throw invalidPayload(command: command, detail: "nodes[\(index)] must be an object")
        }

        let fieldPrefix = "nodes[\(index)]"
        let id = try readRequiredString(object["id"], command: command, field: "\(fieldPrefix).id")
        let parentIdRaw = try readOptionalString(
            valueForAnyKey(["parentId", "parent_id"], in: object),
            command: command,
            field: "\(fieldPrefix).parentId"
        )
        let type = try readRequiredString(
            object["type"],
            command: command,
            field: "\(fieldPrefix).type"
        )
        let timestamp = try readRequiredString(
            object["timestamp"],
            command: command,
            field: "\(fieldPrefix).timestamp"
        )
        let depth = try readRequiredInt(
            object["depth"],
            command: command,
            field: "\(fieldPrefix).depth"
        )
        let isLeafPath = try readRequiredBool(
            valueForAnyKey(["isLeafPath", "is_leaf_path"], in: object),
            command: command,
            field: "\(fieldPrefix).isLeafPath"
        )
        let defaultVisible = try readOptionalBool(
            valueForAnyKey(["defaultVisible", "default_visible"], in: object),
            command: command,
            field: "\(fieldPrefix).defaultVisible"
        ) ?? true
        let matchesFilter = try readOptionalBool(
            valueForAnyKey(["matchesFilter", "matches_filter"], in: object),
            command: command,
            field: "\(fieldPrefix).matchesFilter"
        ) ?? defaultVisible
        let role = try readOptionalString(
            object["role"],
            command: command,
            field: "\(fieldPrefix).role"
        )
        let textPreview = try readOptionalString(
            valueForAnyKey(["textPreview", "text_preview"], in: object),
            command: command,
            field: "\(fieldPrefix).textPreview"
        )
        let label = try readOptionalString(
            object["label"],
            command: command,
            field: "\(fieldPrefix).label"
        )

        return SessionTreeNodeSnapshot(
            id: id,
            parentId: parentIdRaw?.isEmpty == false ? parentIdRaw : nil,
            type: type,
            timestamp: timestamp,
            depth: depth,
            isLeafPath: isLeafPath,
            defaultVisible: defaultVisible,
            matchesFilter: matchesFilter,
            role: role,
            textPreview: textPreview,
            label: label
        )
    }

    private static func parseNavigateTreeResult(from data: JSONValue?) throws -> NavigateTreeResult {
        let command = "navigate_tree"
        let root = try requireRootObject(data, command: command)

        let editorText = try readOptionalString(
            valueForAnyKey(["editorText", "editor_text"], in: root),
            command: command,
            field: "editorText"
        )
        let cancelled = try readRequiredBool(
            root["cancelled"],
            command: command,
            field: "cancelled"
        )
        let aborted = try readOptionalBool(
            root["aborted"],
            command: command,
            field: "aborted"
        )
        let summaryEntry = try parseNavigateTreeSummaryEntry(
            valueForAnyKey(["summaryEntry", "summary_entry"], in: root),
            command: command
        )

        return NavigateTreeResult(
            editorText: editorText,
            cancelled: cancelled,
            aborted: aborted,
            summaryEntry: summaryEntry
        )
    }

    private static func parseNavigateTreeSummaryEntry(
        _ value: JSONValue?,
        command: String
    ) throws -> NavigateTreeSummaryEntrySnapshot? {
        guard let value else { return nil }
        if case .null = value {
            return nil
        }

        guard let object = value.objectValue else {
            throw invalidPayload(command: command, detail: "summaryEntry must be an object")
        }

        let id = try readRequiredString(object["id"], command: command, field: "summaryEntry.id")
        return NavigateTreeSummaryEntrySnapshot(id: id)
    }

    private static func requireRootObject(
        _ data: JSONValue?,
        command: String
    ) throws -> [String: JSONValue] {
        guard let data else {
            throw invalidPayload(command: command, detail: "missing data")
        }

        guard let root = data.objectValue else {
            throw invalidPayload(command: command, detail: "expected root object")
        }

        return root
    }

    private static func valueForAnyKey(
        _ keys: [String],
        in object: [String: JSONValue]
    ) -> JSONValue? {
        for key in keys {
            if let value = object[key] {
                return value
            }
        }
        return nil
    }

    private static func readRequiredString(
        _ value: JSONValue?,
        command: String,
        field: String
    ) throws -> String {
        guard let value else {
            throw invalidPayload(command: command, detail: "missing \(field)")
        }

        guard let text = value.stringValue else {
            throw invalidPayload(command: command, detail: "\(field) must be a string")
        }

        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw invalidPayload(command: command, detail: "\(field) cannot be empty")
        }

        return text
    }

    private static func readOptionalString(
        _ value: JSONValue?,
        command: String,
        field: String
    ) throws -> String? {
        guard let value else { return nil }
        if case .null = value {
            return nil
        }

        guard let text = value.stringValue else {
            throw invalidPayload(command: command, detail: "\(field) must be a string")
        }

        return text
    }

    private static func readRequiredInt(
        _ value: JSONValue?,
        command: String,
        field: String
    ) throws -> Int {
        guard let value else {
            throw invalidPayload(command: command, detail: "missing \(field)")
        }

        guard let number = value.numberValue,
              number.isFinite,
              number.rounded() == number,
              let int = Int(exactly: number) else {
            throw invalidPayload(command: command, detail: "\(field) must be an integer")
        }

        return int
    }

    private static func readRequiredBool(
        _ value: JSONValue?,
        command: String,
        field: String
    ) throws -> Bool {
        guard let value else {
            throw invalidPayload(command: command, detail: "missing \(field)")
        }

        guard let bool = value.boolValue else {
            throw invalidPayload(command: command, detail: "\(field) must be a boolean")
        }

        return bool
    }

    private static func readOptionalBool(
        _ value: JSONValue?,
        command: String,
        field: String
    ) throws -> Bool? {
        guard let value else { return nil }
        if case .null = value {
            return nil
        }

        guard let bool = value.boolValue else {
            throw invalidPayload(command: command, detail: "\(field) must be a boolean")
        }

        return bool
    }

    private static func invalidPayload(command: String, detail: String) -> CommandRequestError {
        CommandRequestError.rejected(command: command, reason: "invalid payload: \(detail)")
    }

    // MARK: - Retry Classification

    static func isRetryableTurnSendError(_ error: Error) -> Bool {
        CommandTracker.isReconnectableSendError(error)
    }

    /// The server answered and refused the turn: it was definitively not taken.
    static func isDefinitiveTurnRejection(_ error: Error) -> Bool {
        if let ackError = error as? SendAckError, case .rejected = ackError {
            return true
        }
        return error is AISharingRequiredError
    }

    static func isRetryableStopError(_ error: Error) -> Bool {
        if let cmdError = error as? CommandRequestError {
            switch cmdError {
            case .timeout(let command):
                return command == "stop"
            case .rejected(let command, _):
                guard command == "stop" else { return false }
                return false
            }
        }

        return CommandTracker.isReconnectableSendError(error)
    }

    // MARK: - Telemetry Helpers

    /// `app.queue_sync` for one refresh. `status=error` is a failed refresh, not a
    /// cancelled or superseded one. The coordinator's `retry` phase is the
    /// catalog's `deferred`.
    static func queueSyncEvent(
        durationMs: Double,
        transport: ConnectionTransportPath,
        phase: SessionStreamQueueSyncPhase,
        error: Error?
    ) -> AppQueueSync {
        let classification = error.map(CommandMetricClassification.recorded(for:)) ?? .success
        return AppQueueSync(
            durationMs: durationMs,
            transport: transport.queueSyncTransport,
            phase: phase == .initial ? .initial : .deferred,
            status: classification.outcome.queueSyncStatus,
            errorKind: classification.errorKind
        )
    }

    /// `intent` is what the composer asked for (`steer` or `follow_up`). The server
    /// still prompts the send normally when the turn already ended.
    static func recordQueueAckMetric(
        intent: TelemetryTag.Intent,
        startedAt: ContinuousClock.Instant,
        status: AppMessageQueueAck.Status,
        transport: ConnectionTransportPath,
        errorKind: TelemetryTag.ErrorKind? = nil,
        sessionId: String?
    ) {
        let elapsedMs = Double((ContinuousClock.now - startedAt) / .milliseconds(1))
        Telemetry.record(
            AppMessageQueueAck(
                durationMs: elapsedMs,
                intent: intent,
                transport: transport.messageQueueAckTransport,
                status: status,
                errorKind: errorKind
            ),
            sessionId: sessionId
        )
    }
}

/// Mechanical result for a command or queue sync: `ok`, `cancelled`, or `error`.
///
/// `error` is a user-visible failure. Cancellation and supersession are
/// `cancelled`, matching the telemetry `status` vocabulary.
struct CommandMetricClassification: Equatable, Sendable {
    enum Outcome: String, Sendable {
        case ok
        case cancelled
        case error
    }

    var outcome: Outcome
    var errorKind: TelemetryTag.ErrorKind?

    static let success = Self(outcome: .ok, errorKind: nil)

    static func recorded(for error: Error) -> Self {
        let kind = TelemetryErrorKind.classify(error)
        return Self(outcome: kind == .cancelled ? .cancelled : .error, errorKind: kind)
    }
}
