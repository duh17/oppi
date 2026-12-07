import Foundation
import Testing
@testable import Oppi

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
        #expect(await clock.delays == [ServerWakeWindow.length] + Array(repeating: ServerWakeWindow.retryCap, count: 3))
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
