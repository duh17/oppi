import AuthenticationServices
import CryptoKit
import Foundation
import Synchronization
import Testing
import UIKit
@testable import Oppi

/// Model Providers and its two sheets, on the list kit: the rows each page
/// draws, what it loads when it appears, and what a host switch does to them.
@Suite("Model providers page")
@MainActor
struct ModelProvidersPageTests {
    private let serverId = "providers-server"

    private func provider(
        _ id: String,
        name: String,
        authenticated: Bool,
        apiKey: Bool = true,
        oauth: Bool = false,
        destination: ModelDestination? = nil
    ) -> ProviderAuthProviderStatus {
        ProviderAuthProviderStatus(
            id: id,
            name: name,
            supportsApiKey: apiKey,
            oauth: oauth ? ProviderAuthOAuthCapabilities(
                flowType: .oauth, supportsServerBrowserLaunch: true, supportsPhoneBrowserLaunch: true,
                supportsManualCodeInput: false, mayPromptForInput: false
            ) : nil,
            authenticated: authenticated,
            credentialType: authenticated ? .apiKey : nil,
            expiresAt: nil,
            maskedKey: authenticated ? "sk-…abcd" : nil,
            destination: destination
        )
    }

    private func makeRoot(credentialVault: Bool = true) async throws -> AppRootEnvironment {
        try await makeTestAppRoot(
            readyServerId: serverId,
            apiClient: makeTestURLProtocolClient(host: "ready-server.test"),
            serverInfo: makeTestServerInfo(credentialVault: credentialVault)
        )
    }

    /// Answers each host's provider routes, over the app's own refreshes; a route this test
    /// did not plan fails it, through the scope `useAnswers` returns.
    private static func useAnswers(_ hosts: [String: ProviderHostAnswers]) -> TestURLProtocol.RouteScope {
        TestURLProtocol.routeScope(mockPageRoutes { request in
            try hosts[request.url?.host ?? ""]?.answer(for: request)
        })
    }

