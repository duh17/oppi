import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// Git where the server goes by the folder each chat works in (`capabilities.sessionGit`): the chat's
/// Git button and panel, with every request naming the chat.
@MainActor
@Suite("Git of a chat's own folder", .serialized)
struct SessionGitTests {
    private static let serverId = "sha256:session-git"
    private nonisolated static let sha = "abc1234567890"
    /// What a row of the graph opens its commit by.
    private nonisolated static let shortSha = "abc1234"

    /// The Git requests that went out: path, and the chat each named.
    private typealias Asked = OSAllocatedUnfairLock<[(path: String, session: String?)]>

    private static func routes(_ asked: Asked) -> TestURLProtocol.RouteScope {
        TestURLProtocol.routeScope(mockPageRoutes { request in
            guard let url = request.url, url.path.hasPrefix("/workspaces/w/") else { return nil }
            let named = request.queryValue("selectedSessionId")
            if url.path.contains("/git/") { asked.withLock { $0.append((url.path, named)) } }
            switch url.path {
            case "/workspaces/w/git/status":
                return try mockJSONResponse(encoding: status, for: request)
            case "/workspaces/w/git/graph":
                return try mockJSONResponse(encoding: CommitGraphResponse(
                    commits: [CommitGraphCommit(
                        sha: sha, shortSha: shortSha, parents: [], message: "Plant beans", date: "2026-08-03T00:00:00Z", refs: []
                    )],
                    hasMore: false,
                    worktrees: []
                ), for: request)
            case "/workspaces/w/git/commits/\(shortSha)":
                return try mockJSONResponse(encoding: GitCommitDetail(
                    sha: sha, message: "Plant beans", date: "2026-08-03T00:00:00Z", author: "Ann", files: [], addedLines: 0, removedLines: 0
                ), for: request)
            case "/workspaces/w/git/commits/\(sha)/diff":
                return try mockJSONResponse(encoding: WorkspaceReviewDiffResponse(
                    workspaceId: "w", path: "beds/north.md", baselineText: "old\n", currentText: "new\n",
                    addedLines: 2, removedLines: 1, hunks: [], revisionCount: nil, cacheKey: nil
                ), for: request)
            case "/workspaces/w/git/diff":
                return try mockJSONResponse(encoding: WorkspaceReviewDiffResponse(
                    workspaceId: "w", path: "beds/north.md", baselineText: "old\n", currentText: "new\n",
                    addedLines: 2, removedLines: 1, hunks: [], revisionCount: nil, cacheKey: nil
                ), for: request)
            default:
                return try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
            }
        })
    }

    private nonisolated static var status: GitStatus {
        GitStatus(
            isGitRepo: true, branch: "beans", headSha: "abc1234", ahead: 0, behind: 0, dirtyCount: 2, untrackedCount: 0, stagedCount: 0,
            files: [
                GitFileStatus(status: " M", path: "beds/north.md", addedLines: 2, removedLines: 1),
                GitFileStatus(status: " M", path: "plan.md", addedLines: 1, removedLines: 0),
            ],
            totalFiles: 2, addedLines: 3, removedLines: 1, stashCount: 0, lastCommitMessage: "Plant beans", lastCommitDate: nil, recentCommits: []
        )
    }

