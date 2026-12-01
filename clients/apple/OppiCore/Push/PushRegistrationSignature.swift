import CryptoKit
import Foundation

/// Bytes the device key signs for `PUT /me/push-registration` (spec §5), so a proxy on the
/// paired channel cannot swap the push keys or the send token.
enum PushRegistrationSignature {
    /// `signature`: the X25519 push key and the send token.
    static func message(
        deviceId: String,
        serverFingerprint: String,
        keyId: String,
        publicKey: Data,
        sendToken: String,
        relay: String,
        issuedAt: Int64
    ) -> Data {
        lines([
            "oppi-push-registration-v1",
            deviceId,
            serverFingerprint,
            keyId,
            sha256(publicKey),
            sha256(Data(sendToken.utf8)),
            relay,
            String(issuedAt),
        ])
    }

    /// `pqSignature`: the X-Wing push key, with the X25519 key and send token it goes with. A
    /// message of its own, not a line in the first: an older server rebuilds that one exactly
    /// and would refuse the registration.
    static func pqMessage(
        deviceId: String,
        serverFingerprint: String,
        pqKeyId: String,
        pqPublicKey: Data,
        keyId: String,
        sendToken: String,
        relay: String,
        issuedAt: Int64
    ) -> Data {
        lines([
            "oppi-push-registration-pq-v1",
            deviceId,
            serverFingerprint,
            pqKeyId,
            sha256(pqPublicKey),
            keyId,
            sha256(Data(sendToken.utf8)),
            relay,
            String(issuedAt),
        ])
    }

    private static func sha256(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).base64URLEncodedString
    }

    private static func lines(_ lines: [String]) -> Data {
        Data(lines.joined(separator: "\n").utf8)
    }
}
