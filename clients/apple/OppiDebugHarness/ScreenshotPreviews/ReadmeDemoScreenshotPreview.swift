#if DEBUG
import Observation
import UIKit

/// The README's `docs/demo/session-combined.webp` and `server-combined.webp`
/// panels: real screens over sanitized fixture data, answered by
/// `ReadmeDemoURLProtocol`. `SCREENSHOT_README_SHOT` picks the panel:
/// `session-left` (a finished session with two file chips in the composer),
/// `session-right` (the same session searching `@fuzzy`), `server-left`
/// (Model Providers with quota windows) and `server-right` (the model picker).
/// Capture each with `SIMCTL_CHILD_SCREENSHOT_SCREEN=readme-demo
/// SIMCTL_CHILD_SCREENSHOT_README_SHOT=<shot> xcrun simctl launch <udid>
/// <bundle-id> --screenshot-preview`, wait about 4 s for the fixture loads,
/// then `xcrun simctl io <udid> screenshot`. Each composite is a pair cropped
/// below the status bar (`-crop 1206x2472+0+150`), side by side, encoded with
/// `cwebp -q 85 -m 6 -sharp_yuv`.
@MainActor
final class ReadmeDemoPreviewController: PreviewRootController {
    private let chatReducer: TimelineReducer?
    private let chatController: ChatViewController?
    private let shot: String
    private var connectionHold: ServerConnection?

    init(root: AppRootEnvironment) {
        let env = ProcessInfo.processInfo.environment
        let shot = env["SCREENSHOT_README_SHOT"] ?? "session-left"
        self.shot = shot

        ScreenshotVolatileDefaults.applyTheme(.dark)
        // Put Gemini 4 Neon in Recent so Google AI Ultra sorts first among provider sections.
        ScreenshotVolatileDefaults.apply([
            "RecentModelIDs": ["google-ai-ultra/gemini-4-neon"],
            AppPreferences.ChatTopBar.orderKey: ChatTopBarLayout(
                order: ChatTopBarAction.allCases,
                shown: [.files, .outline, .context]
            ).storedOrder,
            AppPreferences.ChatTopBar.shownKey: ChatTopBarLayout(
                order: ChatTopBarAction.allCases,
                shown: [.files, .outline, .context]
            ).storedShown,
        ])

        let themeStore = ThemeStore()

        switch shot {
        case "server-left":
            let (server, client) = ReadmeDemoFixture.makeServerAndClient()
            let coordinator = ConnectionCoordinator(serverStore: ServerStore())
            coordinator.serverStore.replaceServersForPreview([server])
            let conn = coordinator.activatePreviewServer(server, apiClient: client)
            let previewRoot = AppRootEnvironment.preview(coordinator: coordinator, themeStore: themeStore)
            self.connectionHold = conn
            self.chatReducer = nil
            self.chatController = nil
            super.init(
                root: previewRoot,
                themeStore: themeStore,
                content: PreviewHost.screenStack(root: previewRoot) {
                    ModelProvidersViewController(target: .init(serverId: server.id), root: previewRoot)
                }
            )

        case "server-right":
            let (server, client) = ReadmeDemoFixture.makeServerAndClient()
            let coordinator = ConnectionCoordinator(serverStore: ServerStore())
            coordinator.serverStore.replaceServersForPreview([server])
            let conn = coordinator.activatePreviewServer(server, apiClient: client)
            conn.chatState.cachedModels = ReadmeDemoFixture.models
            conn.chatState.modelsCacheReady = true
            let previewRoot = AppRootEnvironment.preview(coordinator: coordinator, themeStore: themeStore)
            self.connectionHold = conn
            self.chatReducer = nil
            self.chatController = nil
            super.init(
                root: previewRoot,
                themeStore: themeStore,
                content: PreviewHost.screenStack(root: previewRoot) {
                    ModelPickerViewController(
                        currentModel: "google-ai-ultra/gemini-4-neon",
                        chatState: conn.chatState,
                        apiClient: { conn.apiClient },
                        onSelect: { _ in },
                        onSetDefault: { _ in }
                    )
                }
            )

        default:
            let (server, client) = ReadmeDemoFixture.makeServerAndClient()
            let coordinator = ConnectionCoordinator(serverStore: ServerStore())
            coordinator.serverStore.replaceServersForPreview([server])
            let conn = ReadmeDemoFixture.makeChatConnection(server: server, client: client)
            let navigation = SceneNavigation()
            let previewRoot = AppRootEnvironment.preview(
                coordinator: coordinator,
                navigation: navigation,
                themeStore: themeStore
            )
            let isFuzzyShot = (shot == "session-right")
            let chat = ChatViewController(
                sessionId: ReadmeDemoFixture.sessionId,
                connection: conn,
                navigation: navigation,
                workspaceIdHint: ReadmeDemoFixture.workspace.id,
                initialInputText: isFuzzyShot ? "@fuzzy" : "",
                initialPendingFiles: isFuzzyShot ? [] : [
                    PendingFileReference(path: "Sources/Core/Search/FuzzyMatch.swift", isDirectory: false, kind: .workspaceFile),
                    PendingFileReference(path: "Tests/Search/FuzzyMatchTests.swift", isDirectory: false, kind: .workspaceFile),
                ]
            )
            self.connectionHold = conn
            self.chatReducer = chat.reducer
            self.chatController = chat
            super.init(
                root: previewRoot,
                themeStore: themeStore,
                content: PreviewHost.screenStack(root: previewRoot) { chat }
            )
            keepTimelineSeeded()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if shot == "server-left", let conn = connectionHold {
            // No event stream runs here; a catalog sync just now reads as online.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                conn.workspaceStore.markSyncSucceeded()
            }
        }
        guard let chat = chatController else { return }
        if shot == "session-right" {
            // Focus brings the keyboard; the second query lands once the file index has loaded.
            Task { @MainActor [weak chat] in
                try? await Task.sleep(for: .milliseconds(700))
                guard let chat else { return }
                chat.composer.requestFocus()
                chat.updateFileSuggestions(query: "fuzzy")
                try? await Task.sleep(for: .milliseconds(300))
                chat.updateFileSuggestions(query: "fuzzy")
            }
        }
    }

