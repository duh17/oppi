import Foundation

/// This device as one paired server knows it: who signs to open one of that server's own pages.
struct WebPageSigner: Sendable {
    let deviceId: String
    /// The server's identity fingerprint, as this device pinned it at pairing.
    let server: String
    /// The key this device is paired by, which its access is renewed with too.
    let key: any DeviceKey

    /// What is signed, line by line. The first keeps the signature from standing for anything else this key
    /// signs. Nil for a value of the server's that isn't one line.
    static func lines(person: String, device: String, server: String, path: String, nonce: String) -> Data? {
        let lines = ["oppi-web-page-v1", person, device, server, path, nonce]
        guard lines.allSatisfy({ !$0.isEmpty && !$0.unicodeScalars.contains { $0.properties.generalCategory == .control } }) else { return nil }
        return Data(lines.joined(separator: "\n").utf8)
    }
}

/// The server took no signature of this device's for the page.
struct WebPageRefused: Error {}

extension ServerConnection {
    /// Nil while this device isn't signed in to the server with a key of its own.
    var webPageSigner: WebPageSigner? {
        guard let server = currentServerId, let deviceId = attachedDeviceId, let key = try? loadDeviceKey() else { return nil }
        return WebPageSigner(deviceId: deviceId, server: server, key: key)
    }
}

extension APIClient {
    /// A one-use address of the server's page at `path`, for a web view to load: asks for a challenge
    /// (`POST /web-pages/challenge`) and signs it (`POST /web-pages/open`). A 401 has one answer for a wrong,
    /// used and late nonce, so it is tried once more with a new one.
    func openWebPage(_ path: String, as signer: WebPageSigner) async throws -> String {
        struct Asked: Encodable { let path: String }
        struct Challenge: Decodable { let nonce: String, person: String }
        struct Signed: Encodable { let path: String, nonce: String, signature: String }
        struct Opened: Decodable { let url: String }
        for _ in 0..<2 {
            let challenge = try await post("/web-pages/challenge", body: Asked(path: path), as: Challenge.self)
            guard let lines = WebPageSigner.lines(
                person: challenge.person, device: signer.deviceId, server: signer.server, path: path, nonce: challenge.nonce
            ) else { throw WebPageRefused() }
            let signature = try signer.key.sign(lines).base64URLEncodedString
            let (data, response) = try await request(
                "POST", path: "/web-pages/open", body: Signed(path: path, nonce: challenge.nonce, signature: signature)
            )
            // Not `checkStatus`: there a 401 says that the device's access is gone.
            if (response as? HTTPURLResponse)?.statusCode == 401 { continue }
            try checkStatus(response, data: data)
            return try JSONDecoder().decode(Opened.self, from: data).url
        }
        throw WebPageRefused()
    }
}
