import CryptoKit
import Foundation
import LocalAuthentication
import Synchronization
import Testing
@testable import Oppi

@Suite("Vault slice 3: enrollment code, X-Wing sealing, payload validation, and approver key store")
struct VaultApprovalCryptoTests {
    // Published HPKE working group X-Wing seed (also checked in server/tests/push-hpke.test.ts
    // and server/tests/vault-approvals.test.ts).
    private static let xwingVectorSeed = Data(hexString: "7f9c2ba4e88f827d616045507605853ed73b8093f6efbc88eb1a6eacfa66ef26")
    // P-256 generator G (65-byte uncompressed X9.63 point).
    private static let p256Generator = Data(
        hexString: "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"
    )

    @Test("enrollment code matches TypeScript server byte-for-byte and rejects wrong broker key")
    func enrollmentCodeMatchesServerVector() throws {
        let brokerPrivate = try XWingMLKEM768X25519.PrivateKey(
            seedRepresentation: Self.xwingVectorSeed,
            publicKey: nil
        )
        let brokerPublic = brokerPrivate.publicKey.rawRepresentation
        let brokerKeyId = try VaultApprovalCrypto.brokerKeyId(forPublicKey: brokerPublic)
        let approverId = try VaultApprovalCrypto.approverId(forPublicKeyX963: Self.p256Generator)
        let code = try VaultApprovalCrypto.enrollmentCode(
            brokerPublicKey: brokerPublic,
            candidatePublicKeyX963: Self.p256Generator
        )

        #expect(brokerKeyId == "2e816deebcd76c5c80d0cd2d17447887")
        #expect(approverId == "698bea63dc44a344663ff1429aea1084")
        #expect(code == "S9XE-DTBP-95JH-E8RM")

        // A different broker key produces a completely different enrollment code.
        let otherBrokerPrivate = try XWingMLKEM768X25519.PrivateKey(
            seedRepresentation: Data(repeating: 0x77, count: 32),
            publicKey: nil
        )
        let otherCode = try VaultApprovalCrypto.enrollmentCode(
            brokerPublicKey: otherBrokerPrivate.publicKey.rawRepresentation,
            candidatePublicKeyX963: Self.p256Generator
        )
        #expect(otherCode != code)
    }