    private func keepTimelineSeeded() {
        guard let reducer = chatReducer else { return }
        ReadmeDemoFixture.seedTimelineIfNeeded(into: reducer)
        withObservationTracking {
            _ = reducer.items
        } onChange: { [weak self] in
            // Reseed after the timeline has applied the cleared state, so the rows are
            // inserted fresh rather than kept with cells configured before the stores filled.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                MainActor.assumeIsolated { self?.keepTimelineSeeded() }
            }
        }
    }
}

private enum ReadmeDemoFixture {
    static let host = "readme-demo.invalid"
    static let workspaceId = "demo-ws"
    static let sessionId = "demo-session"

    static let workspace = Workspace(
        id: workspaceId,
        name: "search-kit",
        description: nil,
        icon: .symbol("magnifyingglass"),
        systemPrompt: nil,
        hostMount: "/tmp/search-kit",
        tools: nil,
        gitStatusEnabled: true,
        runtime: .host,
        sandboxConfig: nil,
        createdAt: Date(timeIntervalSince1970: 1_770_000_000),
        updatedAt: Date(timeIntervalSince1970: 1_770_000_000)
    )

    static let models: [ModelInfo] = [
        ModelInfo(
            id: "gemini-4-neon", name: "Gemini 4 Neon", provider: "google-ai-ultra",
            contextWindow: 1_000_000, thinkingLevels: [.low, .medium, .high, .xhigh], isDefault: true
        ),
        ModelInfo(
            id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen", provider: "google-ai-ultra",
            contextWindow: 1_000_000, thinkingLevels: [.low, .medium, .high]
        ),
        ModelInfo(
            id: "gemini-3.5-flash", name: "Gemini 3.5 Flash", provider: "google-ai-ultra",
            contextWindow: 1_000_000, thinkingLevels: [.low, .medium, .high]
        ),
        ModelInfo(
            id: "claude-opus-5-5", name: "Claude Opus 5.5", provider: "anthropic",
            contextWindow: 1_000_000, thinkingLevels: [.low, .medium, .high, .xhigh]
        ),
        ModelInfo(
            id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", provider: "anthropic",
            contextWindow: 200_000, thinkingLevels: [.low, .medium, .high]
        ),
        ModelInfo(
            id: "gpt-5.4", name: "GPT-5.4", provider: "openai",
            contextWindow: 400_000, thinkingLevels: [.low, .medium, .high]
        ),
        ModelInfo(
            id: "gpt-5.4-mini", name: "GPT-5.4 mini", provider: "openai",
            contextWindow: 400_000, thinkingLevels: [.low, .medium]
        ),
    ]

