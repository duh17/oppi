import Foundation

/// Server-issued refresh challenge. `nonce` is single-use; `audience` is the
/// fixed refresh context the signature covers.
public struct DeviceAuthChallenge: Codable, Sendable, Equatable, Hashable {
    public let nonce: String
    public let audience: String
    public let expiresAt: Int

    public init(nonce: String, audience: String, expiresAt: Int) {
        self.nonce = nonce
        self.audience = audience
        self.expiresAt = expiresAt
    }
}

/// Result of a successful refresh. The replacement access token plus an
/// optional next challenge the client should cache for the following refresh.
public struct DeviceAuthRefreshResult: Sendable, Equatable {
    public let accessToken: String
    public let expiresAt: Int
    public let refreshChallenge: DeviceAuthChallenge?

    public init(accessToken: String, expiresAt: Int, refreshChallenge: DeviceAuthChallenge?) {
        self.accessToken = accessToken
        self.expiresAt = expiresAt
        self.refreshChallenge = refreshChallenge
    }
}

/// Typed failures from the device-auth HTTP surface.
public enum DeviceAuthError: Error, Sendable, Equatable {
    case challengeUnavailable
    case refreshRejected(code: String)
    /// The server no longer accepts this device's pairing (`pairingRefusedCodes`):
    /// only pairing again brings a token back, so no retry is worth making.
    case pairingRefused(code: String)
    case malformedResponse

    /// Nonce failures that a retry with a fresh challenge can recover from
    /// (lost response, server restart clearing in-memory nonces, expiry).
    static let retryableCodes: Set<String> = ["unknown_nonce", "nonce_reused", "nonce_expired"]

    /// The server's codes for a device it no longer accepts: one it does not
    /// know (a store reset, or a removed row), one it revoked, and one whose key
    /// no longer matches the one it enrolled. A rate limit, a 5xx, a gate's 403
    /// or a stale nonce is never one of them.
    public static let pairingRefusedCodes: Set<String> = ["unknown_device", "revoked", "bad_signature"]

    /// The error for a device-auth answer that failed with the server's `code`:
    /// a refused pairing for `pairingRefusedCodes`, `otherwise` for the rest.
    public static func failure(code: String?, otherwise: Self) -> Self {
        guard let code, pairingRefusedCodes.contains(code) else { return otherwise }
        return .pairingRefused(code: code)
    }
}

/// Transport for device-auth REST calls. Implementations must POST bodies and
/// never place credentials in URLs or query strings.
public protocol DeviceAuthTransport: Sendable {
    func requestChallenge(deviceId: String) async throws -> DeviceAuthChallenge
    func refresh(
        deviceId: String,
        nonce: String,
        signature: String
    ) async throws -> DeviceAuthRefreshResult
}

