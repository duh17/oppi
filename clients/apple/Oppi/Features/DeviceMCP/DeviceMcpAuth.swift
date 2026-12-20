import AuthenticationServices
import Foundation
import MCP
import Network
import PiDeviceKit
import UIKit

/// Where a server's secrets live, all on this device and never in a workspace or the JavaScript context: tokens from
/// signing in (the MCP SDK's OAuth storage, under the server's canonical resource URI, `resource(of:)`), and in the
/// Keychain a token the owner pasted and a pre-registered client's secret.
struct DeviceMcpCredentials: Sendable {
    let tokens: any OAuthTokenStorage
    let secrets: any DeviceMcpSecretStore

    static let app = Self(
        tokens: KeychainOAuthTokenStorage(service: "\(AppIdentifiers.subsystem).deviceMcp.oauth", accessibility: .afterFirstUnlockThisDeviceOnly),
        secrets: KeychainDeviceMcpSecrets()
    )

    func pastedToken(_ server: DeviceMcpServer) -> String? {
        try? secrets.read("token.\(server.id.uuidString)")
    }

    func setPastedToken(_ token: String?, for server: DeviceMcpServer) throws {
        try secrets.write(token, account: "token.\(server.id.uuidString)")
    }

    func clientSecret(_ server: DeviceMcpServer) -> String? {
        try? secrets.read("clientSecret.\(server.id.uuidString)")
    }

    func setClientSecret(_ secret: String?, for server: DeviceMcpServer) throws {
        try secrets.write(secret, account: "clientSecret.\(server.id.uuidString)")
    }

    /// The key the MCP SDK's authorizer stores a server's sign-in under: its URL in the canonical form of RFC 8707
    /// (lowercased host, no default port, query or trailing slash). Nil for a URL the SDK can't sign in to: plain
    /// http to anything but this device.
    static func resource(of url: URL) -> URL? {
        try? DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: url)
    }

    /// The server's sign-in, if it has one.
    func signIn(_ server: DeviceMcpServer) async -> OAuthAccessToken? {
        guard let resource = Self.resource(of: server.url) else { return nil }
        return try? await tokens.load(for: resource)
    }
}

protocol DeviceMcpSecretStore: Sendable {
    func read(_ account: String) throws -> String?
    /// Stores `value`, or deletes the item for nil.
    func write(_ value: String?, account: String) throws
}

/// The Keychain items of the app's own group, on this device only: never synced or restored to another.
struct KeychainDeviceMcpSecrets: DeviceMcpSecretStore {
    private var scope: KeychainService.GenericPasswordScope {
        KeychainService.GenericPasswordScope(
            service: "\(AppIdentifiers.subsystem).deviceMcp",
            accessGroup: nil,
            accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )
    }

    func read(_ account: String) throws -> String? {
        try KeychainService.readGenericPassword(account: account, in: scope).map { String(decoding: $0, as: UTF8.self) }
    }

    func write(_ value: String?, account: String) throws {
        guard let value else { return try KeychainService.deleteGenericPassword(account: account, in: scope) }
        try KeychainService.upsertGenericPassword(Data(value.utf8), account: account, in: scope)
    }
}

/// The MCP SDK's OAuth client, set up for one server: tokens stored under the server's URL (the resource indicator),
/// registered as Oppi, a native app.
enum DeviceMcpOAuth {
    static func authentication(clientId: String?, clientSecret: String?) -> OAuthConfiguration.TokenEndpointAuthentication {
        guard let clientId, !clientId.isEmpty else { return .dynamicRegistration }
        guard let clientSecret, !clientSecret.isEmpty else { return .publicClient(clientID: clientId) }
        return .clientSecretPost(clientID: clientId, clientSecret: clientSecret)
    }

