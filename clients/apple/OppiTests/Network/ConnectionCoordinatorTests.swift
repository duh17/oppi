import Foundation
import Testing
import UIKit
@testable import Oppi

private actor CoordinatorPreparationGate {
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var hasStarted = false
    private var isReleased = false

    func waitUntilStarted() async {
        guard !hasStarted else { return }
        await withCheckedContinuation { startedContinuation = $0 }
    }

    func suspendPreparation() async {
        hasStarted = true
        startedContinuation?.resume()
        startedContinuation = nil
        guard !isReleased else { return }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func release() {
        isReleased = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

/// A sleeper that returns only when a test fires it, and records every delay it
/// was asked for. A cancelled sleep throws, like `Task.sleep`.
actor ManualRetryClock {
    private(set) var delays: [Duration] = []
    private(set) var cancelledCount = 0
    private var sleepers: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        delays.append(duration)
        try await withTaskCancellationHandler {
            try await park(id)
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func park(_ id: UUID) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if Task.isCancelled {
                cancelledCount += 1
                continuation.resume(throwing: CancellationError())
            } else {
                sleepers.append((id: id, continuation: continuation))
            }
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return }
        sleepers.remove(at: index).continuation.resume(throwing: CancellationError())
        cancelledCount += 1
    }

    var pendingCount: Int { sleepers.count }

    /// True once `count` sleeps are waiting; false after five seconds, so a
    /// regression fails the test instead of hanging the run.
    func waitForSleepers(_ count: Int) async -> Bool {
        await wait { sleepers.count >= count }
    }

    func waitForCancelled(_ count: Int) async -> Bool {
        await wait { cancelledCount >= count }
    }

    private func wait(until condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    func fire() {
        guard !sleepers.isEmpty else { return }
        sleepers.removeFirst().continuation.resume()
    }

    /// Ends the newest sleep, leaving older ones (a longer timer) waiting.
    func fireLast() {
        guard !sleepers.isEmpty else { return }
        sleepers.removeLast().continuation.resume()
    }
}

/// True once `condition` holds; false after five seconds, so a regression
/// fails the test instead of hanging the run.
@MainActor
private func waitUntilOnMain(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return true
}

/// What a first setup attempt fails with in the retry tests.
enum SetupRetryFailure: CaseIterable, Sendable {
    case unauthorized, forbidden, refreshRejected, timedOut, unavailable

    var error: Error {
        switch self {
        case .unauthorized: APIError.server(status: 401, message: "Unauthorized")
        case .forbidden: APIError.server(status: 403, message: "Forbidden")
        case .refreshRejected: DeviceAuthError.refreshRejected(code: "revoked")
        case .timedOut: URLError(.timedOut)
        case .unavailable: APIError.server(status: 503, message: "Unavailable")
        }
    }
}

@Suite("ConnectionCoordinator", .serialized)
@MainActor
struct ConnectionCoordinatorTests {

    // MARK: - Server Switching

    @Test func switchToServerUpdatesActiveServer() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:switch-test", name: "Studio")

        coordinator.serverStore.addOrUpdate(server)
        let result = await coordinator.switchToTestServer(server)

        #expect(result == true)
        #expect(coordinator.activeServerId == "sha256:switch-test")
        #expect(coordinator.activeConnection.currentServerId == "sha256:switch-test")
        #expect(coordinator.activeConnection.sessionStore.activeServerId == "sha256:switch-test")
    }

    @Test func switchToUnknownServerReturnsFalse() async {
        let (coordinator, _) = makeCoordinator()
        let result = await coordinator.switchToTestServer("sha256:unknown")
        #expect(result == false)
    }

    @Test func restoreActiveServerSwitchesWithoutWaitingForHTTPS() {
        let (coordinator, _) = makeCoordinator()
        let serverA = makeServer(id: "sha256:restore-a", name: "Server A")
        let serverB = makeServer(id: "sha256:restore-b", name: "Server B")
        coordinator.serverStore.addOrUpdate(serverA)
        coordinator.serverStore.addOrUpdate(serverB)
        coordinator.activatePairedServerShell(serverA)
        coordinator.activatePairedServerShell(serverB)
        #expect(coordinator.activeServerId == "sha256:restore-b")

        #expect(coordinator.restoreActiveServer("sha256:restore-a"))
        #expect(coordinator.activeServerId == "sha256:restore-a")
        #expect(coordinator.restoreActiveServer("sha256:unknown") == false)
        #expect(coordinator.activeServerId == "sha256:restore-a")
    }

    @Test func stagedServerHasItsIconCacheBeforeItsRoute() {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:staged-icon-cache", name: "Studio")
        coordinator.serverStore.addOrUpdate(server)

        let connection = coordinator.activatePairedServerShell(server)

        #expect(connection.apiClient == nil)
        #expect(connection.iconAssetCache != nil, "a launch's cached rows draw before its route commits")
    }

    @Test func offlinePairedShellRemainsSelectedAfterTransportFailure() async {
        let (coordinator, _) = makeCoordinator()
        let healthy = makeServer(id: "sha256:healthy", name: "Healthy")
        let offline = makeServer(id: "sha256:offline", name: "Offline")
        coordinator.serverStore.addOrUpdate(healthy)
        coordinator.serverStore.addOrUpdate(offline)
        await coordinator.switchToTestServer(healthy)
        coordinator._serverInfoBootstrapForTesting = { _, _ in throw URLError(.timedOut) }

        #expect(coordinator.restoreActiveServer(offline.id))
        #expect(coordinator.activeServerId == offline.id)
        await coordinator.prepareSelectedServerShell(for: offline)

        #expect(coordinator.activeServerId == offline.id)
        #expect(coordinator.activeConnection.workspaceStore.activeServerId == offline.id)
        #expect(coordinator.activeConnection.apiClient == nil)
        #expect(coordinator.serverStore.server(for: offline.id) != nil)
    }

    @Test func supersededReadinessCannotReplacePickerSelection() async {
        let (coordinator, _) = makeCoordinator()
        let stale = makeServer(id: "sha256:picker-stale", name: "Stale")
        let selected = makeServer(id: "sha256:picker-selected", name: "Selected")
        coordinator.serverStore.addOrUpdate(stale)
        coordinator.serverStore.addOrUpdate(selected)
        let gate = CoordinatorPreparationGate()
        coordinator._initialLANEndpointForTesting = { id in
            if id == stale.id { await gate.suspendPreparation() }
            return nil
        }

        let pending = Task { await coordinator.switchToServerReady(stale) }
        await gate.waitUntilStarted()
        #expect(coordinator.restoreActiveServer(selected.id))
        await gate.release()

        #expect(await pending.value == false)
        #expect(coordinator.activeServerId == selected.id)
    }

    @Test func currentFastPathCannotCancelPendingNavigation() async {
        let (coordinator, _) = makeCoordinator()
        let current = makeServer(id: "sha256:current-fast", name: "Current")
        let target = makeServer(id: "sha256:pending-target", name: "Target")
        coordinator.serverStore.addOrUpdate(current)
        coordinator.serverStore.addOrUpdate(target)
        await coordinator.switchToTestServer(current)
        let gate = CoordinatorPreparationGate()
        coordinator._initialLANEndpointForTesting = { id in
            if id == target.id { await gate.suspendPreparation() }
            return nil
        }
        let pending = Task { await coordinator.switchToServerReady(target) }
        await gate.waitUntilStarted()
        // Launch can finish preparing the previously active host while navigation waits.
        #expect(await coordinator.switchToServerReady(current))
        await gate.release()
        #expect(await pending.value)
        #expect(coordinator.activeServerId == target.id)
    }

    @Test func rejectedFastPathDoesNotCancelPendingNavigation() async {
        let (coordinator, _) = makeCoordinator()
        let current = makeServer(id: "sha256:current-rejected", name: "Current")
        let target = makeServer(id: "sha256:pending-rejected", name: "Target")
        coordinator.serverStore.addOrUpdate(current)
        coordinator.serverStore.addOrUpdate(target)
        await coordinator.switchToTestServer(current)
        let gate = CoordinatorPreparationGate()
        coordinator._initialLANEndpointForTesting = { id in
            if id == target.id { await gate.suspendPreparation() }
            return nil
        }
        let pending = Task { await coordinator.switchToServerReady(target) }
        await gate.waitUntilStarted()
        #expect(await coordinator.switchToServerReady(current, shouldActivate: { false }) == false)
        await gate.release()
        #expect(await pending.value)
        #expect(coordinator.activeServerId == target.id)
    }

    @Test func laterPreparedSwitchWinsEvenWhenEarlierPreparationFinishesFirst() async {
        let (coordinator, _) = makeCoordinator()
        let earlier = makeServer(id: "sha256:earlier-ready", name: "Earlier")
        let later = makeServer(id: "sha256:later-ready", name: "Later")
        coordinator.serverStore.addOrUpdate(earlier)
        coordinator.serverStore.addOrUpdate(later)
        let earlierGate = CoordinatorPreparationGate()
        let laterGate = CoordinatorPreparationGate()
        coordinator._initialLANEndpointForTesting = { id in
            if id == earlier.id { await earlierGate.suspendPreparation() }
            if id == later.id { await laterGate.suspendPreparation() }
            return nil
        }

        let first = Task { await coordinator.switchToServerReady(earlier) }
        await earlierGate.waitUntilStarted()
        let second = Task { await coordinator.switchToServerReady(later) }
        await laterGate.waitUntilStarted()
        await earlierGate.release()
        #expect(await first.value == false)
        #expect(coordinator.activeServerId != earlier.id)
        await laterGate.release()
        #expect(await second.value)
        #expect(coordinator.activeServerId == later.id)
        #expect(coordinator.activeConnection.apiClient != nil)
    }

    @Test func addingServerCannotOverrideNewerPickerSelection() async {
        let (coordinator, _) = makeCoordinator()
        let paired = makeServer(id: "sha256:pair-pending", name: "Paired")
        let selected = makeServer(id: "sha256:picker-newer", name: "Selected")
        coordinator.serverStore.addOrUpdate(selected)
        let gate = CoordinatorPreparationGate()
        coordinator._initialLANEndpointForTesting = { id in
            if id == paired.id { await gate.suspendPreparation() }
            return nil
        }

        let pending = Task { await coordinator.addServerReady(paired, switchTo: true) }
        await gate.waitUntilStarted()
        #expect(coordinator.restoreActiveServer(selected.id))
        await gate.release()

        #expect(await pending.value == .pairedWithoutSelection, "Pairing succeeded without selecting the host")
        #expect(coordinator.activeServerId == selected.id)
        #expect(coordinator.serverStore.server(for: paired.id) != nil)
    }

    /// A newer attempt that has not saved (still waiting, cancelled, or failed)
    /// holds no selection, so it must not strand an older attempt approved first.
    @Test func olderPairingSelectsWhenTheNewerAttemptHasNotSaved() async {
        let (coordinator, _) = makeCoordinator()
        let paired = makeServer(id: "sha256:pair-older-selects", name: "Older")
        let older = coordinator.beginPairingAttempt()
        _ = coordinator.beginPairingAttempt()

        #expect(await coordinator.addEnrolledServer(paired, attempt: older) == .selected)
        #expect(coordinator.activeServerId == paired.id)
    }

    /// A newer save that the transport policy rolled back left nothing stored, so it
    /// must not make an older approval drop its credential.
    @Test func failedNewerSaveDoesNotBlockTheOlderCredential() async {
        let (coordinator, _) = makeCoordinator()
        let id = "sha256:pair-newer-failed"
        let blocked = makeServer(id: id, name: "Blocked", host: "plaintext.test", scheme: .http)
        let older = coordinator.beginPairingAttempt()
        let newer = coordinator.beginPairingAttempt()

        #expect(await coordinator.addEnrolledServer(blocked, attempt: newer) == .failed)
        #expect(coordinator.serverStore.server(for: id) == nil)

        let paired = makeServer(id: id, name: "Older", host: "older.test")
        #expect(await coordinator.addEnrolledServer(paired, attempt: older) == .selected)
        #expect(coordinator.serverStore.server(for: id)?.credentials.host == "older.test")
    }

    private func enrolled(_ id: String, device: String) -> PairedServer {
        var server = makeServer(id: id, name: "Studio")
        server.token = ""
        server.deviceCredential = DeviceCredential(
            deviceId: device, accessToken: "at_\(device)", expiresAt: 4_102_444_800_000, refreshChallenge: nil
        )
        return server
    }

    /// The server refuses the old device, so a retry that still presented it would unpair the server again.
    @Test func anUnreachedRepairIsRetriedWithTheNewDevice() async throws {
        let (coordinator, _) = makeCoordinator()
        let id = "sha256:repair-unreached"
        let clock = ManualRetryClock()
        coordinator.initialSetupRetrySleep = { try await clock.sleep($0) }
        coordinator.sceneDidBecomeActive()
        #expect(await coordinator.addEnrolledServer(enrolled(id, device: "old"), attempt: coordinator.beginPairingAttempt()) == .selected)
        let old = try #require(coordinator.connection(for: id))

        var asked: [String] = []
        let info = successfulServerInfo()
        coordinator._serverInfoBootstrapForTesting = { client, _ in
            let token = await client.token
            asked.append(token)
            if token == "at_old" { throw DeviceAuthError.pairingRefused(code: "revoked_device") }
            if asked.count == 1 { throw URLError(.timedOut) }
            return info
        }
        #expect(await coordinator.addEnrolledServer(enrolled(id, device: "new"), attempt: coordinator.beginPairingAttempt()) == .selected)
        #expect(coordinator.connection(for: id) === old, "an open chat or file holds it")
        #expect(old.credentials == nil && old.apiClient == nil)

        #expect(await clock.waitForSleepers(1))
        await clock.fire()
        #expect(await waitUntilOnMain { coordinator.connection(for: id)?.apiClient != nil })
        #expect(asked == ["at_new", "at_new"])
        #expect(coordinator.connection(for: id)?.credentials?.deviceCredential?.deviceId == "new")
        coordinator.sceneDidResignActive()
        coordinator.connection(for: id)?.disconnectAppEventStream()
    }

    /// The old device's setup is still running as the new pairing is saved. Its refusal says nothing about
    /// the new device, whose own pass gets no answer.
    @Test func theOldDevicesRefusalDoesNotEndTheNewPairing() async throws {
        let (coordinator, store) = makeCoordinator()
        let id = "sha256:repair-old-refusal"
        try store.persistServer(enrolled(id, device: "old"))
        let oldPass = CoordinatorPreparationGate()
        coordinator._serverInfoBootstrapForTesting = { client, _ in
            guard await client.token == "at_old" else { throw URLError(.timedOut) }
            await oldPass.suspendPreparation()
            throw DeviceAuthError.pairingRefused(code: "revoked_device")
        }
        let setup = Task { await coordinator.refreshServer(id) }
        await oldPass.waitUntilStarted()
        let pairing = Task {
            await coordinator.addEnrolledServer(enrolled(id, device: "new"), attempt: coordinator.beginPairingAttempt())
        }
        #expect(await waitUntilOnMain { store.server(for: id)?.deviceCredential?.deviceId == "new" })
        await oldPass.release()

        #expect(await pairing.value == .selected)
        #expect(store.server(for: id)?.deviceCredential?.deviceId == "new")
        await setup.value
    }

    /// A pass that is called off gives no answer, so it repeats none of an earlier pass.
    @Test func aCancelledSetupPassForgetsAnEarlierRefusal() async {
        let connection = ServerConnection()
        let credentials = makeServer(id: "sha256:cancelled-pass", name: "Studio").credentials
        for (answer, isRefused) in [(APIError.server(status: 403, message: "Forbidden") as any Error, true), (CancellationError(), false)] {
            #expect(await connection.route.configureForUse(credentials: credentials, serverInfoBootstrap: { _, _ in throw answer }) == false)
            #expect(connection.route.wasRefused == isRefused)
        }
    }

    /// The first answer to a new credential: a refusal ends the pairing, anything else keeps it.
    @Test(arguments: [
        (APIError.server(status: 401, message: "Unauthorized"), false),
        (APIError.codedServer(status: 403, message: "Forbidden", code: "forbidden"), false),
        (APIError.server(status: 429, message: "Too many requests"), true),
        (APIError.codedServer(status: 503, message: "Starting", code: "starting"), true),
    ])
    func onlyARefusalEndsANewPairing(answer: APIError, keeps: Bool) async {
        let (coordinator, store) = makeCoordinator()
        let id = "sha256:pair-first-answer"
        coordinator._serverInfoBootstrapForTesting = { _, _ in throw answer }

        let outcome = await coordinator.addEnrolledServer(enrolled(id, device: "new"), attempt: coordinator.beginPairingAttempt())

        #expect(outcome == (keeps ? .selected : .failed))
        #expect(store.server(for: id)?.deviceCredential?.deviceId == (keeps ? "new" : nil))
        #expect((coordinator.activeServerId == id) == keeps)
    }

    @Test func removedPendingPairDoesNotResurrectAfterFailure() async {
        let (coordinator, _) = makeCoordinator()
        let paired = makeServer(id: "sha256:pair-removed", name: "Removed")
        let gate = CoordinatorPreparationGate()
        coordinator._initialLANEndpointForTesting = { id in
            if id == paired.id { await gate.suspendPreparation() }
            return nil
        }

        let pending = Task { await coordinator.addServerReady(paired, switchTo: true) }
        await gate.waitUntilStarted()
        await coordinator.removeServer(id: paired.id)
        await gate.release()

        #expect(await pending.value == .failed)
        #expect(coordinator.serverStore.server(for: paired.id) == nil)
        #expect(coordinator.connections[paired.id] == nil)
    }

    @Test func removedAndRepairedHostRejectsOldPreparation() async {
        let (coordinator, _) = makeCoordinator()
        let old = makeServer(id: "sha256:reused-id", name: "Old", host: "old.test")
        let newer = makeServer(id: old.id, name: "New", host: "new.test")
        let gate = CoordinatorPreparationGate()
        var first = true
        coordinator._initialLANEndpointForTesting = { _ in
            if first {
                first = false
                await gate.suspendPreparation()
            }
            return nil
        }

        let pending = Task { await coordinator.addServerReady(old, switchTo: true) }
        await gate.waitUntilStarted()
        await coordinator.removeServer(id: old.id)
        #expect(await coordinator.addServerReady(newer, switchTo: true) == .selected)
        let selected = coordinator.connections[old.id]
        await gate.release()

        #expect(await pending.value == .failed)
        #expect(coordinator.serverStore.server(for: old.id)?.credentials.host == "new.test")
        #expect(coordinator.connections[old.id] === selected)
        #expect(coordinator.activeConnection.credentials?.host == "new.test")
    }

    @Test func removedHostPreparationCannotRestoreConnection() async {
        let (coordinator, _) = makeCoordinator()
        let removed = makeServer(id: "sha256:picker-removed", name: "Removed")
        let remaining = makeServer(id: "sha256:picker-remaining", name: "Remaining")
        coordinator.serverStore.addOrUpdate(removed)
        coordinator.serverStore.addOrUpdate(remaining)
        coordinator.restoreActiveServer(removed.id)
        let gate = CoordinatorPreparationGate()
        coordinator._initialLANEndpointForTesting = { id in
            if id == removed.id { await gate.suspendPreparation() }
            return nil
        }

        let pending = Task { await coordinator.prepareSelectedServerShell(for: removed) }
        await gate.waitUntilStarted()
        await coordinator.removeServer(id: removed.id)
        #expect(coordinator.serverStore.server(for: removed.id) == nil)
        await gate.release()
        _ = await pending.value

        #expect(coordinator.serverStore.server(for: removed.id) == nil)
        #expect(coordinator.connections[removed.id] == nil)
        #expect(coordinator.activeServerId != removed.id)
    }

    @Test func switchToSameServerIsNoOp() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:same-test", name: "Studio")
        coordinator.serverStore.addOrUpdate(server)
        await coordinator.switchToTestServer(server)

        // Second switch should return true immediately
        let result = await coordinator.switchToTestServer(server)
        #expect(result == true)
    }

    @Test func supersededPreparationDoesNotActivateServerOrNavigate() async {
        let (coordinator, _) = makeCoordinator()
        let newerServer = makeServer(id: "sha256:newer-server", name: "Newer")
        let staleServer = makeServer(id: "sha256:stale-server", name: "Stale")
        coordinator.serverStore.addOrUpdate(newerServer)
        coordinator.serverStore.addOrUpdate(staleServer)
        await coordinator.switchToTestServer(newerServer)

        let navigation = SceneNavigation()
        navigation.open(.chat(.init(
            serverId: newerServer.id,
            sessionId: "newer-session",
            workspaceId: "newer-workspace"
        )))
        let gate = CoordinatorPreparationGate()
        coordinator._initialLANEndpointForTesting = { serverID in
            guard serverID == staleServer.id else { return nil }
            await gate.suspendPreparation()
            return nil
        }

        var superseded = false
        let switching = Task {
            let switched = await coordinator.switchToServerReady(
                staleServer,
                shouldActivate: { !superseded }
            )
            guard switched, !superseded else { return }
            navigation.open(.chat(.init(
                serverId: staleServer.id,
                sessionId: "stale-session",
                workspaceId: "stale-workspace"
            )), from: .link)
        }
        await gate.waitUntilStarted()

        superseded = true
        await gate.release()
        await switching.value

        #expect(coordinator.activeServerId == newerServer.id)
        #expect(navigation.workspaceStackRouteElements.count == 1)
        #expect(navigation.workspaceStackDiagnosticContext.sessionId == "newer-session")
    }

    @Test func joinedSuccessfulPreparationReturnsReadyConnectionToBothCallers() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:joined-ready", name: "Joined")
        coordinator.serverStore.addOrUpdate(server)
        let preparationGate = CoordinatorPreparationGate()
        let joinedGate = CoordinatorPreparationGate()
        coordinator._initialLANEndpointForTesting = { _ in
            await preparationGate.suspendPreparation()
            return nil
        }
        coordinator._onConnectionPreparationJoinedForTesting = { id in
            guard id == server.id else { return }
            await joinedGate.suspendPreparation()
        }

        let first = Task { await coordinator.ensureConnectionReady(for: server) }
        await preparationGate.waitUntilStarted()
        let second = Task { await coordinator.apiClientReady(for: server.id) }
        await joinedGate.waitUntilStarted()
        await preparationGate.release()
        let prepared = await first.value // Owner removes the completed single-flight slot first.
        await joinedGate.release()
        let joinedClient = await second.value
        #expect(prepared === coordinator.connection(for: server.id))
        #expect(prepared.hasViableConfiguredTransport)
        #expect(prepared.apiClient != nil)
        #expect(joinedClient === prepared.apiClient, "A joined caller must not receive the disconnected sentinel")
        #expect(await coordinator.switchToServerReady(server))
        #expect(coordinator.activeConnection === prepared)
    }

    @Test func joinedPreparationCannotAdoptRepairedServerAfterRemoval() async {
        let (coordinator, store) = makeCoordinator()
        let old = makeServer(id: "sha256:joined-replaced", name: "Old", host: "old.test")
        let replacement = makeServer(id: old.id, name: "New", host: "new.test")
        store.addOrUpdate(old)
        let gate = CoordinatorPreparationGate()
        let joined = CoordinatorPreparationGate()
        coordinator._initialLANEndpointForTesting = { _ in await gate.suspendPreparation(); return nil }
        coordinator._onConnectionPreparationJoinedForTesting = { _ in await joined.suspendPreparation() }

        let first = Task { await coordinator.ensureConnectionReady(for: old) }
        await gate.waitUntilStarted()
        let second = Task { await coordinator.apiClientReady(for: old.id) }
        await joined.waitUntilStarted()
        await gate.release()
        let original = await first.value
        #expect(original.apiClient != nil)
        await coordinator.removeServer(id: old.id)
        store.addOrUpdate(replacement)
        let newConnection = await coordinator.ensureConnectionReady(for: replacement)
        #expect(newConnection.apiClient != nil)
        #expect(newConnection !== original)
        await joined.release()
        #expect(await second.value == nil, "The old waiter must not adopt a new pairing at the same ID")
    }

    @Test func repairingDuringPreparationRetriesWithNewCredentials() async {
        let (coordinator, store) = makeCoordinator()
        let old = makeServer(id: "sha256:repair-in-flight", name: "Old", host: "old.test")
        let replacement = makeServer(id: old.id, name: "New", host: "new.test")
        store.addOrUpdate(old)
        let gate = CoordinatorPreparationGate()
        coordinator._initialLANEndpointForTesting = { _ in
            if store.server(for: old.id)?.credentials.host == "old.test" {
                await gate.suspendPreparation()
            }
            return nil
        }
        let joined = CoordinatorPreparationGate()
        coordinator._onConnectionPreparationJoinedForTesting = { _ in await joined.suspendPreparation() }
        let original = Task { await coordinator.ensureConnectionReady(for: old) }
        await gate.waitUntilStarted()
        let repaired = Task { await coordinator.addServerReady(replacement, switchTo: true) }
        await joined.waitUntilStarted()
        await joined.release()
        await gate.release()
        _ = await original.value
        #expect(await repaired.value == .selected)
        #expect(store.server(for: old.id)?.credentials.host == "new.test")
        #expect(coordinator.activeConnection.credentials?.host == "new.test")
    }

    @Test func joinedRefreshFollowsCoalescedBoundaryRetry() async {
        let (coordinator, store) = makeCoordinator()
        let server = makeServer(id: "sha256:boundary-joined", name: "Boundary")
        store.addOrUpdate(server)
        coordinator.restoreActiveServer(server.id)
        let firstGate = CoordinatorPreparationGate()
        let retryGate = CoordinatorPreparationGate()
        let joinedGate = CoordinatorPreparationGate()
        var attempts = 0
        coordinator._initialLANEndpointForTesting = { _ in
            attempts += 1
            if attempts == 1 { await firstGate.suspendPreparation() }
            if attempts == 2 { await retryGate.suspendPreparation() }
            return nil
        }
        var bootstrapCalls = 0
        let info = successfulServerInfo()
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            bootstrapCalls += 1
            if bootstrapCalls == 1 { throw URLError(.timedOut) }
            return info
        }
        coordinator._onConnectionPreparationJoinedForTesting = { _ in await joinedGate.suspendPreparation() }

        let original = Task { await coordinator.prepareSelectedServerShell(for: server) }
        await firstGate.waitUntilStarted()
        let joined = Task { await coordinator.apiClientReady(for: server.id) }
        await joinedGate.waitUntilStarted()
        await coordinator.recoverUnconfiguredServerAfterBoundary(server.id)
        await joinedGate.release()
        await firstGate.release()
        await retryGate.waitUntilStarted()
        await retryGate.release()
        _ = await original.value
        #expect(await joined.value != nil, "Joined refresh must follow the boundary retry")
        #expect(coordinator.connection(for: server.id)?.apiClient != nil)
    }

    @Test func selectedOfflineHostHydratesItsOwnCachedCatalog() async {
        let (coordinator, store) = makeCoordinator()
        let first = makeServer(id: "sha256:cache-first", name: "First")
        let second = makeServer(id: "sha256:cache-second", name: "Second")
        store.addOrUpdate(first)
        store.addOrUpdate(second)
        let root = FileManager.default.temporaryDirectory.appending(path: "selected-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = TimelineCache(rootURL: root)
        await cache.saveWorkspaces([makeTestWorkspace(id: "cached-second", name: "Cached")], serverId: second.id)
        coordinator.restoreActiveServer(first.id)
        coordinator.restoreActiveServer(second.id)
        let shell = coordinator.activeConnection
        shell.workspaceStore._cacheForTesting = cache
        coordinator._serverInfoBootstrapForTesting = { _, _ in throw URLError(.timedOut) }

        await coordinator.prepareSelectedServerShell(for: second)

        #expect(coordinator.activeServerId == second.id)
        #expect(shell.workspaceStore.workspaces.map(\.name) == ["Cached"])
        #expect(shell.apiClient == nil)
    }

    @Test func joinedPreparationRejectsRepairedTransportIdentity() async {
        let (coordinator, store) = makeCoordinator()
        let original = makeServer(id: "sha256:joined-repair", name: "Original", host: "old.test")
        let replacement = makeServer(id: original.id, name: "Replacement", host: "new.test")
        store.addOrUpdate(original)
        let gate = CoordinatorPreparationGate()
        let joined = CoordinatorPreparationGate()
        coordinator._initialLANEndpointForTesting = { _ in await gate.suspendPreparation(); return nil }
        coordinator._onConnectionPreparationJoinedForTesting = { _ in await joined.suspendPreparation() }

        let first = Task { await coordinator.ensureConnectionReady(for: original) }
        await gate.waitUntilStarted()
        let second = Task { await coordinator.apiClientReady(for: original.id) }
        await joined.waitUntilStarted()
        store.addOrUpdate(replacement)
        await gate.release()
        let stale = await first.value
        await joined.release()

        #expect(stale.apiClient == nil, "An old-route preparation must not be returned after re-pair")
        let joinedClient = await second.value
        let current = await coordinator.ensureConnectionReady(for: replacement)
        #expect(joinedClient === current.apiClient, "A waiter may retry the canonical new route")
        #expect(current.apiClient != nil)
        #expect(current.credentials?.host == "new.test")
    }

    @Test func missingBonjourCandidateUsesPairedTransport() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:no-lan-wait", name: "Cellular")
        coordinator.serverStore.addOrUpdate(server)

        let connection = await coordinator.ensureConnectionReady(for: server)

        #expect(connection.transportPath == .paired)
    }

    @Test func obsoleteDeviceTokenFailsClosedWithoutReplacingStoredCredentials() async throws {
        let (coordinator, store) = makeCoordinator()
        let server = try leftoverDtServer()
        store.addOrUpdate(server)
        var bootstrapCalls = 0
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            bootstrapCalls += 1
            throw APIError.server(status: 401, message: "Unauthorized; re-pair this device")
        }

        let prepared = await coordinator.ensureConnectionReady(for: server)

        #expect(bootstrapCalls == 1)
        #expect(prepared.apiClient == nil)
        #expect(prepared.credentials == nil)
        #expect(store.server(for: server.id)?.token == "dt_legacy")
        #expect(store.server(for: server.id)?.deviceCredential == nil)
    }

    @Test func rotatingDeviceAccessTokenDoesNotRecomposeTransport() async throws {
        let (coordinator, store) = makeCoordinator()
        let server = try deviceAuthServer(accessToken: "at_old", expiresAt: 1_000_000)
        store.addOrUpdate(server)

        let first = await coordinator.ensureConnectionReady(for: server)
        let wsBefore = first.wsClient
        let streamGeneration = first.route.persistentStreamGeneration
        let configurationGeneration = first.route.transportConfigurationGeneration
        #expect(wsBefore != nil)
        #expect(first.apiClient != nil)

        var rotated = try #require(store.server(for: server.id))
        rotated.deviceCredential = DeviceCredential(
            deviceId: "dev_1",
            accessToken: "at_rotated",
            expiresAt: 2_000_000,
            refreshChallenge: DeviceAuthChallenge(
                nonce: "n2",
                audience: DeviceAuthSession.refreshAudience,
                expiresAt: 3_000_000
            )
        )
        store.addOrUpdate(rotated)

        let after = await coordinator.ensureConnectionReady(
            for: try #require(store.server(for: server.id))
        )

        #expect(after === first, "Same-route token rotation must keep the live connection")
        #expect(after.wsClient === wsBefore, "Rotating at_ must not replace the focused WebSocket client")
        #expect(
            after.route.persistentStreamGeneration == streamGeneration,
            "Rotating at_ must not rebuild persistent streams"
        )
        #expect(
            after.route.transportConfigurationGeneration == configurationGeneration,
            "Rotating at_ must not bump transport configuration generation"
        )
        #expect(after.credentials?.deviceCredential?.accessToken == "at_rotated")
        #expect(after.credentials?.deviceCredential?.expiresAt == 2_000_000)
        #expect(after.credentials?.name == rotated.name)
    }

    @Test func sameRouteRotationDoesNotReuseDeadTransport() async throws {
        let (coordinator, store) = makeCoordinator()
        let server = try deviceAuthServer(accessToken: "at_old", expiresAt: 1_000_000)
        store.addOrUpdate(server)

        let first = await coordinator.ensureConnectionReady(for: server)
        #expect(first.apiClient != nil)
        #expect(first.wsClient != nil)
        let configurationGeneration = first.route.transportConfigurationGeneration
        first.setAPIClientForTesting(nil)
        #expect(!first.hasViableConfiguredTransport)

        var rotated = try #require(store.server(for: server.id))
        rotated.deviceCredential = DeviceCredential(
            deviceId: "dev_1",
            accessToken: "at_rotated",
            expiresAt: 2_000_000,
            refreshChallenge: nil
        )
        store.addOrUpdate(rotated)

        let after = await coordinator.ensureConnectionReady(
            for: try #require(store.server(for: server.id))
        )

        #expect(after === first, "Dead same-route transport must be rebuilt on the same connection")
        #expect(after.apiClient != nil, "Unconfigured HTTP must be recomposed")
        #expect(after.wsClient != nil, "Unconfigured WebSocket must be recomposed")
        #expect(after.hasViableConfiguredTransport)
        #expect(after.credentials?.deviceCredential?.accessToken == "at_rotated")
        #expect(
            after.route.transportConfigurationGeneration != configurationGeneration,
            "Dead transport must not skip reconfigure"
        )
    }

    @Test func renamingPairedServerDoesNotRecomposeTransport() async throws {
        let (coordinator, store) = makeCoordinator()
        let server = try deviceAuthServer(accessToken: "at_stable", expiresAt: 2_000_000)
        store.addOrUpdate(server)

        let first = await coordinator.ensureConnectionReady(for: server)
        let wsBefore = first.wsClient
        let streamGeneration = first.route.persistentStreamGeneration

        var renamed = try #require(store.server(for: server.id))
        renamed.ownName = "Studio Renamed"
        store.addOrUpdate(renamed)

        let after = await coordinator.ensureConnectionReady(
            for: try #require(store.server(for: server.id))
        )

        #expect(after === first)
        #expect(after.wsClient === wsBefore)
        #expect(after.route.persistentStreamGeneration == streamGeneration)
        #expect(after.credentials?.name == "Studio Renamed")
    }

    @Test func hostOrDeviceIdChangeStillRecomposesTransport() async throws {
        let (coordinator, store) = makeCoordinator()
        let server = try deviceAuthServer(accessToken: "at_old", expiresAt: 1_000_000)
        store.addOrUpdate(server)

        let first = await coordinator.ensureConnectionReady(for: server)
        let wsBefore = first.wsClient
        let streamGeneration = first.route.persistentStreamGeneration
        let configurationGeneration = first.route.transportConfigurationGeneration

        var moved = try #require(store.server(for: server.id))
        moved.host = "studio-b.example.test"
        store.addOrUpdate(moved)

        let afterHost = await coordinator.ensureConnectionReady(
            for: try #require(store.server(for: server.id))
        )
        #expect(afterHost === first)
        #expect(afterHost.wsClient !== wsBefore)
        #expect(afterHost.route.persistentStreamGeneration != streamGeneration)
        #expect(afterHost.route.transportConfigurationGeneration != configurationGeneration)
        #expect(afterHost.credentials?.host == "studio-b.example.test")

        let wsAfterHost = afterHost.wsClient
        let streamGenerationAfterHost = afterHost.route.persistentStreamGeneration

        var otherDevice = try #require(store.server(for: server.id))
        otherDevice.deviceCredential = DeviceCredential(
            deviceId: "dev_other",
            accessToken: "at_other",
            expiresAt: 3_000_000,
            refreshChallenge: nil
        )
        store.addOrUpdate(otherDevice, replacingStoredDeviceCredential: true)

        let afterDevice = await coordinator.ensureConnectionReady(
            for: try #require(store.server(for: server.id))
        )
        #expect(afterDevice === first)
        #expect(afterDevice.wsClient !== wsAfterHost)
        #expect(afterDevice.route.persistentStreamGeneration != streamGenerationAfterHost)
        #expect(afterDevice.credentials?.deviceCredential?.deviceId == "dev_other")
    }

    @Test func addServerReadyReplacesStoredAccessTokenOnUserInitiatedPair() async throws {
        let (coordinator, store) = makeCoordinator()
        let leftover = try leftoverDtServer()
        store.addOrUpdate(leftover)

        let replacement = DeviceCredential(
            deviceId: "dev_1",
            accessToken: "at_replacement",
            expiresAt: 2_000_000,
            refreshChallenge: nil
        )
        var migrated = leftover
        migrated.deviceCredential = replacement
        migrated.token = ""
        try store.persistServer(migrated)

        let freshPair = try #require(PairedServer(from: leftover.credentials.withAuthToken("dt_fresh_pair")))
        let added = await coordinator.addServerReady(freshPair, switchTo: false)

        #expect(added == .pairedWithoutSelection)
        let current = try #require(store.server(for: leftover.id))
        #expect(current.deviceCredential == nil)
        #expect(current.token == "dt_fresh_pair")
        #expect(current.credentials.effectiveAccessToken == "dt_fresh_pair")
    }

    @Test func addServerReadyKeepsReplacementWhenLeftoverWriterHasNoToken() async throws {
        let (coordinator, store) = makeCoordinator()
        let leftover = try leftoverDtServer()
        store.addOrUpdate(leftover)

        let replacement = DeviceCredential(
            deviceId: "dev_1",
            accessToken: "at_replacement",
            expiresAt: 2_000_000,
            refreshChallenge: nil
        )
        var migrated = leftover
        migrated.deviceCredential = replacement
        migrated.token = ""
        try store.persistServer(migrated)

        var emptyWriter = leftover
        emptyWriter.token = ""
        emptyWriter.deviceCredential = nil
        let added = await coordinator.addServerReady(emptyWriter, switchTo: false)

        #expect(added == .pairedWithoutSelection)
        let current = try #require(store.server(for: leftover.id))
        #expect(current.deviceCredential?.accessToken == "at_replacement")
        #expect(current.token.isEmpty)
    }

    @Test func addServerReadyFailedRepairRestoresPriorAccessToken() async throws {
        let (coordinator, store) = makeCoordinator()
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            throw APIError.server(status: 401, message: "Unauthorized")
        }
        let leftover = try leftoverDtServer()
        store.addOrUpdate(leftover)

        let replacement = DeviceCredential(
            deviceId: "dev_1",
            accessToken: "at_replacement",
            expiresAt: 2_000_000,
            refreshChallenge: nil
        )
        var migrated = leftover
        migrated.deviceCredential = replacement
        migrated.token = ""
        try store.persistServer(migrated)

        let freshPair = try #require(PairedServer(from: leftover.credentials.withAuthToken("dt_fresh_pair")))
        let added = await coordinator.addServerReady(freshPair, switchTo: false)

        #expect(added == .failed)
        let current = try #require(store.server(for: leftover.id))
        #expect(current.deviceCredential?.accessToken == "at_replacement")
        #expect(current.token.isEmpty)
        #expect(current.credentials.effectiveAccessToken == "at_replacement")
    }

    @Test func coordinatorRejectsPlaintextEndpointInHTTPSOnlyMode() async throws {
        let (coordinator, _) = makeCoordinator()
        var server = makeServer(
            id: "sha256:https-only-plaintext",
            name: "Plaintext",
            host: "plaintext.test",
            scheme: .http
        )
        coordinator.serverStore.addOrUpdate(server)
        let shell = coordinator.activatePairedServerShell(server)

        let prepared = await coordinator.ensureConnectionReady(for: server)

        #expect(prepared !== shell)
        #expect(shell.credentials == nil)
        #expect(shell.apiClient == nil)
    }

    @Test func eachServerGetsOwnConnection() async {
        let (coordinator, _) = makeCoordinator()
        let serverA = makeServer(id: "sha256:iso-a", name: "Server A")
        let serverB = makeServer(id: "sha256:iso-b", name: "Server B")

        coordinator.serverStore.addOrUpdate(serverA)
        coordinator.serverStore.addOrUpdate(serverB)

        await coordinator.switchToTestServer(serverA)
        let connA = coordinator.activeConnection

        await coordinator.switchToTestServer(serverB)
        let connB = coordinator.activeConnection

        // Different connection instances
        #expect(connA !== connB)
        #expect(connA.currentServerId == "sha256:iso-a")
        #expect(connB.currentServerId == "sha256:iso-b")
    }

    @Test func sessionsAreIsolatedBetweenServers() async {
        let (coordinator, _) = makeCoordinator()
        let serverA = makeServer(id: "sha256:iso-a", name: "Server A")
        let serverB = makeServer(id: "sha256:iso-b", name: "Server B")

        coordinator.serverStore.addOrUpdate(serverA)
        coordinator.serverStore.addOrUpdate(serverB)

        // Add sessions to server A
        await coordinator.switchToTestServer(serverA)
        coordinator.activeConnection.sessionStore.upsert(makeTestSession(id: "s1", name: "Session A"))

        // Switch to server B — should see empty sessions
        await coordinator.switchToTestServer(serverB)
        #expect(coordinator.activeConnection.sessionStore.sessions.isEmpty)

        // Add sessions to server B
        coordinator.activeConnection.sessionStore.upsert(makeTestSession(id: "s2", name: "Session B"))
        #expect(coordinator.activeConnection.sessionStore.sessions.count == 1)
        #expect(coordinator.activeConnection.sessionStore.sessions[0].name == "Session B")

        // Switch back to server A — session A should still be there
        await coordinator.switchToTestServer(serverA)
        #expect(coordinator.activeConnection.sessionStore.sessions.count == 1)
        #expect(coordinator.activeConnection.sessionStore.sessions[0].name == "Session A")
    }

    // MARK: - Server Removal

    @Test func removeServerCleansConnection() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:remove-test", name: "Victim")

        coordinator.serverStore.addOrUpdate(server)
        await coordinator.switchToTestServer(server)
        coordinator.activeConnection.sessionStore.upsert(makeTestSession(id: "s1", name: "Doomed"))

        await coordinator.removeServer(id: "sha256:remove-test")

        #expect(coordinator.serverStore.server(for: "sha256:remove-test") == nil)
        #expect(coordinator.connections["sha256:remove-test"] == nil)
        #expect(coordinator.activeServerId != "sha256:remove-test")
    }

    /// Otherwise the card is adopted again at every launch, with counts nothing updates.
    @Test func removingAServerTurnsItsLiveActivityOff() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:remove-card", name: "Card")
        coordinator.serverStore.addOrUpdate(server)
        LiveActivitySettings.setEnabled(true, serverId: server.id)
        defer { LiveActivitySettings.setEnabled(false, serverId: server.id) }
        // Removed while the experiment hides the card: a re-pair still starts with it off.
        let experiment = AppPreferenceStore.Experiments.liveActivityKey
        defer { UserDefaults.standard.removeObject(forKey: experiment) }

        await coordinator.removeServer(id: server.id)

        UserDefaults.standard.set(true, forKey: experiment)
        #expect(!LiveActivitySettings.isEnabled(serverId: server.id))
    }

    @Test func removingSelectedHostSelectsOfflineRemainingShell() async {
        let (coordinator, _) = makeCoordinator()
        let removed = makeServer(id: "sha256:remove-offline-a", name: "Removed")
        let offline = makeServer(id: "sha256:remove-offline-b", name: "Offline")
        coordinator.serverStore.addOrUpdate(removed)
        coordinator.serverStore.addOrUpdate(offline)
        coordinator.restoreActiveServer(removed.id)
        coordinator._serverInfoBootstrapForTesting = { _, _ in throw URLError(.timedOut) }

        await coordinator.removeServer(id: removed.id)

        #expect(coordinator.activeServerId == offline.id)
        #expect(coordinator.activeConnection.workspaceStore.activeServerId == offline.id)
        #expect(coordinator.activeConnection.apiClient == nil)
        #expect(coordinator.serverStore.server(for: offline.id) != nil)
    }

    @Test func removeActiveServerSwitchesToNext() async {
        let (coordinator, _) = makeCoordinator()
        let serverA = makeServer(id: "sha256:auto-switch-a", name: "A")
        let serverB = makeServer(id: "sha256:auto-switch-b", name: "B")

        coordinator.serverStore.addOrUpdate(serverA)
        coordinator.serverStore.addOrUpdate(serverB)
        await coordinator.switchToTestServer(serverA)

        await coordinator.removeServer(id: "sha256:auto-switch-a")

        // Should auto-switch to the remaining server
        #expect(coordinator.activeServerId == "sha256:auto-switch-b")
    }

    // MARK: - API Client Per Connection

    @Test func apiClientIsFromConnectionForServer() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:api-cache", name: "Cache")
        coordinator.serverStore.addOrUpdate(server)
        await coordinator.switchToTestServer(server)

        let client1 = coordinator.apiClient(for: "sha256:api-cache")
        let client2 = coordinator.apiClient(for: "sha256:api-cache")

        #expect(client1 != nil)
        // Same connection → same API client
        #expect(client1 === client2)
    }

    @Test func allSessionsSpansServers() async {
        let (coordinator, _) = makeCoordinator()
        let serverA = makeServer(id: "sha256:cross-a", name: "A")
        let serverB = makeServer(id: "sha256:cross-b", name: "B")

        coordinator.serverStore.addOrUpdate(serverA)
        coordinator.serverStore.addOrUpdate(serverB)

        await coordinator.switchToTestServer(serverA)
        coordinator.activeConnection.sessionStore.upsert(makeTestSession(id: "s1", name: "A1"))

        await coordinator.switchToTestServer(serverB)
        coordinator.activeConnection.sessionStore.upsert(makeTestSession(id: "s2", name: "B1"))

        let allSessions = coordinator.allSessions
        #expect(allSessions.count == 2)
    }

    @Test func backgroundActivityIncludesInactiveBusyServer() async {
        let (coordinator, _) = makeCoordinator()
        let selected = makeServer(id: "sha256:bg-selected", name: "Selected")
        let inactive = makeServer(id: "sha256:bg-inactive", name: "Inactive")
        coordinator.serverStore.addOrUpdate(selected)
        coordinator.serverStore.addOrUpdate(inactive)

        await coordinator.switchToTestServer(selected)
        coordinator.activeConnection.sessionStore.upsert(
            makeTestSession(id: "selected-idle", status: .ready)
        )
        await coordinator.switchToTestServer(inactive)
        coordinator.activeConnection.sessionStore.upsert(
            makeTestSession(id: "inactive-busy", status: .busy)
        )
        await coordinator.switchToTestServer(selected)

        #expect(coordinator.hasActiveAgentTransport)
        #expect(BackgroundKeepAlive.hasActiveAgent(in: coordinator.connections.values))
    }

    /// A stopping session still has an agent winding down server-side; keep-alive must hold
    /// for it too, not just busy/starting.
    @Test func backgroundActivityIncludesAStoppingSession() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:bg-stopping", name: "A")
        coordinator.serverStore.addOrUpdate(server)
        await coordinator.switchToTestServer(server)
        coordinator.activeConnection.sessionStore.upsert(makeTestSession(id: "winding-down", status: .stopping))

        #expect(coordinator.hasActiveAgentTransport)
        #expect(BackgroundKeepAlive.hasActiveAgent(in: coordinator.connections.values))
    }

    @Test func backgroundActivityIsFalseWhenAllServersIdle() async {
        let (coordinator, _) = makeCoordinator()
        let serverA = makeServer(id: "sha256:bg-idle-a", name: "A")
        let serverB = makeServer(id: "sha256:bg-idle-b", name: "B")
        coordinator.serverStore.addOrUpdate(serverA)
        coordinator.serverStore.addOrUpdate(serverB)

        await coordinator.switchToTestServer(serverA)
        coordinator.activeConnection.sessionStore.upsert(makeTestSession(id: "idle-a", status: .ready))
        await coordinator.switchToTestServer(serverB)
        coordinator.activeConnection.sessionStore.upsert(makeTestSession(id: "idle-b", status: .stopped))

        #expect(!coordinator.hasActiveAgentTransport)
        #expect(!BackgroundKeepAlive.hasActiveAgent(in: coordinator.connections.values))
    }

    /// iOS kills the process when a background task is still running at expiration.
    @Test(arguments: [false, true])
    func keepAliveEndsItsTaskOnceWhenIOSExpiresIt(expireInsideBegin: Bool) {
        let (coordinator, _) = makeCoordinator()
        let tasks = FakeBackgroundTasks()
        tasks.expireInsideBegin = expireInsideBegin
        let keepAlive = BackgroundKeepAlive(backgroundTasks: tasks, sleep: { _ in try await Task.sleep(for: .seconds(3_600)) })

        keepAlive.begin(coordinator: coordinator)
        tasks.expire()
        #expect(tasks.endedIDs == [tasks.identifier])

        keepAlive.end() // foreground
        #expect(tasks.endedCount == 1)
    }

    @Test func keepAliveEndsItsTaskOnceWhenAgentsGoIdleBeforeForeground() async {
        let (coordinator, _) = makeCoordinator()
        let tasks = FakeBackgroundTasks()
        let keepAlive = BackgroundKeepAlive(backgroundTasks: tasks, sleep: { _ in })

        keepAlive.begin(coordinator: coordinator)
        await tasks.waitForEnd()
        keepAlive.end() // foreground
        #expect(tasks.endedIDs == [tasks.identifier])

        // The next background starts a new window.
        keepAlive.begin(coordinator: coordinator)
        #expect(tasks.began == 2)
    }

    /// Idle-end is the only background exit that left the sockets open into suspension.
    @Test func keepAliveClosesTheSocketsWhenAgentsGoIdleInTheBackground() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:keep-alive-idle", name: "A")
        coordinator.serverStore.addOrUpdate(server)
        await coordinator.switchToTestServer(server)
        let connection = coordinator.activeConnection
        connection.setAppEventStreamTransportState(.connected)
        let tasks = FakeBackgroundTasks()
        let keepAlive = BackgroundKeepAlive(backgroundTasks: tasks, sleep: { _ in })

        keepAlive.begin(coordinator: coordinator)
        await tasks.waitForEnd()

        #expect(connection.appEventStreamTransportState == .disconnected)
    }

    @Test func keepAliveLeavesSocketsOpenWhenLiveAudioStillNeedsThem() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:keep-alive-audio", name: "A")
        coordinator.serverStore.addOrUpdate(server)
        await coordinator.switchToTestServer(server)
        let connection = coordinator.activeConnection
        connection.audioPlayer._setLiveTransportPlaybackForTesting(sessionID: "s-live")
        connection.setAppEventStreamTransportState(.connected)
        let tasks = FakeBackgroundTasks()
        let keepAlive = BackgroundKeepAlive(backgroundTasks: tasks, sleep: { _ in })

        keepAlive.begin(coordinator: coordinator)
        await tasks.waitForEnd()

        #expect(connection.appEventStreamTransportState == .connected)
    }

    @Test func foregroundEndOfKeepAliveLeavesSocketsOpen() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:keep-alive-foreground", name: "A")
        coordinator.serverStore.addOrUpdate(server)
        await coordinator.switchToTestServer(server)
        let connection = coordinator.activeConnection
        connection.setAppEventStreamTransportState(.connected)
        let tasks = FakeBackgroundTasks()
        let keepAlive = BackgroundKeepAlive(
            backgroundTasks: tasks,
            sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }
        )

        keepAlive.begin(coordinator: coordinator)
        keepAlive.end()

        #expect(tasks.endedCount == 1)
        #expect(connection.appEventStreamTransportState == .connected)
    }

    @Test func foregroundRecoveryReopensAnInactiveServersClosedAppEventStream() async {
        let (coordinator, _) = makeCoordinator()
        let routes = installInactiveRecoveryRoutes()
        defer { routes.end() }
        coordinator._apiClientFactoryForTesting = { _, _ in makeTestURLProtocolClient(host: "localhost") }
        let selected = makeServer(id: "sha256:fg-ae-selected", name: "Selected")
        let inactive = makeServer(id: "sha256:fg-ae-inactive", name: "Inactive")
        coordinator.serverStore.addOrUpdate(selected)
        coordinator.serverStore.addOrUpdate(inactive)
        await coordinator.switchToTestServer(inactive)
        let connection = coordinator.activeConnection
        connection.setSplitStreamCapabilitiesForTesting(appEventStream: true)
        var opens = 0
        connection._startAppEventStreamForTesting = { _ in opens += 1 }
        await coordinator.switchToTestServer(selected)

        connection.prepareForBackground()
        await coordinator.refreshInactiveServers()

        #expect(opens == 1)
    }

    /// The phone comes back on one server while another's route is still being rebuilt, and the person
    /// opens that one before any recovery ends: its watched pages hear again once its route commits.
    @Test(.timeLimit(.minutes(1)))
    func foregroundResumesTheScreensOfAServerWithoutARouteThatIsOpenedNext() async throws {
        let (coordinator, _) = makeCoordinator()
        let routes = installInactiveRecoveryRoutes()
        defer { routes.end() }
        coordinator._apiClientFactoryForTesting = { _, _ in makeTestURLProtocolClient(host: "localhost") }
        let selected = makeServer(id: "sha256:fg-screens-selected", name: "Selected")
        let other = makeServer(id: "sha256:fg-screens-other", name: "Other")
        coordinator.serverStore.addOrUpdate(selected)
        coordinator.serverStore.addOrUpdate(other)
        await coordinator.switchToTestServer(other)
        let connection = coordinator.activeConnection
        let factory = ScriptedScreenSocketFactory(pings: [])
        connection._pluginScreenWebSocketFactoryForTesting = factory.makeTransport
        let stream = try #require(PluginScreenStream.shared(for: connection))
        let watch = stream.watch(entry: "test.entry", scope: "server", page: "list") { _ in }
        defer { stream.unwatch(watch) }
        _ = try await factory.socket(0)
        await coordinator.switchToTestServer(selected)

        coordinator.prepareAllForBackground()
        _ = connection.tearDownForRouteRebuild()
        coordinator.sceneDidBecomeActive()
        defer { coordinator.sceneDidResignActive() }
        #expect(connection.apiClient == nil)
        await coordinator.switchToTestServer(other)
        #expect(connection.apiClient != nil)

        let resumed = try await factory.socket(1)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { resumed.watched == ["list"] },
                "\(resumed.sent) sockets \(factory.sockets.count)")
    }

    @Test func foregroundRecoveryRefreshesInactiveBusyServer() async {
        let (coordinator, _) = makeCoordinator()
        let routes = installInactiveRecoveryRoutes()
        defer { routes.end() }
        coordinator._apiClientFactoryForTesting = { _, _ in makeTestURLProtocolClient(host: "localhost") }
        let selected = makeServer(id: "sha256:fg-selected", name: "Selected")
        let inactive = makeServer(id: "sha256:fg-inactive", name: "Inactive")
        coordinator.serverStore.addOrUpdate(selected)
        coordinator.serverStore.addOrUpdate(inactive)
        await coordinator.switchToTestServer(selected)
        await coordinator.switchToTestServer(inactive)
        coordinator.activeConnection.sessionStore.upsert(makeTestSession(id: "busy", status: .busy))
        await coordinator.switchToTestServer(selected)

        var refreshed: [String] = []
        coordinator._onRefreshInactiveServerForTesting = { refreshed.append($0) }
        await coordinator.refreshInactiveServers()

        #expect(refreshed == [inactive.id])
    }

    @Test func audioTransportPlaybackOnlyTracksLiveStreams() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:audio-transport", name: "A")

        coordinator.serverStore.addOrUpdate(server)
        await coordinator.switchToTestServer(server)
        let connection = coordinator.activeConnection

        connection.audioPlayer._setPlaybackStateForTesting(playing: "voice-local", loading: nil)
        #expect(!coordinator.hasActiveAudioTransportPlayback)

        connection.audioPlayer._setLiveTransportPlaybackForTesting(sessionID: "s-live")
        #expect(coordinator.hasActiveAudioTransportPlayback)

        connection.audioPlayer._setLiveTransportPlaybackForTesting(sessionID: "s-live", receivedDone: true)
        #expect(!coordinator.hasActiveAudioTransportPlayback)
    }

    @Test func findSessionAcrossServers() async {
        let (coordinator, _) = makeCoordinator()
        let serverA = makeServer(id: "sha256:find-a", name: "A")
        let serverB = makeServer(id: "sha256:find-b", name: "B")

        coordinator.serverStore.addOrUpdate(serverA)
        coordinator.serverStore.addOrUpdate(serverB)

        await coordinator.switchToTestServer(serverA)
        coordinator.activeConnection.sessionStore.upsert(makeTestSession(id: "s-on-a", name: "On A"))

        await coordinator.switchToTestServer(serverB)
        // Currently on B, find session that lives on A
        let result = coordinator.findSession(id: "s-on-a")
        #expect(result != nil)
        #expect(result?.serverId == "sha256:find-a")
        #expect(result?.connection.sessionStore.session(id: "s-on-a")?.name == "On A")
    }

    @Test func findOrFetchSessionUsesCachedRowWithoutHTTP() async {
        let (coordinator, _) = makeCoordinator()
        let serverA = makeServer(id: "sha256:fetch-a", name: "A")
        coordinator.serverStore.addOrUpdate(serverA)
        await coordinator.switchToTestServer(serverA)
        coordinator.activeConnection.sessionStore.upsert(makeTestSession(id: "cached", name: "Cached"))

        var fetchedIds: [String] = []
        coordinator._getSessionRecordForTesting = { _, sessionId in
            fetchedIds.append(sessionId)
            return makeTestSession(id: sessionId, name: "Fetched")
        }

        let result = await coordinator.findOrFetchSession(id: "cached")
        #expect(result?.connection.sessionStore.session(id: "cached")?.name == "Cached")
        #expect(fetchedIds.isEmpty)
    }

    /// With the clock set back every answer looks older than the deletion.
    @Test func aRefusedRecordIsFetchedOnlyOnceMore() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:fetch-refused", name: "A")
        coordinator.serverStore.addOrUpdate(server)
        await coordinator.switchToTestServer(server)
        var asked = 0
        coordinator._getSessionRecordForTesting = { _, sessionId in
            asked += 1
            guard asked < 5 else { throw APIError.server(status: 500, message: "asked without end") }
            coordinator.activeConnection.sessionStore.remove(id: sessionId)
            return makeTestSession(id: sessionId, name: "Deleted")
        }
        #expect(await coordinator.findOrFetchSession(id: "gone") == nil)
        #expect(asked == 2)
    }

    @Test func findOrFetchSessionLoadsMissingRowFromHintedServer() async {
        let (coordinator, _) = makeCoordinator()
        let serverA = makeServer(id: "sha256:fetch-miss", name: "A")
        coordinator.serverStore.addOrUpdate(serverA)
        await coordinator.switchToTestServer(serverA)

        coordinator._getSessionRecordForTesting = { _, sessionId in
            makeTestSession(id: sessionId, workspaceId: "w1", name: "Fetched", status: .busy)
        }

        let result = await coordinator.findOrFetchSession(id: "missing-child")
        #expect(result?.serverId == "sha256:fetch-miss")
        #expect(result?.connection.sessionStore.session(id: "missing-child")?.name == "Fetched")
        #expect(result?.connection.sessionStore.session(id: "missing-child")?.status == .busy)
    }

    @Test func lookupSessionSeparatesASessionTheServerLacksFromAServerThatDidNotAnswer() async {
        let (coordinator, _) = makeCoordinator()
        let serverA = makeServer(id: "sha256:lookup-a", name: "A")
        coordinator.serverStore.addOrUpdate(serverA)
        await coordinator.switchToTestServer(serverA)

        coordinator._getSessionRecordForTesting = { _, _ in throw APIError.server(status: 404, message: "Not found") }
        guard case .notFound = await coordinator.lookupSession(id: "gone") else {
            Issue.record("A 404 means the server has no such session")
            return
        }

        coordinator._getSessionRecordForTesting = { _, _ in throw URLError(.timedOut) }
        guard case .unreachable = await coordinator.lookupSession(id: "gone") else {
            Issue.record("A timeout means the session may still exist")
            return
        }
    }

    // MARK: - Push Navigation

    @Test func pushNavigationSwitchesServerForCrossServerSession() async {
        let (coordinator, _) = makeCoordinator()
        let serverA = makeServer(id: "sha256:push-a", name: "A")
        let serverB = makeServer(id: "sha256:push-b", name: "B")

        coordinator.serverStore.addOrUpdate(serverA)
        coordinator.serverStore.addOrUpdate(serverB)

        // Session lives on server A
        await coordinator.switchToTestServer(serverA)
        coordinator.activeConnection.sessionStore.upsert(makeTestSession(id: "s-push-target", name: "Target"))

        // Switch to server B (simulate user looking at different server)
        await coordinator.switchToTestServer(serverB)
        #expect(coordinator.activeServerId == "sha256:push-b")

        // Push notification arrives for session on server A — find and switch
        if let found = coordinator.findSession(id: "s-push-target") {
            await coordinator.switchToTestServer(found.serverId)
            found.connection.sessionStore.activeSessionId = "s-push-target"
        }

        #expect(coordinator.activeServerId == "sha256:push-a")
        #expect(coordinator.activeConnection.sessionStore.activeSessionId == "s-push-target")
    }

    // MARK: - Connection Pool

    @Test func prepareInactiveConnectionsCreatesConnectionsForAllServersWithoutOpeningStreams() async {
        let (coordinator, _) = makeCoordinator()
        let serverA = makeServer(id: "sha256:pool-a", name: "A")
        let serverB = makeServer(id: "sha256:pool-b", name: "B")

        coordinator.serverStore.addOrUpdate(serverA)
        coordinator.serverStore.addOrUpdate(serverB)

        // Before connecting, only the switched-to server has a connection
        await coordinator.switchToTestServer(serverA)
        #expect(coordinator.connections.count == 1)

        // Preparing the inactive servers creates their connections without opening startup sockets.
        await coordinator.prepareInactiveConnectionsReady(excluding: serverA.id)
        #expect(coordinator.connections.count == 2)
        #expect(coordinator.connections["sha256:pool-a"] != nil)
        #expect(coordinator.connections["sha256:pool-b"] != nil)
        #expect(coordinator.connections["sha256:pool-a"]?.wsClient?.status == .disconnected)
        #expect(coordinator.connections["sha256:pool-b"]?.wsClient?.status == .disconnected)
    }

    @Test func ensureConnectionReconfiguresExistingConnectionAfterRepair() async {
        let (coordinator, _) = makeCoordinator()
        let original = makeServer(
            id: "sha256:repair-test",
            name: "Studio",
            host: "old.tail00000.ts.net",
            scheme: .https,
            tlsFingerprint: "sha256:oldtls"
        )
        let repaired = makeServer(
            id: "sha256:repair-test",
            name: "Studio",
            host: "new.tail11111.ts.net",
            scheme: .https,
            tlsFingerprint: "sha256:newtls"
        )

        coordinator.serverStore.addOrUpdate(original)
        let connection = await coordinator.ensureTestConnectionReady(for: original)
        #expect(await connection.apiClient?.baseURL.absoluteString == "https://old.tail00000.ts.net:7749")

        coordinator.serverStore.addOrUpdate(repaired)
        let repairedConnection = await coordinator.ensureTestConnectionReady(for: repaired)

        #expect(repairedConnection === connection)
        #expect(repairedConnection.credentials == repaired.credentials)
        #expect(await repairedConnection.apiClient?.baseURL.absoluteString == "https://new.tail11111.ts.net:7749")
    }

    // MARK: - refreshAllServers ensures connections

    @Test func refreshAllServersCreatesConnectionsBeforeIterating() async {
        let (coordinator, _) = makeCoordinator()
        let serverA = makeServer(id: "sha256:refresh-a", name: "A")
        let serverB = makeServer(id: "sha256:refresh-b", name: "B")

        coordinator.serverStore.addOrUpdate(serverA)
        coordinator.serverStore.addOrUpdate(serverB)

        // No connections exist yet: nothing has switched to or prepared either server.
        #expect(coordinator.connections.isEmpty)

        // refreshAllServers prepares a connection for each server through ensureConnectionReady.
        await coordinator.refreshAllServers()

        #expect(coordinator.connections.count == 2)
        #expect(coordinator.connections["sha256:refresh-a"] != nil)
        #expect(coordinator.connections["sha256:refresh-b"] != nil)
    }

    @Test func refreshAllServersCoalescesConcurrentCalls() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:coalesce", name: "Studio")

        coordinator.serverStore.addOrUpdate(server)
        await coordinator.ensureTestConnectionReady(for: server)

        // Launch two concurrent refreshes
        async let refresh1: Void = coordinator.refreshAllServers()
        async let refresh2: Void = coordinator.refreshAllServers()

        // Both should complete without crash or deadlock
        _ = await (refresh1, refresh2)

        // Connection should still exist and be valid
        #expect(coordinator.connections["sha256:coalesce"] != nil)
    }

    @Test func directCatalogConsumerCoalescesWithSelectedServerRefreshIncludingEmptyCatalog() async throws {
        defer { TestURLProtocol.handler = nil }

        let (coordinator, _) = makeCoordinator()
        let serverA = makeServer(id: "sha256:refresh-one-a", name: "A", host: "server-a.test")
        let serverB = makeServer(id: "sha256:refresh-one-b", name: "B", host: "server-b.test")
        coordinator.serverStore.addOrUpdate(serverA)
        coordinator.serverStore.addOrUpdate(serverB)

        let connectionA = await coordinator.ensureTestConnectionReady(for: serverA)
        let connectionB = await coordinator.ensureTestConnectionReady(for: serverB)
        connectionA.setAPIClientForTesting(try makeTestAPIClient(host: "server-a.test"))
        connectionB.setAPIClientForTesting(try makeTestAPIClient(host: "server-b.test"))
        connectionA.setSplitStreamCapabilitiesForTesting()
        connectionB.setSplitStreamCapabilitiesForTesting()

        let requestLog = CoordinatorRequestLog()
        let requestGate = CoordinatorRequestGate()
        var refreshEvents: [String] = []
        connectionB._onRefreshEventForTesting = { message, _, _ in
            refreshEvents.append(message)
        }
        TestURLProtocol.handler = { request in
            requestLog.append(request)
            requestGate.blockFirstWorkspaceRequestIfNeeded(request)

            let body = switch request.url?.path {
            case "/workspaces":
                #"{"serverNow":1700000000000,"workspaces":[],"summaries":[]}"#
            case "/skills":
                #"{"skills":[]}"#
            case "/sessions/recent":
                #"{"sessions":[]}"#
            default:
                #"{}"#
            }
            let response = (try #require(HTTPURLResponse(
                url: request.url ?? URL(string: "http://server-b.test")!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )))
            return (Data(body.utf8), response)
        }

        // Models invite bootstrap or WorkspaceListViewController starting a catalog-only
        // refresh just before the selected-server inbox starts its full refresh.
        let firstRefresh = Task { await connectionB.refreshWorkspaceCatalog(force: true) }
        #expect(await requestLog.waitForCount(path: "/workspaces", expected: 1))

        let secondRefresh = Task { await coordinator.refreshServer(serverB.id, force: true) }
        for _ in 0..<50 where !refreshEvents.contains("workspace_catalog.coalesced") {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(refreshEvents.contains("workspace_catalog.coalesced"))
        requestGate.releaseFirstWorkspaceRequest()

        await firstRefresh.value
        await secondRefresh.value

        let hosts = requestLog.hosts()
        #expect(!hosts.isEmpty)
        #expect(hosts.allSatisfy { $0 == "server-b.test" })
        #expect(requestLog.count(path: "/workspaces") == 1)
        #expect(requestLog.count(path: "/skills") == 1)
        #expect(requestLog.count(path: "/sessions/recent") == 1)
        #expect(connectionB.workspaceStore.isLoaded)
        #expect(!connectionB.workspaceStore.lastSyncFailed)
        #expect(!connectionB.sessionStore.lastSyncFailed)
    }

    @Test func refreshServerKeepsFailedUnloadedCatalogDistinctFromSuccessfulEmptySessions() async throws {
        defer { TestURLProtocol.handler = nil }

        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:refresh-failed-catalog", name: "Unavailable", host: "failed.test")
        coordinator.serverStore.addOrUpdate(server)

        let connection = await coordinator.ensureTestConnectionReady(for: server)
        connection.setAPIClientForTesting(try makeTestAPIClient(host: "failed.test"))
        connection.setSplitStreamCapabilitiesForTesting()

        let requestLog = CoordinatorRequestLog()
        TestURLProtocol.handler = { request in
            requestLog.append(request)

            let statusCode: Int
            let body: String
            switch request.url?.path {
            case "/workspaces":
                statusCode = 503
                body = #"{"error":"catalog unavailable"}"#
            case "/skills":
                statusCode = 200
                body = #"{"skills":[]}"#
            case "/sessions/recent":
                statusCode = 200
                body = #"{"sessions":[]}"#
            default:
                statusCode = 404
                body = #"{}"#
            }
            let response = (try #require(HTTPURLResponse(
                url: request.url ?? URL(string: "http://failed.test")!,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )))
            return (Data(body.utf8), response)
        }

        await coordinator.refreshServer(server.id, force: true)

        #expect(requestLog.count(path: "/workspaces") == 2, "An unloaded failed catalog gets one session-path retry")
        #expect(requestLog.count(path: "/skills") == 2)
        #expect(requestLog.count(path: "/sessions/recent") == 1)
        #expect(!connection.workspaceStore.isLoaded)
        #expect(connection.workspaceStore.workspaces.isEmpty)
        #expect(connection.workspaceStore.lastSyncFailed)
        #expect(!connection.sessionStore.lastSyncFailed)
        #expect(connection.sessionStore.listProjectionSessions.isEmpty)
    }

    @Test func refreshServerDoesNotMarkSyncFailedWithoutAPIClient() async {
        let (coordinator, _) = makeCoordinator()
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            throw URLError(.notConnectedToInternet)
        }
        let server = makeServer(id: "sha256:refresh-no-api", name: "Unavailable")
        coordinator.serverStore.addOrUpdate(server)

        let connection = await coordinator.ensureTestConnectionReady(for: server)
        connection.setAPIClientForTesting(nil)

        await coordinator.refreshServer(server.id, force: true)

        #expect(connection.apiClient == nil)
        #expect(!connection.workspaceStore.lastSyncFailed)
        #expect(!connection.sessionStore.lastSyncFailed)
    }

    @Test func retryServerConnectionDoesNotMarkSyncFailedWithoutAPIClient() async {
        let (coordinator, _) = makeCoordinator()
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            throw URLError(.notConnectedToInternet)
        }
        let server = makeServer(id: "sha256:retry-no-api", name: "Unavailable")
        coordinator.serverStore.addOrUpdate(server)

        let connection = await coordinator.ensureTestConnectionReady(for: server)
        connection.setAPIClientForTesting(nil)

        await coordinator.retryServerConnection(server.id)

        #expect(connection.apiClient == nil)
        #expect(!connection.workspaceStore.lastSyncFailed)
        #expect(!connection.sessionStore.lastSyncFailed)
    }

    // MARK: - LAN Discovery Integration

    @Test func lanDiscoveryUpdatesMatchingConnectionAndFallsBackWhenMissing() async {
        let (coordinator, _) = makeCoordinator()

        let lanServer = makeServer(
            id: "sha256:SERVERFINGERPRINTABCDEF",
            name: "LAN",
            host: "my-server.tail00000.ts.net",
            scheme: .https,
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )
        let otherServer = makeServer(
            id: "sha256:OTHERSERVERFINGERPRINT",
            name: "Other",
            host: "other.tail00000.ts.net",
            scheme: .https,
            tlsFingerprint: "sha256:OTHERTLSFINGERPRINT"
        )

        coordinator.serverStore.addOrUpdate(lanServer)
        coordinator.serverStore.addOrUpdate(otherServer)

        let lanConnection = await coordinator.ensureTestConnectionReady(for: lanServer)
        let otherConnection = await coordinator.ensureTestConnectionReady(for: otherServer)

        #expect(lanConnection.transportPath == .paired)
        #expect(otherConnection.transportPath == .paired)

        await coordinator._applyLANDiscoveryForTesting([
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "SERVERFINGERPRINT",
                tlsCertFingerprintPrefix: "TLSFINGERPRINT"
            ),
        ])

        #expect(lanConnection.transportPath == .lan)
        #expect(otherConnection.transportPath == .paired)

        await coordinator._applyLANDiscoveryForTesting([])
        // Demotion rebuilds the paired route asynchronously, as in production.
        #expect(await waitForMainActorCondition {
            lanConnection.transportPath == .paired && !lanConnection.route.isTransportDemoting
        })

        #expect(lanConnection.transportPath == .paired)
        #expect(otherConnection.transportPath == .paired)
    }

    @Test func lanDiscoveryPrefersCandidateThatPassesTLSPinValidation() async {
        let (coordinator, _) = makeCoordinator()

        // Use an IP-based host so HTTPS hostname preservation doesn't
        // replace the discovered LAN IP in the URL (hostname-based hosts
        // keep the paired hostname for TLS CN/SAN compat).
        let server = makeServer(
            id: "sha256:SERVERFINGERPRINTABCDEF",
            name: "LAN",
            host: "10.0.0.1",
            scheme: .https,
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )

        coordinator.serverStore.addOrUpdate(server)
        let connection = await coordinator.ensureTestConnectionReady(for: server)

        await coordinator._applyLANDiscoveryForTesting([
            LANDiscoveredEndpoint(
                host: "192.168.1.10",
                port: 7749,
                serverFingerprintPrefix: "SERVERFINGERPRINT",
                tlsCertFingerprintPrefix: "WRONGTLS"
            ),
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "SERVERFINGERPRINT",
                tlsCertFingerprintPrefix: "TLSFINGERPRINT"
            ),
        ])

        #expect(connection.transportPath == .lan)
        #expect(await connection.apiClient?.baseURL.absoluteString == "https://192.168.1.42:7749")
    }

    @Test func lanDiscoveryPrefersMoreSpecificFingerprintCandidate() async {
        let (coordinator, _) = makeCoordinator()

        // Use an IP-based host so HTTPS hostname preservation doesn't
        // replace the discovered LAN IP in the URL.
        let server = makeServer(
            id: "sha256:SERVERFINGERPRINTABCDEF",
            name: "LAN",
            host: "10.0.0.1",
            scheme: .https,
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )

        coordinator.serverStore.addOrUpdate(server)
        let connection = await coordinator.ensureTestConnectionReady(for: server)

        await coordinator._applyLANDiscoveryForTesting([
            LANDiscoveredEndpoint(
                host: "192.168.1.10",
                port: 7749,
                serverFingerprintPrefix: "SERVER",
                tlsCertFingerprintPrefix: nil
            ),
        ])

        #expect(connection.transportPath == .lan)
        #expect(await connection.apiClient?.baseURL.absoluteString == "https://192.168.1.10:7749")

        await coordinator._applyLANDiscoveryForTesting([
            LANDiscoveredEndpoint(
                host: "192.168.1.10",
                port: 7749,
                serverFingerprintPrefix: "SERVER",
                tlsCertFingerprintPrefix: nil
            ),
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "SERVERFINGERPRINT",
                tlsCertFingerprintPrefix: "TLSFINGERPRINT"
            ),
        ])

        #expect(connection.transportPath == .lan)
        #expect(await connection.apiClient?.baseURL.absoluteString == "https://192.168.1.42:7749")
    }

    // MARK: - Workspace Store Order

    @Test func workspaceServerOrderMatchesServerStore() async {
        let (coordinator, _) = makeCoordinator()
        let serverA = makeServer(id: "sha256:order-a", name: "A")
        let serverB = makeServer(id: "sha256:order-b", name: "B")

        coordinator.serverStore.addOrUpdate(serverA)
        coordinator.serverStore.addOrUpdate(serverB)
        await coordinator.switchToTestServer(serverA)

        coordinator.activeConnection.workspaceStore.serverOrder = coordinator.serverStore.servers.map(\.id)

        let order = coordinator.activeConnection.workspaceStore.serverOrder
        #expect(order.contains("sha256:order-a"))
        #expect(order.contains("sha256:order-b"))
    }

    // MARK: - Tailnet route

    @Test func tailnetRouteChangeRebuildsOnlyPairedTailnetServers() async {
        let (coordinator, _) = makeCoordinator()
        let tailnet = makeServer(id: "sha256:tailnet-route", name: "Tailnet", host: "studio.tail1234.ts.net")
        let publicHost = makeServer(id: "sha256:public-route", name: "Public", host: "oppi.example.com")
        coordinator.serverStore.addOrUpdate(tailnet)
        coordinator.serverStore.addOrUpdate(publicHost)
        var builtHosts: [String] = []
        coordinator._apiClientFactoryForTesting = { environment, observer in
            builtHosts.append(environment.baseURL.host() ?? "")
            return APIClient(environment: environment, availabilityObserver: observer)
        }

        await coordinator.handleTailnetRouteChange()

        #expect(builtHosts == ["studio.tail1234.ts.net"])
    }

    @Test func withdrawnTailnetRouteFailureClearsConnectedBadge() async throws {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:badge-tailnet", name: "Studio", host: "studio.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(server)
        let oldProxy = TunnelRoute.proxy(for: .tailnet)
        let oldGeneration = TunnelRoute.generation(for: .tailnet)
        defer { TunnelRoute.publish(oldProxy, generation: oldGeneration, for: .tailnet) }
        TunnelRoute.publish(
            TunnelSOCKSProxy.tailnet(host: "127.0.0.1", port: 1080, credential: "fixture"),
            generation: 61,
            for: .tailnet
        )

        let connection = coordinator.activatePairedServerShell(server)
        connection.route.prepareTailnetProxy = { }
        connection.route.rebuildRetrySleep = { _ in throw CancellationError() }
        defer {
            connection.route.endRebuildRetryForRemoval()
            connection.disconnectStream()
            connection.disconnectAppEventStream()
        }
        #expect(await coordinator.ensureConnectionReady(for: server) === connection)
        connection.workspaceStore.markSyncSucceeded()
        connection.sessionStore.markSyncSucceeded()
        #expect(connection.apiClient != nil)
        #expect(connection.availability == .connected)
        #expect(connection.workspaceStore.freshnessState(forServer: server.id) == .live)
        #expect(HostSwitcherBadgeState.make(for: server, coordinator: coordinator) == .connected)

        TunnelRoute.publish(nil, generation: 62, for: .tailnet)
        coordinator._serverInfoBootstrapForTesting = { _, _ in throw URLError(.timedOut) }
        await coordinator.handleTailnetRouteChange()

        #expect(connection.apiClient == nil)
        #expect(connection.workspaceStore.freshnessState(forServer: server.id) == .live)
        #expect(connection.availability == .offline)
        #expect(HostSwitcherBadgeState.make(for: server, coordinator: coordinator) == .disconnected)
    }

    @Test func tailnetRouteChangeKeepsLANAndCurrentGenerationConnections() async {
        let (coordinator, _) = makeCoordinator()
        let lan = makeServer(id: "sha256:lan-route-generation", name: "LAN", host: "lan.tail1234.ts.net")
        let socks = makeServer(id: "sha256:socks-route-generation", name: "SOCKS", host: "socks.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(lan)
        coordinator.serverStore.addOrUpdate(socks)
        let oldProxy = TunnelRoute.proxy(for: .tailnet)
        let oldGeneration = TunnelRoute.generation(for: .tailnet)
        defer { TunnelRoute.publish(oldProxy, generation: oldGeneration, for: .tailnet) }
        TunnelRoute.publish(TunnelSOCKSProxy.tailnet(host: "127.0.0.1", port: 1080, credential: "fixture"), generation: 42, for: .tailnet)
        coordinator._initialLANEndpointForTesting = { id in
            id == lan.id ? LANDiscoveredEndpoint(host: "192.168.1.42", port: 7749, serverFingerprintPrefix: "lan-route-generation", tlsCertFingerprintPrefix: nil) : nil
        }
        var builds = 0
        coordinator._apiClientFactoryForTesting = { environment, observer in
            builds += 1
            return APIClient(environment: environment, availabilityObserver: observer)
        }
        let lanConnection = await coordinator.ensureConnectionReady(for: lan)
        let socksConnection = await coordinator.ensureConnectionReady(for: socks)
        #expect(lanConnection.transportPath == .lan)
        #expect(socksConnection.route.configuredSOCKSGeneration == 42)
        let lanSocket = lanConnection.wsClient
        let socksSocket = socksConnection.wsClient
        let priorBuilds = builds
        await coordinator.handleTailnetRouteChange()
        #expect(builds == priorBuilds)
        #expect(lanConnection.wsClient === lanSocket)
        #expect(socksConnection.wsClient === socksSocket)
        lanConnection.disconnectAppEventStream()
        socksConnection.disconnectAppEventStream()
    }

    /// The first netmap after sign-in teaches a Headscale suffix while the node
    /// runs. The route notification moves the Headscale-named server onto the
    /// node's route without failover and leaves every other connection alone.
    @Test func learnedSuffixRebuildsOnlyTheHeadscaleNamedServer() async throws {
        let (coordinator, _) = makeCoordinator()
        let headscale = makeServer(id: "sha256:headscale-suffix", name: "Headscale", host: "mac.oppi.test")
        let socks = makeServer(id: "sha256:socks-suffix", name: "SOCKS", host: "socks.tail1234.ts.net")
        let lan = makeServer(id: "sha256:lan-suffix", name: "LAN", host: "lan.tail1234.ts.net")
        let publicHost = makeServer(id: "sha256:public-suffix", name: "Public", host: "oppi.example.com")
        for server in [headscale, socks, lan, publicHost] { coordinator.serverStore.addOrUpdate(server) }
        let oldProxy = TunnelRoute.proxy(for: .tailnet)
        let oldGeneration = TunnelRoute.generation(for: .tailnet)
        defer { TunnelRoute.publish(oldProxy, generation: oldGeneration, for: .tailnet) }
        TunnelRoute.publish(TunnelSOCKSProxy.tailnet(host: "127.0.0.1", port: 1080, credential: "fixture"), generation: 43, for: .tailnet)
        coordinator._initialLANEndpointForTesting = { id in
            id == lan.id ? LANDiscoveredEndpoint(host: "192.168.1.43", port: 7749, serverFingerprintPrefix: "lan-suffix", tlsCertFingerprintPrefix: nil) : nil
        }
        var builtHosts: [String] = []
        coordinator._apiClientFactoryForTesting = { environment, observer in
            builtHosts.append(environment.baseURL.host() ?? "")
            return APIClient(environment: environment, availabilityObserver: observer)
        }

        let connections = await TailnetHostMatch.$_currentForTesting.withValue(.tailscale) {
            var connections: [ServerConnection] = []
            for server in [headscale, socks, lan, publicHost] {
                connections.append(await coordinator.ensureConnectionReady(for: server))
            }
            return connections
        }
        defer { for connection in connections { connection.disconnectAppEventStream() } }
        let (headscaleConnection, socksConnection, lanConnection, publicConnection) =
            (connections[0], connections[1], connections[2], connections[3])
        #expect(headscaleConnection.apiClient?.tunnelRoute == .direct, "nothing learned yet")
        #expect(lanConnection.transportPath == .lan)
        #expect(socksConnection.route.configuredSOCKSGeneration == 43)
        let sockets = connections.map(\.wsClient)
        builtHosts = []

        await TailnetHostMatch.$_currentForTesting.withValue(TailnetHostMatch(learnedSuffix: "oppi.test")) {
            await coordinator.handleTailnetRouteChange()
            #expect(!headscaleConnection.route.needsTunnelRouteRebuild)
        }

        #expect(builtHosts == ["mac.oppi.test"])
        let route = try #require(headscaleConnection.apiClient?.tunnelRoute)
        #expect(route.generation == 43)
        #expect(route.matchDomains == ["oppi.test"])
        #expect(!route.allowFailover)
        #expect(socksConnection.wsClient === sockets[1])
        #expect(lanConnection.wsClient === sockets[2])
        #expect(publicConnection.wsClient === sockets[3])
    }

    /// A control-server switch forgets the suffix, and Headscale can turn
    /// MagicDNS off while the node runs. A Headscale server left on the proxy
    /// route has no failover, so the notification must move it back to the
    /// direct route even though its name no longer matches.
    @Test func clearedSuffixRebuildsTheHeadscaleServerOntoTheDirectRoute() async throws {
        let (coordinator, _) = makeCoordinator()
        let headscale = makeServer(id: "sha256:headscale-cleared", name: "Headscale", host: "mac.oppi.test")
        let publicHost = makeServer(id: "sha256:public-cleared", name: "Public", host: "oppi.example.com")
        for server in [headscale, publicHost] { coordinator.serverStore.addOrUpdate(server) }
        let oldProxy = TunnelRoute.proxy(for: .tailnet)
        let oldGeneration = TunnelRoute.generation(for: .tailnet)
        defer { TunnelRoute.publish(oldProxy, generation: oldGeneration, for: .tailnet) }
        TunnelRoute.publish(TunnelSOCKSProxy.tailnet(host: "127.0.0.1", port: 1080, credential: "fixture"), generation: 44, for: .tailnet)
        var builtHosts: [String] = []
        coordinator._apiClientFactoryForTesting = { environment, observer in
            builtHosts.append(environment.baseURL.host() ?? "")
            return APIClient(environment: environment, availabilityObserver: observer)
        }

        let (headscaleConnection, publicConnection) = await TailnetHostMatch.$_currentForTesting.withValue(
            TailnetHostMatch(learnedSuffix: "oppi.test")
        ) {
            (await coordinator.ensureConnectionReady(for: headscale), await coordinator.ensureConnectionReady(for: publicHost))
        }
        defer { for connection in [headscaleConnection, publicConnection] { connection.disconnectAppEventStream() } }
        #expect(headscaleConnection.route.configuredTunnelRoute.matchDomains == ["oppi.test"])
        let publicSocket = publicConnection.wsClient
        builtHosts = []

        await TailnetHostMatch.$_currentForTesting.withValue(.tailscale) {
            await coordinator.handleTailnetRouteChange()
            #expect(!headscaleConnection.route.needsTunnelRouteRebuild)
        }

        #expect(builtHosts == ["mac.oppi.test"])
        let route = try #require(headscaleConnection.apiClient?.tunnelRoute)
        #expect(route == .direct)
        #expect(publicConnection.wsClient === publicSocket)
    }

    @Test func routeNotificationDuringBootstrapConvergesHTTPAndBothStreams() async throws {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:route-convergence", name: "Convergence", host: "studio.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(server)
        let connection = coordinator.activatePairedServerShell(server)
        connection.route.prepareTailnetProxy = { }
        connection._appEventWebSocketFactoryForTesting = { _ in
            PersistentWebSocketTransport(
                identity: connection,
                resume: {}, receive: { throw CancellationError() },
                sendPing: { $0(nil) }, cancel: { _, _ in },
                state: { .running }, response: { nil }, closeCode: { .invalid }
            )
        }
        let original = (proxy: TunnelRoute.proxy(for: .tailnet), generation: TunnelRoute.generation(for: .tailnet))
        defer {
            connection._appEventWebSocketFactoryForTesting = nil
            connection.disconnectAppEventStream()
            connection.disconnectStream()
            TunnelRoute.publish(original.proxy, generation: original.generation, for: .tailnet)
        }
        let proxy = TunnelSOCKSProxy.tailnet(host: "127.0.0.1", port: 1080, credential: "fixture")
        TunnelRoute.publish(proxy, generation: 51, for: .tailnet)
        var attemptedGenerations: [UInt64] = []
        coordinator._serverInfoBootstrapForTesting = { client, _ in
            attemptedGenerations.append(client.tunnelRoute.generation)
            if attemptedGenerations.count == 1 {
                TunnelRoute.publish(proxy, generation: 52, for: .tailnet)
                await coordinator.handleTailnetRouteChange()
            }
            return successfulServerInfo(appEvents: true)
        }

        let prepared = await coordinator.ensureConnectionReady(for: server)
        let api = try #require(prepared.apiClient)
        #expect(prepared === connection)
        #expect(attemptedGenerations == [51, 52])
        #expect(api.tunnelRoute.generation == 52)
        #expect(prepared.wsClient?.tunnelRoute == api.tunnelRoute)
        #expect(prepared.appEventStreamCoordinator.tunnelRoute == api.tunnelRoute)
        #expect(!prepared.route.needsTunnelRouteRebuild)
    }

    @Test func verifiedDiscoveryBeforePathClassificationLogsOnceWhenPathBecomesLocal() {
        let discovery = LANDiscovery(browsesBonjour: false)
        let (coordinator, _) = makeCoordinator(lanDiscovery: discovery)
        let server = makeServer(id: "sha256:discovery-before-path", name: "Discovery", host: "studio.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(server)
        var path = "unknown"
        coordinator.networkPathType = { path }
        var latencies: [Double] = []
        var recordedPaths: [String] = []
        coordinator.recordLANDiscoveryLatency = { latency, path in
            latencies.append(latency)
            recordedPaths.append(path)
        }
        coordinator.startLANDiscovery()
        defer { discovery.stop() }
        discovery.publishForTesting([LANDiscoveredEndpoint(
            host: "192.168.1.42", port: 7749,
            serverFingerprintPrefix: "discovery-before-path", tlsCertFingerprintPrefix: nil
        )])
        #expect(latencies.isEmpty)
        path = "wifi"
        coordinator._handleNetworkPathStateForTesting(signature: "wifi:en0", isSatisfied: true)
        coordinator._handleNetworkPathStateForTesting(signature: "wifi:en0", isSatisfied: true)
        #expect(latencies.count == 1)
        #expect(latencies.allSatisfy { $0 >= 0 })
        #expect(recordedPaths == ["wifi"])
    }

    @Test func coldPreparationWaitsForBonjourAndUsesLANOnItsFirstCandidatePass() async {
        let discovery = LANDiscovery(browsesBonjour: false)
        let (coordinator, _) = makeCoordinator(lanDiscovery: discovery)
        let server = makeServer(id: "sha256:cold-lan-first", name: "Cold", host: "studio.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(server)
        coordinator._initialLANEndpointForTesting = nil
        let gate = CoordinatorPreparationGate()
        coordinator.initialLANDiscoveryDeadline = { .init(wait: { await gate.suspendPreparation() }) }
        var hosts: [String] = []
        coordinator._serverInfoBootstrapForTesting = { client, _ in
            hosts.append(await client.baseURL.host ?? "")
            return successfulServerInfo()
        }
        let preparation = Task { await coordinator.ensureConnectionReady(for: server) }
        await gate.waitUntilStarted()
        #expect(hosts.isEmpty)
        discovery.publishForTesting([LANDiscoveredEndpoint(
            host: "192.168.1.42", port: 7749,
            serverFingerprintPrefix: "cold-lan-first", tlsCertFingerprintPrefix: nil
        )])
        let connection = await preparation.value
        await gate.release()
        #expect(hosts == ["192.168.1.42"])
        #expect(connection.transportPath == .lan)
        discovery.stop()
        await connection.route.setDiscoveredLANEndpoint(nil)?.value
        connection.disconnectStream()
        connection.disconnectAppEventStream()
    }

    // MARK: - Setup retry

    @Test func tailnetRouteChangeDuringFirstSetupRetriesAfterItFails() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:route-mid-setup", name: "Mid", host: "studio.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(server)
        coordinator.activatePairedServerShell(server)
        let gate = CoordinatorPreparationGate()
        var attempts = 0
        coordinator._initialLANEndpointForTesting = { _ in
            attempts += 1
            if attempts == 1 { await gate.suspendPreparation() }
            return nil
        }
        var bootstrapCalls = 0
        let info = successfulServerInfo()
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            bootstrapCalls += 1
            if bootstrapCalls == 1 { throw URLError(.timedOut) }
            return info
        }

        let setup = Task { await coordinator.prepareSelectedServerShell(for: server) }
        await gate.waitUntilStarted()
        await coordinator.handleTailnetRouteChange()
        await gate.release()
        await setup.value

        #expect(bootstrapCalls == 2, "the route change must schedule a second setup pass")
        #expect(coordinator.connection(for: server.id)?.apiClient != nil)
        coordinator.connection(for: server.id)?.disconnectAppEventStream()
    }

    @Test func failedFirstSetupRetriesWithBackoffUntilItSucceeds() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:setup-backoff", name: "Backoff", host: "studio.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(server)
        coordinator.activatePairedServerShell(server)
        let clock = ManualRetryClock()
        coordinator.initialSetupRetrySleep = { try await clock.sleep($0) }
        coordinator.sceneDidBecomeActive()
        let thirdAttempt = CoordinatorPreparationGate()
        var bootstrapCalls = 0
        let info = successfulServerInfo()
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            bootstrapCalls += 1
            if bootstrapCalls < 3 { throw URLError(.timedOut) }
            await thirdAttempt.suspendPreparation()
            return info
        }

        await coordinator.prepareSelectedServerShell(for: server)
        #expect(bootstrapCalls == 1)
        #expect(coordinator.connection(for: server.id)?.apiClient == nil)

        #expect(await clock.waitForSleepers(1))
        await clock.fire()
        #expect(await clock.waitForSleepers(1))
        #expect(bootstrapCalls == 2)
        await clock.fire()
        await thirdAttempt.waitUntilStarted()
        await thirdAttempt.release()
        for _ in 0..<2_000 where coordinator.connection(for: server.id)?.apiClient == nil {
            await Task.yield()
        }

        #expect(coordinator.connection(for: server.id)?.apiClient != nil)
        #expect(await clock.delays == [.seconds(1), .seconds(2)])
        #expect(bootstrapCalls == 3)
        #expect(await clock.pendingCount == 0, "success must end the retry loop")
        coordinator.connection(for: server.id)?.disconnectAppEventStream()
    }

    /// A sleeping server takes 36–80 s to answer. In the foreground the setup
    /// retries keep a short wait, so the first pass after the server wakes
    /// connects within the cap of its waking, with no tap.
    @Test func aServerThatAnswersOnlyAfterFortySecondsConnectsWithinTheForegroundCap() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:setup-cold-wake", name: "Sleepy", host: "studio.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(server)
        coordinator.activatePairedServerShell(server)
        let clock = ManualRetryClock()
        coordinator.initialSetupRetrySleep = { try await clock.sleep($0) }
        coordinator.sceneDidBecomeActive()
        // Time passes only in the retry waits; the server answers from 40 s on.
        var now = Duration.zero
        let wakesAt = Duration.seconds(40)
        var connectedAt: Duration?
        let info = successfulServerInfo()
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            guard now >= wakesAt else { throw URLError(.timedOut) }
            connectedAt = now
            return info
        }

        await coordinator.prepareSelectedServerShell(for: server)
        var retries = 0
        while coordinator.connection(for: server.id)?.apiClient == nil, retries < 100 {
            guard await clock.waitForSleepers(1), let wait = await clock.delays.last else { break }
            now += wait
            await clock.fire()
            retries += 1
            // The pass this wait started connects, or arms the next wait.
            for _ in 0..<2_500 {
                if coordinator.connection(for: server.id)?.apiClient != nil { break }
                if await clock.pendingCount > 0 { break }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }

        #expect(coordinator.connection(for: server.id)?.apiClient != nil, "the server must connect with no tap")
        let waits = await clock.delays
        #expect(waits.allSatisfy { $0 <= .seconds(2) }, "foreground waits stay short: \(waits)")
        #expect(connectedAt.map { $0 - wakesAt <= .seconds(2) } == true, "connected at \(String(describing: connectedAt))")
        coordinator.sceneDidResignActive()
        coordinator.connection(for: server.id)?.disconnectAppEventStream()
    }

    /// Past its 90 s to wake, a server that never answered drops the waking
    /// words, but an active scene keeps retrying at the foreground cap instead
    /// of the ladder's 30 s. Only going inactive restores the full backoff.
    @Test func aServerThatStaysAsleepPastItsWakeWindowKeepsForegroundRetriesShort() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:setup-stays-asleep", name: "Sleepy", host: "studio.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(server)
        let connection = coordinator.activatePairedServerShell(server)
        let clock = ManualRetryClock()
        coordinator.initialSetupRetrySleep = { try await clock.sleep($0) }
        let windowClock = ManualRetryClock()
        connection.route.wake.sleep = { try await windowClock.sleep($0) }
        coordinator.sceneDidBecomeActive()
        coordinator._serverInfoBootstrapForTesting = { _, _ in throw URLError(.timedOut) }

        await coordinator.prepareSelectedServerShell(for: server)
        #expect(connection.availability == .waking(serverName: "Sleepy"))
        #expect(connection.availability.unavailableTitle == "Connecting to Sleepy… (waking up)")
        // Five retries inside the window: each waits the cap at most.
        #expect(await clock.waitForSleepers(1))
        for retry in 1...5 {
            await clock.fire()
            #expect(await clock.waitForSleepers(1), "retry \(retry) armed the next wait")
        }
        #expect(await clock.delays.allSatisfy { $0 <= ServerWakeWindow.retryCap })

        // No answer in the first seconds: the server is offline, and stays so through the retries.
        #expect(await windowClock.delays == [ServerWakeWindow.wordsLength])
        await windowClock.fire()
        #expect(await waitUntilOnMain { connection.availability == .offline })
        #expect(HostSwitcherBadgeState.make(for: server, coordinator: coordinator) == .disconnected)
        #expect(connection.route.wake.isWaking, "retries stay quick")
        // The window runs out: the foreground cap stays.
        #expect(await windowClock.waitForSleepers(1))
        #expect(await windowClock.delays.last == ServerWakeWindow.length - ServerWakeWindow.wordsLength)
        await windowClock.fire()
        #expect(await waitUntilOnMain { !connection.route.wake.isWaking })
        #expect(connection.availability == .offline, "whatever the timer still tries")
        await clock.fire()
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.delays.last == ServerWakeWindow.foregroundRetryCap)

        // A new foreground gives the server a new window.
        coordinator.sceneDidResignActive()
        #expect(await clock.waitForCancelled(1))
        coordinator.sceneDidBecomeActive()
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.delays.last == ServerWakeWindow.foregroundRetryCap, "a resumed wait is capped too")
        await clock.fire()
        #expect(await waitUntilOnMain { connection.route.wake.isWaking })
        coordinator.sceneDidResignActive()
    }

    @Test func setupRetryDelayDoublesFromOneSecondAndCapsAtThirty() {
        let delays = (0..<8).map { ServerRouteController.setupRetryDelay(attempt: $0) }
        #expect(delays == [1, 2, 4, 8, 16, 30, 30, 30].map { Duration.seconds($0) })
    }

    @Test(arguments: [SetupRetryFailure.unauthorized, .forbidden, .refreshRejected])
    func rejectedSetupIsNeverRetried(_ failure: SetupRetryFailure) async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:setup-rejected", name: "Rejected", host: "studio.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(server)
        coordinator.activatePairedServerShell(server)
        let clock = ManualRetryClock()
        coordinator.initialSetupRetrySleep = { try await clock.sleep($0) }
        coordinator.sceneDidBecomeActive()
        var bootstrapCalls = 0
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            bootstrapCalls += 1
            throw failure.error
        }

        await coordinator.prepareSelectedServerShell(for: server)

        #expect(!coordinator._isSetupRetryArmedForTesting(server.id), "\(failure) must not arm a retry")
        coordinator.sceneDidResignActive()
        coordinator.sceneDidBecomeActive()
        #expect(!coordinator._isSetupRetryArmedForTesting(server.id))
        await clock.fire()
        #expect(await clock.delays.isEmpty)
        #expect(bootstrapCalls == 1)
    }

    @Test(arguments: [SetupRetryFailure.timedOut, .unavailable])
    func transientSetupFailureArmsARetry(_ failure: SetupRetryFailure) async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:setup-transient", name: "Transient", host: "studio.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(server)
        coordinator.activatePairedServerShell(server)
        let clock = ManualRetryClock()
        coordinator.initialSetupRetrySleep = { try await clock.sleep($0) }
        coordinator.sceneDidBecomeActive()
        coordinator._serverInfoBootstrapForTesting = { _, _ in throw failure.error }

        await coordinator.prepareSelectedServerShell(for: server)

        #expect(coordinator._isSetupRetryArmedForTesting(server.id), "\(failure) must arm a retry")
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.delays == [.seconds(1)])
        coordinator.sceneDidResignActive()
    }

    @Test func aWaitCancelledByAnInactiveBounceDoesNotRunOrOrphanTheNewWait() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:setup-bounce", name: "Bounce", host: "studio.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(server)
        coordinator.activatePairedServerShell(server)
        let clock = ManualRetryClock()
        // The first wait ends normally once it is cancelled, as a sleep that
        // finishes just as the scene goes inactive would.
        var sleeps = 0
        var firstWaitReturned = false
        coordinator.initialSetupRetrySleep = { duration in
            sleeps += 1
            if sleeps == 1 {
                while !Task.isCancelled { await Task.yield() }
                firstWaitReturned = true
                return
            }
            try await clock.sleep(duration)
        }
        coordinator.sceneDidBecomeActive()
        var bootstrapCalls = 0
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            bootstrapCalls += 1
            throw URLError(.timedOut)
        }

        await coordinator.prepareSelectedServerShell(for: server)
        coordinator.sceneDidResignActive()
        coordinator.sceneDidBecomeActive()
        #expect(await clock.waitForSleepers(1))
        // The cancelled wait has returned and has had its turn on the main actor.
        #expect(await waitUntilOnMain { firstWaitReturned })

        #expect(bootstrapCalls == 1, "the cancelled wait must not run a setup pass")
        #expect(coordinator._isSetupRetryArmedForTesting(server.id), "the new wait must stay armed")
        #expect(await clock.pendingCount == 1)
        coordinator.sceneDidResignActive()
    }

    @Test func setupRetryStopsWhileTheSceneIsInactiveAndResumesWhenItIsActive() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:setup-inactive", name: "Inactive", host: "studio.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(server)
        coordinator.activatePairedServerShell(server)
        let clock = ManualRetryClock()
        coordinator.initialSetupRetrySleep = { try await clock.sleep($0) }
        coordinator.sceneDidBecomeActive()
        var bootstrapCalls = 0
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            bootstrapCalls += 1
            throw URLError(.timedOut)
        }

        await coordinator.prepareSelectedServerShell(for: server)
        #expect(await clock.waitForSleepers(1))
        coordinator.sceneDidResignActive()
        #expect(await clock.waitForCancelled(1))
        await clock.fire()
        #expect(bootstrapCalls == 1, "no attempt may run while the scene is inactive")

        coordinator.sceneDidBecomeActive()
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.delays == [.seconds(1), .seconds(1)])
        #expect(bootstrapCalls == 1)
        coordinator.sceneDidResignActive()
        #expect(await clock.waitForCancelled(2))
    }

    @Test func removingAServerEndsItsSetupRetry() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:setup-removed", name: "Removed", host: "studio.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(server)
        coordinator.activatePairedServerShell(server)
        let clock = ManualRetryClock()
        coordinator.initialSetupRetrySleep = { try await clock.sleep($0) }
        coordinator.sceneDidBecomeActive()
        var bootstrapCalls = 0
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            bootstrapCalls += 1
            throw URLError(.timedOut)
        }

        await coordinator.prepareSelectedServerShell(for: server)
        #expect(await clock.waitForSleepers(1))
        await coordinator.removeServer(id: server.id)
        #expect(await clock.waitForCancelled(1))
        await clock.fire()

        #expect(bootstrapCalls == 1)
        #expect(await clock.pendingCount == 0)
    }

    /// A removed connection can outlive its removal, so its route must stop
    /// retrying for good: no pending wait, and a pass still in flight when the
    /// server was removed does not arm another.
    @Test func removingAServerEndsItsRouteRebuildRetry() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:rebuild-removed", name: "Removed", host: "studio.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(server)
        coordinator.activatePairedServerShell(server)
        var serverIsUp = true
        var bootstrapCalls = 0
        let info = successfulServerInfo()
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            bootstrapCalls += 1
            guard serverIsUp else { throw URLError(.timedOut) }
            return info
        }
        let connection = await coordinator.ensureConnectionReady(for: server)
        #expect(connection.apiClient != nil)
        let clock = ManualRetryClock()
        connection.route.rebuildRetrySleep = { try await clock.sleep($0) }

        serverIsUp = false
        await connection.route.reevaluateNetworkEndpointAtBoundary()
        #expect(await clock.waitForSleepers(1), "a rebuild that finds the server down arms a retry")

        await coordinator.removeServer(id: server.id)
        #expect(await clock.waitForCancelled(1))
        #expect(await clock.pendingCount == 0)

        // A pass still in flight at removal finishes after it.
        let callsBefore = bootstrapCalls
        await connection.route.reevaluateNetworkEndpointAtBoundary()
        #expect(bootstrapCalls == callsBefore + 1)
        for _ in 0..<200 { await Task.yield() }
        #expect(await clock.pendingCount == 0, "a removed server's route must not arm another wait")
        #expect(await clock.delays == [.seconds(1)])
    }

    /// Removing a server while it is waking closes its wake window too: no probe of the
    /// removed server every 2 s, and no "waking up" left on a connection callers still hold.
    @Test func removingAWakingServerClosesItsWakeWindowAndStopsProbing() async throws {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(id: "sha256:wake-removed", name: "Removed", host: "studio.tail1234.ts.net")
        coordinator.serverStore.addOrUpdate(server)
        coordinator.activatePairedServerShell(server)
        let connection = await coordinator.ensureConnectionReady(for: server)
        #expect(connection.apiClient != nil)

        // The route's later reads answer in memory: this test is about the wake watch.
        TestURLProtocol.handler = { request in
            try mockJSONResponse(json: "{}", for: request)
        }
        defer { TestURLProtocol.handler = nil }
        connection.setAPIClientForTesting(try makeTestAPIClient(host: server.host))
        connection._listPairingApprovalsForTesting = { [] }
        coordinator.sceneDidBecomeActive()

        var probes = 0
        connection.route.automaticRouteReachabilityProbe = { _, _, _ in
            probes += 1
            return false
        }
        let expiryClock = ManualRetryClock()
        let probeClock = ManualRetryClock()
        connection.route.wake.sleep = { duration in
            if duration == ServerWakeWindow.retryCap {
                try await probeClock.sleep(duration)
            } else {
                try await expiryClock.sleep(duration)
            }
        }

        await connection.reconnectIfNeeded()
        #expect(await waitForMainActorCondition { probes == 1 })
        #expect(await waitForMainActorCondition { connection.route.wake.isWaking })
        #expect(await probeClock.waitForSleepers(1), "the wake watch asks again in 2 s")

        await coordinator.removeServer(id: server.id)
        #expect(!connection.route.wake.isWaking, "removal closes the waking window")
        let probesAtRemoval = probes
        await probeClock.fire()
        _ = await waitForMainActorCondition(timeout: .milliseconds(300)) { probes > probesAtRemoval }
        #expect(probes == probesAtRemoval, "no probe may reach a removed server")
        #expect(await expiryClock.pendingCount == 0)
    }

    // MARK: - Helpers

    private func makeCoordinator(lanDiscovery: LANDiscovery = LANDiscovery()) -> (ConnectionCoordinator, ServerStore) {
        UserDefaults.standard.removeObject(forKey: "pairedServerIds")
        KeychainService.deleteAllServers()
        let store = ServerStore()
        store.load()
        let coordinator = ConnectionCoordinator(serverStore: store, lanDiscovery: lanDiscovery)
        coordinator.networkPathType = { "wifi" }
        coordinator._initialLANEndpointForTesting = { _ in nil }
        coordinator._serverInfoBootstrapForTesting = { _, _ in successfulServerInfo() }
        return (coordinator, store)
    }

    private func successfulServerInfo(appEvents: Bool = false) -> ServerInfo {
        ServerInfo(
            name: "Test",
            version: "1.0.0",
            uptime: 1,
            os: "darwin",
            arch: "arm64",
            hostname: "test.local",
            nodeVersion: "22",
            piVersion: "1",
            configVersion: 1,
            identity: nil,
            uploadProtocol: nil,
            images: nil,
            capabilities: .init(
                sessionStream: .init(version: 1),
                dictationStream: nil,
                appEventStream: appEvents ? .init(version: 1) : nil
            ),
            stats: .init(
                workspaceCount: 0,
                activeSessionCount: 0,
                totalSessionCount: 0,
                skillCount: 0,
                modelCount: 0
            )
        )
    }

    private func installInactiveRecoveryRoutes() -> TestURLProtocol.RouteScope {
        TestURLProtocol.routeScope { request in
            let body = switch request.url?.path {
            case "/workspaces": #"{"serverNow":1700000000000,"workspaces":[],"summaries":[]}"#
            case "/skills": #"{"skills":[]}"#
            case "/sessions/recent": #"{"sessions":[]}"#
            case "/auth/pairing-approvals": #"{"approvals":[]}"#
            default: #"{}"#
            }
            let response = (try #require(HTTPURLResponse(
                url: request.url ?? URL(string: "http://test.local")!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )))
            return (Data(body.utf8), response)
        }
    }

    private func installEmptyCatalogHandler() throws {
        TestURLProtocol.handler = { request in
            let body = switch request.url?.path {
            case "/workspaces": #"{"serverNow":1700000000000,"workspaces":[],"summaries":[]}"#
            case "/skills": #"{"skills":[]}"#
            case "/sessions/recent": #"{"sessions":[]}"#
            default: #"{}"#
            }
            let response = (try #require(HTTPURLResponse(
                url: request.url ?? URL(string: "http://test.local")!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )))
            return (Data(body.utf8), response)
        }
    }

    private func makeTestAPIClient(host: String) throws -> APIClient {
        let configuration = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: configuration)
        return APIClient(
            baseURL: (testUnwrap(URL(string: "http://\(host):7749"))),
            token: "sk_test",
            configuration: configuration
        )
    }

    private func deviceAuthServer(
        accessToken: String,
        expiresAt: Int64,
        name: String = "Studio",
        host: String = "studio.example.test",
        deviceId: String = "dev_1"
    ) throws -> PairedServer {
        let credentials = ServerCredentials(
            host: host,
            port: 7749,
            token: "",
            name: name,
            scheme: .https,
            serverFingerprint: "sha256:device-auth-identity",
            deviceCredential: DeviceCredential(
                deviceId: deviceId,
                accessToken: accessToken,
                expiresAt: expiresAt,
                refreshChallenge: nil
            )
        )
        return try #require(PairedServer(from: credentials))
    }

    private func leftoverDtServer() throws -> PairedServer {
        let credentials = ServerCredentials(
            host: "pairing.example.test",
            port: 7749,
            token: "dt_legacy",
            name: "Legacy",
            scheme: .https,
            serverFingerprint: "sha256:leftover-dt"
        )
        return try #require(PairedServer(from: credentials))
    }

    private func makeServer(
        id: String,
        name: String,
        host: String = "localhost",
        scheme: ServerScheme = .https,
        tlsFingerprint: String? = nil
    ) -> PairedServer {
        let creds = ServerCredentials(
            host: host,
            port: 7749,
            token: "sk_test",
            name: name,
            scheme: scheme,
            serverFingerprint: id,
            tlsCertFingerprint: tlsFingerprint
        )

        guard let server = PairedServer(from: creds, sortOrder: 0) else {
            preconditionFailure("Failed to create PairedServer for test")
        }

        return server
    }

}

