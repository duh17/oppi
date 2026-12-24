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
