import Foundation
import Testing
@testable import Oppi

// swiftlint:disable force_unwrapping

// MARK: - PairedServer Model

@Suite("PairedServer")
struct PairedServerTests {

    @Test("Init from credentials with fingerprint")
    func initFromCredentialsWithFingerprint() {
        let creds = ServerCredentials(
            host: "my-server.ts.net",
            port: 7749,
            token: "sk_test123",
            name: "my-server",
            scheme: .https,
            serverFingerprint: "sha256:testfp123",
            tlsCertFingerprint: "sha256:leafpin"
        )

        let server = PairedServer(from: creds)
        #expect(server != nil)
        #expect(server?.id == "sha256:testfp123")
        #expect(server?.name == "my-server")
        #expect(server?.host == "my-server.ts.net")
        #expect(server?.port == 7749)
        #expect(server?.resolvedScheme == .https)
        #expect(server?.token == "sk_test123")
        #expect(server?.tlsCertFingerprint == "sha256:leafpin")
        #expect(server?.id == "sha256:testfp123")
        #expect(server?.sortOrder == 0)
    }

    @Test("Init from credentials without fingerprint returns nil")
    func initFromCredentialsWithoutFingerprint() {
        let creds = ServerCredentials(
            host: "localhost",
            port: 7749,
            token: "sk_test",
            name: "local"
        )

        let server = PairedServer(from: creds)
        #expect(server == nil)
    }

    @Test("Init from credentials with empty fingerprint returns nil")
    func initFromCredentialsWithEmptyFingerprint() {
        let creds = ServerCredentials(
            host: "localhost",
            port: 7749,
            token: "sk_test",
            name: "local",
            serverFingerprint: "   "
        )

        let server = PairedServer(from: creds)
        #expect(server == nil)
    }

    @Test("Derived credentials match")
    func derivedCredentials() {
        let creds = ServerCredentials(
            host: "mac-mini.local",
            port: 8080,
            token: "sk_abc",
            name: "mac-mini",
            scheme: .https,
            serverFingerprint: "sha256:minifp",
            tlsCertFingerprint: "sha256:minileaf"
        )

        let server = PairedServer(from: creds)!
        let derived = server.credentials

        #expect(derived.host == "mac-mini.local")
        #expect(derived.port == 8080)
        #expect(derived.resolvedScheme == .https)
        #expect(derived.token == "sk_abc")
        #expect(derived.name == "mac-mini")
        #expect(derived.serverFingerprint == "sha256:minifp")
        #expect(derived.tlsCertFingerprint == "sha256:minileaf")
    }

    @Test("Update credentials preserves identity and metadata")
    func updateCredentials() {
        let originalCreds = ServerCredentials(
            host: "my-server.ts.net",
            port: 7749,
            token: "sk_old",
            name: "my-server",
            serverFingerprint: "sha256:fp1"
        )

        var server = PairedServer(from: originalCreds, sortOrder: 5)!
        let originalAddedAt = server.addedAt

        let newCreds = ServerCredentials(
            host: "new-host.ts.net",
            port: 9999,
            token: "sk_new",
            name: "renamed-studio",
            scheme: .https,
            serverFingerprint: "sha256:fp1",
            tlsCertFingerprint: "sha256:newleaf"
        )

        server.updateCredentials(from: newCreds)

        // Updated fields
        #expect(server.host == "new-host.ts.net")
        #expect(server.port == 9999)
        #expect(server.resolvedScheme == .https)
        #expect(server.token == "sk_new")
        #expect(server.tlsCertFingerprint == "sha256:newleaf")
        #expect(server.name == "renamed-studio")

        // Preserved fields
        #expect(server.id == "sha256:fp1")
        #expect(server.id == "sha256:fp1")
        #expect(server.addedAt == originalAddedAt)
        #expect(server.sortOrder == 5)
    }

    @Test func leftoverDtUpdateKeepsReplacementAccessToken() {
        let leftover = ServerCredentials(
            host: "pairing.example.test",
            port: 7749,
            token: "dt_leftover",
            name: "Studio",
            scheme: .https,
            serverFingerprint: "sha256:fp1"
        )
        var server = PairedServer(from: leftover)!
        let replacement = DeviceCredential(
            deviceId: "dev_1",
            accessToken: "at_replacement",
            expiresAt: 2_000_000,
            refreshChallenge: nil
        )
        server.updateCredentials(from: leftover.withDeviceCredential(replacement))
        server.updateCredentials(from: leftover)

        #expect(server.deviceCredential?.accessToken == "at_replacement")
        #expect(server.token.isEmpty)
        #expect(server.credentials.effectiveAccessToken == "at_replacement")
    }

