import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// A pinned Markdown or Org file's tile: the top of its page as the reader
/// draws it, and its own summary line (else when it changed) under its name.
@Suite("Pin previews of Markdown and Org files", .serialized)
@MainActor
struct PinDocumentPreviewTests {
    // MARK: Summary line

    @Test func orgSummaryWinsOverDescriptionInAnyCase() {
        let org = "#+TITLE: Training\n#+description: Older line\n#+Summary: 3 rides this week\nBody\n"
        let top = PinPreviewStore.documentTop(org, isOrg: true)
        #expect(top.summary == "3 rides this week")
        #expect(top.body == "#+TITLE: Training\n#+description: Older line\nBody\n", "the page leaves out the line the summary came from")
    }

    @Test func orgDescriptionIsTheFallbackAndAHeadingEndsThePreamble() {
        #expect(PinPreviewStore.documentTop("#+DESCRIPTION: Quota verdict\n* Week\n", isOrg: true).summary == "Quota verdict")
        #expect(PinPreviewStore.documentTop("#+TITLE: Oppi\n* Task\n#+SUMMARY: not the file's\n", isOrg: true).summary == nil)
    }

    @Test func orgWrittenWithCarriageReturnsReadsTheSameSummary() {
        #expect(PinPreviewStore.documentTop("#+SUMMARY: Hi\r\n#+TITLE: x\r\nlong body\r\n", isOrg: true).summary == "Hi")
        #expect(PinPreviewStore.documentTop("#+TITLE: x\r\n#+DESCRIPTION: Quota\r\n* Week\r\n", isOrg: true).summary == "Quota")
    }

    @Test func markdownFrontMatterSummaryThenDescriptionAndThePageLeavesItOut() {
        let summary = "---\ntitle: Release\ndescription: fallback\nsummary: \"SLO headroom per device\"\n---\n# Release Preflight\n"
        let top = PinPreviewStore.documentTop(summary, isOrg: false)
        #expect(top.summary == "SLO headroom per device")
        #expect(top.body == "# Release Preflight\n")
        #expect(PinPreviewStore.documentTop("---\ndescription: 'Relay health'\n---\nText", isOrg: false).summary == "Relay health")
        #expect(PinPreviewStore.documentTop("---\nsummary: \"Says \\\"go\\\"\"\n---\n", isOrg: false).summary == "Says \"go\"")
        let crlf = PinPreviewStore.documentTop("---\r\ntitle: Release\r\nsummary: Headroom, per device\r\n---\r\n# Release Preflight\r\n", isOrg: false)
        #expect(crlf.summary == "Headroom, per device")
        #expect(crlf.body == "# Release Preflight\r\n")
    }

    @Test func noSummaryWhereNoneIsDeclared() {
        // Org keywords in Markdown, a block scalar, an unclosed block, and a plain file say nothing.
        #expect(PinPreviewStore.documentTop("#+SUMMARY: org only\n# Title\n", isOrg: false).summary == nil)
        #expect(PinPreviewStore.documentTop("---\nsummary: >\n  folded\n---\n", isOrg: false).summary == nil)
        let unclosed = PinPreviewStore.documentTop("---\nsummary: open\n# Title\n", isOrg: false)
        #expect(unclosed.summary == nil)
        #expect(unclosed.body.hasPrefix("---\nsummary: open"))
        #expect(PinPreviewStore.documentTop("# Notes\n\nsummary: in the body\n", isOrg: false).summary == nil)
        #expect(PinPreviewStore.documentTop("summary: not front matter", isOrg: true).summary == nil)
    }

    // MARK: The tile

    /// Before Markdown and Org were a thumbnail kind, an `.org` pin's preview
    /// was never read: its tile showed the file glyph and its folder. Now
    /// the page's top and the summary show, and coming back reads the
    /// version again but not the unchanged bytes.
    @Test func anOrgTileShowsItsPageAndSummaryAndAnUnchangedFileIsNotReadAgain() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let org = Data("#+TITLE: Training week\n#+SUMMARY: 3 rides, 2.9 h this week\nThis week against last week.\n".utf8)
        let (store, connection, serverId, scope) = try await Self.makeStore(requests: requests) { path in
            path == "~/notebook/training-week.org" ? (org, org.count) : nil
        }
        defer { scope.end() }
        let route = PaneRoute.file(.host, path: "~/notebook/training-week.org", line: nil)
        func read() -> PinPreview? { store.preview(for: route, serverId: serverId, connection: connection, checksPresence: false) }