    @Test("a host switch drops the old server's providers and shows the new one's")
    func hostSwitchReloadsTheNewServer() async throws {
        let routes = Self.useAnswers([
            "first-providers.test": ProviderHostAnswers(providers: [provider("claude", name: "Claude", authenticated: true)]),
            "second-providers.test": ProviderHostAnswers(providers: [provider("gemini", name: "Gemini", authenticated: true)]),
        ])
        defer { routes.end() }
        let root = try await makeTestAppRoot(readyServers: [
            TestReadyServer(
                id: "providers-first", name: "First", host: "first-providers.test",
                client: makeTestURLProtocolClient(host: "first-providers.test")
            ),
            TestReadyServer(
                id: "providers-second", name: "Second", host: "second-providers.test",
                client: makeTestURLProtocolClient(host: "second-providers.test")
            ),
        ])
        let coordinator = root.coordinator
        let servers = coordinator.serverStore.servers
        let first = try #require(servers.first)
        let second = try #require(servers.dropFirst().first)

        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: first.id), root: root)
        let window = try show(page)
        defer { hide(window) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.provider("claude"))
        }, "the first server's providers load on appearance")

        // The host switcher makes another server active while the page is showing.
        #expect(coordinator.restoreActiveServer(second.id))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.provider("gemini")) && !page.shownItems.contains(.provider("claude"))
        }, "the page follows the switch and loads the new server instead of keeping the old rows")
    }

    @Test("a request that ends as a cancel keeps the providers and reports no failure")
    func cancelledRequestKeepsProviders() async throws {
        let answers = ProviderHostAnswers(providers: [provider("claude", name: "Claude", authenticated: true)])
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }
        let root = try await makeRoot()
        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
        let window = try show(page)
        defer { hide(window) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.provider("claude"))
        })

        // The next load's request ends as a cancel — a superseded request, a
        // URLSession cancel. The rows this server already showed stay, and
        // nothing is reported as failed.
        let before = answers.statusRequests
        answers.cancelNextStatusRequest()
        page.setNeedsLoad()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            answers.statusRequests == before + 1
        }, "the next load asked the server")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            page.shownItems.contains(.provider("claude")) && !page.sections().contains { $0.id == .error }
        }, "a cancelled request keeps its providers and is not a failure")
        #expect(!page.isLoading, "the page is not left spinning")
    }

    @Test("a reload that cannot read usage keeps the usage it already showed")
    func failedUsageReloadKeepsTheUsage() async throws {
        let usageReadAt = 1_700_000_000_000
        let answers = ProviderHostAnswers(
            providers: [provider("claude", name: "Claude", authenticated: true)],
            quotas: ProviderQuotasInfo(
                providers: [ProviderQuota(
                    providerId: "claude", displayName: "Claude", authenticated: true, planType: "max",
                    windows: [], credits: nil, prepaidBalanceCents: nil, fetchedAt: usageReadAt, error: nil
                )],
                fetchedAt: usageReadAt
            )
        )
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }
        let root = try await makeRoot()
        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
        let window = try show(page)
        defer { hide(window) }

        func usageFooter() -> String? {
            page.sections().first { $0.id == .connected }?.footer
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            usageFooter()?.hasPrefix("Usage as of") == true
        }, "the page shows the usage it read")
        let shownFooter = try #require(usageFooter())

        // The next load cannot read the usage. Its providers are new; the usage
        // on screen stays, and its footer still says when it was read.
        let before = answers.statusRequests
        answers.failQuotas = true
        page.setNeedsLoad()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { answers.statusRequests > before })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            usageFooter() == shownFooter && page.shownItems.contains(.provider("claude"))
        }, "a failed usage read keeps the usage the page showed")
    }

    @Test("the providers show and the load ends while the usage read is still out")
    func providersDoNotWaitForUsage() async throws {
        let usageReadAt = 1_700_000_000_000
        let answers = ProviderHostAnswers(
            providers: [provider("claude", name: "Claude", authenticated: true)],
            quotas: ProviderQuotasInfo(
                providers: [ProviderQuota(
                    providerId: "claude", displayName: "Claude", authenticated: true, planType: "max",
                    windows: [], credits: nil, prepaidBalanceCents: nil, fetchedAt: usageReadAt, error: nil
                )],
                fetchedAt: usageReadAt
            )
        )
        answers.holdQuotas()
        defer { answers.releaseQuotas() }
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }
        let root = try await makeRoot()
        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
        let window = try show(page)
        defer { hide(window) }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.provider("claude")) && !page.isLoading
        }, "the providers are shown and the load is over before the usage answers")
        #expect(page.sections().first { $0.id == .connected }?.footer == nil, "no usage is shown yet")

        answers.releaseQuotas()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.sections().first { $0.id == .connected }?.footer?.hasPrefix("Usage as of") == true
        }, "the usage fills in when it lands")
    }

    @Test("every connected provider says what it knows of its usage, dated by its oldest reading")
    func everyConnectedProviderHasAUsageLine() async throws {
        let oldest = 1_700_000_000_000
        let newest = oldest + 45_000
        func quota(_ id: String, authenticated: Bool = true, windows: [ProviderQuota.Window] = [], at fetchedAt: Int)
            -> ProviderQuota {
            ProviderQuota(
                providerId: id, displayName: id, authenticated: authenticated, planType: nil,
                windows: windows, credits: nil, prepaidBalanceCents: nil, fetchedAt: fetchedAt, error: nil
            )
        }
        let weekly = ProviderQuota.Window(
            key: "weekly", shortLabel: "7d", title: "Weekly", usedPercent: 20, remainingPercent: 80,
            limitWindowSeconds: 604_800, resetAt: nil, includeWeekdayInReset: true
        )
        let answers = ProviderHostAnswers(
            providers: [
                provider("claude", name: "Claude", authenticated: true),
                provider("codex", name: "Codex", authenticated: true),
                provider("gemini", name: "Gemini", authenticated: true),
                provider("xai", name: "xAI", authenticated: true),
            ],
            quotas: ProviderQuotasInfo(
                providers: [
                    quota("claude", at: oldest),
                    quota("codex", windows: [weekly], at: newest),
                    quota("xai", authenticated: false, at: newest),
                ],
                fetchedAt: newest
            )
        )
        answers.holdQuotas()
        defer { answers.releaseQuotas() }
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }
        let root = try await makeRoot()
        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
        let window = try show(page)
        defer { hide(window) }

        func usageLine(_ id: String) -> String? {
            page.view.layoutIfNeeded()
            guard let row = Self.view(withIdentifier: "provider.quota.\(id).status", in: page.view), !row.isHidden
            else { return nil }
            return row.accessibilityLabel
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            usageLine("claude") == "Claude usage: Loading usage…"
        }, "a connected provider says its usage is loading before the reply lands")

        answers.releaseQuotas()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            usageLine("gemini") == "Gemini usage: Usage not reported by this provider"
        }, "a provider missing from the reply says so instead of hiding its usage")
        #expect(usageLine("claude") == "Claude usage: No usage windows reported")
        #expect(usageLine("xai") == "xAI usage: Usage needs a subscription sign-in")
        #expect(usageLine("codex") == nil, "a provider with windows needs no status line")

        let footer = page.sections().first { $0.id == .connected }?.footer
        let oldestDate = Date(timeIntervalSince1970: TimeInterval(oldest) / 1000)
        #expect(footer == "Usage as of \(oldestDate.formatted(date: .abbreviated, time: .shortened)).",
                "the footer dates the oldest reading on screen, not the reply")
    }

    @Test("provider rows say where text goes only when the name does not already say it")
    func providerRowsRenderDestinationSubtitles() async throws {
        let answers = ProviderHostAnswers(
            providers: [
                provider(
                    "anthropic",
                    name: "Anthropic",
                    authenticated: true,
                    destination: ModelDestination(kind: .cloud, name: "Anthropic")
                ),
                provider(
                    "openrouter",
                    name: "OpenRouter",
                    authenticated: true,
                    destination: ModelDestination(
                        kind: .cloud,
                        name: "OpenRouter",
                        forwardsTo: .modelHost
                    )
                ),
                provider(
                    "gateway",
                    name: "Work Gateway",
                    authenticated: true,
                    destination: ModelDestination(kind: .cloud, name: "Acme AI")
                ),
                provider(
                    "omlx",
                    name: "oMLX",
                    authenticated: true,
                    destination: ModelDestination(kind: .host, name: "Ignored Server Name")
                ),
                provider(
                    "legacy",
                    name: "Legacy",
                    authenticated: true,
                    destination: nil
                ),
            ]
        )
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }
        let root = try await makeRoot()
        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
        let window = try show(page)
        defer { hide(window) }

        func destinationLabelText(_ id: String) -> String? {
            page.view.layoutIfNeeded()
            guard let label = Self.view(withIdentifier: "server.modelProviders.\(id).destination", in: page.view) as? UILabel,
                  !label.isHidden else { return nil }
            return label.text
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            destinationLabelText("openrouter") == "Cloud service · forwards to the model's provider"
                && destinationLabelText("gateway") == "Cloud service: Acme AI"
                && destinationLabelText("omlx") == "Test"
        }, "provider rows should display structured destination labels")
        #expect(destinationLabelText("anthropic") == nil, "a cloud service named as its provider says nothing new")
        #expect(destinationLabelText("legacy") == nil, "a provider without destination hides its subtitle")

        // An empty /server/provider-quotas payload (as This iPhone answers) renders the neutral
        // "Usage not reported by this provider" line, never the failed-load warning.
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            return Self.view(withIdentifier: "provider.quota.anthropic.status", in: page.view)?.accessibilityLabel
                == "Anthropic usage: Usage not reported by this provider"
        })

        if let shotDir = ProcessInfo.processInfo.environment["OPPI_REVIEW_SHOT_DIR"], !shotDir.isEmpty {
            _ = await waitForMainActorCondition(timeout: .seconds(5)) { !page.isLoading }
            try await Task.sleep(for: .milliseconds(400))
            let palette = root.themeStore.activeThemeID.palette
            window.overrideUserInterfaceStyle = .dark
            window.backgroundColor = palette.ui.bg
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            window.setNeedsLayout()
            window.layoutIfNeeded()
            page.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 3
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(bounds: window.bounds, format: format)
            let image = renderer.image { ctx in
                palette.ui.bg.setFill()
                ctx.fill(window.bounds)
                window.layer.render(in: ctx.cgContext)
            }
            let dirURL = URL(fileURLWithPath: shotDir, isDirectory: true)
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            if let png = image.pngData() {
                try png.write(to: dirURL.appendingPathComponent("providers-openrouter.png"))
            }
        }
    }

    @Test("Model Providers asks for endpoint status, and reloads with it while one is checking")
    func pageAsksForEndpointStatus() async throws {
        let answers = ProviderHostAnswers(
            providers: [ProviderAuthProviderStatus(
                id: "lab", name: "Lab", supportsApiKey: true, oauth: nil, authenticated: true,
                credentialType: nil, expiresAt: nil, maskedKey: nil,
                configuredAuth: ProviderConfiguredAuth(source: "models_json", label: nil),
                endpointStatus: ProviderEndpointStatus(
                    state: "checking", modelCount: nil, unlistedModelIds: nil, httpStatus: nil, checkedAt: nil
                )
            )]
        )
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }
        let root = try await makeRoot()
        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
        let window = try show(page)
        defer { hide(window) }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            return (Self.view(withIdentifier: "server.modelProviders.lab.credential", in: page.view) as? UILabel)?
                .text == "Configured in models.json · Checking endpoint…"
        })
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { answers.statusRequests >= 2 },
                "a checking endpoint brings one reload for its result")
        #expect(answers.statusQueries.allSatisfy { $0 == "endpoints=1" }, "\(answers.statusQueries)")
    }

    @Test("a configured key names its source, and only an environment variable reads as Key from")
    func configuredKeySummary() {
        func summary(_ source: String, _ label: String? = nil) -> String {
            ProviderConfiguredAuth(source: source, label: label).summary
        }
        #expect(summary("models_json") == "Configured in models.json")
        #expect(summary("models_json_command") == "Key command in models.json")
        #expect(summary("environment", "OMLX_API_KEY") == "Key from OMLX_API_KEY")
        #expect(summary("environment", "AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY")
            == "Key from AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY")
        #expect(summary("environment", "ECS task role") == "Configured · ECS task role")
        #expect(summary("environment", "gcloud application default credentials")
            == "Configured · gcloud application default credentials")
        #expect(summary("environment") == "Key from the server environment")
        #expect(summary("extension") == "Configured by its extension")
        #expect(summary("future", "Something") == "Configured · Something")
    }

    @Test("a usage line tells a failure from guidance and loading")
    func usageLineKinds() {
        func quota(error: String? = nil, note: String? = nil, loading: Bool? = nil) -> ProviderQuota {
            ProviderQuota(
                providerId: "openai", displayName: "OpenAI", authenticated: true, planType: nil,
                windows: [], credits: nil, prepaidBalanceCents: nil, fetchedAt: 0,
                error: error, note: note, loading: loading
            )
        }
        #expect(ProviderUsage.reported(quota(error: "upstream 500")).statusLine == .warning("upstream 500"))
        #expect(ProviderUsage.reported(quota(note: "Check ChatGPT settings.")).statusLine == .note("Check ChatGPT settings."))
        #expect(ProviderUsage.reported(quota(loading: true)).statusLine == .loading("Loading usage…"))
        #expect(ProviderUsage.unavailable.statusLine == .warning("Couldn't load usage. Pull to refresh."))
    }

    @Test("the API key sheet saves the trimmed key and refuses to be swiped away with one typed")
    func apiKeySheetSavesTheTrimmedKey() async throws {
        let routes = Self.useAnswers(["ready-server.test": ProviderHostAnswers(providers: [])])
        defer { routes.end() }
        let root = try await makeRoot()
        var saved: String?
        let sheet = ProviderAPIKeyViewController(
            provider: provider("claude", name: "Claude", authenticated: true), root: root
        ) { saved = $0 }
        let window = try show(sheet)
        defer { hide(window) }
        sheet.updateProperties()

        var found: UITextField?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            sheet.view.layoutIfNeeded()
            found = Self.textField(withIdentifier: "server.modelProviders.apiKey.field", in: sheet.view)
            return found != nil
        }, "the field row appears with the page")
        let field = try #require(found)
        #expect(field.isSecureTextEntry)
        #expect(field.textContentType == .password, "Passwords and password-manager AutoFill must be offered")
        field.text = "  sk-live-key  "
        field.sendActions(for: .editingChanged)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            sheet.navigationItem.rightBarButtonItem?.isEnabled == true
        }, "a key typed is Save's to take")
        #expect(sheet.isModalInPresentation, "a draft must not be swiped away by accident")

        let save = try #require(sheet.navigationItem.rightBarButtonItem)
        try #require(save.primaryAction).performWithSender(save, target: nil)
        #expect(saved == "sk-live-key")
    }

    @Test("OAuth sign-in uses non-ephemeral ASWebAuthenticationSession for callback URLs and keeps Safari for copy-code flows")
    func signInSheetUsesNonEphemeralWebAuthSessionForCallbacksAndSafariForCopyCode() async throws {
        actor RecordingAuthClient: ProviderAuthFlowClient {
            private(set) var submittedManualCodes: [String] = []
            func getProviderAuthFlow(flowId: String) async throws -> ProviderAuthFlowSnapshot {
                throw APIError.invalidResponse
            }
            func submitProviderAuthPromptResponse(flowId: String, value: String) async throws -> ProviderAuthFlowSnapshot {
                throw APIError.invalidResponse
            }
            func submitProviderAuthManualCode(flowId: String, input: String) async throws -> ProviderAuthFlowSnapshot {
                submittedManualCodes.append(input)
                return ProviderAuthFlowSnapshot(
                    flowId: flowId,
                    providerId: "anthropic",
                    flowType: .oauth,
                    launchMode: .phoneBrowser,
                    status: .completed,
                    auth: nil,
                    prompt: nil,
                    lastProgress: nil,
                    error: nil,
                    createdAt: 0,
                    updatedAt: 2,
                    expiresAt: 600_000
                )
            }
            func cancelProviderAuthFlow(flowId: String, reason: String?) async throws -> ProviderAuthFlowSnapshot {
                throw APIError.invalidResponse
            }
        }

        let routes = Self.useAnswers(["ready-server.test": ProviderHostAnswers(providers: [])])
        defer { routes.end() }
        let root = try await makeRoot()

        func openRowControl(in sheet: ProviderSignInViewController) async throws -> UIControl {
            sheet.updateProperties()
            var found: UIControl?
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                sheet.view.layoutIfNeeded()
                found = Self.view(withIdentifier: "server.modelProviders.signIn.open", in: sheet.view) as? UIControl
                return found != nil
            })
            return try #require(found)
        }

        // 1. Custom-scheme callback OAuth flow starts a non-ephemeral ASWebAuthenticationSession
        //    and submits the returned callback URL automatically.
        let customClient = RecordingAuthClient()
        let customAuthURL = "https://provider.example/oauth/authorize?redirect_uri=oppi-auth%3A%2F%2Fcallback"
        let customAttempt = ProviderAuthFlowAttempt(
            flow: ProviderAuthFlowSnapshot(
                flowId: "pa_custom",
                providerId: "anthropic",
                flowType: .oauth,
                launchMode: .phoneBrowser,
                status: .awaitingManualCode,
                auth: ProviderAuthFlowSnapshot.AuthInfo(url: customAuthURL, instructions: nil),
                prompt: nil,
                lastProgress: nil,
                error: nil,
                createdAt: 0,
                updatedAt: 1,
                expiresAt: 600_000
            ),
            client: customClient,
            serverId: serverId,
            serverName: "Studio",
            providerName: "Anthropic"
        )
        let customSheet = ProviderSignInViewController(
            attempt: customAttempt,
            root: root,
            visibleServerId: { self.serverId },
            onDone: {},
            onCancel: {}
        )
        var capturedWebAuth: (url: URL, scheme: String, prefersEphemeral: Bool)?
        var externalOpenedURLs: [URL] = []
        customSheet._openExternalBrowserForTesting = { externalOpenedURLs.append($0) }
        customSheet._startWebAuthSessionForTesting = { url, scheme, prefersEphemeral, completion in
            capturedWebAuth = (url, scheme, prefersEphemeral)
            completion(URL(string: "oppi-auth://callback?code=cb-123&state=s1"), nil)
            return true
        }
        let customWindow = try show(customSheet)
        defer { hide(customWindow) }
        let customControl = try await openRowControl(in: customSheet)
        customControl.sendActions(for: .touchUpInside)
        #expect(capturedWebAuth?.url.absoluteString == customAuthURL)
        #expect(capturedWebAuth?.scheme == "oppi-auth")
        #expect(capturedWebAuth?.prefersEphemeral == false)
        #expect(externalOpenedURLs.isEmpty)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            customAttempt.flow.status == .completed
        })
        #expect(await customClient.submittedManualCodes == ["oppi-auth://callback?code=cb-123&state=s1"])

        // 2. Loopback callback OAuth flow always keeps Safari (externalBrowser), never ASWebAuthenticationSession.
        let loopbackURL = "https://claude.ai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A53692%2Fcallback"
        let loopbackAttempt = ProviderAuthFlowAttempt(
            flow: ProviderAuthFlowSnapshot(
                flowId: "pa_loopback",
                providerId: "anthropic",
                flowType: .oauth,
                launchMode: .phoneBrowser,
                status: .awaitingManualCode,
                auth: ProviderAuthFlowSnapshot.AuthInfo(
                    url: loopbackURL,
                    instructions: nil
                ),
                prompt: nil,
                lastProgress: nil,
                error: nil,
                createdAt: 0,
                updatedAt: 1,
                expiresAt: 600_000
            ),
            client: customClient,
            serverId: serverId,
            serverName: "Studio",
            providerName: "Anthropic"
        )
        let loopbackSheet = ProviderSignInViewController(
            attempt: loopbackAttempt,
            root: root,
            visibleServerId: { self.serverId },
            onDone: {},
            onCancel: {}
        )
        var loopbackUsedWebAuth = false
        loopbackSheet._openExternalBrowserForTesting = { externalOpenedURLs.append($0) }
        loopbackSheet._startWebAuthSessionForTesting = { _, _, _, _ in
            loopbackUsedWebAuth = true
            return true
        }
        let loopbackWindow = try show(loopbackSheet)
        defer { hide(loopbackWindow) }
        let loopbackControl = try await openRowControl(in: loopbackSheet)
        loopbackControl.sendActions(for: .touchUpInside)
        #expect(!loopbackUsedWebAuth)
        #expect(externalOpenedURLs.map(\.absoluteString) == [loopbackURL])
        externalOpenedURLs.removeAll()

        // 3. Copy-code flow keeps Safari (does NOT start ASWebAuthenticationSession).
        let copyCodeURL = "https://claude.ai/oauth/authorize?redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback"
        let copyAttempt = ProviderAuthFlowAttempt(
            flow: ProviderAuthFlowSnapshot(
                flowId: "pa_copy",
                providerId: "anthropic",
                flowType: .oauth,
                launchMode: .phoneBrowser,
                status: .awaitingManualCode,
                auth: ProviderAuthFlowSnapshot.AuthInfo(url: copyCodeURL, instructions: nil),
                prompt: nil,
                lastProgress: nil,
                error: nil,
                createdAt: 0,
                updatedAt: 1,
                expiresAt: 600_000
            ),
            client: customClient,
            serverId: serverId,
            serverName: "Studio",
            providerName: "Anthropic"
        )
        let copySheet = ProviderSignInViewController(
            attempt: copyAttempt,
            root: root,
            visibleServerId: { self.serverId },
            onDone: {},
            onCancel: {}
        )
        var copyUsedWebAuth = false
        copySheet._openExternalBrowserForTesting = { externalOpenedURLs.append($0) }
        copySheet._startWebAuthSessionForTesting = { _, _, _, _ in
            copyUsedWebAuth = true
            return true
        }
        let copyWindow = try show(copySheet)
        defer { hide(copyWindow) }
        let copyControl = try await openRowControl(in: copySheet)
        copyControl.sendActions(for: .touchUpInside)
        #expect(!copyUsedWebAuth)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            externalOpenedURLs.map(\.absoluteString) == [copyCodeURL]
        })
    }

    @Test("A phone-loopback sign-in opens the sign-in browser at once, and the first-use notice waits for it to close")
    func loopbackSignInOpensAtOnceAndNoticeWaitsForTheBrowserToClose() async throws {
        actor CompletingClient: ProviderAuthFlowClient {
            let providerId: String
            var completed = false
            init(providerId: String) { self.providerId = providerId }
            func complete() { completed = true }
            func getProviderAuthFlow(flowId: String) async throws -> ProviderAuthFlowSnapshot {
                ProviderAuthFlowSnapshot(
                    flowId: flowId, providerId: providerId, flowType: .oauth, launchMode: .phoneBrowser,
                    status: completed ? .completed : .awaitingManualCode,
                    auth: nil, prompt: nil, lastProgress: nil, error: nil,
                    createdAt: 0, updatedAt: completed ? 2 : 1, expiresAt: 600_000
                )
            }
            func submitProviderAuthPromptResponse(flowId: String, value: String) async throws -> ProviderAuthFlowSnapshot {
                throw APIError.invalidResponse
            }
            func submitProviderAuthManualCode(flowId: String, input: String) async throws -> ProviderAuthFlowSnapshot {
                throw APIError.invalidResponse
            }
            func cancelProviderAuthFlow(flowId: String, reason: String?) async throws -> ProviderAuthFlowSnapshot {
                throw APIError.invalidResponse
            }
        }

        let routes = Self.useAnswers(["ready-server.test": ProviderHostAnswers(providers: [])])
        defer { routes.end() }
        let root = try await makeRoot()
        let providerId = "notice-test-\(UUID().uuidString)"
        defer { ProviderSignInNotice.forgetForPreview(providerId: providerId) }
        let client = CompletingClient(providerId: providerId)
        let attempt = ProviderAuthFlowAttempt(
            flow: ProviderAuthFlowSnapshot(
                flowId: "pa_notice", providerId: providerId, flowType: .oauth, launchMode: .phoneBrowser,
                status: .awaitingManualCode,
                auth: ProviderAuthFlowSnapshot.AuthInfo(
                    url: "https://auth.example/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback",
                    instructions: nil
                ),
                prompt: nil, lastProgress: nil, error: nil, createdAt: 0, updatedAt: 1, expiresAt: 600_000
            ),
            client: client,
            serverId: serverId,
            serverName: "This iPhone",
            providerName: "Plan Provider",
            oauth: ProviderAuthOAuthCapabilities(
                flowType: .oauth,
                supportsServerBrowserLaunch: false,
                supportsPhoneBrowserLaunch: true,
                supportsManualCodeInput: true,
                mayPromptForInput: true,
                phoneLoopbackCallback: true,
                presentation: ProviderSignInPresentation(
                    actionTitle: "Continue with Plan",
                    planLabel: "Using plan",
                    notice: .init(title: "You're using your plan", message: "Requests count toward your plan's limits."),
                    manageUsageUrl: "https://plan.example/usage",
                    usageLimitErrorCodes: nil
                )
            ),
            sleep: { _ in try await Task.sleep(for: .milliseconds(20)) }
        )
        let sheet = ProviderSignInViewController(
            attempt: attempt,
            root: root,
            visibleServerId: { self.serverId },
            onDone: {},
            onCancel: {}
        )
        // The sign-in browser stands in as a screen over the sheet that closes, animated, when cancelled.
        let browser = UIViewController()
        var schemes: [String] = []
        sheet._startWebAuthSessionForTesting = { [weak sheet] _, scheme, _, _ in
            schemes.append(scheme)
            sheet?.navigationController?.present(browser, animated: false)
            return true
        }
        sheet._onCancelWebAuthSessionForTesting = { browser.dismiss(animated: true) }
        sheet._openExternalBrowserForTesting = { Issue.record("opened Safari for \($0)") }
        let window = try show(sheet)
        defer { hide(window) }
        defer { attempt.stopPolling() }

        // 1. Nothing to paste, so the sign-in browser opens without a tap.
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { schemes.count == 1 })
        #expect(schemes == [ProviderAuthFlowPresentation.loopbackSessionScheme])
        #expect(browser.presentingViewController != nil)

        // 2. The flow completes while the browser is still up: the sheet closes it, and the notice waits for that.
        await client.complete()
        attempt.startPolling()
        var notice: UIAlertController?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            notice = sheet.navigationController?.presentedViewController as? UIAlertController
            return notice != nil
        })
        #expect(browser.presentingViewController == nil)
        #expect(notice?.title == "You're using your plan")
        #expect(notice?.preferredAction?.title == "Got it")
        #expect(ProviderSignInNotice.wasShown(providerId: providerId))
        notice?.dismiss(animated: false)
    }

    @Test("ASWebAuthenticationSession validates callback scheme, handles cancel vs error fallback, ignores stale completions, and cancels on dismissal")
    func webAuthSessionValidatesCallbackSchemeHandlesErrorsStaleCompletionsAndDismissal() async throws {
        actor RecordingAuthClient: ProviderAuthFlowClient {
            var submittedManualCodes: [String] = []
            func getProviderAuthFlow(flowId: String) async throws -> ProviderAuthFlowSnapshot {
                throw APIError.invalidResponse
            }
            func submitProviderAuthPromptResponse(flowId: String, value: String) async throws -> ProviderAuthFlowSnapshot {
                throw APIError.invalidResponse
            }
            func submitProviderAuthManualCode(flowId: String, input: String) async throws -> ProviderAuthFlowSnapshot {
                submittedManualCodes.append(input)
                return ProviderAuthFlowSnapshot(
                    flowId: flowId,
                    providerId: "anthropic",
                    flowType: .oauth,
                    launchMode: .phoneBrowser,
                    status: .completed,
                    auth: nil,
                    prompt: nil,
                    lastProgress: nil,
                    error: nil,
                    createdAt: 0,
                    updatedAt: 2,
                    expiresAt: 600_000
                )
            }
            func cancelProviderAuthFlow(flowId: String, reason: String?) async throws -> ProviderAuthFlowSnapshot {
                throw APIError.invalidResponse
            }
        }

        let routes = Self.useAnswers(["ready-server.test": ProviderHostAnswers(providers: [])])
        defer { routes.end() }
        let root = try await makeRoot()

        let authURL = "https://provider.example/oauth/authorize?redirect_uri=oppi-auth%3A%2F%2Fcallback"
        let client = RecordingAuthClient()
        let attempt = ProviderAuthFlowAttempt(
            flow: ProviderAuthFlowSnapshot(
                flowId: "pa_lifecycle",
                providerId: "anthropic",
                flowType: .oauth,
                launchMode: .phoneBrowser,
                status: .awaitingManualCode,
                auth: ProviderAuthFlowSnapshot.AuthInfo(url: authURL, instructions: nil),
                prompt: nil,
                lastProgress: nil,
                error: nil,
                createdAt: 0,
                updatedAt: 1,
                expiresAt: 600_000
            ),
            client: client,
            serverId: serverId,
            serverName: "Studio",
            providerName: "Anthropic"
        )
        let sheet = ProviderSignInViewController(
            attempt: attempt,
            root: root,
            visibleServerId: { self.serverId },
            onDone: {},
            onCancel: {}
        )
        var completions: [@MainActor (URL?, (any Error)?) -> Void] = []
        var externalOpenedURLs: [URL] = []
        var cancelCount = 0
        sheet._openExternalBrowserForTesting = { externalOpenedURLs.append($0) }
        sheet._onCancelWebAuthSessionForTesting = { cancelCount += 1 }
        sheet._startWebAuthSessionForTesting = { _, _, _, completion in
            completions.append(completion)
            return true
        }

        let window = try show(sheet)
        defer { hide(window) }
        sheet.updateProperties()
        var openButton: UIControl?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            sheet.view.layoutIfNeeded()
            openButton = Self.view(withIdentifier: "server.modelProviders.signIn.open", in: sheet.view) as? UIControl
            return openButton != nil
        })
        let control = try #require(openButton)

        // 1. Mismatched callback URL scheme is ignored and never written to attempt.input.
        control.sendActions(for: .touchUpInside)
        let mismatchCompletion = try #require(completions.last)
        mismatchCompletion(URL(string: "evil-scheme://callback?code=bad"), nil)
        #expect(attempt.input.isEmpty)
        #expect(await client.submittedManualCodes.isEmpty)
        #expect(externalOpenedURLs.isEmpty)

        // 2. .canceledLogin does NOT fall back to Safari.
        control.sendActions(for: .touchUpInside)
        let cancelCompletion = try #require(completions.last)
        cancelCompletion(nil, ASWebAuthenticationSessionError(.canceledLogin))
        #expect(externalOpenedURLs.isEmpty)

        // 3. Non-cancel error falls back to Safari while attempt is unsettled.
        control.sendActions(for: .touchUpInside)
        let errorCompletion = try #require(completions.last)
        errorCompletion(nil, ASWebAuthenticationSessionError(.presentationContextInvalid))
        #expect(externalOpenedURLs.map(\.absoluteString) == [authURL])
        externalOpenedURLs.removeAll()

        // 4. Re-tapping starts session 2; stale session 1 completion is ignored without affecting session 2.
        control.sendActions(for: .touchUpInside)
        let staleCompletion = try #require(completions.last)
        let cancelsBeforeRetap = cancelCount
        control.sendActions(for: .touchUpInside)
        #expect(cancelCount == cancelsBeforeRetap + 1)
        let activeCompletion = try #require(completions.last)

        staleCompletion(nil, ASWebAuthenticationSessionError(.presentationContextInvalid))
        #expect(externalOpenedURLs.isEmpty)
        staleCompletion(URL(string: "oppi-auth://callback?code=stale"), nil)
        #expect(attempt.input.isEmpty)

        activeCompletion(URL(string: "oppi-auth://callback?code=fresh"), nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            attempt.flow.status == .completed
        })
        #expect(await client.submittedManualCodes == ["oppi-auth://callback?code=fresh"])

        // 5. Non-cancel error after attempt is settled does NOT fall back to Safari.
        let settledAttempt = ProviderAuthFlowAttempt(
            flow: ProviderAuthFlowSnapshot(
                flowId: "pa_settled",
                providerId: "anthropic",
                flowType: .oauth,
                launchMode: .phoneBrowser,
                status: .completed,
                auth: ProviderAuthFlowSnapshot.AuthInfo(url: authURL, instructions: nil),
                prompt: nil,
                lastProgress: nil,
                error: nil,
                createdAt: 0,
                updatedAt: 2,
                expiresAt: 600_000
            ),
            client: client,
            serverId: serverId,
            serverName: "Studio",
            providerName: "Anthropic"
        )
        let settledSheet = ProviderSignInViewController(
            attempt: settledAttempt,
            root: root,
            visibleServerId: { self.serverId },
            onDone: {},
            onCancel: {}
        )
        var settledExternalURLs: [URL] = []
        settledSheet._openExternalBrowserForTesting = { settledExternalURLs.append($0) }
        settledSheet._startWebAuthSessionForTesting = { _, _, _, completion in
            completion(nil, ASWebAuthenticationSessionError(.presentationContextInvalid))
            return true
        }
        let settledWindow = try show(settledSheet)
        defer { hide(settledWindow) }
        settledSheet.updateProperties()
        var settledOpenButton: UIControl?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            settledSheet.view.layoutIfNeeded()
            settledOpenButton = Self.view(withIdentifier: "server.modelProviders.signIn.open", in: settledSheet.view) as? UIControl
            return settledOpenButton != nil
        })
        try #require(settledOpenButton).sendActions(for: .touchUpInside)
        #expect(settledExternalURLs.isEmpty)

        // 6. Programmatic dismissal cancels an active web auth session.
        let host = UIViewController()
        let dismissWindow = try show(host)
        defer { hide(dismissWindow) }
        let dismissAttempt = ProviderAuthFlowAttempt(
            flow: ProviderAuthFlowSnapshot(
                flowId: "pa_dismiss",
                providerId: "anthropic",
                flowType: .oauth,
                launchMode: .phoneBrowser,
                status: .awaitingManualCode,
                auth: ProviderAuthFlowSnapshot.AuthInfo(url: authURL, instructions: nil),
                prompt: nil,
                lastProgress: nil,
                error: nil,
                createdAt: 0,
                updatedAt: 1,
                expiresAt: 600_000
            ),
            client: client,
            serverId: serverId,
            serverName: "Studio",
            providerName: "Anthropic"
        )
        let dismissSheet = ProviderSignInViewController(
            attempt: dismissAttempt,
            root: root,
            visibleServerId: { self.serverId },
            onDone: {},
            onCancel: {}
        )
        var dismissCancelled = false
        dismissSheet._onCancelWebAuthSessionForTesting = { dismissCancelled = true }
        dismissSheet._startWebAuthSessionForTesting = { _, _, _, _ in true }
        let nav = UINavigationController(rootViewController: dismissSheet)
        host.present(nav, animated: false)
        dismissSheet.updateProperties()
        var dismissOpenButton: UIControl?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            dismissSheet.view.layoutIfNeeded()
            dismissOpenButton = Self.view(withIdentifier: "server.modelProviders.signIn.open", in: dismissSheet.view) as? UIControl
            return dismissOpenButton != nil
        })
        try #require(dismissOpenButton).sendActions(for: .touchUpInside)
        #expect(!dismissCancelled)
        host.dismiss(animated: false)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { dismissCancelled })
    }

    @Test("saving an API key from Add Provider shows the provider under Connected with its usage and no spinner")
    func savingAPIKeyClearsRowSpinnerAfterReload() async throws {
        // Test both an immediate save (like on-device host, where save completes mid-animation)
        // and a held save (where the key sheet shows its spinner before the provider moves to Connected).
        for holdSave in [false, true] {
            let answers = ProviderHostAnswers(
                providers: [
                    provider(
                        "anthropic",
                        name: "Anthropic",
                        authenticated: true,
                        destination: ModelDestination(kind: .cloud, name: "Anthropic")
                    ),
                    provider(
                        "openrouter",
                        name: "OpenRouter",
                        authenticated: false,
                        destination: ModelDestination(
                            kind: .cloud,
                            name: "OpenRouter",
                            forwardsTo: .modelHost
                        )
                    ),
                ]
            )
            if holdSave { answers.holdAPIKeySave() }
            let routes = Self.useAnswers(["ready-server.test": answers])
            defer {
                answers.releaseAPIKeySave()
                routes.end()
            }
            let root = try await makeRoot()
            let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
            let window = try show(page)
            defer { hide(window) }

            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                page.view.layoutIfNeeded()
                return Self.view(withIdentifier: "provider.quota.anthropic.status", in: page.view) != nil
            }, "Anthropic is Connected (holdSave=\(holdSave))")
            #expect(!page.shownItems.contains(.provider("openrouter")), "a provider not connected is in Add Provider, not on the page")

            let connectButton = try await connectButtonInAddProvider("openrouter", on: page)
            connectButton.sendActions(for: .primaryActionTriggered)

            var presentedEditor: ProviderAPIKeyViewController?
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                let nav = page.presentedViewController as? UINavigationController
                presentedEditor = nav?.topViewController as? ProviderAPIKeyViewController
                return presentedEditor != nil
            })
            let editor = try #require(presentedEditor)

            var field: UITextField?
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                editor.view.layoutIfNeeded()
                field = Self.textField(withIdentifier: "server.modelProviders.apiKey.field", in: editor.view)
                return field != nil
            })
            let textField = try #require(field)
            textField.text = "sk-or-v1-fake-spinner-test"
            textField.sendActions(for: .editingChanged)
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                editor.navigationItem.rightBarButtonItem?.isEnabled == true
            })

            let saveButton = try #require(editor.navigationItem.rightBarButtonItem)
            try #require(saveButton.primaryAction).performWithSender(saveButton, target: nil)

            if holdSave {
                #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                    editor.navigationItem.rightBarButtonItem?.customView is UIActivityIndicatorView
                }, "the key sheet shows its spinner while the API key save is in flight")
                answers.releaseAPIKeySave()
            }

            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                page.view.layoutIfNeeded()
                guard page.presentedViewController == nil,
                      page.items(in: .connected).contains(.provider("openrouter")),
                      let manage = Self.view(withIdentifier: "server.modelProviders.openrouter.manage", in: page.view),
                      Self.isEffectivelyVisible(manage),
                      let status = Self.view(withIdentifier: "provider.quota.openrouter.status", in: page.view),
                      Self.isEffectivelyVisible(status),
                      status.accessibilityLabel == "OpenRouter usage: Usage not reported by this provider" else {
                    return false
                }
                return Self.visibleSpinners(in: page.view).isEmpty
            }, "OpenRouter should move to Connected with visible usage line and no lingering spinner (holdSave=\(holdSave))")

            // Double-check after layout settles that no spinner remains visible on screen and that
            // the key line widened to match other Connected rows (not stuck at Connect width).
            try await Task.sleep(for: .milliseconds(250))
            page.view.layoutIfNeeded()
            let spinners = Self.visibleSpinners(in: page.view)
            let summary = spinners.map { Self.describeSpinner($0) }.joined(separator: "; ")
            #expect(spinners.isEmpty, "no visible spinner should remain after saving an API key (holdSave=\(holdSave)): \(summary)")

            let anthropicKeyLabel = try #require(
                Self.view(withIdentifier: "server.modelProviders.anthropic.credential", in: page.view) as? UILabel
            )
            let openRouterKeyLabel = try #require(
                Self.view(withIdentifier: "server.modelProviders.openrouter.credential", in: page.view) as? UILabel
            )
            #expect(
                abs(openRouterKeyLabel.bounds.width - anthropicKeyLabel.bounds.width) <= 1.0,
                "Moved provider row must match Connected key line width: openrouter=\(openRouterKeyLabel.bounds.width) anthropic=\(anthropicKeyLabel.bounds.width)"
            )
        }
    }

    @Test("a prompt's options show once each, so the list has no repeated row")
    func signInPromptOptionsAreUnique() {
        let attempt = ProviderAuthFlowAttempt(
            flow: ProviderAuthFlowSnapshot(
                flowId: "pa_2", providerId: "claude", flowType: .oauth, launchMode: .none,
                status: .awaitingPrompt,
                auth: nil,
                prompt: ProviderAuthFlowSnapshot.Prompt(
                    message: "Pick one", placeholder: nil, allowEmpty: false,
                    options: [
                        .init(id: "a", label: "A"),
                        .init(id: "a", label: "A again"),
                        .init(id: "b", label: "B"),
                    ]
                ),
                lastProgress: nil, error: nil, createdAt: 0, updatedAt: 1, expiresAt: 600_000
            ),
            client: RefusingProviderAuthClient(),
            serverId: serverId, serverName: "Studio", providerName: "Claude"
        )
        let sheet = ProviderSignInViewController(
            attempt: attempt, root: makeTestAppRoot(), visibleServerId: { nil }, onDone: {}, onCancel: {}
        )
        sheet.loadViewIfNeeded()
        sheet.updateProperties()

        let items = sheet.sections().first(where: { $0.id == .prompt })?.items
        #expect(items == [.option("a"), .option("b")], "a repeated option id would trap the diffable list")
    }

    @Test("an older server without /vault/status (404) shows no vault section")
    func olderServerWithoutVaultRouteShowsNothingNew() async throws {
        let answers = ProviderHostAnswers(
            providers: [provider("anthropic", name: "Anthropic", authenticated: true)],
            vaultStatus: nil
        )
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }
        let root = try await makeRoot()
        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
        let window = try show(page)
        defer { hide(window) }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.provider("anthropic")) && !page.isLoading
        })
        let sectionIds = page.sections().map(\.id)
        #expect(!sectionIds.contains(.vault))
        #expect(!sectionIds.contains(.vaultWaitingRoutes))
        #expect(!sectionIds.contains(.vaultApprovedRoutes))
    }

    @Test("vault section stays hidden and /vault/status is not called when the server flag is off")
    func vaultSectionHiddenWithoutServerCapability() async throws {
        let answers = ProviderHostAnswers(
            providers: [provider("anthropic", name: "Anthropic", authenticated: true)],
            vaultStatus: VaultStatus(
                mode: .vault,
                available: true,
                error: nil,
                providers: [VaultProviderStatus(providerId: "anthropic", state: .protected, detail: "In broker")],
                routes: [],
                waitingRoutes: [],
                approverCount: 1,
                approvalsGated: true
            )
        )
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }
        let root = try await makeRoot(credentialVault: false)
        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
        let window = try show(page)
        defer { hide(window) }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.provider("anthropic")) && !page.isLoading
        })
        #expect(!page.sections().contains { $0.id == .vault })
        #expect(!page.sections().contains { $0.id == .vaultApprovals })
        #expect(answers.vaultStatusRequests == 0)

        // The capability landing later reveals the section and loads status.
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.serverCapabilities?.credentialVault = .init(version: 1)
        page.setNeedsUpdateProperties()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.vaultMode) && answers.vaultStatusRequests >= 1
        })
    }

    @Test("vault mode shows mode, provider coverage, approved routes, and selectable/copyable waiting route commands")
    func vaultModeRendersReadOnlySectionsAndCopyableCommand() async throws {
        let approvalCommand = "sudo oppi vault route add --provider openai --origin https://gateway.example.com --path /v1/responses --method POST --reason \"gateway\""
        let vaultStatus = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            providers: [
                VaultProviderStatus(
                    providerId: "anthropic",
                    state: .protected,
                    detail: "Credential stored in the vault broker"
                ),
            ],
            routes: [
                VaultRouteStatus(
                    providerId: "anthropic",
                    origin: "https://api.anthropic.com",
                    pathPrefix: "/v1/messages",
                    methods: ["POST"],
                    reason: "Built-in Anthropic API",
                    channel: .builtIn,
                    approvedAt: nil,
                    allowPrivate: nil
                ),
            ],
            waitingRoutes: [
                VaultWaitingRouteStatus(
                    providerId: "openai",
                    origin: "https://gateway.example.com",
                    method: "POST",
                    path: "/v1/responses",
                    approvalCommand: approvalCommand
                ),
            ],
            recentChanges: [
                VaultCredentialChange(type: .put, providerId: "anthropic", at: 1_794_384_300_000),
            ],
            changeCount: 21
        )
        let answers = ProviderHostAnswers(
            providers: [provider("anthropic", name: "Anthropic", authenticated: true)],
            vaultStatus: vaultStatus
        )
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }
        let root = try await makeRoot()
        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
        let window = try show(page)
        defer { hide(window) }

        let expectedModel = VaultStatusSectionModel(status: vaultStatus, providerNames: ["anthropic": "Anthropic"])
        let waitingRow = try #require(expectedModel.waitingRoutes.first)
        let approvedRow = try #require(expectedModel.approvedRoutes.first)

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.vaultMode)
                && page.shownItems.contains(.vaultProvider("anthropic"))
                && page.shownItems.contains(.vaultWaitingRoute(waitingRow.id))
                && page.shownItems.contains(.vaultApprovedRoute(approvedRow.id))
                && page.shownItems.contains(.vaultChange(21))
        })

        let sections = page.sections()
        #expect(sections.first { $0.id == .vault }?.header == "Credential Vault")
        #expect(sections.first { $0.id == .vaultWaitingRoutes }?.header == "Waiting for Approval")
        #expect(sections.first { $0.id == .vaultApprovedRoutes }?.header == "Approved Routes")
        let changes = try #require(sections.first { $0.id == .vaultChanges })
        #expect(changes.header == "Recent Credential Changes")
        #expect(changes.footer == "21 credential changes since the vault started; the latest 1 are listed.")
        #expect(changes.items == [.vaultChange(21)])
        #expect(page.copyText(of: .vaultWaitingRoute(waitingRow.id)) == approvalCommand)
        #expect(page.copyText(of: .vaultApprovedRoute(approvedRow.id)) == "https://api.anthropic.com/v1/messages")
        #expect(page.copyText(of: .vaultProvider("anthropic")) == nil)

        // Scroll to the waiting route cell so UIKit materializes its selectable command view.
        if let indexPath = page.indexPath(for: .vaultWaitingRoute(waitingRow.id)) {
            page.collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
        }
        var commandView: UITextView?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            commandView = Self.textView(withIdentifier: waitingRow.commandAccessibilityIdentifier, in: page.view)
            return commandView != nil
        })
        let textView = try #require(commandView)
        #expect(textView.text == approvalCommand)
        #expect(textView.isSelectable)
        #expect(!textView.isEditable)
    }

    @Test("unavailable vault shows notice and error even when provider-auth status fails closed")
    func unavailableVaultShowsNoticeWhenProviderStatusFailsClosed() async throws {
        let answers = ProviderHostAnswers(
            providers: [],
            vaultStatus: VaultStatus(
                mode: .vault,
                available: false,
                error: "Broker socket refused",
                providers: [],
                routes: [],
                waitingRoutes: []
            )
        )
        answers.failStatus = true
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }
        let root = try await makeRoot()
        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
        let window = try show(page)
        defer { hide(window) }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.vaultMode) && page.shownItems.contains(.vaultUnavailable)
        })

        var unavailableCell: UIView?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            unavailableCell = Self.view(withIdentifier: VaultStatusSectionModel.unavailableIdentifier, in: page.view)
            return unavailableCell != nil
        })
        let cell = try #require(unavailableCell)
        #expect(cell.accessibilityLabel == "Credential vault unavailable")
        #expect(cell.accessibilityValue == "Broker socket refused")
    }

    @Test("standard mode shows only the mode row and the enable footer without provider rows")
    func standardModeShowsModeRowAndFooterOnly() async throws {
        let answers = ProviderHostAnswers(
            providers: [provider("anthropic", name: "Anthropic", authenticated: true)],
            vaultStatus: VaultStatus(
                mode: .standard,
                available: true,
                error: nil,
                providers: [
                    VaultProviderStatus(
                        providerId: "anthropic",
                        state: .notProtected,
                        detail: "Standard mode: credentials in auth.json or the environment"
                    ),
                ],
                routes: [],
                waitingRoutes: []
            )
        )
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }
        let root = try await makeRoot()
        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
        let window = try show(page)
        defer { hide(window) }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.vaultMode)
        })
        let vaultSection = try #require(page.sections().first { $0.id == .vault })
        #expect(vaultSection.header == "Credential Vault")
        #expect(vaultSection.items == [.vaultMode])
        #expect(vaultSection.footer == VaultStatusSectionModel.standardModeFooter)
    }

    @Test("a host switch from a vault server to an older server clears the vault section")
    func hostSwitchClearsOldServerVaultStatus() async throws {
        let vaultStatus = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            providers: [
                VaultProviderStatus(providerId: "anthropic", state: .protected, detail: "In broker"),
            ],
            routes: [],
            waitingRoutes: []
        )
        let routes = Self.useAnswers([
            "vault-server.test": ProviderHostAnswers(
                providers: [provider("anthropic", name: "Anthropic", authenticated: true)],
                vaultStatus: vaultStatus
            ),
            "legacy-server.test": ProviderHostAnswers(
                providers: [provider("gemini", name: "Gemini", authenticated: true)],
                vaultStatus: nil
            ),
        ])
        defer { routes.end() }
        let root = try await makeTestAppRoot(
            readyServers: [
                TestReadyServer(
                    id: "vault-first", name: "Vault Server", host: "vault-server.test",
                    client: makeTestURLProtocolClient(host: "vault-server.test")
                ),
                TestReadyServer(
                    id: "legacy-second", name: "Legacy Server", host: "legacy-server.test",
                    client: makeTestURLProtocolClient(host: "legacy-server.test")
                ),
            ],
            serverInfo: makeTestServerInfo(credentialVault: true)
        )
        let coordinator = root.coordinator
        let first = try #require(coordinator.serverStore.servers.first)
        let second = try #require(coordinator.serverStore.servers.dropFirst().first)

        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: first.id), root: root)
        let window = try show(page)
        defer { hide(window) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.vaultMode)
        })

        #expect(coordinator.restoreActiveServer(second.id))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.provider("gemini")) && !page.shownItems.contains(.vaultMode)
        })
    }

    @Test("confirmed approver always seals even when server reports approvalsGated false and presents approval detail after editor dismissal")
    func confirmedApproverAlwaysSealsAndPresentsApprovalAfterDismissal() async throws {
        guard VaultApproverKeyStore.isPlatformSupported else { return }
        let brokerPrivate = try XWingMLKEM768X25519.PrivateKey(
            seedRepresentation: Data(repeating: 0x31, count: 32),
            publicKey: nil
        )
        let brokerPub = brokerPrivate.publicKey.rawRepresentation
        let brokerKeyId = try VaultApprovalCrypto.brokerKeyId(forPublicKey: brokerPub)

        let storage = PageInMemoryApproverStorage()
        let keyStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .available(Data([1, 2, 3])) }
        )
        let confirmedRecord = VaultApproverRecord(
            brokerKeyId: brokerKeyId,
            brokerPublicKeyB64: brokerPub.base64EncodedString(),
            approverId: "698bea63dc44a344663ff1429aea1084",
            publicKeyX963B64: Data(repeating: 0x04, count: 65).base64EncodedString(),
            sealedPrivateKeyData: Data([0x01]),
            biometryDomainState: Data([1, 2, 3]),
            label: "Owner iPhone",
            createdAt: Date(),
            invalidated: false
        )
        try storage.saveRecord(confirmedRecord)
        try storage.saveBrokerKeyId(brokerKeyId, forServerId: serverId)

        // Compromised server lies and reports approvalsGated: false (and mode: .standard).
        let answers = ProviderHostAnswers(
            providers: [provider("anthropic", name: "Anthropic", authenticated: false)],
            vaultStatus: VaultStatus(
                mode: .standard,
                available: true,
                error: nil,
                providers: [],
                routes: [],
                waitingRoutes: [],
                approverCount: 0,
                approvalsGated: false
            )
        )
        answers.sealedPutHandler = { providerId, encB64, ctB64 in
            let enc = try #require(Data(base64Encoded: encB64))
            let ct = try #require(Data(base64Encoded: ctB64))
            var hasher = SHA256()
            hasher.update(data: enc)
            hasher.update(data: ct)
            let digest = Data(hasher.finalize()).map { String(format: "%02x", $0) }.joined()
            let payloadData = try JSONSerialization.data(withJSONObject: [
                "v": 1,
                "type": "oppi-vault-approval",
                "broker": brokerKeyId,
                "id": "pending-sealed-1",
                "issuedAt": 1_800_000_000_000.0,
                "expiresAt": 1_800_000_600_000.0,
                "action": "sealed_put",
                "sealedDigest": digest,
                "display": [
                    "title": "Store sealed API key",
                    "rows": [["label": "Provider", "value": providerId]],
                ],
            ])
            return .pending(id: "pending-sealed-1", payloadB64: payloadData.base64EncodedString())
        }
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }

        let root = try await makeRoot()
        let page = ModelProvidersViewController(
            target: ModelProvidersNavTarget(serverId: serverId),
            root: root,
            keyStore: keyStore
        )
        let window = try show(page)
        defer { hide(window) }

        let connectButton = try await connectButtonInAddProvider("anthropic", on: page)
        connectButton.sendActions(for: .primaryActionTriggered)

        var presentedEditor: ProviderAPIKeyViewController?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            let nav = page.presentedViewController as? UINavigationController
            presentedEditor = nav?.topViewController as? ProviderAPIKeyViewController
            return presentedEditor != nil
        })
        let editor = try #require(presentedEditor)

        var field: UITextField?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            editor.view.layoutIfNeeded()
            field = Self.textField(withIdentifier: "server.modelProviders.apiKey.field", in: editor.view)
            return field != nil
        })
        let textField = try #require(field)
        #expect(textField.isSecureTextEntry)
        #expect(textField.textContentType == .password, "Sealed API-key entry must also offer Passwords AutoFill")
        textField.text = "sk-ant-api03-SEALEDTEST1234567890"
        textField.sendActions(for: .editingChanged)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            editor.navigationItem.rightBarButtonItem?.isEnabled == true
        })

        let saveButton = try #require(editor.navigationItem.rightBarButtonItem)
        try #require(saveButton.primaryAction).performWithSender(saveButton, target: nil)

        // Editor must finish dismissing, and THEN VaultApprovalDetailViewController must be presented
        // (never dropped mid-dismissal), with zero plaintext API key requests.
        var approvalDetail: VaultApprovalDetailViewController?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            let nav = page.presentedViewController as? UINavigationController
            approvalDetail = nav?.topViewController as? VaultApprovalDetailViewController
            return approvalDetail != nil
        }, "VaultApprovalDetailViewController must appear after API key editor finishes dismissing")
        #expect(answers.sealedPutRequests == 1)
        #expect(answers.plaintextAPIKeyRequests == 0)

        let detail = try #require(approvalDetail)
        detail.loadViewIfNeeded()
        #expect(detail.sections().contains { $0.id == .action && $0.items.contains(.approve) })
    }

    @Test("unconfirmed broker key in pending enrollment slot is never used to seal API keys")
    func unconfirmedBrokerKeyIsNeverUsedToSeal() async throws {
        guard VaultApproverKeyStore.isPlatformSupported else { return }
        let attackerBrokerPrivate = try XWingMLKEM768X25519.PrivateKey(
            seedRepresentation: Data(repeating: 0x88, count: 32),
            publicKey: nil
        )
        let attackerPub = attackerBrokerPrivate.publicKey.rawRepresentation
        let attackerBrokerId = try VaultApprovalCrypto.brokerKeyId(forPublicKey: attackerPub)

        let storage = PageInMemoryApproverStorage()
        let keyStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .available(Data([1, 2, 3])) }
        )
        let unconfirmed = VaultEnrollmentCandidate(
            record: VaultApproverRecord(
                brokerKeyId: attackerBrokerId,
                brokerPublicKeyB64: attackerPub.base64EncodedString(),
                approverId: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                publicKeyX963B64: Data(repeating: 0x04, count: 65).base64EncodedString(),
                sealedPrivateKeyData: Data([0x02]),
                biometryDomainState: Data([1, 2, 3]),
                label: "Owner iPhone",
                createdAt: Date(),
                invalidated: false
            ),
            enrollmentCode: "AAAA-BBBB-CCCC-DDDD",
            adminCommand: VaultApprovalCrypto.enrollmentAdminCommand(code: "AAAA-BBBB-CCCC-DDDD")
        )
        try keyStore.savePendingEnrollmentCandidate(unconfirmed, forServerId: serverId)

        let answers = ProviderHostAnswers(
            providers: [provider("anthropic", name: "Anthropic", authenticated: false)],
            vaultStatus: VaultStatus(
                mode: .vault,
                available: true,
                error: nil,
                providers: [],
                routes: [],
                waitingRoutes: [],
                approverCount: 1,
                approvalsGated: true
            )
        )
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }

        let root = try await makeRoot()
        let page = ModelProvidersViewController(
            target: ModelProvidersNavTarget(serverId: serverId),
            root: root,
            keyStore: keyStore
        )
        let window = try show(page)
        defer { hide(window) }

        let connectButton = try await connectButtonInAddProvider("anthropic", on: page)
        connectButton.sendActions(for: .primaryActionTriggered)

        var presentedEditor: ProviderAPIKeyViewController?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            let nav = page.presentedViewController as? UINavigationController
            presentedEditor = nav?.topViewController as? ProviderAPIKeyViewController
            return presentedEditor != nil
        })
        let editor = try #require(presentedEditor)

        var field: UITextField?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            editor.view.layoutIfNeeded()
            field = Self.textField(withIdentifier: "server.modelProviders.apiKey.field", in: editor.view)
            return field != nil
        })
        let textField = try #require(field)
        textField.text = "sk-ant-api03-MUSTNOTLEAKTOFAKEKEY"
        textField.sendActions(for: .editingChanged)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            editor.navigationItem.rightBarButtonItem?.isEnabled == true
        })

        let saveButton = try #require(editor.navigationItem.rightBarButtonItem)
        try #require(saveButton.primaryAction).performWithSender(saveButton, target: nil)

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            editor.errorMessage?.contains("Enroll this device") == true
        }, "sealing MUST be refused when only an unconfirmed candidate exists")
        #expect(answers.sealedPutRequests == 0)
        #expect(answers.plaintextAPIKeyRequests == 0)
    }

    @Test("broker refusal with no approver enrolled shows explicit warning alert instead of silently sending plaintext")
    func brokerNoApproverRefusalShowsExplicitWarningAlert() async throws {
        guard VaultApproverKeyStore.isPlatformSupported else { return }
        let brokerPrivate = try XWingMLKEM768X25519.PrivateKey(
            seedRepresentation: Data(repeating: 0x33, count: 32),
            publicKey: nil
        )
        let brokerPub = brokerPrivate.publicKey.rawRepresentation
        let brokerKeyId = try VaultApprovalCrypto.brokerKeyId(forPublicKey: brokerPub)

        let storage = PageInMemoryApproverStorage()
        let keyStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .available(Data([1, 2, 3])) }
        )
        let confirmedRecord = VaultApproverRecord(
            brokerKeyId: brokerKeyId,
            brokerPublicKeyB64: brokerPub.base64EncodedString(),
            approverId: "698bea63dc44a344663ff1429aea1084",
            publicKeyX963B64: Data(repeating: 0x04, count: 65).base64EncodedString(),
            sealedPrivateKeyData: Data([0x01]),
            biometryDomainState: Data([1, 2, 3]),
            label: "Owner iPhone",
            createdAt: Date(),
            invalidated: false
        )
        try storage.saveRecord(confirmedRecord)
        try storage.saveBrokerKeyId(brokerKeyId, forServerId: serverId)

        let answers = ProviderHostAnswers(
            providers: [provider("anthropic", name: "Anthropic", authenticated: false)],
            vaultStatus: VaultStatus(
                mode: .vault,
                available: true,
                error: nil,
                providers: [],
                routes: [],
                waitingRoutes: [],
                approverCount: 0,
                approvalsGated: false
            )
        )
        answers.sealedPutHandler = { _, _, _ in
            .error(status: 409, message: "No vault approver is enrolled; enroll a phone approver before sealing keys")
        }
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }

        let root = try await makeRoot()
        let page = ModelProvidersViewController(
            target: ModelProvidersNavTarget(serverId: serverId),
            root: root,
            keyStore: keyStore
        )
        let window = try show(page)
        defer { hide(window) }

        let connectButton = try await connectButtonInAddProvider("anthropic", on: page)
        connectButton.sendActions(for: .primaryActionTriggered)

        var presentedEditor: ProviderAPIKeyViewController?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            let nav = page.presentedViewController as? UINavigationController
            presentedEditor = nav?.topViewController as? ProviderAPIKeyViewController
            return presentedEditor != nil
        })
        let editor = try #require(presentedEditor)

        var field: UITextField?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            editor.view.layoutIfNeeded()
            field = Self.textField(withIdentifier: "server.modelProviders.apiKey.field", in: editor.view)
            return field != nil
        })
        let textField = try #require(field)
        textField.text = "sk-ant-api03-NOPLAINTEXTWITHOUTASK"
        textField.sendActions(for: .editingChanged)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            editor.navigationItem.rightBarButtonItem?.isEnabled == true
        })

        let saveButton = try #require(editor.navigationItem.rightBarButtonItem)
        try #require(saveButton.primaryAction).performWithSender(saveButton, target: nil)

        var warningAlert: UIAlertController?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            warningAlert = editor.presentedViewController as? UIAlertController
            return warningAlert != nil
        }, "an explicit warning alert must be shown before sending plaintext")
        #expect(warningAlert?.title == "Send API Key Unsealed?")
        #expect(answers.sealedPutRequests == 1)
        #expect(answers.plaintextAPIKeyRequests == 0)
    }

    @Test("invalidated approver key with approvals off on Mac offers Forget this approver key confirmation and still requires explicit unsealed warning")
    func invalidatedApproverWithApprovalsOffOffersForgetAndKeepsUnsealedWarning() async throws {
        guard VaultApproverKeyStore.isPlatformSupported else { return }
        let brokerPrivate = try XWingMLKEM768X25519.PrivateKey(
            seedRepresentation: Data(repeating: 0x35, count: 32),
            publicKey: nil
        )
        let brokerPub = brokerPrivate.publicKey.rawRepresentation
        let brokerKeyId = try VaultApprovalCrypto.brokerKeyId(forPublicKey: brokerPub)

        let otherServerId = "other-server"
        let otherBrokerKeyId = String(repeating: "cd", count: 16)

        let storage = PageInMemoryApproverStorage()
        let keyStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            // Current biometry domain differs from saved -> .invalidated.
            biometryProbe: { .available(Data([9, 9, 9])) }
        )
        let invalidatedRecord = VaultApproverRecord(
            brokerKeyId: brokerKeyId,
            brokerPublicKeyB64: brokerPub.base64EncodedString(),
            approverId: "698bea63dc44a344663ff1429aea1084",
            publicKeyX963B64: Data(repeating: 0x04, count: 65).base64EncodedString(),
            sealedPrivateKeyData: Data([0x01]),
            biometryDomainState: Data([1, 2, 3]),
            label: "Owner iPhone",
            createdAt: Date(),
            invalidated: false
        )
        let otherServerRecord = VaultApproverRecord(
            brokerKeyId: otherBrokerKeyId,
            brokerPublicKeyB64: brokerPub.base64EncodedString(),
            approverId: "11111111111111111111111111111111",
            publicKeyX963B64: Data(repeating: 0x04, count: 65).base64EncodedString(),
            sealedPrivateKeyData: Data([0x02]),
            biometryDomainState: Data([9, 9, 9]),
            label: "Owner iPhone",
            createdAt: Date(),
            invalidated: false
        )
        try storage.saveRecord(invalidatedRecord)
        try storage.saveBrokerKeyId(brokerKeyId, forServerId: serverId)
        try storage.saveRecord(otherServerRecord)
        try storage.saveBrokerKeyId(otherBrokerKeyId, forServerId: otherServerId)

        let answers = ProviderHostAnswers(
            providers: [provider("anthropic", name: "Anthropic", authenticated: false)],
            vaultStatus: VaultStatus(
                mode: .vault,
                available: true,
                error: nil,
                providers: [],
                routes: [],
                waitingRoutes: [],
                approverCount: 0,
                approvalsGated: false
            )
        )
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }

        let root = try await makeRoot()
        let page = ModelProvidersViewController(
            target: ModelProvidersNavTarget(serverId: serverId),
            root: root,
            keyStore: keyStore
        )
        let window = try show(page)
        defer { hide(window) }

        let connectButton = try await connectButtonInAddProvider("anthropic", on: page)
        connectButton.sendActions(for: .primaryActionTriggered)

        var presentedEditor: ProviderAPIKeyViewController?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            let nav = page.presentedViewController as? UINavigationController
            presentedEditor = nav?.topViewController as? ProviderAPIKeyViewController
            return presentedEditor != nil
        })
        let editor = try #require(presentedEditor)

        var field: UITextField?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            editor.view.layoutIfNeeded()
            field = Self.textField(withIdentifier: "server.modelProviders.apiKey.field", in: editor.view)
            return field != nil
        })
        let textField = try #require(field)
        textField.text = "sk-ant-api03-FORGETKEYTEST00000001"
        textField.sendActions(for: .editingChanged)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            editor.navigationItem.rightBarButtonItem?.isEnabled == true
        })

        let saveButton = try #require(editor.navigationItem.rightBarButtonItem)
        try #require(saveButton.primaryAction).performWithSender(saveButton, target: nil)

        // 1. Must offer "Forget this approver key?" confirmation instead of a dead end, without
        // deleting the record or sending plaintext beforehand.
        var forgetAlert: UIAlertController?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            forgetAlert = editor.presentedViewController as? UIAlertController
            return forgetAlert != nil
        }, "invalidated key with approvals off must offer Forget this approver key")
        #expect(forgetAlert?.title == "Forget this approver key?")
        #expect(forgetAlert?.actions.contains { $0.title == "Forget this approver key" && $0.style == .destructive } == true)
        #expect(answers.sealedPutRequests == 0)
        #expect(answers.plaintextAPIKeyRequests == 0)
        if case .invalidated = keyStore.keyHealth(forServerId: serverId) {
            // Still present until confirmed.
        } else {
            Issue.record("Approver record must not be deleted before confirmation")
        }

        // 2. Confirming forgets ONLY this server's local record and then presents the existing
        // explicit "Send API Key Unsealed?" warning (never sending plaintext silently).
        editor.dismiss(animated: false)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            editor.presentedViewController == nil
        })
        let api = try #require(root.coordinator.apiClient(for: serverId))
        page.confirmForgetInvalidatedApproverKey(
            serverId: serverId,
            pendingSave: ModelProvidersViewController.PendingUnsealedAPIKeySave(
                key: "sk-ant-api03-FORGETKEYTEST00000001",
                provider: provider("anthropic", name: "Anthropic", authenticated: false),
                api: api
            ),
            editor: editor
        )
        #expect(keyStore.keyHealth(forServerId: serverId) == .notEnrolled)
        #expect(try storage.loadRecord(forBrokerKeyId: brokerKeyId) == nil)
        #expect(try storage.loadBrokerKeyId(forServerId: serverId) == nil)
        // Other server's approver record is untouched.
        #expect(keyStore.keyHealth(forServerId: otherServerId) == .active(otherServerRecord))
        #expect(answers.plaintextAPIKeyRequests == 0)

        var unsealedWarning: UIAlertController?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            unsealedWarning = editor.presentedViewController as? UIAlertController
            return unsealedWarning != nil
        }, "must still present explicit Send API Key Unsealed? warning after forgetting local key")
        #expect(unsealedWarning?.title == "Send API Key Unsealed?")
        #expect(answers.plaintextAPIKeyRequests == 0)
    }

    @Test("invalidated approver key with approvals still active on Mac does not offer Forget this approver key")
    func invalidatedApproverWithApprovalsActiveDoesNotOfferForget() async throws {
        guard VaultApproverKeyStore.isPlatformSupported else { return }
        let brokerPrivate = try XWingMLKEM768X25519.PrivateKey(
            seedRepresentation: Data(repeating: 0x36, count: 32),
            publicKey: nil
        )
        let brokerPub = brokerPrivate.publicKey.rawRepresentation
        let brokerKeyId = try VaultApprovalCrypto.brokerKeyId(forPublicKey: brokerPub)

        let storage = PageInMemoryApproverStorage()
        let keyStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .available(Data([9, 9, 9])) }
        )
        let invalidatedRecord = VaultApproverRecord(
            brokerKeyId: brokerKeyId,
            brokerPublicKeyB64: brokerPub.base64EncodedString(),
            approverId: "698bea63dc44a344663ff1429aea1084",
            publicKeyX963B64: Data(repeating: 0x04, count: 65).base64EncodedString(),
            sealedPrivateKeyData: Data([0x01]),
            biometryDomainState: Data([1, 2, 3]),
            label: "Owner iPhone",
            createdAt: Date(),
            invalidated: false
        )
        try storage.saveRecord(invalidatedRecord)
        try storage.saveBrokerKeyId(brokerKeyId, forServerId: serverId)

        let answers = ProviderHostAnswers(
            providers: [provider("anthropic", name: "Anthropic", authenticated: false)],
            vaultStatus: VaultStatus(
                mode: .vault,
                available: true,
                error: nil,
                providers: [],
                routes: [],
                waitingRoutes: [],
                approverCount: 1,
                approvalsGated: true
            )
        )
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }

        let root = try await makeRoot()
        let page = ModelProvidersViewController(
            target: ModelProvidersNavTarget(serverId: serverId),
            root: root,
            keyStore: keyStore
        )
        let window = try show(page)
        defer { hide(window) }

        let connectButton = try await connectButtonInAddProvider("anthropic", on: page)
        connectButton.sendActions(for: .primaryActionTriggered)

        var presentedEditor: ProviderAPIKeyViewController?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            let nav = page.presentedViewController as? UINavigationController
            presentedEditor = nav?.topViewController as? ProviderAPIKeyViewController
            return presentedEditor != nil
        })
        let editor = try #require(presentedEditor)

        var field: UITextField?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            editor.view.layoutIfNeeded()
            field = Self.textField(withIdentifier: "server.modelProviders.apiKey.field", in: editor.view)
            return field != nil
        })
        let textField = try #require(field)
        textField.text = "sk-ant-api03-ACTIVEGATEDTEST000001"
        textField.sendActions(for: .editingChanged)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            editor.navigationItem.rightBarButtonItem?.isEnabled == true
        })

        let saveButton = try #require(editor.navigationItem.rightBarButtonItem)
        try #require(saveButton.primaryAction).performWithSender(saveButton, target: nil)

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            editor.errorMessage?.contains("Re-enroll on your Mac") == true
        })
        #expect(editor.presentedViewController == nil)
        #expect(answers.sealedPutRequests == 0)
        #expect(answers.plaintextAPIKeyRequests == 0)
    }

    @Test("VaultApprovalDetailViewController blocks foreign sealed_put opened without matching local digest")
    func approvalDetailBlocksForeignSealedPut() async throws {
        guard VaultApproverKeyStore.isPlatformSupported else { return }
        let brokerKeyId = "2e816deebcd76c5c80d0cd2d17447887"
        let storage = PageInMemoryApproverStorage()
        let keyStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .available(Data([1, 2, 3])) }
        )
        let record = VaultApproverRecord(
            brokerKeyId: brokerKeyId,
            brokerPublicKeyB64: Data(repeating: 0x42, count: 1216).base64EncodedString(),
            approverId: "698bea63dc44a344663ff1429aea1084",
            publicKeyX963B64: Data(repeating: 0x04, count: 65).base64EncodedString(),
            sealedPrivateKeyData: Data([0x01]),
            biometryDomainState: Data([1, 2, 3]),
            label: "Owner iPhone",
            createdAt: Date(),
            invalidated: false
        )
        try storage.saveRecord(record)
        try storage.saveBrokerKeyId(brokerKeyId, forServerId: serverId)

        let foreignDigest = String(repeating: "f", count: 64)
        let payloadData = try JSONSerialization.data(withJSONObject: [
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": brokerKeyId,
            "id": "req-foreign-seal",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "sealed_put",
            "sealedDigest": foreignDigest,
            "display": [
                "title": "Store sealed API key",
                "rows": [["label": "Provider", "value": "anthropic"]],
            ],
        ])
        let root = try await makeRoot()
        let api = try #require(root.coordinator.apiClient(for: serverId))

        let blockedDetail = VaultApprovalDetailViewController(
            serverId: serverId,
            payloadB64: payloadData.base64EncodedString(),
            expectedSealedDigest: nil,
            api: api,
            keyStore: keyStore,
            root: root,
            onApproved: {},
            onKeyInvalidated: {}
        )
        blockedDetail.loadViewIfNeeded()
        #expect(blockedDetail.sections().contains { $0.id == .blocked })
        #expect(!blockedDetail.sections().contains { $0.id == .action })

        // Recording the digest locally allows opening the device's own sealed_put from the list.
        keyStore.recordLocalSealedDigest(foreignDigest, forServerId: serverId)
        let allowedDetail = VaultApprovalDetailViewController(
            serverId: serverId,
            payloadB64: payloadData.base64EncodedString(),
            expectedSealedDigest: nil,
            api: api,
            keyStore: keyStore,
            root: root,
            onApproved: {},
            onKeyInvalidated: {}
        )
        allowedDetail.loadViewIfNeeded()
        #expect(allowedDetail.sections().contains { $0.id == .action && $0.items.contains(.approve) })
        #expect(!allowedDetail.sections().contains { $0.id == .blocked })
        #expect(!allowedDetail.sections().contains { $0.id == .warnings })
        #expect(allowedDetail.sections().first { $0.id == .rows }?.header == "Details You Will Sign")

        // Requests with warning rows surface a warning summary section above "Details You Will Sign".
        let warnPayloadData = try JSONSerialization.data(withJSONObject: [
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": brokerKeyId,
            "id": "req-warns",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "put",
            "display": [
                "title": "Store credential",
                "rows": [
                    ["label": "Provider", "value": "openai-codex"],
                    ["label": "Source", "value": "Mac (unsealed)", "warn": true],
                    ["label": "Account", "value": "alex@example.com (claimed by Mac, unverified)", "warn": true],
                    ["label": "Change", "value": "Replaces stored OAuth sign-in", "warn": true],
                ],
            ],
        ])
        let warningDetail = VaultApprovalDetailViewController(
            serverId: serverId,
            payloadB64: warnPayloadData.base64EncodedString(),
            expectedSealedDigest: nil,
            api: api,
            keyStore: keyStore,
            root: root,
            onApproved: {},
            onKeyInvalidated: {}
        )
        warningDetail.loadViewIfNeeded()
        let sections = warningDetail.sections()
        #expect(sections.map(\.id) == [.summary, .warnings, .rows, .action])
        #expect(sections[1].items == [.warningSummary])
        #expect(sections[2].header == "Details You Will Sign")
        #expect(
            VaultApprovalDetailViewController.warningSummaryText(count: 1)
                == "1 warning: read the highlighted row before approving."
        )
        #expect(
            VaultApprovalDetailViewController.warningSummaryText(count: 3)
                == "3 warnings: read the highlighted rows before approving."
        )
    }

    @Test("VaultEnrollmentViewController shows full approverId, Cancel preserves active pin, Confirm promotes candidate")
    func enrollmentSheetConfirmationFlow() async throws {
        guard VaultApproverKeyStore.isPlatformSupported else { return }
        let storage = PageInMemoryApproverStorage()
        let keyStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .available(Data([1, 2, 3])) }
        )
        let existingActive = VaultApproverRecord(
            brokerKeyId: "11111111111111111111111111111111",
            brokerPublicKeyB64: Data(repeating: 0x11, count: 1216).base64EncodedString(),
            approverId: "11111111111111111111111111111111",
            publicKeyX963B64: Data(repeating: 0x04, count: 65).base64EncodedString(),
            sealedPrivateKeyData: Data([0x01]),
            biometryDomainState: Data([1, 2, 3]),
            label: "Old iPhone",
            createdAt: Date(),
            invalidated: false
        )
        try storage.saveRecord(existingActive)
        try storage.saveBrokerKeyId(existingActive.brokerKeyId, forServerId: serverId)

        let candidateRecord = VaultApproverRecord(
            brokerKeyId: "22222222222222222222222222222222",
            brokerPublicKeyB64: Data(repeating: 0x22, count: 1216).base64EncodedString(),
            approverId: "698bea63dc44a344663ff1429aea1084",
            publicKeyX963B64: Data(repeating: 0x04, count: 65).base64EncodedString(),
            sealedPrivateKeyData: Data([0x02]),
            biometryDomainState: Data([1, 2, 3]),
            label: "New iPhone",
            createdAt: Date(),
            invalidated: false
        )
        let candidate = VaultEnrollmentCandidate(
            record: candidateRecord,
            enrollmentCode: "S9XE-DTBP-95JH-E8RM",
            adminCommand: VaultApprovalCrypto.enrollmentAdminCommand(code: "S9XE-DTBP-95JH-E8RM")
        )
        try keyStore.savePendingEnrollmentCandidate(candidate, forServerId: serverId)

        let root = try await makeRoot()
        let api = try #require(root.coordinator.apiClient(for: serverId))
        let host = UIViewController()
        host.traitOverrides.appRootEnvironment = root
        let window = try show(host)
        defer { hide(window) }

        // 1. Showing enrollment with pending candidate displays full approverId; Cancel keeps old active pin.
        let sheet1 = VaultEnrollmentViewController(
            serverId: serverId,
            api: api,
            keyStore: keyStore,
            root: root,
            onComplete: {}
        )
        Router.present(sheet1, presentation: .sheet.inNavigation(), from: host)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.presentedViewController != nil && sheet1.isViewLoaded
        })
        sheet1.view.layoutIfNeeded()
        #expect(sheet1.copyText(of: .expectedApproverId) == "Approver enrolled: 698bea63dc44a344663ff1429aea1084")
        #expect(sheet1.sections().map(\.id) == [.requirements, .adminAccount, .code, .confirm, .enrollment])
        #expect(sheet1.sections().contains { $0.id == .confirm && $0.items == [.expectedApproverId, .confirmEnrolled] })

        sheet1.cancelEnrollment()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.presentedViewController == nil
        })
        #expect(keyStore.pendingEnrollmentCandidate(forServerId: serverId) == nil)
        #expect(keyStore.keyHealth(forServerId: serverId) == .active(existingActive))

        // 2. Saving pending candidate again and confirming promotes candidateRecord to active,
        // shows the green confirmed state, and Done dismisses the sheet.
        try keyStore.savePendingEnrollmentCandidate(candidate, forServerId: serverId)
        let sheet2 = VaultEnrollmentViewController(
            serverId: serverId,
            api: api,
            keyStore: keyStore,
            root: root,
            onComplete: {}
        )
        Router.present(sheet2, presentation: .sheet.inNavigation(), from: host)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.presentedViewController != nil && sheet2.isViewLoaded
        })
        sheet2.confirmEnrollment()
        #expect(keyStore.pendingEnrollmentCandidate(forServerId: serverId) == nil)
        #expect(keyStore.keyHealth(forServerId: serverId) == .active(candidateRecord))
        #expect(sheet2.sections().map(\.id) == [.confirmed, .finish])
        #expect(sheet2.copyText(of: .confirmedStatus) == "Approver enrolled: 698bea63dc44a344663ff1429aea1084")
        #expect(host.presentedViewController != nil)

        sheet2.finishEnrollment()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.presentedViewController == nil
        })
    }

    @Test("tapping a waiting route with a pendingApprovalId opens it instead of creating a duplicate")
    func waitingRouteReusesExistingPendingApproval() async throws {
        guard VaultApproverKeyStore.isPlatformSupported else { return }
        let brokerKeyId = "2e816deebcd76c5c80d0cd2d17447887"
        let storage = PageInMemoryApproverStorage()
        let keyStore = VaultApproverKeyStore(
            storage: storage,
            isEnclaveAvailable: { true },
            biometryProbe: { .available(Data([1, 2, 3])) }
        )
        let record = VaultApproverRecord(
            brokerKeyId: brokerKeyId,
            brokerPublicKeyB64: Data(repeating: 0x42, count: 1216).base64EncodedString(),
            approverId: "698bea63dc44a344663ff1429aea1084",
            publicKeyX963B64: Data(repeating: 0x04, count: 65).base64EncodedString(),
            sealedPrivateKeyData: Data([0x01]),
            biometryDomainState: Data([1, 2, 3]),
            label: "Owner iPhone",
            createdAt: Date(),
            invalidated: false
        )
        try storage.saveRecord(record)
        try storage.saveBrokerKeyId(brokerKeyId, forServerId: serverId)

        let existingPayload = try JSONSerialization.data(withJSONObject: [
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": brokerKeyId,
            "id": "appr-existing-route",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "route_add",
            "display": [
                "title": "Approve provider route",
                "rows": [
                    ["label": "Provider", "value": "mistral"],
                    ["label": "Origin", "value": "https://mistral-gateway.example.com"],
                ],
            ],
        ]).base64EncodedString()
        let createdPayload = try JSONSerialization.data(withJSONObject: [
            "v": 1,
            "type": "oppi-vault-approval",
            "broker": brokerKeyId,
            "id": "appr-created-route",
            "issuedAt": 1_800_000_000_000.0,
            "expiresAt": 1_800_000_600_000.0,
            "action": "route_add",
            "display": [
                "title": "Approve provider route",
                "rows": [
                    ["label": "Provider", "value": "openai"],
                    ["label": "Origin", "value": "https://openai-gateway.example.com"],
                ],
            ],
        ]).base64EncodedString()

        let vaultStatus = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            providers: [],
            routes: [],
            waitingRoutes: [
                VaultWaitingRouteStatus(
                    waitingKey: "wk-existing",
                    pendingApprovalId: "appr-existing-route",
                    providerId: "mistral",
                    origin: "https://mistral-gateway.example.com",
                    method: "POST",
                    path: "/v1/chat/completions",
                    approvalCommand: "sudo oppi-vault-admin route add"
                ),
                VaultWaitingRouteStatus(
                    waitingKey: "wk-fresh",
                    providerId: "openai",
                    origin: "https://openai-gateway.example.com",
                    method: "POST",
                    path: "/v1/responses",
                    approvalCommand: "sudo oppi-vault-admin route add"
                ),
            ],
            approverCount: 1,
            approvalsGated: true,
            pendingApprovalCount: 1
        )
        let answers = ProviderHostAnswers(
            providers: [provider("anthropic", name: "Anthropic", authenticated: true)],
            vaultStatus: vaultStatus,
            vaultApprovals: [VaultPendingApproval(id: "appr-existing-route", payloadB64: existingPayload)]
        )
        answers.routeApprovalHandler = { waitingKey in
            #expect(waitingKey == "wk-fresh")
            return .pending(id: "appr-created-route", payloadB64: createdPayload)
        }
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }
        let root = try await makeRoot()
        let page = ModelProvidersViewController(
            target: ModelProvidersNavTarget(serverId: serverId),
            root: root,
            keyStore: keyStore
        )
        let window = try show(page)
        defer { hide(window) }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.vaultWaitingRoute("wk-existing"))
                && page.shownItems.contains(.vaultWaitingRoute("wk-fresh"))
        })

        // 1. Tapping a waiting route with an existing pendingApprovalId opens that approval without POSTing.
        if let indexPath = page.indexPath(for: .vaultWaitingRoute("wk-existing")) {
            page.collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
        }
        var existingControl: UIControl?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            existingControl = Self.view(
                withIdentifier: "server.modelProviders.vault.waitingRoute.wk-existing",
                in: page.view
            ) as? UIControl
            return existingControl != nil
        })
        try #require(existingControl).sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            let nav = page.presentedViewController as? UINavigationController
            return nav?.topViewController is VaultApprovalDetailViewController
        })
        #expect(answers.routeApprovalRequests == 0)

        page.dismiss(animated: false)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.presentedViewController == nil
        })

        // 2. Tapping a waiting route without pendingApprovalId creates a new route approval request.
        if let indexPath = page.indexPath(for: .vaultWaitingRoute("wk-fresh")) {
            page.collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
        }
        var freshControl: UIControl?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            freshControl = Self.view(
                withIdentifier: "server.modelProviders.vault.waitingRoute.wk-fresh",
                in: page.view
            ) as? UIControl
            return freshControl != nil
        })
        try #require(freshControl).sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            let nav = page.presentedViewController as? UINavigationController
            return nav?.topViewController is VaultApprovalDetailViewController
                && answers.routeApprovalRequests == 1
        })
    }

    /// Opens Add Provider over `page` once its providers loaded, and returns `providerId`'s Connect there.
    private func connectButtonInAddProvider(
        _ providerId: String,
        on page: ModelProvidersViewController
    ) async throws -> UIButton {
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.addProvider)
        })
        page.presentAddProvider()
        var button: UIButton?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            let nav = page.presentedViewController as? UINavigationController
            guard let sheet = nav?.topViewController as? ModelProviderAddViewController else { return false }
            sheet.view.layoutIfNeeded()
            button = Self.view(withIdentifier: "server.modelProviders.\(providerId).connect", in: sheet.view) as? UIButton
            return button != nil
        })
        return try #require(button)
    }

    private func show(_ screen: UIViewController) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        return window
    }

    private func hide(_ window: UIWindow) {
        hideTestWindow(window)
        window.rootViewController = nil
    }

    private static func view(withIdentifier identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        for subview in view.subviews {
            if let found = Self.view(withIdentifier: identifier, in: subview) { return found }
        }
        return nil
    }

    private static func textField(withIdentifier identifier: String, in view: UIView) -> UITextField? {
        if let field = view as? UITextField, field.accessibilityIdentifier == identifier { return field }
        for subview in view.subviews {
            if let found = textField(withIdentifier: identifier, in: subview) { return found }
        }
        return nil
    }

    private static func isEffectivelyVisible(_ view: UIView) -> Bool {
        var cursor: UIView? = view
        while let current = cursor {
            if current.isHidden || current.alpha < 0.01 { return false }
            cursor = current.superview
        }
        return true
    }

    private static func visibleSpinners(in view: UIView) -> [UIActivityIndicatorView] {
        guard !view.isHidden, view.alpha >= 0.01 else { return [] }
        var result: [UIActivityIndicatorView] = []
        if let spinner = view as? UIActivityIndicatorView,
           spinner.isAnimating || !spinner.hidesWhenStopped {
            result.append(spinner)
        }
        for subview in view.subviews {
            result.append(contentsOf: visibleSpinners(in: subview))
        }
        return result
    }

    @Test("Add Provider offers a custom endpoint, and the page lists one as its endpoint, only when the host advertises capabilities.customEndpoints")
    func customEndpointsSectionFollowsHostCapability() async throws {
        let customEndpoint = ModelEndpoint(
            id: "mac-studio-omlx",
            name: "Mac Studio oMLX",
            api: .openAICompletions,
            baseUrl: "https://mac-studio.example.ts.net:8444/v1",
            models: [ModelEndpointModel(id: "qwen4-35b-a3b")],
            hasApiKey: false,
            destination: ModelDestination(kind: .network, name: "mac-studio.example.ts.net")
        )
        let answers = ProviderHostAnswers(
            providers: [
                provider("anthropic", name: "Anthropic", authenticated: false),
                provider(
                    "mac-studio-omlx",
                    name: "Mac Studio oMLX",
                    authenticated: true,
                    destination: ModelDestination(kind: .network, name: "mac-studio.example.ts.net")
                ),
            ],
            endpoints: [customEndpoint]
        )
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }

        // Without capabilities.customEndpoints, the endpoint is a plain provider, Add Provider has no
        // custom endpoint, and /model-endpoints is not called.
        let root = try await makeRoot()
        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
        let window = try show(page)
        defer { hide(window) }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.provider("mac-studio-omlx")) && page.shownItems.contains(.addProvider)
        })
        #expect(!page.shownItems.contains(.provider("anthropic")), "a provider not connected waits in Add Provider")
        #expect(answers.endpointListRequests == 0)
        page.presentAddProvider()
        var sheet: ModelProviderAddViewController?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            sheet = (page.presentedViewController as? UINavigationController)?.topViewController as? ModelProviderAddViewController
            return sheet?.shownItems.contains(.provider("anthropic")) == true
        })
        #expect(sheet?.shownItems.contains(.customEndpoint) == false)
        page.dismiss(animated: false)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { page.presentedViewController == nil })

        // Advertising capabilities.customEndpoints lists the endpoint once, as its endpoint row under
        // Connected (not again as a provider), with its destination subtitle, and Add Provider offers one.
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.customEndpoints = ServerInfo.CustomEndpointsCapability(
            version: 1,
            apis: ["openai-completions", "anthropic-messages"]
        )
        page.setNeedsUpdateProperties()

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.items(in: .connected).contains(.customEndpoint("mac-studio-omlx"))
        })
        #expect(!page.shownItems.contains(.provider("mac-studio-omlx")), "custom endpoint must not be duplicated in Connected")
        #expect(answers.endpointListRequests >= 1)

        page.view.layoutIfNeeded()
        let destLabel = Self.view(withIdentifier: "server.modelProviders.mac-studio-omlx.destination", in: page.view) as? UILabel
        #expect(destLabel?.text == "Your network: mac-studio.example.ts.net")

        page.presentAddProvider()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            sheet = (page.presentedViewController as? UINavigationController)?.topViewController as? ModelProviderAddViewController
            return sheet?.shownItems.contains(.customEndpoint) == true
        })
    }

    @Test("Custom endpoint editor validates URL host policy, probes models, and saves")
    func customEndpointEditorValidatesProbesAndSaves() async throws {
        let root = try await makeRoot()
        var savedPayloads: [ModelEndpointEditorViewController.SavePayload] = []
        var probedRequests: [ProbeModelEndpointRequest] = []

        // 1. Disallowed plain HTTP LAN address shows refusal and disables Save.
        let refusedEditor = ModelEndpointEditorViewController(
            initialDraft: .init(
                name: "LAN Box",
                api: .openAICompletions,
                baseUrl: "http://192.168.1.20:8444/v1",
                modelIds: ["qwen4-35b-a3b"]
            ),
            root: root,
            onProbe: { _ in
                Issue.record("Probe should be disabled for disallowed plain HTTP URL")
                return ProbeModelEndpointResponse(modelIds: [], destination: ModelDestination(kind: .cloud, name: "192.168.1.20"))
            },
            onSave: { savedPayloads.append($0) }
        )
        let refusedWindow = try show(refusedEditor)
        defer { hide(refusedWindow) }
        refusedEditor.view.layoutIfNeeded()
        #expect(refusedEditor.shownItems.contains(.urlError))
        #expect(refusedEditor.navigationItem.rightBarButtonItem?.isEnabled == false)

        // 2. Valid Tailscale HTTPS endpoint shows destination preview, probes models, and saves cleanly.
        let validEditor = ModelEndpointEditorViewController(
            initialDraft: .init(
                name: "Mac Studio oMLX",
                api: .openAICompletions,
                baseUrl: "https://mac-studio.example.ts.net:8444/v1",
                compatJSON: #"{"thinkingFormat":"chat-template","maxTokensField":"max_tokens"}"#
            ),
            root: root,
            onProbe: { request in
                probedRequests.append(request)
                return ProbeModelEndpointResponse(
                    modelIds: ["qwen4-35b-a3b"],
                    destination: ModelDestination(kind: .network, name: "mac-studio.example.ts.net")
                )
            },
            onSave: { savedPayloads.append($0) }
        )
        let validWindow = try show(validEditor)
        defer { hide(validWindow) }
        validEditor.view.layoutIfNeeded()
        #expect(validEditor.shownItems.contains(.urlDestination))
        #expect(!validEditor.shownItems.contains(.urlError))
        // Save is disabled until at least one model ID is present.
        #expect(validEditor.navigationItem.rightBarButtonItem?.isEnabled == false)

        // API-key field must offer Passwords AutoFill (.password) with secure entry.
        let apiKeyIndex = try #require(validEditor.indexPath(for: .apiKey))
        validEditor.collectionView.scrollToItem(at: apiKeyIndex, at: .centeredVertically, animated: false)
        validEditor.collectionView.layoutIfNeeded()
        let apiKeyField = try #require(
            Self.textField(withIdentifier: "server.modelEndpoints.editor.apiKey", in: validEditor.view)
        )
        #expect(apiKeyField.isSecureTextEntry)
        #expect(apiKeyField.textContentType == .password, "Custom endpoint API-key field must offer Passwords AutoFill")

        // Trigger Fetch Models button row.
        let fetchIndex = try #require(validEditor.indexPath(for: .fetchModels))
        validEditor.collectionView.scrollToItem(at: fetchIndex, at: .centeredVertically, animated: false)
        validEditor.collectionView.layoutIfNeeded()
        let fetchCell = try #require(validEditor.collectionView.cellForItem(at: fetchIndex) as? SidebarListCell)
        fetchCell.element.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            validEditor.shownItems.contains(.model("qwen4-35b-a3b"))
                && validEditor.navigationItem.rightBarButtonItem?.isEnabled == true
        })
        #expect(probedRequests.count == 1)
        #expect(probedRequests.first?.baseUrl == "https://mac-studio.example.ts.net:8444/v1")

        // Trigger Save.
        let saveButton = try #require(validEditor.navigationItem.rightBarButtonItem)
        saveButton.primaryAction?.performWithSender(nil, target: nil)
        #expect(savedPayloads.count == 1)
        let payload = try #require(savedPayloads.first)
        #expect(payload.id == "mac-studio-omlx")
        #expect(payload.request.api == .openAICompletions)
        #expect(payload.request.models.map(\.id) == ["qwen4-35b-a3b"])
        #expect(payload.request.compat?["maxTokensField"] == .string("max_tokens"))
        #expect(payload.apiKey == nil)
    }

    @Test("Host change on PUT and DELETE revoke AI-sharing consent for the endpoint")
    func customEndpointHostChangeAndDeleteRevokeAISharingConsent() async throws {
        let suiteName = "oppi.tests.consent.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let consent = AISharingConsent(defaults: defaults)

        let customEndpoint = ModelEndpoint(
            id: "mac-studio-omlx",
            name: "Mac Studio oMLX",
            api: .openAICompletions,
            baseUrl: "http://100.64.1.2:8444/v1",
            models: [ModelEndpointModel(id: "qwen4-35b-a3b")],
            hasApiKey: false,
            destination: ModelDestination(kind: .network, name: "100.64.1.2")
        )
        let answers = ProviderHostAnswers(
            providers: [
                provider(
                    "mac-studio-omlx",
                    name: "Mac Studio oMLX",
                    authenticated: true,
                    destination: ModelDestination(kind: .network, name: "100.64.1.2")
                ),
            ],
            endpoints: [customEndpoint]
        )
        let routes = Self.useAnswers(["ready-server.test": answers])
        defer { routes.end() }

        let deviceServerId = DeviceHostIdentity.serverId
        let root = try await makeTestAppRoot(readyServers: [
            TestReadyServer(
                id: deviceServerId,
                name: "This iPhone",
                host: "ready-server.test",
                client: makeTestURLProtocolClient(host: "ready-server.test")
            ),
        ])
        let connection = try #require(root.coordinator.connection(for: deviceServerId))
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.customEndpoints = ServerInfo.CustomEndpointsCapability(
            version: 1,
            apis: ["openai-completions", "anthropic-messages"]
        )

        let recipient = try #require(AISharingConsent.Recipient.modelProvider("mac-studio-omlx"))
        consent.grant(recipient, serverId: deviceServerId)
        #expect(consent.isGranted(recipient, serverId: deviceServerId))

        let page = ModelProvidersViewController(
            target: ModelProvidersNavTarget(serverId: deviceServerId),
            root: root,
            aiConsent: consent
        )
        let window = try show(page)
        defer { hide(window) }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.customEndpoint("mac-studio-omlx"))
        })

        // Same-host update keeps consent intact.
        page.saveCustomEndpoint(.init(
            id: "mac-studio-omlx",
            request: PutModelEndpointRequest(
                name: "Mac Studio oMLX",
                api: .openAICompletions,
                baseUrl: "http://100.64.1.2:8444/v2",
                models: [ModelEndpointModel(id: "qwen4-35b-a3b")]
            ),
            apiKey: nil
        ))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            answers.putEndpointRequests == 1
        })
        #expect(consent.isGranted(recipient, serverId: deviceServerId))

        // Host change revokes consent for (DeviceHostIdentity.serverId, endpoint id).
        page.saveCustomEndpoint(.init(
            id: "mac-studio-omlx",
            request: PutModelEndpointRequest(
                name: "Cloud Endpoint",
                api: .openAICompletions,
                baseUrl: "https://api.some-cloud.example/v1",
                models: [ModelEndpointModel(id: "qwen4-35b-a3b")]
            ),
            apiKey: nil
        ))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            !consent.isGranted(recipient, serverId: deviceServerId)
        })

        // Re-grant consent, then DELETE endpoint -> consent is revoked again.
        consent.grant(recipient, serverId: deviceServerId)
        #expect(consent.isGranted(recipient, serverId: deviceServerId))
        page.deleteCustomEndpoint(customEndpoint, dismissEditor: false)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            !consent.isGranted(recipient, serverId: deviceServerId)
        })
    }

    private static func describeSpinner(_ spinner: UIActivityIndicatorView) -> String {
        var chain: [String] = []
        var cursor: UIView? = spinner
        while let current = cursor {
            let name = String(describing: type(of: current))
            chain.append("\(name)(hidden=\(current.isHidden),alpha=\(current.alpha),frame=\(current.frame))")
            cursor = current.superview
        }
        return "animating=\(spinner.isAnimating) chain=[\(chain.prefix(6).joined(separator: " -> "))]"
    }

    private static func textView(withIdentifier identifier: String, in view: UIView) -> UITextView? {
        if let textView = view as? UITextView, textView.accessibilityIdentifier == identifier { return textView }
        for subview in view.subviews {
            if let found = textView(withIdentifier: identifier, in: subview) { return found }
        }
        return nil
    }
}

