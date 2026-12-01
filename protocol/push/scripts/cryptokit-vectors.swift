// CryptoKit side of the push test vectors (protocol/push/spec.md §7).
// Seals HPKE messages with the envelope v1 parameters, in each suite the server seals with: to a
// fixed test X25519 key (byte 0 = 0x02, AES-256-GCM), and to a fixed test X-Wing key (byte 0 =
// 0x03, X-Wing / AES-256-GCM). The server must open them. The app's other suite,
// ChaCha20-Poly1305, is covered by the older canary capture.
// X-Wing needs macOS 26. Run through generate-vectors.sh.
import CryptoKit
import Foundation

func base64url(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

let info = Data("oppi-push-envelope-v1".utf8)
let messages = ["{\"v\":1,\"note\":\"sealed by CryptoKit\"}", "short", String(repeating: "x", count: 512)]

func keyId(_ publicKey: Data) -> Data { Data(SHA256.hash(data: publicKey).prefix(16)) }

/// Seals every message with a fresh sender and `aad` = `version || kid`, as an envelope does.
/// HPKE.Sender takes a DHKEM key and a KEM key through two initializers, hence `makeSender`.
func sealCases(version: UInt8, kid: Data, makeSender: () throws -> HPKE.Sender) throws -> [[String: String]] {
    try messages.map { message in
        let aad = Data([version]) + kid
        var sender = try makeSender()
        let ciphertext = try sender.seal(Data(message.utf8), authenticating: aad)
        return [
            "plaintext": base64url(Data(message.utf8)),
            "aad": base64url(aad),
            "enc": base64url(sender.encapsulatedKey),
            "ciphertext": base64url(ciphertext),
        ]
    }
}

func keyEntry(privateKey: Data, publicKey: Data) -> [String: String] {
    ["privateKey": base64url(privateKey), "publicKey": base64url(publicKey), "keyId": base64url(keyId(publicKey))]
}

// Test-only private keys. Never use these keys outside tests.
let recipientRaw = Data((0..<32).map { UInt8($0) })
let otherRaw = Data((0..<32).map { UInt8(0xff - $0) })
// DHKEM(X25519, HKDF-SHA256) / HKDF-SHA256 / AES-256-GCM. CryptoKit has no named constant
// for this pair; the initializer builds it.
let suite = HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .AES_GCM_256)
let recipient = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: recipientRaw)
let other = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: otherRaw)
let publicKey = recipient.publicKey.rawRepresentation

// X-Wing / HKDF-SHA256 / AES-256-GCM, CryptoKit's named ciphersuite. An X-Wing private key is
// its 32-byte seed (`seedRepresentation`); the public key is 1,216 bytes.
let xwingSuite = HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256
let xwingRecipientSeed = Data((0..<32).map { UInt8(0x80 + $0) })
let xwingOtherSeed = Data((0..<32).map { UInt8(0x7f - $0) })
let xwingRecipient = try XWingMLKEM768X25519.PrivateKey(seedRepresentation: xwingRecipientSeed, publicKey: nil)
let xwingOther = try XWingMLKEM768X25519.PrivateKey(seedRepresentation: xwingOtherSeed, publicKey: nil)
let xwingPublicKey = xwingRecipient.publicKey.rawRepresentation

let output: [String: Any] = [
    "_meta": [
        "description": "HPKE messages sealed by CryptoKit with the push envelope v1 info and aad (version || kid): DHKEM(X25519)/HKDF-SHA256/AES-256-GCM at the top level (suite 0x02), X-Wing/HKDF-SHA256/AES-256-GCM under xwing (suite 0x03). Test keys only.",
        "generator": "protocol/push/scripts/cryptokit-vectors.swift",
        "suite": "Curve25519_HKDF_SHA256/HKDF_SHA256/AES_GCM_256",
    ],
    "info": base64url(info),
    "recipient": keyEntry(privateKey: recipientRaw, publicKey: publicKey),
    "other": keyEntry(privateKey: otherRaw, publicKey: other.publicKey.rawRepresentation),
    "cases": try sealCases(version: 0x02, kid: keyId(publicKey)) {
        try HPKE.Sender(recipientKey: recipient.publicKey, ciphersuite: suite, info: info)
    },
    "xwing": [
        "suite": "XWingMLKEM768X25519_SHA256_AES_GCM_256",
        "recipient": keyEntry(privateKey: xwingRecipientSeed, publicKey: xwingPublicKey),
        "other": keyEntry(privateKey: xwingOtherSeed, publicKey: xwingOther.publicKey.rawRepresentation),
        "cases": try sealCases(version: 0x03, kid: keyId(xwingPublicKey)) {
            try HPKE.Sender(recipientKey: xwingRecipient.publicKey, ciphersuite: xwingSuite, info: info)
        },
    ] as [String: Any],
]
let json = try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
print(String(decoding: json, as: UTF8.self))
