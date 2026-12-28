import SafariServices
import Testing
import UIKit
@testable import Oppi

/// What a chat pushes over itself or asks goes with the lock of its project, as the chat does.
@MainActor
@Suite("Chat pages under a lock", .serialized)
struct ChatPagesLockTests {
    nonisolated private static let words = "Water the ferns"

    /// How often the job was read, counted off the main thread.
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func add() { lock.withLock { value += 1 } }
    }

    /// A chat of project `garden` in a window's stack.
    @MainActor
    private final class Rig {
        let serverId = "sha256:chat-pages-\(UUID().uuidString)"
        let root: AppRootEnvironment
        let connection: ServerConnection
        let locks = ScopedLockService.shared
        let window = makeSceneWindow()
        let stack = UINavigationController(rootViewController: UIViewController())
        let panes: PaneHostController
        let route: ChatRouteViewController
        let reads = Reads()
        private let routes: TestURLProtocol.RouteScope
        private let restore: @MainActor (_ serverId: String, _ sessionId: String) -> Session?
        var project: ScopedLockTarget { .workspace(serverId: serverId, workspaceId: "garden") }

        init(wide: Bool = false, level: ChatTabsSwitch.Level = .off, pushes: Bool = true) async throws {
            ChatTabsSwitch.override = level
            routes = TestURLProtocol.routeScope(mockPageRoutes { [reads] request in
                if let git = try ChatPagesLockTests.git(request) { return git }
                guard request.url?.path.hasSuffix("/internal-url") == true else {
                    return try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
                }
                reads.add()
                return try mockJSONResponse(status: 200, json: """
                {"url":"proc://job-1","title":"\(ChatPagesLockTests.words)","status":{"text":"\(ChatPagesLockTests.words)","tone":"accent","live":true},
                "facts":[],"command":"\(ChatPagesLockTests.words)","output":{"start":0,"text":"","truncated":false},"stoppable":true}
                """, for: request)
            })
            root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "ready-server.test"))
            connection = try #require(root.coordinator.connection(for: serverId))
            for id in ["beds", "fork"] {
                connection.sessionStore.upsert(makeTestSession(id: id, workspaceId: "garden", status: .ready))
            }
            restore = locks.sessionLookup
            locks.sessionLookup = { [coordinator = root.coordinator] serverId, sessionId in
                coordinator.connection(for: serverId)?.sessionStore.session(id: sessionId)
            }
            route = ChatRouteViewController(target: .init(serverId: serverId, sessionId: "beds", workspaceId: "garden"), root: root)
            panes = PaneHostController(primary: stack, panes: root.navigation.panes)
            panes.traitOverrides.appRootEnvironment = root
            root.navigation.paneArea = panes
            window.traitOverrides.appRootEnvironment = root
            window.frame = wide ? CGRect(x: 0, y: 0, width: 1133, height: 744) : CGRect(x: 0, y: 0, width: 390, height: 844)
            window.traitOverrides.horizontalSizeClass = wide ? .regular : .compact
            window.traitOverrides.verticalSizeClass = .regular
            if pushes { stack.pushViewController(route, animated: false) }
            window.rootViewController = panes
            window.makeKeyAndVisible()
        }

        func end() {
            ChatTabsSwitch.override = nil
            window.rootViewController?.presentedViewController?.dismiss(animated: false)
            hideTestWindow(window)
            window.rootViewController = nil
            locks.sessionLookup = restore
            locks.forgetServer(serverId)
            routes.end()
        }

        func eventually(_ predicate: () -> Bool) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return predicate()
            }
        }

        func openChat() async throws -> ChatViewController {
            #expect(await eventually { route.chat?.view.window != nil })
            return try #require(route.chat)
        }

        /// The page on top once it stands still.
        func page<Page: UIViewController>(_ type: Page.Type, in stack: UINavigationController? = nil) async throws -> Page {
            let stack = stack ?? self.stack
            #expect(await eventually { stack.topViewController is Page && stack.transitionCoordinator == nil })
            return try #require(stack.topViewController as? Page)
        }

        /// What `view` shows or VoiceOver reads of `words`, the cover over it aside.
        func says(_ words: String, in view: UIView) -> Bool {
            if view.isHidden || view.alpha < 0.01 || view.accessibilityElementsHidden { return false }
            let text = (view as? UILabel)?.text ?? (view as? UITextView)?.text
            return text?.contains(words) == true || view.subviews.contains { says(words, in: $0) }
        }

        func isCovered(_ page: UIViewController) -> Bool {
            page.children.contains { $0 is ScopedLockCoverViewController && $0.view.window != nil }
        }

        var presented: UIViewController? { panes.presentedViewController }

        /// Opens `request` as a tap in the window does, or as another app's link (`.external`).
        func follow(_ request: AppOpenRequest, from origin: OpenOrigin = .link) {
            root.navigation.window = window
            root.opener._browserLinkPreferenceForTesting = .inApp
            root.opener.sceneDidBecomeActive()
            root.opener.launchDidFinish()
            root.opener.follow(request, from: origin)
        }

        /// The web page in a side pane.
        func browser() async throws -> BrowserPaneViewController {
            func found() -> BrowserPaneViewController? {
                panes.splitLeaves.values.lazy.compactMap { $0.controller.topViewController as? BrowserPaneViewController }.first
            }
            #expect(await eventually { found()?.webView != nil })
            return try #require(found())
        }
    }

    // MARK: - Chats

    enum LockComes: CaseIterable, Sendable { case set, byLeavingTheApp }

    @Test(arguments: LockComes.allCases)
    func aForksChatIsCovered(as lock: LockComes) async throws {
        let rig = try await Rig()
        defer { rig.end() }
        if lock == .byLeavingTheApp { rig.locks.lock(rig.project.scope, unlockedForNow: true) }
        try await rig.openChat().pushChat(sessionId: "fork", workspaceId: "garden")
        #expect(await rig.eventually { rig.stack.viewControllers.count == 3 && rig.stack.transitionCoordinator == nil })
        let top = try #require(rig.stack.topViewController)
        func fork() -> ChatViewController? { (top as? ChatRouteViewController)?.chat ?? top as? ChatViewController }
        #expect(await rig.eventually { fork()?.view.window != nil })
        #expect(fork()?.sessionId == "fork")

        if lock == .set {
            rig.locks.lock(rig.project.scope)
        } else {
            AppLockService.shared.appDidEnterBackground()
            AppLockService.shared.sceneDidBecomeActive()
        }
        #expect(await rig.eventually { rig.isCovered(top) && fork()?.view.window == nil }, "the fork's chat is readable under its project's lock")
        fork()?.composer.requestFocus()
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { rig.window.firstResponderDescendant == nil })

        rig.locks.noteCreated(rig.project)
        #expect(await rig.eventually { fork()?.view.window != nil && !rig.isCovered(top) })
    }

    /// New Session from a commit, a changed file or Changes: covered as any chat, with the words it was opened with.
    @Test func aChatStartedFromAReviewIsCoveredAndKeepsItsFirstWords() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        _ = try await rig.openChat()
        WorkspaceQuickActionLauncher(
            connection: rig.connection, apiClient: nil, navigation: SceneNavigation(), workspaceId: "garden",
            presenter: rig.route, isLaunching: { false }, setProgress: { _ in }
        ).showChat(QuickActionSessionNavDestination(id: "fork", inputText: Self.words, filePaths: ["beds.md"], fileDisplayPrefix: "Bed"))
        #expect(await rig.eventually { rig.stack.viewControllers.count == 3 && rig.stack.transitionCoordinator == nil })
        let top = try #require(rig.stack.topViewController)
        func started() -> ChatViewController? { (top as? ChatRouteViewController)?.chat ?? top as? ChatViewController }
        func keepsItsWords() -> Bool {
            started()?.composerDraftController.text == Self.words && started()?.composerDraftController.repoPointers.count == 1
        }
        #expect(await rig.eventually { started()?.view.window != nil && keepsItsWords() })

        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.isCovered(top) && started()?.view.window == nil })
        rig.locks.noteCreated(rig.project)
        #expect(await rig.eventually { started()?.view.window != nil && keepsItsWords() }, "the first words were lost with the lock")
    }

    // MARK: - Pages over a chat

    /// `inSidePane`: over a side pane's chat, which opens its panels over itself however wide the window is.
    @Test(arguments: [false, true])
    func aJobsPageIsCoveredAndReadsNothing(inSidePane: Bool) async throws {
        let rig = try await Rig(wide: inSidePane, level: inSidePane ? .everywhere : .off, pushes: !inSidePane)
        defer { rig.end() }
        var stack = rig.stack
        if inSidePane {
            let side = try #require(rig.root.navigation.panes.split(
                rig.root.navigation.panes.mainLeafID, edge: .right,
                showing: .session(WorkspaceSessionNavTarget(serverId: rig.serverId, sessionId: "beds", workspaceId: "garden"))
            ))
            #expect(await rig.eventually { rig.panes.splitLeaves[side]?.controller.viewControllers.last is ChatRouteViewController })
            stack = try #require(rig.panes.splitLeaves[side]?.controller)
        }
        func chat() -> ChatViewController? { stack.viewControllers.lazy.compactMap { ($0 as? ChatRouteViewController)?.chat }.first }
        #expect(await rig.eventually { chat()?.view.window != nil })
        try #require(chat()).openInternalURL("proc://job-1")
        let page = try await rig.page(InternalURLViewController.self, in: stack)
        #expect(await rig.eventually { rig.says(Self.words, in: page.view) && page.title == Self.words })

        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.isCovered(page) && !rig.says(Self.words, in: page.view) }, "the job is readable under its project's lock")
        #expect(page.title == nil && page.navigationItem.title == nil && page.navigationItem.subtitle == nil)
        #expect(page.navigationItem.rightBarButtonItems?.isEmpty != false && page.navigationItem.additionalOverflowItems == nil)
        let reads = rig.reads.count
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(1500)) { rig.reads.count == reads }, "the job is still read")

        rig.locks.noteCreated(rig.project)
        #expect(await rig.eventually { !rig.isCovered(page) && rig.says(Self.words, in: page.view) && page.title == Self.words })
        #expect(rig.reads.count > reads)
    }

    /// Going part of the way back takes the locked chat under the page away; the page still reads after the unlock.
    @Test func aJobsPageOutlivesTheChatUnderIt() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        try await rig.openChat().openInternalURL("proc://job-1")
        let page = try await rig.page(InternalURLViewController.self)
        #expect(await rig.eventually { rig.says(Self.words, in: page.view) })
        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.isCovered(page) })
        rig.route.updateProperties()
        #expect(rig.route.chat == nil)
        rig.locks.noteCreated(rig.project)
        #expect(await rig.eventually { rig.says(Self.words, in: page.view) })
    }

    @Test func anExtensionsPanelIsCovered() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        rig.connection.extensionSurfaces.apply(
            ExtensionUINotification(
                method: "setWidget", message: nil, notifyType: nil, statusKey: nil, statusText: nil, title: nil, text: nil,
                widgetKey: "chores", widgetLines: nil, widgetPlacement: nil,
                nativeSurface: ExtensionUINativeSurface(
                    version: 1, id: "widget:chores", source: "widget",
                    presentation: ExtensionUINativePresentation(style: "surfacePanel", title: Self.words, subtitle: Self.words),
                    blocks: [.text(
                        base: ExtensionUIBlockBase(id: "body", accessibility: nil),
                        spans: [ExtensionUITextSpan(text: Self.words, role: nil, traits: nil, link: nil)]
                    )],
                    fallback: nil
                )
            ),
            sessionId: "beds"
        )
        try await rig.openChat().openExtensionPanel("widget:chores")
        let page = try await rig.page(ExtensionPanelViewController.self)
        #expect(await rig.eventually { page.title == Self.words && !page.children.isEmpty })
        let reader = try #require(page.children.first)

        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.isCovered(page) && reader.viewIfLoaded?.window == nil }, "the panel is readable under its project's lock")
        #expect(page.title != Self.words && page.navigationItem.subtitle == nil)
        #expect(!rig.says("Extension", in: page.view), "the line that names the chat stayed")

        rig.locks.noteCreated(rig.project)
        #expect(await rig.eventually { !rig.isCovered(page) && page.title == Self.words && !page.children.isEmpty })
    }

    /// Project garden's one changed file and one commit.
    nonisolated private static func git(_ request: URLRequest) throws -> (Data, HTTPURLResponse)? {
        let path = request.url?.path ?? ""
        let diff = WorkspaceReviewDiffResponse(
            workspaceId: "garden", path: "beds/ferns.txt", baselineText: "dry\n", currentText: "\(words)\n", addedLines: 1, removedLines: 1,
            hunks: [WorkspaceReviewDiffHunk(oldStart: 1, oldCount: 1, newStart: 1, newCount: 1, lines: [
                WorkspaceReviewDiffLine(kind: .added, text: words, oldLine: nil, newLine: 1, spans: nil),
            ])],
            revisionCount: nil, cacheKey: nil
        )
        switch path {
        case "/workspaces/garden/git/status":
            return try mockJSONResponse(encoding: GitStatus(
                isGitRepo: true, branch: "main", headSha: "abc1234", ahead: 0, behind: 0, dirtyCount: 2, untrackedCount: 0, stagedCount: 0,
                files: [
                    GitFileStatus(status: " M", path: "beds/ferns.txt", addedLines: 1, removedLines: 1),
                    GitFileStatus(status: " M", path: "beds/moss.txt", addedLines: 1, removedLines: 1),
                ],
                totalFiles: 2, addedLines: 2, removedLines: 2, stashCount: 0, lastCommitMessage: words, lastCommitDate: nil,
                recentCommits: [GitCommitSummary(sha: "abc1234", message: words, date: "2026-08-03")]
            ), for: request)
        case "/workspaces/garden/git/graph":
            return try mockJSONResponse(encoding: CommitGraphResponse(
                commits: [CommitGraphCommit(sha: "abc1234567890", shortSha: "abc1234", parents: [], message: words, date: "2026-08-03T00:00:00Z", refs: [])],
                hasMore: false, worktrees: []
            ), for: request)
        case let commit where commit.hasPrefix("/workspaces/garden/git/commits/") && !commit.hasSuffix("/diff"):
            return try mockJSONResponse(encoding: GitCommitDetail(
                sha: "abc1234", message: words, date: "2026-08-03T00:00:00Z", author: "Fern",
                files: [GitCommitFileInfo(path: "beds/ferns.txt", status: "M", addedLines: 1, removedLines: 1)], addedLines: 1, removedLines: 1
            ), for: request)
        case let diffs where diffs.hasPrefix("/workspaces/garden/git/") && diffs.hasSuffix("diff"):
            return try mockJSONResponse(encoding: diff, for: request)
        default:
            return nil
        }
    }

    enum GitPage: CaseIterable, Sendable { case file, fileList, commit, commitFile }

    /// Changes opened from a chat's link covers itself; so do the pages pushed over it.
    @Test(arguments: GitPage.allCases)
    func aPageOverChangesIsCovered(_ opened: GitPage) async throws {
        let rig = try await Rig()
        defer { rig.end() }
        _ = try await rig.openChat()
        let entry = PaneStackEntry(serverId: rig.serverId, route: .git(workspace: "garden", worktree: nil))
        let changes = try #require(PaneGitScreens.screen(for: entry, root: rig.root, inPane: false, close: {}))
        rig.stack.pushViewController(changes, animated: false)
        func tap(_ words: String, on page: UIViewController) async throws {
            var row: UIButton?
            #expect(await rig.eventually {
                row = timelineAllViews(in: page.view).lazy.compactMap { $0 as? UIButton }.first { $0.accessibilityLabel?.contains(words) == true }
                return row != nil
            })
            try #require(row).sendActions(for: .primaryActionTriggered)
        }
        let page: UIViewController
        switch opened {
        case .file, .fileList:
            try await tap("ferns.txt", on: changes)
            let review = try await rig.page(WorkspaceReviewFileDetailViewController.self)
            #expect(await rig.eventually { review.navigationItem.title == "ferns.txt" && review.navigationItem.leftBarButtonItem != nil })
            page = review
            if opened == .fileList {
                let files = try #require(review.navigationItem.leftBarButtonItem)
                #expect(files.accessibilityIdentifier == "review-file.list.show")
                files.primaryAction?.performWithSender(nil, target: nil)
                _ = try await rig.page(ReviewFileListViewController.self)
            }
        case .commit, .commitFile:
            try await tap(Self.words, on: changes)
            let commit = try await rig.page(CommitDetailViewController.self)
            page = opened == .commit ? commit : try await {
                try await tap("ferns.txt", on: commit)
                return try await rig.page(CommitFileDiffViewController.self)
            }()
        }
        func shows() -> Bool {
            opened == .commit
                ? rig.says(Self.words, in: page.view)
                : timelineAllViews(in: page.view).contains { $0 is DiffReaderView && !isHidden($0, in: page.view) }
        }
        if opened != .fileList { #expect(await rig.eventually { shows() }) }

        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.stack.topViewController === page && rig.isCovered(page) && !shows() }, "it is readable under its project's lock")
        #expect(page.navigationItem.title?.contains("ferns") != true && page.navigationItem.rightBarButtonItems?.isEmpty != false)

        rig.locks.noteCreated(rig.project)
        #expect(await rig.eventually { !rig.isCovered(page) && shows() })
        if opened != .commit { #expect(await rig.eventually { page.navigationItem.title == "ferns.txt" }) }
    }

    private func isHidden(_ view: UIView, in page: UIView) -> Bool {
        sequence(first: view, next: { $0 === page ? nil : $0.superview }).contains(where: \.isHidden)
    }

    // MARK: - Questions

    enum Question: CaseIterable, Sendable { case rename, confirmation, overASheet }

    /// A question of the chat closes with the lock, which is no to it, and doesn't open under one.
    @Test(arguments: Question.allCases)
    func aQuestionGoesWithItsChat(_ question: Question) async throws {
        let rig = try await Rig()
        defer { rig.end() }
        let chat = try await rig.openChat()
        var answer: Bool?
        @MainActor func ask() {
            switch question {
            case .rename:
                chat.presentRenameAlert()
                answer = false
            case .confirmation:
                Confirmation(title: Self.words, actionTitle: "Go", style: .alert)
                    .present(from: chat, anchor: nil, onConfirm: { answer = true }, onCancel: { answer = false })
            case .overASheet:
                let sheet = rig.presented as? UINavigationController
                Task { answer = await Confirmation(title: Self.words, actionTitle: "Go", style: .alert).ask(from: sheet?.topViewController ?? chat) }
            }
        }
        if question == .overASheet {
            Router.present(UIViewController(), presentation: .sheet.inNavigation(), from: chat, theme: rig.root.themeStore)
            #expect(await rig.eventually { rig.presented?.isBeingPresented == false })
        }
        ask()
        func top() -> UIViewController? { question == .overASheet ? rig.presented?.presentedViewController : rig.presented }
        #expect(await rig.eventually { top()?.isBeingPresented == false })
        if question != .rename { #expect(answer == nil) }

        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.isCovered(rig.route) && rig.presented == nil && answer == false }, "it stays over the cover, or nobody hears that it went")
        #expect(rig.window.firstResponderDescendant == nil)

        answer = nil
        ask()
        #expect(await rig.eventually { answer == false })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { rig.presented == nil })
    }

    /// A chat's error goes with it too.
    @Test func anErrorGoesWithItsChat() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        let chat = try await rig.openChat()
        chat.errorAlerts.show(title: "Couldn't send", message: Self.words)
        #expect(await rig.eventually { rig.presented is UIAlertController && rig.presented?.isBeingPresented == false })
        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.isCovered(rig.route) && rig.presented == nil }, "the error stays over the locked chat")
    }

    /// The question about a link from outside the app is none of the page it lands on.
    @Test func aQuestionFromOutsideStays() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        let chat = try await rig.openChat()
        Confirmation(title: "Open the greenhouse?", actionTitle: "Open", style: .alert, followsLocks: false).present(from: chat, anchor: nil) {}
        #expect(await rig.eventually { rig.presented?.isBeingPresented == false })
        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.isCovered(rig.route) })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { rig.presented is UIAlertController })
    }

    // MARK: - Web pages

    private final class ProjectPage: UIViewController, LockedPage {
        var pageLock: ScopedLockTarget?
    }

    @Test func aWebPageGoesWithTheChatItWasOpenedFrom() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        _ = try await rig.openChat()
        let address = try #require(URL(string: "http://127.0.0.1:9/ferns"))
        // As the app's opener asks: from the screen in front.
        InAppBrowserPresenter.present(url: address, from: try #require(Router.focusedScreen(in: rig.window)))
        #expect(await rig.eventually { rig.presented is SFSafariViewController && rig.presented?.isBeingPresented == false })
        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.isCovered(rig.route) && rig.presented == nil }, "the web page stays over the locked chat")

        // A link from elsewhere still opens.
        InAppBrowserPresenter.present(url: address, from: rig.route)
        #expect(await rig.eventually { rig.presented is SFSafariViewController && rig.presented?.isBeingPresented == false })
    }

    enum OnAProjectsPage: CaseIterable, Sendable { case page, signIn, consent }

    /// The main pane, and every iPhone: a project's page or file closes its web page with it, but not a sign-in.
    @Test(arguments: OnAProjectsPage.allCases)
    func aWebPageGoesWithThePageItWasOpenedFromAndASignInStays(_ opened: OnAProjectsPage) async throws {
        let rig = try await Rig()
        defer { rig.end() }
        let page = ProjectPage()
        page.pageLock = rig.project
        rig.stack.setViewControllers([page], animated: false)
        #expect(await rig.eventually { page.view.window != nil })
        let address = try #require(URL(string: "http://127.0.0.1:9/ferns"))
        let request: AppOpenRequest = switch opened {
        case .page: .webLink(address)
        case .signIn: .webLink(address, isSignIn: true)
        case .consent: .consentLink(address)
        }
        rig.follow(request)
        #expect(await rig.eventually { rig.presented is SFSafariViewController && rig.presented?.isBeingPresented == false })

        rig.locks.lock(rig.project.scope)
        if opened == .page {
            #expect(await rig.eventually { rig.presented == nil }, "the web page stays over the locked project")
        } else {
            #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { rig.presented is SFSafariViewController })
        }
    }

    @Test func aSignInGoesWithTheChatItWasOpenedFrom() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        _ = try await rig.openChat()
        rig.follow(.webLink(try #require(URL(string: "http://127.0.0.1:9/ferns")), isSignIn: true))
        #expect(await rig.eventually { rig.presented is SFSafariViewController && rig.presented?.isBeingPresented == false })
        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.isCovered(rig.route) && rig.presented == nil })
    }

    /// An `oppi://browser` link takes the lock of the page it is tapped on; one from another app was on none.
    @Test(arguments: [true, false])
    func aBrowserLinksPaneIsCoveredWithTheChatItWasTappedIn(inTheChat: Bool) async throws {
        let rig = try await Rig(wide: true)
        defer { rig.end() }
        _ = try await rig.openChat()
        let link = try #require(URL(string: "oppi://browser?url=https%3A%2F%2Fgarden.invalid%2Fferns"))
        let origin: OpenOrigin = inTheChat ? .link : .external
        rig.follow(AppOpenRequest(url: link, origin: origin, sourceServerID: inTheChat ? rig.serverId : nil), from: origin)
        let browser = try await rig.browser()

        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.isCovered(rig.route) && rig.isCovered(browser) == inTheChat })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { rig.isCovered(browser) == inTheChat })
    }

    /// A pin carries no lock, so a covered pane offers none.
    @Test func aCoveredWebPagePaneOffersNoPin() async throws {
        let rig = try await Rig(wide: true)
        defer { rig.end() }
        // This device's own address takes no pin.
        let address = try #require(URL(string: "https://garden.invalid/ferns"))
        let browser = try await openPane(address, by: .menu, from: try await rig.openChat(), in: rig)
        let pane = try #require(rig.panes.cell(holding: browser))
        func offersPin() -> Bool {
            // The connection's own setup reads them anew.
            rig.connection.setSplitStreamCapabilitiesForTesting(pins: true)
            return rig.panes.menuItems(for: pane).contains { $0.identifier == "pane.menu.pin" }
        }
        #expect(offersPin())
        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.isCovered(browser) })
        #expect(!offersPin(), "a covered page can be pinned")
        rig.locks.noteCreated(rig.project)
        #expect(offersPin())
    }

    enum OverTheChat: CaseIterable, Sendable { case job, pageWithNoLock, sheetOfAPage }

    /// A link on a page pushed over a chat, also once a lock has taken the chat under it away.
    @Test(arguments: OverTheChat.allCases)
    func aWebPageGoesWithTheChatBelowItsPage(_ page: OverTheChat) async throws {
        let rig = try await Rig()
        defer { rig.end() }
        try await rig.openChat().openInternalURL("proc://job-1")
        var opener: UIViewController = try await rig.page(InternalURLViewController.self)
        switch page {
        case .job:
            rig.locks.lock(rig.project.scope)
            #expect(await rig.eventually { rig.isCovered(opener) })
            rig.route.updateProperties()
            #expect(rig.route.chat == nil)
            rig.locks.noteCreated(rig.project)
            #expect(await rig.eventually { !rig.isCovered(opener) })
            rig.locks.forgetServer(rig.serverId)
        case .pageWithNoLock:
            opener = UIViewController()
            rig.stack.pushViewController(opener, animated: false)
        case .sheetOfAPage:
            let sheet = UIViewController()
            Router.present(sheet, presentation: .sheet.inNavigation(), from: opener, theme: rig.root.themeStore)
            #expect(await rig.eventually { rig.presented?.isBeingPresented == false })
            opener = sheet
        }
        InAppBrowserPresenter.present(url: try #require(URL(string: "http://127.0.0.1:9/ferns")), from: opener)
        func web() -> UIViewController? { page == .sheetOfAPage ? rig.presented?.presentedViewController : rig.presented }
        #expect(await rig.eventually { web() is SFSafariViewController && web()?.isBeingPresented == false })

        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.presented == nil }, "the web page stays over the locked project")
    }

    enum InItsPane: CaseIterable, Sendable { case file, chatsFile, commit }

    /// With no room for one more pane, a link in a split pane opens over the window, and goes with that pane's lock.
    @Test(arguments: InItsPane.allCases)
    func aWebPageGoesWithTheSplitPaneItWasOpenedFrom(_ page: InItsPane) async throws {
        let rig = try await Rig(wide: true, pushes: false)
        defer { rig.end() }
        let panes = rig.root.navigation.panes
        func entry(_ route: PaneRoute) -> WorkspaceStackRouteElement { .entry(PaneStackEntry(serverId: rig.serverId, route: route)) }
        let route: WorkspaceStackRouteElement = switch page {
        case .file, .chatsFile: .linkedFile(.workspaceFile(
                serverId: rig.serverId, workspaceId: "garden", path: "beds/ferns.txt", sourceSessionId: page == .file ? nil : "beds"
            ))
        case .commit: entry(.commit(workspace: "garden", sha: "abc1234"))
        }
        let side = try #require(panes.split(panes.mainLeafID, edge: .right, showing: route))
        while panes.split(panes.mainLeafID, edge: .right, showing: entry(.git(workspace: "garden", worktree: nil))) != nil {}
        rig.panes.syncSplitLeaves()
        rig.panes.focus(cell: side)
        #expect(await rig.eventually { (rig.panes.frontScreen(ofCell: side) as? any LockedPage)?.pageLock != nil })

        AppOpener.presentInAppBrowser(try #require(URL(string: "http://127.0.0.1:9/ferns")), in: rig.window)
        #expect(await rig.eventually { rig.presented is SFSafariViewController && rig.presented?.isBeingPresented == false })
        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.presented == nil }, "the web page stays over the locked project")
    }

    enum PaneOpening: CaseIterable, Sendable { case tap, menu }

    /// On a wide window a link opens in a pane, which its chat's lock covers and the unlock gives back as it was.
    @Test(.timeLimit(.minutes(2)), arguments: PaneOpening.allCases)
    func aWebPagePaneIsCoveredAndNotLoadedAgain(_ opening: PaneOpening) async throws {
        let rig = try await Rig(wide: true)
        defer { rig.end() }
        let chat = try await rig.openChat()
        let address = try #require(URL(string: "http://127.0.0.1:9/ferns"))
        let browser = try await openPane(address, by: opening, from: chat, in: rig)
        let web = try #require(browser.webView)
        web.loadHTMLString("<title>\(Self.words)</title><p>\(Self.words)</p>", baseURL: address)
        // The first page of a test process launches WebKit's own.
        #expect(await waitForMainActorCondition(timeout: .seconds(60)) { web.title == Self.words && !web.isLoading })
        _ = try await web.evaluateJavaScript("window.kept = 7")
        #expect(browser.navigationItem.title == Self.words)
        let pane = try #require(rig.panes.cell(holding: browser))

        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.isCovered(browser) && web.isHidden }, "the web page is readable under its chat's lock")
        #expect(browser.navigationItem.titleView == nil && browser.navigationItem.title != Self.words)
        #expect(browser.navigationItem.rightBarButtonItems?.isEmpty != false && browser.findableContent == nil)
        #expect(rig.panes.cellTitle(pane) == "Web Page")

        rig.locks.noteCreated(rig.project)
        #expect(await rig.eventually { !rig.isCovered(browser) && !web.isHidden && browser.navigationItem.titleView === browser.addressField })
        #expect(browser.webView === web && browser.navigationItem.title == Self.words)
        #expect(try await web.evaluateJavaScript("window.kept") as? Int == 7, "the page was loaded anew")
    }

    /// The lock is saved with the pane, and a link from elsewhere opens in it without the locked page's history.
    @Test func aWebPagePaneKeepsItsLock() async throws {
        let rig = try await Rig(wide: true)
        defer { rig.end() }
        // This device's own address is not saved.
        let address = try #require(URL(string: "https://garden.invalid/ferns"))
        let browser = try await openPane(address, by: .tap, from: try await rig.openChat(), in: rig)
        browser.open(address)
        let web = browser.webView
        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.isCovered(browser) })

        let panes = rig.root.navigation.panes
        let archive = try #require(PaneLayoutArchive(restorable: panes.layout(rootServerId: rig.serverId)))
        let saved = try #require(PaneLayoutArchive.decode(try archive.encoded()))
        let entry = try #require(saved.layout.leaves.flatMap(\.stack).first { $0.route == .browser(address) })
        #expect(!entry.openedIn.isEmpty)
        let restored = PaneSplitScreens.make(entry, root: rig.root, actions: .init(
            show: { _ in }, replaceRoot: { _, _ in }, close: { _ in }, follow: { _ in }, restored: { true }
        ))
        rig.stack.pushViewController(restored, animated: false)
        #expect(await rig.eventually { rig.isCovered(restored) }, "the pane a relaunch brings back is open")
        #expect(restored.navigationItem.title == "Web Page" && !rig.says("garden", in: restored.view))

        rig.stack.setViewControllers([UIViewController()], animated: false)
        rig.panes.focus(cell: panes.mainLeafID)
        let other = try #require(URL(string: "http://127.0.0.1:9/moss"))
        rig.panes.openBrowser(other)
        #expect(await rig.eventually { !rig.isCovered(browser) && browser.url == other })
        #expect(browser.webView !== web)
    }

    private func openPane(
        _ address: URL, by opening: PaneOpening, from chat: ChatViewController, in rig: Rig
    ) async throws -> BrowserPaneViewController {
        switch opening {
        case .tap:
            AppOpener.presentInAppBrowser(address, in: rig.window)
        case .menu:
            let entry = PaneStackEntry(serverId: rig.serverId, route: .browser(address))
            PaneOpenMenu.place(.newPane(.right), from: chat.view) { PaneOpenContent(entry: entry) }
        }
        return try await rig.browser()
    }
}