    /// A chat that edited `beds/north.md`. The server's `surfaces.git` is off, as such a server sends it.
    private func makeChat(bySession: Bool, surfacesGit: Bool = false) async throws -> (AppRootEnvironment, ServerConnection, ChatViewController) {
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient(host: "session-git.test"))
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.surfaces = try JSONDecoder().decode(ServerInfo.ServerSurfacesCapability.self, from: Data("""
        {"version":1,"agents":false,"extensions":false,"pairingApprovals":true,"git":\(surfacesGit),"serverSettings":false}
        """.utf8))
        connection.serverCapabilities?.sessionGit = bySession ? .init(version: 1) : nil
        var session = makeTestSession(id: "s", workspaceId: "w")
        session.changeStats = SessionChangeStats(mutatingToolCalls: 1, filesChanged: 1, changedFiles: ["beds/north.md"])
        connection.sessionStore.upsert(session)
        let chat = ChatViewController(
            sessionId: "s", connection: connection, navigation: SceneNavigation(), historyPort: FakeChatSessionHistory()
        )
        return (root, connection, chat)
    }

    @Test func theChatOffersGitAndEveryRequestNamesIt() async throws {
        let asked = Asked(initialState: [])
        let routes = Self.routes(asked)
        defer { routes.end() }
        let (root, connection, chat) = try await makeChat(bySession: true)
        #expect(!connection.offersGit)
        #expect(chat.mayHaveGit)

        chat.loadGitStatus()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { chat.gitBarSummary?.branch == "beans" })
        #expect(chat.gitBarSummary?.changedFiles == 1, "the chat's own files, as in any shared checkout")
        #expect(connection.gitStatusStore.status(workspaceId: "w", worktreeId: nil) == nil, "not the project's folder")

        let panel = chat.gitPanelController(hostedInPanel: true)()
        let navigation = UINavigationController(rootViewController: panel)
        // Without a scene a pushed page never appears, and it loads when it appears.
        let window = makeSceneWindow()
        defer { hideTestWindow(window) }
        window.traitOverrides.appRootEnvironment = root
        window.rootViewController = navigation
        window.makeKeyAndVisible()

        func shown() -> String {
            "shown: \(navigation.viewControllers.map { "\(type(of: $0))" }), asked: \(asked.withLock { $0.map(\.path) })"
        }

        try await tap("Plant beans", in: panel)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            navigation.topViewController is CommitDetailViewController
                && asked.withLock { $0.contains { $0.path == "/workspaces/w/git/commits/\(Self.shortSha)" } }
        }, "\(shown())")
        // UIKit takes no change of a stack that still moves.
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { navigation.transitionCoordinator == nil })
        navigation.popViewController(animated: false)
        #expect(navigation.topViewController === panel)
        try await tap("north.md", in: panel)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            navigation.topViewController is WorkspaceReviewFileDetailViewController
                && asked.withLock { $0.contains { $0.path == "/workspaces/w/git/diff" } }
        }, "\(shown())")
        let review = try #require(navigation.topViewController as? WorkspaceReviewFileDetailViewController)
        #expect(review.currentFileViewerConfiguration.source == .sessionFile(sessionId: "s"), "the file in the chat's folder")

        _ = await routes.settle()
        let requests = asked.withLock { $0 }
        #expect(Set(requests.map(\.path)).isSuperset(of: [
            "/workspaces/w/git/status", "/workspaces/w/git/graph", "/workspaces/w/git/diff",
        ]))
        #expect(requests.allSatisfy { $0.session == "s" }, "\(requests)")
    }

    /// This server pushes no status: the chat asks again after its edits and at the end of a run.
    @Test func theStatusFollowsTheChatsOwnWork() async throws {
        let asked = Asked(initialState: [])
        let routes = Self.routes(asked)
        defer { routes.end() }
        let (_, _, chat) = try await makeChat(bySession: true)
        func asks() -> Int { asked.withLock { $0.count { $0.path.hasSuffix("/git/status") } } }

        let running = try #require(chat.sessionGitWork)
        chat.followSessionGit(from: nil, to: running)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { asks() == 1 && chat.gitBarSummary != nil })
        chat.followSessionGit(from: running, to: .init(edits: running.edits + 1, isRunning: true))
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { asks() == 2 })
        chat.followSessionGit(from: .init(edits: 2, isRunning: true), to: .init(edits: 2, isRunning: false))
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { asks() == 3 })
        _ = await routes.settle()
    }

    @Test(arguments: [true, false])
    func aServerWithoutItStaysAsItWas(git: Bool) async throws {
        let asked = Asked(initialState: [])
        let routes = Self.routes(asked)
        defer { routes.end() }
        let (_, connection, chat) = try await makeChat(bySession: false, surfacesGit: git)
        #expect(chat.mayHaveGit == git)
        #expect(chat.sessionGitWork == nil)
        chat.loadGitStatus()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            connection.gitStatusStore.status(workspaceId: "w", worktreeId: nil)?.branch == "beans"
        })
        #expect(asked.withLock { $0.allSatisfy { $0.session == nil } })
    }

    /// A commit viewer opened while the connection still has no client loads
    /// its commit once the client arrives.
    @MainActor
    @Test func aCommitOpenedBeforeTheClientArrivesLoadsWhenItDoes() async throws {
        let asked = Asked(initialState: [])
        let routes = Self.routes(asked)
        defer { routes.end() }
        let connection = ServerConnection()
        connection.sessionStore.switchServer(to: Self.serverId)
        let viewer = ChatTimelineDestinationPresenter.commitViewer(
            workspaceId: "w",
            sha: Self.shortSha,
            reviewCommentSelectionScope: nil,
            connection: connection
        )
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = makeTestAppRoot()
        window.rootViewController = UINavigationController(rootViewController: viewer)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }
        func labels() -> [String] {
            viewer.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return timelineAllViews(in: viewer.view).compactMap { ($0 as? UILabel)?.text }
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            labels().contains("Server is offline.")
        }, "a commit with no client says why it is empty")

        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "session-git.test"))
        viewer.setNeedsUpdateProperties()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            labels().contains("Plant beans")
        }, "the commit loads once the connection's client arrives")
        #expect(asked.withLock { $0.contains { $0.path == "/workspaces/w/git/commits/\(Self.shortSha)" } })
        _ = await routes.settle()
    }

    /// A review file opened while the connection still has no client loads its
    /// diff once the client arrives.
    @MainActor
    @Test func aReviewFileOpenedBeforeTheClientArrivesLoadsWhenItDoes() async throws {
        let asked = Asked(initialState: [])
        let routes = Self.routes(asked)
        defer { routes.end() }
        let connection = ServerConnection()
        connection.sessionStore.switchServer(to: Self.serverId)
        let review = WorkspaceReviewFileDetailViewController(
            configuration: .init(
                workspaceId: "w",
                selectedSessionId: nil,
                file: GitFileStatus(status: " M", path: "beds/north.md", addedLines: 2, removedLines: 1).toReviewFile(),
                reviewCommentSelectionScope: nil
            ),
            connection: connection,
            navigation: SceneNavigation()
        )
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = makeTestAppRoot()
        window.rootViewController = UINavigationController(rootViewController: review)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }
        func labels() -> [String] {
            review.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return timelineAllViews(in: review.view).compactMap { ($0 as? UILabel)?.text }
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            labels().contains("Server is offline.")
        }, "a review file with no client says why it is empty")

        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "session-git.test"))
        review.setNeedsUpdateProperties()
        let loaded = await waitForMainActorCondition(timeout: .seconds(5)) {
            review.setNeedsUpdateProperties()
            review.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return !labels().contains("Server is offline.")
                && timelineAllViews(in: review.view).contains { $0 is DiffReaderView }
        }
        #expect(loaded, "the review loads its diff once the connection's client arrives")
        #expect(asked.withLock { $0.contains { $0.path == "/workspaces/w/git/diff" } })
        _ = await routes.settle()
    }

    /// A commit file's diff opened while the connection still has no client
    /// loads its diff once the client arrives.
    @MainActor
    @Test func aCommitFileDiffOpenedBeforeTheClientArrivesLoadsWhenItDoes() async throws {
        let asked = Asked(initialState: [])
        let routes = Self.routes(asked)
        defer { routes.end() }
        let connection = ServerConnection()
        connection.sessionStore.switchServer(to: Self.serverId)
        let diff = CommitFileDiffViewController(
            configuration: .init(
                workspaceId: "w",
                sha: Self.sha,
                file: GitCommitFileInfo(path: "beds/north.md", status: "M", addedLines: 2, removedLines: 1),
                gitSessionId: nil,
                reviewCommentSelectionScope: nil,
                sharedReview: nil
            ),
            connection: connection
        )
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = makeTestAppRoot()
        window.rootViewController = UINavigationController(rootViewController: diff)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }
        func labels() -> [String] {
            diff.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return timelineAllViews(in: diff.view).compactMap { ($0 as? UILabel)?.text }
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            labels().contains("Server is offline.")
        }, "a commit file diff with no client says why it is empty")

        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "session-git.test"))
        diff.setNeedsUpdateProperties()
        let loaded = await waitForMainActorCondition(timeout: .seconds(5)) {
            diff.setNeedsUpdateProperties()
            diff.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return !labels().contains("Server is offline.")
                && timelineAllViews(in: diff.view).contains { $0 is DiffReaderView }
        }
        #expect(loaded, "the commit file diff loads once the connection's client arrives")
        #expect(asked.withLock { $0.contains { $0.path == "/workspaces/w/git/commits/\(Self.sha)/diff" } })
        _ = await routes.settle()
    }

    /// A review of an image (a rendered file, not a text diff) opened while the
    /// connection still has no client loads the picture once the client arrives.
    @MainActor
    @Test func aReviewImageOpenedBeforeTheClientArrivesLoadsWhenItDoes() async throws {
        let asked = Asked(initialState: [])
        let png = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard let path = request.url?.path else { return nil }
            if path.contains("/git/") { asked.withLock { $0.append((path, request.queryValue("selectedSessionId"))) } }
            switch path {
            case "/files/current":
                return try mockBinaryResponse(status: 200, contentType: "image/png", body: png, for: request)
            case "/workspaces/w/quick-actions":
                return try mockJSONResponse(encoding: WorkspaceQuickActionsResponse(actions: []), for: request)
            case "/pins":
                return try mockJSONResponse(json: #"{"revision":1,"pins":[]}"#, for: request)
            default:
                return nil
            }
        })
        defer { routes.end() }
        let connection = ServerConnection()
        connection.sessionStore.switchServer(to: Self.serverId)
        let review = WorkspaceReviewFileDetailViewController(
            configuration: .init(
                workspaceId: "w",
                selectedSessionId: nil,
                file: GitFileStatus(status: " M", path: "art/logo.png", addedLines: 0, removedLines: 0).toReviewFile(),
                reviewCommentSelectionScope: nil
            ),
            connection: connection,
            navigation: SceneNavigation()
        )
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = makeTestAppRoot()
        window.rootViewController = UINavigationController(rootViewController: review)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }
        func labels() -> [String] {
            review.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return timelineAllViews(in: review.view).compactMap { ($0 as? UILabel)?.text }
        }
        func imageShown() -> Bool {
            review.children.compactMap { $0 as? FileViewerViewController }.contains { viewer in
                viewer.updatePropertiesIfNeeded()
                return viewer.children.contains { $0 is FullScreenImageViewController }
            }
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            labels().contains("Not connected")
        }, "a rendered file with no client says it is not connected")

        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "session-git.test"))
        review.setNeedsUpdateProperties()
        let loaded = await waitForMainActorCondition(timeout: .seconds(5)) {
            review.setNeedsUpdateProperties()
            review.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return imageShown() && !labels().contains("Not connected")
        }
        #expect(loaded, "the image loads once the connection's client arrives")
        _ = await routes.settle()
    }

    private func tap(_ label: String, in panel: UIViewController) async throws {
        func button(in view: UIView) -> UIButton? {
            if let button = view as? UIButton, button.accessibilityLabel?.contains(label) == true { return button }
            return view.subviews.lazy.compactMap { button(in: $0) }.first
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            panel.updatePropertiesIfNeeded()
            panel.view.layoutIfNeeded()
            return button(in: panel.view) != nil
        }, "no row \(label)")
        try #require(button(in: panel.view)).sendActions(for: .primaryActionTriggered)
    }
}
