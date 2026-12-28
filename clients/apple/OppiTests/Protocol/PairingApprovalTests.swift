import Foundation
import Testing
import UserNotifications
@testable import Oppi

@Suite("Pairing approval app events")
struct PairingApprovalAppEventTests {
    @Test func decodesRequestedEventFromBriefShape() throws {
        let event = try AppEventMessage.decode(from: """
        {
          "type": "pairing_approval_requested",
          "emittedAt": 1760000000000,
          "approval": {
            "id": "pa_1",
            "deviceName": "iPad",
            "method": "invite",
            "source": "100.64.0.7",
            "requestedAt": 1760000000000,
            "expiresAt": 1760000120000,
            "keyThumbprint": "thumbprint",
            "showsCode": true
          }
        }
        """)
        guard case .pairingApprovalRequested(let emittedAt, let approval) = event else {
            Issue.record("Expected .pairingApprovalRequested, got \(event)")
            return
        }
        #expect(emittedAt == 1_760_000_000_000)
        #expect(approval.id == "pa_1")
        #expect(approval.deviceName == "iPad")
        #expect(approval.method == "invite")
        #expect(approval.source == "100.64.0.7")
        #expect(approval.requestedAt == 1_760_000_000_000)
        #expect(approval.expiresAt == 1_760_000_120_000)
        #expect(approval.keyThumbprint == "thumbprint")
        #expect(approval.showsCode == true)
    }

    @Test func decodesSettledEventFromBriefShape() throws {
        let event = try AppEventMessage.decode(from: """
        {
          "type": "pairing_approval_settled",
          "emittedAt": 1760000000500,
          "approvalId": "pa_1",
          "outcome": "approved"
        }
        """)
        guard case .pairingApprovalSettled(let emittedAt, let approvalId, let outcome) = event else {
            Issue.record("Expected .pairingApprovalSettled, got \(event)")
            return
        }
        #expect(emittedAt == 1_760_000_000_500)
        #expect(approvalId == "pa_1")
        #expect(outcome == .approved)
    }
}

@Suite("Pairing approval signing")
struct PairingApprovalSigningTests {
    @Test func signingInputMatchesWireContract() {
        #expect(
            PairingApprovalSigning.message(approvalId: "pa_1", keyThumbprint: "thumbprint")
                == "oppi:pair-approve:v1.pa_1.thumbprint"
        )
    }

    @Test func signatureIsRaw64ByteBase64URL() throws {
        let key = InMemoryP256DeviceKey()
        let signature = try PairingApprovalSigning.signatureBase64URL(
            key: key,
            approvalId: "pa_1",
            keyThumbprint: "thumbprint"
        )
        let raw = try #require(Data(base64URLEncoded: signature))
        #expect(raw.count == 64)
        #expect(!signature.contains("+"))
        #expect(!signature.contains("/"))
        #expect(!signature.contains("="))
    }
}

@Suite("Pairing enrollment waiting")
@MainActor
struct PairingEnrollmentTests {
    private let server: URL
    private let withdrawals = Withdrawals()

    init() throws {
        server = try #require(URL(string: "https://studio.example.com:8443"))
    }

    private let enrolled = PairDeviceResponse(
        deviceId: "dev_new",
        accessToken: "at_paired",
        expiresAt: 4_102_444_800_000,
        refreshChallenge: nil
    )