    static let oauthCaps = ProviderAuthOAuthCapabilities(
        flowType: .oauth,
        supportsServerBrowserLaunch: true,
        supportsPhoneBrowserLaunch: true,
        supportsManualCodeInput: false,
        mayPromptForInput: false
    )

    static let providers: [ProviderAuthProviderStatus] = [
        ProviderAuthProviderStatus(
            id: "google-ai-ultra", name: "Google AI Ultra", supportsApiKey: false,
            oauth: oauthCaps, authenticated: true, credentialType: .oauth,
            expiresAt: nil, maskedKey: nil
        ),
        ProviderAuthProviderStatus(
            id: "anthropic", name: "Anthropic", supportsApiKey: true,
            oauth: oauthCaps, authenticated: true, credentialType: .oauth,
            expiresAt: nil, maskedKey: nil
        ),
        ProviderAuthProviderStatus(
            id: "openai", name: "OpenAI", supportsApiKey: true,
            oauth: oauthCaps, authenticated: true, credentialType: .oauth,
            expiresAt: nil, maskedKey: nil
        ),
        ProviderAuthProviderStatus(
            id: "opencode-go", name: "OpenCode Go", supportsApiKey: true,
            oauth: nil, authenticated: false, credentialType: nil,
            expiresAt: nil, maskedKey: nil
        ),
        ProviderAuthProviderStatus(
            id: "deepseek", name: "DeepSeek", supportsApiKey: true,
            oauth: nil, authenticated: false, credentialType: nil,
            expiresAt: nil, maskedKey: nil
        ),
    ]