    @Test("X-Wing HPKE sealAPIKey round-trips against the published vector seed and binds info and aad")
    func xwingSealRoundTripsWithVectorKey() throws {
        let brokerPrivate = try XWingMLKEM768X25519.PrivateKey(
            seedRepresentation: Self.xwingVectorSeed,
            publicKey: nil
        )
        let brokerPublic = brokerPrivate.publicKey.rawRepresentation
        let brokerKeyId = try VaultApprovalCrypto.brokerKeyId(forPublicKey: brokerPublic)

        let sealed = try VaultApprovalCrypto.sealAPIKey(
            "sk-ant-api03-SWIFTSEALEDKEY012345",
            providerId: "anthropic",
            brokerPublicKey: brokerPublic,
            brokerKeyId: brokerKeyId
        )

        let enc = try #require(Data(base64Encoded: sealed.encB64))
        let ct = try #require(Data(base64Encoded: sealed.ctB64))
        #expect(enc.count == 1120)

        var recipient = try HPKE.Recipient(
            privateKey: brokerPrivate,
            ciphersuite: .XWingMLKEM768X25519_SHA256_AES_GCM_256,
            info: Data("oppi-vault-seal-v1\(brokerKeyId)".utf8),
            encapsulatedKey: enc
        )
        let plaintext = try recipient.open(ct, authenticating: Data("anthropic".utf8))
        struct Decoded: Decodable {
            let v: Int
            let key: String
        }
        let decoded = try JSONDecoder().decode(Decoded.self, from: plaintext)
        #expect(decoded.v == 1)
        #expect(decoded.key == "sk-ant-api03-SWIFTSEALEDKEY012345")

        // Digest matches SHA-256(enc || ct).
        var hasher = SHA256()
        hasher.update(data: enc)
        hasher.update(data: ct)
        let expectedDigest = Data(hasher.finalize()).map { String(format: "%02x", $0) }.joined()
        #expect(sealed.sealedDigest == expectedDigest)

        // Wrong AAD (providerId) fails to open.
        var wrongAadRecipient = try HPKE.Recipient(
            privateKey: brokerPrivate,
            ciphersuite: .XWingMLKEM768X25519_SHA256_AES_GCM_256,
            info: Data("oppi-vault-seal-v1\(brokerKeyId)".utf8),
            encapsulatedKey: enc
        )
        #expect(throws: Error.self) {
            _ = try wrongAadRecipient.open(ct, authenticating: Data("openai".utf8))
        }
    }

    @Test("refuses foreign broker id, unrenderable actions, and sealedDigest mismatches while escaping control and bidi chars")
    func strictPayloadValidationFailsClosed() throws {
        let pinnedBrokerId = "2e816deebcd76c5c80d0cd2d17447887"
        let validDigest = String(repeating: "a", count: 64)

        func encodePayload(_ dict: [String: Any]) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: dict)
            return data.base64EncodedString()
        }

        // 1. Foreign broker id refused.
        let foreignB64 = try encodePayload([
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": "00000000000000000000000000000000",
            "id": "req-1",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "delete",
            "display": [
                "title": "Remove credential",
                "rows": [["label": "Provider", "value": "anthropic"]],
            ],
        ])
        #expect(throws: VaultApprovalCryptoError.foreignBrokerId(
            expected: pinnedBrokerId,
            actual: "00000000000000000000000000000000"
        )) {
            _ = try VaultApprovalCrypto.decodeAndValidateForSigning(
                payloadB64: foreignB64,
                expectedBrokerKeyId: pinnedBrokerId
            )
        }

        // 2. Unrenderable / unknown action: list decoder tolerates it, signing strictly refuses it.
        let unknownActionB64 = try encodePayload([
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": pinnedBrokerId,
            "id": "req-2",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "export_everything",
            "display": [
                "title": "Future action",
                "rows": [["label": "Provider", "value": "anthropic"]],
            ],
        ])
        let listDecoded = try #require(VaultApprovalCrypto.decodePayloadForList(payloadB64: unknownActionB64))
        #expect(listDecoded.action == .unknown("export_everything"))
        #expect(throws: VaultApprovalCryptoError.unrenderableAction("export_everything")) {
            _ = try VaultApprovalCrypto.decodeAndValidateForSigning(
                payloadB64: unknownActionB64,
                expectedBrokerKeyId: pinnedBrokerId
            )
        }

        // 3. Sealed digest mismatch refused on sealed_put, AND nil expectedSealedDigest with no
        // matching local digest MUST fail closed (preventing foreign sealed_put approval from list).
        let sealedB64 = try encodePayload([
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": pinnedBrokerId,
            "id": "req-3",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "sealed_put",
            "sealedDigest": validDigest,
            "display": [
                "title": "Store sealed API key",
                "rows": [["label": "Provider", "value": "anthropic"]],
            ],
        ])
        #expect(throws: VaultApprovalCryptoError.sealedDigestMismatch) {
            _ = try VaultApprovalCrypto.decodeAndValidateForSigning(
                payloadB64: sealedB64,
                expectedBrokerKeyId: pinnedBrokerId
            )
        }
        #expect(throws: VaultApprovalCryptoError.sealedDigestMismatch) {
            _ = try VaultApprovalCrypto.decodeAndValidateForSigning(
                payloadB64: sealedB64,
                expectedBrokerKeyId: pinnedBrokerId,
                expectedSealedDigest: String(repeating: "b", count: 64)
            )
        }
        // Matching a digest recorded locally by this device succeeds even when expectedSealedDigest is nil.
        let validatedFromLocalList = try VaultApprovalCrypto.decodeAndValidateForSigning(
            payloadB64: sealedB64,
            expectedBrokerKeyId: pinnedBrokerId,
            knownLocalSealedDigests: [validDigest]
        )
        #expect(validatedFromLocalList.id == "req-3")

        // Matching digest succeeds, and control/bidi chars are escaped to printable ASCII.
        let bidiB64 = try encodePayload([
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": pinnedBrokerId,
            "id": "req-4",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "sealed_put",
            "sealedDigest": validDigest,
            "display": [
                "title": "Store\u{202E}key",
                "rows": [["label": "Provider", "value": "anthropic\nline2"]],
            ],
        ])
        let validated = try VaultApprovalCrypto.decodeAndValidateForSigning(
            payloadB64: bidiB64,
            expectedBrokerKeyId: pinnedBrokerId,
            expectedSealedDigest: validDigest
        )
        #expect(validated.title == "Store\\u202ekey")
        #expect(validated.rows.first?.value == "anthropic\\u000aline2")
    }

    @Test("VaultApproverKeyStore refuses software fallback and detects Face ID biometry domain state invalidation")
    func keyStoreEnforcesEnclaveAndDetectsInvalidation() throws {
        let storage = InMemoryApproverStorage()
        let brokerPrivate = try XWingMLKEM768X25519.PrivateKey(
            seedRepresentation: Self.xwingVectorSeed,
            publicKey: nil
        )
        let brokerPublic = brokerPrivate.publicKey.rawRepresentation
        let brokerKeyId = try VaultApprovalCrypto.brokerKeyId(forPublicKey: brokerPublic)

        // When Secure Enclave is unavailable, enrollment MUST refuse (never fall back to software key).
        let noEnclaveStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { false },
            biometryProbe: { .available(Data([1, 2, 3])) }
        )
        #expect(throws: VaultApproverKeyError.secureEnclaveUnavailable) {
            _ = try noEnclaveStore.createEnrollmentKey(
                serverId: "srv-1",
                brokerKey: VaultBrokerKeyResponse(
                    brokerKeyId: brokerKeyId,
                    publicKeyB64: brokerPublic.base64EncodedString()
                ),
                label: "Test iPhone"
            )
        }

        // Seed a stored record with domainState [1, 2, 3] and verify health transitions from active -> invalidated
        // when Face ID domain state changes to [9, 9, 9], while transient lockout/unavailable never invalidates it.
        let record = VaultApproverRecord(
            brokerKeyId: brokerKeyId,
            brokerPublicKeyB64: brokerPublic.base64EncodedString(),
            approverId: "698bea63dc44a344663ff1429aea1084",
            publicKeyX963B64: Self.p256Generator.base64EncodedString(),
            sealedPrivateKeyData: Data([0x01]),
            biometryDomainState: Data([1, 2, 3]),
            label: "Owner iPhone",
            createdAt: Date(),
            invalidated: false
        )
        try storage.saveRecord(record)
        try storage.saveBrokerKeyId(brokerKeyId, forServerId: "srv-1")

        let activeStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .available(Data([1, 2, 3])) }
        )
        if case .active(let loaded) = activeStore.keyHealth(forServerId: "srv-1") {
            #expect(loaded.approverId == record.approverId)
        } else {
            Issue.record("Expected active key health when biometry domain state matches")
        }

        // Temporary lockout and temporarily disabled Face ID permission MUST NOT invalidate the key.
        let lockedOutStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .lockedOut }
        )
        if case .active(let loaded) = lockedOutStore.keyHealth(forServerId: "srv-1") {
            #expect(loaded.approverId == record.approverId)
        } else {
            Issue.record("Expected active key health during transient biometry lockout")
        }
        let unavailableStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .unavailable }
        )
        if case .active(let loaded) = unavailableStore.keyHealth(forServerId: "srv-1") {
            #expect(loaded.approverId == record.approverId)
        } else {
            Issue.record("Expected active key health during transient biometry unavailability")
        }
        #expect(!VaultApproverKeyStore.looksLikeKeyInvalidation(LAError(.biometryLockout)))
        #expect(!VaultApproverKeyStore.looksLikeKeyInvalidation(LAError(.biometryNotAvailable)))
        #expect(VaultApproverKeyStore.looksLikeKeyInvalidation(LAError(.biometryNotEnrolled)))
        #expect(VaultApproverKeyStore.looksLikeKeyInvalidation(LAError(.passcodeNotSet)))
        #expect(try storage.loadRecord(forBrokerKeyId: brokerKeyId)?.invalidated == false)

        // Real biometry domain state change invalidates the key.
        let changedBiometryStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .available(Data([9, 9, 9])) }
        )
        if case .invalidated(_, let reason) = changedBiometryStore.keyHealth(forServerId: "srv-1") {
            #expect(reason.contains("Re-enroll on your Mac"))
        } else {
            Issue.record("Expected invalidated key health after Face ID domain state changed")
        }

        // Unenrolled biometry also invalidates the key.
        let unenrolledStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .unenrolled }
        )
        if case .invalidated(_, let reason) = unenrolledStore.keyHealth(forServerId: "srv-1") {
            #expect(reason.contains("Re-enroll on your Mac"))
        } else {
            Issue.record("Expected invalidated key health when biometry is unenrolled")
        }
    }

    @Test("signApproval surfaces transient lockout as recoverable without permanently invalidating the record")
    func signApprovalDoesNotInvalidateOnTransientLockout() async throws {
        let storage = InMemoryApproverStorage()
        let brokerKeyId = "2e816deebcd76c5c80d0cd2d17447887"
        let record = VaultApproverRecord(
            brokerKeyId: brokerKeyId,
            brokerPublicKeyB64: Data(repeating: 0x42, count: 1216).base64EncodedString(),
            approverId: "698bea63dc44a344663ff1429aea1084",
            publicKeyX963B64: Self.p256Generator.base64EncodedString(),
            sealedPrivateKeyData: Data([0x01]),
            biometryDomainState: Data([1, 2, 3]),
            label: "Owner iPhone",
            createdAt: Date(),
            invalidated: false
        )
        try storage.saveRecord(record)
        try storage.saveBrokerKeyId(brokerKeyId, forServerId: "srv-lockout")

        let payloadData = try JSONSerialization.data(withJSONObject: [
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": brokerKeyId,
            "id": "req-lockout",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "delete",
            "display": ["title": "Remove credential", "rows": [["label": "Provider", "value": "anthropic"]]],
        ])
        let validated = try VaultApprovalCrypto.decodeAndValidateForSigning(
            payloadB64: payloadData.base64EncodedString(),
            expectedBrokerKeyId: brokerKeyId
        )

        let lockedOutStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .lockedOut }
        )
        await #expect(throws: VaultApproverKeyError.biometryLockedOut) {
            _ = try await lockedOutStore.signApproval(validated, forServerId: "srv-lockout")
        }
        // Key must remain valid (not permanently invalidated) after lockout clears!
        #expect(try storage.loadRecord(forBrokerKeyId: brokerKeyId)?.invalidated == false)
        let recoveredStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .available(Data([1, 2, 3])) }
        )
        if case .active(let recovered) = recoveredStore.keyHealth(forServerId: "srv-lockout") {
            #expect(recovered.approverId == record.approverId)
        } else {
            Issue.record("Expected approver key to remain active after transient lockout clears")
        }
    }

    @Test("unconfirmed enrollment candidate stays separate from active record and never overwrites good pin until confirmed")
    func enrollmentCandidateStaysSeparateUntilConfirmed() async throws {
        let storage = InMemoryApproverStorage()
        let store = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .available(Data([1, 2, 3])) }
        )
        let realBrokerPrivate = try XWingMLKEM768X25519.PrivateKey(
            seedRepresentation: Self.xwingVectorSeed,
            publicKey: nil
        )
        let realBrokerPub = realBrokerPrivate.publicKey.rawRepresentation
        let realBrokerId = try VaultApprovalCrypto.brokerKeyId(forPublicKey: realBrokerPub)

        let attackerBrokerPrivate = try XWingMLKEM768X25519.PrivateKey(
            seedRepresentation: Data(repeating: 0x99, count: 32),
            publicKey: nil
        )
        let attackerBrokerPub = attackerBrokerPrivate.publicKey.rawRepresentation
        let attackerBrokerId = try VaultApprovalCrypto.brokerKeyId(forPublicKey: attackerBrokerPub)
        #expect(attackerBrokerId != realBrokerId)

        // 1. Initial enrollment with an unconfirmed candidate (B'): keyHealth MUST stay .notEnrolled
        // and signApproval MUST refuse.
        let unconfirmedRecord = VaultApproverRecord(
            brokerKeyId: attackerBrokerId,
            brokerPublicKeyB64: attackerBrokerPub.base64EncodedString(),
            approverId: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            publicKeyX963B64: Self.p256Generator.base64EncodedString(),
            sealedPrivateKeyData: Data([0x02]),
            biometryDomainState: Data([1, 2, 3]),
            label: "Owner iPhone",
            createdAt: Date(),
            invalidated: false
        )
        let attackerCandidate = VaultEnrollmentCandidate(
            record: unconfirmedRecord,
            enrollmentCode: "AAAA-BBBB-CCCC-DDDD",
            adminCommand: VaultApprovalCrypto.enrollmentAdminCommand(code: "AAAA-BBBB-CCCC-DDDD")
        )
        try store.savePendingEnrollmentCandidate(attackerCandidate, forServerId: "srv-enroll")

        #expect(store.keyHealth(forServerId: "srv-enroll") == .notEnrolled)
        #expect(store.pendingEnrollmentCandidate(forServerId: "srv-enroll") == attackerCandidate)

        let attackerPayload = try JSONSerialization.data(withJSONObject: [
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": attackerBrokerId,
            "id": "req-unconfirmed",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "delete",
            "display": ["title": "Remove credential", "rows": [["label": "Provider", "value": "anthropic"]]],
        ])
        let validatedAttacker = try VaultApprovalCrypto.decodeAndValidateForSigning(
            payloadB64: attackerPayload.base64EncodedString(),
            expectedBrokerKeyId: attackerBrokerId
        )
        await #expect(throws: VaultApproverKeyError.notEnrolled) {
            _ = try await store.signApproval(validatedAttacker, forServerId: "srv-enroll")
        }

        // Confirming with the wrong approver id is refused.
        #expect(throws: VaultApproverKeyError.noPendingEnrollment) {
            _ = try store.confirmEnrollmentCandidate(
                forServerId: "srv-enroll",
                expectedApproverId: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
            )
        }
        #expect(store.keyHealth(forServerId: "srv-enroll") == .notEnrolled)

        // Discarding removes the pending candidate cleanly.
        store.discardPendingEnrollmentCandidate(forServerId: "srv-enroll")
        #expect(store.pendingEnrollmentCandidate(forServerId: "srv-enroll") == nil)

        // 2. Confirm a real enrollment (B, P1), then attempt a re-enroll with attacker's B'.
        // The active record MUST remain (B, P1) until confirmed, and discarding leaves (B, P1) intact.
        let realRecord = VaultApproverRecord(
            brokerKeyId: realBrokerId,
            brokerPublicKeyB64: realBrokerPub.base64EncodedString(),
            approverId: "698bea63dc44a344663ff1429aea1084",
            publicKeyX963B64: Self.p256Generator.base64EncodedString(),
            sealedPrivateKeyData: Data([0x01]),
            biometryDomainState: Data([1, 2, 3]),
            label: "Owner iPhone",
            createdAt: Date(),
            invalidated: false
        )
        let realCandidate = VaultEnrollmentCandidate(
            record: realRecord,
            enrollmentCode: "S9XE-DTBP-95JH-E8RM",
            adminCommand: VaultApprovalCrypto.enrollmentAdminCommand(code: "S9XE-DTBP-95JH-E8RM")
        )
        try store.savePendingEnrollmentCandidate(realCandidate, forServerId: "srv-enroll")
        let promoted = try store.confirmEnrollmentCandidate(
            forServerId: "srv-enroll",
            expectedApproverId: realRecord.approverId
        )
        #expect(promoted == realRecord)
        #expect(store.pendingEnrollmentCandidate(forServerId: "srv-enroll") == nil)
        #expect(store.keyHealth(forServerId: "srv-enroll") == .active(realRecord))

        // Start a spoofed re-enroll with B': active pin MUST stay realBrokerId!
        try store.savePendingEnrollmentCandidate(attackerCandidate, forServerId: "srv-enroll")
        #expect(store.keyHealth(forServerId: "srv-enroll") == .active(realRecord))
        store.discardPendingEnrollmentCandidate(forServerId: "srv-enroll")
        #expect(store.keyHealth(forServerId: "srv-enroll") == .active(realRecord))
    }

    @Test("VaultStatusSectionModel renders invalidated banner, pending approvals tolerance, and hides enrollment on unsupported platform")
    func sectionModelCoversApproverAndPendingApprovalStates() throws {
        let brokerKeyId = "2e816deebcd76c5c80d0cd2d17447887"
        let record = VaultApproverRecord(
            brokerKeyId: brokerKeyId,
            brokerPublicKeyB64: Data(repeating: 0x42, count: 1216).base64EncodedString(),
            approverId: "698bea63dc44a344663ff1429aea1084",
            publicKeyX963B64: Self.p256Generator.base64EncodedString(),
            sealedPrivateKeyData: Data([0x01]),
            biometryDomainState: Data([1, 2, 3]),
            label: "Owner iPhone",
            createdAt: Date(),
            invalidated: false
        )
        let status = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            providers: [],
            routes: [
                VaultRouteStatus(
                    providerId: "anthropic",
                    origin: "https://gw.example.com",
                    pathPrefix: "/v1/messages",
                    methods: ["POST"],
                    reason: "Approved on phone",
                    channel: .phone,
                    approvedAt: 1_800_000_000_000,
                    approverId: record.approverId,
                    allowPrivate: nil
                ),
            ],
            waitingRoutes: [
                VaultWaitingRouteStatus(
                    waitingKey: "wk-1",
                    providerId: "anthropic",
                    origin: "https://new.example.com",
                    method: "POST",
                    path: "/v1/messages",
                    approvalCommand: "sudo oppi-vault-admin route add"
                ),
            ],
            approverCount: 1,
            approvalsGated: true,
            pendingApprovalCount: 2
        )

        let unknownActionPayload = try JSONSerialization.data(withJSONObject: [
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": brokerKeyId,
            "id": "p-unknown",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "future_op",
            "display": ["title": "Future Op", "rows": [["label": "Provider", "value": "anthropic"]]],
        ]).base64EncodedString()
        let foreignPayload = try JSONSerialization.data(withJSONObject: [
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": "00000000000000000000000000000000",
            "id": "p-foreign",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "delete",
            "display": ["title": "Remove credential", "rows": [["label": "Provider", "value": "anthropic"]]],
        ]).base64EncodedString()

        let warningPayload = try JSONSerialization.data(withJSONObject: [
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": brokerKeyId,
            "id": "p-warning",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "route_add",
            "display": [
                "title": "Approve provider route",
                "rows": [
                    ["label": "Provider", "value": "mistral"],
                    ["label": "Origin", "value": "https://mistral-gateway.example.com"],
                    ["label": "Host warning", "value": "Not a built-in host for this provider", "warn": true],
                ],
            ],
        ]).base64EncodedString()
        let cleanPayload = try JSONSerialization.data(withJSONObject: [
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": brokerKeyId,
            "id": "p-clean",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "sign_in",
            "display": [
                "title": "Save provider sign-in",
                "rows": [
                    ["label": "Provider", "value": "github-copilot"],
                    ["label": "Type", "value": "OAuth sign-in"],
                ],
            ],
        ]).base64EncodedString()

        let activePendingModel = VaultStatusSectionModel(
            status: status,
            pendingApprovals: [
                VaultPendingApproval(id: "p-warning", payloadB64: warningPayload),
                VaultPendingApproval(id: "p-clean", payloadB64: cleanPayload),
            ],
            approverHealth: .active(record)
        )
        #expect(activePendingModel.pendingApprovals[0].badgeLabel == "Warning")
        #expect(activePendingModel.pendingApprovals[0].tone == .orange)
        #expect(
            activePendingModel.pendingApprovals[0].subtitle
                == "\u{26A0}\u{FE0E} Host warning: Not a built-in host for this provider"
        )
        #expect(activePendingModel.pendingApprovals[1].badgeLabel == "Review")
        #expect(activePendingModel.pendingApprovals[1].tone == .accent)
        #expect(activePendingModel.pendingApprovals[1].subtitle == "Provider: github-copilot · Type: OAuth sign-in")

        let invalidatedModel = VaultStatusSectionModel(
            status: status,
            pendingApprovals: [
                VaultPendingApproval(id: "p-unknown", payloadB64: unknownActionPayload),
                VaultPendingApproval(id: "p-foreign", payloadB64: foreignPayload),
                VaultPendingApproval(id: "p-clean", payloadB64: cleanPayload),
            ],
            approverHealth: .invalidated(record, reason: "Face ID changed. Re-enroll on your Mac.")
        )
        #expect(invalidatedModel.approverStatus?.isInvalidated == true)
        #expect(invalidatedModel.approverStatus?.title == "Face ID changed")
        #expect(
            invalidatedModel.approverStatus?.detail
                == "This device's approver key no longer works. Re-enroll to approve again."
        )
        #expect(invalidatedModel.approverStatus?.actionLabel == "Re-enroll")
        #expect(invalidatedModel.pendingApprovals.count == 3)
        #expect(invalidatedModel.pendingApprovals[0].badgeLabel == "Unsupported")
        #expect(invalidatedModel.pendingApprovals[1].badgeLabel == "Blocked")
        #expect(invalidatedModel.pendingApprovals[2].badgeLabel == "Blocked")
        #expect(invalidatedModel.pendingApprovals[2].tone == .red)
        #expect(invalidatedModel.pendingApprovals[2].subtitle == "Re-enroll to approve")
        #expect(invalidatedModel.approvedRoutes.first?.canRemove == true)
        #expect(invalidatedModel.approvedRoutes.first?.channelLabel == "Phone")

        // Catalyst (.unsupportedPlatform) hides enrollment completely.
        let catalystModel = VaultStatusSectionModel(
            status: status,
            approverHealth: .unsupportedPlatform
        )
        #expect(catalystModel.approverStatus == nil)
    }

    @Test("ModelProvidersViewController.shouldSealAPIKeys always seals with a confirmed approver regardless of server flags")
    @MainActor
    func shouldSealPolicyIgnoresServerDowngradeFlags() {
        let record = VaultApproverRecord(
            brokerKeyId: "2e816deebcd76c5c80d0cd2d17447887",
            brokerPublicKeyB64: Data(repeating: 0x42, count: 1216).base64EncodedString(),
            approverId: "698bea63dc44a344663ff1429aea1084",
            publicKeyX963B64: Self.p256Generator.base64EncodedString(),
            sealedPrivateKeyData: Data([0x01]),
            biometryDomainState: Data([1, 2, 3]),
            label: "Owner iPhone",
            createdAt: Date(),
            invalidated: false
        )
        let downgradedStatus = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            providers: [],
            routes: [],
            waitingRoutes: [],
            approverCount: 0,
            approvalsGated: false
        )
        let standardStatus = VaultStatus(
            mode: .standard,
            available: true,
            error: nil,
            providers: [],
            routes: [],
            waitingRoutes: []
        )

        #expect(ModelProvidersViewController.shouldSealAPIKeys(approverHealth: .active(record), vaultStatus: downgradedStatus))
        #expect(ModelProvidersViewController.shouldSealAPIKeys(approverHealth: .active(record), vaultStatus: standardStatus))
        #expect(ModelProvidersViewController.shouldSealAPIKeys(approverHealth: .active(record), vaultStatus: nil))
        #expect(ModelProvidersViewController.shouldSealAPIKeys(
            approverHealth: .invalidated(record, reason: "Face ID changed"),
            vaultStatus: downgradedStatus
        ))
        #expect(!ModelProvidersViewController.shouldSealAPIKeys(approverHealth: .notEnrolled, vaultStatus: downgradedStatus))
        #expect(!ModelProvidersViewController.shouldSealAPIKeys(approverHealth: .notEnrolled, vaultStatus: standardStatus))

        let gatedStatus = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            providers: [],
            routes: [],
            waitingRoutes: [],
            approverCount: 1,
            approvalsGated: true
        )
        #expect(ModelProvidersViewController.shouldSealAPIKeys(approverHealth: .notEnrolled, vaultStatus: gatedStatus))
        #expect(ModelProvidersViewController.shouldSealAPIKeys(approverHealth: .unsupportedPlatform, vaultStatus: gatedStatus))
    }

    @Test("VaultStatusSectionModel blocks foreign sealed_put, gates phone route approval on approversError/active health, and preserves distinct route channels and waitingKeys")
    func sectionModelRouteAndSealedPutEdgeCases() throws {
        let brokerKeyId = "2e816deebcd76c5c80d0cd2d17447887"
        let ownDigest = String(repeating: "c", count: 64)
        let foreignDigest = String(repeating: "d", count: 64)
        let record = VaultApproverRecord(
            brokerKeyId: brokerKeyId,
            brokerPublicKeyB64: Data(repeating: 0x42, count: 1216).base64EncodedString(),
            approverId: "698bea63dc44a344663ff1429aea1084",
            publicKeyX963B64: Self.p256Generator.base64EncodedString(),
            sealedPrivateKeyData: Data([0x01]),
            biometryDomainState: Data([1, 2, 3]),
            label: "Owner iPhone",
            createdAt: Date(),
            invalidated: false
        )

        let ownSealedPayload = try JSONSerialization.data(withJSONObject: [
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": brokerKeyId,
            "id": "p-own",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "sealed_put",
            "sealedDigest": ownDigest,
            "display": ["title": "Store sealed API key", "rows": [["label": "Provider", "value": "anthropic"]]],
        ]).base64EncodedString()
        let foreignSealedPayload = try JSONSerialization.data(withJSONObject: [
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": brokerKeyId,
            "id": "p-foreign-seal",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "sealed_put",
            "sealedDigest": foreignDigest,
            "display": ["title": "Store sealed API key", "rows": [["label": "Provider", "value": "anthropic"]]],
        ]).base64EncodedString()

        let status = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            providers: [],
            routes: [
                VaultRouteStatus(
                    providerId: "anthropic",
                    origin: "https://gw.example.com",
                    pathPrefix: "/v1/messages",
                    methods: ["POST"],
                    reason: "Admin route",
                    channel: .adminCLI,
                    approvedAt: 1_800_000_000_000,
                    allowPrivate: nil
                ),
                VaultRouteStatus(
                    providerId: "anthropic",
                    origin: "https://gw.example.com",
                    pathPrefix: "/v1/messages",
                    methods: ["POST"],
                    reason: "Phone route",
                    channel: .phone,
                    approvedAt: 1_800_000_000_000,
                    approverId: record.approverId,
                    allowPrivate: nil
                ),
            ],
            waitingRoutes: [
                VaultWaitingRouteStatus(
                    waitingKey: "wk-header-a",
                    providerId: "anthropic",
                    origin: "https://gw.example.com",
                    method: "POST",
                    path: "/v1/messages",
                    approvalCommand: "sudo add A"
                ),
                VaultWaitingRouteStatus(
                    waitingKey: "wk-header-b",
                    providerId: "anthropic",
                    origin: "https://gw.example.com",
                    method: "POST",
                    path: "/v1/messages",
                    approvalCommand: "sudo add B"
                ),
            ],
            approverCount: 1,
            approvalsGated: true
        )

        let activeModel = VaultStatusSectionModel(
            status: status,
            pendingApprovals: [
                VaultPendingApproval(id: "p-own", payloadB64: ownSealedPayload),
                VaultPendingApproval(id: "p-foreign-seal", payloadB64: foreignSealedPayload),
            ],
            approverHealth: .active(record),
            localSealedDigests: [ownDigest]
        )
        #expect(activeModel.pendingApprovals[0].badgeLabel == "Review")
        #expect(activeModel.pendingApprovals[1].badgeLabel == "Blocked")
        #expect(activeModel.pendingApprovals[1].subtitle.contains("Not sealed by this device"))
        #expect(activeModel.approvedRoutes.count == 2)
        #expect(activeModel.waitingRoutes.count == 2)
        #expect(activeModel.waitingRoutes[0].id == "wk-header-a")
        #expect(activeModel.waitingRoutes[1].id == "wk-header-b")
        #expect(activeModel.waitingRoutes[0].canRequestPhoneApproval == VaultApproverKeyStore.isPlatformSupported)

        // When approvers.json is untrusted (approversError != nil), fall back to sudo CLI command.
        let untrustedStatus = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            providers: [],
            routes: [],
            waitingRoutes: status.waitingRoutes,
            approverCount: 0,
            approvalsGated: true,
            approversError: "approvers.json is corrupt JSON"
        )
        let untrustedModel = VaultStatusSectionModel(
            status: untrustedStatus,
            approverHealth: .active(record)
        )
        #expect(untrustedModel.waitingRoutes.allSatisfy { !$0.canRequestPhoneApproval })

        // When this device is not enrolled or invalidated, fall back to sudo CLI command.
        let notEnrolledModel = VaultStatusSectionModel(status: status, approverHealth: .notEnrolled)
        #expect(notEnrolledModel.waitingRoutes.allSatisfy { !$0.canRequestPhoneApproval })
        let invalidatedModel = VaultStatusSectionModel(
            status: status,
            approverHealth: .invalidated(record, reason: "Face ID changed")
        )
        #expect(invalidatedModel.waitingRoutes.allSatisfy { !$0.canRequestPhoneApproval })

        // Local sealed digest tracking expires old entries and consumes on approval.
        let storage = InMemoryApproverStorage()
        let store = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .available(Data([1, 2, 3])) }
        )
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        store.recordLocalSealedDigest(ownDigest, forServerId: "srv-digest", now: t0)
        #expect(store.localSealedDigests(forServerId: "srv-digest", now: t0).contains(ownDigest))
        store.consumeLocalSealedDigest(ownDigest, forServerId: "srv-digest")
        #expect(!store.localSealedDigests(forServerId: "srv-digest", now: t0).contains(ownDigest))

        store.recordLocalSealedDigest(ownDigest, forServerId: "srv-digest", now: t0)
        #expect(store.localSealedDigests(forServerId: "srv-digest", now: t0.addingTimeInterval(20 * 60)).isEmpty)
    }
}