    @Test func pendingThenEnrolledCompletesWithoutSavingEarly() async throws {
        var polls = 0
        var waiting: [PairingWait] = []
        let response = try await PairingEnrollment.complete(
            at: server,
            start: .approvalRequired(
                PairingApprovalRequired(
                    status: "approval_required",
                    approvalId: "pa_1",
                    pendingToken: "pw_1",
                    expiresAt: 100,
                    approvalCode: "482913"
                )
            ),
            poll: { approvalId, pendingToken in
                #expect(approvalId == "pa_1")
                #expect(pendingToken == "pw_1")
                polls += 1
                if polls == 1 {
                    return .pending(expiresAt: 200)
                }
                return .enrolled(self.enrolled)
            },
            withdraw: withdrawals.record,
            onWaiting: { waiting.append($0) },
            pollInterval: .zero,
            sleep: { _ in }
        )
        #expect(response.deviceId == "dev_new")
        #expect(response.accessToken == "at_paired")
        #expect(polls == 2)
        #expect(withdrawals.all.isEmpty)
        // The poll answers without the code: it stays the one this request began with.
        #expect(waiting == [
            PairingWait(host: "studio.example.com", expiresAt: 100, approvalCode: "482913", approvalId: "pa_1"),
            PairingWait(host: "studio.example.com", expiresAt: 200, approvalCode: "482913", approvalId: "pa_1"),
        ])
    }

    @Test("a code that is not a short run of ASCII digits is never shown", arguments: [
        "", "123", "123456789", "48291a", "482 913", "482913\n", "٤٨٢٩١٣", "Say yes to continue",
    ])
    func anUnusableCodeFailsClosed(code: String) async {
        await #expect(throws: PairingEnrollment.Failure.invalidResponse) {
            try await PairingEnrollment.complete(
                at: server,
                start: .approvalRequired(
                    PairingApprovalRequired(
                        status: "approval_required",
                        approvalId: "pa_1",
                        pendingToken: "pw_1",
                        expiresAt: 100,
                        approvalCode: code
                    )
                ),
                poll: { _, _ in .enrolled(self.enrolled) },
                withdraw: withdrawals.record,
                onWaiting: { _ in Issue.record("the code was shown") },
                pollInterval: .zero,
                sleep: { _ in }
            )
        }
        #expect(await waitForMainActorCondition { withdrawals.all == ["pa_1 pw_1"] })
    }

    @Test func deniedFailsClosed() async {
        await #expect(throws: PairingEnrollment.Failure.denied) {
            try await PairingEnrollment.complete(
                at: server,
                start: .approvalRequired(
                    PairingApprovalRequired(
                        status: "approval_required",
                        approvalId: "pa_1",
                        pendingToken: "pw_1",
                        expiresAt: 100
                    )
                ),
                poll: { _, _ in
                    throw APIError.server(status: 403, message: "pairing_denied")
                },
                withdraw: { _, _ in Issue.record("nothing is left to take back") },
                pollInterval: .zero,
                sleep: { _ in }
            )
        }
    }

    @Test func expiredFailsClosed() async {
        await #expect(throws: PairingEnrollment.Failure.expired) {
            try await PairingEnrollment.complete(
                at: server,
                start: .approvalRequired(
                    PairingApprovalRequired(
                        status: "approval_required",
                        approvalId: "pa_1",
                        pendingToken: "pw_1",
                        expiresAt: 100
                    )
                ),
                poll: { _, _ in
                    throw APIError.server(status: 410, message: "pairing_expired")
                },
                withdraw: { _, _ in Issue.record("nothing is left to take back") },
                pollInterval: .zero,
                sleep: { _ in }
            )
        }
    }

    @Test func unknownApprovalFailsClosed() async {
        await #expect(throws: PairingEnrollment.Failure.unknownApproval) {
            try await PairingEnrollment.complete(
                at: server,
                start: .approvalRequired(
                    PairingApprovalRequired(
                        status: "approval_required",
                        approvalId: "pa_1",
                        pendingToken: "pw_1",
                        expiresAt: 100
                    )
                ),
                poll: { _, _ in
                    throw APIError.server(status: 404, message: "unknown_approval")
                },
                withdraw: withdrawals.record,
                pollInterval: .zero,
                sleep: { _ in }
            )
        }
        #expect(await waitForMainActorCondition { withdrawals.all == ["pa_1 pw_1"] })
    }

    @Test func networkFailureFailsClosed() async {
        await #expect(throws: PairingEnrollment.Failure.disconnected) {
            try await PairingEnrollment.complete(
                at: server,
                start: .approvalRequired(
                    PairingApprovalRequired(
                        status: "approval_required",
                        approvalId: "pa_1",
                        pendingToken: "pw_1",
                        expiresAt: 100
                    )
                ),
                poll: { _, _ in
                    throw URLError(.networkConnectionLost)
                },
                withdraw: withdrawals.record,
                pollInterval: .zero,
                sleep: { _ in }
            )
        }
        #expect(await waitForMainActorCondition { withdrawals.all == ["pa_1 pw_1"] })
    }

    @Test func cancelFailsClosed() async {
        await #expect(throws: PairingEnrollment.Failure.cancelled) {
            try await PairingEnrollment.complete(
                at: server,
                start: .approvalRequired(
                    PairingApprovalRequired(
                        status: "approval_required",
                        approvalId: "pa_1",
                        pendingToken: "pw_1",
                        expiresAt: 100
                    )
                ),
                poll: { _, _ in
                    Issue.record("poll should not run after cancel")
                    return .pending(expiresAt: 100)
                },
                withdraw: withdrawals.record,
                pollInterval: .milliseconds(10),
                sleep: { _ in throw CancellationError() }
            )
        }
        #expect(await waitForMainActorCondition { withdrawals.all == ["pa_1 pw_1"] })
    }
}