    static var providerQuotas: ProviderQuotasInfo {
        let now = Date()
        let fetchedAt = Int(now.timeIntervalSince1970 * 1000)
        return ProviderQuotasInfo(
            providers: [
                ProviderQuota(
                    providerId: "google-ai-ultra", displayName: "Google AI Ultra", authenticated: true,
                    planType: "ultra",
                    windows: [
                        ProviderQuota.Window(
                            key: "5h", shortLabel: "5h", title: "5-hour window",
                            usedPercent: 18, remainingPercent: 82,
                            limitWindowSeconds: 18_000,
                            resetAt: Int(now.addingTimeInterval(3 * 3_600 + 20 * 60).timeIntervalSince1970),
                            includeWeekdayInReset: false,
                            pacing: ProviderQuota.Window.Pacing(
                                source: "server", status: "plenty", timeRemainingSeconds: 12_000,
                                supplyRatio: 1.65, targetBurnPercentPerHour: 24.6,
                                recentBurnPercentPerHour: 11.2, paceRatio: 1.65,
                                projectedExhaustionAt: nil, projectedRemainingPercent: 52
                            )
                        ),
                        ProviderQuota.Window(
                            key: "7d", shortLabel: "7d", title: "7-day window",
                            usedPercent: 32, remainingPercent: 68,
                            limitWindowSeconds: 604_800,
                            resetAt: Int(now.addingTimeInterval(4 * 86_400 + 6 * 3_600).timeIntervalSince1970),
                            includeWeekdayInReset: true,
                            pacing: ProviderQuota.Window.Pacing(
                                source: "server", status: "on_pace", timeRemainingSeconds: 367_200,
                                supplyRatio: 1.12, targetBurnPercentPerHour: 0.67,
                                recentBurnPercentPerHour: 0.60, paceRatio: 1.12,
                                projectedExhaustionAt: nil, projectedRemainingPercent: 7
                            )
                        ),
                    ],
                    credits: nil, prepaidBalanceCents: nil, fetchedAt: fetchedAt, error: nil
                ),
                ProviderQuota(
                    providerId: "anthropic", displayName: "Anthropic", authenticated: true,
                    planType: "max",
                    windows: [
                        ProviderQuota.Window(
                            key: "5h", shortLabel: "5h", title: "5-hour window",
                            usedPercent: 46, remainingPercent: 54,
                            limitWindowSeconds: 18_000,
                            resetAt: Int(now.addingTimeInterval(2 * 3_600 + 45 * 60).timeIntervalSince1970),
                            includeWeekdayInReset: false,
                            pacing: ProviderQuota.Window.Pacing(
                                source: "server", status: "on_pace", timeRemainingSeconds: 9_900,
                                supplyRatio: 0.98, targetBurnPercentPerHour: 19.6,
                                recentBurnPercentPerHour: 20.1, paceRatio: 0.98,
                                projectedExhaustionAt: nil, projectedRemainingPercent: 0
                            )
                        ),
                        ProviderQuota.Window(
                            key: "7d", shortLabel: "7d", title: "7-day window",
                            usedPercent: 69, remainingPercent: 31,
                            limitWindowSeconds: 604_800,
                            resetAt: Int(now.addingTimeInterval(2 * 86_400 + 14 * 3_600).timeIntervalSince1970),
                            includeWeekdayInReset: true,
                            pacing: ProviderQuota.Window.Pacing(
                                source: "server", status: "conserve", timeRemainingSeconds: 223_200,
                                supplyRatio: 0.62, targetBurnPercentPerHour: 0.50,
                                recentBurnPercentPerHour: 0.81, paceRatio: 0.62,
                                projectedExhaustionAt: nil, projectedRemainingPercent: 0
                            )
                        ),
                    ],
                    credits: nil, prepaidBalanceCents: nil, fetchedAt: fetchedAt, error: nil
                ),
                ProviderQuota(
                    providerId: "openai", displayName: "OpenAI", authenticated: true,
                    planType: "plus",
                    windows: [
                        ProviderQuota.Window(
                            key: "5h", shortLabel: "5h", title: "5-hour window",
                            usedPercent: 9, remainingPercent: 91,
                            limitWindowSeconds: 18_000,
                            resetAt: Int(now.addingTimeInterval(4 * 3_600 + 10 * 60).timeIntervalSince1970),
                            includeWeekdayInReset: false,
                            pacing: ProviderQuota.Window.Pacing(
                                source: "server", status: "plenty", timeRemainingSeconds: 15_000,
                                supplyRatio: 1.92, targetBurnPercentPerHour: 21.8,
                                recentBurnPercentPerHour: 10.5, paceRatio: 1.92,
                                projectedExhaustionAt: nil, projectedRemainingPercent: 48
                            )
                        ),
                    ],
                    credits: nil, prepaidBalanceCents: nil, fetchedAt: fetchedAt, error: nil
                ),
            ],
            fetchedAt: fetchedAt
        )
    }

