import CryptoKit
import Foundation
import os
import Testing
@testable import Oppi

@MainActor
@Suite("InviteBootstrapService")
struct InviteBootstrapServiceTests {
    private let host = "pairing.example.test"

    @Test func trustConfirmationPrecedesHTTPSPairingMutation() async throws {
        let log = InviteBootstrapCallLog()
        var apis = [RecordingInviteBootstrapAPI(log: log, accessToken: "at_paired")]
        var factoryTokens: [String] = []

        let result = try await InviteBootstrapService.validateAndBootstrap(
            credentials: credentials(),
            existingCredentials: nil,
            confirmTrust: { request in
                await log.append("trust:\(request.reason)")
                return true
            },
            apiFactory: { _, token, _ in
                factoryTokens.append(token)
                return apis.removeFirst()
            },
            deviceKeyProvider: { InMemoryP256DeviceKey() }
        )

        #expect(await log.snapshot() == [
            "trust:Trust pairing.example.test (sha256:abcdef1234567890)",
            "health",
            "pair:one-time-token",
        ])
        #expect(factoryTokens == [""], "nothing is asked with the credential before it is saved")
        #expect(result.token.isEmpty)
        #expect(result.deviceCredential?.accessToken == "at_paired")
    }

    @Test func bareIPv6InviteUsesBracketedBaseURL() async throws {
        let log = InviteBootstrapCallLog()
        var apis = [RecordingInviteBootstrapAPI(log: log, accessToken: "at_ipv6")]
        var capturedURLs: [URL] = []

        let result = try await InviteBootstrapService.validateAndBootstrap(
            credentials: credentials(host: "fd66::1"),
            existingCredentials: nil,
            confirmTrust: { _ in true },
            apiFactory: { baseURL, _, _ in
                capturedURLs.append(baseURL)
                return apis.removeFirst()
            },
            deviceKeyProvider: { InMemoryP256DeviceKey() }
        )

        #expect(capturedURLs.map(\.absoluteString) == ["https://[fd66::1]:443"])
        #expect(result.host == "fd66::1")
        #expect(result.baseURL?.absoluteString == "https://[fd66::1]:443")
    }

    @Test func incompletePairingResponseFailsClosed() async throws {
        let log = InviteBootstrapCallLog()
        let pairingAPI = RecordingInviteBootstrapAPI(log: log, incompleteResponse: true)
        var factoryTokens: [String] = []

        await #expect(throws: InviteBootstrapError(
            message: "Server returned an invalid pairing response. Get a new code and try again.",
            recovery: .newCode,
            codeProblem: .invalidResponse
        )) {
            _ = try await InviteBootstrapService.validateAndBootstrap(
                credentials: credentials(),
                existingCredentials: nil,
                confirmTrust: { _ in true },
                apiFactory: { _, token, _ in
                    factoryTokens.append(token)
                    return pairingAPI
                },
                deviceKeyProvider: { InMemoryP256DeviceKey() }
            )
        }
        #expect(factoryTokens == [""])
        #expect(await log.snapshot() == ["health", "pair:one-time-token"])
    }

    @Test func cancelledTrustDoesNotProbeOrExchangePairingToken() async throws {
        let log = InviteBootstrapCallLog()
        var factoryCalled = false

        let expected = InviteBootstrapError(
            message: "Trust was not confirmed, so nothing was sent.",
            recovery: .confirmTrust
        )
        do {
            _ = try await InviteBootstrapService.validateAndBootstrap(
                credentials: credentials(),
                existingCredentials: nil,
                confirmTrust: { _ in false },
                apiFactory: { _, _, _ in
                    factoryCalled = true
                    return RecordingInviteBootstrapAPI(log: log)
                }
            )
            Issue.record("Expected validateAndBootstrap to throw when trust is not confirmed")
        } catch let error as InviteBootstrapError {
            #expect(error == expected)
            let failure = OnboardingPairingFailure(error, host: host)
            #expect(failure.offersRetry)
            #expect(failure.hint(deviceModel: "iPhone") == "Tap Retry to confirm trust for this server again.")
        }

        #expect(!factoryCalled)
        #expect(await log.snapshot().isEmpty)
    }

    @Test func pinnedTailnetInviteFailsBeforeTrustOrNetwork() async throws {
        var trustPrompted = false
        var factoryCalled = false
        let tailnetHost = "my-server.tail00000.ts.net"

        await #expect(throws: InviteBootstrapError(
            message: "\(tailnetHost) uses a self-signed certificate, which iOS does not allow on Tailscale names. "
                + "On the server, run `oppi config set tls.mode tailscale`, restart, and make a new code.",
            recovery: .serverSetup
        )) {
            _ = try await InviteBootstrapService.validateAndBootstrap(
                credentials: credentials(host: tailnetHost, tlsCertFingerprint: "sha256:leafpin"),
                existingCredentials: nil,
                confirmTrust: { _ in
                    trustPrompted = true
                    return true
                },
                apiFactory: { _, _, _ in
                    factoryCalled = true
                    return RecordingInviteBootstrapAPI(log: InviteBootstrapCallLog())
                }
            )
        }

        #expect(!trustPrompted)
        #expect(!factoryCalled)
    }

    @Test func lostHTTPSPairingResponseIsNotReplayed() async throws {
        let log = InviteBootstrapCallLog()
        let failing = FailingInviteBootstrapAPI(log: log, error: URLError(.networkConnectionLost))
        var factoryCalls = 0

        await #expect(throws: InviteBootstrapError(
            message: "Pairing may have completed, but its response was lost. Open Oppi to check, or get a new code before trying again.",
            recovery: .newCode,
            codeProblem: .responseLost
        )) {
            _ = try await InviteBootstrapService.validateAndBootstrap(
                credentials: credentials(),
                existingCredentials: nil,
                confirmTrust: { _ in true },
                apiFactory: { _, _, _ in
                    factoryCalls += 1
                    return failing
                },
                    deviceKeyProvider: { InMemoryP256DeviceKey() }
            )
        }

        #expect(factoryCalls == 1)
        #expect(await log.snapshot() == ["health", "pair:one-time-token"])
    }

    /// A server that does not answer never sees the single-use code, so the
    /// same code can be tried again.
    @Test func unreachableServerKeepsTheCodeForTryAgain() async throws {
        let log = InviteBootstrapCallLog()
        let unreachable = FailingInviteBootstrapAPI(log: log, error: URLError(.timedOut), failsHealth: true)

        await #expect(throws: InviteBootstrapError(
            message: "Could not reach pairing.example.test. Check the address, VPN, or network and try again.",
            recovery: .reachability
        )) {
            _ = try await InviteBootstrapService.validateAndBootstrap(
                credentials: credentials(),
                existingCredentials: nil,
                confirmTrust: { _ in true },
                apiFactory: { _, _, _ in unreachable },
                deviceKeyProvider: { InMemoryP256DeviceKey() }
            )
        }

        #expect(await log.snapshot() == ["health"])
    }

    @Test func spentCodeAsksForANewCode() async throws {
        let log = InviteBootstrapCallLog()
        let spent = FailingInviteBootstrapAPI(
            log: log,
            error: APIError.server(status: 401, message: "Invalid or expired pairing token")
        )

        await #expect(throws: InviteBootstrapError(
            message: "This code or link expired or was already used. Get a new one.",
            recovery: .newCode,
            codeProblem: .expiredOrUsed
        )) {
            _ = try await InviteBootstrapService.validateAndBootstrap(
                credentials: credentials(),
                existingCredentials: nil,
                confirmTrust: { _ in true },
                apiFactory: { _, _, _ in spent },
                deviceKeyProvider: { InMemoryP256DeviceKey() }
            )
        }
    }

    /// An unsigned payload names no server identity, so pairing stops before
    /// the trust prompt and before anything reaches the network.
    @Test func unsignedPayloadSendsNothing() async throws {
        let payload = #"{"v":3,"host":"pairing.example.test","port":7749,"token":"","pairingToken":"pt_unsigned","name":"Unsigned"}"#
        let encoded = try #require(payload.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed))
        let unsigned = try #require(ServerCredentials.decodeInviteURLString("oppi://connect?v=3&payload=\(encoded)"))
        var trustPrompted = false
        var factoryCalled = false

        await #expect(throws: InviteBootstrapError(
            message: "This pairing code is not signed by an Oppi server, so Oppi cannot verify it. Get a new one in Pi Roam under Settings, Oppi, or with `oppi pair` on an Oppi server.",
            recovery: .newCode,
            codeProblem: .unsigned
        )) {
            _ = try await InviteBootstrapService.validateAndBootstrap(
                credentials: unsigned,
                existingCredentials: nil,
                confirmTrust: { _ in
                    trustPrompted = true
                    return true
                },
                apiFactory: { _, _, _ in
                    factoryCalled = true
                    return RecordingInviteBootstrapAPI(log: InviteBootstrapCallLog())
                }
            )
        }

        #expect(!trustPrompted)
        #expect(!factoryCalled)
    }

    /// A server error with no text leaves nothing to show, so it reads as an
    /// unexplained failure instead of an empty message.
    @Test func blankServerErrorIsUnexplained() {
        for message in ["", "  \n"] {
            #expect(
                InviteBootstrapService.pairingFailure(for: PairingEnrollment.Failure.server(message), host: host)
                    == InviteBootstrapService.unexplainedFailure
            )
        }
        #expect(InviteBootstrapService.unexplainedFailure.codeProblem == .unexplained)
        #expect(!InviteBootstrapService.unexplainedFailure.message.isEmpty)
    }

    @Test func TLSFailureMessageRemainsActionable() {
        #expect(InviteBootstrapService.pairingFailureMessage(
            for: URLError(.serverCertificateUntrusted),
            host: host
        ) == "Secure connection to pairing.example.test failed. Check the address and certificate, then try again.")
    }

    @Test func cancelledTransportIsNotClassifiedAsUnreachableOrTLS() {
        let urlMessage = InviteBootstrapService.pairingFailureMessage(
            for: URLError(.cancelled),
            host: "192.168.68.66"
        )
        #expect(urlMessage.hasPrefix("Pairing failed:"))
        #expect(!urlMessage.contains("Could not reach"))
        #expect(!urlMessage.contains("Secure connection"))

        let cancelMessage = InviteBootstrapService.pairingFailureMessage(
            for: CancellationError(),
            host: "127.0.0.1"
        )
        #expect(cancelMessage.hasPrefix("Pairing failed:"))
        #expect(!cancelMessage.contains("Could not reach"))
        #expect(!cancelMessage.contains("Secure connection"))
    }

    @Test func pairingSendsResolvedDeviceName() async throws {
        let log = InviteBootstrapCallLog()
        let pairingAPI = RecordingInviteBootstrapAPI(log: log, accessToken: "at_paired")

        _ = try await InviteBootstrapService.validateAndBootstrap(
            credentials: credentials(),
            existingCredentials: nil,
            confirmTrust: { _ in true },
            apiFactory: { _, _, _ in pairingAPI },
            deviceName: "Alex iPhone",
            deviceKeyProvider: { InMemoryP256DeviceKey() }
        )

        #expect(await pairingAPI.lastPairedDeviceName() == "Alex iPhone")
    }

    /// The server enrolls the device at the approval poll's 200, so the wait (and its
    /// Cancel) must end there, before the save.
    @Test func approvalWaitEndsWhenTheServerEnrolls() async throws {
        let log = InviteBootstrapCallLog()
        var apis = [RecordingInviteBootstrapAPI(log: log, accessToken: "at_paired", approvalRequired: true)]
        var events: [String] = []

        _ = try await InviteBootstrapService.validateAndBootstrap(
            credentials: credentials(),
            existingCredentials: nil,
            confirmTrust: { _ in true },
            apiFactory: { _, token, _ in
                events.append("client:\(token)")
                return apis.removeFirst()
            },
            deviceKeyProvider: { InMemoryP256DeviceKey() },
            onWaitingForApproval: { wait in
                events.append("waiting:\(wait.map { "\($0.expiresAt):\($0.approvalCode ?? "none")" } ?? "ended")")
            },
            sleep: { _ in }
        )

        #expect(await log.snapshot().contains("poll:pa_test"))
        #expect(events.first == "client:")
        #expect(events.contains("waiting:4102444800000:482913"))
        #expect(events.last == "waiting:ended")
    }

    /// Cancel lands as the poll answers enrolled: the server already enrolled this
    /// device, so the phone reports the cancel, keeps no credential, and revokes
    /// that device with its own just-issued token.
    @Test func cancelAsApprovalCompletesRevokesTheEnrolledDevice() async throws {
        let log = InviteBootstrapCallLog()
        let credentials = credentials()
        let task = Task { @MainActor in
            try await InviteBootstrapService.validateAndBootstrap(
                credentials: credentials,
                existingCredentials: nil,
                confirmTrust: { _ in true },
                apiFactory: { _, token, _ in
                    RecordingInviteBootstrapAPI(
                        log: log,
                        accessToken: "at_paired",
                        approvalRequired: true,
                        cancelOnPoll: true,
                        bearer: token
                    )
                },
                deviceKeyProvider: { InMemoryP256DeviceKey() },
                sleep: { _ in }
            )
        }

        await #expect(throws: InviteBootstrapError(message: "Pairing cancelled.", recovery: .newCode, codeProblem: .cancelled)) {
            _ = try await task.value
        }
        // No authenticated bootstrap: the caller gets no credential to save. The device is
        // revoked by now: the caller ends the pairing's tunnel next.
        #expect(await log.snapshot() == [
            "health",
            "pair:one-time-token",
            "poll:pa_test",
            "revoke:dev_https bearer:at_paired",
        ])
    }

    /// Cancel while another device is asked: the request is taken back, on a server
    /// from before that too, whose refusal changes nothing here.
    @Test(arguments: [false, true])
    func cancelWhileWaitingTakesTheRequestBack(olderServer: Bool) async throws {
        let log = InviteBootstrapCallLog()
        let credentials = credentials()
        let task = Task { @MainActor in
            try await InviteBootstrapService.validateAndBootstrap(
                credentials: credentials,
                existingCredentials: nil,
                confirmTrust: { _ in true },
                apiFactory: { _, token, _ in
                    RecordingInviteBootstrapAPI(
                        log: log, approvalRequired: true, bearer: token, refusesWithdrawal: olderServer
                    )
                },
                deviceKeyProvider: { InMemoryP256DeviceKey() }
            )
        }
        _ = try await waitForCalls(log, count: 2)
        task.cancel()

        await #expect(throws: InviteBootstrapError(message: "Pairing cancelled.", recovery: .newCode, codeProblem: .cancelled)) {
            _ = try await task.value
        }
        #expect(await log.snapshot() == ["health", "pair:one-time-token", "withdraw:pa_test pw_test"])
    }

    /// Cancel before the code goes out: it is not spent.
    @Test func cancelBeforePairingSendsNoCode() async throws {
        let log = InviteBootstrapCallLog()
        let credentials = credentials()
        let task = Task { @MainActor in
            try await InviteBootstrapService.validateAndBootstrap(
                credentials: credentials,
                existingCredentials: nil,
                confirmTrust: { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return true
                },
                apiFactory: { _, token, _ in RecordingInviteBootstrapAPI(log: log, bearer: token) },
                deviceKeyProvider: { InMemoryP256DeviceKey() }
            )
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(await log.snapshot() == ["health"])
    }

    /// Cancel while the code is on its way: the answer still arrives, so what it
    /// made on the server is taken back, a request as well as a device.
    @Test(arguments: [
        (true, "withdraw:pa_test pw_test"),
        (false, "revoke:dev_https bearer:at_current"),
    ])
    func cancelBeforeThePairAnswerLeavesNothingBehind(approvalRequired: Bool, takenBack: String) async throws {
        let log = InviteBootstrapCallLog()
        let credentials = credentials()
        let answer = InvitePollGate()
        let task = Task { @MainActor in
            try await InviteBootstrapService.validateAndBootstrap(
                credentials: credentials,
                existingCredentials: nil,
                confirmTrust: { _ in true },
                apiFactory: { _, token, _ in
                    RecordingInviteBootstrapAPI(
                        log: log, approvalRequired: approvalRequired, bearer: token, pairGate: answer
                    )
                },
                deviceKeyProvider: { InMemoryP256DeviceKey() }
            )
        }
        await answer.waitUntilHeld()
        task.cancel()
        await answer.release()

        await #expect(throws: InviteBootstrapError(message: "Pairing cancelled.", recovery: .newCode, codeProblem: .cancelled)) {
            _ = try await task.value
        }
        #expect(try await waitForCalls(log, count: 3) == ["health", "pair:one-time-token", takenBack])
    }

    /// The server hands the credential out once. It is saved before anything else is asked, and stays when
    /// that fails, so neither a lost connection nor an end of the app there loses a pairing the server counts.
    @Test func theCredentialIsSavedBeforeTheFirstRequestWithIt() async throws {
        let id = "sha256:invite-saved-first"
        let invite = credentials(serverFingerprint: id)
        let coordinator = makeCoordinator(clearing: [invite])
        defer { coordinator.serverStore.remove(id: id) }
        var savedAtTheFirstRequest: [String?] = []
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            // As a restart of the app now would find it.
            let restarted = ServerStore()
            restarted.load()
            savedAtTheFirstRequest.append(restarted.server(for: id)?.deviceCredential?.accessToken)
            throw URLError(.networkConnectionLost)
        }
        var apis = [RecordingInviteBootstrapAPI(log: InviteBootstrapCallLog(), accessToken: "at_saved")]

        let enrollment = try await InviteBootstrapService.enroll(
            credentials: invite,
            serverStore: coordinator.serverStore,
            coordinator: coordinator,
            confirmTrust: { _ in true },
            apiFactory: { _, _, _ in apis.removeFirst() },
            deviceKeyProvider: { InMemoryP256DeviceKey() }
        )
        #expect(savedAtTheFirstRequest.first == "at_saved")
        #expect(enrollment.serverId == id && enrollment.selected && coordinator.activeServerId == id)
        #expect(coordinator.serverStore.server(for: id)?.deviceCredential?.accessToken == "at_saved")
    }

    /// The name is this device's: a new pairing changes the server's own under it.
    @Test func aNewPairingKeepsTheNameChosenHere() async throws {
        let id = "sha256:invite-chosen-name"
        let invite = credentials(serverFingerprint: id)
        let coordinator = makeCoordinator(clearing: [invite])
        let store = coordinator.serverStore
        defer { store.remove(id: id) }
        coordinator._serverInfoBootstrapForTesting = { _, _ in throw URLError(.networkConnectionLost) }
        store.addOrUpdate(try #require(PairedServer(from: ServerCredentials(
            host: host, port: 443, token: "", name: "Before", scheme: .https, serverFingerprint: id
        ), sortOrder: 0)))
        try store.setName(id: id, to: "Attic")

        let enrollment = try await InviteBootstrapService.enroll(
            credentials: invite,
            serverStore: store,
            coordinator: coordinator,
            confirmTrust: { _ in true },
            apiFactory: { _, _, _ in RecordingInviteBootstrapAPI(log: InviteBootstrapCallLog(), accessToken: "at_again") },
            deviceKeyProvider: { InMemoryP256DeviceKey() }
        )

        #expect(enrollment.name == "Attic")
        let relaunched = ServerStore()
        relaunched.load()
        let saved = try #require(relaunched.server(for: id))
        #expect(saved.name == "Attic")
        #expect(saved.ownName == invite.name && saved.ownName != "Before")
        #expect(saved.deviceCredential?.accessToken == "at_again")
    }

    /// Pairing a known server again while the Keychain takes nothing: the old pairing stays, and the
    /// person reads that the new one failed.
    @Test func aPairingTheDeviceCannotSaveFailsInWords() async throws {
        let id = "sha256:invite-not-saved"
        let known = try #require(PairedServer(from: ServerCredentials(
            host: host, port: 443, token: "", name: "Known", scheme: .https, serverFingerprint: id,
            deviceCredential: DeviceCredential(
                deviceId: "dev_old", accessToken: "at_old", expiresAt: 4_102_444_800_000, refreshChallenge: nil
            )
        ), sortOrder: 0))
        let store = ServerStore(
            loadServers: { .init(records: [known], unreadableIds: []) },
            saveServer: { _, _ in throw KeychainError.saveFailed(errSecInteractionNotAllowed) }
        )
        store.load()
        let coordinator = ConnectionCoordinator(serverStore: store)
        coordinator._serverInfoBootstrapForTesting = { _, _ in makeTestServerInfo(uploads: false) }

        await #expect(throws: InviteBootstrapError(
            message: "This device could not save the pairing. Get a new code and try again.", recovery: .newCode
        )) {
            _ = try await InviteBootstrapService.enroll(
                credentials: credentials(serverFingerprint: id),
                serverStore: store,
                coordinator: coordinator,
                confirmTrust: { _ in true },
                apiFactory: { _, _, _ in RecordingInviteBootstrapAPI(log: InviteBootstrapCallLog(), accessToken: "at_new") },
                deviceKeyProvider: { InMemoryP256DeviceKey() }
            )
        }
        #expect(store.server(for: id)?.deviceCredential?.accessToken == "at_old")
        #expect(coordinator.activeServerId != id)
    }

    /// An older attempt is approved after a newer attempt paired the same server:
    /// the newer device credential must stay.
    @Test func supersededPairingCannotReplaceTheNewerCredential() async throws {
        let id = "sha256:invite-superseded-same"
        let invite = credentials(serverFingerprint: id)
        let coordinator = makeCoordinator(clearing: [invite])
        defer { coordinator.serverStore.remove(id: id) }
        let log = InviteBootstrapCallLog()
        let approval = InvitePollGate()
        var staleAPIs = [
            RecordingInviteBootstrapAPI(
                log: log,
                accessToken: "at_stale",
                deviceId: "dev_stale",
                approvalRequired: true,
                pollGate: approval
            ),
        ]
        var newerAPIs = [RecordingInviteBootstrapAPI(log: log, accessToken: "at_newer", deviceId: "dev_newer")]

        let stale = Task { @MainActor in
            try await InviteBootstrapService.enroll(
                credentials: invite,
                serverStore: coordinator.serverStore,
                coordinator: coordinator,
                confirmTrust: { _ in true },
                apiFactory: { _, _, _ in staleAPIs.removeFirst() },
                deviceKeyProvider: { InMemoryP256DeviceKey() },
                sleep: { _ in }
            )
        }
        await approval.waitUntilHeld()
        let newer = try await InviteBootstrapService.enroll(
            credentials: invite,
            serverStore: coordinator.serverStore,
            coordinator: coordinator,
            confirmTrust: { _ in true },
            apiFactory: { _, _, _ in newerAPIs.removeFirst() },
            deviceKeyProvider: { InMemoryP256DeviceKey() }
        )
        #expect(newer.selected)
        await approval.release()

        #expect(try await stale.value.selected == false)
        let saved = try #require(coordinator.serverStore.server(for: id))
        #expect(saved.deviceCredential?.deviceId == "dev_newer")
        #expect(saved.deviceCredential?.accessToken == "at_newer")
    }

    /// An older attempt approved after a newer attempt selected another server
    /// still saves its own enrollment, but must not take the selection.
    @Test func supersededPairingSavesWithoutTakingSelection() async throws {
        let staleInvite = credentials(serverFingerprint: "sha256:invite-superseded-a")
        let newerInvite = credentials(host: "newer.example.test", serverFingerprint: "sha256:invite-superseded-b")
        let coordinator = makeCoordinator(clearing: [staleInvite, newerInvite])
        defer {
            coordinator.serverStore.remove(id: "sha256:invite-superseded-a")
            coordinator.serverStore.remove(id: "sha256:invite-superseded-b")
        }
        let log = InviteBootstrapCallLog()
        let approval = InvitePollGate()
        var staleAPIs = [
            RecordingInviteBootstrapAPI(
                log: log,
                accessToken: "at_stale",
                approvalRequired: true,
                pollGate: approval
            ),
        ]
        var newerAPIs = [RecordingInviteBootstrapAPI(log: log, accessToken: "at_newer")]

        let stale = Task { @MainActor in
            try await InviteBootstrapService.enroll(
                credentials: staleInvite,
                serverStore: coordinator.serverStore,
                coordinator: coordinator,
                confirmTrust: { _ in true },
                apiFactory: { _, _, _ in staleAPIs.removeFirst() },
                deviceKeyProvider: { InMemoryP256DeviceKey() },
                sleep: { _ in }
            )
        }
        await approval.waitUntilHeld()
        let newer = try await InviteBootstrapService.enroll(
            credentials: newerInvite,
            serverStore: coordinator.serverStore,
            coordinator: coordinator,
            confirmTrust: { _ in true },
            apiFactory: { _, _, _ in newerAPIs.removeFirst() },
            deviceKeyProvider: { InMemoryP256DeviceKey() }
        )
        #expect(newer.selected)
        await approval.release()

        #expect(try await stale.value.selected == false)
        #expect(coordinator.activeServerId == "sha256:invite-superseded-b")
        let staleSaved = try #require(coordinator.serverStore.server(for: "sha256:invite-superseded-a"))
        #expect(staleSaved.deviceCredential?.accessToken == "at_stale")
    }

    /// A saved host that answers with a new identity asks for a trust reset, and
    /// declining it pairs nothing and keeps the saved server.
    @Test func changedIdentityAtASavedHostAsksForTrustReset() async throws {
        let saved = credentials(serverFingerprint: "sha256:identity-old")
        let invite = credentials(serverFingerprint: "sha256:identity-new")
        let coordinator = makeCoordinator(clearing: [saved, invite])
        defer {
            coordinator.serverStore.remove(id: "sha256:identity-old")
            coordinator.serverStore.remove(id: "sha256:identity-new")
        }
        _ = try #require(coordinator.serverStore.addOrUpdate(from: saved))
        var requests: [ServerTrustRequest] = []
        var factoryCalled = false

        await #expect(throws: InviteBootstrapError(
            message: "Trust was not confirmed, so nothing was sent.",
            recovery: .confirmTrust
        )) {
            _ = try await InviteBootstrapService.enroll(
                credentials: invite,
                serverStore: coordinator.serverStore,
                coordinator: coordinator,
                confirmTrust: { request in
                    requests.append(request)
                    return false
                },
                apiFactory: { _, _, _ in
                    factoryCalled = true
                    return RecordingInviteBootstrapAPI(log: InviteBootstrapCallLog())
                }
            )
        }

        #expect(requests.map(\.resetsIdentity) == [true])
        #expect(requests.map(\.reason) == ["Server identity changed for pairing.example.test. Confirm trust reset."])
        #expect(!factoryCalled)
        #expect(coordinator.serverStore.server(for: "sha256:identity-new") == nil)
        #expect(coordinator.serverStore.server(for: "sha256:identity-old") != nil)
    }

    private func waitForCalls(_ log: InviteBootstrapCallLog, count: Int) async throws -> [String] {
        for _ in 0..<200 {
            let calls = await log.snapshot()
            if calls.count >= count { return calls }
            try await Task.sleep(for: .milliseconds(10))
        }
        return await log.snapshot()
    }

    @Test func decodesCredentialsFromInviteURL() throws {
        let payload = #"{"v":3,"host":"pairing.example.test","port":7749,"token":"invite-token","name":"Pairing Server"}"#
        let encoded = try #require(payload.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed))
        let inviteURL = testUnwrap(URL(string: "oppi://connect?v=3&payload=\(encoded)"))
        let decoded = InviteBootstrapService.credentials(from: inviteURL)

        #expect(decoded?.host == host)
        #expect(decoded?.resolvedScheme == .https)
        #expect(decoded?.token == "invite-token")
    }

    private func credentials(
        host: String? = nil,
        serverFingerprint: String? = "sha256:abcdef1234567890",
        tlsCertFingerprint: String? = nil
    ) -> ServerCredentials {
        ServerCredentials(
            host: host ?? self.host,
            port: 443,
            token: "",
            name: "Pairing Server",
            scheme: .https,
            pairingToken: "one-time-token",
            serverFingerprint: serverFingerprint,
            tlsCertFingerprint: tlsCertFingerprint
        )
    }

    /// A coordinator over the real store, without the servers these invites pair.
    private func makeCoordinator(clearing invites: [ServerCredentials]) -> ConnectionCoordinator {
        let store = ServerStore()
        store.load()
        for invite in invites {
            if let id = invite.normalizedServerFingerprint { store.remove(id: id) }
        }
        let coordinator = ConnectionCoordinator(serverStore: store)
        coordinator.networkPathType = { "wifi" }
        coordinator._initialLANEndpointForTesting = { _ in nil }
        coordinator._serverInfoBootstrapForTesting = { _, _ in makeTestServerInfo(uploads: false) }
        return coordinator
    }
}

