import Foundation
import PiDeviceKit
import UIKit

/// What a server's page and the list say about it, from what this device knows and, for a server that is on and
/// allowed, an `initialize` request with its credentials.
enum DeviceMcpServerStatus: Hashable, Sendable {
    /// The request is still out.
    case checking
    case ready
    /// The server wants a sign-in this device doesn't have.
    case needsSignIn
    /// The server refused the pasted token.
    case tokenRefused
    /// The server answered with another HTTP error, such as 404 for a wrong path or 500.
    case serverError(Int)
    case unreachable
    /// The owner withdrew permission to send tool calls to its origin.
    case notAllowed
    /// Use in Sessions is off.
    case off

    var text: String {
        switch self {
        case .checking: String(localized: "Checking…")
        case .ready: String(localized: "Ready")
        case .needsSignIn: String(localized: "Needs Sign-In")
        case .tokenRefused: String(localized: "Token Refused")
        case .serverError(let code): String(localized: "Server Error \(code)")
        case .unreachable: String(localized: "Can't Reach")
        case .notAllowed: String(localized: "Not Allowed")
        case .off: String(localized: "Off")
        }
    }
}

/// MCP servers for This iPhone's sessions, in one order, checked when a session opens and again at every tool call:
///
/// 1. This iPhone runs (`PlatformCapabilities.onDeviceHost`), the server is switched on, and the owner allowed its origin to receive tool
///    calls (`AISharingConsent`, kind `mcpServer`, asked when the server is added): only then does a session get it,
///    and only then does a call go out.
/// 2. Its credentials (a sign-in or a pasted token) stay in this app; the session's runtime adds them to requests for
///    the server's URL (`DeviceMcpSessionAuthorization`), read from the Keychain at each request.
/// 3. A tool that is not read-only runs only after the owner allows the call on the sheet (`ApprovalQueues.deviceMcp`),
///    unless they chose Always Allow for that tool on that server, and only while Oppi is open on screen.
@MainActor
final class DeviceMcpService {
    struct Environment {
        /// This device runs This iPhone (`PlatformCapabilities.onDeviceHost`).
        var isEnabled: @MainActor () -> Bool
        /// Oppi is in front and active.
        var isActive: @MainActor () -> Bool
        /// This iPhone or This iPad.
        var machine: String
    }

    static let shared = DeviceMcpService(
        store: DeviceMcpServerStore(directory: DeviceMcpServerStore.appDefault()),
        credentials: .app,
        approvals: ApprovalQueues.deviceMcp,
        consent: .device,
        environment: .live
    )

    /// How long a session waits for a server's answer.
    static let requestTimeout: Duration = .seconds(120)

    let store: DeviceMcpServerStore
    let credentials: DeviceMcpCredentials
    let approvals: ApprovalQueue<DeviceMcpApprovalRequest>
    let consent: AISharingConsent
    private let environment: Environment
    /// One set of credentials per server, shared by every session, so a refresh runs once for all of them.
    private var authorizations: [UUID: DeviceMcpSessionAuthorization] = [:]
    private let session: URLSession

    init(
        store: DeviceMcpServerStore,
        credentials: DeviceMcpCredentials,
        approvals: ApprovalQueue<DeviceMcpApprovalRequest>,
        consent: AISharingConsent,
        environment: Environment,
        session: URLSession = DeviceMcpOAuth.makeSession()
    ) {
        self.store = store
        self.credentials = credentials
        self.approvals = approvals
        self.consent = consent
        self.environment = environment
        self.session = session
    }

    static func recipient(_ server: DeviceMcpServer) -> AISharingConsent.Recipient? {
        .mcpServer(server.url)
    }

    func isAllowed(_ server: DeviceMcpServer) -> Bool {
        Self.recipient(server).map { consent.isGranted($0, serverId: DeviceHostIdentity.serverId) } ?? false
    }

    // MARK: - Sessions

    /// The servers a session opening now gets.
    func remoteServers() -> [PiRemoteMCPServer] {
        guard environment.isEnabled() else { return [] }
        return store.servers.filter { $0.enabled && isAllowed($0) }.map { server in
            let id = server.id
            return PiRemoteMCPServer(
                name: server.name,
                url: server.url,
                requestTimeout: Self.requestTimeout,
                authorization: authorization(for: server)
            ) { [weak self] call in
                guard let self else { return String(localized: "Oppi closed before the call was allowed.") }
                return await approve(call, on: id)
            }
        }
    }

    private func authorization(for server: DeviceMcpServer) -> DeviceMcpSessionAuthorization {
        if let cached = authorizations[server.id] { return cached }
        let made = DeviceMcpSessionAuthorization(server: server, credentials: credentials, session: session)
        authorizations[server.id] = made
        return made
    }

