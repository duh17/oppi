import Foundation
@testable import Oppi

/// Test double for `ChatSessionFocusedStreamPort`.
///
/// Focus claims, sequence tracking, state ownership and reconnect routing stay
/// on the real iOS adapter (and therefore on the test's connection), while a
/// test can script the focused stream open, its liveness and the inbound
/// metadata attached to bare-message events.
@MainActor
final class ScriptedFocusedStreamPort: ChatSessionFocusedStreamPort {
    let adapter: IOSChatSessionRuntimeAdapter

    /// Scripted bare-message stream; each message becomes a `SessionStreamEvent`
    /// with `consumeInboundMeta` called once for it.
    var streamSession: ((String) -> AsyncStream<ServerMessage>?)?
    /// Scripted event stream, for tests that drive in-band metadata themselves.
    var streamEvents: ((String) -> AsyncStream<SessionStreamEvent>?)?
    /// Inbound sequence metadata for the next message on `streamSession`.
    var consumeInboundMeta: (() -> InboundStreamMeta?)?
    /// Liveness reported for scripted streams; nil delegates to the connection.
    var liveness: FocusedStreamLiveness?

    init(
        adapter: IOSChatSessionRuntimeAdapter = IOSChatSessionRuntimeAdapter(),
        streamSession: ((String) -> AsyncStream<ServerMessage>?)? = nil,
        streamEvents: ((String) -> AsyncStream<SessionStreamEvent>?)? = nil,
        consumeInboundMeta: (() -> InboundStreamMeta?)? = nil,
        liveness: FocusedStreamLiveness? = nil
    ) {
        self.adapter = adapter
        self.streamSession = streamSession
        self.streamEvents = streamEvents
        self.consumeInboundMeta = consumeInboundMeta
        self.liveness = liveness
    }

    var transportPath: ConnectionTransportPath { adapter.transportPath }

    var fatalSetupError: Bool {
        get { adapter.fatalSetupError }
        set { adapter.fatalSetupError = newValue }
    }

    var isBindTerminal: Bool { adapter.isBindTerminal }
    var closedForOversizedMessage: Bool { adapter.closedForOversizedMessage }
    var offersToolOutputPreviews: Bool { adapter.offersToolOutputPreviews }

    func acquireFocus(sessionId: String) -> FocusedSessionContext? {
        adapter.acquireFocus(sessionId: sessionId)
    }

    var currentFocusClaim: FocusedSessionContext? { adapter.currentFocusClaim }

    func open(
        sessionId: String,
        scope: SessionRouteScope,
        claim: FocusedSessionContext
    ) async -> AsyncStream<SessionStreamEvent>? {
        if let streamEvents {
            return streamEvents(sessionId)
        }
        if let streamSession {
            guard let scripted = streamSession(sessionId) else { return nil }
            return AsyncStream { continuation in
                // Reads `consumeInboundMeta` per message, so a test may set it after open.
                let relay = Task { @MainActor in
                    for await message in scripted {
                        continuation.yield(SessionStreamEvent(
                            sessionId: sessionId,
                            message: message,
                            meta: self.consumeInboundMeta?()
                        ))
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in relay.cancel() }
            }
        }
        return await adapter.open(sessionId: sessionId, scope: scope, claim: claim)
    }

    func releaseFocus(_ claim: FocusedSessionContext) {
        adapter.releaseFocus(claim)
    }

    func focusedStreamLiveness(sessionId: String) -> FocusedStreamLiveness {
        liveness ?? adapter.focusedStreamLiveness(sessionId: sessionId)
    }

    func isFocused(sessionId: String) -> Bool {
        adapter.isFocused(sessionId: sessionId)
    }

    func setStreamRecovering(_ recovering: Bool, sessionId: String) {
        adapter.setStreamRecovering(recovering, sessionId: sessionId)
    }

    func externalOpenClaimBlocks(sessionId: String) -> Bool {
        adapter.externalOpenClaimBlocks(sessionId: sessionId)
    }

    func loadPersistedSeq(sessionId: String) -> Int {
        adapter.loadPersistedSeq(sessionId: sessionId)
    }

    func persistSeq(_ seq: Int, sessionId: String) {
        adapter.persistSeq(seq, sessionId: sessionId)
    }

    func loadPersistedEpoch(sessionId: String) -> String? {
        adapter.loadPersistedEpoch(sessionId: sessionId)
    }

    func persistEpoch(_ epoch: String?, sessionId: String) {
        adapter.persistEpoch(epoch, sessionId: sessionId)
    }

    func seedLastSeenSeq(sessionId: String, value: Int) {
        adapter.seedLastSeenSeq(sessionId: sessionId, value: value)
    }

    func seedRuntimeEpoch(sessionId: String, value: String?) {
        adapter.seedRuntimeEpoch(sessionId: sessionId, value: value)
    }

    func lastSeenSeq(sessionId: String) -> Int {
        adapter.lastSeenSeq(sessionId: sessionId)
    }

    func consumeLiveSeq(sessionId: String, seq: Int) -> Bool {
        adapter.consumeLiveSeq(sessionId: sessionId, seq: seq)
    }

    func catchUpDecision(
        sessionId: String,
        currentSeq: Int,
        runtimeEpoch: String?
    ) -> SessionStreamCatchUpTracker.CatchUpDecision {
        adapter.catchUpDecision(
            sessionId: sessionId,
            currentSeq: currentSeq,
            runtimeEpoch: runtimeEpoch
        )
    }

    func applyCatchUpProgress(sessionId: String, seq: Int) {
        adapter.applyCatchUpProgress(sessionId: sessionId, seq: seq)
    }

    func requestState() async throws {
        try await adapter.requestState()
    }

    func send(_ message: ClientMessage) async throws {
        try await adapter.send(message)
    }

    func setReconnectHandler(_ handler: (@MainActor () -> Void)?) {
        adapter.setReconnectHandler(handler)
    }
}

extension ChatSessionManager {
    /// Builds a manager whose focused stream is `focusedStreamPort` while the
    /// same adapter serves history and effects, as the app's convenience init does.
    convenience init(
        sessionId: String,
        workspaceIdHint: String? = nil,
        routeScope: SessionRouteScope? = nil,
        historyPort: (any ChatSessionHistoryPort)? = nil,
        focusedStreamPort: ScriptedFocusedStreamPort
    ) {
        let adapter = focusedStreamPort.adapter
        self.init(
            sessionId: sessionId,
            workspaceIdHint: workspaceIdHint,
            routeScope: routeScope,
            historyPort: historyPort ?? adapter,
            focusedStreamPort: focusedStreamPort,
            effectsStatePort: adapter,
            reducer: TimelineReducer(environment: .app()),
            coalescer: DeltaCoalescer(telemetry: .appMetrics)
        )
        adapter.onFocusRegained = { [weak self] in
            self?.focusClaimRegained()
        }
    }
}
