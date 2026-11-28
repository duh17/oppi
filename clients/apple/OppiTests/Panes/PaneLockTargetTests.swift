import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// The scoped lock that holds a pane entry's content, and the Git and commit
/// panes that gate themselves on it: a pane on a locked workspace shows the
/// lock cover and loads nothing until the workspace unlocks, as Files does.
@MainActor
@Suite("Pane lock target")
struct PaneLockTargetTests {
    private static let server = "sha256:pane-lock-target"

    private func target(_ route: PaneRoute) -> ScopedLockTarget {
        PaneEntries.lockTarget(PaneStackEntry(serverId: Self.server, route: route))
    }

    @Test func workspaceRoutesTakeTheirWorkspacesLock() {
        let workspace = ScopedLockTarget.workspace(serverId: Self.server, workspaceId: "w")
        let routes: [PaneRoute] = [
            .git(workspace: "w", worktree: nil),
            .git(workspace: "w", worktree: "wt"),
            .commit(workspace: "w", sha: "abc123"),
            .sessions(workspace: "w"),
            .files(workspace: "w", path: "Sources"),
            .file(.workspace(id: "w", worktree: nil), path: "a.md", line: nil),
        ]
        for route in routes {
            #expect(target(route) == workspace, "\(route)")
        }
    }

    @Test func sessionRoutesTakeTheirSessionsLock() {
        let locks = ScopedLockService.shared
        let restore = locks.sessionLookup
        locks.sessionLookup = { _, _ in nil }
        defer { locks.sessionLookup = restore }
        let session = ScopedLockTarget.session(serverId: Self.server, workspaceId: nil, sessionId: "s", isIncognito: false)
        let routes: [PaneRoute] = [
            .session("s"),
            .file(.session("s"), path: "a.md", line: nil),
            .panel(session: "s", id: "p"),
            .read(session: "s", url: "proc://bash-1"),
        ]
        for route in routes {
            #expect(target(route) == session, "\(route)")
        }
    }