    static func configuration(
        _ server: DeviceMcpServer,
        authentication: OAuthConfiguration.TokenEndpointAuthentication,
        redirectURI: URL,
        delegate: any OAuthAuthorizationDelegate
    ) -> OAuthConfiguration {
        var configuration = OAuthConfiguration.authorizationCode(authentication: authentication, redirectURI: redirectURI, delegate: delegate)
        configuration.endpointOverrides = .init(resource: server.url)
        configuration.clientName = "Oppi"
        configuration.applicationType = .native
        return configuration
    }

    /// Requests of the sign-in itself: a probe that follows no redirect, so its token never leaves the server's URL.
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration)
    }
}

// MARK: - Sessions

/// A server's credentials as This iPhone's sessions use them (`PiRemoteMCPServer.authorization`), read from this
/// device at each request, so a token replaced, removed or signed out of in Settings applies to sessions already
/// open: the pasted token as is, else the signed-in token, refreshed on a refusal, else none. A session never starts
/// a sign-in: when the refresh fails too, the call fails and Settings › MCP Servers signs in again.
///
/// It is the one writer of the server's sign-in: a refresh, a new sign-in (`commit`) and Sign Out or Remove run one at
/// a time, and a sign-in or sign-out discards the refresh of the token it replaced, so a refresh in flight can't bring
/// back a token signed out of or overwrite a new sign-in.
actor DeviceMcpSessionAuthorization: PiMCPAuthorization {
    private let server: DeviceMcpServer
    let credentials: DeviceMcpCredentials
    private let session: URLSession
    /// The authorizer for the client the sign-in registered (or the pre-registered one), made on first use.
    private var authorizer: (clientId: String, authorizer: OAuthAuthorizer)?
    /// Moves on at every sign-in and sign-out; an authorizer made before writes nothing more.
    private(set) var generation = 0
    /// The last write of the sign-in, which the next one waits for.
    private var lastWrite: Task<Void, any Error>?
    /// Set while Remove forgets the server, and for good once it did: a sign-in finishing then stores nothing.
    private var removed = false

    init(server: DeviceMcpServer, credentials: DeviceMcpCredentials, session: URLSession) {
        self.server = server
        self.credentials = credentials
        self.session = session
    }

    func headers(for url: URL, method: String) async throws -> [String: String] {
        if let token = credentials.pastedToken(server) { return ["Authorization": "Bearer \(token)"] }
        guard let stored = await credentials.signIn(server) else { return [:] }
        // Without a client id kept with it, the token is used until it expires.
        guard let authorizer = authorizer(for: stored) else { return ["Authorization": "Bearer \(stored.value)"] }
        return try await authorizer.authorizationHeaders(for: url, method: method)
    }

    func recover(status: Int, headers: [String: String], url: URL, sentAuthorization: String?) async -> Bool {
        guard credentials.pastedToken(server) == nil, let stored = await credentials.signIn(server),
              let authorizer = authorizer(for: stored) else { return false }
        let challenge = HTTPAuthorizationChallenge(statusCode: status, headers: headers, endpoint: url, sentAuthorization: sentAuthorization)
        return (try? await authorizer.handleChallenge(challenge, session: session))?.shouldRetry ?? false
    }

    /// A client registered at sign-in is a public client; its id is kept with the token.
    private func authorizer(for stored: OAuthAccessToken) -> OAuthAuthorizer? {
        guard let clientId = server.clientId ?? stored.clientID else { return nil }
        if let authorizer, authorizer.clientId == clientId { return authorizer.authorizer }
        let configuration = DeviceMcpOAuth.configuration(
            server,
            authentication: DeviceMcpOAuth.authentication(clientId: clientId, clientSecret: credentials.clientSecret(server)),
            // Never followed: a session's authorizer refuses to sign in.
            redirectURI: server.url,
            delegate: RefusingAuthorizationDelegate()
        )
        let made = OAuthAuthorizer(configuration: configuration, tokenStorage: GenerationTokens(owner: self, generation: generation))
        authorizer = (clientId, made)
        return made
    }

    /// Stores a new sign-in in place of the current one.
    func commit(_ token: OAuthAccessToken) async throws {
        guard !removed else { throw DeviceMcpSignIn.Failure(message: String(localized: "This server was removed.")) }
        replaceSignIn()
        try await write(ifGeneration: nil) { tokens, resource in try await tokens.save(token, for: resource) }
    }

    /// Drops the sign-in; a pasted token and a pre-registered client's secret stay.
    func signOut() async throws {
        replaceSignIn()
        try await write(ifGeneration: nil) { tokens, resource in try await tokens.clear(for: resource) }
    }

    /// Drops every secret of a removed server, trying each even when one fails; the first failure is thrown.
    func forget() async throws {
        removed = true
        var failure: (any Error)?
        do { try await signOut() } catch { failure = error }
        do { try credentials.setPastedToken(nil, for: server) } catch { failure = failure ?? error }
        do { try credentials.setClientSecret(nil, for: server) } catch { failure = failure ?? error }
        if let failure {
            // The server stays listed, so it may sign in again.
            removed = false
            throw failure
        }
    }

    /// Retires the current authorizer: whatever it still saves or clears is dropped.
    private func replaceSignIn() {
        generation += 1
        authorizer = nil
    }

    /// Runs `body` on the sign-in's storage after every earlier write; with `generation`, only while that is still
    /// the current one.
    fileprivate func write(
        ifGeneration expected: Int?,
        _ body: @escaping @Sendable (any OAuthTokenStorage, URL) async throws -> Void
    ) async throws {
        guard let resource = DeviceMcpCredentials.resource(of: server.url) else { return }
        let previous = lastWrite
        let tokens = credentials.tokens
        let task = Task {
            _ = await previous?.result
            if let expected, expected != generation { return }
            try await body(tokens, resource)
        }
        lastWrite = task
        try await task.value
    }
}