/// A sign-in client no test in this file lets a call through.
private final class RefusingProviderAuthClient: ProviderAuthFlowClient, @unchecked Sendable {
    func getProviderAuthFlow(flowId: String) async throws -> ProviderAuthFlowSnapshot {
        throw APIError.invalidResponse
    }

    func submitProviderAuthPromptResponse(flowId: String, value: String) async throws -> ProviderAuthFlowSnapshot {
        throw APIError.invalidResponse
    }

    func submitProviderAuthManualCode(flowId: String, input: String) async throws -> ProviderAuthFlowSnapshot {
        throw APIError.invalidResponse
    }

    func cancelProviderAuthFlow(flowId: String, reason: String?) async throws -> ProviderAuthFlowSnapshot {
        throw APIError.invalidResponse
    }
}

private final class PageInMemoryApproverStorage: VaultApproverRecordStorage, Sendable {
    private struct State: Sendable {
        var records: [String: VaultApproverRecord] = [:]
        var serverLinks: [String: String] = [:]
        var pendingCandidates: [String: VaultEnrollmentCandidate] = [:]
    }

    private let state = Mutex<State>(State())

    func loadRecord(forBrokerKeyId brokerKeyId: String) throws -> VaultApproverRecord? {
        state.withLock { $0.records[brokerKeyId] }
    }

