import Foundation
import Testing
@testable import Oppi

/// Session content access wiring against a real `ServerConnection` and a real
/// `APIClient` whose transport is a recording URLProtocol. The oracle is the
/// HTTP request that leaves the client, so these prove readiness, cancellation,
/// and source identity without asserting how call sites are spelled.
@MainActor
@Suite("Session content access", .serialized)
struct SessionContentAccessTests {
    init() { RecordingContentProtocol.reset() }

    @Test("Session file waits for client and workspace metadata, then reads the bound session")
    func sessionFileWaitsForClientAndWorkspace() async throws {
        let sessionStore = SessionStore()
        let polls = PollCounter()
        let client = try makeClient(host: "server-a.test")
        // Client is ready on poll 2 but the session's workspace only arrives on
        // poll 4: a cached row must keep waiting instead of guessing a workspace.
        let content = SessionContentAccess(
            apiClient: {
                let poll = polls.next()
                if poll == 4 {
                    sessionStore.upsert(makeTestSession(id: "s-bound", workspaceId: "w1"))
                }
                return poll >= 2 ? client : nil
            },
            serverId: { nil },
            sessionStore: sessionStore,
            workspaceStore: WorkspaceStore(),
            readinessPoll: .milliseconds(1)
        )

        let data = try await content.fetchSessionFileData(
            workspaceId: nil,
            sessionId: "s-bound",
            path: "notes/a.txt"
        )

        // The request could only leave after the workspace resolved.
        #expect(polls.count == 5)
        let request = try #require(RecordingContentProtocol.requests.first)
        #expect(RecordingContentProtocol.requests.count == 1)
        #expect(request.url?.host == "server-a.test")
        expectCurrentFile(request, origin: "session", sessionId: "s-bound", file: "notes/a.txt")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk_test")
        #expect(String(data: data, encoding: .utf8) == request.url?.absoluteString)
    }

