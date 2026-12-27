import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// Comments on a chat's diffs that the server keeps (`capabilities.reviewComments`): where they stand, and that a diff
/// on the Git page writes, sends and shows them there, while every other diff stages them on this device as before.
@MainActor
@Suite("Shared review comments", .serialized)
struct SharedReviewTests {
    private static let serverId = "sha256:shared-review"

    // MARK: Where a thread stands

    private nonisolated static func line(_ kind: WorkspaceReviewDiffLine.Kind, _ text: String, _ old: Int?, _ new: Int?) -> WorkspaceReviewDiffLine {
        .init(kind: kind, text: text, oldLine: old, newLine: new, spans: nil)
    }

    /// Beds with peas taken out and two lines put in, then a second hunk.
    private nonisolated static let hunks = [
        WorkspaceReviewDiffHunk(oldStart: 3, oldCount: 2, newStart: 3, newCount: 3, lines: [
            line(.context, "beans", 3, 3), line(.removed, "peas", 4, nil), line(.added, "carrots", nil, 4), line(.added, "leeks", nil, 5),
        ]),
        WorkspaceReviewDiffHunk(oldStart: 20, oldCount: 1, newStart: 21, newCount: 1, lines: [line(.context, "roses", 20, 21)]),
    ]

    private nonisolated static func comment(
        _ id: String = "c1", side: String = "new", line: Int, endLine: Int? = nil, quote: [String], thread: String? = nil,
        body: String = "Too close", author: String = "person", state: String = "draft", elsewhere: Bool = false
    ) -> [String: Any] {
        var json: [String: Any] = [
            "id": id, "path": "beds.md", "side": side, "line": line, "endLine": endLine ?? line, "quote": quote, "body": body,
            "author": author, "name": author == "agent" ? "Agent" : "Ann", "mine": author == "person", "at": 1_785_000_000_000, "state": state,
        ]
        json["thread"] = thread
        if elsewhere { json["elsewhere"] = true }
        return json
    }

    private static func decoded(_ comments: [[String: Any]]) throws -> [SharedReviewComment] {
        try JSONDecoder().decode([SharedReviewComment].self, from: JSONSerialization.data(withJSONObject: comments))
    }

    @Test(arguments: [
        ("by its number", "new", 5, ["leeks"], 3),
        ("on the old side", "old", 4, ["peas"], 1),
        ("moved, by all its lines", "new", 40, ["carrots", "leeks"], 3),
        ("changed: outdated", "new", 4, ["cabbage"], nil),
        ("removed text isn't on the new side", "new", 4, ["peas"], nil),
    ] as [(String, String, Int, [String], Int?)])
    func aThreadStandsUnderItsLastLine(_ name: String, side: String, endLine: Int, quote: [String], row: Int?) throws {
        let comments = try Self.decoded([
            Self.comment(side: side, line: endLine - quote.count + 1, endLine: endLine, quote: quote),
            Self.comment("c2", line: 3, quote: ["beans"], elsewhere: true),
        ])
        let threads = SharedReviewThread.on("beds.md", in: comments)
        #expect(threads.map(\.start.id) == ["c1"], "another repository's comment isn't on this file")
        #expect(threads.first?.row(in: Self.hunks.flatMap(\.lines)) == row, "\(name)")
    }

    @Test func aSelectionIsOnOneSideAndWithinOneHunk() {
        let mixed = SharedReviewLines(rows: [(.context, 3), (.removed, 4), (.added, 4)], in: Self.hunks)
        #expect(mixed?.side == .new && mixed?.line == 3 && mixed?.quote == ["beans", "carrots"])
        let removed = SharedReviewLines(rows: [(.removed, 4)], in: Self.hunks)
        #expect(removed?.side == .old && removed?.line == 4 && removed?.quote == ["peas"])
        #expect(SharedReviewLines(rows: [(.added, 5), (.context, 21)], in: Self.hunks)?.quote == ["leeks"])
        #expect(SharedReviewLines(rows: [], in: Self.hunks) == nil)
    }

    // MARK: The screen

