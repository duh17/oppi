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

    var tailnetRoute: TailnetTransportRoute.Snapshot? { client?.tailnetRoute }

    func isCurrentClient(_ candidate: AppEventStreamClient) -> Bool {
        client === candidate
    }

    func start(
        connection: ServerConnection,
        client nextClient: AppEventStreamClient,
        streamURL nextURL: URL
    ) {
        if isRunning, streamURL == nextURL, tailnetRoute == nextClient.tailnetRoute {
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
            for await event in stream {
                guard let self,
                      let connection,
                      self.generation == activeGeneration,
                      !Task.isCancelled else { break }
                if case .connected(_, let snapshotRequired) = event {
                    connection.setAppEventStreamTransportState(.connected)
                    // Repair may leave lastSyncFailed set; keep the socket so
                    // late-failure follow-up and live events can still recover
                    // without a permanent teardown.
                    _ = await self.refreshSnapshot(connection, snapshotRequired)
                    guard self.generation == activeGeneration, !Task.isCancelled else { break }
                }
                connection.handleAppEvent(event)
            }
            guard let self, self.generation == activeGeneration else { return }
            self.consumptionTask = nil
            connection?.setAppEventStreamTransportState(.disconnected)
        }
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
