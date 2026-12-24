import Foundation
import Network
import Testing
@testable import Oppi

@Suite("LANEndpointSelection")
struct LANEndpointSelectionTests {

    @Test func fallsBackToPairedWhenNoDiscoveryCandidate() {
        let credentials = makeCredentials(
            host: "my-server.tail00000.ts.net",
            scheme: .https,
            serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF",
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )

        let result = LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: nil)

        #expect(result?.transportPath == .paired)
        #expect(result?.baseURL.absoluteString == "https://my-server.tail00000.ts.net:7749")
    }

    @Test func stillReturnsPairedSelectionForEdgeHostValues() {
        let credentials = makeCredentials(
            host: "",
            scheme: .https,
            serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF",
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )

        let result = LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: nil)
        #expect(result == nil)
    }

    @Test func selectsDiscoveredLANIPForPinnedHTTPS() {
        let credentials = makeCredentials(
            host: "my-server.tail00000.ts.net",
            scheme: .https,
            serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF",
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )

        let discovered = LANDiscoveredEndpoint(
            host: "192.168.1.42",
            port: 7749,
            serverFingerprintPrefix: "SERVERFINGERPRINT",
            tlsCertFingerprintPrefix: "TLSFINGERPRINT"
        )

        let result = LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: discovered)

        // The paired leaf pin authenticates the discovered endpoint directly;
        // retaining the Tailscale hostname here would not be LAN transport.
        #expect(result?.transportPath == .lan)
        #expect(result?.baseURL.absoluteString == "https://192.168.1.42:7749")
    }

    @Test func fallsBackToPairedWhenServerFingerprintPrefixDoesNotMatch() {
        let credentials = makeCredentials(
            host: "my-server.tail00000.ts.net",
            scheme: .https,
            serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF",
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )

        let discovered = LANDiscoveredEndpoint(
            host: "192.168.1.42",
            port: 7749,
            serverFingerprintPrefix: "DIFFERENTSERVER",
            tlsCertFingerprintPrefix: "TLSFINGERPRINT"
        )

        let result = LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: discovered)

        #expect(result?.transportPath == .paired)
        #expect(result?.baseURL.absoluteString == "https://my-server.tail00000.ts.net:7749")
    }

    @Test func unpinnedTailscaleCertificateUsesSignedNameOverLANIP() {
        let credentials = makeCredentials(
            host: "my-server.tail00000.ts.net",
            scheme: .https,
            serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF",
            tlsFingerprint: nil
        )

        let discovered = LANDiscoveredEndpoint(
            host: "192.168.1.42",
            port: 7749,
            serverFingerprintPrefix: "SERVERFINGERPRINT",
            tlsCertFingerprintPrefix: "TLSFINGERPRINT"
        )

        let result = LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: discovered)

        #expect(result?.transportPath == .lan)
        #expect(result?.baseURL.absoluteString == "https://192.168.1.42:7749")
        #expect(result?.tlsServerName == "my-server.tail00000.ts.net")
    }

    /// A no-pin pair on a learned MagicDNS name (Headscale) gets the same
    /// public-CA LAN shortcut a Tailscale name has; a look-alike does not.
    @Test func unpinnedLearnedTailnetNameUsesSignedNameOverLANIP() {
        let discovered = LANDiscoveredEndpoint(
            host: "192.168.1.42",
            port: 7749,
            serverFingerprintPrefix: "SERVERFINGERPRINT",
            tlsCertFingerprintPrefix: nil
        )
        let headscale = TailnetHostMatch(learnedSuffix: "oppi.test")
        func select(_ host: String, _ hostMatch: TailnetHostMatch) -> EndpointSelection? {
            LANEndpointSelection.select(
                credentials: makeCredentials(
                    host: host, scheme: .https, serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF", tlsFingerprint: nil
                ),
                discoveredEndpoint: discovered,
                hostMatch: hostMatch
            )
        }

        let lan = select("mac.oppi.test", headscale)
        #expect(lan?.transportPath == .lan)
        #expect(lan?.tlsServerName == "mac.oppi.test")

        #expect(select("mac.oppi.test", .tailscale)?.transportPath == .paired)
        #expect(select("mac.evil-oppi.test", headscale)?.transportPath == .paired)
    }

    @Test func fallsBackToPairedForUnpinnedNonTailscaleHost() {
        let credentials = makeCredentials(
            host: "oppi.example.com",
            scheme: .https,
            serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF",
            tlsFingerprint: nil
        )
        let discovered = LANDiscoveredEndpoint(
            host: "192.168.1.42",
            port: 7749,
            serverFingerprintPrefix: "SERVERFINGERPRINT",
            tlsCertFingerprintPrefix: nil
        )

        let result = LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: discovered)

        #expect(result?.transportPath == .paired)
        #expect(result?.baseURL.absoluteString == "https://oppi.example.com:7749")
    }

    @Test func fallsBackToPairedForUnpinnedTailscaleHostOnUnexpectedPort() {
        let credentials = makeCredentials(
            host: "my-server.tail00000.ts.net",
            scheme: .https,
            serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF",
            tlsFingerprint: nil
        )
        let discovered = LANDiscoveredEndpoint(
            host: "192.168.1.42",
            port: 8443,
            serverFingerprintPrefix: "SERVERFINGERPRINT",
            tlsCertFingerprintPrefix: nil
        )

        let result = LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: discovered)

        #expect(result?.transportPath == .paired)
        #expect(result?.baseURL.absoluteString == "https://my-server.tail00000.ts.net:7749")
    }

    @Test func fallsBackToPairedWhenDiscoveredTLSPrefixMismatches() {
        let credentials = makeCredentials(
            host: "my-server.tail00000.ts.net",
            scheme: .https,
            serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF",
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )

        let discovered = LANDiscoveredEndpoint(
            host: "192.168.1.42",
            port: 7749,
            serverFingerprintPrefix: "SERVERFINGERPRINT",
            tlsCertFingerprintPrefix: "OTHER"
        )

        let result = LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: discovered)

        #expect(result?.transportPath == .paired)
    }

    @Test func rejectsPlaintextLANEvenWhenDiscoveryIdentityMatches() {
        let credentials = makeCredentials(
            host: "my-server.tail00000.ts.net",
            scheme: .http,
            serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF",
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )

        let discovered = LANDiscoveredEndpoint(
            host: "192.168.1.42",
            port: 7749,
            serverFingerprintPrefix: "SERVERFINGERPRINT",
            tlsCertFingerprintPrefix: "TLSFINGERPRINT"
        )

        let result = LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: discovered)

        #expect(result == nil)
    }

    @Test func selectsLANWithDiscoveredIPWhenPairedHostIsIPAddress() {
        let credentials = makeCredentials(
            host: "192.168.68.66",
            scheme: .https,
            serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF",
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )

        let discovered = LANDiscoveredEndpoint(
            host: "192.168.1.42",
            port: 7749,
            serverFingerprintPrefix: "SERVERFINGERPRINT",
            tlsCertFingerprintPrefix: "TLSFINGERPRINT"
        )

        let result = LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: discovered)

        // HTTPS + IP-based paired host: no hostname to preserve, use discovered IP
        #expect(result?.transportPath == .lan)
        #expect(result?.baseURL.absoluteString == "https://192.168.1.42:7749")
    }

    @Test func usesDiscoveredIPAndPortForPinnedLAN() {
        let credentials = makeCredentials(
            host: "my-server.tail00000.ts.net",
            scheme: .https,
            serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF",
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )

        let discovered = LANDiscoveredEndpoint(
            host: "192.168.1.42",
            port: 8443,
            serverFingerprintPrefix: "SERVERFINGERPRINT",
            tlsCertFingerprintPrefix: "TLSFINGERPRINT"
        )

        let result = LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: discovered)

        #expect(result?.transportPath == .lan)
        #expect(result?.baseURL.absoluteString == "https://192.168.1.42:8443")
    }

    @Test func allowsLANWhenDiscoveredTLSPrefixIsMissingButServerMatches() {
        let credentials = makeCredentials(
            host: "my-server.tail00000.ts.net",
            scheme: .https,
            serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF",
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )

        let discovered = LANDiscoveredEndpoint(
            host: "192.168.1.42",
            port: 7749,
            serverFingerprintPrefix: "sha256:SERVERFINGERPRINT",
            tlsCertFingerprintPrefix: nil
        )

        let result = LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: discovered)

        #expect(result?.transportPath == .lan)
        #expect(result?.baseURL.absoluteString == "https://192.168.1.42:7749")
    }

    @Test func invalidDiscoveredPortFallsBackToPaired() {
        let credentials = makeCredentials(
            host: "my-server.tail00000.ts.net",
            scheme: .https,
            serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF",
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )

        let discovered = LANDiscoveredEndpoint(
            host: "192.168.1.42",
            port: 0,
            serverFingerprintPrefix: "SERVERFINGERPRINT",
            tlsCertFingerprintPrefix: "TLSFINGERPRINT"
        )

        let result = LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: discovered)

        #expect(result?.transportPath == .paired)
    }

    private func makeCredentials(
        host: String,
        scheme: ServerScheme,
        serverFingerprint: String,
        tlsFingerprint: String?
    ) -> ServerCredentials {
        ServerCredentials(
            host: host,
            port: 7749,
            token: "sk_test",
            name: "Test",
            scheme: scheme,
            serverFingerprint: serverFingerprint,
            tlsCertFingerprint: tlsFingerprint
        )
    }
}

