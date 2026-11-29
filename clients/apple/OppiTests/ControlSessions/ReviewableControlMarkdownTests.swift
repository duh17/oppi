import Foundation
import Testing
import UIKit
@testable import Oppi

@Suite("Reviewable control Markdown")
@MainActor
struct ReviewableControlMarkdownTests {
    private struct SkillPathCase {
        let resourcePath: String
        let selectedPath: String
        let expected: String
    }

    @Test func skillFilePresentationResolvesDirectoryTopLevelAndNestedFiles() {
        let cases = [
            SkillPathCase(
                resourcePath: "/Users/alex/.pi/agent/skills/review/SKILL.md",
                selectedPath: "SKILL.md",
                expected: "/Users/alex/.pi/agent/skills/review/SKILL.md"
            ),
            SkillPathCase(
                resourcePath: "/Users/alex/.pi/agent/skills/review.md",
                selectedPath: "review.md",
                expected: "/Users/alex/.pi/agent/skills/review.md"
            ),
            SkillPathCase(
                resourcePath: "/Users/alex/.pi/agent/skills/review/SKILL.md",
                selectedPath: "references/checklist.md",
                expected: "/Users/alex/.pi/agent/skills/review/references/checklist.md"
            ),
        ]

        for testCase in cases {
            #expect(
                ServerSkillFilePresentation.resolve(
                    editable: true,
                    resourcePath: testCase.resourcePath,
                    selectedFilePath: testCase.selectedPath
                ) == .editable(hostPath: testCase.expected)
            )
        }
    }

    @Test func skillFilePresentationNormalizesResourcePathsAndRejectsInvalidFilePaths() {
        #expect(
            ServerSkillFilePresentation.resolve(
                editable: true,
                resourcePath: "/Users/alex/.pi/agent/skills/./review/SKILL.md",
                selectedFilePath: "references/checklist.md"
            ) == .editable(
                hostPath: "/Users/alex/.pi/agent/skills/review/references/checklist.md"
            )
        )

        for (resourcePath, selectedPath) in [
            ("/Users/alex/.pi/agent/skills/review/SKILL.md", "../outside.md"),
            ("/Users/alex/.pi/agent/skills/review/SKILL.md", "references/../outside.md"),
            ("/Users/alex/.pi/agent/skills/review/SKILL.md", "/outside.md"),
            ("/Users/alex/.pi/agent/skills/review/SKILL.md", "refs\\outside.md"),
            ("relative/review/SKILL.md", "SKILL.md"),
        ] {
            guard case .unavailable = ServerSkillFilePresentation.resolve(
                editable: true,
                resourcePath: resourcePath,
                selectedFilePath: selectedPath
            ) else {
                Issue.record("Expected no host path for \(selectedPath)")
                continue
            }
        }
    }

    @Test func skillFilePresentationReadsNeighborsAndReadOnlySkillsWithoutEdit() {
        // A top-level Markdown Skill is that one file: its neighbors open
        // read-only so a revision never edits them.
        #expect(
            ServerSkillFilePresentation.resolve(
                editable: true,
                resourcePath: "/Users/alex/.pi/agent/skills/review.md",
                selectedFilePath: "other.md"
            ) == .readOnly(hostPath: "/Users/alex/.pi/agent/skills/other.md")
        )
        #expect(
            ServerSkillFilePresentation.resolve(
                editable: false,
                resourcePath: "/opt/homebrew/lib/node_modules/tools/skills/review/SKILL.md",
                selectedFilePath: "SKILL.md"
            ) == .readOnly(hostPath: "/opt/homebrew/lib/node_modules/tools/skills/review/SKILL.md")
        )
    }

    @Test func skillFilePresentationExplainsMissingPath() {
        for editable in [true, false] {
            guard case .unavailable(let reason) = ServerSkillFilePresentation.resolve(
                editable: editable,
                resourcePath: nil,
                selectedFilePath: "SKILL.md"
            ) else {
                Issue.record("A pathless Skill has no host file to read")
                continue
            }
            #expect(reason.contains("server did not provide"))
        }
    }

    @Test func targetDraftKeysAreSeparatedByServerDomainAndCanonicalTarget() {
        let firstServer = ReviewableControlMarkdownDraftKey.make(
            serverId: "server-1",
            fallbackServerId: nil,
            domain: .schedules,
            targetId: "shared-id"
        )
        let secondServer = ReviewableControlMarkdownDraftKey.make(
            serverId: "server-2",
            fallbackServerId: nil,
            domain: .schedules,
            targetId: "shared-id"
        )
        let agent = ReviewableControlMarkdownDraftKey.make(
            serverId: "server-1",
            fallbackServerId: nil,
            domain: .agents,
            targetId: "shared-id"
        )
        let skill = ReviewableControlMarkdownDraftKey.make(
            serverId: "server-1",
            fallbackServerId: nil,
            domain: .skills,
            targetId: "shared-id"
        )

        #expect(firstServer == "server-1:schedules:shared-id")
        #expect(firstServer != secondServer)
        #expect(firstServer != agent)
        #expect(skill == "server-1:skills:shared-id")
    }

    @Test func targetDraftKeyUsesActiveServerFallback() {
        #expect(
            ReviewableControlMarkdownDraftKey.make(
                serverId: nil,
                fallbackServerId: "cached-server",
                domain: .agents,
                targetId: "agent-1"
            ) == "cached-server:agents:agent-1"
        )
    }

    @Test func skillReviewCommentsKeepAbsolutePathsVerbatimInTheSentBlock() throws {
        let suiteName = "ReviewableControlMarkdownTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let comments = ChatReviewCommentsController(
            store: ReviewCommentStore(defaults: defaults, keyPrefix: "test.skillPaths")
        )
        let draftSessionId = ReviewableControlMarkdownDraftKey.make(
            serverId: "server-1",
            fallbackServerId: nil,
            domain: .skills,
            targetId: "skill-review"
        )
        let launchPath = "/Users/example/workspace/oppi/.pi/skills/review/SKILL.md"
        let checklistPath = "/Users/example/workspace/oppi/.pi/skills/review/references/checklist.md"
        comments.load(localScopeId: ReviewCommentLocalScope.controlDraft, sessionId: draftSessionId)
        for (path, body) in [
            (launchPath, "Clarify the entry point."),
            (checklistPath, "Tighten this checklist."),
        ] {
            #expect(comments.save(
                body: body,
                request: ReviewCommentSelectionRequest(
                    selectedText: "Selected text",
                    source: ReviewCommentSourceContext(
                        sessionId: draftSessionId,
                        surface: .fullScreenMarkdown,
                        sourceLabel: "review",
                        filePath: path,
                        lineRange: 1...1,
                        languageHint: "markdown"
                    )
                ),
                localScopeId: ReviewCommentLocalScope.controlDraft,
                sessionId: draftSessionId
            ) == nil)
        }

        let items = comments.contextItems(pathFormatting: .verbatim)

        #expect(Set(items.compactMap(\.path)) == [launchPath, checklistPath])
        #expect(GuidedControlSessionInitialPrompt.pathFormatting(.skills) == .verbatim)
        #expect(GuidedControlSessionInitialPrompt.pathFormatting(.extensions) == .verbatim)
        for domain in [ControlSessionDomain.agents, .schedules, .workspaces, .themes] {
            #expect(GuidedControlSessionInitialPrompt.pathFormatting(domain) == .normalizedDisplay)
        }
    }

    @Test func aLaunchNeedsAServerAndOpensTheWorkspaceChat() async throws {
        let launch = makeLaunch(domain: .agents, targetPath: nil, comments: nil)
        var starts = 0
        await #expect(throws: GuidedControlSessionLaunchCoordinator.LaunchError.serverUnavailable) {
            _ = try await GuidedControlSessionLaunchCoordinator.prepare(
                launch: launch,
                serverId: nil,
                fallbackServerId: nil,
                currentDraftText: "Tighten it.",
                currentComments: [],
                start: { _ in
                    starts += 1
                    return makeTestSession(id: "session-1")
                }
            )
        }
        #expect(starts == 0, "nothing starts without a server to open its chat on")

        let completion = try await GuidedControlSessionLaunchCoordinator.prepare(
            launch: launch,
            serverId: nil,
            fallbackServerId: "server-1",
            currentDraftText: "Tighten it.",
            currentComments: [],
            start: { _ in makeTestSession(id: "session-1") }
        )
        #expect(completion.sessionTarget.serverId == "server-1")
        #expect(completion.sessionTarget.sessionId == "session-1")
        #expect(completion.sessionTarget.routeScope == .workspace("w1"))
    }

    /// A retry sends exactly what the first Send froze, under the same key, so the server
    /// hands back the session that attempt made; what the person revised meanwhile stays.
    @Test func aRetryResendsTheFrozenLaunchAndKeepsTheRevisedDraftAndComments() async throws {
        let server = EditSessionServer()
        defer { server.end() }
        server.refusesPrompt = true
        let comments = try makeComments(keyPrefix: "test.frozenRetry")
        try stage(comments, body: "Original comment.")
        let connection = ServerConnection()
        _ = await configureTestConnection(
            connection,
            credentials: makeTestCredentials(fingerprint: "sha256:frozen-retry"),
            apiClient: server.makeClient()
        )
        connection.setSplitStreamCapabilitiesForTesting(promptContext: true)
        connection.workspaceStore.workspaces = [makeTestWorkspace(id: "w1", name: "Oppi")]
        let model = GuidedControlComposerModel(
            configuration: GuidedControlComposerConfiguration(
                domain: .skills,
                intent: .revise,
                targetId: "skill-1",
                targetName: "review",
                targetPath: "/tmp/review/SKILL.md",
                allowsEmptyRequest: true,
                placeholder: "Describe how this Skill should change…",
                stagedComments: comments
            ),
            connection: { connection },
            navigation: SceneNavigation()
        )
        model.appear()
        #expect(await waitForMainActorCondition(timeout: .seconds(20)) { model.isInitialized })
        defer { model.disappear() }
        model.request = "Original request."

        await model.createSession()
        #expect(model.error != nil, "the refused first message is an error to retry")
        #expect(comments.stagedComments.map(\.body) == ["Original comment."], "a failed start disposes nothing")

        let original = try #require(comments.stagedComments.first)
        #expect(comments.update(original, body: "Revised unsent comment.") == nil)
        try stage(comments, body: "New unsent comment.")
        model.request = "Revised unsent request."
        server.refusesPrompt = false
        await model.createSession()

        let requests = server.requests
        let creates = requests.filter { $0.route == "POST /workspaces/w1/sessions" }.compactMap(\.json)
        let prompts = requests.filter { $0.route == "POST /workspaces/w1/sessions/s1/command" }.compactMap(\.json)
        #expect(creates.count == 2)
        #expect(prompts.count == 2)
        #expect(Set(creates.compactMap { $0["launchIdempotencyKey"] as? String }).count == 1, "one key for both attempts")
        // Both name no engine: a replay that names none gets the session its key made.
        #expect(creates.allSatisfy { $0["name"] as? String == "Revise review" && $0["engine"] == nil })
        let messages = prompts.compactMap { $0["message"] as? String }
        #expect(messages.count == 2 && messages[0] == messages[1])
        #expect(messages.first?.contains("Original request.") == true)
        #expect(messages.first?.contains("Revised unsent") == false)
        for prompt in prompts {
            let notes = (prompt["context"] as? [[String: Any]])?.compactMap { $0["note"] as? String }
            #expect(notes == ["Original comment."], "the retry carries the comments it first sent")
        }
        #expect(model.request == "Revised unsent request.")
        #expect(comments.stagedComments.map(\.body).sorted() == ["New unsent comment.", "Revised unsent comment."])
        #expect(model.error == "Your earlier request was delivered. Revised text or comments are still ready to send.")
    }

    /// A locked workspace asks before anything starts in it. Cancel starts nothing and
    /// freezes nothing: the next Send goes out with the draft as it is then.
    @Test func aCancelledUnlockFreezesNothingSoTheNextSendTakesTheRevisedDraft() async throws {
        let server = EditSessionServer()
        defer { server.end() }
        let connection = ServerConnection()
        _ = await configureTestConnection(
            connection,
            credentials: makeTestCredentials(fingerprint: "sha256:cancelled-unlock"),
            apiClient: server.makeClient()
        )
        connection.setSplitStreamCapabilitiesForTesting(promptContext: true)
        connection.workspaceStore.workspaces = [makeTestWorkspace(id: "w1", name: "Oppi")]
        let serverId = try #require(connection.currentServerId)
        let locks = try makeLocksThatCancelUnlock()
        locks.lock(.workspace(serverId: serverId, workspaceId: "w1"))
        let model = GuidedControlComposerModel(
            configuration: GuidedControlComposerConfiguration(
                domain: .themes,
                intent: .create,
                placeholder: "Describe a new theme…"
            ),
            connection: { connection },
            navigation: SceneNavigation(),
            locks: locks
        )
        model.appear()
        #expect(await waitForMainActorCondition(timeout: .seconds(20)) { model.isInitialized })
        defer { model.disappear() }

        model.request = "A theme I changed my mind about."
        await model.createSession()
        #expect(!server.requests.contains { $0.route == "POST /workspaces/w1/sessions" }, "a cancelled unlock starts nothing")

        model.request = "A warm dark theme."
        locks.forgetServer(serverId)
        await model.createSession()

        let messages = server.requests
            .filter { $0.route == "POST /workspaces/w1/sessions/s1/command" }
            .compactMap { $0.json?["message"] as? String }
        #expect(messages.count == 1)
        #expect(messages.first?.hasSuffix("My request:\nA warm dark theme.") == true, "the cancelled draft went out instead")
        #expect(model.request.isEmpty, "the draft that went out is cleared")
        #expect(model.error == nil)
    }

    @Test func presentedReaderFinishesBeforeTheRevisionChatOpens() async throws {
        let presenter = UIViewController()
        let window = try showInTestWindow(presenter)
        defer { hideTestWindow(window) }
        let reader = makeReader()
        Router.present(reader, presentation: .sheet, from: presenter)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            presenter.presentedViewController === reader && !reader.isBeingPresented
        })
        let navigation = SceneNavigation()
        navigation.app.launchPhase = .ready
        navigation.app.showOnboarding = false
        let depthBefore = navigation.workspaceStackRouteElements.count

        reader.openRevisionSession(
            WorkspaceSessionNavTarget(serverId: "server-1", sessionId: "session-1", workspaceId: "w1"),
            navigation: navigation
        )

        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            presenter.presentedViewController == nil
                && navigation.workspaceStackDiagnosticContext.sessionId == "session-1"
        })
        #expect(navigation.workspaceStackRouteElements.count == depthBefore + 1)
    }

    @Test func pushedReaderStaysUnderTheChatAndWaitsForTheGuidedSheetToDismiss() async throws {
        let reader = makeReader()
        let stack = UINavigationController(rootViewController: UIViewController())
        let window = try showInTestWindow(stack)
        defer { hideTestWindow(window) }
        stack.pushViewController(reader, animated: false)
        let navigation = SceneNavigation()
        navigation.app.launchPhase = .ready
        navigation.app.showOnboarding = false
        let depthBefore = navigation.workspaceStackRouteElements.count

        reader.openRevisionSession(
            WorkspaceSessionNavTarget(serverId: "server-1", sessionId: "session-1", workspaceId: "w1"),
            navigation: navigation
        )
        await Task.yield()

        #expect(stack.topViewController === reader)
        #expect(navigation.workspaceStackRouteElements.count == depthBefore)
    }

    @Test func guidedRevisionHandoffNavigatesOnlyAfterSheetDismissalCompletes() throws {
        let navigation = SceneNavigation()
        navigation.app.launchPhase = .ready
        navigation.app.showOnboarding = false
        navigation.open(.place(.utility(.extensions)))
        navigation.open(.page(.serverResourceDetail(.init(serverId: "server-1", kind: .extension, resourceId: "extension-1"))))
        let readerDepth = navigation.workspaceStackRouteElements.count

        var handoff = ControlRevisionSheetHandoff()
        handoff.prepare(WorkspaceSessionNavTarget(serverId: "server-1", sessionId: "session-1", workspaceId: "w1"))

        #expect(navigation.workspaceStackRouteElements.count == readerDepth)
        #expect(navigation.workspaceStackDiagnosticContext.screen == "server_extension_detail")

        let completedTarget = handoff.completeAfterDismissal()
        let dismissedTarget = try #require(completedTarget)
        navigation.open(.chat(dismissedTarget))

        #expect(navigation.workspaceStackRouteElements.count == readerDepth + 1)
        #expect(navigation.workspaceStackDiagnosticContext.screen == "chat")
        #expect(navigation.workspaceStackDiagnosticContext.sessionId == "session-1")
        #expect(handoff.completeAfterDismissal() == nil)
    }

    @Test func guidedRevisionLaunchNamesTheHostFileAndSendsTheStagedComments() throws {
        let comments = try makeComments(keyPrefix: "test.guidedPrompt")
        try stage(comments, body: "Tighten this.", quote: "Loose text")
        let path = "/Users/example/workspace/agent-skills/skills/codex/SKILL.md"

        let launch = makeLaunch(domain: .skills, targetPath: path, comments: comments)

        let text = launch.request.text
        #expect(text.hasPrefix("Change my Skill “codex”: edit its file"))
        #expect(text.contains("The file: `\(path)`."))
        #expect(text.contains("Apply my review comments too."))
        #expect(!text.contains("It is for the workspace"))
        // The staged comment goes as a context item the server renders, not pasted text.
        #expect(!text.contains("Tighten this."))
        #expect(launch.request.context.map(\.note) == ["Tighten this."])
        #expect(launch.request.context.first?.quote == "Loose text")
        #expect(launch.request.workspaceId == "w1")
    }

    @Test func guidedComposerReusesTheChatReviewCommentStashWhenCommentsAreStaged() {
        let hidden = GuidedControlSessionComposerReviewComments.presentation(stagedCount: 0)
        let singular = GuidedControlSessionComposerReviewComments.presentation(stagedCount: 1)
        let plural = GuidedControlSessionComposerReviewComments.presentation(stagedCount: 2)

        #expect(hidden.showsPill == false)
        #expect(hidden.pendingCount == 0)
        #expect(hidden.title == nil)
        #expect(hidden.pillCountText == nil)
        #expect(singular.showsPill)
        #expect(singular.pendingCount == 1)
        #expect(singular.title == ReviewCommentStripChrome.stashTitle(count: 1))
        #expect(singular.pillCountText == "1 comment")
        #expect(plural.showsPill)
        #expect(plural.pendingCount == 2)
        #expect(plural.title == ReviewCommentStripChrome.stashTitle(count: 2))
        #expect(plural.pillCountText == "2 comments")
    }

    @Test func aStartedLaunchDisposesExactlyTheSentCommentsAndOpensItsChat() async throws {
        let comments = try makeComments(keyPrefix: "test.atomicGuidedLaunch")
        try stage(comments, body: "Keep this constraint explicit.")
        let launch = makeLaunch(domain: .skills, targetPath: "/Users/example/.pi/agent/skills/review/SKILL.md", comments: comments)
        var started: [EditWithSession.Request] = []

        let completion = try await GuidedControlSessionLaunchCoordinator.prepare(
            launch: launch,
            serverId: "server-1",
            fallbackServerId: nil,
            currentDraftText: "Tighten the instructions.",
            currentComments: comments.stagedComments,
            start: { request in
                started.append(request)
                return makeTestSession(id: "session-1")
            }
        )

        #expect(started.count == 1)
        #expect(started.first?.key == "request-1")
        #expect(completion.sentCommentIdsToDispose == comments.stagedCommentIds)
        #expect(completion.shouldClearDraft)
        #expect(completion.hasUnsentContentAfterDisposal == false)
        #expect(completion.sessionTarget == WorkspaceSessionNavTarget(serverId: "server-1", sessionId: "session-1", workspaceId: "w1"))
    }

    private func makeLaunch(
        domain: ControlSessionDomain,
        targetPath: String?,
        comments: ChatReviewCommentsController?
    ) -> GuidedControlSessionAtomicLaunch {
        GuidedControlSessionAtomicLaunch.make(
            domain: domain,
            intent: .revise,
            targetId: domain == .skills ? "skill-1" : "agent-1",
            targetName: domain == .skills ? "codex" : "Reviewer",
            targetPath: targetPath,
            workspaceId: nil,
            workspaceName: nil,
            sessionWorkspaceId: "w1",
            sourceDraftText: "Tighten the instructions.",
            cleanRequest: "Tighten the instructions.",
            sessionName: "Revise",
            model: nil,
            thinking: .high,
            requestId: "request-1",
            comments: comments,
            capabilities: nil
        )
    }

    /// Locks whose device authentication is always cancelled.
    private func makeLocksThatCancelUnlock() throws -> ScopedLockService {
        let defaults = try #require(UserDefaults(suiteName: "ReviewableControlMarkdownTests.locks.\(UUID().uuidString)"))
        let appLock = AppLockService(
            defaults: defaults,
            availability: { .available },
            method: { .faceID },
            authenticator: { _, _ in .cancelled },
            didTurnOn: {},
            isProtectedDataAvailable: { true }
        )
        return ScopedLockService(
            defaults: defaults, appLock: appLock, didLock: { _ in }, isProtectedDataAvailable: { true }
        )
    }

    private func makeComments(keyPrefix: String) throws -> ChatReviewCommentsController {
        let suiteName = "ReviewableControlMarkdownTests.\(keyPrefix).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let comments = ChatReviewCommentsController(store: ReviewCommentStore(defaults: defaults, keyPrefix: keyPrefix))
        comments.load(localScopeId: ReviewCommentLocalScope.controlDraft, sessionId: Self.draftSessionId)
        return comments
    }

    private static let draftSessionId = "server-1:skills:skill-1"

    private func stage(_ comments: ChatReviewCommentsController, body: String, quote: String = "Selected text") throws {
        let error = comments.save(
            body: body,
            request: ReviewCommentSelectionRequest(
                selectedText: quote,
                source: ReviewCommentSourceContext(
                    sessionId: Self.draftSessionId,
                    surface: .fullScreenMarkdown,
                    sourceLabel: "review / SKILL.md"
                )
            ),
            localScopeId: ReviewCommentLocalScope.controlDraft,
            sessionId: Self.draftSessionId
        )
        try #require(error == nil)
    }

    private func makeReader() -> ReviewableControlMarkdownViewController {
        ReviewableControlMarkdownViewController(
            content: "# Definition",
            domain: .agents,
            targetId: "agent-1",
            targetName: "Reviewer",
            sourceLabel: "Reviewer definition",
            sourcePath: "Agents/agent-1/Definition.md"
        )
    }

    /// Animated presentations only finish in a window on the test host's scene.
    private func showInTestWindow(_ controller: UIViewController) throws -> UIWindow {
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "presentation tests need the test host's window scene"
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        return window
    }
}