@MainActor
@Suite("PairingCodeEntry", .serialized)
struct PairingCodeEntryTests {
    private let server = URL(string: "https://review.example.test")!

    @Test func addressesBecomeHTTPSServerURLs() {
        let cases: [(String, PairingCodeEntry.Address)] = [
            ("review.example.test", .server(URL(string: "https://review.example.test")!)),
            ("  https://review.example.test/ ", .server(URL(string: "https://review.example.test")!)),
            ("HTTPS://review.example.test", .server(URL(string: "https://review.example.test")!)),
            ("review.example.test:8443", .server(URL(string: "https://review.example.test:8443")!)),
            ("192.168.1.20:7749", .server(URL(string: "https://192.168.1.20:7749")!)),
            ("", .incomplete),
            ("https://", .incomplete),
            ("http://review.example.test", .insecure),
            ("HTTP://review.example.test:7749", .insecure),
            ("ftp://review.example.test", .invalid),
            ("review.example.test/oppi", .invalid),
            ("review.example.test?x=1", .invalid),
            ("user@review.example.test", .invalid),
            ("review.example.test:0", .invalid),
            ("review example.test", .invalid),
        ]
        for (text, expected) in cases {
            #expect(PairingCodeEntry.address(text) == expected, "\(text)")
        }
    }

