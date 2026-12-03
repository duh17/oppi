import Foundation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "SilenceWatchdog")

/// Monitors active streaming sessions for unexpected silence.
///
/// Two tiers:
/// 1. After `probeTimeout` (15s) without a session event: fires `onProbe` once per silence to
///    request state, so a missed `agent_settled` still settles.
/// 2. After `reconnectTimeout` (45s) without a session event or an answered socket ping:
///    fires `onReconnect`. A long tool can run silently while the socket's pings come back;
///    only a socket that stops answering them is dead.
@MainActor
final class SilenceWatchdog {
    static let defaultProbeTimeout: Duration = .seconds(15)
    static let defaultReconnectTimeout: Duration = .seconds(45)

    var onProbe: (() async throws -> Void)?
    var onReconnect: (() -> Void)?

    private(set) var lastEventTime: ContinuousClock.Instant?
    /// The last session event or answered ping: the newest proof the socket still delivers.
    private var lastAliveTime: ContinuousClock.Instant?
    /// Whether the current silence has already asked for state; a session event re-arms it.
    private var probed = false
    private var task: Task<Void, Never>?
    private let probeTimeout: Duration
    private let reconnectTimeout: Duration
    private let now: () -> ContinuousClock.Instant
    private let sleep: (Duration) async -> Void

    init(
        probeTimeout: Duration = SilenceWatchdog.defaultProbeTimeout,
        reconnectTimeout: Duration = SilenceWatchdog.defaultReconnectTimeout,
        now: @escaping () -> ContinuousClock.Instant = { .now },
        sleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.probeTimeout = probeTimeout
        self.reconnectTimeout = reconnectTimeout
        self.now = now
        self.sleep = sleep
    }

    /// Record that a meaningful event was received (resets the silence clock).
    func recordEvent() {
        lastEventTime = now()
        lastAliveTime = lastEventTime
        probed = false
    }

    /// Record that the socket answered a ping: it is alive even when the session is quiet.
    func recordPingAnswered() {
        lastAliveTime = now()
    }

    /// Start monitoring. Cancels any existing watchdog task.
    func start() {
        lastEventTime = now()
        lastAliveTime = lastEventTime
        probed = false
        task?.cancel()
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.sleep(self.probeTimeout)
                guard !Task.isCancelled else { return }
                guard let lastEvent = self.lastEventTime else { break }

                let now = self.now()
                let deadFor = now - max(lastEvent, self.lastAliveTime ?? lastEvent)
                if deadFor >= self.reconnectTimeout {
                    logger.error("No events or ping answers for \(deadFor) — forcing WS reconnect")
                    self.onReconnect?()
                    break
                } else if now - lastEvent >= self.probeTimeout, !self.probed {
                    self.probed = true
                    try? await self.onProbe?()
                }
            }
        }
    }

    /// Stop monitoring and clear state.
    func stop() {
        task?.cancel()
        task = nil
        lastEventTime = nil
        lastAliveTime = nil
    }
}