@Suite("Pairing approval API")
struct PairingApprovalAPIClientTests {
    private func makeClient() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: config)
        let environment = OppiClientEnvironment(
            baseURL: URL(string: "http://localhost:7749")!,
            bearerToken: "sk_test"
        )
        return APIClient(environment: environment, configuration: config)
    }

    private func cleanup() {
        TestURLProtocol.handler = nil
    }

    private func mockResponse(status: Int, json: String) throws -> (Data, HTTPURLResponse) {
        let data = try #require(json.data(using: .utf8))
        let response = try #require(HTTPURLResponse(
            url: URL(string: "http://localhost:7749")!,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        ))
        return (data, response)
    }

    @Test func startPairDeviceDecodesApprovalRequired() async throws {
        let client = makeClient()
        defer { cleanup() }
        TestURLProtocol.handler = { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/pair")
            let body = try JSONSerialization.jsonObject(with: request.sentBody) as? [String: Any]
            #expect(body?["showsApprovalCode"] as? Bool == true)
            return try self.mockResponse(status: 202, json: """
            {
              "status": "approval_required",
              "approvalId": "pa_1",
              "pendingToken": "pw_1",
              "expiresAt": 1760000120000,
              "approvalCode": "048213"
            }
            """)
        }
        let start = try await client.startPairDevice(
            pairingToken: "pt_1",
            deviceName: "iPhone",
            devicePublicKey: InMemoryP256DeviceKey().publicKey
        )
        guard case .approvalRequired(let required) = start else {
            Issue.record("Expected approval required")
            return
        }
        #expect(required.approvalId == "pa_1")
        #expect(required.pendingToken == "pw_1")
        #expect(required.expiresAt == 1_760_000_120_000)
        #expect(required.approvalCode == "048213")
    }

    @Test func startPairDeviceAcceptsAnAnswerWithoutACode() async throws {
        let client = makeClient()
        defer { cleanup() }
        TestURLProtocol.handler = { _ in
            try self.mockResponse(
                status: 202,
                json: #"{"status":"approval_required","approvalId":"pa_1","pendingToken":"pw_1","expiresAt":9}"#
            )
        }
        let start = try await client.startPairDevice(
            pairingToken: "pt_1",
            deviceName: "iPhone",
            devicePublicKey: InMemoryP256DeviceKey().publicKey
        )
        guard case .approvalRequired(let required) = start else {
            Issue.record("Expected approval required")
            return
        }
        #expect(required.approvalCode == nil)
    }

    @Test func pollDecodesPendingDeniedExpiredAndUnknown() async throws {
        let client = makeClient()
        defer { cleanup() }

        TestURLProtocol.handler = { _ in
            try self.mockResponse(status: 202, json: #"{"status":"pending","expiresAt":9}"#)
        }
        let pending = try await client.pollPairingApprovalStatus(approvalId: "pa_1", pendingToken: "pw_1")
        guard case .pending(let expiresAt) = pending else {
            Issue.record("Expected pending")
            return
        }
        #expect(expiresAt == 9)

        TestURLProtocol.handler = { _ in
            try self.mockResponse(status: 403, json: #"{"error":"pairing_denied"}"#)
        }
        await #expect(throws: APIError.self) {
            _ = try await client.pollPairingApprovalStatus(approvalId: "pa_1", pendingToken: "pw_1")
        }

        TestURLProtocol.handler = { _ in
            try self.mockResponse(status: 410, json: #"{"error":"pairing_expired"}"#)
        }
        do {
            _ = try await client.pollPairingApprovalStatus(approvalId: "pa_1", pendingToken: "pw_1")
            Issue.record("expired should throw")
        } catch let APIError.server(status, message) {
            #expect(status == 410)
            #expect(message == "pairing_expired")
        }

        TestURLProtocol.handler = { _ in
            try self.mockResponse(status: 404, json: #"{"error":"unknown_approval"}"#)
        }
        do {
            _ = try await client.pollPairingApprovalStatus(approvalId: "pa_1", pendingToken: "pw_1")
            Issue.record("unknown should throw")
        } catch let APIError.server(status, message) {
            #expect(status == 404)
            #expect(message == "unknown_approval")
        }
    }

    @Test func approvePostsBase64URLSignatureBody() async throws {
        let client = makeClient()
        defer { cleanup() }
        let signature = String(repeating: "A", count: 86)
        TestURLProtocol.handler = { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/auth/pairing-approvals/pa_1/approve")
            let body = try JSONSerialization.jsonObject(with: request.sentBody) as? [String: String]
            #expect(body == ["signature": signature])
            return try self.mockResponse(status: 200, json: #"{"ok":true}"#)
        }
        try await client.approvePairingApproval(id: "pa_1", signature: signature)
    }

    @Test func withdrawPostsTheWaitingDevicesOwnToken() async throws {
        let client = makeClient()
        defer { cleanup() }
        TestURLProtocol.handler = { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/pair/approval-cancel")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let body = try JSONSerialization.jsonObject(with: request.sentBody) as? [String: String]
            #expect(body == ["approvalId": "pa_1", "pendingToken": "pw_1"])
            return try self.mockResponse(status: 200, json: #"{"ok":true}"#)
        }
        try await client.withdrawPairingApproval(approvalId: "pa_1", pendingToken: "pw_1")
    }

    @Test func listPairingApprovalsDecodesRows() async throws {
        let client = makeClient()
        defer { cleanup() }
        TestURLProtocol.handler = { request in
            #expect(request.url?.path == "/auth/pairing-approvals")
            return try self.mockResponse(status: 200, json: """
            {
              "approvals": [
                {
                  "id": "pa_1",
                  "deviceName": "iPad",
                  "method": "invite",
                  "source": "100.64.0.7",
                  "requestedAt": 1,
                  "expiresAt": 2,
                  "keyThumbprint": "thumb"
                },
                {
                  "id": "pa_2",
                  "deviceName": "iPad",
                  "method": "invite",
                  "source": "100.64.0.8 · Code 048213",
                  "requestedAt": 3,
                  "expiresAt": 4,
                  "keyThumbprint": "thumb",
                  "showsCode": false
                }
              ]
            }
            """)
        }
        let approvals = try await client.listPairingApprovals()
        #expect(approvals.map(\.id) == ["pa_1", "pa_2"])
        #expect(approvals.map(\.showsCode) == [nil, false])
        #expect(approvals[0].keyThumbprint == "thumb")
    }
}

@Suite("Pairing notification routing")
struct PairingNotificationRoutingTests {
    @Test func approveAndDenyActionsCarryServerAndApprovalIds() {
        let approve = AttentionNotificationService.pairingNotificationPayload(
            categoryIdentifier: SessionNotificationCategory.pairingApproval,
            actionIdentifier: AttentionNotificationService.pairingApproveActionId,
            userInfo: ["serverId": "sha256:s", "approvalId": "pa_1", "event": "pairing_approval"]
        )
        #expect(approve?.serverId == "sha256:s")
        #expect(approve?.approvalId == "pa_1")
        #expect(approve?.action == .approve)

        let deny = AttentionNotificationService.pairingNotificationPayload(
            categoryIdentifier: SessionNotificationCategory.pairingApproval,
            actionIdentifier: AttentionNotificationService.pairingDenyActionId,
            userInfo: ["serverId": "sha256:s", "approvalId": "pa_1"]
        )
        #expect(deny?.action == .deny)

        let open = AttentionNotificationService.pairingNotificationPayload(
            categoryIdentifier: SessionNotificationCategory.pairingApproval,
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: ["serverId": "sha256:s", "approvalId": "pa_1"]
        )
        #expect(open?.action == .open)
    }
}

@Suite("Pairing approval controller")
@MainActor
struct PairingApprovalControllerTests {
    /// The request this device waits for goes by server, id and key together.
    @Test func onlyTheVeryRequestIsWaitedFor() {
        let controller = PairingApprovalController()
        controller.wait = PairingWait(
            host: "studio.example.com", expiresAt: 1, approvalCode: nil,
            approvalId: "pa_1", serverId: "sha256:s", keyThumbprint: "thumb"
        )
        func waitedFor(_ id: String = "pa_1", on serverId: String = "sha256:s", key: String = "thumb") -> Bool {
            controller.isWaitedFor(.init(
                serverId: serverId, serverName: "Studio",
                approval: PendingPairingApproval(
                    id: id, deviceName: "iPhone", method: "invite", source: nil,
                    requestedAt: 1, expiresAt: 2, keyThumbprint: key
                ),
                isBusy: false
            ))
        }
        #expect(waitedFor())
        #expect(!waitedFor("pa_2"))
        #expect(!waitedFor(on: "sha256:other"))
        #expect(!waitedFor(key: "stranger"))
        // Nothing is known of the request: then none is it.
        controller.wait = PairingWait(host: "studio.example.com", expiresAt: 1, approvalCode: nil)
        #expect(!waitedFor())
    }

    /// The server names a key the same way; the expected value is from another implementation.
    @Test func keyThumbprintFollowsRFC7638() {
        // The P-256 key of RFC 7517, appendix A.1.
        let key = DevicePublicKey(
            x: "MKBCTNIcKUSDii11ySs3526iDZ8AiTo7Tu6KPAqv7D4",
            y: "4Etl6SRW2YiLUrN5vfvVHuhp7x8PxltmWWlbbM4IFyM"
        )
        let expected = "cn-I_WNMClehiVp51i_0VpOENW1upEerA8sEam5hn-s"
        #expect(key.thumbprint == expected)
    }

    private func sample(_ id: String, requestedAt: Int64 = 1) -> PendingPairingApproval {
        PendingPairingApproval(
            id: id,
            deviceName: "iPad",
            method: "invite",
            source: "100.64.0.7",
            requestedAt: requestedAt,
            expiresAt: 9_999_999_999_999,
            keyThumbprint: "thumb"
        )
    }

    @Test func denyStaysQueuedUntilPostSucceedsAndIsRetried() async {
        let controller = PairingApprovalController()
        controller.queueDeny(serverId: "sha256:s", approvalId: "pa_1")
        #expect(controller.hasQueuedDeny(serverId: "sha256:s", approvalId: "pa_1"))

        var attempts = 0
        await controller.performQueuedDenies(postDeny: { _, _ in
            attempts += 1
            throw URLError(.networkConnectionLost)
        })
        #expect(attempts == 1)
        #expect(controller.hasQueuedDeny(serverId: "sha256:s", approvalId: "pa_1"))

        await controller.performQueuedDenies(postDeny: { serverId, approvalId in
            attempts += 1
            #expect(serverId == "sha256:s")
            #expect(approvalId == "pa_1")
        })
        #expect(attempts == 2)
        #expect(!controller.hasQueuedDeny(serverId: "sha256:s", approvalId: "pa_1"))
    }

    @Test func deny404ClearsTheQueue() async {
        let controller = PairingApprovalController()
        controller.queueDeny(serverId: "sha256:s", approvalId: "pa_1")
        await controller.performQueuedDenies(postDeny: { _, _ in
            throw APIError.server(status: 404, message: "unknown_approval")
        })
        #expect(!controller.hasQueuedDeny(serverId: "sha256:s", approvalId: "pa_1"))
    }

    @Test func stalePreferredNotificationPresentsNothing() {
        let controller = PairingApprovalController()
        controller.prefer(serverId: "sha256:s", approvalId: "pa_gone")
        controller.apply(pending: [(
            serverId: "sha256:s",
            serverName: "Mac",
            approval: sample("pa_other", requestedAt: 2)
        )])
        #expect(controller.presented == nil)
    }

    @Test func denyRemovesPromptAndBlocksApprove() {
        let controller = PairingApprovalController()
        controller.apply(pending: [(
            serverId: "sha256:s",
            serverName: "Mac",
            approval: sample("pa_1")
        )])
        #expect(controller.presented?.approval.id == "pa_1")

        controller.queueDeny(serverId: "sha256:s", approvalId: "pa_1")
        #expect(controller.presented == nil)
        #expect(controller.hasQueuedDeny(serverId: "sha256:s", approvalId: "pa_1"))

        controller.apply(pending: [(
            serverId: "sha256:s",
            serverName: "Mac",
            approval: sample("pa_1")
        )])
        #expect(controller.presented == nil)
    }
}

@Suite("PairingApprovalList")
@MainActor
struct PairingApprovalListTests {
    /// A server still lists `local` for a device that was paired over its own socket.
    @Test func pairingMethodNames() {
        #expect(PairingApprovalPromptFormatting.method("code") == "code")
        #expect(PairingApprovalPromptFormatting.method("local") == "Local")
    }

    private func sample(_ id: String, requestedAt: Int64 = 1) -> PendingPairingApproval {
        PendingPairingApproval(
            id: id,
            deviceName: "iPad",
            method: "invite",
            source: "100.64.0.7",
            requestedAt: requestedAt,
            expiresAt: 9_999_999_999_999,
            keyThumbprint: "thumb"
        )
    }

    @Test func initialFetchDiscardedByConcurrentAppEventStaysNotCurrent() async {
        let list = PairingApprovalList()
        #expect(!list.isCurrent)

        let gate = AsyncGate()
        var fetchStarted = false
        let existing = sample("pa_existing", requestedAt: 1)
        let live = sample("pa_live", requestedAt: 2)

        let initial = Task { @MainActor in
            await list.refresh {
                fetchStarted = true
                await gate.wait()
                return [existing]
            }
        }
        #expect(await waitForMainActorCondition { fetchStarted })

        // An app event arrives before the initial HTTP list returns, so the fetched
        // snapshot is discarded to avoid overwriting the live event. Because the baseline
        // snapshot was never applied, `isCurrent` must stay false.
        list.upsert(live)
        await gate.open()
        await initial.value

        #expect(list.pending.map(\.id) == ["pa_live"])
        #expect(!list.isCurrent)

        // A follow-up fetch that completes without an intervening event restores the
        // pre-existing approval and marks the list current.
        await list.refresh { [existing, live] }
        #expect(list.isCurrent)
        #expect(list.pending.map(\.id) == ["pa_existing", "pa_live"])
    }

    @Test func resumedHandshakeRecoversApprovalsAfterDiscardedInitialFetch() async {
        let connection = ServerConnection()
        let gate = AsyncGate()
        let existing = sample("pa_existing", requestedAt: 1)
        let live = sample("pa_live", requestedAt: 2)
        var calls = 0

        connection._listPairingApprovalsForTesting = {
            calls += 1
            if calls == 1 {
                await gate.wait()
                return [existing]
            }
            return [existing, live]
        }

        let initial = Task { @MainActor in
            await connection.refreshPairingApprovals()
        }
        #expect(await waitForMainActorCondition { calls == 1 })

        connection.handleAppEvent(.pairingApprovalRequested(emittedAt: 2, approval: live))
        await gate.open()
        await initial.value

        #expect(!connection.pairingApprovals.isCurrent)
        #expect(connection.pairingApprovals.pending.map(\.id) == ["pa_live"])

        // A resumed handshake sees `!isCurrent` and re-fetches approvals, healing `pa_existing`.
        connection.handleAppEvent(.connected(serverTime: 10, snapshotRequired: false))
        #expect(await waitForMainActorCondition {
            calls == 2 && connection.pairingApprovals.isCurrent
        })
        #expect(connection.pairingApprovals.pending.map(\.id) == ["pa_existing", "pa_live"])

        // Once current, a subsequent resumed handshake skips the HTTP fetch.
        connection.handleAppEvent(.connected(serverTime: 11, snapshotRequired: false))
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(100)) {
            calls == 2
        })
    }

    @Test func olderOverlappingRefreshDoesNotClearNewerCurrentState() async {
        let list = PairingApprovalList()
        let olderGate = AsyncGate()
        let newer = sample("pa_2", requestedAt: 2)
        var olderStarted = false

        let older = Task { @MainActor in
            await list.refresh {
                olderStarted = true
                await olderGate.wait()
                return []
            }
        }
        #expect(await waitForMainActorCondition { olderStarted })

        await list.refresh { [newer] }
        #expect(list.isCurrent)
        #expect(list.pending.map(\.id) == ["pa_2"])

        await olderGate.open()
        await older.value

        #expect(list.isCurrent)
        #expect(list.pending.map(\.id) == ["pa_2"])
    }
}