@Suite("ServerRouteFailure")
struct ServerRouteFailureTests {
    @Test(arguments: [
        URLError.Code.timedOut,
        .cannotConnectToHost,
        .networkConnectionLost,
        .notConnectedToInternet,
        .cannotFindHost,
        .dnsLookupFailed,
        .cannotLoadFromNetwork,
    ])
    func availabilityURLErrorsAdvance(code: URLError.Code) {
        #expect(ServerRouteFailure.mayAdvance(after: URLError(code)))
    }

    private static func tlsFailure(_ code: URLError.Code, stream: Int?) -> URLError {
        var userInfo: [String: Any] = [:]
        if let stream { userInfo = ["_kCFStreamErrorDomainKey": 3, "_kCFStreamErrorCodeKey": stream] }
        return URLError(code, userInfo: userInfo)
    }

    /// Closed gracefully, aborted, closed without notice: nobody judged a certificate.
    @Test(arguments: [-9805, -9806, -9816])
    func aConnectionClosedDuringTheHandshakeIsTriedAgain(stream: Int) {
        let error = Self.tlsFailure(.secureConnectionFailed, stream: stream)
        #expect(ServerRouteFailure.mayAdvance(after: error))
        #expect(ServerRouteFailure.isTransient(error))
    }

    @Test func aRefusedCertificateIsTerminal() {
        for code in [
            URLError.Code.serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
            .serverCertificateHasBadDate, .serverCertificateNotYetValid, .clientCertificateRejected,
        ] {
            // Also when the stream closed after the verdict.
            for stream in [nil, -9807, -9816] {
                #expect(!ServerRouteFailure.mayAdvance(after: Self.tlsFailure(code, stream: stream)))
            }
        }
        // Handshake failures nothing says were a closed connection: no reason given, bad chain, bad
        // certificate, unknown root, handshake refused, wrong protocol version, wrong host name.
        for stream in [nil, -9807, -9808, -9812, -9824, -9836, -9843] {
            #expect(!ServerRouteFailure.mayAdvance(after: Self.tlsFailure(.secureConnectionFailed, stream: stream)))
        }
    }