    private final class Server: Sendable {
        let asked = OSAllocatedUnfairLock<[String]>(initialState: [])
        let changes = OSAllocatedUnfairLock<[[String: String]]>(initialState: [])
        /// The line breaks after a change came.
        let isCut = OSAllocatedUnfairLock(initialState: false)
        let comments = OSAllocatedUnfairLock<Data>(initialState: Data(#"{"comments":[]}"#.utf8))
        func answers(_ list: [[String: Any]]) throws {
            let data = try JSONSerialization.data(withJSONObject: ["comments": list])
            comments.withLock { $0 = data }
        }
    }

    private struct Rig {
        let connection: ServerConnection
        let review: WorkspaceReviewFileDetailViewController
        let staged: ChatReviewCommentsController
        let chat: ReviewCommentSelectionRouter
        let window: UIWindow
        @MainActor var reader: DiffReaderView? { timelineAllViews(in: review.view).compactMap { $0 as? DiffReaderView }.first }
    }

    private nonisolated func routes(_ server: Server) -> TestURLProtocol.RouteScope {
        TestURLProtocol.routeScope(mockPageRoutes { request in
            guard let path = request.url?.path else { return nil }
            switch path {
            case "/workspaces/w/git/diff", "/workspaces/w/sessions/s/diff":
                server.asked.withLock { $0.append(path) }
                return try mockJSONResponse(encoding: WorkspaceReviewDiffResponse(
                    workspaceId: "w", path: "beds.md", baselineText: "", currentText: "", addedLines: 2, removedLines: 1,
                    hunks: Self.hunks, revisionCount: nil, cacheKey: nil
                ), for: request)
            case "/sessions/s/review":
                let body = try JSONSerialization.jsonObject(with: Self.body(of: request)) as? [String: Any]
                let change = (body ?? [:]).mapValues { "\($0)" }
                server.changes.withLock { $0.append(change) }
                if server.isCut.withLock({ $0 }) { throw URLError(.timedOut) }
                return try mockJSONResponse(json: String(decoding: server.comments.withLock { $0 }, as: UTF8.self), for: request)
            default:
                return try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
            }
        })
    }

    private func open(shared: Bool, sessionEdits: Bool = false) async throws -> Rig {
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient(host: "shared-review.test"))
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.sessionGit = .init(version: 1)
        connection.serverCapabilities?.reviewComments = shared ? .init(version: 1) : nil
        connection.apiClient?.aiSharing = AISharingGate(serverId: Self.serverId)
        let staged = ChatReviewCommentsController(store: ReviewCommentStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)), keyPrefix: "t"))
        staged.load(localScopeId: "w", sessionId: "s")
        let chat = ReviewCommentSelectionRouter(
            dispatch: { _ in },
            inlineSave: { staged.save(body: $0, request: $1, localScopeId: "w", sessionId: "s") == nil },
            stash: staged
        )
        let review = WorkspaceReviewFileDetailViewController(
            configuration: .init(
                workspaceId: "w", selectedSessionId: "s",
                file: GitFileStatus(status: " M", path: "beds.md", addedLines: 2, removedLines: 1).toReviewFile(),
                showsSessionEdits: sessionEdits,
                reviewCommentSelectionScope: .activeSession(chat)
            ),
            connection: connection, apiClient: connection.apiClient, navigation: SceneNavigation()
        )
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = root
        window.rootViewController = UINavigationController(rootViewController: review)
        window.makeKeyAndVisible()
        let rig = Rig(connection: connection, review: review, staged: staged, chat: chat, window: window)
        try #require(await until(rig) { !timelineAllTextViews(in: review.view).filter { $0.text.contains("carrots") }.isEmpty }, "no diff")
        return rig
    }

    private func until(_ rig: Rig, _ is: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10)) {
            rig.review.updatePropertiesIfNeeded()
            rig.review.view.layoutIfNeeded()
            return `is`()
        }
    }

    private func cards(in rig: Rig) -> [SharedReviewThreadView] {
        timelineAllViews(in: rig.review.view).compactMap { $0 as? SharedReviewThreadView }
    }

    /// Comment on the row with `words`, as the edit menu's Comment does.
    private func write(_ body: String, on words: String, in rig: Rig) async throws {
        try begin(body, on: words, in: rig.review).save.sendActions(for: .touchUpInside)
    }

    /// The same, not saved yet.
    private func begin(_ body: String, on words: String, in review: UIViewController) throws -> (field: UITextView, save: UIButton) {
        let text = try #require(timelineAllTextViews(in: review.view).first { $0.text.contains(words) })
        let reader = try #require(timelineAllViews(in: review.view).compactMap { $0 as? DiffReaderView }.first)
        let menu = reader.textView(text, editMenuForTextIn: (text.text as NSString).range(of: words), suggestedActions: [])
        let comment = try #require(menu?.children.compactMap { $0 as? UIAction }.first { $0.title == "Comment" })
        comment.performWithSender(nil, target: nil)
        let bubble = try #require(timelineAllViews(in: review.view).compactMap { $0 as? ReviewCommentInlineDraftView }.first)
        let field = try #require(timelineAllTextViews(in: bubble).first)
        field.text = body
        field.delegate?.textViewDidChange?(field)
        let save = try #require(timelineAllViews(in: bubble).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "review-comment.inline-save" })
        return (field, save)
    }

    /// The Git sheet of a chat, a file pushed in it, a comment half written on a line, and the lock falls: under the
    /// chat's cover the sheet stays with the words, and after the unlock they are saved and it closes as before.
    @Test(arguments: [true, false])
    func aCommentHalfWrittenOnAChatsGitSheetOutlivesTheLock(shared: Bool) async throws {
        let server = Server()
        let routes = routes(server)
        defer { routes.end() }
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient(host: "shared-review.test"))
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.sessionGit = .init(version: 1)
        connection.serverCapabilities?.reviewComments = shared ? .init(version: 1) : nil
        connection.apiClient?.aiSharing = AISharingGate(serverId: Self.serverId)
        connection.sessionStore.upsert(makeTestSession(id: "s", workspaceId: "w", status: .stopped))
        let locks = ScopedLockService.shared, project = ScopedLockTarget.workspace(serverId: Self.serverId, workspaceId: "w")
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = root
        let route = ChatRouteViewController(target: .init(serverId: Self.serverId, sessionId: "s", workspaceId: "w"), root: root)
        window.rootViewController = UINavigationController(rootViewController: route)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
            locks.forgetServer(Self.serverId)
        }
        func eventually(_ is: () -> Bool) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(10)) {
                window.layoutIfNeeded()
                return `is`()
            }
        }
        func sheet() -> UINavigationController? { window.rootViewController?.presentedViewController as? UINavigationController }
        #expect(await eventually { route.chat != nil })
        // Not kept by the test: a chat that ends takes its sheets along.
        weak var chat = route.chat
        chat?.showPanel(.git)
        #expect(await eventually { sheet()?.topViewController is GitPanelViewController && sheet()?.isBeingPresented == false })
        let git = try #require(sheet())
        let file = WorkspaceReviewFileDetailViewController(
            configuration: .init(
                workspaceId: "w", selectedSessionId: "s",
                file: GitFileStatus(status: " M", path: "beds.md", addedLines: 2, removedLines: 1).toReviewFile(),
                reviewCommentSelectionScope: .activeSession(try #require(chat?.reviewCommentSelectionRouter))
            ),
            connection: connection, apiClient: connection.apiClient, navigation: root.navigation, hostedInPanel: true
        )
        Router.push(file, from: try #require(git.topViewController))
        #expect(await eventually { timelineAllTextViews(in: file.view).contains { $0.text.contains("carrots") } && git.transitionCoordinator == nil })
        // They are on the disk, so an earlier run's are still there.
        func removeStaged() { chat?.reviewComments.stagedComments.forEach { chat?.reviewComments.delete($0) } }
        removeStaged()
        defer { removeStaged() }
        let comment = try begin("Half a thought", on: "carrots", in: file)
        func isCovered() -> Bool { git.view.subviews.contains { $0.accessibilityIdentifier == "scopedLock.cover" } }

        locks.lock(project.scope)
        #expect(await eventually { route.chat == nil && isCovered() })
        locks.noteCreated(project)
        #expect(await eventually { route.chat != nil && !isCovered() })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) {
            sheet() === git && !git.isBeingDismissed && git.topViewController === file && comment.field.window != nil && comment.field.text == "Half a thought"
        })
        #expect(chat != nil && route.chat === chat, "the sheet's ways lead to this chat")

        comment.save.sendActions(for: .touchUpInside)
        #expect(await eventually { shared ? server.changes.withLock { $0.last?["body"] == "Half a thought" } : chat?.reviewComments.stagedComments.map(\.body) == ["Half a thought"] })
        chat?.closePanel(.git)
        #expect(await eventually { sheet() == nil })
    }

    /// A locked project's chat, open for now, with a file's diff in the Git panel beside it or over all of it.
    @MainActor
    private final class PanelRig {
        let root: AppRootEnvironment
        let route: ChatRouteViewController
        let panes: PaneHostController
        let window = makeSceneWindow()
        let file: WorkspaceReviewFileDetailViewController
        /// Not kept by the rig: a chat that ends takes its panel along.
        weak var chat: ChatViewController?
        let locks = ScopedLockService.shared
        let project = ScopedLockTarget.workspace(serverId: SharedReviewTests.serverId, workspaceId: "w")
        var presented: UIViewController? { panes.presentedViewController }
        var isCovered: Bool { route.children.contains { $0 is ScopedLockCoverViewController } }

        init(fills: Bool, parkedViewLifetime: TimeInterval) async throws {
            root = try await makeTestAppRoot(readyServerId: SharedReviewTests.serverId, apiClient: makeTestURLProtocolClient(host: "shared-review.test"))
            let connection = try #require(root.coordinator.connection(for: SharedReviewTests.serverId))
            connection.setSplitStreamCapabilitiesForTesting()
            connection.serverCapabilities?.sessionGit = .init(version: 1)
            connection.serverCapabilities?.reviewComments = .init(version: 1)
            connection.sessionStore.upsert(makeTestSession(id: "s", workspaceId: "w", status: .stopped))
            route = ChatRouteViewController(target: .init(serverId: SharedReviewTests.serverId, sessionId: "s", workspaceId: "w"), root: root)
            panes = PaneHostController(
                primary: UINavigationController(rootViewController: route), panes: root.navigation.panes, parkedViewLifetime: parkedViewLifetime
            )
            panes.traitOverrides.appRootEnvironment = root
            root.navigation.paneArea = panes
            window.frame = CGRect(x: 0, y: 0, width: 1133, height: 744)
            window.traitOverrides.horizontalSizeClass = .regular
            window.traitOverrides.appRootEnvironment = root
            window.rootViewController = panes
            window.makeKeyAndVisible()
            let (window, route, panes) = (window, route, panes)
            func eventually(_ is: () -> Bool) async -> Bool { await SharedReviewTests.eventually(in: window, `is`) }
            #expect(await eventually { route.chat != nil })
            weak var chat = route.chat
            chat?.showPanel(.git)
            #expect(await eventually { panes.shownCompanion != nil && chat?.attachedLeaf.frontScreen is GitPanelViewController })
            let file = WorkspaceReviewFileDetailViewController(
                configuration: .init(
                    workspaceId: "w", selectedSessionId: "s",
                    file: GitFileStatus(status: " M", path: "beds.md", addedLines: 2, removedLines: 1).toReviewFile(),
                    reviewCommentSelectionScope: .activeSession(try #require(chat?.reviewCommentSelectionRouter))
                ),
                connection: connection, apiClient: connection.apiClient, navigation: root.navigation, hostedInPanel: true
            )
            self.file = file
            Router.push(file, from: try #require(chat?.attachedLeaf.frontScreen))
            #expect(await eventually { timelineAllTextViews(in: file.view).contains { $0.text.contains("carrots") } && file.transitionCoordinator == nil })
            if fills { chat?.attachedLeaf.setFillsWindow(true) }
            #expect(await eventually { chat?.attachedLeaf.fillsWindow == fills })
            self.chat = chat
        }

        func eventually(_ is: () -> Bool) async -> Bool { await SharedReviewTests.eventually(in: window, `is`) }

        func end() {
            hideTestWindow(window)
            window.rootViewController = nil
            locks.forgetServer(SharedReviewTests.serverId)
        }
    }

    private static func eventually(in window: UIWindow, _ is: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10)) {
            window.layoutIfNeeded()
            return `is`()
        }
    }

    /// The same where Git opens beside its chat, or over all of it: under the lock nothing of the panel is in sight, also
    /// once its views have left the window (`isLong`), and after the unlock it stands as it was.
    @Test(arguments: [false, true], [false, true])
    func aCommentHalfWrittenInAChatsGitPanelOutlivesTheLock(fills: Bool, isLong: Bool) async throws {
        let server = Server()
        let routes = routes(server)
        defer { routes.end() }
        let rig = try await PanelRig(fills: fills, parkedViewLifetime: isLong ? 0.1 : 10)
        defer { rig.end() }
        let (route, panes, file, locks, project) = (rig.route, rig.panes, rig.file, rig.locks, rig.project)
        weak var chat = rig.chat
        func eventually(_ is: () -> Bool) async -> Bool { await rig.eventually(`is`) }
        let comment = try begin("Half a thought", on: "carrots", in: file)
        #expect(await eventually { comment.field.isFirstResponder })

        locks.lock(project.scope)
        /// Nothing of the panel is drawn, and no keyboard shows its words.
        func isAway() -> Bool {
            route.chat == nil && panes.shownCompanion == nil && !comment.field.isFirstResponder
                && (comment.field.window == nil || comment.field.isHiddenInTree) && (!isLong || comment.field.window == nil)
        }
        #expect(await eventually(isAway))
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300), isAway))
        #expect(rig.isCovered)
        locks.noteCreated(project)
        #expect(await eventually {
            chat != nil && route.chat === chat && chat?.attachedLeaf.frontScreen === file && panes.shownCompanion != nil
                && comment.field.window != nil && !comment.field.isHiddenInTree && comment.field.text == "Half a thought"
        })
        #expect(chat?.attachedLeaf.fillsWindow == fills)

        comment.save.sendActions(for: .touchUpInside)
        #expect(await eventually { server.changes.withLock { $0.last?["body"] == "Half a thought" } && comment.field.window == nil })
        chat?.closePanel(.git)
        #expect(await eventually { panes.shownCompanion == nil })
    }

    enum FromPanel: CaseIterable { case comments, share }

    /// What a page in the panel presents lies over the window: under the lock of the chat beside the panel nothing of it
    /// can be read or used. The system's share sheet may hold words of its own, so it is covered and not closed.
    @Test(arguments: FromPanel.allCases, [false, true])
    func aSheetFromAChatsGitPanelIsBehindTheChatsLock(sheet: FromPanel, fills: Bool) async throws {
        let server = Server()
        let routes = routes(server)
        defer { routes.end() }
        let rig = try await PanelRig(fills: fills, parkedViewLifetime: 10)
        defer { rig.end() }
        switch sheet {
        case .comments:
            let list = ReviewCommentStashViewController(stash: try makeIsolatedReviewComments(stagedCount: 1), onClose: {})
            Router.present(list, presentation: .sheet.inNavigation(), from: rig.file)
        case .share: FileSharePresenter.share(text: "carrots", from: rig.file, sourceItem: nil)
        }
        #expect(await rig.eventually { rig.presented.map { !$0.isBeingPresented } == true })
        let presented = try #require(rig.presented)
        func cover() -> UIView? { presented.view.subviews.first { $0.accessibilityIdentifier == "scopedLock.cover" } }

        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.isCovered && (sheet == .comments ? rig.presented == nil : cover() != nil) })
        guard sheet == .share else { return }
        #expect(rig.presented === presented && cover()?.frame == presented.view.bounds && cover()?.accessibilityViewIsModal == true)
        rig.locks.noteCreated(rig.project)
        #expect(await rig.eventually { !rig.isCovered && cover() == nil })
        #expect(rig.presented === presented)
        presented.dismiss(animated: false)
    }

    /// Nothing is written in the panel, so the lock lets the chat go while its panel, out of sight, is still in the
    /// window: what ends there late (a share after its download, a sheet) opens nothing over the cover.
    @Test func nothingOpensFromThePanelOfAChatTheLockTookAway() async throws {
        let server = Server()
        let routes = routes(server)
        defer { routes.end() }
        let rig = try await PanelRig(fills: false, parkedViewLifetime: 30)
        defer { rig.end() }
        rig.locks.lock(rig.project.scope)
        #expect(await rig.eventually { rig.isCovered && rig.panes.shownCompanion == nil && rig.chat == nil })
        #expect(rig.file.viewIfLoaded?.window != nil)

        FileSharePresenter.share(text: "carrots", from: rig.file, sourceItem: nil)
        var dismissals = 0
        Router.present(
            UIViewController(), presentation: .sheet.inNavigation(), from: rig.file, theme: rig.root.themeStore,
            onDismiss: { dismissals += 1 }
        )
        #expect(dismissals == 0, "not before the caller has gone on")
        #expect(await waitForMainActorConditionToStayTrue(for: .seconds(4)) { rig.presented == nil })
        #expect(dismissals == 1, "a sheet that does not open is not left as open")
        #expect(rig.file.viewIfLoaded?.window != nil)

        rig.locks.noteCreated(rig.project)
        FileSharePresenter.share(text: "carrots", from: rig.file, sourceItem: nil)
        #expect(await rig.eventually { rig.presented.map { !$0.isBeingPresented } == true })
        rig.presented?.dismiss(animated: false)
    }

    enum ClosingAComment: CaseIterable { case popped, dismissed }

    /// A comment holding words while its own dictation runs: going away for good (its page popped, its sheet closed)
    /// tears it down at once and cancels the take; it never forms a weak self while it is deallocating.
    @Test(arguments: ClosingAComment.allCases)
    func aCommentWithWordsAndOwnedDictationLeavesForGood(_ closing: ClosingAComment) async throws {
        let manager = VoiceInputManager()
        let router = ReviewCommentSelectionRouter(
            dispatch: { _ in },
            inlineSave: { _, _ in true },
            voiceInputManager: manager
        )
        let request = ReviewCommentSelectionRequest(
            selectedText: "carrots",
            source: ReviewCommentSourceContext(sessionId: "s", surface: .fullScreenCode)
        )
        let window = makeSceneWindow()
        defer { hideTestWindow(window) }
        weak var weakPage: UIViewController?
        weak var weakDraft: ReviewCommentInlineDraftView?
        let leave: () -> Void

        do {
            let page = UIViewController()
            weakPage = page
            switch closing {
            case .popped:
                let root = UIViewController()
                let navigation = UINavigationController(rootViewController: root)
                window.rootViewController = navigation
                window.makeKeyAndVisible()
                window.layoutIfNeeded()
                navigation.pushViewController(page, animated: false)
                leave = { navigation.popViewController(animated: false) }
            case .dismissed:
                let root = UIViewController()
                window.rootViewController = root
                window.makeKeyAndVisible()
                window.layoutIfNeeded()
                let navigation = UINavigationController(rootViewController: page)
                navigation.modalPresentationStyle = .fullScreen
                root.present(navigation, animated: false)
                leave = { root.dismiss(animated: false) }
            }
            window.layoutIfNeeded()
            ReviewCommentInlineDraftPresenter.present(sourceView: page.view, request: request, router: router, text: "Half a thought")
            weakDraft = timelineAllViews(in: page.view).compactMap { $0 as? ReviewCommentInlineDraftView }.first
            let field = try #require(weakDraft.flatMap { timelineAllTextViews(in: $0).first })
            #expect(field.text == "Half a thought")
        }

        manager._testState = .recording
        manager._testActiveRecordingSource = ComposerShared.VoiceInputOwner.reviewCommentInline.rawValue
        leave()
        window.layoutIfNeeded()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { weakDraft == nil && weakPage == nil })
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { !manager.isRecording && !manager.isPreparing })
    }

    @Test func aCommentIsSavedOnTheServerShownUnderItsLineAndSentFromTheSheet() async throws {
        let server = Server()
        let routes = routes(server)
        defer { routes.end() }
        let rig = try await open(shared: true)
        defer { hideTestWindow(rig.window) }
        #expect(server.asked.withLock { $0 } == ["/workspaces/w/git/diff"], "the diff the server's page shows")
        let height = try #require(rig.reader).contentHeightForTesting

        try server.answers([Self.comment(line: 4, quote: ["carrots"])])
        try await write("Too close", on: "carrots", in: rig)
        #expect(await until(rig) { cards(in: rig).count == 1 })
        let change = try #require(server.changes.withLock { $0.first })
        #expect(change["action"] == "comment" && change["path"] == "beds.md" && change["side"] == "new" && change["line"] == "4")
        #expect(rig.staged.stagedCount == 0)
        let card = try #require(cards(in: rig).first)
        #expect(await until(rig) { (rig.reader?.contentHeightForTesting ?? 0) >= height + card.bounds.height && card.bounds.height > 40 })
        let text = try #require(timelineAllTextViews(in: rig.review.view).first { $0.text.contains("leeks") })
        let next = text.layoutManager.boundingRect(
            forGlyphRange: text.layoutManager.glyphRange(forCharacterRange: (text.text as NSString).range(of: "leeks"), actualCharacterRange: nil),
            in: text.textContainer
        )
        let frame = card.convert(card.bounds, to: text)
        #expect(frame.maxY <= next.minY + 1 && frame.minY > 20, "the card covers no line: \(frame), next at \(next)")

        // The agent answers and resolves; another comment's line is gone.
        rig.connection._setActiveSessionIdForTesting("s")
        rig.connection.handleActiveSessionUI(.reviewComments(try Self.decoded([
            Self.comment(line: 4, quote: ["carrots"], state: "resolved"),
            Self.comment("c2", line: 9, quote: ["cabbage"], body: "Still here?"),
            Self.comment("c3", line: 4, quote: ["carrots"], thread: "c1", body: "Moved them", author: "agent", state: "resolved"),
        ])), sessionId: "s")
        #expect(await until(rig) {
            let shown = labels(in: rig)
            return cards(in: rig).count == 2 && shown.contains { $0.contains("Resolved") } && shown.contains("Still here?") && shown.contains("cabbage")
        }, "\(labels(in: rig))")

        let shared = try #require(rig.connection.sharedReview("s"))
        #expect(shared.stagedComments.map(\.body) == ["Still here?"])
        #expect(shared.sendStaged?.title() == "Send 1 comment")
        try server.answers([Self.comment("c2", line: 9, quote: ["cabbage"], state: "open")])
        #expect(await shared.sendStaged?.perform(rig.review) == nil)
        let sent = try #require(server.changes.withLock { $0.last })
        #expect(sent["action"] == "send" && sent["sharing"] != nil && sent["requestId"]?.isEmpty == false)
        #expect(shared.stagedCount == 0)
        _ = await routes.settle()
    }

    @Test func aSendWithoutAnAnswerGoesByTheSameIdUntilTheDraftsChange() async throws {
        let server = Server()
        let routes = routes(server)
        defer { routes.end() }
        let client = makeTestURLProtocolClient(host: "shared-review.test")
        client.aiSharing = AISharingGate(serverId: Self.serverId)
        let review = SharedReview(sessionId: "s") { client }
        let screen = UIViewController()
        func send(_ drafts: [[String: Any]]) async throws -> String? {
            review.take(try Self.decoded(drafts))
            return await review.sendStaged?.perform(screen)
        }
        let draft = Self.comment(line: 4, quote: ["carrots"])
        server.isCut.withLock { $0 = true }
        #expect(try await send([draft]) != nil)
        #expect(try await send([draft]) != nil)
        #expect(try await send([draft, Self.comment("c2", line: 5, quote: ["leeks"])]) != nil)
        #expect(try await send([Self.comment(line: 4, quote: ["carrots"], body: "Far too close")]) != nil)
        let ids = server.changes.withLock { $0.compactMap { $0["requestId"] } }
        try #require(ids.count == 4)
        #expect(ids[0] == ids[1] && Set(ids).count == 3, "\(ids)")
        _ = await routes.settle()
    }

    /// A comment that comes in above, in the part in sight or in one before it, leaves the line being read where it is.
    @Test(arguments: [380, 60])
    func theLineBeingReadStaysWhenACommentComesInAbove(line: Int) async throws {
        let lines = (1...900).map { (row: Int) in Self.line(.added, "row \(row)", nil, row) }
        let reader = DiffReaderView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        reader.applyReaderPreferencesForTesting(FullScreenReaderPreferences(textScale: 1, wrapsText: true))
        let window = makeSceneWindow()
        defer { hideTestWindow(window) }
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.addSubview(reader)
        reader.setDiff(hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 900, lines: lines)], filePath: "beds.md")
        let list = try #require(timelineAllScrollViews(in: reader).first { $0 is UICollectionView })
        func top(of row: String) -> CGFloat? {
            guard let text = timelineAllTextViews(in: reader).first(where: { ($0.text + "\n").contains(row + "\n") }) else { return nil }
            let glyphs = text.layoutManager.glyphRange(forCharacterRange: (text.text as NSString).range(of: row), actualCharacterRange: nil)
            return text.convert(text.layoutManager.boundingRect(forGlyphRange: glyphs, in: text.textContainer), to: reader).minY
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { reader.layoutIfNeeded(); return top(of: "row 5") != nil })
        // Down in steps, as a reader comes there, so that the parts above are measured.
        for _ in 0..<200 where top(of: "row 400") == nil || list.contentOffset.y < 100 {
            list.contentOffset.y += 80
            reader.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        list.contentOffset.y += try #require(top(of: "row 400")) - 100
        try await Task.sleep(for: .milliseconds(300))
        reader.layoutIfNeeded()
        let place = try #require(top(of: "row 400"))
        let height = reader.contentHeightForTesting
        let card = SharedReviewThread.on("beds.md", in: try Self.decoded([Self.comment(line: line, quote: ["row \(line)"])]))
        reader.setThreads(card) { thread, isOutdated, _ in SharedReviewThreadView(thread: thread, isOutdated: isOutdated) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { reader.layoutIfNeeded(); return reader.contentHeightForTesting > height + 40 }, "no card")
        #expect(abs((top(of: "row 400") ?? 0) - place) < 1, "moved from \(place) to \(String(describing: top(of: "row 400")))")
    }

    /// A server without it, and the files the chat's own edits touched: the edits' diff, comments staged here.
    @Test(arguments: [(false, false), (true, true)])
    func elsewhereItIsAsBefore(shared: Bool, sessionEdits: Bool) async throws {
        let server = Server()
        let routes = routes(server)
        defer { routes.end() }
        let rig = try await open(shared: shared, sessionEdits: sessionEdits)
        defer { hideTestWindow(rig.window) }
        #expect(server.asked.withLock { $0 } == ["/workspaces/w/sessions/s/diff"])
        try await write("Too close", on: "carrots", in: rig)
        #expect(await until(rig) { rig.staged.stagedCount == 1 })
        #expect(server.changes.withLock { $0.isEmpty } && cards(in: rig).isEmpty)
        _ = await routes.settle()
    }

    private func labels(in rig: Rig) -> [String] {
        cards(in: rig).flatMap { timelineAllViews(in: $0) }.compactMap { ($0 as? UILabel)?.text }
    }

    private nonisolated static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var (data, buffer) = (Data(), [UInt8](repeating: 0, count: 4096))
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
        return data
    }
}
