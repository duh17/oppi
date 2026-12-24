import Foundation
import os
import Testing
import UIKit
@testable import Oppi

@Suite("Chat file browser panel")
struct ChatFileBrowserPanelTests {
    @Test func fileBrowserColumnStaysOnRegularWidthInEitherOrientation() {
        #expect(
            FileBrowserColumnPolicy.showsColumn(layoutMode: .adaptive, horizontalSizeClass: .regular)
        )
        #expect(
            FileBrowserColumnPolicy.showsColumn(layoutMode: .adaptive, horizontalSizeClass: .compact) == false
        )
        #expect(
            FileBrowserColumnPolicy.showsColumn(layoutMode: .compactOnly, horizontalSizeClass: .regular) == false
        )
    }

    @MainActor
    @Test func panelReaderUsesTheSessionCheckoutAndServer() throws {
        let inputs = ChatFilePanelInputs(
            sessionId: "session-1",
            workspaceId: "workspace-1",
            serverId: "server-1",
            worktreeId: "wt-agent",
            reviewCommentSelectionScope: nil,
            connection: ServerConnection(),
            apiClient: nil,
            fileIndexStore: FileIndexStore(),
            navigation: SceneNavigation()
        )
        let root = makeTestAppRoot()

        // A tapped file pushes the full reader (own chrome and Edit) on the session checkout.
        let reader = try #require(
            ChatFilePanelViewController.debugBrowserForTesting(root: root, inputs: inputs, workspaceId: "workspace-1")
                .debugPushedReaderForTesting(path: "docs/notes.md", name: "notes.md", size: nil)
        )
        #expect(reader.worktreeId == "wt-agent")
        #expect(reader.serverId == "server-1")
        #expect(reader.source == .workspaceFile)
        #expect(reader.chromeMode == .pushed)
    }

    @MainActor
    @Test func panelUsesSessionFolderOnPlacesServerAndSubagentChatIds() throws {
        let connection = ServerConnection()
        connection.serverCapabilities = ServerInfo.Capabilities(
            sessionStream: nil,
            dictationStream: nil,
            appEventStream: nil,
            surfaces: .init(
                version: 1, agents: false, extensions: false, pairingApprovals: true,
                git: false, serverSettings: false, files: true, hostFiles: false
            ),
            places: .init(version: 2)
        )
        let inputs = ChatFilePanelInputs(
            sessionId: "sess-1.3",
            workspaceId: "project-1",
            serverId: "server-roam",
            worktreeId: nil,
            reviewCommentSelectionScope: nil,
            connection: connection,
            apiClient: nil,
            fileIndexStore: FileIndexStore(),
            navigation: SceneNavigation()
        )
        let root = makeTestAppRoot()
        let reader = try #require(
            ChatFilePanelViewController.debugBrowserForTesting(root: root, inputs: inputs, workspaceId: "project-1")
                .debugPushedReaderForTesting(path: "src/app.ts", name: "app.ts", size: nil)
        )
        #expect(reader.source == .sessionFile(sessionId: "sess-1.3"))
        #expect(reader.worktreeId == nil)
        #expect(reader.serverId == "server-roam")
        #expect(FileBrowserDirectoryRequest.make(
            scope: .session(workspaceId: "project-1", sessionId: "sess-1.3"),
            path: "src/"
        ) == .session(workspaceId: "project-1", sessionId: "sess-1.3", path: "src/"))
    }

    private nonisolated static func makeSessionFolderRouteHandler(
        requestedURLs: OSAllocatedUnfairLock<[URL]>
    ) -> TestURLProtocol.Handler {
        { req in
            if let url = req.url {
                requestedURLs.withLock { $0.append(url) }
            }
            if req.url?.path.contains("/workspaces/proj-1/contents") == true,
               URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "sessionId" && $0.value == "sess-moved" }) == true {
                return try mockJSONResponse(
                    status: 200,
                    json: #"{"path":"src/","entries":[{"name":"app.ts","type":"file","size":42,"modifiedAt":1000}],"truncated":false,"next":null}"#,
                    for: req
                )
            }
            return try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: req)
        }
    }

    @MainActor
    @Test func relativeChatLinkResolvesAgainstSessionFolderOnPlacesServer() async throws {
        let serverId = "sha256:roam-links"
        let requestedURLs = OSAllocatedUnfairLock<[URL]>(initialState: [])
        let scope = TestURLProtocol.routeScope(Self.makeSessionFolderRouteHandler(requestedURLs: requestedURLs))
        defer { scope.end() }

        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.serverCapabilities = ServerInfo.Capabilities(
            sessionStream: nil,
            dictationStream: nil,
            appEventStream: nil,
            surfaces: .init(
                version: 1, agents: false, extensions: false, pairingApprovals: true,
                git: false, serverSettings: false, files: true, hostFiles: false
            ),
            places: .init(version: 2)
        )
        // Intentionally empty workspaceStore.workspaces (Project Tree mode doesn't require workspaceStore).
        connection.workspaceStore.workspaces = []

        let ref = ResourceReference(
            target: "src/app.ts",
            sourceServerID: serverId,
            workspaceID: "proj-1",
            sourceSessionID: "sess-moved",
            fileCandidatePath: "src/app.ts",
            kind: .workspaceFile
        )
        let lookup = try await root.opener.currentWorkspaceFileMatches(for: ref)
        guard case .complete(let matches) = lookup,
              case .workspaceFile(let matched)? = matches.first else {
            Issue.record("Expected session-scoped file match, got \(lookup)")
            return
        }
        #expect(matched.sessionID == "sess-moved")
        #expect(matched.path == "src/app.ts")
        let target = AppOpener.linkedFileTarget(matched, reference: ref)
        #expect(target.kind == WorkspaceLinkedFileKind.sessionFile(path: "src/app.ts", fileName: "app.ts", sessionId: "sess-moved"))
        #expect(requestedURLs.withLock { $0.contains { $0.absoluteString.contains("sessionId=sess-moved") } })

        // Host file references are refused when hostFiles=false (no /files/current?origin=host request).
        let hostRef = ResourceReference(
            target: "~/secret.txt",
            sourceServerID: serverId,
            workspaceID: "proj-1",
            sourceSessionID: "sess-moved",
            fileCandidatePath: "~/secret.txt",
            kind: .hostFile
        )
        let hostLookup = await root.opener.currentHostFileMatches(for: hostRef)
        guard case .complete(let hostMatches) = hostLookup else {
            Issue.record("Expected empty host matches when hostFiles=false, got \(hostLookup)")
            return
        }
        #expect(hostMatches.isEmpty)
    }

    @Test func checkoutSubtitleNamesWorktreeOrWarnsWhenChatIsOnOne() {
        #expect(FileBrowserContentRenderingPolicy.checkoutSubtitle(
            source: .workspaceFile, worktreeId: "wt-agent", sessionWorktreeId: "wt-agent"
        ) == "Worktree wt-agent")
        #expect(FileBrowserContentRenderingPolicy.checkoutSubtitle(
            source: .workspaceFile, worktreeId: nil, sessionWorktreeId: "wt-agent"
        ) == "Main checkout")
        #expect(FileBrowserContentRenderingPolicy.checkoutSubtitle(
            source: .workspaceFile, worktreeId: nil, sessionWorktreeId: nil
        ) == nil)
        #expect(FileBrowserContentRenderingPolicy.checkoutSubtitle(
            source: .hostFile, worktreeId: "wt-agent", sessionWorktreeId: nil
        ) == nil)
    }
}
