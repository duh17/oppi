import Testing
import Foundation
import Security
@testable import Oppi

@Suite("TLSPinning")
struct TLSPinningTests {

    @Test("a cancel is a load cancellation in every form it arrives in")
    func loadCancellationCoversEveryCancelForm() {
        let cancels: [any Error] = [
            CancellationError(),
            URLError(.cancelled),
            NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled),
        ]
        for error in cancels {
            #expect(error.isLoadCancellation, "\(error)")
        }
    }

    @Test("a bare NSURLErrorCancelled NSError bridges to URLError.cancelled")
    func bareNSErrorBridgesToURLErrorCancelled() {
        // The shared rule only checks `URLError.cancelled`; it matches the
        // NSError form because of this bridging.
        let bare: any Error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        #expect((bare as? URLError)?.code == .cancelled)
    }

    @Test("other failures, including a rejected certificate, are not cancellations")
    func loadCancellationRejectsRealFailures() {
        let failures: [any Error] = [
            URLError(.timedOut),
            URLError(.serverCertificateUntrusted),
            NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut),
            NSError(domain: NSCocoaErrorDomain, code: NSURLErrorCancelled),
            APIError.server(status: 500, message: "boom"),
        ]
        for error in failures {
            #expect(!error.isLoadCancellation, "\(error)")
        }
    }

    @Test("sha256 fingerprint is url-safe, unpadded base64 of the digest")
    func sha256FingerprintKnownValue() {
        // SHA-256("") in standard base64 is "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=".
        #expect(Data().sha256Fingerprint == "sha256:47DEQpj8HBSa-_TImW-5JCeuQeRkm5NMpJWZG3hSuFU")
    }

    /// A leaf made the way `tls.mode=self-signed` makes one (ECDSA P-256 key,
    /// ecdsa-with-SHA256 signature from its P-256 local CA, loopback SANs), and
    /// the pin the server's `readCertificateFingerprint` puts in an invite for it.
    private static let ecdsaSelfSignedLeafDER =
        "MIIBhDCCASmgAwIBAgIUGhjBoxMnqXAY0EG4GVAjPREjkvwwCgYIKoZIzj0EAwIwGDEWMBQGA1UEAwwNb3BwaS1sb2NhbC1jYTAeFw0yNjExMzAwMDQ2MTJaFw0yOTAzMDQwMDQ2MTJaMBQxEjAQBgNVBAMMCWxvY2FsaG9zdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABDAied65Ol4lVXM2GIWaSZ7amkoyFbcyw7QJyGzoRBFCyt+okvumgFl9lmpZPT7Q2wzrurvQ7xHLMgL14coeR7WjVTBTMA4GA1UdDwEB/wQEAwIHgDATBgNVHSUEDDAKBggrBgEFBQcDATAsBgNVHREEJTAjgglsb2NhbGhvc3SHBH8AAAGHEAAAAAAAAAAAAAAAAAAAAAEwCgYIKoZIzj0EAwIDSQAwRgIhALH3a9mZV68NApb2t7+fQlT/JZzpqdal58HhF6xal5rSAiEArPPvpupzC4Bak8XHVzHUPDLCv6ozWL5asbsHIB/mD8s="
    private static let ecdsaSelfSignedLeafPin = "sha256:uJ01QUgjK9rBAzXGPgYI_J0cjrvQiie_kHwoBqilAKw"

    @Test("a pinned ECDSA P-256 self-signed leaf is trusted, and only under its own pin")
    func pinnedECDSASelfSignedLeafIsTrusted() throws {
        let der = try #require(Data(base64Encoded: Self.ecdsaSelfSignedLeafDER))
        let certificate = try #require(SecCertificateCreateWithData(nil, der as CFData))
        let key = try #require(SecCertificateCopyKey(certificate))
        let attributes = try #require(SecKeyCopyAttributes(key) as? [CFString: Any])
        #expect(attributes[kSecAttrKeyType] as? String == kSecAttrKeyTypeECSECPrimeRandom as String)
        #expect(attributes[kSecAttrKeySizeInBits] as? Int == 256)

        var trust: SecTrust?
        #expect(SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(true, nil), &trust) == errSecSuccess)
        let serverTrust = try #require(trust)

        let pinned = Self.serverTrustOutcome(pin: Self.ecdsaSelfSignedLeafPin, trust: serverTrust)
        #expect(pinned.disposition == .useCredential)
        #expect(pinned.hasCredential)

        let otherPin = Self.serverTrustOutcome(pin: Data().sha256Fingerprint, trust: serverTrust)
        #expect(otherPin.disposition == .cancelAuthenticationChallenge)
        #expect(!otherPin.hasCredential)
    }

    @Test(
        "without a pin, a server name that is not a Tailscale name is refused",
        arguments: ["origin.example.com", "evil-ts.net.example.com", "", "  "]
    )
    func unpinnedUnusableServerNameIsRejected(serverName: String) throws {
        let outcome = Self.serverTrustOutcome(
            pin: nil,
            host: "192.168.1.20",
            expectedServerName: serverName,
            trust: try Self.ecdsaSelfSignedLeafTrust()
        )
        #expect(outcome.disposition == .cancelAuthenticationChallenge)
        #expect(!outcome.hasCredential)
    }

    @Test(
        "without a pin or a server name, the system checks the certificate",
        arguments: ["origin.example.com", "mac-studio.tail123.ts.net"]
    )
    func unpinnedWithoutServerNameUsesDefaultHandling(host: String) throws {
        let outcome = Self.serverTrustOutcome(
            pin: nil,
            host: host,
            expectedServerName: nil,
            trust: try Self.ecdsaSelfSignedLeafTrust()
        )
        #expect(outcome.disposition == .performDefaultHandling)
        #expect(!outcome.hasCredential)
    }

    private static func ecdsaSelfSignedLeafTrust() throws -> SecTrust {
        let der = try #require(Data(base64Encoded: ecdsaSelfSignedLeafDER))
        let certificate = try #require(SecCertificateCreateWithData(nil, der as CFData))
        var trust: SecTrust?
        #expect(SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(true, nil), &trust) == errSecSuccess)
        return try #require(trust)
    }

    /// Runs one server-trust challenge through the delegate; the default host is a LAN address.
    private static func serverTrustOutcome(
        pin: String?,
        host: String = "192.168.1.20",
        expectedServerName: String? = nil,
        trust: SecTrust
    ) -> (disposition: URLSession.AuthChallengeDisposition?, hasCredential: Bool) {
        let delegate = PinnedServerTrustDelegate(pinnedLeafFingerprint: pin, expectedServerName: expectedServerName)
        let challenge = URLAuthenticationChallenge(
            protectionSpace: ServerTrustProtectionSpace(host: host, trust: trust),
            proposedCredential: nil,
            previousFailureCount: 0,
            failureResponse: nil,
            error: nil,
            sender: UnusedChallengeSender()
        )
        let capture = ChallengeOutcomeCapture()
        delegate.urlSession(URLSession.shared, didReceive: challenge) { disposition, credential in
            capture.record(disposition, hasCredential: credential != nil)
        }
        return capture.outcome
    }

    @Test("public CA fallback is allowed for Tailscale hostnames")
    func publicCAFallbackAllowedForTailscaleHosts() {
        #expect(PinnedServerTrustDelegate.allowsPublicCATrustFallback(forHost: "mac-studio.tail123.ts.net"))
        #expect(PinnedServerTrustDelegate.allowsPublicCATrustFallback(forHost: "NODE.beta.tailscale.net"))
    }

    @Test("configured pin remains authoritative for Tailscale hostnames")
    func publicCAFallbackRejectsPinnedTailscaleHost() {
        #expect(!PinnedServerTrustDelegate.allowsPublicCATrustFallback(
            forHost: "mac-studio.tail123.ts.net",
            pinnedLeafFingerprint: "sha256:stable-pin"
        ))
    }

    @Test("public CA fallback is not allowed for IPs or .local hosts")
    func publicCAFallbackRejectsNonPublicHosts() {
        #expect(!PinnedServerTrustDelegate.allowsPublicCATrustFallback(forHost: "192.168.68.66"))
        #expect(!PinnedServerTrustDelegate.allowsPublicCATrustFallback(forHost: "mac.local"))
        #expect(PinnedServerTrustDelegate.allowsPublicCATrustFallback(forHost: "example.com"))
        #expect(PinnedServerTrustDelegate.allowsPublicCATrustFallback(forHost: "evil-ts.net.example.com"))
        #expect(!ServerTLSTrustPolicy.isTailscaleHostname("evil-ts.net.example.com"))
    }
}

/// URLSession's server-trust protection space, which a test cannot build directly.
private final class ServerTrustProtectionSpace: URLProtectionSpace, @unchecked Sendable {
    private let trust: SecTrust

    init(host: String, trust: SecTrust) {
        self.trust = trust
        super.init(
            host: host,
            port: 7749,
            protocol: NSURLProtectionSpaceHTTPS,
            realm: nil,
            authenticationMethod: NSURLAuthenticationMethodServerTrust
        )
    }

    required init?(coder: NSCoder) { nil }

    override var serverTrust: SecTrust? { trust }
}

/// The delegate answers through its completion handler, never the sender.
private final class UnusedChallengeSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}

private final class ChallengeOutcomeCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var disposition: URLSession.AuthChallengeDisposition?
    private var hasCredential = false

    var outcome: (disposition: URLSession.AuthChallengeDisposition?, hasCredential: Bool) {
        lock.withLock { (disposition, hasCredential) }
    }

    func record(_ disposition: URLSession.AuthChallengeDisposition, hasCredential: Bool) {
        lock.withLock {
            self.disposition = disposition
            self.hasCredential = hasCredential
        }
    }
}