    @Test func codesNormalizeToTwelveCrockfordCharacters() {
        let cases: [(String, PairingCodeEntry.Code)] = [
            ("ABCD-EFGH-JKMN", .valid("ABCDEFGHJKMN")),
            ("abcd efgh jkmn", .valid("ABCDEFGHJKMN")),
            (" abcdefghjkmn ", .valid("ABCDEFGHJKMN")),
            ("oOiI-lL01-2345", .valid("001111012345")),
            ("", .incomplete),
            ("ABCD-EFGH", .incomplete),
            ("ABCD-EFGH-JKMN-P", .invalid),
            ("ABCD-EFGH-JKMU", .invalid),
            ("ABCD_EFGH_JKMN", .invalid),
        ]
        for (text, expected) in cases {
            #expect(PairingCodeEntry.code(text) == expected, "\(text)")
        }
    }

    @Test func invalidCodeSaysSo() async throws {
        let scope = TestURLProtocol.routeScope { request in
            Self.respond(to: request, status: 404, json: #"{"error":"invalid_code"}"#)
        }
        defer { scope.end() }

        await #expect(throws: PairingCodeEntry.invalidCodeFailure) {
            _ = try await PairingCodeEntry.claim(code: "ABCDEFGHJKMN", at: server, using: claimClient())
        }
        #expect(PairingCodeEntry.invalidCodeFailure.message == "That code isn’t valid. Check it, or ask for a new one.")
    }

