import Foundation
import Observation

/// Provider sign-in calls for one flow. `APIClient` conforms; tests use a fake.
protocol ProviderAuthFlowClient: Sendable {
    func getProviderAuthFlow(flowId: String) async throws -> ProviderAuthFlowSnapshot
    func submitProviderAuthPromptResponse(flowId: String, value: String) async throws -> ProviderAuthFlowSnapshot
    func submitProviderAuthManualCode(flowId: String, input: String) async throws -> ProviderAuthFlowSnapshot
    func cancelProviderAuthFlow(flowId: String, reason: String?) async throws -> ProviderAuthFlowSnapshot
}

extension APIClient: ProviderAuthFlowClient {}

enum ProviderAuthFlowPresentation {
    /// How a sign-in link opens on this device.
    enum SignInBrowserMode: Equatable, Sendable {
        /// Non-ephemeral `ASWebAuthenticationSession` (shares Safari cookies, Passwords, and passkeys)
        /// for OAuth flows with a validated custom-scheme callback (`redirect_uri=myapp://...`).
        case webAuthenticationSession(callbackScheme: String)
        /// Loopback HTTP callbacks (`http://localhost` / `127.0.0.1` / `[::1]`), copy-code
        /// (`https://...` redirect page), and device-code (no callback URL) flows:
        /// keep opening Safari so remote phones can copy a failed localhost redirect URL.
        case externalBrowser
    }

    /// Scheme of the authentication session for a phone-loopback sign-in; nothing redirects to it.
    static let loopbackSessionScheme = "oppi-sign-in"

    static func statusText(_ status: ProviderAuthFlowSnapshot.Status) -> String {
        switch status {
        case .pending: "Starting…"
        case .awaitingExternal: "Waiting for sign-in to finish"
        case .awaitingPrompt: "Needs your answer"
        case .awaitingManualCode: "Waiting for the authorization code"
        case .completed: "Signed in"
        case .failed: "Sign-in failed"
        case .cancelled: "Cancelled"
        case .expired: "Expired"
        }
    }

    /// Only https, or http on loopback, may be opened. Mirrors the server check.
    static func signInURL(_ value: String) -> URL? {
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased() else { return nil }
        if scheme == "https" { return url.host?.isEmpty == false ? url : nil }
        guard scheme == "http", let host = url.host?.lowercased() else { return nil }
        return isLoopbackHost(host) ? url : nil
    }

    /// OAuth flows with a validated custom-scheme callback use a non-ephemeral
    /// `ASWebAuthenticationSession`; loopback HTTP callbacks, copy-code (`https://...` callback
    /// pages), and device-code flows keep Safari.
    static func signInBrowserMode(for url: URL, phoneLoopbackCallback: Bool = false) -> SignInBrowserMode {
        // The host on this phone answers a loopback redirect itself: an authentication session (Apple's
        // sign-in browser, which providers accept where they refuse web views) lands there and closes when
        // the flow ends. Its callback scheme never fires.
        if phoneLoopbackCallback, let callbackURL = callbackURL(in: url), callbackURL.scheme?.lowercased() == "http",
           let host = callbackURL.host?.lowercased(), isLoopbackHost(host) {
            return .webAuthenticationSession(callbackScheme: loopbackSessionScheme)
        }
        guard let callbackURL = callbackURL(in: url),
              let rawScheme = callbackURL.scheme,
              let scheme = asciiLowercasedScheme(rawScheme),
              isAllowedCustomCallbackScheme(scheme) else {
            return .externalBrowser
        }
        return .webAuthenticationSession(callbackScheme: scheme)
    }

    /// Validates that a callback URL returned from `ASWebAuthenticationSession` uses the
    /// expected validated custom scheme.
    static func matchesCallbackScheme(_ url: URL, expectedScheme: String) -> Bool {
        guard let rawScheme = url.scheme,
              let normalized = asciiLowercasedScheme(rawScheme),
              isAllowedCustomCallbackScheme(normalized) else {
            return false
        }
        return normalized == expectedScheme
    }