    static let gitStatus = GitStatus(
        isGitRepo: true,
        branch: "main",
        headSha: "8a4c2e1",
        ahead: 1,
        behind: 0,
        dirtyCount: 2,
        untrackedCount: 0,
        stagedCount: 0,
        files: [
            GitFileStatus(status: "M", path: "Sources/Core/Search/FuzzyMatch.swift", addedLines: 14, removedLines: 4),
            GitFileStatus(status: "M", path: "Tests/Search/FuzzyMatchTests.swift", addedLines: 18, removedLines: 2),
        ],
        totalFiles: 2,
        addedLines: 32,
        removedLines: 6,
        stashCount: 0,
        lastCommitMessage: "Rank filename matches ahead of directory hits",
        lastCommitDate: nil,
        recentCommits: [
            GitCommitSummary(sha: "8a4c2e1", message: "Rank filename matches ahead of directory hits", date: "2026-12-09T17:00:00Z"),
        ]
    )

    @MainActor static func makeServerAndClient() -> (PairedServer, APIClient) {
        let credentials = ServerCredentials(
            host: host,
            port: 7749,
            token: "sk_demo",
            name: "dev-mac",
            serverFingerprint: "sha256:demo-capture"
        )
        guard var server = PairedServer(from: credentials, sortOrder: 0) else {
            preconditionFailure("demo server fingerprint required")
        }
        server.deviceCredential = DeviceCredential(
            deviceId: "dev-iphone", accessToken: "demo", expiresAt: .max, refreshChallenge: nil
        )
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReadmeDemoURLProtocol.self]
        let client = APIClient(
            baseURL: URL(string: "https://\(host):7749") ?? URL(fileURLWithPath: "/"),
            token: "sk_demo",
            configuration: config
        )
        return (server, client)
    }

    @MainActor static func makeChatConnection(server: PairedServer, client: APIClient) -> ServerConnection {
        let conn = ServerConnection()
        conn.setPreviewServerId(server.id)
        conn.setAPIClientForTesting(client)
        conn.workspaceStore.workspacesByServer[server.id] = [workspace]
        conn.sessionStore.switchServer(to: server.id)

        var session = Session(
            id: sessionId,
            workspaceId: workspace.id,
            workspaceName: workspace.name,
            name: "Fix File Suggestion Ranking",
            status: .ready,
            createdAt: Date(timeIntervalSince1970: 1_770_000_010),
            lastActivity: Date(timeIntervalSince1970: 1_770_000_120),
            model: "google-ai-ultra/gemini-4-neon",
            messageCount: 6,
            tokens: TokenUsage(input: 12_400, output: 2_400, cacheRead: 9_800, cacheWrite: 0),
            cost: 0.24,
            changeStats: SessionChangeStats(
                mutatingToolCalls: 2,
                filesChanged: 2,
                changedFiles: [
                    "Sources/Core/Search/FuzzyMatch.swift",
                    "Tests/Search/FuzzyMatchTests.swift",
                ],
                changedFilesOverflow: nil
            ),
            contextTokens: 14_800,
            contextWindow: 1_000_000,
            firstMessage: nil,
            lastMessage: nil,
            thinkingLevel: "high",
            warnings: nil
        )
        session.engine = .durable
        conn.sessionStore.upsert(session)
        conn.chatState.cachedModels = models
        conn.chatState.modelsCacheReady = true
        conn.chatState.thinkingLevel = .high
        return conn
    }

    static let seedMarkerId = "demo-user-1"

    @MainActor static func seedTimelineIfNeeded(into reducer: TimelineReducer) {
        guard !reducer.items.contains(where: { $0.id == seedMarkerId }) else { return }
        let oldEdit1 = """
        let score = matchScore(query: query, target: candidate.path)
        return RankedFile(path: candidate.path, score: score)
        """
        let newEdit1 = """
        let filenameScore = matchScore(query: query, target: candidate.filename)
        let pathScore = matchScore(query: query, target: candidate.path)
        let boosted = filenameScore > 0 ? filenameScore + 250 : pathScore
        let tieBreaker = candidate.isDirectory ? 0 : 12
        return RankedFile(path: candidate.path, score: boosted + tieBreaker)
        """
        let oldEdit2 = """
        let results = ranker.ranked(query: "fuzzy", limit: 5)
        #expect(results.count == 2)
        """
        let newEdit2 = """
        let results = ranker.ranked(query: "fuzzy", limit: 5)
        #expect(results.map(\\.path) == [
            "Sources/Core/Search/FuzzyMatch.swift",
            "Tests/Search/FuzzyMatchTests.swift",
            "Sources/Core/Search/FuzzyScore.swift",
        ])
        """
        let editInput = ToolInputPresentation(fields: ["path": .init(role: "filePath"), "edits": .init(role: "edits")])
        let editOutput = ToolOutputPresentation(kind: "diffOfEdits", provenance: "result")
        // Segments as the server's built-in renderers (mobile-renderer-segments.ts) send them.
        func callSegments(_ verb: String, _ subject: String) -> [StyledSegment] {
            [StyledSegment(text: verb, style: .bold), StyledSegment(text: subject, style: .accent)]
        }
        let applied = [StyledSegment(text: "applied", style: .success)]
        let events: [TraceEvent] = [
            TraceEvent(
                id: seedMarkerId, type: .user, timestamp: "2026-12-09T17:10:00.000Z",
                text: "Rank exact filename matches ahead of directory hits in the fuzzy file picker, and show only the filename in the primary row."
            ),
            TraceEvent(
                id: "demo-asst-1", type: .assistant, timestamp: "2026-12-09T17:10:04.000Z",
                text: "I'll weight filename boundary matches above full-path matches in `FuzzyMatch.swift`, then update the suggestion list tests."
            ),
            TraceEvent(
                id: "demo-tool-1", type: .toolCall, timestamp: "2026-12-09T17:10:06.000Z",
                tool: "edit",
                args: [
                    "path": .string("Sources/Core/Search/FuzzyMatch.swift"),
                    "edits": [["oldText": .string(oldEdit1), "newText": .string(newEdit1)]],
                ],
                callSegments: callSegments("edit ", "Sources/Core/Search/FuzzyMatch.swift"),
                outputPresentation: editOutput,
                inputPresentation: editInput
            ),
            TraceEvent(
                id: "demo-res-1", type: .toolResult, timestamp: "2026-12-09T17:10:07.000Z",
                output: "Updated Sources/Core/Search/FuzzyMatch.swift",
                toolCallId: "demo-tool-1", toolName: "edit", isError: false,
                resultSegments: applied
            ),
            TraceEvent(
                id: "demo-asst-2", type: .assistant, timestamp: "2026-12-09T17:10:09.000Z",
                text: "Now update the ranking test expectations:"
            ),
            TraceEvent(
                id: "demo-tool-2", type: .toolCall, timestamp: "2026-12-09T17:10:10.000Z",
                tool: "edit",
                args: [
                    "path": .string("Tests/Search/FuzzyMatchTests.swift"),
                    "edits": [["oldText": .string(oldEdit2), "newText": .string(newEdit2)]],
                ],
                callSegments: callSegments("edit ", "Tests/Search/FuzzyMatchTests.swift"),
                outputPresentation: editOutput,
                inputPresentation: editInput
            ),
            TraceEvent(
                id: "demo-res-2", type: .toolResult, timestamp: "2026-12-09T17:10:11.000Z",
                output: "Updated Tests/Search/FuzzyMatchTests.swift",
                toolCallId: "demo-tool-2", toolName: "edit", isError: false,
                resultSegments: applied
            ),
            TraceEvent(
                id: "demo-asst-3", type: .assistant, timestamp: "2026-12-09T17:10:13.000Z",
                text: "Let me verify the file and run the search tests:"
            ),
            TraceEvent(
                id: "demo-tool-3", type: .toolCall, timestamp: "2026-12-09T17:10:14.000Z",
                tool: "read",
                args: ["path": .string("Sources/Core/Search/FuzzyMatch.swift")],
                callSegments: callSegments("read ", "Sources/Core/Search/FuzzyMatch.swift"),
                outputPresentation: .init(kind: "fileContent", provenance: "result"),
                inputPresentation: .init(fields: ["path": .init(role: "filePath")])
            ),
            TraceEvent(
                id: "demo-res-3", type: .toolResult, timestamp: "2026-12-09T17:10:15.000Z",
                output: "struct FuzzyMatch { ... }",
                toolCallId: "demo-tool-3", toolName: "read", isError: false
            ),
            TraceEvent(
                id: "demo-tool-4", type: .toolCall, timestamp: "2026-12-09T17:10:17.000Z",
                tool: "bash",
                args: ["command": .string("swift test --filter FuzzyMatchTests")],
                callSegments: callSegments("$ ", "swift test --filter FuzzyMatchTests"),
                outputPresentation: .init(kind: "terminal"),
                inputPresentation: .init(fields: ["command": .init(role: "command", language: "shell")])
            ),
            TraceEvent(
                id: "demo-res-4", type: .toolResult, timestamp: "2026-12-09T17:10:20.000Z",
                output: "Test Suite 'FuzzyMatchTests' passed (12 tests in 0.04s).",
                toolCallId: "demo-tool-4", toolName: "bash", isError: false
            ),
            TraceEvent(
                id: "demo-asst-4", type: .assistant, timestamp: "2026-12-09T17:10:22.000Z",
                text: "Done. Instead of showing the full path in the first row, suggestions now lead with `FuzzyMatch.swift` with matching characters highlighted in yellow. The directory breadcrumb `Sources/Core/Search/` below keeps the path context clear, and all 12 tests pass."
            ),
        ]
        reducer.loadSession(events)
    }
}

