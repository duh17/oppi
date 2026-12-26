import Foundation

/// This device as one paired server knows it, to sign what its access token alone may not do there.
struct DeviceSigner: Sendable {
    let deviceId: String
    /// The server's identity fingerprint, as this device pinned it at pairing.
    let server: String
    /// The key this device is paired by, which its access is renewed with too.
    let key: any DeviceKey

    /// The signature over `lines`, joined by a line feed. The first says what it is for, so that it stands for
    /// nothing else this key signs. A value that isn't one line is never signed: it could pass for two.
    func sign(_ lines: [String]) throws -> String {
        guard lines.allSatisfy({ !$0.isEmpty && !$0.unicodeScalars.contains { $0.properties.generalCategory == .control } }) else {
            throw DeviceSignerError.unsound
        }
        return try key.sign(Data(lines.joined(separator: "\n").utf8)).base64URLEncodedString
    }
}

enum DeviceSignerError: LocalizedError {
    case unsound

    var errorDescription: String? { String(localized: "The server sent something this device can\u{2019}t sign.") }
}

extension ServerConnection {
    /// Nil while this device isn't signed in to the server with a key of its own.
    var deviceSigner: DeviceSigner? {
        guard let server = currentServerId, let deviceId = attachedDeviceId, let key = try? loadDeviceKey() else { return nil }
        return DeviceSigner(deviceId: deviceId, server: server, key: key)
    }
}

/// How a provider is signed in to, as `capabilities.providerSignIn` names the ways.
enum ProviderSignInMethod: String, Encodable, Sendable {
    case oauth
    case apiKey = "api_key"
}

extension ProviderSignInTarget {
    /// What this device signs to start a sign-in, as the server puts it together itself.
    func signedLines(method: ProviderSignInMethod, person: String, device: String, server: String, nonce: String) -> [String] {
        [
            "oppi-provider-sign-in-v1", thing == nil ? "add" : "again", person, device, server,
            place.id, kind, thing ?? "none", method.rawValue, address ?? "none", nonce,
        ]
    }
}