    func saveRecord(_ record: VaultApproverRecord) throws {
        state.withLock { $0.records[record.brokerKeyId] = record }
    }

    func deleteRecord(forBrokerKeyId brokerKeyId: String) throws {
        state.withLock { _ = $0.records.removeValue(forKey: brokerKeyId) }
    }

    func loadBrokerKeyId(forServerId serverId: String) throws -> String? {
        state.withLock { $0.serverLinks[serverId] }
    }

    func saveBrokerKeyId(_ brokerKeyId: String, forServerId serverId: String) throws {
        state.withLock { $0.serverLinks[serverId] = brokerKeyId }
    }

    func deleteBrokerKeyId(forServerId serverId: String) throws {
        state.withLock { _ = $0.serverLinks.removeValue(forKey: serverId) }
    }

    func loadPendingCandidate(forServerId serverId: String) throws -> VaultEnrollmentCandidate? {
        state.withLock { $0.pendingCandidates[serverId] }
    }

    func savePendingCandidate(_ candidate: VaultEnrollmentCandidate, forServerId serverId: String) throws {
        state.withLock { $0.pendingCandidates[serverId] = candidate }
    }

    func deletePendingCandidate(forServerId serverId: String) throws {
        state.withLock { _ = $0.pendingCandidates.removeValue(forKey: serverId) }
    }
}