    /// Nil lets the call go out; otherwise the refusal the script reads. Every call is checked against what holds now
    /// (This iPhone, the server, its switch and its consent), so a change in Settings reaches sessions already
    /// open; a read-only call then goes out, any other asks the owner.
    func approve(_ call: PiMCPToolCall, on serverId: UUID) async -> String? {
        let server: DeviceMcpServer
        switch usable(call, on: serverId) {
        case .success(let found): server = found
        case .failure(let refusal): return refusal.message
        }
        if call.readOnly || store.allows(call.tool, on: serverId) { return nil }
        guard environment.isActive() else {
            return String(localized: "\(call.server)/\(call.tool) needs approval on \(environment.machine), but Oppi isn't open there. Nothing was sent.")
        }
        let request = DeviceMcpApprovalRequest(
            id: UUID(),
            server: server,
            tool: call.tool,
            arguments: Self.pretty(call.argumentsJSON),
            machine: environment.machine,
            sessionName: call.sessionName,
            model: call.model,
            expiresAt: approvals.deadline()
        )
        switch await approvals.ask(request) {
        case .allowed(let always):
            // The server may have been removed, turned off or lost its consent while the sheet waited.
            if case .failure(let refusal) = usable(call, on: serverId) { return refusal.message }
            if always { store.allowAlways(call.tool, on: serverId) }
            return nil
        case .denied:
            return String(localized: "The owner denied \(call.server)/\(call.tool) on \(environment.machine). Nothing was sent.")
        case .expired:
            return String(localized: "Nobody answered the approval for \(call.server)/\(call.tool) in time. Nothing was sent.")
        case .background:
            return String(localized: "Oppi left the screen while \(call.server)/\(call.tool) waited for approval. Nothing was sent.")
        case .cancelled:
            return String(localized: "The call to \(call.server)/\(call.tool) was cancelled. Nothing was sent.")
        }
    }

    private struct Refusal: Error {
        let message: String
    }

    /// The server, while This iPhone runs and the server is still added, on and allowed; else the refusal.
    private func usable(_ call: PiMCPToolCall, on serverId: UUID) -> Result<DeviceMcpServer, Refusal> {
        guard environment.isEnabled() else {
            return .failure(Refusal(message: String(localized: "Run Agents on \(environment.machine) is off. Nothing was sent.")))
        }
        guard let server = store.server(serverId) else {
            return .failure(Refusal(message: String(localized: "The MCP server \(call.server) was removed from this device. Nothing was sent.")))
        }
        guard server.enabled else {
            return .failure(Refusal(message: String(localized: "The MCP server \(call.server) is turned off on \(environment.machine). Nothing was sent.")))
        }
        guard isAllowed(server) else {
            return .failure(Refusal(message: String(localized: "\(environment.machine) isn't allowed to send tool calls to \(call.server). Nothing was sent.")))
        }
        return .success(server)
    }

    static func pretty(_ json: String) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return json }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Settings

    /// The server's status. Only a server that is on and allowed is asked (`initialize`, with its credentials, renewed
    /// once on a refusal); the others get no request.
    func status(of server: DeviceMcpServer) async -> DeviceMcpServerStatus {
        guard isAllowed(server) else { return .notAllowed }
        guard server.enabled else { return .off }
        let authorization = authorization(for: server)
        var sent = (try? await authorization.headers(for: server.url, method: "POST")) ?? [:]
        for attempt in 0 ..< 2 {
            guard let (status, headers) = try? await DeviceMcpSignIn.probe(server.url, headers: sent, session: session) else {
                return .unreachable
            }
            if (200 ..< 300).contains(status) { return .ready }
            guard status == 401 || status == 403 else { return .serverError(status) }
            let token = credentials.pastedToken(server) != nil
            guard attempt == 0, !token,
                  await authorization.recover(status: status, headers: headers, url: server.url, sentAuthorization: sent["Authorization"])
            else { return token ? .tokenRefused : .needsSignIn }
            sent = (try? await authorization.headers(for: server.url, method: "POST")) ?? [:]
        }
        return .needsSignIn
    }

    /// Adds a server the owner allowed (`isAllowed`), with its optional secrets.
    func add(_ server: DeviceMcpServer, token: String?, clientSecret: String?) throws {
        try setToken(token, for: server)
        try credentials.setClientSecret(clientSecret, for: server)
        store.add(server)
    }

    /// Stores a pasted token, which may keep its `Bearer `, or removes it for nil.
    func setToken(_ token: String?, for server: DeviceMcpServer) throws {
        let bare = token.map { $0.replacingOccurrences(of: #"^[Bb]earer\s+"#, with: "", options: .regularExpression) }
        try credentials.setPastedToken(bare, for: server)
    }

    /// Signs in through the server's one authorization, so a refresh in flight can't overwrite the new sign-in.
    /// `callbackLocalOnly` is off only for a test whose browser is this process.
    func signIn(
        _ server: DeviceMcpServer,
        browser: any DeviceMcpBrowser,
        callbackLocalOnly: Bool = true
    ) async throws -> DeviceMcpSignIn.Outcome {
        try await DeviceMcpSignIn.signIn(
            server, into: authorization(for: server), browser: browser, session: session, callbackLocalOnly: callbackLocalOnly
        )
    }

    func signOut(_ server: DeviceMcpServer) async throws {
        try await authorization(for: server).signOut()
    }

    /// Removes the server's secrets, then the server and its grants; the consent for its origin goes too unless
    /// another server uses it. When a secret can't be removed, the server stays listed, so Remove can run again.
    func remove(_ server: DeviceMcpServer) async throws {
        try await authorization(for: server).forget()
        // The forgotten authorization refuses new sign-ins; a server still listed gets a fresh one.
        authorizations[server.id] = nil
        try store.remove(server.id)
        if let recipient = Self.recipient(server),
           !store.servers.contains(where: { Self.recipient($0)?.matches(recipient) == true }) {
            consent.withdraw(recipient, serverId: DeviceHostIdentity.serverId)
        }
    }
}

extension DeviceMcpService.Environment {
    @MainActor static var live: Self {
        Self(
            isEnabled: { PlatformCapabilities.onDeviceHost },
            isActive: { UIApplication.shared.applicationState == .active },
            machine: DeviceHostIdentity.displayName(deviceModel: DeviceHostIdentity.currentDeviceModel())
        )
    }
}