    /// A server without the code route answers 404 too, but not `invalid_code`:
    /// that server needs an update, not a new code.
    @Test func otherNotFoundIsAServerError() async throws {
        let scope = TestURLProtocol.routeScope { request in
            Self.respond(to: request, status: 404, json: #"{"error":"Not found"}"#)
        }
        defer { scope.end() }

        await #expect(throws: InviteBootstrapError(
            message: "This server doesn’t support pairing codes yet. Update Oppi on the server, or use a pairing link.",
            recovery: .serverSetup
        )) {
            _ = try await PairingCodeEntry.claim(code: "ABCDEFGHJKMN", at: server, using: claimClient())
        }
    }

    @Test func rateLimitAsksToWait() async throws {
        let scope = TestURLProtocol.routeScope { request in
            Self.respond(to: request, status: 429, json: #"{"error":"rate_limited"}"#)
        }
        defer { scope.end() }

        await #expect(throws: PairingCodeEntry.tooManyTriesFailure) {
            _ = try await PairingCodeEntry.claim(code: "ABCDEFGHJKMN", at: server, using: claimClient())
        }
        #expect(PairingCodeEntry.tooManyTriesFailure.message == "Too many tries. Wait a minute and try again.")
    }

    @Test func unreachableServerUsesThePairingWording() async throws {
        let scope = TestURLProtocol.routeScope { _ in throw URLError(.cannotFindHost) }
        defer { scope.end() }

        await #expect(throws: InviteBootstrapError(
            message: "Could not reach review.example.test. Check the address, VPN, or network and try again.",
            recovery: .reachability
        )) {
            _ = try await PairingCodeEntry.claim(code: "ABCDEFGHJKMN", at: server, using: claimClient())
        }
    }

    /// The claimed invite is the `invite` of an `oppi://connect` link, so it
    /// pairs through the same bootstrap as a pasted link.
    @Test func claimTradesTheCodeForTheSignedInvite() async throws {
        let invite = try Self.signedInvite(host: "review.example.test", pairingToken: "pt_from_code")
        let sent = OSAllocatedUnfairLock<(request: URLRequest, body: Data)?>(initialState: nil)
        let scope = TestURLProtocol.routeScope { request in
            let body = request.sentBody
            sent.withLock { $0 = (request, body) }
            return Self.respond(to: request, status: 200, json: #"{"invite":"\#(invite.envelope)"}"#)
        }
        defer { scope.end() }

        let credentials = try await PairingCodeEntry.claim(code: "ABCDEFGHJKMN", at: server, using: claimClient())
        let (request, body) = try #require(sent.withLock { $0 })
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://review.example.test/pair/code")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(try JSONDecoder().decode([String: String].self, from: body) == ["code": "ABCDEFGHJKMN"])
        #expect(credentials.host == "review.example.test")
        #expect(credentials.pairingToken == "pt_from_code")
        #expect(credentials.normalizedServerFingerprint == invite.fingerprint)
    }

    /// An invite for another host or port than the typed address is refused:
    /// pairing would trust a server the person did not name. Case does not matter.
    @Test func inviteForAnotherServerIsRefused() async throws {
        let cases: [(host: String, port: Int, address: String?)] = [
            ("other.example.test", 443, "other.example.test"),
            ("review.example.test", 8443, "review.example.test:8443"),
            ("Review.Example.TEST", 443, nil),
        ]
        for (host, port, address) in cases {
            let invite = try Self.signedInvite(host: host, port: port, pairingToken: "pt_from_code")
            let scope = TestURLProtocol.routeScope { request in
                Self.respond(to: request, status: 200, json: #"{"invite":"\#(invite.envelope)"}"#)
            }
            defer { scope.end() }

            if let address {
                await #expect(throws: PairingCodeEntry.otherServerFailure(address: address)) {
                    _ = try await PairingCodeEntry.claim(code: "ABCDEFGHJKMN", at: server, using: claimClient())
                }
            } else {
                let credentials = try await PairingCodeEntry.claim(code: "ABCDEFGHJKMN", at: server, using: claimClient())
                #expect(credentials.host == host)
            }
        }
        #expect(
            PairingCodeEntry.otherServerFailure(address: "other.example.test").message
                == "This code is for other.example.test. Type other.example.test as the address, or use the pairing link."
        )
    }

    @Test func undecodableInviteIsAnInvalidResponse() async throws {
        let scope = TestURLProtocol.routeScope { request in
            Self.respond(to: request, status: 200, json: #"{"invite":"not-an-envelope"}"#)
        }
        defer { scope.end() }

        await #expect(throws: InviteBootstrapService.invalidResponseFailure) {
            _ = try await PairingCodeEntry.claim(code: "ABCDEFGHJKMN", at: server, using: claimClient())
        }
    }

    private func claimClient() -> APIClient {
        let configuration = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: configuration)
        return APIClient(baseURL: server, token: "", configuration: configuration)
    }

    private nonisolated static func respond(to request: URLRequest, status: Int, json: String) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(json.utf8), response)
    }

    /// A v3 invite envelope signed the way the server signs one, base64url-encoded:
    /// the `invite` of an `oppi://connect?v=3&invite=…` link.
    static func signedInvite(host: String, port: Int = 443, pairingToken: String) throws -> (envelope: String, fingerprint: String) {
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation
        let fingerprint = "sha256:\(Data(SHA256.hash(data: publicKey)).base64URLEncodedString)"
        let payload = try JSONSerialization.data(withJSONObject: [
            "v": 3, "host": host, "port": port, "scheme": "https", "token": "",
            "pairingToken": pairingToken, "name": "Review", "fingerprint": fingerprint,
        ] as [String: Any])
        let envelope = try JSONSerialization.data(withJSONObject: [
            "v": 3,
            "signedPayload": payload.base64URLEncodedString,
            "publicKey": publicKey.base64URLEncodedString,
            "signature": try key.signature(for: payload).base64URLEncodedString,
        ] as [String: Any])
        return (envelope.base64URLEncodedString, fingerprint)
    }
}