/// What one host's provider routes answer: the status rows and the quota windows,
/// with a usage read that can be made to fail the way an expired quota token's
/// does. Counts the status requests, so a test can tell the one a reload sent
/// from one it did not.
private final class ProviderHostAnswers: @unchecked Sendable {
    enum SealedPutAnswer: Sendable {
        case pending(id: String, payloadB64: String)
        case error(status: Int, message: String)
    }

    private struct Envelope<Value: Encodable>: Encodable { let providers: Value }
    private struct OKResponse: Encodable { let ok: Bool }
    private struct SetAPIKeyBody: Decodable { let providerId: String?; let key: String? }
    private struct SealedPutBody: Decodable { let providerId: String; let enc: String; let ct: String }
    private struct RequestRouteApprovalBody: Decodable { let waitingKey: String }
    private struct SealedPutResponse: Encodable { let pendingApproval: String; let payloadB64: String }

    private var providers: [ProviderAuthProviderStatus]
    private var endpoints: [ModelEndpoint]
    private let quotas: ProviderQuotasInfo
    private let vaultStatus: VaultStatus?
    private let vaultApprovals: [VaultPendingApproval]
    private let lock = NSLock()
    private var statusCount = 0
    private var statusQueryLog: [String?] = []
    private var vaultStatusCount = 0
    private var endpointsCount = 0
    private var putEndpointsCount = 0
    private var deleteEndpointsCount = 0
    private var plaintextAPIKeyCount = 0
    private var sealedPutCount = 0
    private var routeApprovalCount = 0
    private var cancelsNextStatus = false
    private var holdsAPIKeySave = false
    private var heldAPIKeySaves: [@Sendable () -> Void] = []

