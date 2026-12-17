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

    @Test("provider rows render destination subtitles driven by protocol metadata")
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
                    authenticated: false,
                    destination: ModelDestination(
                        kind: .cloud,
                        name: "OpenRouter",
                        forwardsTo: .modelHost
                    )
                ),
                provider(
                    "gateway",
                    name: "Work Gateway",
                    authenticated: false,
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
                    authenticated: false,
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
            destinationLabelText("anthropic") == "Cloud service"
                && destinationLabelText("openrouter") == "Cloud service · forwards to the model's provider"
                && destinationLabelText("gateway") == "Cloud service: Acme AI"
                && destinationLabelText("omlx") == "This server"
        }, "connected and available provider rows should display structured destination labels")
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

    @Test("saving an API key clears the row spinner and reveals usage after moving the provider to Connected")
    func savingAPIKeyClearsRowSpinnerAfterReload() async throws {
        // Test both an immediate save (like on-device host, where save completes mid-animation)
        // and a held save (where the row enters `.busy` visibly before moving to Connected).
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
                return Self.view(withIdentifier: "server.modelProviders.openrouter.connect", in: page.view) != nil
                    && Self.view(withIdentifier: "provider.quota.anthropic.status", in: page.view) != nil
            }, "OpenRouter appears under Available and Anthropic is Connected (holdSave=\(holdSave))")

            let connectButton = try #require(
                Self.view(withIdentifier: "server.modelProviders.openrouter.connect", in: page.view) as? UIButton
            )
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
                    page.view.layoutIfNeeded()
                    return !Self.visibleSpinners(in: page.view).isEmpty
                }, "row should show a visible spinner while API key save is in flight")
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
            // the destination label widened to match other Connected rows (not stuck at Connect width).
            try await Task.sleep(for: .milliseconds(250))
            page.view.layoutIfNeeded()
            let spinners = Self.visibleSpinners(in: page.view)
            let summary = spinners.map { Self.describeSpinner($0) }.joined(separator: "; ")
            #expect(spinners.isEmpty, "no visible spinner should remain after saving an API key (holdSave=\(holdSave)): \(summary)")

            let anthropicDestLabel = try #require(
                Self.view(withIdentifier: "server.modelProviders.anthropic.destination", in: page.view) as? UILabel
            )
            let openRouterDestLabel = try #require(
                Self.view(withIdentifier: "server.modelProviders.openrouter.destination", in: page.view) as? UILabel
            )
            #expect(
                abs(openRouterDestLabel.bounds.width - anthropicDestLabel.bounds.width) <= 1.0,
                "Moved provider row must match Connected destination width: openrouter=\(openRouterDestLabel.bounds.width) anthropic=\(anthropicDestLabel.bounds.width)"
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
        let root = try await makeTestAppRoot(readyServers: [
            TestReadyServer(
                id: "vault-first", name: "Vault Server", host: "vault-server.test",
                client: makeTestURLProtocolClient(host: "vault-server.test")
            ),
            TestReadyServer(
                id: "legacy-second", name: "Legacy Server", host: "legacy-server.test",
                client: makeTestURLProtocolClient(host: "legacy-server.test")
            ),
        ])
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

    @Test("Add Endpoint shows only when host advertises capabilities.customEndpoints")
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

        // Without capabilities.customEndpoints, Add Endpoint is absent and /model-endpoints is not called.
        let root = try await makeRoot()
        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
        let window = try show(page)
        defer { hide(window) }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.provider("anthropic"))
        })
        #expect(!page.shownItems.contains(.addEndpoint))
        #expect(answers.endpointListRequests == 0)

        // Advertising capabilities.customEndpoints reveals the section, lists the endpoint once
        // (not duplicated in Connected), and shows its destination subtitle.
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.customEndpoints = ServerInfo.CustomEndpointsCapability(
            version: 1,
            apis: ["openai-completions", "anthropic-messages"]
        )
        page.setNeedsUpdateProperties()

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.addEndpoint) && page.shownItems.contains(.customEndpoint("mac-studio-omlx"))
        })
        #expect(!page.shownItems.contains(.provider("mac-studio-omlx")), "custom endpoint must not be duplicated in Connected")
        #expect(answers.endpointListRequests >= 1)

        page.view.layoutIfNeeded()
        let destLabel = Self.view(withIdentifier: "server.modelProviders.mac-studio-omlx.destination", in: page.view) as? UILabel
        #expect(destLabel?.text == "Your network: mac-studio.example.ts.net")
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
    private let vaultStatus: VaultStatus?
    private let lock = NSLock()
    private var statusCount = 0
    private var endpointsCount = 0
    private var putEndpointsCount = 0
    private var deleteEndpointsCount = 0
    private var cancelsNextStatus = false
    private var holdsAPIKeySave = false
    private var heldAPIKeySaves: [@Sendable () -> Void] = []

    init(
        providers: [ProviderAuthProviderStatus],
        endpoints: [ModelEndpoint] = [],
        quotas: ProviderQuotasInfo = ProviderQuotasInfo(providers: [], fetchedAt: 0),
        vaultStatus: VaultStatus? = nil
    ) {
        self.providers = providers
        self.endpoints = endpoints
        self.quotas = quotas
        self.vaultStatus = vaultStatus
    }

    var statusRequests: Int { lock.withLock { statusCount } }
    var endpointListRequests: Int { lock.withLock { endpointsCount } }
    var putEndpointRequests: Int { lock.withLock { putEndpointsCount } }
    var deleteEndpointRequests: Int { lock.withLock { deleteEndpointsCount } }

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
                defer { cancelsNextStatus = false }
                return (cancelsNextStatus, providers)
            }
            if cancels { throw URLError(.cancelled) }
            if failStatus {
                return try mockJSONResponse(status: 500, json: #"{"error":"Credential vault unavailable"}"#, for: request)
            }
            return try mockJSONResponse(encoding: Envelope(providers: snapshot), for: request)
        case let path? where path.hasSuffix("/vault/status"):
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