/// The storage of one authorizer of a session's credentials: it reads the sign-in, and writes it through its owner
/// only while the owner's generation is still the one it was made in.
private struct GenerationTokens: OAuthTokenStorage {
    let owner: DeviceMcpSessionAuthorization
    let generation: Int

    func load(for resource: URL) async throws -> OAuthAccessToken? {
        try await owner.credentials.tokens.load(for: resource)
    }

    func save(_ token: OAuthAccessToken, for resource: URL) async throws {
        try await owner.write(ifGeneration: generation) { tokens, resource in try await tokens.save(token, for: resource) }
    }

    func clear(for resource: URL) async throws {
        try await owner.write(ifGeneration: generation) { tokens, resource in try await tokens.clear(for: resource) }
    }
}

/// A session's authorizer: refreshing is all it may do.
private struct RefusingAuthorizationDelegate: OAuthAuthorizationDelegate {
    struct SignInNeeded: LocalizedError {
        var errorDescription: String? { String(localized: "Sign in again in Settings › Experiments › MCP Servers.") }
    }

    func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
        throw SignInNeeded()
    }
}

// MARK: - Signing in

/// Shows the authorization page and tells when the person closed it before it finished. The app's is an
/// authentication session; tests drive the page themselves.
@MainActor
protocol DeviceMcpBrowser: AnyObject, Sendable {
    func open(_ url: URL, closed: @escaping @Sendable () -> Void)
    func close()
}

/// Signs in to a server the way Sign in with ChatGPT does on this device: the authorization server redirects to a
/// loopback port on this device (`http://127.0.0.1:<port>/callback`), served only while the sign-in runs. The MCP
/// SDK's authorizer finds the authorization server, registers Oppi with it (or uses a pre-registered client), sends
/// the PKCE challenge, checks the redirect's `state` and `iss`, and stores the tokens.
enum DeviceMcpSignIn {
    enum Outcome: Equatable, Sendable {
        case signedIn
        /// The server answered without credentials.
        case noSignInNeeded
    }