    var sealedPutHandler: (@Sendable (String, String, String) throws -> SealedPutAnswer)?
    var routeApprovalHandler: (@Sendable (String) throws -> SealedPutAnswer)?

    init(
        providers: [ProviderAuthProviderStatus],
        endpoints: [ModelEndpoint] = [],
        quotas: ProviderQuotasInfo = ProviderQuotasInfo(providers: [], fetchedAt: 0),
        vaultStatus: VaultStatus? = nil,
        vaultApprovals: [VaultPendingApproval] = []
    ) {
        self.providers = providers
        self.endpoints = endpoints
        self.quotas = quotas
        self.vaultStatus = vaultStatus
        self.vaultApprovals = vaultApprovals
    }

    var statusRequests: Int { lock.withLock { statusCount } }
    /// The query of every `/provider-auth/status` read, in order.
    var statusQueries: [String?] { lock.withLock { statusQueryLog } }
    var vaultStatusRequests: Int { lock.withLock { vaultStatusCount } }
    var endpointListRequests: Int { lock.withLock { endpointsCount } }
    var putEndpointRequests: Int { lock.withLock { putEndpointsCount } }
    var deleteEndpointRequests: Int { lock.withLock { deleteEndpointsCount } }
    var plaintextAPIKeyRequests: Int { lock.withLock { plaintextAPIKeyCount } }
    var sealedPutRequests: Int { lock.withLock { sealedPutCount } }
    var routeApprovalRequests: Int { lock.withLock { routeApprovalCount } }

