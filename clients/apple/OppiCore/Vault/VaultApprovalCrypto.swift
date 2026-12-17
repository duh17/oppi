import CryptoKit
import Foundation

/// Errors thrown while validating vault enrollment codes, sealed API keys, or approval payloads.
enum VaultApprovalCryptoError: Error, Equatable, LocalizedError, Sendable {
    case invalidBrokerPublicKey
    case brokerKeyIdMismatch
    case invalidCandidatePublicKey
    case invalidPayloadEncoding
    case unsupportedPayloadVersion(Int)
    case invalidPayloadType(String)
    case foreignBrokerId(expected: String, actual: String)
    case unrenderableAction(String)
    case invalidDisplayContent
    case missingSealedDigest
    case sealedDigestMismatch
    case emptyAPIKey

    var errorDescription: String? {
        switch self {
        case .invalidBrokerPublicKey:
            "The server returned an invalid vault broker public key."
        case .brokerKeyIdMismatch:
            "The vault broker key id does not match its public key."
        case .invalidCandidatePublicKey:
            "The approver public key must be a 65-byte uncompressed P-256 key."
        case .invalidPayloadEncoding:
            "The approval request payload could not be decoded."
        case .unsupportedPayloadVersion(let version):
            "This approval request uses unsupported payload version \(version)."
        case .invalidPayloadType(let type):
            "This request is not a valid vault approval payload (\(type))."
        case .foreignBrokerId:
            "Refusing to sign: this approval request belongs to a different vault broker."
        case .unrenderableAction(let action):
            "Refusing to sign: this app cannot render vault action \"\(action)\"."
        case .invalidDisplayContent:
            "Refusing to sign: this approval request is missing required display rows."
        case .missingSealedDigest:
            "Refusing to sign: this sealed key request is missing its ciphertext digest."
        case .sealedDigestMismatch:
            "Refusing to sign: this sealed key was not sealed by this device, or its digest does not match."
        case .emptyAPIKey:
            "API key cannot be empty."
        }
    }
}

/// X-Wing HPKE-sealed API key ready for `POST /vault/sealed-put`, with the local digest to verify
/// against the broker's approval payload before signing.
struct SealedVaultAPIKey: Equatable, Sendable {
    let encB64: String
    let ctB64: String
    /// Lowercase hex SHA-256 of `enc || ct`.
    let sealedDigest: String
}

/// Strictly validated approval payload ready to display and sign over `payloadBytes`.
struct ValidatedVaultApproval: Equatable, Sendable {
    let id: String
    /// Exact UTF-8 bytes produced by the broker. ECDSA P-256/SHA-256 signs these bytes directly.
    let payloadBytes: Data
    let payload: VaultApprovalPayload
    let title: String
    let rows: [VaultApprovalDisplayRow]
}

/// Pure cryptographic and validation primitives for Login Vault slice 3:
/// - 80-bit Crockford Base32 enrollment code binding broker X-Wing key `B` and phone P-256 key `P`
/// - X-Wing HPKE (`XWingMLKEM768X25519_SHA256_AES_GCM_256`) sealing of typed API keys
/// - Fail-closed approval payload verification (broker id pin, renderable action, `sealedDigest`)
enum VaultApprovalCrypto {
    static let xwingPublicKeyBytes = 1216
    static let p256X963Bytes = 65
    static let enrollmentCodeDomain = Data("oppi-vault-enroll-v1\0".utf8)
    static let sealInfoPrefix = "oppi-vault-seal-v1"
    static let adminBinPath = "/Library/Application Support/OppiVault/bin/oppi-vault-admin"

    private static let crockfordAlphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// First 16 bytes of SHA-256 of the raw 1,216-byte X-Wing public key, as 32 lowercase hex chars.
    static func brokerKeyId(forPublicKey publicKey: Data) throws -> String {
        guard publicKey.count == xwingPublicKeyBytes else {
            throw VaultApprovalCryptoError.invalidBrokerPublicKey
        }
        return hexString(Data(SHA256.hash(data: publicKey).prefix(16)))
    }