/// Owns a device's access-token lifecycle: single-flight refresh, challenge
/// signing, clock-skew-aware expiry, and one retry on a stale nonce.
///
/// Credentials are held in-memory and passed via request bodies only.
public actor DeviceAuthSession {
    public static let refreshAudience = "oppi:refresh:v1"

    private let deviceId: String
    private let key: DeviceKey
    private let transport: any DeviceAuthTransport
    private let clock: @Sendable () -> Date
    private let skew: TimeInterval

    public private(set) var accessToken: String
    public private(set) var expiresAt: Date
    private var refreshChallenge: DeviceAuthChallenge?
    /// Set once the server terminally refuses this device's pairing (`pairingRefused`).
    /// No retry on this session can succeed, so further token requests fail closed
    /// without hitting `/auth/challenge` again.
    private var rejectedCode: String?

    private var inFlightRefresh: Task<String, Error>?
    /// Invoked after a successful refresh so the connection layer can persist
    /// the replacement credential. Never called with secret-free failures.
    private let onRefresh: (@Sendable (DeviceAuthRefreshResult) -> Void)?
    /// Invoked when the server refuses this device's pairing (`pairingRefused`):
    /// only pairing again brings a token back. The connection layer turns it into
    /// the state every screen reads, so it is learned in one place. Every other
    /// refresh failure stays the caller's error.
    private let onRejected: (@Sendable (String) -> Void)?

    /// Task-local re-entrancy marker. Set while the in-flight refresh task runs
    /// so a transport that mistakenly re-enters `refreshAccessToken()` (for
    /// example by asking the attached session for its own bearer) fails fast
    /// instead of awaiting its own result — a guaranteed deadlock.
    @TaskLocal private static var isRefreshing = false

    public init(
        deviceId: String,
        key: DeviceKey,
        accessToken: String,
        expiresAt: Date,
        refreshChallenge: DeviceAuthChallenge? = nil,
        transport: any DeviceAuthTransport,
        clock: @escaping @Sendable () -> Date = { Date() },
        skew: TimeInterval = 30,
        onRefresh: (@Sendable (DeviceAuthRefreshResult) -> Void)? = nil,
        onRejected: (@Sendable (String) -> Void)? = nil
    ) {
        self.deviceId = deviceId
        self.key = key
        self.accessToken = accessToken
        self.expiresAt = expiresAt
        self.refreshChallenge = refreshChallenge
        self.transport = transport
        self.clock = clock
        self.skew = skew
        self.onRefresh = onRefresh
        self.onRejected = onRejected
    }

    /// Prefer a freshly resolved device-key token. An empty resolution must not
    /// wipe a still-valid leftover or static bearer.
    public static func resolvedToken(_ resolved: String?, fallback: String) -> String {
        if let resolved, !resolved.isEmpty { return resolved }
        return fallback
    }

    /// Static bearers without expiry metadata still require server authentication.
    /// A known-expired `at_` must not open a socket.
    public static func leftoverIsUsable(
        token: String,
        expiresAtMs: Int64?,
        now: Date = Date(),
        skew: TimeInterval = 30
    ) -> Bool {
        guard !token.isEmpty else { return false }
        guard let expiresAtMs else { return true }
        let expiresAt = Date(timeIntervalSince1970: TimeInterval(expiresAtMs) / 1_000)
        return now.addingTimeInterval(skew) < expiresAt
    }

    /// When `token` expires, if it is the current access token; nil for any other token.
    public func expiry(of token: String) -> Date? {
        !token.isEmpty && token == accessToken ? expiresAt : nil
    }

    /// Return a usable access token, refreshing single-flight when near expiry
    /// or when the cached token is empty.
    public func currentAccessToken() async throws -> String {
        if let rejectedCode {
            throw DeviceAuthError.pairingRefused(code: rejectedCode)
        }
        if !accessToken.isEmpty, clock().addingTimeInterval(skew) < expiresAt {
            return accessToken
        }
        return try await refreshAccessToken()
    }

    /// Refresh the access token, coalescing concurrent callers into one exchange.
    ///
    /// Pass the bearer that just received 401 as `replacing`. If another caller
    /// already minted a newer token, return that instead of issuing another nonce.
    public func refreshAccessToken(replacing staleToken: String? = nil) async throws -> String {
        if let rejectedCode {
            throw DeviceAuthError.pairingRefused(code: rejectedCode)
        }
        if let staleToken,
           !staleToken.isEmpty,
           accessToken != staleToken,
           !accessToken.isEmpty,
           clock().addingTimeInterval(skew) < expiresAt {
            return accessToken
        }
        if let inFlightRefresh {
            // Re-entrancy guard: awaiting our own in-flight task would deadlock.
            if Self.isRefreshing {
                throw DeviceAuthError.refreshRejected(code: "reentrant_refresh")
            }
            return try await inFlightRefresh.value
        }

        let task = Task<String, Error> {
            try await Self.$isRefreshing.withValue(true) {
                try await self.performRefresh()
            }
        }
        inFlightRefresh = task
        defer { inFlightRefresh = nil }
        return try await task.value
    }

    private func performRefresh() async throws -> String {
        do {
            return try await exchangeRefresh()
        } catch DeviceAuthError.pairingRefused(let code) {
            rejectedCode = code
            refreshChallenge = nil
            onRejected?(code)
            throw DeviceAuthError.pairingRefused(code: code)
        }
    }

    /// The refresh exchange itself: one challenge, one signed refresh, and one
    /// retry on a nonce the server no longer knows.
    private func exchangeRefresh() async throws -> String {
        // Prefer a cached challenge; otherwise fetch one. The server expresses
        // challenge expiry in epoch milliseconds, the client clock in seconds.
        var challenge: DeviceAuthChallenge
        if let cached = refreshChallenge,
           Double(cached.expiresAt) > clock().timeIntervalSince1970 * 1_000 {
            challenge = cached
        } else {
            do {
                challenge = try await transport.requestChallenge(deviceId: deviceId)
            } catch DeviceAuthError.pairingRefused(let code) {
                // The server refused the device itself, not this one challenge.
                throw DeviceAuthError.pairingRefused(code: code)
            } catch {
                throw DeviceAuthError.challengeUnavailable
            }
        }

        let result: DeviceAuthRefreshResult
        do {
            result = try await transport.refresh(
                deviceId: deviceId,
                nonce: challenge.nonce,
                signature: try Self.sign(challenge: challenge, key: key)
            )
        } catch let error as DeviceAuthError {
            guard case .refreshRejected(let code) = error,
                  DeviceAuthError.retryableCodes.contains(code) else {
                throw error
            }
            // Stale/consumed/expired nonce: clear the cached challenge and retry once.
            refreshChallenge = nil
            let fresh = try await transport.requestChallenge(deviceId: deviceId)
            result = try await transport.refresh(
                deviceId: deviceId,
                nonce: fresh.nonce,
                signature: try Self.sign(challenge: fresh, key: key)
            )
        }

        accessToken = result.accessToken
        expiresAt = Date(timeIntervalSince1970: TimeInterval(result.expiresAt / 1_000))
        refreshChallenge = result.refreshChallenge
        onRefresh?(result)
        return result.accessToken
    }

    /// Initializer from a persisted `DeviceCredential`.
    public init(
        credential: DeviceCredential,
        key: DeviceKey,
        transport: any DeviceAuthTransport,
        accessToken: String? = nil,
        expiresAtMs: Int64? = nil,
        clock: @escaping @Sendable () -> Date = { Date() },
        skew: TimeInterval = 30,
        onRefresh: (@Sendable (DeviceAuthRefreshResult) -> Void)? = nil,
        onRejected: (@Sendable (String) -> Void)? = nil
    ) {
        self.init(
            deviceId: credential.deviceId,
            key: key,
            accessToken: accessToken ?? credential.accessToken,
            expiresAt: Date(timeIntervalSince1970: TimeInterval((expiresAtMs ?? credential.expiresAt) / 1000)),
            refreshChallenge: credential.refreshChallenge,
            transport: transport,
            clock: clock,
            skew: skew,
            onRefresh: onRefresh,
            onRejected: onRejected
        )
    }

    /// Sign the challenge input `audience.nonce` (SHA-256 via CryptoKit), returning
    /// the raw 64-byte signature as unpadded base64url.
    public static func sign(challenge: DeviceAuthChallenge, key: DeviceKey) throws -> String {
        let input = Data("\(challenge.audience).\(challenge.nonce)".utf8)
        return try key.sign(input).base64URLEncodedString
    }
}
