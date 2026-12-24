import Foundation
import os
import Testing
@testable import Oppi

/// Remove Server ends this device's own sign-in on the server before it forgets the server.
@MainActor
@Suite("Removing a server signs this device out there", .serialized)
struct ServerSignOutTests {
    private func server(_ id: String, order: Int = 0, deviceId: String?) throws -> PairedServer {
        try #require(PairedServer(
            from: ServerCredentials(
                host: "\(id).sign-out.test", port: 7749, token: "sk_test", name: id, scheme: .https, serverFingerprint: id,
                deviceCredential: deviceId.map {
                    DeviceCredential(deviceId: $0, accessToken: "at_\($0)", expiresAt: 4_000_000_000_000, refreshChallenge: nil)
                }
            ),
            sortOrder: order
        ))
    }

    private func coordinator(_ servers: [PairedServer]) async -> ConnectionCoordinator {
        let store = ServerStore(loadServers: { .init(records: servers, unreadableIds: []) }, saveServer: { _, _ in })
        store.load()
        let coordinator = ConnectionCoordinator(serverStore: store)
        for server in servers {
            await coordinator.ensureTestConnectionReady(for: server)
                .setAPIClientForTesting(makeTestURLProtocolClient(host: "\(server.id).sign-out.test"))
        }
        return coordinator
    }

    /// Answers the sign-out with `status` and records each: host and path.
    private func routes(_ asked: OSAllocatedUnfairLock<[String]>, status: Int = 200, gate: TestURLProtocol.Gate? = nil) -> TestURLProtocol.RouteScope {
        TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.httpMethod == "DELETE", let url = request.url else { return nil }
            asked.withLock { $0.append("\(url.host() ?? "")\(url.path)") }
            try gate?.pass()
            return try mockJSONResponse(status: status, json: status == 200 ? #"{"ok":true}"# : #"{"error":"no"}"#, for: request)
        })
    }

    @Test func endsItsOwnSignInOnThatServerAloneAndThenForgetsIt() async throws {
        let asked = OSAllocatedUnfairLock(initialState: [String]())
        let gate = TestURLProtocol.Gate(isOpen: false)
        let routes = routes(asked, gate: gate)
        defer { routes.end() }
        let coordinator = await coordinator([try server("a", deviceId: "dev-a"), try server("b", order: 1, deviceId: "dev-b")])

        let removal = Task { await coordinator.signOutAndRemoveServer(id: "b", limit: .seconds(10)) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { gate.arrivals > 0 })
        #expect(coordinator.serverStore.server(for: "b") != nil, "forgotten only once it is signed out")
        gate.open()

        #expect(await removal.value)
        #expect(Set(asked.withLock { $0 }) == ["b.sign-out.test/auth/devices/dev-b"])
        #expect(coordinator.serverStore.servers.map(\.id) == ["a"])
        _ = await routes.settle()
    }

    @Test func aServerThatNeverAnswersIsRemovedAfterTheLimit() async throws {
        let asked = OSAllocatedUnfairLock(initialState: [String]())
        let gate = TestURLProtocol.Gate(isOpen: false)
        let routes = routes(asked, gate: gate)
        defer { routes.end() }
        let coordinator = await coordinator([try server("only", deviceId: "dev-1")])

        let started = ContinuousClock.now
        #expect(await !coordinator.signOutAndRemoveServer(id: "only", limit: .milliseconds(300)))
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(coordinator.serverStore.servers.isEmpty)
        #expect(coordinator.activeServerId == nil)
        gate.open()
        _ = await routes.settle()
    }

    /// 401: the server takes this sign-in no more. Anything else says nothing of it.
    @Test(arguments: [(200, true), (401, true), (404, false), (500, false)])
    func theOnlyServerIsRemovedWhateverItAnswers(status: Int, signedOut: Bool) async throws {
        let routes = routes(OSAllocatedUnfairLock(initialState: []), status: status)
        defer { routes.end() }
        let coordinator = await coordinator([try server("only", deviceId: "dev-1")])
        #expect(await coordinator.signOutAndRemoveServer(id: "only") == signedOut)
        #expect(coordinator.serverStore.servers.isEmpty)
        _ = await routes.settle()
    }

    /// Each pairing has a sign-in of its own; this device holds the newest.
    @Test func aServerPairedTwiceEndsTheSignInThisDeviceHolds() async throws {
        let asked = OSAllocatedUnfairLock(initialState: [String]())
        let routes = routes(asked)
        defer { routes.end() }
        let coordinator = await coordinator([try server("a", deviceId: "dev-old")])
        let again = try server("a", deviceId: "dev-new")
        coordinator.serverStore.addOrUpdate(again, replacingStoredDeviceCredential: true)
        // Another sign-in gets a transport of its own.
        await coordinator.ensureTestConnectionReady(for: again)
            .setAPIClientForTesting(makeTestURLProtocolClient(host: "a.sign-out.test"))
        #expect(await coordinator.signOutAndRemoveServer(id: "a"))
        #expect(asked.withLock { $0 } == ["a.sign-out.test/auth/devices/dev-new"])
        #expect(coordinator.serverStore.servers.isEmpty)
        _ = await routes.settle()
    }

    @Test func aPairingWithoutADeviceSignInAsksForNothing() async throws {
        let asked = OSAllocatedUnfairLock(initialState: [String]())
        let routes = routes(asked)
        defer { routes.end() }
        let coordinator = await coordinator([try server("a", deviceId: nil)])
        #expect(await coordinator.signOutAndRemoveServer(id: "a"))
        #expect(asked.withLock { $0 }.isEmpty)
        #expect(coordinator.serverStore.servers.isEmpty)
        _ = await routes.settle()
    }
}