    @Test func userInitiatedPairReplacesStoredAccessToken() {
        let leftover = ServerCredentials(
            host: "pairing.example.test",
            port: 7749,
            token: "dt_leftover",
            name: "Studio",
            scheme: .https,
            serverFingerprint: "sha256:fp1"
        )
        var server = PairedServer(from: leftover)!
        let replacement = DeviceCredential(
            deviceId: "dev_1",
            accessToken: "at_replacement",
            expiresAt: 2_000_000,
            refreshChallenge: nil
        )
        server.updateCredentials(from: leftover.withDeviceCredential(replacement))
        server.updateCredentials(
            from: leftover.withAuthToken("dt_fresh_pair"),
            replacingStoredDeviceCredential: true
        )

        #expect(server.deviceCredential == nil)
        #expect(server.token == "dt_fresh_pair")
        #expect(server.credentials.effectiveAccessToken == "dt_fresh_pair")
    }

    @Test("Codable round-trip")
    func codableRoundTrip() throws {
        let creds = ServerCredentials(
            host: "test.local",
            port: 7749,
            token: "sk_roundtrip",
            name: "test-server",
            serverFingerprint: "sha256:roundtrip"
        )

        let original = PairedServer(from: creds, sortOrder: 3)!
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(PairedServer.self, from: data)

        #expect(decoded.id == original.id)
        #expect(decoded.name == original.name)
        #expect(decoded.host == original.host)
        #expect(decoded.port == original.port)
        #expect(decoded.token == original.token)
        #expect(decoded.id == original.id)
        #expect(decoded.sortOrder == original.sortOrder)
        // Date precision: within 1 second is fine
        #expect(abs(decoded.addedAt.timeIntervalSince(original.addedAt)) < 1)
    }