    struct Failure: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    /// Signs in afresh, then stores the token through the server's `authorization`, its one writer.
    static func signIn(
        _ server: DeviceMcpServer,
        into authorization: DeviceMcpSessionAuthorization,
        browser: any DeviceMcpBrowser,
        session: URLSession = DeviceMcpOAuth.makeSession(),
        callbackLocalOnly: Bool = true
    ) async throws -> Outcome {
        guard let resource = DeviceMcpCredentials.resource(of: server.url) else {
            throw Failure(message: String(localized: "Sign-in needs https, or http to this device. Use a token for this server instead."))
        }
        let callback = try await DeviceMcpLoopbackCallback.start(localOnly: callbackLocalOnly)
        defer { callback.close() }
        let configuration = DeviceMcpOAuth.configuration(
            server,
            authentication: DeviceMcpOAuth.authentication(
                clientId: server.clientId, clientSecret: authorization.credentials.clientSecret(server)
            ),
            redirectURI: try callback.redirectURI(),
            delegate: BrowserAuthorizationDelegate(callback: callback, browser: browser)
        )
        // The sign-in's token stays here until it worked.
        let fresh = InMemoryOAuthTokenStorage()
        let authorizer = OAuthAuthorizer(configuration: configuration, tokenStorage: fresh)
        var sent: [String: String] = [:]
        for attempt in 0 ..< 2 {
            let (status, headers) = try await probe(server.url, headers: sent, session: session)
            if (200 ..< 300).contains(status) {
                guard attempt > 0, let token = fresh.load(for: resource) else { return .noSignInNeeded }
                try await authorization.commit(token)
                return .signedIn
            }
            guard status == 401 || status == 403, attempt == 0 else {
                throw Failure(message: String(localized: "The server answered \(status) after signing in."))
            }
            let challenge = HTTPAuthorizationChallenge(
                statusCode: status, headers: headers, endpoint: server.url, operationKey: "initialize",
                sentAuthorization: sent["Authorization"]
            )
            guard try await authorizer.handleChallenge(challenge, session: session).shouldRetry else {
                throw Failure(message: String(localized: "This server's sign-in isn't one Oppi can do. Use a token for it instead."))
            }
            sent = try await authorizer.authorizationHeaders(for: server.url, method: "POST")
        }
        throw Failure(message: String(localized: "The server did not accept the sign-in."))
    }

    /// An `initialize` request: its status and headers say whether the server wants credentials. The body is not
    /// read, so a server that keeps its answer's stream open doesn't hold the probe.
    static func probe(_ url: URL, headers: [String: String], session: URLSession) async throws -> (Int, [String: String]) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"oppi-device","version":"1"}}}"#.utf8)
        let (body, response) = try await session.bytes(for: request, delegate: NoRedirects())
        body.task.cancel()
        guard let http = response as? HTTPURLResponse else { throw Failure(message: String(localized: "The server did not answer over HTTP.")) }
        var fields: [String: String] = [:]
        for (name, value) in http.allHeaderFields { fields["\(name)"] = "\(value)" }
        return (http.statusCode, fields)
    }
}

/// Refuses every redirect, so a probe's credentials go only to the URL it names.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

/// The authorizer's way to the person: shows the page, then waits for the redirect on the loopback port.
private struct BrowserAuthorizationDelegate: OAuthAuthorizationDelegate {
    let callback: DeviceMcpLoopbackCallback
    let browser: any DeviceMcpBrowser

    func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
        let callback = callback
        await browser.open(url) { callback.fail(CancellationError()) }
        defer { Task { @MainActor [browser] in browser.close() } }
        return try await callback.wait()
    }
}

/// The loopback listener a sign-in redirects to: `GET /callback` on 127.0.0.1 and a port the system picks, local
/// connections only, open from the start of a sign-in until its end. It answers the browser with a page saying to
/// return to Oppi and hands the redirect URL (with `code`, `state` and `iss`) to the authorizer, which checks it.
final class DeviceMcpLoopbackCallback: @unchecked Sendable {
    private let queue = DispatchQueue(label: "DeviceMCP.signIn.callback")
    private var server: PiLoopbackHTTPServer?
    private var waiter: CheckedContinuation<URL, Error>?
    private var result: Result<URL, Error>?
    private(set) var port = 0

