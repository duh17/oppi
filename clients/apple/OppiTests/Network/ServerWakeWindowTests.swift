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
}