    /// Ends the next usage read as a cancel instead of answering it.
    func cancelNextStatusRequest() { lock.withLock { cancelsNextStatus = true } }

    /// Keeps `PUT /provider-auth/api-key` unanswered until `releaseAPIKeySave()`.
    func holdAPIKeySave() { lock.withLock { holdsAPIKeySave = true } }
    func releaseAPIKeySave() {
        let waiting = lock.withLock {
            holdsAPIKeySave = false
            defer { heldAPIKeySaves = [] }
            return heldAPIKeySaves
        }
        for resume in waiting { resume() }
    }

    /// Fails `/provider-auth/status` with HTTP 500 (e.g. when a vault broker is down).
    var failStatus = false

    /// Fails the next usage reads instead of answering them.
    var failQuotas = false

    private var holdsQuotas = false
    private var heldQuotaReads: [@Sendable () -> Void] = []

    /// Keeps usage reads unanswered until `releaseQuotas()`.
    func holdQuotas() { lock.withLock { holdsQuotas = true } }
    func releaseQuotas() {
        let waiting = lock.withLock {
            holdsQuotas = false
            defer { heldQuotaReads = [] }
            return heldQuotaReads
        }
        for resume in waiting { resume() }
    }

    func answer(for request: URLRequest) throws -> (Data, HTTPURLResponse)? {
        switch request.url?.path {
        case let path? where path.hasSuffix("/provider-auth/api-key"):
            lock.withLock { plaintextAPIKeyCount += 1 }
            if lock.withLock({ holdsAPIKeySave }) {
                throw TestURLProtocol.Held { [self] resume in
                    let now = lock.withLock {
                        if holdsAPIKeySave { heldAPIKeySaves.append(resume) }
                        return !holdsAPIKeySave
                    }
                    if now { resume() }
                }
            }
            if let body = Self.bodyData(from: request),
               let decoded = try? JSONDecoder().decode(SetAPIKeyBody.self, from: body),
               let providerId = decoded.providerId {
                lock.withLock {
                    providers = providers.map { existing in
                        guard existing.id == providerId else { return existing }
                        return ProviderAuthProviderStatus(
                            id: existing.id,
                            name: existing.name,
                            supportsApiKey: existing.supportsApiKey,
                            oauth: existing.oauth,
                            authenticated: true,
                            credentialType: .apiKey,
                            expiresAt: nil,
                            maskedKey: nil,
                            destination: existing.destination
                        )
                    }
                }
            }
            return try mockJSONResponse(encoding: OKResponse(ok: true), for: request)
        case let path? where path.hasSuffix("/provider-auth/status"):
            let (cancels, snapshot) = lock.withLock {
                statusCount += 1
                statusQueryLog.append(request.url?.query)
                defer { cancelsNextStatus = false }
                return (cancelsNextStatus, providers)
            }
            if cancels { throw URLError(.cancelled) }
            if failStatus {
                return try mockJSONResponse(status: 500, json: #"{"error":"Credential vault unavailable"}"#, for: request)
            }
            return try mockJSONResponse(encoding: Envelope(providers: snapshot), for: request)
        case let path? where path.hasSuffix("/vault/approvals/route"):
            lock.withLock { routeApprovalCount += 1 }
            guard let body = Self.bodyData(from: request),
                  let decoded = try? JSONDecoder().decode(RequestRouteApprovalBody.self, from: body),
                  let handler = routeApprovalHandler else {
                return try mockJSONResponse(status: 500, json: #"{"error":"Unexpected route approval"}"#, for: request)
            }
            switch try handler(decoded.waitingKey) {
            case let .pending(id, payloadB64):
                return try mockJSONResponse(
                    status: 201,
                    encoding: SealedPutResponse(pendingApproval: id, payloadB64: payloadB64),
                    for: request
                )
            case let .error(status, message):
                let encoded = try JSONEncoder().encode(["error": message])
                let json = String(data: encoded, encoding: .utf8) ?? #"{"error":"error"}"#
                return try mockJSONResponse(status: status, json: json, for: request)
            }
        case let path? where path.hasSuffix("/vault/approvals"):
            return try mockJSONResponse(
                encoding: VaultApprovalsResponse(approvals: vaultApprovals),
                for: request
            )
        case let path? where path.hasSuffix("/vault/sealed-put"):
            lock.withLock { sealedPutCount += 1 }
            guard let body = Self.bodyData(from: request),
                  let decoded = try? JSONDecoder().decode(SealedPutBody.self, from: body),
                  let handler = sealedPutHandler else {
                return try mockJSONResponse(status: 500, json: #"{"error":"Unexpected sealed-put"}"#, for: request)
            }
            switch try handler(decoded.providerId, decoded.enc, decoded.ct) {
            case let .pending(id, payloadB64):
                return try mockJSONResponse(
                    status: 201,
                    encoding: SealedPutResponse(pendingApproval: id, payloadB64: payloadB64),
                    for: request
                )
            case let .error(status, message):
                let encoded = try JSONEncoder().encode(["error": message])
                let json = String(data: encoded, encoding: .utf8) ?? #"{"error":"error"}"#
                return try mockJSONResponse(status: status, json: json, for: request)
            }
        case let path? where path.hasSuffix("/vault/status"):
            lock.withLock { vaultStatusCount += 1 }
            if let vaultStatus {
                return try mockJSONResponse(encoding: vaultStatus, for: request)
            }
            return try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
        case let path? where path.hasSuffix("/model-endpoints"):
            let snapshot = lock.withLock {
                endpointsCount += 1
                return endpoints
            }
            return try mockJSONResponse(encoding: ModelEndpointsListResponse(endpoints: snapshot), for: request)
        case let path? where path.contains("/model-endpoints/"):
            let id = String(path.split(separator: "/").last ?? "")
            if request.httpMethod == "PUT",
               let body = Self.bodyData(from: request),
               let decoded = try? JSONDecoder().decode(PutModelEndpointRequest.self, from: body) {
                let updated = ModelEndpoint(
                    id: id,
                    name: decoded.name,
                    api: decoded.api,
                    baseUrl: decoded.baseUrl,
                    models: decoded.models,
                    compat: decoded.compat,
                    hasApiKey: false,
                    destination: StoredModelEndpoint.destination(forBaseURL: decoded.baseUrl)
                )
                lock.withLock {
                    putEndpointsCount += 1
                    endpoints.removeAll { $0.id == id }
                    endpoints.append(updated)
                }
                return try mockJSONResponse(encoding: ModelEndpointResponse(endpoint: updated), for: request)
            }
            if request.httpMethod == "DELETE" {
                lock.withLock {
                    deleteEndpointsCount += 1
                    endpoints.removeAll { $0.id == id }
                }
                return try mockJSONResponse(encoding: OKResponse(ok: true), for: request)
            }
            return nil
        case let path? where path.hasSuffix("/server/provider-quotas"):
            // Held reads wait off the URLSession thread, which the status read needs.
            if lock.withLock({ holdsQuotas }) {
                throw TestURLProtocol.Held { [self] resume in
                    let now = lock.withLock {
                        if holdsQuotas { heldQuotaReads.append(resume) }
                        return !holdsQuotas
                    }
                    if now { resume() }
                }
            }
            if failQuotas { throw URLError(.badServerResponse) }
            return try mockJSONResponse(encoding: quotas, for: request)
        default:
            return nil
        }
    }

    private static func bodyData(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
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
}