private final class ReadmeDemoURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == ReadmeDemoFixture.host
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let ws = "/workspaces/\(ReadmeDemoFixture.workspaceId)"
        let encoder = JSONEncoder()
        let body: Data?

        switch (request.httpMethod ?? "GET", url.path) {
        case ("GET", "/provider-auth/status"):
            struct ProvidersBody: Encodable { let providers: [ProviderAuthProviderStatus] }
            body = try? encoder.encode(ProvidersBody(providers: ReadmeDemoFixture.providers))
        case ("GET", "/server/provider-quotas"):
            body = try? encoder.encode(ReadmeDemoFixture.providerQuotas)
        case ("GET", "/models"):
            struct ModelsBody: Encodable { let models: [ModelInfo] }
            body = try? encoder.encode(ModelsBody(models: ReadmeDemoFixture.models))
        case ("GET", "/server/info"):
            body = Data(#"{"name":"dev-mac","version":"0.63.0","uptime":86400,"os":"darwin","arch":"arm64","hostname":"dev-mac","nodeVersion":"22.19.0","piVersion":"1.7.0","configVersion":1,"uploadProtocol":{"version":1},"capabilities":{"sessionStream":{"version":1},"sessionEngines":{"durable":true}},"stats":{"workspaceCount":3,"activeSessionCount":1,"totalSessionCount":12,"skillCount":6,"modelCount":8}}"#.utf8)
        case ("GET", "\(ws)/git/status"):
            body = try? encoder.encode(ReadmeDemoFixture.gitStatus)
        case ("GET", "\(ws)/paths"):
            let obj: [String: Any] = [
                "paths": [
                    "Sources/Core/Search/FuzzyMatch.swift",
                    "Tests/Search/FuzzyMatchTests.swift",
                    "Sources/Core/Search/FuzzyScore.swift",
                    "Sources/Core/Search/FileSuggestionIndex.swift",
                    "Sources/Core/Search/FileSuggestionRanker.swift",
                    "Sources/App/ChatComposer.swift",
                ],
                "truncated": false,
            ]
            body = try? JSONSerialization.data(withJSONObject: obj)
        case ("GET", "\(ws)/quick-actions"):
            body = Data(#"{"actions":[]}"#.utf8)
        default:
            body = nil
        }

        let payload = body ?? Data(#"{"error":"Not found"}"#.utf8)
        guard let http = HTTPURLResponse(
            url: url,
            statusCode: body == nil ? 404 : 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json", "Content-Length": String(payload.count)]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