    @Test("Timeline user rows read session files for the timeline's own workspace and session")
    func timelineUserRowReaderTargetsBoundWorkspaceAndSession() async throws {
        let harness = makeTimelineHarness(sessionId: "s-row")
        harness.connection.setAPIClientForTesting(try makeClient(host: "server-a.test"))
        harness.coordinator.apply(
            configuration: makeTimelineConfiguration(
                sessionId: "s-row",
                reducer: harness.reducer,
                toolOutputStore: harness.toolOutputStore,
                toolArgsStore: harness.toolArgsStore,
                connection: harness.connection,
                scrollController: harness.scrollController,
                audioPlayer: harness.audioPlayer,
                workspaceId: "w-row"
            ),
            to: harness.collectionView
        )

        let row = try #require(harness.coordinator.userRowConfiguration(
            itemID: "user-1",
            item: .userMessage(id: "user-1", text: "see notes", timestamp: Date())
        ))
        let read = try #require(row.fetchWorkspaceFileData)
        _ = try await read("notes/a.txt")

        let request = try #require(RecordingContentProtocol.requests.first)
        #expect(RecordingContentProtocol.requests.count == 1)
        #expect(request.url?.host == "server-a.test")
        expectCurrentFile(request, origin: "session", sessionId: "s-row", file: "notes/a.txt")
    }

    @Test("Connection supplies its current client and server-scoped workspace catalog")
    func connectionSuppliesCurrentClientAndCatalog() async throws {
        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials(fingerprint: "server-a"))
        connection.setAPIClientForTesting(try makeClient(host: "old-server.test"))
        connection.setAPIClientForTesting(try makeClient(host: "new-server.test"))
        // Only the connected server's partition knows this sandbox workspace.
        var sandbox = makeTestWorkspace(id: "w1")
        sandbox.runtime = .sandbox
        connection.workspaceStore.upsert(sandbox, serverId: "server-a")

        _ = try await connection.sessionContent.fetchHostFile(
            path: "/tmp/a.png",
            holding: nil,
            workspaceId: "w1",
            sessionId: "s-bound",
            worktreeId: nil
        )

        let request = try #require(RecordingContentProtocol.requests.first)
        #expect(RecordingContentProtocol.requests.count == 1)
        #expect(request.url?.host == "new-server.test")
        expectCurrentFile(request, origin: "session", sessionId: "s-bound", file: "tmp/a.png")
    }

    @Test("Stored attachments read from the session's attachment route")
    func attachmentsUseTheSessionRoute() async throws {
        let connection = ServerConnection()
        connection.setAPIClientForTesting(try makeClient(host: "server-a.test"))
        let content = connection.sessionContent

        _ = try await content.fetchSessionAttachment(sessionId: "s1", attachmentId: "a1")
        let source = try await content.makeSessionAttachmentMediaSource(
            sessionId: "s1",
            attachmentId: "a2",
            contentTypeHint: "video/mp4",
            sourceFileExtension: "mp4"
        )

        #expect(RecordingContentProtocol.requests.compactMap { $0.url?.path } == ["/sessions/s1/attachments/a1"])
        #expect(source.url.path == "/sessions/s1/attachments/a2")
        #expect(source.contentTypeHint == "video/mp4")
    }

    @Test("Tool-row HTML page context matches chat links and gates folder reads on htmlPageFolders")
    func toolRowHTMLPageContextMatchesChatLinksAndGatesOnCapability() async throws {
        let connection = ServerConnection()
        let client = try makeClient(host: "server-a.test")
        connection.setAPIClientForTesting(client)
        var hostWorkspace = makeTestWorkspace(id: "w-host")
        hostWorkspace.runtime = .host
        hostWorkspace.hostMount = "/Users/me/project"
        connection.workspaceStore.upsert(hostWorkspace, serverId: "server-a")
        var sandboxWorkspace = makeTestWorkspace(id: "w-sandbox")
        sandboxWorkspace.runtime = .sandbox
        connection.workspaceStore.upsert(sandboxWorkspace, serverId: "server-a")

        let content = connection.sessionContent

        // Empty or broad folders stay entry-only (nil).
        #expect(content.htmlPageContext(for: "", serverID: "server-a", workspaceID: "w-host", sessionID: "s-html") == nil)
        #expect(content.htmlPageContext(for: "   ", serverID: "server-a", workspaceID: "w-host", sessionID: "s-html") == nil)
        #expect(content.htmlPageContext(for: "/index.html", serverID: "server-a", workspaceID: "w-host", sessionID: "s-html") == nil)
        #expect(content.htmlPageContext(for: "~/Desktop/index.html", serverID: "server-a", workspaceID: "w-host", sessionID: "s-html") == nil)

        // Before /server/info advertises htmlPageFolders, no network request leaves the client.
        let gatedCtx = try #require(content.htmlPageContext(
            for: "/tmp/stage-demo/index.html",
            serverID: "server-a",
            workspaceID: "w-host",
            sessionID: "s-html"
        ))
        #expect(gatedCtx.entryRelativePath == "index.html")
        await #expect(throws: PageSourceError.notFound) {
            _ = try await gatedCtx.pageSource.read(relativePath: "helper.js")
        }
        #expect(RecordingContentProtocol.requests.isEmpty)

        // Once /server/info advertises htmlPageFolders, reads go through the server with pageRoot and credential exclusion.
        RecordingContentProtocol.serverInfoJSON = Self.serverInfoJSONWithHTMLPageFolders
        _ = try await client.serverInfo()
        RecordingContentProtocol.reset()

        let hostCtx = try #require(content.htmlPageContext(
            for: "/tmp/stage-demo/index.html",
            serverID: "server-a",
            workspaceID: "w-host",
            sessionID: "s-html"
        ))
        _ = try await hostCtx.pageSource.read(relativePath: "helper.js")
        let hostReq = try #require(RecordingContentProtocol.requests.last)
        expectCurrentFile(hostReq, origin: "host", file: "/tmp/stage-demo/helper.js")
        #expect(queryValue("pageRoot", in: hostReq) == "/tmp/stage-demo")
        #expect(hostReq.value(forHTTPHeaderField: "X-Oppi-Exclude-Credentials") == "1")

        let relativeCtx = try #require(content.htmlPageContext(
            for: "demo/index.html",
            serverID: "server-a",
            workspaceID: "w-host",
            sessionID: "s-html"
        ))
        _ = try await relativeCtx.pageSource.read(relativePath: "helper.js")
        let relReq = try #require(RecordingContentProtocol.requests.last)
        expectCurrentFile(relReq, origin: "session", sessionId: "s-html", file: "demo/helper.js")
        #expect(queryValue("pageRoot", in: relReq) == "demo")
        #expect(relReq.value(forHTTPHeaderField: "X-Oppi-Exclude-Credentials") == "1")

        let sandboxCtx = try #require(content.htmlPageContext(
            for: "/workspace/site/index.html",
            serverID: "server-a",
            workspaceID: "w-sandbox",
            sessionID: "s-html"
        ))
        _ = try await sandboxCtx.pageSource.read(relativePath: "helper.js")
        let sbReq = try #require(RecordingContentProtocol.requests.last)
        expectCurrentFile(sbReq, origin: "session", sessionId: "s-html", file: "/workspace/site/helper.js")
        #expect(queryValue("pageRoot", in: sbReq) == "/workspace/site")

        // On-device This iPhone workspace serves sibling files directly from disk, under the
        // root the connection resolves for chat links (here the catalog has no mount yet).
        let fm = FileManager.default
        let localRoot = fm.temporaryDirectory.appendingPathComponent("oppi-local-tool-\(UUID().uuidString)", isDirectory: true)
        let localDemo = localRoot.appendingPathComponent("demo", isDirectory: true)
        try fm.createDirectory(at: localDemo, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: localRoot) }
        try Data("export const ok = true;".utf8).write(to: localDemo.appendingPathComponent("helper.js"))

        connection.localWorkspaceRootResolver = { workspaceId in
            workspaceId == DeviceHostIdentity.defaultWorkspaceId ? localRoot : nil
        }
        // This iPhone's /server/info: it serves no page folder reads itself.
        connection.serverCapabilities = ServerInfo.Capabilities(
            sessionStream: .init(version: 1),
            dictationStream: nil,
            appEventStream: .init(version: 1),
            surfaces: .init(
                version: 1,
                agents: false,
                extensions: true,
                pairingApprovals: false,
                git: false,
                serverSettings: false,
                piExtensions: false,
                reload: false,
                sessionSearch: false,
                pluginScreens: false,
                serverPageFolders: false
            )
        )
        let requestsBeforeLocal = RecordingContentProtocol.requests.count
        for path in ["demo/index.html", localDemo.appendingPathComponent("index.html").path] {
            let localCtx = try #require(content.htmlPageContext(
                for: path,
                serverID: DeviceHostIdentity.serverId,
                workspaceID: DeviceHostIdentity.defaultWorkspaceId,
                sessionID: "s-local"
            ))
            #expect(localCtx.entryRelativePath == "index.html")
            let (localData, localMime) = try await localCtx.pageSource.read(relativePath: "helper.js")
            #expect(String(decoding: localData, as: UTF8.self) == "export const ok = true;")
            #expect(localMime == "text/javascript")
            await #expect(throws: PageSourceError.self) {
                _ = try await localCtx.pageSource.read(relativePath: "../escape.js")
            }
        }
        #expect(RecordingContentProtocol.requests.count == requestsBeforeLocal)
    }

    @Test("Cancelling a waiting request throws cancellation and never sends a request")
    func cancellationWhileWaitingSendsNothing() async throws {
        let polls = PollCounter()
        let cancelHandle = TaskHandle()
        let client = try makeClient(host: "server-a.test")
        let content = SessionContentAccess(
            apiClient: {
                if polls.next() == 2 { cancelHandle.cancel() }
                // A client that would arrive later must not resurrect the request.
                return polls.count > 2 ? client : nil
            },
            serverId: { nil },
            sessionStore: SessionStore(),
            workspaceStore: WorkspaceStore(),
            readinessPoll: .milliseconds(1)
        )
        let task = Task { @MainActor in
            try await content.fetchHostFile(
                path: "/tmp/a.png",
                holding: nil,
                workspaceId: nil,
                sessionId: nil,
                worktreeId: nil
            )
        }
        cancelHandle.task = task
        let result = await task.result

        guard case .failure(let error) = result else {
            Issue.record("expected cancellation, got \(result)")
            return
        }
        #expect(error is CancellationError)
        #expect(polls.count == 2)
        #expect(RecordingContentProtocol.requests.isEmpty)
    }

    @Test("Readiness is bounded: no client yields the documented 503")
    func missingClientTimesOut() async {
        let polls = PollCounter()
        let content = SessionContentAccess(
            apiClient: { _ = polls.next(); return nil },
            serverId: { nil },
            sessionStore: SessionStore(),
            workspaceStore: WorkspaceStore(),
            readinessPoll: .milliseconds(1)
        )

        await expectServerError(status: 503, message: "Server client is not ready") {
            _ = try await content.fetchSessionAttachment(sessionId: "s1", attachmentId: "a1")
        }
        #expect(polls.count == 50)
        await expectServerError(status: 503, message: "Session file client is not ready") {
            _ = try await content.fetchSessionFileData(
                workspaceId: "w1",
                sessionId: "s1",
                path: "a.txt"
            )
        }
        #expect(RecordingContentProtocol.requests.isEmpty)
    }

    @Test("Host-path fetch prefers the current catalog runtime over a stale captured one")
    func hostFileRuntimePrecedenceAndOrigins() async throws {
        let connection = ServerConnection()
        connection.setAPIClientForTesting(try makeClient(host: "server-a.test"))
        let content = connection.sessionContent

        // Unknown runtime: owner-host read.
        _ = try await content.fetchHostFile(
            path: "/tmp/a.png",
            holding: nil,
            workspaceId: "w1",
            sessionId: "s1",
            worktreeId: nil
        )

        var sandbox = makeTestWorkspace(id: "w1")
        sandbox.runtime = .sandbox
        connection.workspaceStore.upsert(sandbox)

        // Current sandbox runtime wins over the captured host snapshot, and a
        // source session keeps the guest path off the owner-host origin.
        _ = try await content.fetchHostFile(
            path: "/tmp/b.png",
            holding: nil,
            workspaceId: "w1",
            sessionId: "s1",
            worktreeId: nil,
            workspaceRuntime: .host
        )
        // Without a source session the workspace origin carries the worktree.
        _ = try await content.fetchHostFile(
            path: "/tmp/c.png",
            holding: nil,
            workspaceId: "w1",
            sessionId: nil,
            worktreeId: "wt_feature"
        )

        let requests = RecordingContentProtocol.requests
        #expect(requests.count == 3)
        expectCurrentFile(requests[0], origin: "host", file: "/tmp/a.png")
        expectCurrentFile(requests[1], origin: "session", sessionId: "s1", file: "tmp/b.png")
        expectCurrentFile(
            requests[2], origin: "workspace", workspaceId: "w1", worktreeId: "wt_feature", file: "tmp/c.png"
        )
    }

    @Test("Sandbox host path without workspace or session is unavailable, not a host read")
    func sandboxHostPathWithoutOriginIsUnavailable() async throws {
        let connection = ServerConnection()
        connection.setAPIClientForTesting(try makeClient(host: "server-a.test"))

        await expectServerError(status: 404, message: "Host image is unavailable") {
            _ = try await connection.sessionContent.fetchHostFile(
                path: "/tmp/a.png",
                holding: nil,
                workspaceId: nil,
                sessionId: nil,
                worktreeId: nil,
                workspaceRuntime: .sandbox
            )
        }
        #expect(RecordingContentProtocol.requests.isEmpty)
    }

    @Test("Markdown video resolves current sandbox runtime into session or workspace origin")
    func markdownVideoUsesCurrentRuntime() async throws {
        let connection = ServerConnection()
        connection.setAPIClientForTesting(try makeClient(host: "server-a.test"))
        let content = connection.sessionContent
        var sandbox = makeTestWorkspace(id: "w1")
        sandbox.runtime = .sandbox
        connection.workspaceStore.upsert(sandbox)
        let embed = try makeVideoEmbed("![[/tmp/demo.mov]]")

        let source = try await content.makeMarkdownVideoMediaSource(
            embed: embed,
            workspaceId: "w1",
            sessionId: "s-source",
            worktreeId: nil,
            workspaceRuntime: nil
        )
        expectCurrentFile(source.url, origin: "session", sessionId: "s-source", file: "tmp/demo.mov")
        #expect(source.contentTypeHint == MediaMimeType.videoMimeType(forPathExtension: "mov"))
        #expect(source.sourceFileExtension == "mov")

        // Without a source session the bound checkout selects the workspace origin.
        let workspaceSource = try await content.makeMarkdownVideoMediaSource(
            embed: embed,
            workspaceId: "w1",
            sessionId: nil,
            worktreeId: "wt_bound",
            workspaceRuntime: nil
        )
        expectCurrentFile(
            workspaceSource.url, origin: "workspace", workspaceId: "w1", worktreeId: "wt_bound", file: "tmp/demo.mov"
        )
    }

    @Test("Session-file media source resolves the workspace from the cached session")
    func sessionFileMediaSourceResolvesWorkspaceFromSession() async throws {
        let connection = ServerConnection()
        connection.setAPIClientForTesting(try makeClient(host: "server-a.test"))
        connection.sessionStore.upsert(makeTestSession(id: "s-bound", workspaceId: "w1"))

        let source = try await connection.sessionContent.makeSessionFileMediaSource(
            workspaceId: nil,
            sessionId: "s-bound",
            path: "clips/a.mp4",
            contentTypeHint: "video/mp4",
            sourceFileExtension: "mp4"
        )

        #expect(source.url.host == "server-a.test")
        expectCurrentFile(source.url, origin: "session", sessionId: "s-bound", file: "clips/a.mp4")
        #expect(source.contentTypeHint == "video/mp4")
    }

    @Test("Markdown resource access binds the row's identity and routes each provider from it")
    func markdownResourceAccessBindsRowIdentity() async throws {
        let connection = ServerConnection()
        connection.setAPIClientForTesting(try makeClient(host: "server-a.test"))
        var session = makeTestSession(id: "s-bound", workspaceId: "w1")
        session.worktreeId = "wt_feature"
        connection.sessionStore.upsert(session)

        let access = connection.sessionContent.markdownResourceAccess(
            serverID: "server-a",
            workspaceID: "w1",
            sessionID: "s-bound",
            audioPlayer: nil,
            includesInlineMedia: true
        )

        // Identity is the row's bound scope, the source session's checkout, and the client's URL.
        #expect(access.identity == MarkdownResourceAccess.Identity(
            serverID: "server-a",
            workspaceID: "w1",
            worktreeId: "wt_feature",
            sessionID: "s-bound",
            serverBaseURL: testUnwrap(URL(string: "http://server-a.test:7749"))
        ))

        let readWorkspaceFile = try #require(access.fetchWorkspaceFile)
        let readHostFile = try #require(access.fetchHostFile)
        let makeVideoSource = try #require(access.makeMarkdownVideoSource)
        _ = try await readWorkspaceFile("w1", "docs/a.png", nil)
        _ = try await readWorkspaceFile("elsewhere", "docs/b.png", nil)
        _ = try await readHostFile("/tmp/c.png", nil)
        // The reference serializes a different session; the row's bound session decides the origin.
        let video = try await makeVideoSource(try makeVideoEmbed("![[clips/d.mp4]]"))

        let requests = RecordingContentProtocol.requests
        #expect(requests.count == 3)
        expectCurrentFile(
            requests[0], origin: "workspace", workspaceId: "w1", worktreeId: "wt_feature", file: "docs/a.png"
        )
        // A workspace outside the source session has no checkout to list: main.
        expectCurrentFile(requests[1], origin: "workspace", workspaceId: "elsewhere", file: "docs/b.png")
        // Unknown runtime is an owner-host read.
        expectCurrentFile(requests[2], origin: "host", file: "/tmp/c.png")
        expectCurrentFile(video.url, origin: "session", sessionId: "s-bound", file: "clips/d.mp4")

        // Tool Markdown hosts file reads only; the same source carries no inline media there.
        let toolAccess = connection.sessionContent.markdownResourceAccess(
            serverID: "server-a",
            workspaceID: "w1",
            sessionID: "s-bound",
            audioPlayer: nil,
            includesInlineMedia: false
        )
        #expect(toolAccess.identity == access.identity)
        #expect(toolAccess.fetchWorkspaceFile != nil)
        #expect(toolAccess.fetchHostFile != nil)
        #expect(toolAccess.makeMarkdownVideoSource == nil)
        #expect(toolAccess.makeMarkdownAudioSource == nil)
        #expect(toolAccess.makeMarkdownUSDZFile == nil)
        #expect(toolAccess.makeTimedTextSidecar == nil)
    }

    @Test("Access built before the client and workspace exist reads through the client that arrives")
    func markdownResourceAccessBuiltBeforeClientReadsThroughLaterClient() async throws {
        let connection = ServerConnection()
        // A cached control-session row: server and session are known; no client, no workspace.
        let access = connection.sessionContent.markdownResourceAccess(
            serverID: "server-a",
            workspaceID: nil,
            sessionID: "s-control",
            audioPlayer: nil,
            includesInlineMedia: true
        )

        #expect(access.identity.serverID == "server-a")
        #expect(access.identity.sessionID == "s-control")
        #expect(access.identity.workspaceID == nil)
        #expect(access.identity.serverBaseURL == nil)
        // Workspace-relative reads need a client when the value is built...
        #expect(access.fetchWorkspaceFile == nil)
        // ...but host and media providers do not depend on workspace or client readiness.
        let readHostFile = try #require(access.fetchHostFile)
        #expect(access.makeMarkdownVideoSource != nil)

        let read = Task { @MainActor in try await readHostFile("/tmp/late.png", nil) }
        await Task.yield()
        #expect(RecordingContentProtocol.requests.isEmpty)
        connection.setAPIClientForTesting(try makeClient(host: "server-late.test"))
        _ = try await read.value

        let request = try #require(RecordingContentProtocol.requests.first)
        #expect(RecordingContentProtocol.requests.count == 1)
        #expect(request.url?.host == "server-late.test")
        expectCurrentFile(request, origin: "host", file: "/tmp/late.png")
    }

    @Test("Assistant row image loads through the row's bound checkout")
    func assistantRowImageLoadsThroughBoundCheckout() async throws {
        let wh = makeWindowedTimelineHarness(sessionId: "s-bound")
        defer { wh.window.isHidden = true }
        wh.connection.setAPIClientForTesting(try makeClient(host: "server-a.test"))
        var session = makeTestSession(id: "s-bound", workspaceId: "ws-test")
        session.worktreeId = "wt_feature"
        wh.connection.sessionStore.upsert(session)

        // Real timeline: controller row builder, cell, Markdown view, image leaf, then HTTP.
        wh.applyItems(
            [.assistantMessage(id: "a1", text: "![chart](docs/chart.png)", timestamp: Date(timeIntervalSince1970: 0))],
            isBusy: false
        )
        let requested = await waitForTimelineCondition(timeoutMs: 3_000) { @MainActor in
            wh.collectionView.layoutIfNeeded()
            return !RecordingContentProtocol.requests.isEmpty
        }

        #expect(requested)
        let request = try #require(RecordingContentProtocol.requests.first)
        #expect(request.url?.host == "server-a.test")
        expectCurrentFile(
            request, origin: "workspace", workspaceId: "ws-test", worktreeId: "wt_feature", file: "docs/chart.png"
        )
    }

    @Test(
        "Tool row Markdown viewport loads relative images through the row's bound checkout and document path",
        arguments: [true, false]
    )
    func toolMarkdownViewportLoadsImageThroughBoundCheckout(isDone: Bool) async throws {
        let wh = makeWindowedTimelineHarness(sessionId: "s-bound")
        defer { wh.window.isHidden = true }
        wh.connection.setAPIClientForTesting(try makeClient(host: "server-a.test"))
        var session = makeTestSession(id: "s-bound", workspaceId: "ws-test")
        session.worktreeId = "wt_feature"
        wh.connection.sessionStore.upsert(session)

        // Real timeline: expanded tool row (streaming and completed viewports), image leaf, then HTTP.
        wh.toolArgsStore.set(["path": .string("docs/README.md")], for: "read-md")
        wh.toolArgsStore.setInputPresentation(ToolFileFactsFixture.readInput, for: "read-md")
        wh.toolArgsStore.setOutputPresentation(.init(kind: "fileContent", provenance: "result"), for: "read-md")
        wh.reducer.expandedItemIDs.insert("read-md")
        wh.toolOutputStore.append("# Title\n\n![diagram](diagram.png)", to: "read-md")
        wh.applyItems(
            [.toolCall(
                id: "read-md",
                tool: "read",
                argsSummary: "path: docs/README.md",
                outputPreview: "# Title",
                outputByteCount: 32,
                isError: false,
                isDone: isDone
            )],
            isBusy: !isDone
        )
        let requested = await waitForTimelineCondition(timeoutMs: 3_000) { @MainActor in
            wh.collectionView.layoutIfNeeded()
            return !RecordingContentProtocol.requests.isEmpty
        }

        #expect(requested)
        let request = try #require(RecordingContentProtocol.requests.first)
        #expect(request.url?.host == "server-a.test")
        // The image resolves against the document's directory, not the workspace root.
        expectCurrentFile(
            request, origin: "workspace", workspaceId: "ws-test", worktreeId: "wt_feature", file: "docs/diagram.png"
        )
    }

    @Test("Tool Markdown full screen carries the row's bound access when workspace metadata is missing")
    func toolMarkdownFullScreenCarriesRowAccessWithoutWorkspace() async throws {
        // The harness owns the connection the providers read through; keep it alive.
        let harness = makeTimelineHarness(sessionId: "s-control")
        defer { withExtendedLifetime(harness) {} }
        let content = try makeWorkspacelessToolMarkdownContent(harness, markdown: "# Title\n\n![](diagram.png)")
        guard case .markdown(_, let filePath, let access, _, _) = content else {
            Issue.record("Expected Markdown full-screen content, got \(content)")
            return
        }

        // The document keeps its own location; the reader carries the row's own source.
        #expect(filePath == "docs/README.md")
        #expect(access.identity.serverID == "server-a")
        #expect(access.identity.sessionID == "s-control")
        #expect(access.identity.workspaceID == nil)
        #expect(access.identity.serverBaseURL?.host == "server-a.test")
        // Without a workspace the host provider survives, and it reads through the bound client.
        let readHostFile = try #require(access.fetchHostFile)
        _ = try await readHostFile("/tmp/diagram.png", nil)
        let request = try #require(RecordingContentProtocol.requests.first)
        #expect(request.url?.host == "server-a.test")
        expectCurrentFile(request, origin: "host", file: "/tmp/diagram.png")
    }

    @Test("Tool Markdown full-screen link without workspace metadata opens a host file on the source server")
    func toolMarkdownFullScreenLinkRoutesToHostFileWithoutWorkspace() throws {
        let hostPath = "/Users/owner/docs/child.md"
        let harness = makeTimelineHarness(sessionId: "s-control")
        defer { withExtendedLifetime(harness) {} }
        let content = try makeWorkspacelessToolMarkdownContent(harness, markdown: "[[\(hostPath)|Child]]")
        guard case .markdown(let markdown, let filePath, let access, _, _) = content else {
            Issue.record("Expected Markdown full-screen content, got \(content)")
            return
        }

        // The real full-screen reader classifies the tapped link with the row's own identity.
        let controller = FullScreenCodeViewController(
            content: .markdown(content: markdown, filePath: filePath, resourceAccess: access)
        )
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.layoutIfNeeded()
        let body = try #require(
            timelineAllViews(in: controller.view).compactMap { $0 as? NativeFullScreenMarkdownBody }.first
        )
        let textView = try #require(
            timelineAllTextViews(in: body).first { timelineRenderedText(of: $0).contains("Child") }
        )
        let link = try #require(
            textView.attributedText?.attribute(.link, at: 0, effectiveRange: nil) as? URL
        )
        let action = body.linkRequest(for: link)

        // The pushed reader routes with the payload's identity (`ChatReaderViewController`).
        let target = ChatReaderLinkedFileRouting.target(
            for: action,
            serverID: access.identity.serverID,
            workspaceID: access.identity.workspaceID,
            sessionID: access.identity.sessionID,
            workspaceRuntime: access.identity.workspaceRuntime
        )
        #expect(target == .hostFile(
            serverId: "server-a",
            workspaceId: "",
            path: hostPath,
            lineAnchor: nil,
            sourceSessionId: "s-control"
        ))
    }

    /// A tool row for `read docs/README.md` with the server known and no workspace,
    /// taken through the real timeline row builder to its full-screen content.
    private func makeWorkspacelessToolMarkdownContent(
        _ harness: TimelineTestHarness,
        markdown: String
    ) throws -> FullScreenCodeContent {
        harness.coordinator.apply(
            configuration: makeTimelineConfiguration(
                sessionId: "s-control",
                reducer: harness.reducer,
                toolOutputStore: harness.toolOutputStore,
                toolArgsStore: harness.toolArgsStore,
                connection: harness.connection,
                scrollController: harness.scrollController,
                audioPlayer: harness.audioPlayer,
                workspaceId: nil,
                serverId: "server-a"
            ),
            to: harness.collectionView
        )
        harness.connection.setAPIClientForTesting(try makeClient(host: "server-a.test"))
        harness.toolArgsStore.set(["path": .string("docs/README.md")], for: "read-md")
        harness.toolArgsStore.setInputPresentation(ToolFileFactsFixture.readInput, for: "read-md")
        harness.toolArgsStore.setOutputPresentation(.init(kind: "fileContent", provenance: "result"), for: "read-md")
        harness.reducer.expandedItemIDs.insert("read-md")
        harness.toolOutputStore.append(markdown, to: "read-md")
        let item = ChatItem.toolCall(
            id: "read-md",
            tool: "read",
            argsSummary: "path: docs/README.md",
            outputPreview: "# Title",
            outputByteCount: markdown.utf8.count,
            isError: false,
            isDone: true
        )

        let row = try #require(
            harness.coordinator.toolRowConfiguration(itemID: item.id, item: item) as? ToolTimelineRowConfiguration
        )
        return try #require(ToolTimelineRowFullScreenSupport.staticFullScreenContent(
            configuration: row,
            outputCopyText: nil,
            terminalTrace: nil
        ))
    }

    // MARK: - Helpers

    private func makeClient(host: String) throws -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingContentProtocol.self]
        return APIClient(
            baseURL: (testUnwrap(URL(string: "http://\(host):7749"))),
            token: "sk_test",
            configuration: config
        )
    }

    /// Absolute guest/host paths may carry a doubled slash after the route
    /// prefix; the contract is the origin prefix plus the file path.
    /// Asserts a `/files/current` read for exactly this origin. The read's `path`
    /// ends with `file`; ids the origin does not use must be absent.
    private func expectCurrentFile(
        _ request: URLRequest,
        origin: String,
        workspaceId: String? = nil,
        sessionId: String? = nil,
        worktreeId: String? = nil,
        file: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        guard let url = request.url else {
            Issue.record("request has no URL", sourceLocation: sourceLocation)
            return
        }
        expectCurrentFile(
            url, origin: origin, workspaceId: workspaceId, sessionId: sessionId,
            worktreeId: worktreeId, file: file, sourceLocation: sourceLocation
        )
    }

    private func expectCurrentFile(
        _ url: URL,
        origin: String,
        workspaceId: String? = nil,
        sessionId: String? = nil,
        worktreeId: String? = nil,
        file: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }
        #expect(url.path == "/files/current", sourceLocation: sourceLocation)
        #expect(value("origin") == origin, sourceLocation: sourceLocation)
        #expect(value("workspaceId") == workspaceId, sourceLocation: sourceLocation)
        #expect(value("sessionId") == sessionId, sourceLocation: sourceLocation)
        #expect(value("worktreeId") == worktreeId, sourceLocation: sourceLocation)
        #expect(value("path")?.hasSuffix(file) == true, sourceLocation: sourceLocation)
    }

    private func queryValue(_ name: String, in request: URLRequest) -> String? {
        guard let url = request.url else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == name })?
            .value
    }

    private static let serverInfoJSONWithHTMLPageFolders = """
    {
      "name": "test-server",
      "version": "1.0.0",
      "uptime": 10,
      "os": "darwin",
      "arch": "arm64",
      "hostname": "test.local",
      "nodeVersion": "v22.0.0",
      "piVersion": "1.0.0",
      "configVersion": 1,
      "capabilities": {
        "htmlPageFolders": { "version": 1 }
      },
      "stats": {
        "workspaceCount": 1,
        "activeSessionCount": 1,
        "totalSessionCount": 1,
        "skillCount": 0,
        "modelCount": 0
      }
    }
    """

    private func makeVideoEmbed(_ markdown: String) throws -> MarkdownVideoEmbed {
        let baseURL = testUnwrap(URL(string: "https://server.example.com"))
        let result = FlatSegment.buildWithSourceLineRanges(
            from: parseCommonMarkLocated(markdown),
            themeID: .dark,
            serverID: "server-a",
            workspaceID: "w1",
            sessionID: "s-source",
            serverBaseURL: baseURL,
            mergeAdjacentTextSegments: false
        )
        return try #require(result.segments.compactMap { segment -> MarkdownVideoEmbed? in
            guard case .video(let embed) = segment else { return nil }
            return embed
        }.first)
    }

    private func expectServerError(
        status expectedStatus: Int,
        message expectedMessage: String,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            Issue.record("expected APIError.server(\(expectedStatus))")
        } catch let APIError.server(status, message) {
            #expect(status == expectedStatus)
            #expect(message == expectedMessage)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }
}

@MainActor
private final class PollCounter {
    private(set) var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}

@MainActor
private final class TaskHandle {
    var task: Task<FileRead, Error>?
    func cancel() { task?.cancel() }
}

/// Records every request and answers with the request URL as the body so tests
/// can prove which bytes came from which route.
private final class RecordingContentProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [URLRequest] = []
    nonisolated(unsafe) static var serverInfoJSON: String?

    static var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    static func reset() {
        lock.lock()
        recorded = []
        serverInfoJSON = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            Self.lock.lock()
            Self.recorded.append(request)
            let serverInfo = Self.serverInfoJSON
            Self.lock.unlock()
            let body: Data
            if request.url?.path == "/server/info", let serverInfo {
                body = Data(serverInfo.utf8)
            } else {
                body = Data((request.url?.absoluteString ?? "").utf8)
            }
            let response = try #require(HTTPURLResponse(
                url: (testUnwrap(request.url)),
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Length": "\(body.count)"]
            ))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