@MainActor
@Suite("WhatsNewManager")
struct WhatsNewManagerTests {
    @Test func releaseIdentifierIncludesBuildNumber() {
        #expect(WhatsNewManager.releaseIdentifier(marketingVersion: "1.1.0", buildNumber: "40") == "1.1.0 (40)")
        #expect(WhatsNewManager.releaseIdentifier(marketingVersion: "1.1.0", buildNumber: "") == "1.1.0")
    }

    @Test func firstInstallDoesNotShowChangelog() {
        #expect(WhatsNewManager.shouldShowChangelog(lastSeenVersion: nil, releaseBuild: 45) == false)
        #expect(WhatsNewManager.shouldShowChangelog(lastSeenVersion: "", releaseBuild: 45) == false)
    }

    @Test func upgradeFromBeforeThePageShowsChangelog() {
        #expect(WhatsNewManager.shouldShowChangelog(lastSeenVersion: "1.1.0 (43)", releaseBuild: 45))
        #expect(WhatsNewManager.shouldShowChangelog(lastSeenVersion: "1.1.0", releaseBuild: 45))
    }

    @Test func laterBuildsWithTheSamePageDoNotShowItAgain() {
        #expect(WhatsNewManager.shouldShowChangelog(lastSeenVersion: "1.1.0 (45)", releaseBuild: 45) == false)
        #expect(WhatsNewManager.shouldShowChangelog(lastSeenVersion: "1.1.1 (47)", releaseBuild: 45) == false)
    }