    private static func callbackURL(in url: URL) -> URL? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return nil
        }
        for item in items {
            let name = item.name.lowercased()
            guard name == "redirect_uri" || name == "callback_url",
                  let raw = item.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  let parsed = URL(string: raw) else {
                continue
            }
            return parsed
        }
        return nil
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }

    private static func asciiLowercasedScheme(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        var lowered = ""
        lowered.reserveCapacity(raw.utf8.count)
        for byte in raw.utf8 {
            if byte >= 0x41 && byte <= 0x5A {
                lowered.append(Character(UnicodeScalar(byte + 32)))
            } else if byte < 0x80 {
                lowered.append(Character(UnicodeScalar(byte)))
            } else {
                return nil
            }
        }
        return lowered
    }

    private static func isAllowedCustomCallbackScheme(_ scheme: String) -> Bool {
        let disallowed: Set<String> = ["http", "https", "javascript", "data", "file", "about", "mailto", "tel"]
        guard !disallowed.contains(scheme) else { return false }
        let bytes = Array(scheme.utf8)
        guard let first = bytes.first, first >= 0x61 && first <= 0x7A else {
            return false
        }
        return bytes.allSatisfy { byte in
            (byte >= 0x61 && byte <= 0x7A)
                || (byte >= 0x30 && byte <= 0x39)
                || byte == 0x2B
                || byte == 0x2D
                || byte == 0x2E
        }
    }
}

/// One provider sign-in attempt, bound to the server client that started it.
///
/// Every follow-up call (poll, prompt, manual code, cancel) uses `client`, so a
/// later active-server change cannot send a pasted code to a different server.
/// Dismissing the sheet only stops showing the attempt; only `cancel` ends it.
@MainActor @Observable
final class ProviderAuthFlowAttempt {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    static let pollInterval: Duration = .milliseconds(1200)
    static let maxRetryDelay: Duration = .seconds(15)

    let serverId: String
    let serverName: String
    let providerName: String
    /// The provider's sign-in capabilities as its host reported them.
    let oauth: ProviderAuthOAuthCapabilities?
    private let client: any ProviderAuthFlowClient
    private let sleep: Sleep

    private(set) var flow: ProviderAuthFlowSnapshot
    /// The server no longer knows this flow (404); nothing is left to poll or cancel.
    private(set) var isGone = false
    private(set) var isCancelling = false
    private(set) var isSubmitting = false
    /// Last failed poll. Polling keeps retrying; cleared by the next good read.
    private(set) var refreshError: String?
    var input = ""
    var actionError: String?

    private var pollTask: Task<Void, Never>?
    private var pollGeneration = 0
    private let startedAt = Date()

    init(
        flow: ProviderAuthFlowSnapshot,
        client: any ProviderAuthFlowClient,
        serverId: String,
        serverName: String,
        providerName: String,
        oauth: ProviderAuthOAuthCapabilities? = nil,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
    ) {
        self.flow = flow
        self.client = client
        self.serverId = serverId
        self.serverName = serverName
        self.providerName = providerName
        self.oauth = oauth
        self.sleep = sleep
        logStep("started")
    }

    /// Records one sign-in step in the uploaded client log: step names, timings, statuses and the host's error
    /// text (which carries the provider's HTTP status). Never the sign-in link, codes, pasted input or tokens.
    func logStep(_ step: String, metadata extra: [String: String] = [:], warning: Bool = false, flush: Bool = false) {
        var metadata = extra
        metadata["provider"] = flow.providerId
        metadata["host"] = serverId == DeviceHostIdentity.serverId ? "device" : "server"
        metadata["launchMode"] = flow.launchMode.rawValue
        metadata["status"] = flow.status.rawValue
        metadata["elapsedMs"] = String(Int(Date().timeIntervalSince(startedAt) * 1000))
        let message = "Sign-in \(step)"
        if warning {
            ClientLog.warning("ProviderAuth", message, metadata: metadata, flush: flush)
        } else {
            ClientLog.info("ProviderAuth", message, metadata: metadata, flush: flush)
        }
    }

    /// Terminal on the server, or gone from it.
    var isSettled: Bool { isGone || flow.status.isTerminal }
    var isPolling: Bool { pollTask != nil }

    static func retryDelay(afterFailures failures: Int) -> Duration {
        let scaled = pollInterval * (1 << min(max(failures, 0), 6))
        return min(scaled, maxRetryDelay)
    }