    func redirectURI() throws -> URL {
        guard let url = URL(string: "http://127.0.0.1:\(port)/callback") else {
            throw DeviceMcpSignIn.Failure(message: String(localized: "Oppi could not listen for the sign-in."))
        }
        return url
    }

    /// Listens on a random port of the dynamic range, another when one is taken.
    /// `localOnly` is off only for a test whose browser is this process (`PiLoopbackHTTPServer`).
    static func start(localOnly: Bool = true) async throws -> DeviceMcpLoopbackCallback {
        let callback = DeviceMcpLoopbackCallback()
        var attempt = 0
        while true {
            do {
                try await callback.listen(on: Int.random(in: 49_152 ... 65_535), localOnly: localOnly)
                return callback
            } catch let failure as PiLoopbackHTTPServer.Failure where failure.code == "EADDRINUSE" && attempt < 8 {
                attempt += 1
            }
        }
    }

    private func listen(on port: Int, localOnly: Bool) async throws {
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    server = try PiLoopbackHTTPServer(
                        port: port, host: "127.0.0.1", localOnly: localOnly, queue: queue,
                        onRequest: { [weak self] connection, method, target in self?.receive(connection, method, target) },
                        onReady: { [self] failure in
                            guard let failure else { return ready.resume() }
                            server?.close()
                            server = nil
                            ready.resume(throwing: failure)
                        }
                    )
                } catch {
                    ready.resume(throwing: error)
                }
            }
        }
        self.port = port
    }

    /// The redirect URL, once the browser follows it.
    func wait() async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    if let result { return continuation.resume(with: result) }
                    waiter = continuation
                }
            }
        } onCancel: {
            fail(CancellationError())
        }
    }

    func fail(_ error: Error) {
        queue.async { [self] in finish(.failure(error)) }
    }

    func close() {
        queue.async { [self] in
            server?.close()
            server = nil
            finish(.failure(CancellationError()))
        }
    }

    private func finish(_ outcome: Result<URL, Error>) {
        guard result == nil else { return }
        result = outcome
        waiter?.resume(with: outcome)
        waiter = nil
    }

    private func receive(_ connection: NWConnection, _ method: String, _ target: String) {
        guard method == "GET", target.hasPrefix("/callback?"), result == nil,
              let url = URL(string: "http://127.0.0.1:\(port)\(target)") else {
            return PiLoopbackHTTPServer.respond(connection, status: 404, headers: [], body: "Not found")
        }
        let page = String(localized: "Sign-in finished. Return to Oppi.")
        PiLoopbackHTTPServer.respond(
            connection, status: 200, headers: ["Content-Type", "text/html; charset=utf-8"],
            body: "<!doctype html><meta name=viewport content=\"width=device-width\"><p style=\"font:20px -apple-system;text-align:center;margin-top:30vh\">\(page)</p>"
        )
        finish(.success(url))
    }
}

/// The authorization page in an authentication session: Apple's sign-in browser, with Safari's cookies, passwords
/// and passkeys. Its callback scheme never fires; the redirect lands on the loopback port and the sign-in closes it.
@MainActor
final class DeviceMcpAuthenticationSessionBrowser: NSObject, DeviceMcpBrowser, ASWebAuthenticationPresentationContextProviding {
    private let anchor: ASPresentationAnchor
    private var session: ASWebAuthenticationSession?

    init(anchor: ASPresentationAnchor) {
        self.anchor = anchor
    }

    func open(_ url: URL, closed: @escaping @Sendable () -> Void) {
        let session = ASWebAuthenticationSession(
            url: url,
            callback: .customScheme(ProviderAuthFlowPresentation.loopbackSessionScheme)
        ) { _, error in
            if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin { closed() }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false
        self.session = session
        if !session.start() { closed() }
    }

    func close() {
        session?.cancel()
        session = nil
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { anchor }
    }
}