private final class CoordinatorRequestLog: @unchecked Sendable {
    private struct Entry {
        let host: String
        let path: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func append(_ request: URLRequest) {
        lock.withLock {
            entries.append(Entry(
                host: request.url?.host ?? "",
                path: request.url?.path ?? ""
            ))
        }
    }

    func hosts() -> [String] {
        lock.withLock { entries.map(\.host) }
    }

    func count(path: String) -> Int {
        lock.withLock { entries.count { $0.path == path } }
    }

    func waitForCount(path: String, expected: Int, timeoutMs: Int = 1_000) async -> Bool {
        let attempts = max(1, timeoutMs / 10)
        for _ in 0..<attempts {
            if count(path: path) >= expected {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}

private final class CoordinatorRequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private var hasBlockedWorkspaceRequest = false

    func blockFirstWorkspaceRequestIfNeeded(_ request: URLRequest) {
        guard request.url?.path == "/workspaces" else { return }
        let shouldBlock = lock.withLock {
            guard !hasBlockedWorkspaceRequest else { return false }
            hasBlockedWorkspaceRequest = true
            return true
        }
        if shouldBlock {
            releaseSemaphore.wait()
        }
    }

    func releaseFirstWorkspaceRequest() {
        releaseSemaphore.signal()
    }
}

/// A refresh that arrives while the phone is locked cannot open the Keychain
/// or its lock file. The saver holds the latest result per server and saves it
/// once protected data is available. The harness's `save` throws while locked,
/// like the real store, so a save attempted too early shows up as a failure.
@MainActor
@Suite("Device credential refresh saver")
struct DeviceCredentialRefreshSaverTests {
    private struct Locked: Error {}

    @MainActor
    private final class Harness {
        var isUnlocked: Bool
        var saves: [(serverId: String, expectedDeviceId: String, result: DeviceAuthRefreshResult)] = []
        var failures: [String] = []
        var applied: [DeviceCredential] = []
        var current = true
        let center = NotificationCenter()
        private(set) var saver: DeviceCredentialRefreshSaver!

        init(unlocked: Bool) {
            isUnlocked = unlocked
            saver = DeviceCredentialRefreshSaver(
                notificationCenter: center,
                isProtectedDataAvailable: { [weak self] in self?.isUnlocked ?? false },
                save: { [weak self] serverId, expectedDeviceId, result in
                    guard let self, isUnlocked else { throw Locked() }
                    saves.append((serverId, expectedDeviceId, result))
                    return DeviceCredential(
                        deviceId: expectedDeviceId,
                        accessToken: result.accessToken,
                        expiresAt: Int64(result.expiresAt),
                        refreshChallenge: nil
                    )
                },
                didFail: { [weak self] serverId, _ in self?.failures.append(serverId) }
            )
        }

        func refresh(_ serverId: String, _ n: Int, deviceId: String = "dev_1") -> DeviceCredentialRefreshSaver.Refresh {
            .init(
                serverId: serverId,
                expectedDeviceId: deviceId,
                result: DeviceAuthRefreshResult(accessToken: "at_\(n)", expiresAt: 1_000 + n, refreshChallenge: nil),
                isCurrent: { [weak self] in self?.current ?? false },
                didSave: { [weak self] merged in self?.applied.append(merged) }
            )
        }
    }

    @Test func unlockedRefreshSavesAndAppliesTheMergedCredentialAtOnce() {
        let h = Harness(unlocked: true)
        h.saver.submit(h.refresh("srv", 1))

        #expect(h.saves.map(\.result.accessToken) == ["at_1"])
        #expect(h.applied.map(\.accessToken) == ["at_1"])
        #expect(h.failures.isEmpty)
    }

    @Test func unlockedSaveFailureIsLoggedOnceAndNotApplied() {
        let h = Harness(unlocked: true)
        // The store refuses the refresh for a reason other than a locked phone.
        let failing = DeviceCredentialRefreshSaver(
            notificationCenter: h.center,
            isProtectedDataAvailable: { true },
            save: { _, _, _ in throw KeychainCredentialMergeError.itemNotFound },
            didFail: { serverId, _ in h.failures.append(serverId) }
        )
        failing.submit(h.refresh("srv", 1))
        failing.saveHeldRefreshes()

        #expect(h.failures == ["srv"])
        #expect(h.applied.isEmpty)
    }

    /// Stands in for the client-log error "Failed to persist device-credential
    /// refresh" (category DeviceCredential), logged on every locked overnight wake.
    @Test func lockedRefreshesLogNoErrorAndUnlockSavesOnlyTheLatestOnce() {
        let h = Harness(unlocked: false)
        let overnightWakes = 14
        for n in 1...overnightWakes {
            h.saver.submit(h.refresh("srv", n))
        }

        #expect(h.failures.isEmpty, "A locked save must not be attempted, so it cannot fail")
        #expect(h.saves.isEmpty)
        #expect(h.applied.isEmpty)

        h.saver.saveHeldRefreshes()
        #expect(h.saves.isEmpty, "Still locked: the result stays held")

        h.isUnlocked = true
        h.saver.saveHeldRefreshes()
        h.saver.saveHeldRefreshes()

        #expect(h.saves.map(\.result.accessToken) == ["at_\(overnightWakes)"])
        #expect(h.saves.first?.expectedDeviceId == "dev_1")
        #expect(h.applied.map(\.accessToken) == ["at_\(overnightWakes)"])
        #expect(h.failures.isEmpty)
    }

    @Test func refreshAfterUnlockSupersedesOneStillHeld() {
        let h = Harness(unlocked: false)
        h.saver.submit(h.refresh("srv", 1))
        h.isUnlocked = true
        h.saver.submit(h.refresh("srv", 2))
        h.saver.saveHeldRefreshes()

        #expect(h.saves.map(\.result.accessToken) == ["at_2"], "The older held result must not overwrite the newer save")
        #expect(h.applied.map(\.accessToken) == ["at_2"])
    }

    @Test func eachServerKeepsItsOwnLatestResult() {
        let h = Harness(unlocked: false)
        h.saver.submit(h.refresh("a", 1))
        h.saver.submit(h.refresh("b", 2))
        h.saver.submit(h.refresh("a", 3))
        h.isUnlocked = true
        h.saver.saveHeldRefreshes()

        #expect(Set(h.saves.map { "\($0.serverId):\($0.result.accessToken)" }) == ["a:at_3", "b:at_2"])
        #expect(h.saves.count == 2)
    }

    @Test func removedServersHeldResultIsDropped() {
        let h = Harness(unlocked: false)
        h.saver.submit(h.refresh("gone", 1))
        h.saver.submit(h.refresh("kept", 2))
        h.saver.discard(serverId: "gone")
        h.isUnlocked = true
        h.saver.saveHeldRefreshes()

        #expect(h.saves.map(\.serverId) == ["kept"])
    }

    @Test func heldResultIsDroppedWhenItsConnectionIsNoLongerCurrent() {
        let h = Harness(unlocked: false)
        h.saver.submit(h.refresh("srv", 1))
        h.current = false
        h.isUnlocked = true
        h.saver.saveHeldRefreshes()

        #expect(h.saves.isEmpty)
        #expect(h.applied.isEmpty)
        #expect(h.failures.isEmpty)
    }

    @Test func unlockNotificationSavesTheHeldResult() async {
        let h = Harness(unlocked: false)
        h.saver.submit(h.refresh("srv", 1))
        h.isUnlocked = true
        h.center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)

        for _ in 0..<200 where h.saves.isEmpty {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(h.saves.map(\.result.accessToken) == ["at_1"])
        #expect(h.applied.map(\.accessToken) == ["at_1"])
    }
}
