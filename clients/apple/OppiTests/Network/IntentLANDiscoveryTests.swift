import Foundation
import Testing
@testable import Oppi

/// App intents' server reads share one Bonjour browse. Each test's browses are synthetic and
/// already hold the server, so a read that wrongly starts its own browse still finds it, and
/// the browse count shows it.
@Suite("IntentLANDiscovery", .timeLimit(.minutes(1)))
@MainActor
struct IntentLANDiscoveryTests {
    private let endpoint = LANDiscoveredEndpoint(
        host: "192.168.1.42",
        port: 7749,
        serverFingerprintPrefix: "server",
        tlsCertFingerprintPrefix: nil
    )

    private final class Browses {
        var all: [LANDiscovery] = []
    }

    private final class Count {
        var value = 0
    }

    private func makeShared(
        holding endpoints: [LANDiscoveredEndpoint],
        browses: Browses,
        clock: ManualRetryClock,
        window: Duration = .milliseconds(200)
    ) -> IntentLANDiscovery {
        IntentLANDiscovery(
            window: window,
            makeDiscovery: {
                let discovery = LANDiscovery(browsesBonjour: false)
                discovery.publishForTesting(endpoints)
                browses.all.append(discovery)
                return discovery
            },
            lingerSleep: { try await clock.sleep($0) }
        )
    }

    private func server(_ endpoints: [LANDiscoveredEndpoint]) -> LANDiscoveredEndpoint? {
        endpoints.first { $0.serverFingerprintPrefix == "server" }
    }

    @Test func readsAtTheSameTimeShareOneBrowse() async {
        let browses = Browses()
        let clock = ManualRetryClock()
        let shared = makeShared(holding: [], browses: browses, clock: clock, window: .seconds(3600))
        // Each read looks at the list once as it arrives, then waits for a change.
        let looks = Count()
        let select: LANDiscovery.UpdateSelection = { endpoints in
            looks.value += 1
            return endpoints.first { $0.serverFingerprintPrefix == "server" }
        }

        let first = Task { await shared.endpoint(where: select) }
        let second = Task { await shared.endpoint(where: select) }
        #expect(await waitUntil { browses.all.count == 1 && looks.value == 2 })
        browses.all[0].publishForTesting([endpoint])
        #expect(await first.value == endpoint)
        #expect(await second.value == endpoint)
        #expect(browses.all.count == 1)

        // Only the last read to end starts the 5 s linger; its end stops the browse.
        #expect(await clock.waitForSleepers(1))
        await clock.fire()
        #expect(await waitUntil { browses.all[0].endpoints.isEmpty })
        #expect(await clock.delays == [IntentLANDiscovery.linger])
    }

    @Test func aReadDuringTheLingerKeepsTheBrowseUntilTheLingerAfterIt() async {
        let browses = Browses()
        let clock = ManualRetryClock()
        let shared = makeShared(holding: [endpoint], browses: browses, clock: clock)

        #expect(await shared.endpoint(where: server) == endpoint)
        #expect(await clock.waitForSleepers(1))
        #expect(await shared.endpoint(where: server) == endpoint)
        #expect(browses.all.count == 1)

        // The first read's linger no longer ends the browse; the second read's does.
        #expect(await clock.waitForCancelled(1))
        #expect(await clock.waitForSleepers(1))
        #expect(browses.all[0].endpoints == [endpoint])
        await clock.fire()
        #expect(await waitUntil { browses.all[0].endpoints.isEmpty })
    }

    @Test func afterTheLingerTheNextReadBrowsesAgain() async {
        let browses = Browses()
        let clock = ManualRetryClock()
        let shared = makeShared(holding: [endpoint], browses: browses, clock: clock)

        #expect(await shared.endpoint(where: server) == endpoint)
        #expect(await clock.waitForSleepers(1))
        await clock.fire()
        #expect(await waitUntil { browses.all[0].endpoints.isEmpty })

        #expect(await shared.endpoint(where: server) == endpoint)
        #expect(browses.all.count == 2)
    }

    /// The Siri list limit cancels a slow server read: its LAN wait must end then, not at the
    /// end of the window, and must still let the browse stop.
    @Test func aCancelledReadReturnsAtOnceAndLetsTheBrowseStop() async {
        let browses = Browses()
        let clock = ManualRetryClock()
        let shared = makeShared(holding: [], browses: browses, clock: clock, window: .seconds(3600))

        let read = Task { await shared.endpoint(where: server) }
        #expect(await waitUntil { browses.all.count == 1 })
        read.cancel()
        #expect(await read.value == nil)
        #expect(await clock.waitForSleepers(1))
    }

    /// True once `condition` holds; false after five seconds.
    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }
}