    @Test func captionUsesMarketingVersionNotBuildDelta() {
        #expect(WhatsNewManager.caption(marketingVersion: "1.1.0") == "Version 1.1.0")
        #expect(WhatsNewManager.caption(marketingVersion: "  ") == "What’s new in this version")
        #expect(!WhatsNewManager.caption(marketingVersion: "1.1.0").contains("Build 45"))
    }
}

/// Holds an approval poll until the test releases it.
private actor InvitePollGate {
    private var heldWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var isHeld = false
    private var isReleased = false

    func waitUntilHeld() async {
        guard !isHeld else { return }
        await withCheckedContinuation { heldWaiter = $0 }
    }

    func hold() async {
        isHeld = true
        heldWaiter?.resume()
        heldWaiter = nil
        guard !isReleased else { return }
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func release() {
        isReleased = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private actor InviteBootstrapCallLog {
    private var calls: [String] = []
    func append(_ call: String) { calls.append(call) }
    func snapshot() -> [String] { calls }
}

private actor RecordingInviteBootstrapAPI: InviteBootstrapAPI {
    private let log: InviteBootstrapCallLog
    private let accessToken: String
    private let incompleteResponse: Bool
    private let approvalRequired: Bool
    /// Cancels the polling task as the poll answers enrolled.
    private let cancelOnPoll: Bool
    /// The bearer this client was created with.
    private let bearer: String
    private let deviceId: String
    private let pollGate: InvitePollGate?
    private let pairGate: InvitePollGate?
    /// Answers a withdrawal as a server from before the route.
    private let refusesWithdrawal: Bool
    private var pairedDeviceName: String?

    init(
        log: InviteBootstrapCallLog,
        accessToken: String = "at_current",
        deviceId: String = "dev_https",
        incompleteResponse: Bool = false,
        approvalRequired: Bool = false,
        cancelOnPoll: Bool = false,
        bearer: String = "",
        pollGate: InvitePollGate? = nil,
        pairGate: InvitePollGate? = nil,
        refusesWithdrawal: Bool = false
    ) {
        self.pairGate = pairGate
        self.refusesWithdrawal = refusesWithdrawal
        self.log = log
        self.accessToken = accessToken
        self.deviceId = deviceId
        self.pollGate = pollGate
        self.incompleteResponse = incompleteResponse
        self.approvalRequired = approvalRequired
        self.cancelOnPoll = cancelOnPoll
        self.bearer = bearer
    }

    private func enrolledResponse() -> PairDeviceResponse {
        PairDeviceResponse(
            deviceId: deviceId,
            accessToken: accessToken,
            expiresAt: 4_102_444_800_000,
            refreshChallenge: DeviceAuthChallenge(
                nonce: "next",
                audience: DeviceAuthSession.refreshAudience,
                expiresAt: 4_102_444_800_000
            )
        )
    }

    func lastPairedDeviceName() -> String? { pairedDeviceName }

    func startPairDevice(
        pairingToken: String,
        deviceName: String?,
        devicePublicKey: DevicePublicKey
    ) async throws -> PairDeviceStart {
        pairedDeviceName = deviceName
        await log.append("pair:\(pairingToken)")
        #expect(devicePublicKey.kty == "EC")
        #expect(devicePublicKey.crv == "P-256")
        await pairGate?.hold()
        if incompleteResponse {
            return .enrolled(PairDeviceResponse(deviceId: "", accessToken: "", expiresAt: 0, refreshChallenge: nil))
        }
        if approvalRequired {
            return .approvalRequired(PairingApprovalRequired(
                status: "approval_required",
                approvalId: "pa_test",
                pendingToken: "pw_test",
                expiresAt: 4_102_444_800_000,
                approvalCode: "482913"
            ))
        }
        return .enrolled(enrolledResponse())
    }

    func pollPairingApprovalStatus(
        approvalId: String,
        pendingToken: String
    ) async throws -> PairingApprovalPoll {
        guard approvalRequired else { throw APIError.invalidResponse }
        await log.append("poll:\(approvalId)")
        await pollGate?.hold()
        if cancelOnPoll { withUnsafeCurrentTask { $0?.cancel() } }
        return .enrolled(enrolledResponse())
    }

    func withdrawPairingApproval(approvalId: String, pendingToken: String) async throws {
        try Task.checkCancellation()
        await log.append("withdraw:\(approvalId) \(pendingToken)")
        if refusesWithdrawal { throw APIError.server(status: 404, message: "Not found") }
    }

    func health() async throws -> Bool {
        await log.append("health")
        return true
    }

    func me() async throws -> User {
        await log.append("me")
        return User(user: "owner", name: "Owner")
    }

    func revokeAuthDevice(id: String) async throws {
        await log.append("revoke:\(id) bearer:\(bearer)")
    }
}

/// Answers the reachability check, then fails `/pair` with `error`; with
/// `failsHealth` the reachability check fails instead.
private actor FailingInviteBootstrapAPI: InviteBootstrapAPI {
    private let log: InviteBootstrapCallLog
    private let error: Error
    private let failsHealth: Bool

    init(log: InviteBootstrapCallLog, error: Error, failsHealth: Bool = false) {
        self.log = log
        self.error = error
        self.failsHealth = failsHealth
    }

    func startPairDevice(
        pairingToken: String,
        deviceName _: String?,
        devicePublicKey _: DevicePublicKey
    ) async throws -> PairDeviceStart {
        await log.append("pair:\(pairingToken)")
        throw error
    }

    func pollPairingApprovalStatus(
        approvalId: String,
        pendingToken: String
    ) async throws -> PairingApprovalPoll {
        throw error
    }

    func withdrawPairingApproval(approvalId _: String, pendingToken _: String) async throws { throw error }

    func health() async throws -> Bool {
        await log.append("health")
        if failsHealth { throw error }
        return true
    }
    func me() async throws -> User { throw error }
    func revokeAuthDevice(id _: String) async throws { throw error }
}