        _ = read()
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { read()?.image != nil })
        let place = PinTilePlace(route: route, title: "Training · week", detail: "Home › notebook")
        let content = PinTileView.Content.make(place: place, kind: .files, preview: read(), palette: ThemeStore().activeThemeID.palette)
        #expect(content.title == "Training · week", "the owner's label stays the name")
        #expect(content.detail == "3 rides, 2.9 h this week")
        #expect(content.artwork.fit == .page)
        #expect(requests.withLock { $0 } == ["HEAD training-week.org", "GET training-week.org"])

        store.refresh()
        _ = read()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { requests.withLock { $0.count } == 3 })
        _ = await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { requests.withLock { $0.count } == 3 }
        #expect(requests.withLock { $0 } == ["HEAD training-week.org", "GET training-week.org", "HEAD training-week.org"])
    }

    /// Coming back while the first read is still under way waits for it: the
    /// same version is read and drawn once.
    @Test func aRefreshDuringALoadDoesNotReadTheSameVersionAgain() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let gate = Gate()
        let markdown = Data("# Notes\n\nA line.\n".utf8)
        let (store, connection, serverId, scope) = try await Self.makeStore(requests: requests, gate: gate) { path in
            path == "~/notes/slow.md" ? (markdown, markdown.count) : nil
        }
        defer { scope.end() }
        let route = PaneRoute.file(.host, path: "~/notes/slow.md", line: nil)
        func read() -> PinPreview? { store.preview(for: route, serverId: serverId, connection: connection, checksPresence: false) }

        _ = read()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { gate.waiting == 1 })
        store.refresh()
        _ = read()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { requests.withLock { $0.count } == 2 })
        _ = await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { gate.waiting == 1 }
        gate.open()
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { read()?.image != nil })
        _ = await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { requests.withLock { $0.count } == 3 }
        #expect(requests.withLock { $0 } == ["HEAD slow.md", "HEAD slow.md", "GET slow.md"])
    }

    /// A file over the 256 KB cap is never read: no page, and with no
    /// summary to read the tile says when it changed.
    @Test func aFileOverTheCapIsNotReadAndSaysWhenItChanged() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let (store, connection, serverId, scope) = try await Self.makeStore(requests: requests) { path in
            path == "~/notes/big.md" ? (Data("# Big\n".utf8), PinPreviewStore.documentLimit + 1) : nil
        }
        defer { scope.end() }
        let route = PaneRoute.file(.host, path: "~/notes/big.md", line: nil)
        func read() -> PinPreview? { store.preview(for: route, serverId: serverId, connection: connection, checksPresence: false) }

        _ = read()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { read() != nil })
        _ = await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { requests.withLock { $0.count } == 1 }
        #expect(requests.withLock { $0 } == ["HEAD big.md"])
        #expect(read()?.image == nil)
        let place = PinTilePlace(route: route, title: "big.md", detail: "Home › notes")
        let content = PinTileView.Content.make(place: place, kind: .files, preview: read(), palette: ThemeStore().activeThemeID.palette)
        #expect(read()?.modifiedAt != nil)
        #expect(content.detail != place.detail, "when it changed, not where it lives")
    }

    /// A page with live data (`datasource:`) reads no source for its tile,
    /// even after its live data was loaded in the reader: a preview never
    /// takes that step for the owner.
    @Test func aLiveDocumentsPreviewReadsNoSource() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let path = "~/notes/usage.md"
        let markdown = "# Usage\n\n![](datasource:metrics/now.csv)\n\n```vega-lite\n"
            + #"{"data": {"url": "datasource:metrics/now.csv"}, "mark": "bar", "encoding": {"x": {"field": "a", "type": "nominal"}, "y": {"field": "b", "type": "quantitative"}}}"#
            + "\n```\n"
        let bytes = Data(markdown.utf8)
        let (store, connection, serverId, scope) = try await Self.makeStore(requests: requests) { asked in
            asked == path ? (bytes, bytes.count) : nil
        }
        defer { scope.end() }
        // The reader's "Load live data" for the same document, earlier in this run.
        let identity = MarkdownResourceAccess.Identity(serverID: serverId, workspaceID: "")
        LiveDocumentModel(
            frontMatter: nil, refreshes: true, loadsOnOpen: false,
            key: LiveDocumentModel.key(identity: identity, sourceFilePath: path, document: markdown)
        ).loadLiveData()
        let route = PaneRoute.file(.host, path: path, line: nil)
        func read() -> PinPreview? { store.preview(for: route, serverId: serverId, connection: connection, checksPresence: false) }

        _ = read()
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { read()?.image != nil })
        _ = await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { requests.withLock { $0.count } == 2 }
        #expect(requests.withLock { $0 } == ["HEAD usage.md", "GET usage.md"])
    }

    /// Before the app has loaded a pin's workspace, its reader would open
    /// nothing, so the tile's page reads no chart data or picture beside it
    /// (an absolute path there once read the host's file). That page is not
    /// kept: once the workspace is known, coming back draws it again.
    ///
    /// Each wait ends on this test's own drawn page, never on a count of
    /// requests: a page draws behind every other document page the process
    /// draws (`PinPreviewStore` renders one at a time), so the budget is
    /// generous and a passing run spends none of it.
    @Test func aPageInAWorkspaceNotLoadedYetReadsNothingBesideIt() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let markdown = "# Usage\n\n![](/data/pic.png)\n\n```vega-lite\n"
            + #"{"data": {"url": "/data/now.csv"}, "mark": "bar", "encoding": {"x": {"field": "a", "type": "nominal"}, "y": {"field": "b", "type": "quantitative"}}}"#
            + "\n```\n"
        let bytes = Data(markdown.utf8)
        let csv = Data("a,b\nx,1\n".utf8)
        let (store, connection, serverId, scope) = try await Self.makeStore(requests: requests) { path in
            switch path {
            case "notes/usage.md": (bytes, bytes.count)
            case "/data/now.csv": (csv, csv.count)
            default: nil
            }
        }
        defer { scope.end() }
        let route = PaneRoute.file(.workspace(id: "w-pending", worktree: nil), path: "notes/usage.md", line: nil)
        func read() -> PinPreview? { store.preview(for: route, serverId: serverId, connection: connection, checksPresence: false) }

        _ = read()
        #expect(await waitForMainActorCondition(timeout: .seconds(30)) { read()?.image != nil })
        let blind = try #require(read()?.image)
        // Drawn, and nothing beside the page is read, then or a moment later.
        let page = ["HEAD usage.md", "GET usage.md"]
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { requests.withLock { $0 } == page })

        connection.workspaceStore.workspaces = [makeTestWorkspace(id: "w-pending")]
        store.refresh()
        _ = read()
        // The page drawn again, with its chart's data read before it is drawn.
        #expect(await waitForMainActorCondition(timeout: .seconds(30)) { read()?.image.map { $0 !== blind } == true })
        let log = requests.withLock { $0 }
        #expect(Array(log.prefix(4)) == page + page)
        #expect(Set(log.dropFirst(4)) == ["GET now.csv"], "the chart's data, and no picture or other file")
    }

    /// A read that did not finish leaves no answer: the next draw asks again,
    /// instead of the tile keeping its file icon until the app is launched again.
    @Test func aFailedReadIsAskedAgainOnTheNextDraw() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let failFirstHead = OSAllocatedUnfairLock(initialState: true)
        let markdown = Data("# Notes\n\nA line.\n".utf8)
        let (store, connection, serverId, scope) = try await Self.makeStore(
            requests: requests, failFirstHead: failFirstHead
        ) { path in
            path == "~/notes/again.md" ? (markdown, markdown.count) : nil
        }
        defer { scope.end() }
        let route = PaneRoute.file(.host, path: "~/notes/again.md", line: nil)
        func read() -> PinPreview? { store.preview(for: route, serverId: serverId, connection: connection, checksPresence: false) }

        _ = read()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { !failFirstHead.withLock { $0 } }, "The first read asked")
        _ = await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { read() == nil }

        _ = read()
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { read()?.image != nil }, "The next draw read again")
        #expect(requests.withLock { $0 } == ["HEAD again.md", "GET again.md"])
    }

    /// A file whose answer is "no preview" (no thumbnail kind, or a picture over
    /// the 30 MiB cap) keeps that answer: drawing its tile again and again asks
    /// the server once, not once per draw.
    @Test func aFileWithNoPreviewIsNotAskedAgainOnEveryDraw() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let source = Data("let x = 1\n".utf8)
        let (store, connection, serverId, scope) = try await Self.makeStore(requests: requests) { path in
            switch path {
            case "~/src/main.swift": (source, source.count)
            case "~/pics/huge.png": (Data(), PinPreviewStore.thumbnailLimit + 1)
            default: nil
            }
        }
        defer { scope.end() }
        let swift = PaneRoute.file(.host, path: "~/src/main.swift", line: nil)
        let huge = PaneRoute.file(.host, path: "~/pics/huge.png", line: nil)
        func draw() -> (PinPreview?, PinPreview?) {
            (
                store.preview(for: swift, serverId: serverId, connection: connection, checksPresence: true),
                store.preview(for: huge, serverId: serverId, connection: connection, checksPresence: false)
            )
        }

        _ = draw()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { requests.withLock { $0.count } == 2 })
        // Each turn of the wait is another draw of both tiles.
        _ = await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) {
            _ = draw()
            return requests.withLock { $0.count } == 2
        }
        #expect(requests.withLock { $0 }.sorted() == ["HEAD huge.png", "HEAD main.swift"])
        let tiles = draw()
        #expect(tiles.0 == nil, "no thumbnail kind: the file icon")
        #expect(tiles.1 == nil, "over the cap: the file icon")
    }

    /// A store over a server whose current-file read answers `file(path)`
    /// (its bytes and stated length, changed three hours ago); everything
    /// else is a 404. `requests` records each file request as `METHOD name`,
    /// and any other as `METHOD /path`. A file's GET waits for `gate`, and is
    /// recorded once it is answered.
    private static func makeStore(
        requests: OSAllocatedUnfairLock<[String]>,
        gate: Gate? = nil,
        failFirstHead: OSAllocatedUnfairLock<Bool>? = nil,
        file: @escaping @Sendable (String) -> (Data, Int)?
    ) async throws -> (PinPreviewStore, ServerConnection, String, TestURLProtocol.RouteScope) {
        let modified = Date().addingTimeInterval(-3 * 3600 - 60)
        let scope = TestURLProtocol.routeScope { request in
            try Self.answer(
                request, modified: modified, requests: requests, gate: gate, failFirstHead: failFirstHead, file: file
            )
        }
        let client = makeTestURLProtocolClient()
        let serverId = "sha256:pin-documents-\(UUID().uuidString)"
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: client)
        let connection = try #require(root.coordinator.connection(for: serverId))
        return (PinPreviewStore(), connection, serverId, scope)
    }

    /// The server's side; runs off the main actor.
    private nonisolated static func answer(
        _ request: URLRequest,
        modified: Date,
        requests: OSAllocatedUnfairLock<[String]>,
        gate: Gate?,
        failFirstHead: OSAllocatedUnfairLock<Bool>? = nil,
        file: (String) -> (Data, Int)?
    ) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        if request.httpMethod == "HEAD", let failFirstHead,
           failFirstHead.withLock({ first in defer { first = false }; return first }) {
            throw URLError(.networkConnectionLost)
        }
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "path" }?.value
        guard url.path == "/files/current", let path, let (data, length) = file(path) else {
            requests.withLock { $0.append("\(request.httpMethod ?? "") \(url.path)") }
            return try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
        }
        if request.httpMethod == "GET", let gate, !gate.isOpen {
            throw TestURLProtocol.Held { resume in gate.whenOpen(resume) }
        }
        requests.withLock { $0.append("\(request.httpMethod ?? "") \((path as NSString).lastPathComponent)") }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": "text/plain", "Content-Length": "\(length)",
            "Last-Modified": formatter.string(from: modified), "ETag": "\"\(path)-v1\"",
        ]))
        return (request.httpMethod == "HEAD" ? Data() : data, response)
    }

    /// Holds a file's GET until `open()`: a read still under way.
    final class Gate: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (isOpen: false, waiting: [@Sendable () -> Void]()))
        var isOpen: Bool { state.withLock { $0.isOpen } }
        /// The GETs held now.
        var waiting: Int { state.withLock { $0.waiting.count } }

        func whenOpen(_ resume: @escaping @Sendable () -> Void) {
            let isOpen = state.withLock { state in
                if !state.isOpen { state.waiting.append(resume) }
                return state.isOpen
            }
            if isOpen { resume() }
        }

        func open() {
            let waiting = state.withLock { state in
                state.isOpen = true
                defer { state.waiting = [] }
                return state.waiting
            }
            waiting.forEach { $0() }
        }
    }
}