    /// Starts or restarts polling. Any earlier poll's late result is ignored.
    func startPolling() {
        stopPolling()
        guard !isSettled else { return }

        let generation = pollGeneration
        let flowId = flow.flowId
        let client = client
        let sleep = sleep
        pollTask = Task {
            var failures = 0
            while !Task.isCancelled {
                do {
                    let snapshot = try await client.getProviderAuthFlow(flowId: flowId)
                    guard generation == self.pollGeneration else { return }
                    failures = 0
                    self.refreshError = nil
                    self.apply(snapshot)
                } catch {
                    guard generation == self.pollGeneration else { return }
                    if Self.isNotFound(error) {
                        self.isGone = true
                        self.logStep("gone from host", warning: true, flush: true)
                    } else {
                        failures += 1
                        self.refreshError = "Could not refresh sign-in status: \(error.localizedDescription). Retrying…"
                    }
                }
                if self.isSettled { break }
                try? await sleep(failures == 0 ? Self.pollInterval : Self.retryDelay(afterFailures: failures))
            }
            // A newer poll may already own the handle; only clear our own.
            if generation == self.pollGeneration {
                self.pollTask = nil
            }
        }
    }

    func stopPolling() {
        pollGeneration += 1
        pollTask?.cancel()
        pollTask = nil
    }

    /// The sheet closed without Cancel Sign-In. Never cancels the server flow.
    /// Returns whether to keep the attempt reachable: true while it is still live.
    func sheetDismissed() -> Bool {
        guard isSettled else { return true }
        stopPolling()
        return false
    }

    func submitPromptResponse(_ value: String) async {
        guard flow.status == .awaitingPrompt, !isSubmitting, !isCancelling else { return }
        isSubmitting = true
        defer { isSubmitting = false }
        do {
            let snapshot = try await client.submitProviderAuthPromptResponse(flowId: flow.flowId, value: value)
            apply(snapshot)
            input = ""
            actionError = nil
        } catch {
            actionError = "Failed to submit response: \(error.localizedDescription)"
        }
    }

    func submitManualCode() async {
        let code = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard flow.status == .awaitingManualCode, !code.isEmpty, !isSubmitting, !isCancelling else { return }
        isSubmitting = true
        defer { isSubmitting = false }
        do {
            logStep("manual code submitted")
            let snapshot = try await client.submitProviderAuthManualCode(flowId: flow.flowId, input: code)
            apply(snapshot)
            input = ""
            actionError = nil
        } catch {
            actionError = "Failed to submit code: \(error.localizedDescription)"
        }
    }

    /// Returns true once the server acknowledged the cancel, or no longer has the flow.
    /// On failure the attempt stays live and `actionError` explains why.
    func cancel(reason: String) async -> Bool {
        guard !isSettled else { return true }
        guard !isCancelling else { return false }
        isCancelling = true
        actionError = nil
        defer { isCancelling = false }
        logStep("cancel requested")
        do {
            let snapshot = try await client.cancelProviderAuthFlow(flowId: flow.flowId, reason: reason)
            stopPolling()
            // The cancel reply is the server's latest word (it may say `completed`).
            if snapshot.flowId == flow.flowId { flow = snapshot }
            return true
        } catch {
            if Self.isNotFound(error) {
                stopPolling()
                isGone = true
                return true
            }
            actionError = "Failed to cancel login: \(error.localizedDescription)"
            return false
        }
    }

    /// Applies a server snapshot for this flow unless it is older than what is shown
    /// or the flow already settled.
    private func apply(_ snapshot: ProviderAuthFlowSnapshot) {
        guard snapshot.flowId == flow.flowId,
              !flow.status.isTerminal,
              snapshot.updatedAt >= flow.updatedAt else { return }
        let previous = flow.status
        flow = snapshot
        guard snapshot.status != previous else { return }
        let failed = snapshot.status == .failed || snapshot.status == .expired
        logStep(
            "status \(snapshot.status.rawValue)",
            metadata: failed ? ["error": snapshot.error ?? ""] : [:],
            warning: failed,
            flush: snapshot.status.isTerminal
        )
    }

    private static func isNotFound(_ error: Error) -> Bool {
        switch error as? APIError {
        case .server(let status, _), .codedServer(let status, _, _):
            status == 404
        default:
            false
        }
    }
}