    @Test("A record from before WireGuard decodes unbound, and a binding round-trips")
    func wireGuardProfileIdIsOptionalAndRoundTrips() throws {
        let old = """
        {"id":"sha256:old","name":"old","host":"old.local","port":7749,"token":"sk_old",
         "addedAt":0,"sortOrder":0,"badgeIcon":"cpu"}
        """
        var server = try JSONDecoder().decode(PairedServer.self, from: Data(old.utf8))
        #expect(server.wireGuardProfileId == nil)
        #expect(server.badgeIcon == .cpu)
        let unbound = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(server)) as? [String: Any])
        #expect(unbound["wireGuardProfileId"] == nil)

        server.wireGuardProfileId = "profile-1"
        let decoded = try JSONDecoder().decode(PairedServer.self, from: JSONEncoder().encode(server))
        #expect(decoded.wireGuardProfileId == "profile-1")
        #expect(decoded == server)

        // A re-pair updates the credentials and keeps the binding.
        var repaired = decoded
        repaired.updateCredentials(from: ServerCredentials(
            host: "new.local", port: 7749, token: "sk_new", name: "old", serverFingerprint: "sha256:old"
        ), replacingStoredDeviceCredential: true)
        #expect(repaired.host == "new.local")
        #expect(repaired.wireGuardProfileId == "profile-1")
    }

    @Test("Decodes payload with legacy badge color field")
    func decodesPayloadWithLegacyBadgeColorField() throws {
        let json = """
        {
          "id": "sha256:minimal",
          "name": "minimal-server",
          "host": "minimal.local",
          "port": 7749,
          "token": "sk_minimal",
          "fingerprint": "sha256:minimal",
          "addedAt": "2026-02-01T00:00:00Z",
          "sortOrder": 0,
          "badgeColor": "green"
        }
        """

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(PairedServer.self, from: Data(json.utf8))

        #expect(decoded.badgeIcon == nil)
        #expect(decoded.resolvedBadgeIcon == .defaultValue)
    }

    @Test("Old transport metadata is stripped from supported records")
    func oldTransportMetadataIsStripped() throws {
        let grantedJSON = """
        {
          "id": "sha256:grant",
          "name": "grant-server",
          "host": "grant.example.test",
          "port": 443,
          "scheme": "https",
          "token": "dt_grant",
          "fingerprint": "sha256:grant",
          "transports": {"preference":"httpOnly","http":{"host":"grant.example.test","port":443,"scheme":"https"}},
          "credentialTransports": ["http"],
          "addedAt": 0,
          "sortOrder": 0
        }
        """
        let granted = try JSONDecoder().decode(PairedServer.self, from: Data(grantedJSON.utf8))
        let reencoded = try JSONEncoder().encode(granted)
        let reencodedObject = try #require(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        #expect(reencodedObject["credentialTransports"] == nil)

        var olderObjectValue = try #require(
            JSONSerialization.jsonObject(with: Data(grantedJSON.utf8)) as? [String: Any]
        )
        olderObjectValue.removeValue(forKey: "credentialTransports")
        let olderData = try JSONSerialization.data(withJSONObject: olderObjectValue)
        let older = try JSONDecoder().decode(PairedServer.self, from: olderData)
        let olderReencoded = try JSONEncoder().encode(older)
        let olderObject = try #require(JSONSerialization.jsonObject(with: olderReencoded) as? [String: Any])
        #expect(olderObject["credentialTransports"] == nil)
    }

    @Test("Equatable compares all fields, not just ID")
    func equatableComparesAllFields() {
        let creds1 = ServerCredentials(
            host: "host-a.local", port: 7749, token: "sk_a", name: "A",
            serverFingerprint: "sha256:same"
        )
        let creds2 = ServerCredentials(
            host: "host-b.local", port: 8080, token: "sk_b", name: "B",
            serverFingerprint: "sha256:same"
        )

        let server1 = PairedServer(from: creds1)!
        let server2 = PairedServer(from: creds2)!

        // Same fingerprint but different fields → not equal
        #expect(server1.id == server2.id)
        #expect(server1 != server2)

        // Identical servers → equal
        let server3 = PairedServer(from: creds1)!
        // addedAt may differ by microseconds, so compare by ID + fields
        #expect(server1.id == server3.id)
        #expect(server1.host == server3.host)
        #expect(server1.token == server3.token)
    }

    @Test("BaseURL defaults to HTTPS")
    func baseURL() {
        let creds = ServerCredentials(
            host: "192.168.1.50", port: 7749, token: "sk_t", name: "LAN",
            serverFingerprint: "sha256:lan"
        )
        let server = PairedServer(from: creds)!
        #expect(server.baseURL?.absoluteString == "https://192.168.1.50:7749")
    }

    @Test("HTTP BaseURL requires explicit scheme")
    func httpBaseURL() {
        let creds = ServerCredentials(
            host: "192.168.1.50",
            port: 7749,
            token: "sk_t",
            name: "LAN",
            scheme: .http,
            serverFingerprint: "sha256:lan"
        )
        let server = PairedServer(from: creds)!
        #expect(server.baseURL?.absoluteString == "http://192.168.1.50:7749")
    }

    @Test("HTTPS BaseURL derived correctly")
    func httpsBaseURL() {
        let creds = ServerCredentials(
            host: "192.168.1.50",
            port: 7749,
            token: "sk_t",
            name: "LAN",
            scheme: .https,
            serverFingerprint: "sha256:lan",
            tlsCertFingerprint: "sha256:leaf"
        )
        let server = PairedServer(from: creds)!
        #expect(server.baseURL?.absoluteString == "https://192.168.1.50:7749")
    }

    @Test(
        "BaseURL formats bare IPv6, bracketed IPv6, IPv4, and hostname hosts",
        arguments: [
            ("fd66::1", "https://[fd66::1]:7749"),
            ("[fd66::1]", "https://[fd66::1]:7749"),
            ("192.168.1.50", "https://192.168.1.50:7749"),
            ("my-server.ts.net", "https://my-server.ts.net:7749"),
        ]
    )
    func baseURLFormatsHostKinds(host: String, expectedURL: String) throws {
        let creds = ServerCredentials(
            host: host,
            port: 7749,
            token: "sk_t",
            name: "Server",
            serverFingerprint: "sha256:server"
        )
        let server = try #require(PairedServer(from: creds))
        let url = try #require(server.baseURL)
        #expect(url.absoluteString == expectedURL)
        #expect(url.host == host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
    }

    @Test("Old transport-only records fail with an HTTPS migration error")
    func oldTransportOnlyRecordFailsClearly() throws {
        let json = """
        {
          "id": "sha256:old",
          "name": "Old server",
          "token": "dt_old",
          "transports": {"preference":"unsupported"},
          "addedAt": 0,
          "sortOrder": 0
        }
        """

        do {
            _ = try JSONDecoder().decode(PairedServer.self, from: Data(json.utf8))
            Issue.record("Expected old transport-only record to fail")
        } catch let DecodingError.dataCorrupted(context) {
            #expect(context.debugDescription == "Unsupported connection; pair this server over HTTPS/Tailscale again")
        } catch {
            Issue.record("Expected a clear HTTPS migration decoding error")
        }
    }
}
