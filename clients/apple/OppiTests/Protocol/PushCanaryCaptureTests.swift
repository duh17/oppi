import Foundation
import Testing
@testable import Oppi

/// The end of the canary run (server/scripts/push-canary.ts): APNs payloads the real server
/// sealed and the real relay sent, opened by the Notification Service Extension's path. The
/// relay never saw the canaries; this device's key recovers them, and anything altered on
/// the way shows only the fixed fallback.
///
/// The first four payloads ran concurrently; the fifth was sealed after the server forgot the
/// device's registration and the phone registered the same push key again.
@Suite("Push canary capture")
struct PushCanaryCaptureTests {
    struct Capture: Decodable {
        let now: Double
        let serverPublicKey: String
        let serverFingerprint: String
        let canaries: [String: String]
        let apnsPayloads: [String]
    }

    struct CryptoKitVectors: Decodable {
        struct Key: Decodable { let privateKey: String; let keyId: String }
        struct XWing: Decodable { let recipient: Key; let other: Key }
        let recipient: Key
        let other: Key
        let xwing: XWing
    }

    private let capture: Capture
    private let keys: CryptoKitVectors

    init() throws {
        capture = try JSONDecoder().decode(
            Capture.self,
            from: ProtocolFixtures.data("push/vectors/canary-capture.json")
        )
        keys = try JSONDecoder().decode(
            CryptoKitVectors.self,
            from: ProtocolFixtures.data("push/vectors/cryptokit-hpke.json")
        )
    }

    private func userInfo(_ payload: String) throws -> [AnyHashable: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
    }

    private func material(privateKey: String, kem: PushEnvelope.KEM) throws -> PushKeyMaterial {
        PushKeyMaterial(
            privateKey: try #require(Data(base64URLEncoded: privateKey)),
            kem: kem,
            serverPublicKey: try #require(Data(base64URLEncoded: capture.serverPublicKey)),
            serverId: capture.serverFingerprint
        )
    }

    /// Opens payloads in order against one replay ledger file, like the extension does. The
    /// phone holds an X25519 and an X-Wing key, as the canary registers them, so a capture of
    /// either suite opens. `otherDevice` keeps both key IDs but holds another device's private
    /// keys.
    private func opener(
        otherDevice: Bool,
        ledger: URL
    ) throws -> (([AnyHashable: Any]) -> PushAlertPresentation) {
        var materials: [Data: PushKeyMaterial] = [:]
        for (kem, recipient, other) in [
            (PushEnvelope.KEM.x25519, keys.recipient, keys.other),
            (.xwing, keys.xwing.recipient, keys.xwing.other),
        ] {
            materials[try #require(Data(base64URLEncoded: recipient.keyId))] = try material(
                privateKey: (otherDevice ? other : recipient).privateKey,
                kem: kem
            )
        }
        let now = Date(timeIntervalSince1970: capture.now / 1000)
        return { userInfo in
            PushNotificationOpening.presentation(
                for: PushNotificationOpening.open(
                    userInfo: userInfo,
                    now: now,
                    key: { [materials] in materials[$0] },
                    acceptMessage: { messageId, keyId in
                        PushSharedStore.acceptMessage(
                            messageId,
                            keyId: keyId,
                            now: now,
                            ledgerURL: ledger,
                            liveKeyIds: { [keyId.base64URLEncodedString] }
                        )
                    }
                ),
                redaction: { PushRedactionSnapshot(appLockEnabled: false, lockedScopes: []) }
            )
        }
    }

    private func withOpener(
        otherDevice: Bool = false,
        _ body: (([AnyHashable: Any]) -> PushAlertPresentation) throws -> Void
    ) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-canary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(try opener(
            otherDevice: otherDevice,
            ledger: directory.appendingPathComponent("replay.json")
        ))
    }

    @Test func theRelayCarriedOnlyTheFixedTemplate() throws {
        #expect(capture.apnsPayloads.count == 3)
        for payload in capture.apnsPayloads {
            let aps = try #require(try userInfo(payload)["aps"] as? [String: Any])
            let alert = try #require(aps["alert"] as? [String: String])
            #expect(alert == ["title": PushAlertPresentation.fallbackTitle, "body": PushAlertPresentation.fallbackBody])
            for canary in capture.canaries.values { #expect(!payload.contains(canary)) }
        }
    }

    @Test func thisDevicesKeyRecoversTheCanaries() throws {
        let serverKey = try #require(Data(base64URLEncoded: capture.serverPublicKey))
        #expect(serverKey.sha256Fingerprint == capture.serverFingerprint)

        try withOpener { open in
            let alerts = try capture.apnsPayloads.map { open(try userInfo($0)) }
            let name = try #require(capture.canaries["sessionName"])
            // The first two sends ran concurrently, so APNs saw them in any order.
            let agentTitle = try #require(capture.canaries["agentTitle"])
            #expect(Set(alerts.prefix(2).map(\.title)) == ["Needs Approval", agentTitle])
            // The agent's own words reach only this device.
            #expect(alerts.contains { $0.body == capture.canaries["agentMessage"] })
            #expect(alerts.allSatisfy { $0.subtitle == name })
            #expect(alerts.allSatisfy { $0.userInfo["sessionId"] == capture.canaries["sessionId"] })
            #expect(alerts.allSatisfy { $0.userInfo["workspaceId"] == capture.canaries["workspaceId"] })
        }
    }

    @Test func aPushAfterReRegisteringTheSameKeyOpens() throws {
        // Regression: replay state was a per-key sequence number the server restarted at 1
        // whenever it recreated a registration, while the phone kept the key and its window.
        try withOpener { open in
            let payloads = try capture.apnsPayloads.map { try userInfo($0) }
            for payload in payloads.prefix(2) { #expect(open(payload) != .fallback) }
            let afterReregistration = try #require(payloads.last)
            #expect(open(afterReregistration).title == "Question")
            #expect(open(afterReregistration) == .fallback)
        }
    }

    @Test func aReplayedPushShowsTheFallback() throws {
        try withOpener { open in
            let first = try userInfo(try #require(capture.apnsPayloads.first))
            #expect(open(first) != .fallback)
            #expect(open(first) == .fallback)
        }
    }

    @Test func aTamperedPushShowsTheFallback() throws {
        var info = try userInfo(try #require(capture.apnsPayloads.first))
        var envelope = Array(try #require(info["e"] as? String))
        let index = envelope.count / 2
        envelope[index] = envelope[index] == "A" ? "B" : "A"
        info["e"] = String(envelope)
        try withOpener { open in #expect(open(info) == .fallback) }
    }

    @Test func anotherKeyCannotOpenIt() throws {
        // The right key ID with another device's private key: HPKE refuses.
        let info = try userInfo(try #require(capture.apnsPayloads.first))
        try withOpener(otherDevice: true) { open in #expect(open(info) == .fallback) }
    }

    @Test func anOversizedEnvelopeShowsTheFallback() throws {
        var info = try userInfo(try #require(capture.apnsPayloads.first))
        info["e"] = try #require(info["e"] as? String) + "AAAA"
        try withOpener { open in #expect(open(info) == .fallback) }
    }
}
