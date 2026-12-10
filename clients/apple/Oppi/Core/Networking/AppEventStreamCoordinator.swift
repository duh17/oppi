import Foundation

/// Coordinates the global app event stream for one server connection.
///
/// This is separate from `SessionStreamCoordinator`: it owns no per-session
/// continuations and routes only app/store events through `handleAppEvent(_:)`.
@MainActor
final class AppEventStreamCoordinator {
    private var consumptionTask: Task<Void, Never>?
    private var client: AppEventStreamClient?
    private var streamURL: URL?
    private var generation: UInt64 = 0
    private let refreshSnapshot: (ServerConnection, Bool) async -> Bool
    /// Where this connection's numbered stream left off; it outlives each socket and client, so
    /// a reconnect or a return from the background resumes. Nil until a handshake's snapshot
    /// repair held, and again from each later snapshot handshake until its repair holds.
    private(set) var resumePoint: AppEventResumePoint?

    init(
        refreshSnapshot: @escaping (ServerConnection, Bool) async -> Bool = { connection, snapshotRequired in
            await connection.reconcileListSnapshotsAfterAppEventConnection(
                snapshotRequired: snapshotRequired
            )
        }
    ) {
        self.refreshSnapshot = refreshSnapshot
    }

    var isRunning: Bool {
        guard let consumptionTask else { return false }
        return !consumptionTask.isCancelled
    }

    /// The first attempt of the current client has not received a frame yet. A client in
    /// reconnect backoff is not this: its attempts have already failed.
    var isOpeningFirstAttempt: Bool { client?.status == .connecting }

    var tunnelRoute: TunnelRoute.Snapshot? { client?.tunnelRoute }

    func isCurrentClient(_ candidate: AppEventStreamClient) -> Bool {
        client === candidate
    }

    func start(
        connection: ServerConnection,
        client nextClient: AppEventStreamClient,
        streamURL nextURL: URL
    ) {
        if isRunning, streamURL == nextURL, tunnelRoute == nextClient.tunnelRoute {
            return
        }

        disconnect()
        generation &+= 1
        let activeGeneration = generation
        client = nextClient
        streamURL = nextURL
        let stream = nextClient.connect()
        connection.setAppEventStreamTransportState(.connecting)

        consumptionTask = Task { @MainActor [weak self, weak connection] in
            var replayEndCursor: Int64?
            for await delivery in stream {
                guard let self,
                      let connection,
                      self.generation == activeGeneration,
                      !Task.isCancelled else { break }
                let event = delivery.event
                if case .connected(_, let snapshotRequired) = event {
                    // The lists are read again: events from here on count from this handshake.
                    if snapshotRequired {
                        self.resumePoint = nil
                        replayEndCursor = nil
                    } else {
                        replayEndCursor = delivery.cursor
                    }
                    connection.setAppEventStreamTransportState(.connected)
                    // Repair may leave lastSyncFailed set; keep the socket so
                    // late-failure follow-up and live events can still recover
                    // without a permanent teardown.
                    let repaired = await self.refreshSnapshot(connection, snapshotRequired)
                    guard self.generation == activeGeneration, !Task.isCancelled else { break }
                    // A failed repair leaves no point, so the next socket reads the lists again.
                    if snapshotRequired, repaired, let streamEpoch = delivery.streamEpoch, let cursor = delivery.cursor {
                        self.resumePoint = AppEventResumePoint(streamEpoch: streamEpoch, cursor: cursor)
                    }
                    connection.handleAppEvent(event)
                    continue
                }
                // A replay of an event this connection applied before its socket dropped.
                if let cursor = delivery.cursor, let point = self.resumePoint, cursor <= point.cursor { continue }
                let isReplay = delivery.cursor.flatMap { cursor in
                    replayEndCursor.map { cursor <= $0 }
                } ?? false
                connection.handleAppEvent(event, isReplay: isReplay)
                if let cursor = delivery.cursor { self.resumePoint?.cursor = cursor }
            }
            guard let self, self.generation == activeGeneration else { return }
            self.consumptionTask = nil
            connection?.setAppEventStreamTransportState(.disconnected)
        }
    }

    /// The connection now talks to another server: its next socket reads the lists again.
    func forgetResumePoint() {
        resumePoint = nil
    }

    /// Sends one client frame on the current client's live socket; false when there is none.
    func send(_ text: String) async -> Bool {
        await client?.send(text) ?? false
    }

    func disconnect() {
        generation &+= 1
        consumptionTask?.cancel()
        consumptionTask = nil
        client?.disconnect()
        client = nil
        streamURL = nil
    }
}