    @Test func routesWithoutAWorkspaceTakeTheServersLock() throws {
        let server = ScopedLockTarget.server(Self.server)
        let routes: [PaneRoute] = [
            .sessions(workspace: nil),
            .thread("t"),
            .file(.host, path: "~/a.md", line: nil),
            .hostFiles(path: nil),
            .browser(try #require(URL(string: "https://example.com"))),
            .stream("sim"),
            .local(PaneLocalScreen.terminal(workspaceId: "w").token),
        ]
        for route in routes {
            #expect(target(route) == server, "\(route)")
        }
    }

    // MARK: The Git and commit panes' gate

    private func hasLockCover(_ screen: UIViewController) -> Bool {
        screen.children.contains { $0 is ScopedLockCoverViewController }
    }

    private static func contextBar(in view: UIView) -> WorkspaceContextBarView? {
        if let bar = view as? WorkspaceContextBarView { return bar }
        return view.subviews.lazy.compactMap { contextBar(in: $0) }.first
    }

    private static func contains(_ identifier: String, in view: UIView) -> Bool {
        view.accessibilityIdentifier == identifier || view.subviews.contains { contains(identifier, in: $0) }
    }

    /// Mounts `route`'s pane screen on a locked workspace whose content the
    /// app already holds (`seed`): it is covered, shows none of it, and asks
    /// nothing of the workspace. Unlocked, the cover goes and the content
    /// loads and shows. Locked again, the cover returns and the content goes.
    private func checkGate(
        _ route: PaneRoute,
        seed: (ServerConnection) -> Void = { _ in },
        answer: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)?,
        shows: @escaping (UIViewController) -> Bool
    ) async throws {
        let serverId = "sha256:pane-git-lock-\(UUID().uuidString)"
        let asked = OSAllocatedUnfairLock(initialState: [String]())
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard let answered = try answer(request) else { return nil }
            asked.withLock { $0.append(request.url?.path ?? "") }
            return answered
        })
        let root = try await makeTestAppRoot(
            readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "ready-server.test")
        )
        seed(try #require(root.coordinator.connection(for: serverId)))
        let lock = ScopedLockTarget.workspace(serverId: serverId, workspaceId: "w")
        let locks = ScopedLockService.shared
        locks.lock(lock.scope)
        let window = makeSceneWindow()
        defer {
            window.rootViewController = UIViewController()
            window.isHidden = true
            locks.forgetServer(serverId)
            routes.end()
        }

        let entry = PaneStackEntry(serverId: serverId, route: route)
        let screen = try #require(PaneGitScreens.screen(for: entry, root: root, inPane: true, close: {}))
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        screen.updatePropertiesIfNeeded()
        window.layoutIfNeeded()

        #expect(hasLockCover(screen), "\(route) on a locked workspace opened without its lock cover")
        #expect(!shows(screen), "\(route) laid out the locked workspace's content under the cover")
        #expect(await routes.settle())
        #expect(asked.withLock { $0 }.isEmpty, "\(route) asked for the locked workspace's content: \(asked.withLock { $0 })")

        // What a successful device authentication records for this generation.
        locks.noteCreated(lock)
        let opened = await waitForMainActorCondition(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            return !hasLockCover(screen) && !asked.withLock { $0 }.isEmpty && shows(screen)
        }
        #expect(opened, "unlocking the workspace did not take the cover off and show \(route)")
        #expect(await routes.settle())

        // App Lock's timeout locks the workspace again while the pane is up.
        locks.forgetServer(serverId)
        locks.lock(lock.scope)
        let relocked = await waitForMainActorCondition(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            return hasLockCover(screen) && !shows(screen)
        }
        #expect(relocked, "locking again left \(route)'s content up under the cover")
        window.rootViewController = UIViewController()
        #expect(await routes.settle(), "a request outlived the test that answered it")
    }

    @Test func aGitPaneOnALockedWorkspaceIsCoveredUntilUnlocked() async throws {
        let status = GitStatus(
            isGitRepo: true, branch: "main", headSha: "abc1234", ahead: 0, behind: 0, dirtyCount: 1,
            untrackedCount: 0, stagedCount: 0, files: [], totalFiles: 1, addedLines: 0, removedLines: 0,
            stashCount: 0, lastCommitMessage: "test commit", lastCommitDate: nil, recentCommits: []
        )
        try await checkGate(
            .git(workspace: "w", worktree: nil),
            // An earlier visit left the checkout's status in the store.
            seed: { $0.gitStatusStore.handleGitStatusPush(workspaceId: "w", status: status) },
            answer: { request in
                guard request.url?.path.hasPrefix("/workspaces/w/git") == true else { return nil }
                return try mockBinaryResponse(status: 404, contentType: "application/json", body: Data("{}".utf8), for: request)
            },
            shows: { screen in
                guard let bar = Self.contextBar(in: screen.view) else { return false }
                return !bar.isHidden || bar.context != WorkspaceContextBarView.Context()
            }
        )
    }

    @Test func aCommitPaneOnALockedWorkspaceIsCoveredUntilUnlocked() async throws {
        let detail = GitCommitDetail(
            sha: "abc123", message: "Fix", date: "2026-11-28T00:00:00Z", author: "A",
            files: [GitCommitFileInfo(path: "a.swift", status: "M", addedLines: 1, removedLines: 0)],
            addedLines: 1, removedLines: 0
        )
        let body = try JSONEncoder().encode(detail)
        try await checkGate(
            .commit(workspace: "w", sha: "abc123"),
            answer: { request in
                let path = request.url?.path ?? ""
                if path == "/workspaces/w/git/commits/abc123" {
                    return try mockBinaryResponse(contentType: "application/json", body: body, for: request)
                }
                guard path.hasPrefix("/workspaces/w/quick-actions") else { return nil }
                return try mockBinaryResponse(status: 404, contentType: "application/json", body: Data("{}".utf8), for: request)
            },
            shows: { Self.contains("commit-detail.file", in: $0.view) }
        )
    }
}
