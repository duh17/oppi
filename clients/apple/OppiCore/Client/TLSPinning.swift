import Foundation
import Security
import Synchronization

/// URLSession delegate that optionally pins the leaf certificate fingerprint.
///
/// When no fingerprint is configured, the delegate falls back to default
/// system trust handling, unless it was given a server name that is not a
/// tailnet name (`TailnetHostMatch`), which it refuses.
final class PinnedServerTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    private let pinnedLeafFingerprint: String?
    let expectedServerName: String?
    private let followsRedirects: Bool
    private let rejections = Mutex(0)

    /// What a rejected certificate says when it surfaces as an error.
    static let rejectionMessage = "The server's certificate doesn't match the paired one."

    /// How many server-trust challenges this delegate has rejected. URLSession
    /// reports each one as a cancelled request, so a caller that sees
    /// `URLError.cancelled` reads this before and after to tell the two apart.
    var rejectionCount: Int { rejections.withLock { $0 } }

    private func reject(_ completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        rejections.withLock { $0 += 1 }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    init(pinnedLeafFingerprint: String?, expectedServerName: String? = nil, followsRedirects: Bool = true) {
        self.pinnedLeafFingerprint = Self.normalizeFingerprint(pinnedLeafFingerprint)
        self.expectedServerName = expectedServerName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.followsRedirects = followsRedirects
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(followsRedirects ? request : nil)
    }

    // Session-level challenge handler.
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }

    // Task-level challenge handler — some iOS versions dispatch here
    // instead of the session-level method, especially in Release builds.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }

    /// Answers `challenge`, at once, whoever's connection it is (URLSession's or a web view's).
    func handleChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        guard let trust = challenge.protectionSpace.serverTrust else {
            reject(completionHandler)
            return
        }

        guard let pinnedLeafFingerprint else {
            guard let expectedServerName else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            // A server name is only set for a LAN shortcut to a tailnet
            // host; any other name must not fall back to default trust.
            guard !expectedServerName.isEmpty,
                  TailnetHostMatch.current.contains(expectedServerName) else {
                reject(completionHandler)
                return
            }

            // URLSession connected to a discovered LAN IP. Re-evaluate the
            // server's public certificate against the exact hostname carried
            // in signed pairing metadata instead of the IP protection space.
            let policy = SecPolicyCreateSSL(true, expectedServerName as CFString)
            guard SecTrustSetPolicies(trust, policy) == errSecSuccess,
                  SecTrustEvaluateWithError(trust, nil) else {
                reject(completionHandler)
                return
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }

        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leafCertificate = chain.first else {
            reject(completionHandler)
            return
        }

        let certData = SecCertificateCopyData(leafCertificate) as Data
        let fingerprint = certData.sha256Fingerprint

        switch ServerTLSTrustPolicy.decision(
            pinnedLeafFingerprint: pinnedLeafFingerprint,
            presentedFingerprint: fingerprint,
            host: challenge.protectionSpace.host
        ) {
        case .pinMatch:
            completionHandler(.useCredential, URLCredential(trust: trust))
        case .publicCAFallback:
            completionHandler(.performDefaultHandling, nil)
        case .reject:
            reject(completionHandler)
        }
    }

    static func allowsPublicCATrustFallback(
        forHost host: String,
        pinnedLeafFingerprint: String? = nil
    ) -> Bool {
        ServerTLSTrustPolicy.allowsPublicCATrustFallback(
            forHost: host,
            pinnedLeafFingerprint: pinnedLeafFingerprint
        )
    }

    private static func normalizeFingerprint(_ value: String?) -> String? {
        ServerTLSTrustPolicy.normalizeFingerprint(value)
    }
}

extension Error {
    /// A load cancelled under its screen (Back, a replaced connection, a
    /// superseded refresh) is control flow, not a failure to report: the
    /// screen keeps what it showed. Covers Swift concurrency's
    /// `CancellationError` and URLSession's cancel, including the
    /// `NSURLErrorCancelled` form that arrives as a bare `NSError`.
    ///
    /// A rejected server certificate is not one: `APIClient` names it
    /// `.serverCertificateUntrusted` instead of leaving it a cancel, so every
    /// load-error screen can rely on this one rule.
    var isLoadCancellation: Bool {
        self is CancellationError || (self as? URLError)?.code == .cancelled
    }
}
