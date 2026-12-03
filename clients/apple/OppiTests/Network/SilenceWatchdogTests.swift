import Foundation
import Testing
@testable import Oppi

/// The watchdog's 45 s reconnect on a busy session's focused socket, driven by a hand-moved
/// clock: each step ends one 15 s check interval.
@Suite("SilenceWatchdog", .serialized)
@MainActor
struct SilenceWatchdogTests {
    @Test func answeredPingsKeepASilentToolRunConnected() async {
        let harness = WatchdogHarness()
        harness.watchdog.start()
        #expect(await waitForMainActorCondition { harness.clock.isSleeping })

        // Two minutes without a session event while the socket answers its 30 s pings.
        for step in 1...8 {
            #expect(await harness.endCheckInterval())
            if step.isMultiple(of: 2) { harness.watchdog.recordPingAnswered() }
        }

        #expect(harness.reconnects == 0)
        #expect(harness.probes == 1, "Silence still asks for state once, whatever the pings say")
        harness.watchdog.stop()
    }

    @Test func eachSilenceAsksForStateAgain() async {
        let harness = WatchdogHarness()
        harness.watchdog.start()
        #expect(await waitForMainActorCondition { harness.clock.isSleeping })

        #expect(await harness.endCheckInterval())
        #expect(harness.probes == 1, "15 s of silence asks for state")

        // Events resume, then `agent_settled` is lost on a live socket: 15 s more of silence
        // while pings come back.
        harness.watchdog.recordEvent()
        harness.watchdog.recordPingAnswered()
        #expect(await harness.endCheckInterval())
        #expect(harness.probes == 2, "A new silence asks for state again")

        harness.watchdog.recordPingAnswered()
        #expect(await harness.endCheckInterval())
        #expect(harness.probes == 2, "One probe per silence")
        #expect(harness.reconnects == 0)
        harness.watchdog.stop()
    }

    @Test func aSocketThatStopsAnsweringPingsReconnects() async {
        let harness = WatchdogHarness()
        harness.watchdog.start()
        #expect(await waitForMainActorCondition { harness.clock.isSleeping })

        #expect(await harness.endCheckInterval())
        #expect(await harness.endCheckInterval())
        harness.watchdog.recordPingAnswered() // the last answer, at 30 s
        #expect(await harness.endCheckInterval())
        #expect(await harness.endCheckInterval())
        #expect(harness.reconnects == 0, "60 s in, the last answer is only 30 s old")

        #expect(await harness.endCheckInterval())
        #expect(harness.reconnects == 1, "75 s in, 45 s without an event or a ping answer")
        #expect(!harness.clock.isSleeping)
    }
}

@MainActor
private final class WatchdogHarness {
    let clock = ManualWatchdogClock()
    let watchdog: SilenceWatchdog
    private(set) var reconnects = 0
    private(set) var probes = 0

    init() {
        let clock = clock
        watchdog = SilenceWatchdog(now: { clock.now }, sleep: { await clock.sleep($0) })
        watchdog.onReconnect = { [unowned self] in reconnects += 1 }
        watchdog.onProbe = { [unowned self] in probes += 1 }
    }

    /// Ends the watchdog's current sleep and waits until it has checked: it sleeps again,
    /// or it has asked for a reconnect and stopped.
    func endCheckInterval() async -> Bool {
        let sleeps = clock.sleeps
        clock.elapse()
        return await waitForMainActorCondition { self.clock.sleeps > sleeps || self.reconnects > 0 }
    }
}

/// A clock whose sleeps end only when the test lets them, advancing `now` by the sleep.
@MainActor
private final class ManualWatchdogClock {
    private(set) var now = ContinuousClock.now
    private(set) var sleeps = 0
    private var waiter: (duration: Duration, continuation: CheckedContinuation<Void, Never>)?

    var isSleeping: Bool { waiter != nil }

    func sleep(_ duration: Duration) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                sleeps += 1
                waiter = (duration, continuation)
            }
        } onCancel: {
            Task { @MainActor in self.wake() }
        }
    }

    func elapse() {
        guard let waiter else { return }
        self.waiter = nil
        now += waiter.duration
        waiter.continuation.resume()
    }

    private func wake() {
        let waiter = waiter
        self.waiter = nil
        waiter?.continuation.resume()
    }
}