    /// First 16 bytes of SHA-256 of the 65-byte uncompressed X9.63 P-256 public key (32 hex chars).
    static func approverId(forPublicKeyX963 publicKeyX963: Data) throws -> String {
        guard publicKeyX963.count == p256X963Bytes, publicKeyX963.first == 0x04 else {
            throw VaultApprovalCryptoError.invalidCandidatePublicKey
        }
        guard (try? P256.Signing.PublicKey(x963Representation: publicKeyX963)) != nil else {
            throw VaultApprovalCryptoError.invalidCandidatePublicKey
        }
        return hexString(Data(SHA256.hash(data: publicKeyX963).prefix(16)))
    }

    /// 80-bit enrollment code:
    /// `Crockford-base32(SHA-256("oppi-vault-enroll-v1\0" || B || P_x963))[:16]` in 4×4 groups.
    static func enrollmentCode(brokerPublicKey: Data, candidatePublicKeyX963: Data) throws -> String {
        guard brokerPublicKey.count == xwingPublicKeyBytes else {
            throw VaultApprovalCryptoError.invalidBrokerPublicKey
        }
        _ = try approverId(forPublicKeyX963: candidatePublicKeyX963)
        var hasher = SHA256()
        hasher.update(data: enrollmentCodeDomain)
        hasher.update(data: brokerPublicKey)
        hasher.update(data: candidatePublicKeyX963)
        let digest = Array(hasher.finalize())
        return encodeCrockford80Bits(digest)
    }

    /// Exact `sudo` command to run from a separate macOS admin account.
    static func enrollmentAdminCommand(code: String) -> String {
        "/usr/bin/sudo '\(adminBinPath)' approver add \(code)"
    }