    /// What URLSession itself says of a server that closes instead of answering the handshake.
    @Test(.timeLimit(.minutes(1)))
    func aServerThatClosesInsteadOfAHandshakeIsTriedAgain() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        defer { listener.cancel() }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { _, _, _, _ in connection.cancel() }
        }
        let (states, continuation) = AsyncStream.makeStream(of: NWListener.State.self)
        listener.stateUpdateHandler = { continuation.yield($0) }
        listener.start(queue: .global())
        for await state in states where state == .ready { break }
        let port = try #require(listener.port?.rawValue)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        do {
            _ = try await session.data(from: #require(URL(string: "https://127.0.0.1:\(port)/health")))
            Issue.record("a server that closes gives no answer")
        } catch {
            #expect(ServerRouteFailure.isTransient(error), "\(error)")
        }
    }

    @Test func retryableHTTPStatusesAdvance() {
        #expect(ServerRouteFailure.mayAdvance(after: APIError.server(status: 401, message: "unauthorized")))
        #expect(ServerRouteFailure.mayAdvance(after: APIError.server(status: 404, message: "missing")))
        #expect(ServerRouteFailure.mayAdvance(after: APIError.server(status: 503, message: "unavailable")))
        #expect(ServerRouteFailure.mayAdvance(after: APIError.server(status: 429, message: "slow down")))
    }

    @Test func forbiddenHTTPStatusDoesNotAdvance() {
        #expect(!ServerRouteFailure.mayAdvance(after: APIError.server(status: 403, message: "forbidden")))
    }
}
