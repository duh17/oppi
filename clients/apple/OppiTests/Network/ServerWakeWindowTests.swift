import Foundation
import Testing
@testable import Oppi

/// The app-event stream is down: is the server?
@Suite("Server contact watch")
@MainActor
struct ServerContactWatchTests {
    /// Asks once per scripted answer; returns whether contact was lost after each, and the waits before.
    private func watch(_ answers: [Bool], unanswered: Bool = false) async -> (lost: [Bool], waits: [Duration]) {
        let watch = ServerContactWatch()
        var left = answers
        var lost: [Bool] = []
        var waits: [Duration] = []
        var asked = 0
        watch.sleep = { duration in
            if asked > 0 { lost.append(watch.isLost) }
            if left.isEmpty { throw CancellationError() }
            waits.append(duration)
        }
        watch.streamDropped(unanswered: unanswered) {
            asked += 1
            return left.removeFirst()
        }
        _ = await waitForMainActorCondition { lost.count == answers.count }
        return (lost, waits)
    }

    @Test func onlyTwoMissesInARowAreLostContact() async {
        let slow = await watch([false, true, false, true])
        #expect(slow.lost == [false, false, false, false], "one miss may be a slow tunnel")
        let gone = await watch([false, false, false, true])
        #expect(gone.lost == [false, true, true, false])
        #expect(gone.waits == [ServerContactWatch.grace, ServerContactWatch.recheck, ServerContactWatch.grace, ServerContactWatch.grace])
        let silent = await watch([false, false], unanswered: true)
        #expect(silent.waits == [ServerContactWatch.recheck], "unanswered pings: asked at once")
        #expect(silent.lost == [false, true])
    }
}

/// A server asleep with a route installed: its requests hold for their full
/// timeout, so the window's watch asks it every few seconds and the first
/// answer brings the connection back at once.
@Suite("Server wake window")
@MainActor
struct ServerWakeWindowTests {
    @Test func theWatchAsksEveryCapUntilTheServerAnswersThenRecovers() async {
        let window = ServerWakeWindow()
        let clock = ManualRetryClock()
        window.sleep = { try await clock.sleep($0) }
        window.sceneIsActive = true
        window.serverDidNotAnswer()
        #expect(window.isWaking)
        #expect(await clock.waitForSleepers(1), "the window's 90 s")

        var probes = 0
        var recovered = false
        window.watch(probe: {
            probes += 1
            return probes == 3
        }, answered: {
            recovered = true
        })
        // The window's expiry sleeps first; the watch's waits follow it.
        #expect(await clock.waitForSleepers(2))
        for _ in 0..<3 {
            await clock.fireLast()
            for _ in 0..<2_500 {
                if recovered { break }
                if await clock.pendingCount >= 2 { break }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }

        #expect(recovered, "the first answer recovers the connection")
        #expect(probes == 3)
        #expect(!window.isWaking, "an answer closes the window")
        #expect(await clock.delays == [ServerWakeWindow.wordsLength] + Array(repeating: ServerWakeWindow.retryCap, count: 3))
    }

    @Test func noWindowOpensInTheBackground() {
        let window = ServerWakeWindow()
        window.serverDidNotAnswer()
        #expect(!window.isWaking)
        #expect(window.retryDelay(.seconds(30)) == .seconds(30))
    }

    /// The setup ladder climbs to 30 s, but an active scene retries within the
    /// cap and an inactive one keeps the ladder it had.
    @Test func anActiveSceneCapsAutomaticRetriesAndBackgroundKeepsTheBackoff() {
        let window = ServerWakeWindow()
        window.sceneIsActive = true
        #expect(window.retryDelay(ServerRouteController.setupRetryDelay(attempt: 5)) == ServerWakeWindow.foregroundRetryCap)
        #expect(window.retryDelay(.seconds(2)) == .seconds(2), "a wait already inside the cap is unchanged")
        #expect(window.retryDelay(seconds: 15) == 4, "the streams' 15 s cap also follows the scene")

        window.sceneIsActive = false
        #expect(window.retryDelay(ServerRouteController.setupRetryDelay(attempt: 5)) == .seconds(30))
        #expect(window.retryDelay(seconds: 15) == 15)
    }
}
