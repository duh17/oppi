import CryptoKit
import Foundation
import MCP
import PiDeviceKit
import Testing
import UIKit
@testable import Oppi

/// MCP servers for This iPhone (`DeviceMcpService`): what the owner may add, where it is kept, who a session gets
/// (the experiment, the switch, the consent for the server's origin), the approval of each call that is not
/// read-only, and the OAuth sign-in against a fake authorization server (discovery, dynamic registration, PKCE, the
/// redirect's `state` and `iss`, refresh).
@MainActor
@Suite("MCP servers for This iPhone", .serialized)
struct DeviceMcpTests {
    private let directory: URL
    private let defaults: UserDefaults
    private let consent: AISharingConsent
    private let secrets = MemorySecrets()
    private let credentials: DeviceMcpCredentials
    /// The MCP Servers experiment, which a test may turn off while a session is open.
    private let experiment = Locked(true)

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("DeviceMcpTests-\(UUID().uuidString)")
        defaults = try #require(UserDefaults(suiteName: "DeviceMcpTests.\(UUID().uuidString)"))
        consent = AISharingConsent(defaults: defaults)
        credentials = DeviceMcpCredentials(tokens: InMemoryOAuthTokenStorage(), secrets: secrets)
        FakeOAuth.reset()
    }

    private func service(
        enabled: Bool = true,
        active: Bool = true,
        approvals: ApprovalQueue<DeviceMcpApprovalRequest> = ApprovalQueue()
    ) -> DeviceMcpService {
        let experiment = experiment
        return DeviceMcpService(
            store: DeviceMcpServerStore(directory: directory),
            credentials: credentials,
            approvals: approvals,
            consent: consent,
            environment: .init(isEnabled: { enabled && experiment.value }, isActive: { active }, machine: "This iPhone"),
            session: FakeOAuth.session()
        )
    }

    private static func server(_ name: String = "docs", url: String = "https://mcp.test/mcp", clientId: String? = nil) -> DeviceMcpServer {
        DeviceMcpServer(id: UUID(), name: name, url: URL(string: url)!, enabled: true, clientId: clientId)
    }

    private func allow(_ server: DeviceMcpServer) throws {
        consent.grant(try #require(DeviceMcpService.recipient(server)), serverId: DeviceHostIdentity.serverId)
    }

    /// Signs in through `service`'s authorization of the server, or through one of its own.
    private func signIn(
        _ server: DeviceMcpServer,
        browser: FakeBrowser = FakeBrowser(),
        with service: DeviceMcpService? = nil
    ) async throws -> DeviceMcpSignIn.Outcome {
        if let service { return try await service.signIn(server, browser: browser, callbackLocalOnly: false) }
        let authorization = DeviceMcpSessionAuthorization(server: server, credentials: credentials, session: FakeOAuth.session())
        return try await DeviceMcpSignIn.signIn(server, into: authorization, browser: browser, session: FakeOAuth.session(), callbackLocalOnly: false)
    }

    // MARK: - Page

    @Test("This iPhone's MCP Servers page shows only the Phone row until the experiment is on, then its servers and Add, following a flip while it shows")
    func pageShowsServersOnlyWithTheExperiment() async throws {
        let settings = SettingsStore(serverId: nil, device: DeviceAdapter(defaults: defaults), server: ServerAdapter { _ in nil })
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let page = SettingsDeviceMcpViewController(service: service(), settings: settings)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.rootViewController = page
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func shown() -> (sections: [SettingsDeviceMcpViewController.Section], add: Bool) {
            page.updatePropertiesIfNeeded()
            page.view.layoutIfNeeded()
            let add = page.navigationItem.rightBarButtonItems?.contains { $0.accessibilityIdentifier == "settings.deviceMcp.add" } == true
            return (page.dataSource?.snapshot().sectionIdentifiers ?? [], add)
        }
        let off = shown()
        #expect(off.sections == [.phone])
        #expect(!off.add, "Add Server waits for the experiment")
        _ = await settings.set(SettingsCatalog.experimentDeviceMcp, true).value
        let on = shown()
        #expect(on.sections == [.phone, .servers])
        #expect(on.add)
        _ = await settings.set(SettingsCatalog.experimentDeviceMcp, false).value
        #expect(shown().sections == [.phone], "turning it off while the page shows hides the servers again")
    }

    // MARK: - Store

    @Test func onlyAShortUniqueNameAndAnAllowedURLAreAccepted() {
        let taken = [Self.server("docs")]
        func message(_ name: String, _ url: String) -> String? {
            if case .failure(let failure) = DeviceMcpServerInput.validate(name: name, url: url, taken: taken) { return failure.message }
            return nil
        }
        #expect(message("linear", "https://mcp.linear.app/mcp") == nil)
        #expect(message(" Linear ", "https://mcp.linear.app/mcp") == nil, "the name is trimmed and lowercased")
        #expect(message("local", "http://127.0.0.1:8080/mcp") == nil, "http reaches this device")
        #expect(message("docs", "https://other.test/mcp")?.contains("Another server") == true)
        #expect(message("phone", "https://other.test/mcp")?.contains("Phone Tools") == true)
        #expect(message("my-server", "https://other.test/mcp") != nil)
        #expect(message("1st", "https://other.test/mcp") != nil)
        #expect(message("plain", "http://example.com/mcp") != nil, "plain http to a public host is refused")
        #expect(message("ftp", "ftp://example.com/mcp") != nil)
        #expect(message("frag", "https://example.com/mcp#x") != nil)
        #expect(message("user", "https://me:pw@example.com/mcp") != nil)
    }

    /// Two servers at one URL would share one sign-in, so any spelling of a URL already added is refused.
    @Test(arguments: ["https://mcp.test/mcp", "https://mcp.test/mcp/", "https://MCP.test/mcp", "https://mcp.test:443/mcp"])
    func aURLAnotherServerUsesIsRefused(_ url: String) {
        let taken = [Self.server("docs")]
        guard case .failure(let failure) = DeviceMcpServerInput.validate(name: "other", url: url, taken: taken) else {
            Issue.record("\(url) was accepted")
            return
        }
        #expect(failure.message.contains("docs") && failure.message.contains("URL"))
        if case .failure = DeviceMcpServerInput.validate(name: "other", url: "https://mcp.test/other", taken: taken) {
            Issue.record("another path on the same host is its own server")
        }
    }

    @Test func serversAndAlwaysAllowSurviveARelaunchAndGoWithTheServer() throws {
        let store = DeviceMcpServerStore(directory: directory)
        let docs = Self.server("docs")
        let linear = Self.server("linear", url: "https://mcp.linear.app/mcp")
        store.add(docs)
        store.add(linear)
        store.setEnabled(docs.id, false)
        store.allowAlways("create_issue", on: linear.id)
        store.allowAlways("search", on: docs.id)

        let reopened = DeviceMcpServerStore(directory: directory)
        #expect(reopened.servers.map(\.name) == ["docs", "linear"])
        #expect(reopened.server(docs.id)?.enabled == false)
        #expect(reopened.allows("create_issue", on: linear.id) && !reopened.allows("create_issue", on: docs.id))

        reopened.revoke(DeviceMcpGrant(server: linear.id, tool: "create_issue"))
        try reopened.remove(docs.id)
        let again = DeviceMcpServerStore(directory: directory)
        #expect(again.servers.map(\.name) == ["linear"])
        #expect(again.grants.isEmpty)
    }

    // MARK: - Consent and sessions

    @Test func consentNamesTheOriginAndCoversItsPaths() throws {
        let one = try #require(AISharingConsent.Recipient.mcpServer(URL(string: "https://MCP.example.com/a")!))
        let two = try #require(AISharingConsent.Recipient.mcpServer(URL(string: "https://mcp.example.com/b")!))
        let port = try #require(AISharingConsent.Recipient.mcpServer(URL(string: "https://mcp.example.com:8443/a")!))
        #expect(one.kind == .mcpServer && one.id == "https://mcp.example.com" && one.name == "mcp.example.com")
        #expect(one.matches(two) && !one.matches(port))
        let title = AISharingConsentSheetViewController.Copy.title(for: one)
        let message = AISharingConsentSheetViewController.Copy.message(for: one, host: .device(name: "This iPhone"))
        #expect(title.contains("mcp.example.com"))
        #expect(message.contains("https://mcp.example.com") && message.contains("arguments") && message.contains("Sign-in tokens stay"))
    }

    @Test func aSessionGetsOnlyServersThatAreOnAndAllowed() async throws {
        let service = service()
        let docs = Self.server("docs")
        let off = Self.server("off", url: "https://off.test/mcp")
        let unallowed = Self.server("unallowed", url: "https://unallowed.test/mcp")
        for server in [docs, off, unallowed] { try service.add(server, token: nil, clientSecret: nil) }
        service.store.setEnabled(off.id, false)
        try allow(docs)
        try allow(off)

        let servers = service.remoteServers()
        #expect(servers.map(\.name) == ["docs"])
        #expect(servers.first?.url == docs.url)
        #expect(try await servers.first?.authorization?.headers(for: docs.url, method: "POST") == [:], "no credentials, no header")
        #expect(self.service(enabled: false).remoteServers().isEmpty, "the experiment is off")

        consent.withdraw(try #require(DeviceMcpService.recipient(docs)), serverId: DeviceHostIdentity.serverId)
        #expect(service.remoteServers().isEmpty, "the consent was withdrawn")
    }

    /// A pasted token is read at each request: replacing or removing it, or removing the server, reaches a session
    /// that is already open.
    @Test func aPastedTokenIsSentAsBearerReadLiveAndNeverRenewed() async throws {
        let service = service()
        let github = Self.server("github", url: "https://api.githubcopilot.com/mcp/")
        try service.add(github, token: "Bearer ghp_example", clientSecret: nil)
        try allow(github)
        let authorization = try #require(service.remoteServers().first?.authorization)
        #expect(try await authorization.headers(for: github.url, method: "POST") == ["Authorization": "Bearer ghp_example"])
        #expect(await authorization.recover(status: 401, headers: [:], url: github.url, sentAuthorization: nil) == false)

        try service.setToken("ghp_replaced", for: github)
        #expect(try await authorization.headers(for: github.url, method: "POST") == ["Authorization": "Bearer ghp_replaced"])

        try await service.remove(github)
        #expect(credentials.pastedToken(github) == nil && service.store.servers.isEmpty)
        #expect(try await authorization.headers(for: github.url, method: "POST") == [:], "the open session sends it no more")
        #expect(consent.grants.isEmpty, "the last server on the origin takes its consent along")
    }

    /// Every call, read-only too, is checked when it is made: the experiment, the server, its switch and its
    /// consent. A read-only call then goes out without a sheet.
    @Test func everyCallChecksTheServerIsStillOnAndAllowed() async throws {
        let approvals = ApprovalQueue<DeviceMcpApprovalRequest>()
        let service = service(approvals: approvals)
        let docs = Self.server("docs")
        try service.add(docs, token: nil, clientSecret: nil)
        try allow(docs)
        let approve = try #require(service.remoteServers().first).approve
        let read = PiMCPToolCall(server: "docs", tool: "search", readOnly: true, argumentsJSON: "{}")

        #expect(await approve(read) == nil)
        #expect(approvals.presented == nil, "a read-only call asks nobody")

        service.store.setEnabled(docs.id, false)
        #expect(await approve(read)?.contains("turned off") == true)
        service.store.setEnabled(docs.id, true)

        let recipient = try #require(DeviceMcpService.recipient(docs))
        consent.withdraw(recipient, serverId: DeviceHostIdentity.serverId)
        #expect(await approve(read)?.contains("isn't allowed") == true)
        consent.grant(recipient, serverId: DeviceHostIdentity.serverId)

        experiment.mutate { $0 = false }
        #expect(await approve(read)?.contains("MCP Servers is off") == true)
        experiment.mutate { $0 = true }
        #expect(await approve(read) == nil)

        try await service.remove(docs)
        #expect(await approve(read)?.contains("removed") == true)
        #expect(approvals.presented == nil)
    }

    /// A secret that can't be deleted leaves the server listed with its consent, so Remove can run again; the
    /// others are deleted all the same.
    @Test func aServerWhoseSecretCantBeRemovedStaysListed() async throws {
        let service = service()
        let docs = Self.server("docs")
        try service.add(docs, token: "tok", clientSecret: "secret")
        try allow(docs)
        secrets.refusing.mutate { $0 = "token." }

        await #expect(throws: (any Error).self) { try await service.remove(docs) }
        #expect(service.store.servers.map(\.id) == [docs.id])
        #expect(DeviceMcpServerStore(directory: directory).servers.map(\.id) == [docs.id])
        #expect(service.isAllowed(docs))
        #expect(credentials.clientSecret(docs) == nil, "the other secrets went")

        secrets.refusing.mutate { $0 = nil }
        try await service.remove(docs)
        #expect(service.store.servers.isEmpty && credentials.pastedToken(docs) == nil && !service.isAllowed(docs))
    }

    // MARK: - Status

    @Test func theStatusSaysWhatTheServerAnswers() async throws {
        let service = service()
        let open = Self.server("open", url: "https://open.test/mcp")
        let locked = Self.server("locked")
        let refused = Self.server("refused")
        let missing = Self.server("missing", url: "https://mcp.test/missing")
        let off = Self.server("off", url: "https://open.test/mcp")
        let unallowed = Self.server("unallowed", url: "https://unallowed.test/mcp")
        for server in [open, locked, missing, off, unallowed] { try service.add(server, token: nil, clientSecret: nil) }
        try service.add(refused, token: "wrong", clientSecret: nil)
        service.store.setEnabled(off.id, false)
        for server in [open, locked, refused, missing, off] { try allow(server) }

        #expect(await service.status(of: open) == .ready)
        #expect(await service.status(of: locked) == .needsSignIn)
        #expect(await service.status(of: refused) == .tokenRefused)
        #expect(await service.status(of: missing) == .serverError(404), "an answer other than 401 or 403 is the server's error")
        #expect(DeviceMcpServerStatus.serverError(404).text.contains("404"))
        let gone = Self.server("gone", url: "https://gone.test/mcp")
        try service.add(gone, token: nil, clientSecret: nil)
        try allow(gone)
        #expect(await service.status(of: gone) == .unreachable)
        #expect(await service.status(of: try #require(service.store.server(off.id))) == .off)
        #expect(await service.status(of: unallowed) == .notAllowed)
        #expect(!FakeOAuth.state.value.hosts.contains("unallowed.test"), "Not Allowed sends nothing")

        _ = try await signIn(locked, with: service)
        #expect(await service.status(of: locked) == .ready)
    }

    // MARK: - Approvals

    @Test func aCallAsksUntilAlwaysAllowAndDenyReachesTheScript() async throws {
        let approvals = ApprovalQueue<DeviceMcpApprovalRequest>()
        let service = service(approvals: approvals)
        let linear = Self.server("linear", url: "https://mcp.linear.app/mcp")
        try service.add(linear, token: nil, clientSecret: nil)
        try allow(linear)
        let call = PiMCPToolCall(server: "linear", tool: "create_issue", argumentsJSON: #"{"title":"Ship it"}"#, sessionName: "Plan", model: "anthropic/claude")
        // The hook a session's runtime calls.
        let approve = try #require(service.remoteServers().first).approve

        func answer(_ choice: ApprovalAnswer) async -> String? {
            let pending = Task { await approve(call) }
            let request = await presented(approvals)
            #expect(request?.tool == "create_issue" && request?.server.id == linear.id && request?.host == "mcp.linear.app")
            #expect(request?.arguments.contains(#""title" : "Ship it""#) == true && request?.sessionName == "Plan")
            if let request { approvals.answer(request.id, choice) }
            return await pending.value
        }

        let denied = await answer(.deny)
        #expect(denied?.contains("denied") == true && denied?.contains("Nothing was sent") == true)
        #expect(await answer(.allowOnce) == nil)
        #expect(!service.store.allows("create_issue", on: linear.id))
        #expect(await answer(.alwaysAllow) == nil)
        #expect(service.store.allows("create_issue", on: linear.id))
        #expect(await service.approve(call, on: linear.id) == nil && approvals.presented == nil, "Always Allow asks no more")
    }

    /// What changed while the sheet waited holds: a server removed, turned off or no longer allowed, or MCP Servers
    /// turned off, refuses the call the owner then allowed, and Always Allow saves no grant.
    @Test(arguments: ["removed", "turned off", "isn't allowed", "MCP Servers is off"])
    func aChangeWhileTheSheetWaitsRefusesTheAllowedCall(_ change: String) async throws {
        let approvals = ApprovalQueue<DeviceMcpApprovalRequest>()
        let service = service(approvals: approvals)
        let linear = Self.server("linear", url: "https://mcp.linear.app/mcp")
        try service.add(linear, token: nil, clientSecret: nil)
        try allow(linear)
        let call = PiMCPToolCall(server: "linear", tool: "create_issue", argumentsJSON: "{}")

        let pending = Task { await service.approve(call, on: linear.id) }
        let request = try #require(await presented(approvals))
        switch change {
        case "removed": try await service.remove(linear)
        case "turned off": service.store.setEnabled(linear.id, false)
        case "isn't allowed": consent.withdraw(try #require(DeviceMcpService.recipient(linear)), serverId: DeviceHostIdentity.serverId)
        default: experiment.mutate { $0 = false }
        }
        approvals.answer(request.id, .alwaysAllow)
        let refusal = await pending.value
        #expect(refusal?.contains(change) == true && refusal?.contains("Nothing was sent") == true, "\(String(describing: refusal))")
        #expect(service.store.grants.isEmpty, "no grant for a server the call may not reach")
    }

    @Test func nobodyOnScreenOrInTimeDenies() async throws {
        let approvals = ApprovalQueue<DeviceMcpApprovalRequest>(timeout: .milliseconds(100))
        let linear = Self.server("linear", url: "https://mcp.linear.app/mcp")
        let call = PiMCPToolCall(server: "linear", tool: "create_issue", argumentsJSON: "{}")

        let inactive = service(active: false, approvals: approvals)
        try inactive.add(linear, token: nil, clientSecret: nil)
        try allow(linear)
        #expect(await inactive.approve(call, on: linear.id)?.contains("isn't open") == true)
        #expect(approvals.presented == nil)

        let active = service(approvals: approvals)
        #expect(await active.approve(call, on: linear.id)?.contains("in time") == true)

        let pending = Task { await active.approve(call, on: linear.id) }
        _ = await presented(approvals)
        approvals.appEnteredBackground()
        #expect(await pending.value?.contains("left the screen") == true)
    }

    private func presented(_ approvals: ApprovalQueue<DeviceMcpApprovalRequest>) async -> DeviceMcpApprovalRequest? {
        for _ in 0 ..< 500 {
            if let request = approvals.presented { return request }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    // MARK: - Sign-in

    @Test func signInDiscoversRegistersUsesPKCEAndStoresTheToken() async throws {
        let server = Self.server()
        let browser = FakeBrowser()
        let outcome = try await signIn(server, browser: browser)
        #expect(outcome == .signedIn)

        let log = FakeOAuth.state.value
        #expect(log.paths.contains("/.well-known/oauth-protected-resource/mcp"))
        #expect(log.paths.contains("/.well-known/oauth-authorization-server"))
        let registration = try #require(log.registration)
        #expect(registration["client_name"] as? String == "Oppi")
        let redirect = try #require((registration["redirect_uris"] as? [String])?.first)
        #expect(redirect.hasPrefix("http://127.0.0.1:") && redirect.hasSuffix("/callback"))
        let exchange = try #require(log.tokenRequests.first)
        #expect(exchange["grant_type"] == "authorization_code" && exchange["client_id"] == "client-1")
        #expect(exchange["redirect_uri"] == redirect && exchange["resource"] == "https://mcp.test/mcp")
        #expect(log.verifiedPKCE, "the code verifier matches the S256 challenge")
        let stored = try #require(await credentials.signIn(server))
        #expect(stored.value == "at-1" && stored.refreshToken == "rt-1" && stored.clientID == "client-1")
        #expect(browser.closed, "the sign-in page closes once the redirect arrived")

        // The loopback port lives only during the sign-in.
        let port = try #require(URL(string: redirect)?.port)
        await #expect(throws: (any Error).self) {
            _ = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/callback?code=late&state=x")!)
        }
    }

    @Test(arguments: [FakeBrowser.Tamper.state, .issuer])
    func aRedirectFromAnotherFlowIsRefused(_ tamper: FakeBrowser.Tamper) async throws {
        let server = Self.server()
        await #expect(throws: (any Error).self) {
            _ = try await signIn(server, browser: FakeBrowser(tamper: tamper))
        }
        #expect(FakeOAuth.state.value.tokenRequests.isEmpty, "no code is exchanged")
        #expect(await credentials.signIn(server) == nil)
    }

    /// The sign-in is found, used and deleted under the SDK's canonical form of the server's URL, however the owner
    /// typed it.
    @Test(arguments: ["https://mcp.test/mcp/", "https://MCP.test/mcp", "https://mcp.test:443/mcp", "https://mcp.test/mcp?team=1"])
    func aSignInIsFoundUnderAnySpellingOfTheURL(_ url: String) async throws {
        let service = service()
        let server = Self.server(url: url)
        try service.add(server, token: nil, clientSecret: nil)
        try allow(server)
        #expect(try await signIn(server, with: service) == .signedIn)

        #expect(await credentials.signIn(server)?.value == "at-1")
        let authorization = try #require(service.remoteServers().first?.authorization)
        #expect(try await authorization.headers(for: server.url, method: "POST") == ["Authorization": "Bearer at-1"])
        #expect(await service.status(of: server) == .ready)

        try await service.remove(server)
        #expect(try await credentials.tokens.load(for: URL(string: "https://mcp.test/mcp")!) == nil, "Remove deletes the tokens")
        #expect(try await authorization.headers(for: server.url, method: "POST") == [:])
    }

    /// The SDK signs in only over https or to this device; a Tailscale address over http needs a token.
    @Test func plainHTTPToAnotherDeviceCantSignIn() async throws {
        let server = Self.server("tailnet", url: "http://100.64.0.1:8080/mcp")
        #expect(DeviceMcpCredentials.resource(of: server.url) == nil)
        #expect(DeviceMcpCredentials.resource(of: URL(string: "http://127.0.0.1:8080/mcp")!) != nil)
        await #expect(throws: DeviceMcpSignIn.Failure.self) {
            _ = try await signIn(server)
        }
    }

    @Test func aRefusedTokenIsRefreshedOnceForTheSession() async throws {
        let server = Self.server()
        _ = try await signIn(server)
        FakeOAuth.state.mutate { $0.revoked.insert("at-1") }

        let authorization = DeviceMcpSessionAuthorization(server: server, credentials: credentials, session: FakeOAuth.session())
        #expect(try await authorization.headers(for: server.url, method: "POST") == ["Authorization": "Bearer at-1"])
        let renewed = await authorization.recover(
            status: 401,
            headers: ["WWW-Authenticate": #"Bearer error="invalid_token", resource_metadata="https://mcp.test/.well-known/oauth-protected-resource/mcp""#],
            url: server.url,
            sentAuthorization: "Bearer at-1"
        )
        #expect(renewed)
        #expect(try await authorization.headers(for: server.url, method: "POST") == ["Authorization": "Bearer at-2"])
        let refresh = try #require(FakeOAuth.state.value.tokenRequests.last)
        #expect(refresh["grant_type"] == "refresh_token" && refresh["refresh_token"] == "rt-1" && refresh["client_id"] == "client-1")
        #expect(FakeOAuth.state.value.registrations == 1, "a session never registers again")
    }

    /// A sign-in that finishes after Remove can't leave a token behind for a server added later at that URL.
    @Test func aSignInFinishingAfterRemoveStoresNothing() async throws {
        let server = Self.server()
        let authorization = DeviceMcpSessionAuthorization(server: server, credentials: credentials, session: FakeOAuth.session())
        try await authorization.forget()
        await #expect(throws: DeviceMcpSignIn.Failure.self) {
            try await authorization.commit(OAuthAccessToken(value: "late", tokenType: "Bearer"))
        }
        #expect(await credentials.signIn(server) == nil)
    }

    @Test func aServerThatAnswersBareNeedsNoSignIn() async throws {
        let server = Self.server("open", url: "https://open.test/mcp")
        let outcome = try await signIn(server)
        #expect(outcome == .noSignInNeeded)
        #expect(FakeOAuth.state.value.registrations == 0)
    }

    /// A refresh still saving when the owner signs out can't bring the token back: Sign Out waits for it, then clears.
    @Test func signOutWinsOverARefreshInFlight() async throws {
        let tokens = HeldTokens()
        let credentials = DeviceMcpCredentials(tokens: tokens, secrets: secrets)
        let service = DeviceMcpService(
            store: DeviceMcpServerStore(directory: directory),
            credentials: credentials,
            approvals: ApprovalQueue(),
            consent: consent,
            environment: .init(isEnabled: { true }, isActive: { true }, machine: "This iPhone"),
            session: FakeOAuth.session()
        )
        let server = Self.server()
        try service.add(server, token: nil, clientSecret: nil)
        try allow(server)
        #expect(try await service.signIn(server, browser: FakeBrowser(), callbackLocalOnly: false) == .signedIn)
        let authorization = try #require(service.remoteServers().first?.authorization as? DeviceMcpSessionAuthorization)
        #expect(try await authorization.headers(for: server.url, method: "POST") == ["Authorization": "Bearer at-1"])

        // The session's refresh reaches the Keychain and is held there while the owner signs out.
        FakeOAuth.state.mutate { $0.revoked.insert("at-1") }
        tokens.holdNextSave()
        let challenge = ["WWW-Authenticate": #"Bearer error="invalid_token", resource_metadata="https://mcp.test/.well-known/oauth-protected-resource/mcp""#]
        let refresh = Task { await authorization.recover(status: 401, headers: challenge, url: server.url, sentAuthorization: "Bearer at-1") }
        await tokens.saveHeld()
        let before = await authorization.generation
        let signOut = Task { try await service.signOut(server) }
        while await authorization.generation == before { await Task.yield() }
        tokens.release()
        _ = await refresh.value
        try await signOut.value
        #expect(await credentials.signIn(server) == nil, "the refreshed token was cleared after it was saved")
        #expect(try await authorization.headers(for: server.url, method: "POST") == [:])
    }
}

// MARK: - Fakes

/// Token storage that can hold its next save until the test releases it, as a slow Keychain write would.
final class HeldTokens: OAuthTokenStorage, @unchecked Sendable {
    private let base = InMemoryOAuthTokenStorage()
    private let lock = NSLock()
    private var holding = false
    private var held: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func holdNextSave() {
        lock.withLock { holding = true }
    }

    /// Returns once a save is held.
    func saveHeld() async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock {
                if held != nil { return true }
                waiter = continuation
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func release() {
        let continuation = lock.withLock {
            defer { held = nil }
            return held
        }
        continuation?.resume()
    }

    func load(for resource: URL) async throws -> OAuthAccessToken? {
        try await base.load(for: resource)
    }

    func save(_ token: OAuthAccessToken, for resource: URL) async throws {
        let hold = lock.withLock {
            defer { holding = false }
            return holding
        }
        if hold {
            await withCheckedContinuation { continuation in
                let waiting = lock.withLock {
                    held = continuation
                    defer { waiter = nil }
                    return waiter
                }
                waiting?.resume()
            }
        }
        try await base.save(token, for: resource)
    }

    func clear(for resource: URL) async throws {
        try await base.clear(for: resource)
    }
}

final class MemorySecrets: DeviceMcpSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: String] = [:]
    /// Deleting an account with this prefix fails, as a Keychain error would.
    let refusing = Locked<String?>(nil)

    struct Refused: Error {}

    func read(_ account: String) throws -> String? { lock.withLock { items[account] } }
    func write(_ value: String?, account: String) throws {
        if value == nil, let prefix = refusing.value, account.hasPrefix(prefix) { throw Refused() }
        lock.withLock { items[account] = value }
    }
}

/// The person in the sign-in page: reads the authorization request, has the fake server issue a code for its PKCE
/// challenge, and follows the redirect to the loopback port, with the `state` and `iss` a test may tamper with.
@MainActor
final class FakeBrowser: DeviceMcpBrowser {
    enum Tamper: Sendable { case none, state, issuer }

    let tamper: Tamper
    private(set) var closed = false

    init(tamper: Tamper = .none) {
        self.tamper = tamper
    }

    func open(_ url: URL, closed: @escaping @Sendable () -> Void) {
        let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        FakeOAuth.state.mutate { $0.challenge = query["code_challenge"] }
        var redirect = URLComponents(string: query["redirect_uri"] ?? "")!
        redirect.queryItems = [
            URLQueryItem(name: "code", value: "code-1"),
            URLQueryItem(name: "state", value: tamper == .state ? "forged" : query["state"]),
            URLQueryItem(name: "iss", value: tamper == .issuer ? "https://evil.test" : FakeOAuth.issuer),
        ]
        let target = redirect.url!
        Task.detached { _ = try? await URLSession.shared.data(from: target) }
    }

    func close() {
        closed = true
    }
}

/// An MCP server (`https://mcp.test/mcp`, bearer-protected; `https://open.test/mcp`, open) and its authorization
/// server (`https://auth.test`), answered in process through `URLProtocol`; `gone.test` is a host that isn't found.
final class FakeOAuth: URLProtocol, @unchecked Sendable {
    struct Log {
        var hosts: Set<String> = []
        var paths: [String] = []
        var registration: [String: Any]?
        var registrations = 0
        var tokenRequests: [[String: String]] = []
        var challenge: String?
        var verifiedPKCE = false
        var revoked: Set<String> = []
        var issued = 0
    }

    static let issuer = "https://auth.test"
    static let state = Locked(Log())

    static func reset() {
        state.mutate { $0 = Log() }
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeOAuth.self]
        return URLSession(configuration: configuration)
    }

    /// Every request of its session: a host it doesn't serve gets a 404.
    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        Self.state.mutate {
            $0.paths.append(url.path)
            $0.hosts.insert((url.host ?? "").lowercased())
        }
        if url.host == "gone.test" {
            return client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost)) ?? ()
        }
        let (status, headers, payload) = Self.answer(url, request, body)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private static let json = ["Content-Type": "application/json"]
    private static let initialized = #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{},"serverInfo":{"name":"fake","version":"1"}}}"#

    private static func answer(_ url: URL, _ request: URLRequest, _ body: Data) -> (Int, [String: String], String) {
        switch ((url.host ?? "").lowercased(), url.path) {
        case ("open.test", "/mcp"):
            return (200, json, initialized)
        case ("mcp.test", "/mcp"):
            let sent = request.value(forHTTPHeaderField: "Authorization") ?? ""
            let accepted = sent.hasPrefix("Bearer at-") && !state.value.revoked.contains(String(sent.dropFirst(7)))
            guard accepted else {
                return (401, ["WWW-Authenticate": #"Bearer resource_metadata="https://mcp.test/.well-known/oauth-protected-resource/mcp""#], "")
            }
            return (200, json, initialized)
        case ("mcp.test", let path) where path.hasPrefix("/.well-known/oauth-protected-resource"):
            return (200, json, #"{"resource":"https://mcp.test/mcp","authorization_servers":["https://auth.test"]}"#)
        case ("auth.test", "/.well-known/oauth-authorization-server"):
            return (200, json, """
            {"issuer":"https://auth.test","authorization_endpoint":"https://auth.test/authorize","token_endpoint":"https://auth.test/token",
             "registration_endpoint":"https://auth.test/register","response_types_supported":["code"],
             "grant_types_supported":["authorization_code","refresh_token"],"code_challenge_methods_supported":["S256"],
             "token_endpoint_auth_methods_supported":["none"],"authorization_response_iss_parameter_supported":true}
            """)
        case ("auth.test", "/register"):
            let registration = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            state.mutate {
                $0.registration = registration
                $0.registrations += 1
            }
            let redirects = (try? JSONSerialization.data(withJSONObject: registration["redirect_uris"] ?? [])).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            return (201, json, #"{"client_id":"client-1","token_endpoint_auth_method":"none","redirect_uris":\#(redirects),"grant_types":["authorization_code","refresh_token"],"response_types":["code"]}"#)
        case ("auth.test", "/token"):
            var form: [String: String] = [:]
            for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
                if parts.count == 2 { form[parts[0]] = parts[1] }
            }
            return state.mutateReturning { log in
                log.tokenRequests.append(form)
                if form["grant_type"] == "authorization_code" {
                    let verifier = form["code_verifier"] ?? ""
                    let digest = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
                        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
                    log.verifiedPKCE = digest == log.challenge
                    guard form["code"] == "code-1", log.verifiedPKCE else { return (400, json, #"{"error":"invalid_grant"}"#) }
                } else if form["refresh_token"] != "rt-\(log.issued)" {
                    return (400, json, #"{"error":"invalid_grant"}"#)
                }
                log.issued += 1
                return (200, json, #"{"access_token":"at-\#(log.issued)","refresh_token":"rt-\#(log.issued)","token_type":"Bearer","expires_in":3600}"#)
            }
        default:
            return (404, [:], "")
        }
    }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
    func mutateReturning<Result>(_ body: (inout Value) -> Result) -> Result { lock.withLock { body(&stored) } }
}