private final class InMemoryApproverStorage: VaultApproverRecordStorage, Sendable {
    private struct State: Sendable {
        var records: [String: VaultApproverRecord] = [:]
        var serverLinks: [String: String] = [:]
        var pendingCandidates: [String: VaultEnrollmentCandidate] = [:]
    }

    private let state = Mutex<State>(State())

    func loadRecord(forBrokerKeyId brokerKeyId: String) throws -> VaultApproverRecord? {
        state.withLock { $0.records[brokerKeyId] }
    }

    func saveRecord(_ record: VaultApproverRecord) throws {
        state.withLock { $0.records[record.brokerKeyId] = record }
    }

    func deleteRecord(forBrokerKeyId brokerKeyId: String) throws {
        state.withLock { _ = $0.records.removeValue(forKey: brokerKeyId) }
    }

    func loadBrokerKeyId(forServerId serverId: String) throws -> String? {
        state.withLock { $0.serverLinks[serverId] }
    }

    func saveBrokerKeyId(_ brokerKeyId: String, forServerId serverId: String) throws {
        state.withLock { $0.serverLinks[serverId] = brokerKeyId }
    }

    func deleteBrokerKeyId(forServerId serverId: String) throws {
        state.withLock { _ = $0.serverLinks.removeValue(forKey: serverId) }
    }

    func loadPendingCandidate(forServerId serverId: String) throws -> VaultEnrollmentCandidate? {
        state.withLock { $0.pendingCandidates[serverId] }
    }

    func savePendingCandidate(_ candidate: VaultEnrollmentCandidate, forServerId serverId: String) throws {
        state.withLock { $0.pendingCandidates[serverId] = candidate }
    }

    func deletePendingCandidate(forServerId serverId: String) throws {
        state.withLock { _ = $0.pendingCandidates.removeValue(forKey: serverId) }
    }
}

private extension Data {
    init(hexString: String) {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            let byte = UInt8(hexString[index..<next], radix: 16) ?? 0
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