    /// Escape any scalar outside printable ASCII (0x20...0x7e) so control and bidi overrides
    /// cannot hide or reorder characters in approval display rows.
    static func escapeForDisplay(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            if scalar.value >= 0x20, scalar.value <= 0x7E {
                out.unicodeScalars.append(scalar)
            } else {
                out.append(String(format: "\\u%04x", scalar.value))
            }
        }
        return out
    }

    /// Seal a typed API key to the pinned broker X-Wing public key using RFC 9180 HPKE base mode:
    /// `info = "oppi-vault-seal-v1" || brokerKeyId`, `aad = providerId`.
    static func sealAPIKey(
        _ apiKey: String,
        providerId: String,
        brokerPublicKey: Data,
        brokerKeyId: String
    ) throws -> SealedVaultAPIKey {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw VaultApprovalCryptoError.emptyAPIKey
        }
        let derivedBrokerId = try Self.brokerKeyId(forPublicKey: brokerPublicKey)
        guard derivedBrokerId == brokerKeyId else {
            throw VaultApprovalCryptoError.brokerKeyIdMismatch
        }

        let recipientKey: XWingMLKEM768X25519.PublicKey
        do {
            recipientKey = try XWingMLKEM768X25519.PublicKey(rawRepresentation: brokerPublicKey)
        } catch {
            throw VaultApprovalCryptoError.invalidBrokerPublicKey
        }

        let info = Data("\(sealInfoPrefix)\(brokerKeyId)".utf8)
        let aad = Data(providerId.utf8)

        struct Plaintext: Encodable {
            let v: Int
            let key: String
        }
        let plaintext = try JSONEncoder().encode(Plaintext(v: 1, key: trimmed))

        var sender = try HPKE.Sender(
            recipientKey: recipientKey,
            ciphersuite: .XWingMLKEM768X25519_SHA256_AES_GCM_256,
            info: info
        )
        let ciphertext = try sender.seal(plaintext, authenticating: aad)
        let encapsulatedKey = sender.encapsulatedKey

        var digestHasher = SHA256()
        digestHasher.update(data: encapsulatedKey)
        digestHasher.update(data: ciphertext)
        let sealedDigest = hexString(Data(digestHasher.finalize()))

        return SealedVaultAPIKey(
            encB64: encapsulatedKey.base64EncodedString(),
            ctB64: ciphertext.base64EncodedString(),
            sealedDigest: sealedDigest
        )
    }

    /// Best-effort decode for list views (tolerates unknown actions so the list never crashes).
    static func decodePayloadForList(payloadB64: String) -> VaultApprovalPayload? {
        guard let bytes = Data(base64Encoded: payloadB64) else { return nil }
        return try? JSONDecoder().decode(VaultApprovalPayload.self, from: bytes)
    }

    /// Strict fail-closed validation before displaying a signable approval detail sheet or signing.
    /// Refuses foreign broker ids, unrenderable/unknown actions, malformed payloads, and any
    /// `sealed_put` whose `sealedDigest` does not match `expectedSealedDigest` or a digest sealed
    /// by this device (`knownLocalSealedDigests`).
    static func decodeAndValidateForSigning(
        payloadB64: String,
        expectedBrokerKeyId: String,
        expectedSealedDigest: String? = nil,
        knownLocalSealedDigests: Set<String> = []
    ) throws -> ValidatedVaultApproval {
        guard let payloadBytes = Data(base64Encoded: payloadB64), !payloadBytes.isEmpty else {
            throw VaultApprovalCryptoError.invalidPayloadEncoding
        }
        let payload: VaultApprovalPayload
        do {
            payload = try JSONDecoder().decode(VaultApprovalPayload.self, from: payloadBytes)
        } catch {
            throw VaultApprovalCryptoError.invalidPayloadEncoding
        }
        guard payload.v == 1 else {
            throw VaultApprovalCryptoError.unsupportedPayloadVersion(payload.v)
        }
        guard payload.type == "oppi-vault-approval" else {
            throw VaultApprovalCryptoError.invalidPayloadType(payload.type)
        }
        guard payload.broker == expectedBrokerKeyId else {
            throw VaultApprovalCryptoError.foreignBrokerId(
                expected: expectedBrokerKeyId,
                actual: payload.broker
            )
        }
        guard payload.action.isRenderableForSigning else {
            throw VaultApprovalCryptoError.unrenderableAction(payload.action.rawValue)
        }
        let title = escapeForDisplay(payload.display.title.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !title.isEmpty, !payload.display.rows.isEmpty else {
            throw VaultApprovalCryptoError.invalidDisplayContent
        }
        let sanitizedRows: [VaultApprovalDisplayRow] = try payload.display.rows.map { row in
            let label = escapeForDisplay(row.label.trimmingCharacters(in: .whitespacesAndNewlines))
            let value = escapeForDisplay(row.value)
            guard !label.isEmpty, !value.isEmpty else {
                throw VaultApprovalCryptoError.invalidDisplayContent
            }
            return VaultApprovalDisplayRow(label: label, value: value, warn: row.warn)
        }
        if payload.action == .sealedPut {
            guard let digest = payload.sealedDigest, isValidHex64(digest) else {
                throw VaultApprovalCryptoError.missingSealedDigest
            }
            if let expectedSealedDigest {
                guard digest == expectedSealedDigest else {
                    throw VaultApprovalCryptoError.sealedDigestMismatch
                }
            } else {
                guard knownLocalSealedDigests.contains(digest) else {
                    throw VaultApprovalCryptoError.sealedDigestMismatch
                }
            }
        } else if expectedSealedDigest != nil {
            throw VaultApprovalCryptoError.sealedDigestMismatch
        }
        return ValidatedVaultApproval(
            id: payload.id,
            payloadBytes: payloadBytes,
            payload: payload,
            title: title,
            rows: sanitizedRows
        )
    }

    private static func isValidHex64(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x61 && scalar.value <= 0x66)
        }
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func encodeCrockford80Bits(_ bytes: [UInt8]) -> String {
        precondition(bytes.count >= 10)
        var chars: [Character] = []
        chars.reserveCapacity(16)
        for offset in stride(from: 0, to: 10, by: 5) {
            let b0 = Int(bytes[offset])
            let b1 = Int(bytes[offset + 1])
            let b2 = Int(bytes[offset + 2])
            let b3 = Int(bytes[offset + 3])
            let b4 = Int(bytes[offset + 4])
            let indices = [
                (b0 >> 3) & 31,
                ((b0 & 7) << 2) | (b1 >> 6),
                (b1 >> 1) & 31,
                ((b1 & 1) << 4) | (b2 >> 4),
                ((b2 & 15) << 1) | (b3 >> 7),
                (b3 >> 2) & 31,
                ((b3 & 3) << 3) | (b4 >> 5),
                b4 & 31,
            ]
            for index in indices {
                chars.append(crockfordAlphabet[index])
            }
        }
        let raw = String(chars)
        let g1 = raw.prefix(4)
        let g2 = raw.dropFirst(4).prefix(4)
        let g3 = raw.dropFirst(8).prefix(4)
        let g4 = raw.dropFirst(12).prefix(4)
        return "\(g1)-\(g2)-\(g3)-\(g4)"
    }
}
