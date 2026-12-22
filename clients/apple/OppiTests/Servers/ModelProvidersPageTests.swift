import AuthenticationServices
import Foundation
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

    private func makeRoot() async throws -> AppRootEnvironment {
        try await makeTestAppRoot(
            readyServerId: serverId,
            apiClient: makeTestURLProtocolClient(host: "ready-server.test")
        )
    }

    /// Answers each host's provider routes, over the app's own refreshes; a route this test
    /// did not plan fails it, through the scope `useAnswers` returns.
    private static func useAnswers(_ hosts: [String: ProviderHostAnswers]) -> TestURLProtocol.RouteScope {
        TestURLProtocol.routeScope(mockPageRoutes { request in
            try hosts[request.url?.host ?? ""]?.answer(for: request)
        })
    }

    @Test("usage loads beside the providers, survives a failed reload, and a cancelled reload keeps the rows")
    func usageAndProviderReloadsKeepShownFacts() async throws {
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

        func usageFooter() -> String? {
            page.sections().first { $0.id == .connected }?.footer
        }
        func usageLine(_ id: String) -> String? {
            page.view.layoutIfNeeded()
            guard let row = Self.view(withIdentifier: "provider.quota.\(id).status", in: page.view), !row.isHidden
            else { return nil }
            return row.accessibilityLabel
        }

        // The providers show and the load ends while the usage read is still out.
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.provider("claude")) && !page.isLoading
        }, "the providers are shown and the load is over before the usage answers")
        #expect(usageFooter() == nil, "no usage is shown yet")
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
        let oldestDate = Date(timeIntervalSince1970: TimeInterval(oldest) / 1000)
        #expect(usageFooter() == "Usage as of \(oldestDate.formatted(date: .abbreviated, time: .shortened)).",
                "the footer dates the oldest reading on screen, not the reply")
        let shownFooter = try #require(usageFooter())

        // A reload that cannot read usage keeps the usage it already showed.
        let beforeFailure = answers.statusRequests
        answers.failQuotas = true
        page.setNeedsLoad()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { answers.statusRequests > beforeFailure })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            usageFooter() == shownFooter && page.shownItems.contains(.provider("claude"))
        }, "a failed usage read keeps the usage the page showed")

        // A request that ends as a cancel keeps the providers and reports no failure.
        answers.failQuotas = false
        let beforeCancel = answers.statusRequests
        answers.cancelNextStatusRequest()
        page.setNeedsLoad()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            answers.statusRequests == beforeCancel + 1
        }, "the next load asked the server")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            page.shownItems.contains(.provider("claude")) && !page.sections().contains { $0.id == .error }
        }, "a cancelled request keeps its providers and is not a failure")
        #expect(!page.isLoading, "the page is not left spinning")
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
            await Task.yield()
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

/// What one host's provider routes answer: the status rows and the quota windows,
/// with a usage read that can be made to fail the way an expired quota token's
/// does. Counts the status requests, so a test can tell the one a reload sent
/// from one it did not.
private final class ProviderHostAnswers: @unchecked Sendable {
    private struct Envelope<Value: Encodable>: Encodable { let providers: Value }
    private struct OKResponse: Encodable { let ok: Bool }
    private struct SetAPIKeyBody: Decodable { let providerId: String?; let key: String? }

    private var providers: [ProviderAuthProviderStatus]
    private var endpoints: [ModelEndpoint]
    private let quotas: ProviderQuotasInfo
    private let lock = NSLock()
    private var statusCount = 0
    private var statusQueryLog: [String?] = []
    private var endpointsCount = 0
    private var putEndpointsCount = 0
    private var deleteEndpointsCount = 0
    private var plaintextAPIKeyCount = 0
    private var cancelsNextStatus = false
    private var holdsAPIKeySave = false
    private var heldAPIKeySaves: [@Sendable () -> Void] = []

    init(
        providers: [ProviderAuthProviderStatus],
        endpoints: [ModelEndpoint] = [],
        quotas: ProviderQuotasInfo = ProviderQuotasInfo(providers: [], fetchedAt: 0)
    ) {
        self.providers = providers
        self.endpoints = endpoints
        self.quotas = quotas
    }

    var statusRequests: Int { lock.withLock { statusCount } }
    /// The query of every `/provider-auth/status` read, in order.
    var statusQueries: [String?] { lock.withLock { statusQueryLog } }
    var endpointListRequests: Int { lock.withLock { endpointsCount } }
    var putEndpointRequests: Int { lock.withLock { putEndpointsCount } }
    var deleteEndpointRequests: Int { lock.withLock { deleteEndpointsCount } }
    var plaintextAPIKeyRequests: Int { lock.withLock { plaintextAPIKeyCount } }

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
            return try mockJSONResponse(encoding: Envelope(providers: snapshot), for: request)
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
