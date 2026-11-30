import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// The Pinned screen in the real workspace shell (the iPad mini's split
/// layout and the iPhone's drawer), and the session rows' Pin and Unpin, over
/// a server that keeps pins.
@Suite("Pinned screen", .serialized)
@MainActor
struct PinnedScreenTests {
    private nonisolated static func place(_ id: String, _ path: String, _ kind: String, _ status: String, label: String? = nil) -> String {
        let label = label.map { #","label":"\#($0)""# } ?? ""
        let target = kind == "directory"
            ? #"{"kind":"files","origin":"host","path":"\#(path)"}"#
            : #"{"kind":"file","origin":"host","path":"\#(path)","line":null}"#
        return route(id, target, status, extra: label)
    }

    private nonisolated static func session(_ id: String, _ sessionId: String, _ status: String) -> String {
        route(id, #"{"kind":"session","id":"\#(sessionId)"}"#, status)
    }

    private nonisolated static func route(_ id: String, _ target: String, _ status: String, extra: String = "") -> String {
        #"{"id":"\#(id)","target":\#(target),"createdAt":1,"status":"\#(status)"\#(extra)}"#
    }

    /// A worktree's opaque id: a pin's line must never show it.
    private nonisolated static let worktreeId = "wt_feature-aQRrdvpH"

    /// Saved in a mixed order; the screen puts the sessions first.
    private nonisolated static let pins: String = {
        let pins = [
            place("pin_Notebook0001", "~/notebook", "directory", "ok"),
            session("pin_Release00002", "sess-release", "ok"),
            place("pin_Book00000003", "~/Books/The Left Hand of Darkness.epub", "file", "ok"),
            place("pin_OldPlan00004", "~/Desktop/old-plan", "directory", "missing"),
            session("pin_OldChat00005", "sess-deleted", "missing"),
            session("pin_Review000006", "sess-review", "ok"),
            // An address that never answers: the page's own title never replaces its host here.
            route("pin_WebDocs00010", #"{"kind":"browser","url":"https://docs.example.invalid/en/stable/"}"#, "ok"),
            place("pin_Report000011", "~/Books/report.pdf", "file", "ok"),
            route("pin_AppTs0000012", #"{"kind":"file","origin":"workspace","workspace":"ws-oppi","worktree":"\#(worktreeId)","path":"src/app.ts","line":null}"#, "ok"),
        ]
        return #"{"revision":12,"pins":[\#(pins.joined(separator: ","))]}"#
    }()

    /// `~/notebook`: two folders, a file, and a hidden folder.
    private nonisolated static let notebook = #"""
    {"path":"notebook/","truncated":false,"entries":[
    {"name":"inbox","type":"directory","size":0,"modifiedAt":1},
    {"name":".git","type":"directory","size":0,"modifiedAt":1},
    {"name":"index.org","type":"file","size":120,"modifiedAt":1},
    {"name":"archive","type":"directory","size":0,"modifiedAt":1}]}
    """#

    /// `~/Books/report.pdf`: two portrait pages.
    private nonisolated static let report: Data = {
        let page = CGRect(x: 0, y: 0, width: 612, height: 792)
        return UIGraphicsPDFRenderer(bounds: page).pdfData { context in
            for text in ["Quarterly report", "Appendix"] {
                context.beginPage()
                (text as NSString).draw(at: CGPoint(x: 72, y: 72), withAttributes: [.font: UIFont.systemFont(ofSize: 24)])
            }
        }
    }()

    /// The shell over a server whose pins answer `pins`; everything else is a 404.
    /// `requests` records every pins write as `METHOD body`. With `streams`, the server offers
    /// Live Streams, lists them as `streams` holds now, and a stream viewer opened in the shell
    /// takes its socket from `sockets`.
    private static func makeShell(
        size: CGSize,
        regular: Bool,
        pinsAvailable: Bool = true,
        pins: String = Self.pins,
        requests: OSAllocatedUnfairLock<[String]> = OSAllocatedUnfairLock(initialState: []),
        streams: OSAllocatedUnfairLock<String>? = nil,
        sockets: ScriptedStreamSockets? = nil,
        chatViews: [PluginScreenSidebarEntry]? = nil
    ) async throws -> ShellWindow {
        let scope = TestURLProtocol.routeScope { request in
            try Self.answer(request, pins: pins, requests: requests, streams: streams)
        }
        let client = makeTestURLProtocolClient()
        let serverId = "sha256:pinned-\(UUID().uuidString)"
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: client)
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.setSplitStreamCapabilitiesForTesting(
            pins: pinsAvailable,
            features: streams == nil ? nil : [ServerFeature.liveStreams.rawValue: true],
            pluginChat: chatViews
        )
        if let sockets { connection._liveStreamWebSocketFactoryForTesting = sockets.makeTransport }
        connection.sessionStore.upsert(makeTestSession(id: "sess-release", name: "Write the release notes", status: .busy))
        connection.sessionStore.upsert(makeTestSession(id: "sess-review", name: "Review the pins change", status: .ready))
        if pinsAvailable { await connection.pins.refresh(api: client) }
        return try ShellWindow(root: root, serverId: serverId, scope: scope, size: size, regular: regular)
    }

    /// The server's side: `/pins` answers the list (a POST adds the added
    /// pin's id); everything else is a 404. Runs off the main actor.
    private nonisolated static func answer(
        _ request: URLRequest,
        pins: String,
        requests: OSAllocatedUnfairLock<[String]>,
        streams: OSAllocatedUnfairLock<String>? = nil
    ) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        if url.path == "/media/v1/streams", let streams {
            return try mockJSONResponse(json: streams.withLock { $0 }, for: request)
        }
        if url.path == "/pins", request.httpMethod != "GET" {
            let body = String(decoding: Self.body(request), as: UTF8.self)
            requests.withLock { $0.append("\(request.httpMethod ?? "") \(body)") }
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if url.path == "/files/current", query.contains(where: { $0.name == "path" && $0.value == "~/Books/report.pdf" }) {
            requests.withLock { $0.append("\(request.httpMethod ?? "") report.pdf") }
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": "application/pdf", "Content-Length": "\(Self.report.count)",
                "Last-Modified": "Mon, 16 Nov 2026 18:00:00 GMT", "ETag": "\"report-v1\"",
            ]))
            return (request.httpMethod == "HEAD" ? Data() : Self.report, response)
        }
        if url.path == "/host/contents/notebook" {
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]))
            return (Data(Self.notebook.utf8), response)
        }
        var body: String? = url.path == "/pins" ? pins : nil
        if request.httpMethod == "POST" {
            body = body?.replacingOccurrences(of: #"{"revision""#, with: #"{"pinId":"pin_Release00002","revision""#)
        }
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: body == nil ? 404 : 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ))
        return (Data((body ?? #"{"error":"Not found"}"#).utf8), response)
    }

    private nonisolated static func body(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    // MARK: The sidebar's Pinned row

    /// Pinned follows All Sessions at the top of the sidebar's places and opens
    /// the screen in the detail column; the sidebar lists no pins of its own.
    @Test func theSidebarsPinnedRowOpensTheScreen() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 1133, height: 744), regular: true)
        defer { shell.end() }
        let sidebar = try #require(shell.sidebar)
        #expect(await shell.settles { shell.element("workspace.pinned.open", in: sidebar) != nil })
        let order = shell.elementOrder(in: sidebar)
        #expect(Array(order.prefix(2)) == ["workspace.allSessions.open", "workspace.pinned.open"], "All Sessions, then Pinned: \(order)")
        #expect(!order.contains { $0.contains(".pin.") }, "the sidebar lists no pins: \(order)")

        try #require(shell.element("workspace.pinned.open", in: sidebar)).sendActions(for: .touchUpInside)
        #expect(await shell.settles { shell.pinned != nil }, "the Pinned screen shows")
        #expect(shell.root.navigation.workspaceStackRouteElements == [.utility(.pinned)])
        _ = await shell.scope.settle()
    }

    @Test func aServerWithoutPinsShowsNoPinnedRow() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 1133, height: 744), regular: true, pinsAvailable: false)
        defer { shell.end() }
        let sidebar = try #require(shell.sidebar)
        #expect(await shell.settles { shell.element("workspace.agents.open", in: sidebar) != nil })
        #expect(shell.element("workspace.pinned.open", in: sidebar) == nil)
        _ = await shell.scope.settle()
    }

    // MARK: The screen

    /// Sessions first, as cards, then every other pin as a tile, each in its
    /// saved order. A session this device has draws as its session row (its
    /// live status included); a deleted one reads Not found. A web page whose
    /// title can't be read shows its host and path.
    @Test func theScreenShowsSessionCardsThenTiles() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 1133, height: 900), regular: true)
        defer { shell.end() }
        shell.root.navigation.open(.place(.utility(.pinned)))
        #expect(await shell.settles { shell.items(in: .places).count == 6 })

        let screen = try #require(shell.pinned)
        let list = try #require(shell.list(in: screen))
        #expect(list.numberOfSections == 2)
        #expect(shell.items(in: .sessions) == ["pin_Release00002", "pin_OldChat00005", "pin_Review000006"])
        #expect(shell.items(in: .places) == [
            "pin_Notebook0001", "pin_Book00000003", "pin_OldPlan00004",
            "pin_WebDocs00010", "pin_Report000011", "pin_AppTs0000012",
        ])
        #expect(shell.cell("pin_Notebook0001") is PinTileCell)
        #expect(try #require(shell.cell("pin_WebDocs00010")).accessibilityLabel == "docs.example.invalid, /en/stable/")

        let release = try #require(shell.cell("pin_Release00002") as? UICollectionViewListCell)
        #expect(release.contentConfiguration is SessionListEntryConfiguration, "a live session is its session row")
        #expect(shell.descendants(of: release).contains { $0.accessibilityIdentifier == "session.nav.sess-release" })
        let deleted = try #require(shell.cell("pin_OldChat00005") as? UICollectionViewListCell)
        #expect(!(deleted.contentConfiguration is SessionListEntryConfiguration))
        #expect(deleted.accessibilityLabel == "Session, Not found")
        let missingFolder = try #require(shell.cell("pin_OldPlan00004"))
        #expect(missingFolder.accessibilityLabel == "old-plan, Not found")
        let book = try #require(shell.cell("pin_Book00000003"))
        #expect(book.accessibilityLabel == "The Left Hand of Darkness.epub, Home \u{203A} Books")
        // A worktree's file says it is in a worktree, never the worktree's id.
        let worktreeFile = try #require(shell.cell("pin_AppTs0000012")).accessibilityLabel ?? ""
        #expect(worktreeFile == "app.ts, Workspace \u{203A} Worktree \u{203A} src")
        #expect(!worktreeFile.contains(Self.worktreeId))
        _ = await shell.scope.settle()
    }

    /// Too narrow for two 160 pt tiles (365 pt and under on a phone's
    /// margins), the places draw as the File Browser's pin rows, with the
    /// tiles' identifiers, actions, and taps. Widening the window brings the
    /// tiles back and narrowing it turns them into rows again, in Edit too.
    @Test func placesTurnIntoPinRowsWhereTwoTilesDontFit() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 365, height: 874), regular: false)
        defer { shell.end() }
        var opened: [AppOpenRequest] = []
        shell.root.opener._openRequestObserverForTesting = { request in
            opened.append(request)
            return true
        }
        shell.root.navigation.open(.place(.utility(.pinned)))
        #expect(await shell.settles { shell.cell("pin_Notebook0001") is UICollectionViewListCell })
        let row = try #require(shell.cell("pin_Notebook0001") as? UICollectionViewListCell)
        #expect((row.contentConfiguration as? UIListContentConfiguration)?.text == "notebook")
        #expect(row.accessibilityIdentifier == "pinned.pin.~/notebook")
        #expect(row.accessibilityTraits.contains(.button))
        let rowActions = row.accessibilityCustomActions?.map(\.name)
        #expect(shell.items(in: .places).allSatisfy { shell.cell($0) == nil || shell.cell($0) is UICollectionViewListCell })

        try shell.tap("pin_WebDocs00010")
        let docs = try #require(URL(string: "https://docs.example.invalid/en/stable/"))
        #expect(opened == [
            .pane(PaneLink(server: shell.serverId, route: .browser(docs)), sourceServerID: shell.serverId),
        ], "a row opens as its tile does")

        shell.window.frame.size.width = 366
        #expect(await shell.settles { shell.cell("pin_Notebook0001") is PinTileCell }, "two tiles fit at 366 pt")
        let tile = try #require(shell.cell("pin_Notebook0001"))
        #expect(tile.accessibilityIdentifier == "pinned.pin.~/notebook")
        #expect(tile.accessibilityCustomActions?.map(\.name) == rowActions)

        let screen = try #require(shell.pinned)
        let list = try #require(shell.list(in: screen))
        let edit = try #require(screen.navigationItem.rightBarButtonItems?.first { $0.accessibilityIdentifier == "pinned.edit" })
        edit.primaryAction?.performWithSender(nil, target: nil)
        #expect(await shell.settles { list.isEditing })
        shell.window.frame.size.width = 365
        #expect(await shell.settles { shell.cell("pin_Notebook0001") is UICollectionViewListCell }, "rows again at 365 pt")
        #expect(list.isEditing && edit.title == "Done", "the switch keeps Edit")
        let editingRow = try #require(shell.cell("pin_Notebook0001") as? UICollectionViewListCell)
        #expect(editingRow.accessories.count >= 2, "an editing row shows its delete and reorder controls")
        edit.primaryAction?.performWithSender(nil, target: nil)
        _ = await shell.scope.settle()
    }

    /// A tile shows what it opens: a PDF's first page with its page count
    /// and size, a folder's item count (hidden items aside) and first items.
    /// Coming back reads the PDF's version again but not its bytes when it
    /// has not changed.
    @Test func tilesPreviewAPDFAndAFolderAndKeepAnUnchangedThumbnail() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let shell = try await Self.makeShell(size: CGSize(width: 744, height: 1133), regular: true, requests: requests)
        defer { shell.end() }
        shell.root.navigation.open(.place(.utility(.pinned)))
        let size = SessionFormatting.byteCount(Self.report.count)
        #expect(await shell.settles {
            shell.cell("pin_Report000011")?.accessibilityLabel == "report.pdf, PDF \u{00B7} 2 pages \u{00B7} \(size)"
        })
        let page = shell.descendants(of: try #require(shell.cell("pin_Report000011")))
            .compactMap { ($0 as? UIImageView)?.image }.first { $0.size.height > $0.size.width }
        #expect(page != nil, "the tile shows the PDF's portrait first page")
        #expect(await shell.settles { shell.cell("pin_Notebook0001")?.accessibilityLabel == "notebook, 3 items \u{00B7} Home" })
        let names = shell.descendants(of: try #require(shell.cell("pin_Notebook0001"))).compactMap { ($0 as? UILabel)?.text }
        #expect(names.filter { ["archive", "inbox", "index.org", ".git"].contains($0) } == ["archive", "inbox", "index.org"],
                "folders first, hidden ones left out: \(names)")
        #expect(requests.withLock { $0 } == ["HEAD report.pdf", "GET report.pdf"])

        // Away and back: the version is read again, the unchanged bytes are not.
        let screen = try #require(shell.pinned)
        screen.beginAppearanceTransition(false, animated: false)
        screen.endAppearanceTransition()
        screen.beginAppearanceTransition(true, animated: false)
        screen.endAppearanceTransition()
        #expect(await shell.settles { requests.withLock { $0.count } == 3 })
        #expect(requests.withLock { $0 } == ["HEAD report.pdf", "GET report.pdf", "HEAD report.pdf"])
        _ = await shell.scope.settle()
    }

    /// In Edit, a pin moves only within its section, and a tile's remove
    /// button takes it off the screen; Done saves the rest in their order.
    @Test func editMovesAPinWithinItsSectionAndRemovesATile() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let shell = try await Self.makeShell(size: CGSize(width: 1133, height: 900), regular: true, requests: requests)
        defer { shell.end() }
        shell.root.navigation.open(.place(.utility(.pinned)))
        #expect(await shell.settles { shell.items(in: .places).count == 6 })
        let screen = try #require(shell.pinned)
        let list = try #require(shell.list(in: screen))
        let edit = try #require(screen.navigationItem.rightBarButtonItems?.first { $0.accessibilityIdentifier == "pinned.edit" })
        edit.primaryAction?.performWithSender(nil, target: nil)
        #expect(await shell.settles { list.isEditing }, "Edit puts the list in edit mode")
        #expect(edit.title == "Done")

        let delegate = try #require(list.delegate)
        let session = IndexPath(item: 0, section: 0)
        let intoFolders = delegate.collectionView?(list, targetIndexPathForMoveOfItemFromOriginalIndexPath: session,
                                                   atCurrentIndexPath: session, toProposedIndexPath: IndexPath(item: 1, section: 1))
        #expect(intoFolders == IndexPath(item: 2, section: 0), "a session dropped among the folders stays last among the sessions")
        let within = delegate.collectionView?(list, targetIndexPathForMoveOfItemFromOriginalIndexPath: session,
                                              atCurrentIndexPath: session, toProposedIndexPath: IndexPath(item: 2, section: 0))
        #expect(within == IndexPath(item: 2, section: 0))
        let tile = IndexPath(item: 3, section: 1)
        let intoSessions = delegate.collectionView?(list, targetIndexPathForMoveOfItemFromOriginalIndexPath: tile,
                                                    atCurrentIndexPath: tile, toProposedIndexPath: IndexPath(item: 1, section: 0))
        #expect(intoSessions == IndexPath(item: 0, section: 1), "a tile dropped among the sessions stays first among the tiles")

        let oldPlan = try #require(shell.cell("pin_OldPlan00004"))
        let remove = try #require(shell.descendants(of: oldPlan)
            .compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "pinned.pin.remove.~/Desktop/old-plan" })
        #expect(!remove.isHidden, "Edit shows the tile's remove button")
        remove.sendActions(for: .touchUpInside)
        #expect(await shell.settles { !shell.items(in: .places).contains("pin_OldPlan00004") })

        edit.primaryAction?.performWithSender(nil, target: nil)
        #expect(await shell.settles { !list.isEditing })
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { requests.withLock { $0.contains { $0.hasPrefix("PUT ") } } })
        let put = try #require(requests.withLock { $0.first { $0.hasPrefix("PUT ") } })
        #expect(!put.contains("pin_OldPlan00004") && put.contains("pin_Notebook0001") && put.contains("pin_Review000006"),
                "only the removed pin goes: \(put)")
        _ = await shell.scope.settle()
    }

    /// A pinned session opens its chat as a session link does, over the screen.
    @Test func aTappedSessionPinOpensItsChat() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 1133, height: 900), regular: true)
        defer { shell.end() }
        var opened: [AppOpenRequest] = []
        shell.root.opener._openRequestObserverForTesting = { request in
            opened.append(request)
            return true
        }
        shell.root.navigation.open(.place(.utility(.pinned)))
        #expect(await shell.settles { shell.cell("pin_Review000006") != nil })

        try shell.tap("pin_Review000006")
        #expect(opened == [.session(SessionOpen(serverId: shell.serverId, sessionId: "sess-review", origin: .link))])
        _ = await shell.scope.settle()
    }

    /// In the landscape split a session opened from Pinned is pushed over
    /// Pinned, as in portrait: Back returns to Pinned, the sidebar hides and
    /// the chat, with the sidebar button, takes the whole window rather than
    /// the frame it started its push in.
    @Test func aSessionOpenedFromPinnedInTheSplitIsPushedOverPinned() async throws {
        let size = CGSize(width: 1133, height: 744)
        let shell = try await Self.makeShell(size: size, regular: true)
        defer { shell.end() }
        shell.root.navigation.open(.place(.utility(.pinned)))
        #expect(await shell.settles {
            shell.cell("pin_Review000006") != nil && shell.split?.displayMode == .oneBesideSecondary
        }, "Pinned shows beside the sidebar")

        try shell.tap("pin_Review000006")
        #expect(await shell.settles {
            guard case .session(let target)? = shell.root.navigation.workspaceStackRouteElements.last else { return false }
            return target.sessionId == "sess-review" && shell.split?.displayMode == .secondaryOnly
                && shell.routedStack?.transitionCoordinator == nil
        }, "the chat opens with the sidebar hidden: \(shell.root.navigation.workspaceStackRouteElements)")
        #expect(shell.root.navigation.workspaceStackRouteElements.first == .utility(.pinned), "the chat sits on Pinned")
        let stack = try #require(shell.routedStack)
        #expect(stack.viewControllers.count == 2 && stack.viewControllers.first is PinnedViewController, "Back leads to Pinned")
        let chat = try #require(stack.viewControllers.last as? ChatRouteViewController)
        #expect(chat.navigationItem.mainPaneSidebarItem != nil, "the pushed chat keeps the sidebar button")
        let frame = chat.view.convert(chat.view.bounds, to: shell.window)
        #expect(frame == CGRect(origin: .zero, size: size), "the chat fills the window: \(frame)")

        stack.popViewController(animated: false)
        #expect(await shell.settles {
            shell.root.navigation.workspaceStackRouteElements == [.utility(.pinned)] && shell.split?.displayMode == .oneBesideSecondary
        }, "Back shows Pinned beside the sidebar again: \(shell.root.navigation.workspaceStackRouteElements)")
        _ = await shell.scope.settle()
    }

    /// A deleted session opens nothing: its tap offers Remove Pin.
    @Test func aDeletedSessionOffersRemoval() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 1133, height: 900), regular: true)
        defer { shell.end() }
        var opened: [AppOpenRequest] = []
        shell.root.opener._openRequestObserverForTesting = { request in
            opened.append(request)
            return true
        }
        shell.root.navigation.open(.place(.utility(.pinned)))
        #expect(await shell.settles { shell.cell("pin_OldChat00005") != nil })

        try shell.tap("pin_OldChat00005")
        var alert: UIAlertController?
        _ = await shell.settles {
            alert = shell.controller.presentedViewController as? UIAlertController
            return alert != nil
        }
        #expect(alert?.message == "The session was deleted.")
        #expect(alert?.actions.map(\.title) == ["Remove Pin", "Cancel"])
        #expect(opened.isEmpty, "nothing opens")
        alert?.dismiss(animated: false)
        _ = await shell.scope.settle()
    }

    /// Every pin opens as its link does: a web page reaches the opener as its
    /// pane link (the opener puts it beside the chat or pushes it).
    @Test func aWebPinOpensAsItsLink() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false)
        defer { shell.end() }
        var opened: [AppOpenRequest] = []
        shell.root.opener._openRequestObserverForTesting = { request in
            opened.append(request)
            return true
        }
        shell.root.navigation.open(.place(.utility(.pinned)))
        #expect(await shell.settles { shell.cell("pin_WebDocs00010") != nil })

        try shell.tap("pin_WebDocs00010")
        let docs = try #require(URL(string: "https://docs.example.invalid/en/stable/"))
        #expect(opened == [.pane(PaneLink(server: shell.serverId, route: .browser(docs)), sourceServerID: shell.serverId)])
        _ = await shell.scope.settle()
    }

    /// On a wide window a pinned folder opens beside the main pane, as a pane
    /// link does, and the main pane keeps the Pinned screen.
    @Test func aTappedFolderOpensBesideTheMainPaneOnAWideWindow() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 1133, height: 744), regular: true)
        defer { shell.end() }
        let panes = shell.root.navigation.panes
        shell.root.navigation.open(.place(.utility(.pinned)))
        #expect(await shell.settles { shell.cell("pin_Notebook0001") != nil })

        try shell.tap("pin_Notebook0001")
        let opened = await shell.settles {
            panes.splitLeaves.contains { panes.topEntry(of: $0.id).route == .hostFiles(path: "~/notebook") }
        }
        #expect(opened, "a pane beside shows ~/notebook: \(panes.splitLeaves.map { panes.topEntry(of: $0.id).route })")
        #expect(shell.root.navigation.workspaceStackRouteElements == [.utility(.pinned)], "the main pane keeps Pinned")
        _ = await shell.scope.settle()
    }

    /// A pinned live stream is a tile that says its state in words as its server lists it, and
    /// follows the server's word that the list changed: Live, Stopped, Not live. On a wide
    /// window a tap opens its viewer beside the main pane, as its link does; Edit's remove and
    /// Done unpin it.
    @Test func aPinnedStreamSaysItsStateOpensItsViewerAndUnpins() async throws {
        let notebook = Self.place("pin_Notebook0001", "~/notebook", "directory", "ok")
        let stream = Self.route("pin_SimStream013", #"{"kind":"stream","name":"sim"}"#, "ok")
        let pins = #"{"revision":3,"pins":[\#(notebook),\#(stream)]}"#
        let streams = OSAllocatedUnfairLock(initialState: #"{"streams":[{"name":"sim","live":true,"paused":false,"viewers":0}]}"#)
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let sockets = ScriptedStreamSockets()
        let shell = try await Self.makeShell(
            size: CGSize(width: 1133, height: 744), regular: true, pins: pins, requests: requests, streams: streams, sockets: sockets
        )
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        shell.root.navigation.open(.place(.utility(.pinned)))
        #expect(await shell.settles { shell.cell("pin_SimStream013")?.accessibilityLabel == "sim, Live" })
        #expect(shell.cell("pin_SimStream013")?.accessibilityIdentifier == "pinned.pin.stream:sim")

        // Stopped from another device: the server lists it paused and says its list changed.
        streams.withLock { $0 = #"{"streams":[{"name":"sim","live":false,"paused":true,"viewers":0}]}"# }
        connection.handleAppEvent(.liveStreamsChanged(emittedAt: 2))
        #expect(await shell.settles { shell.cell("pin_SimStream013")?.accessibilityLabel == "sim, Stopped" })
        streams.withLock { $0 = #"{"streams":[{"name":"sim","live":false,"paused":false,"viewers":0}]}"# }
        connection.handleAppEvent(.liveStreamsChanged(emittedAt: 3))
        #expect(await shell.settles { shell.cell("pin_SimStream013")?.accessibilityLabel == "sim, Not live" })

        let panes = shell.root.navigation.panes
        try shell.tap("pin_SimStream013")
        #expect(await shell.settles { panes.splitLeaves.contains { panes.topEntry(of: $0.id).route == .stream("sim") } },
                "the stream opens beside: \(panes.splitLeaves.map { panes.topEntry(of: $0.id).route })")
        _ = try await sockets.socket(0)
        #expect(shell.descendants(of: shell.window).contains { $0.accessibilityIdentifier == "liveStream.picture" }, "its viewer watches it")
        #expect(shell.root.navigation.workspaceStackRouteElements == [.utility(.pinned)], "the main pane keeps Pinned")

        let screen = try #require(shell.pinned)
        let edit = try #require(screen.navigationItem.rightBarButtonItems?.first { $0.accessibilityIdentifier == "pinned.edit" })
        edit.primaryAction?.performWithSender(nil, target: nil)
        let tile = try #require(shell.cell("pin_SimStream013"))
        let remove = try #require(shell.descendants(of: tile).compactMap { $0 as? UIButton }
            .first { $0.accessibilityIdentifier == "pinned.pin.remove.stream:sim" })
        remove.sendActions(for: .touchUpInside)
        #expect(await shell.settles { !shell.items(in: .places).contains("pin_SimStream013") })
        edit.primaryAction?.performWithSender(nil, target: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { requests.withLock { $0.contains { $0.hasPrefix("PUT ") } } })
        let put = try #require(requests.withLock { $0.first { $0.hasPrefix("PUT ") } })
        #expect(!put.contains("pin_SimStream013") && put.contains("pin_Notebook0001"), "only the stream's pin goes: \(put)")
        _ = await shell.scope.settle()
    }

    /// A pinned chat view is named by its title as its server lists it (`/server/info` `chat`),
    /// never by its id, under its chat's name; a view the server no longer lists keeps its id.
    @Test func aPinnedChatViewIsNamedByItsTitle() async throws {
        func view(_ pin: String, _ id: String) -> String {
            Self.route(pin, #"{"kind":"panel","session":"sess-release","workspace":null,"id":"\#(id)","page":null}"#, "ok")
        }
        let pins = #"{"revision":3,"pins":[\#(view("pin_JobsView0014", "background-jobs")),\#(view("pin_OldView00015", "retired-view"))]}"#
        var jobs = PluginScreenSidebarEntry(id: "background-jobs", title: "Jobs", icon: "terminal", order: 0, scopes: ["session"])
        jobs.at = "chat"
        let shell = try await Self.makeShell(
            size: CGSize(width: 1133, height: 744), regular: true, pins: pins, chatViews: [jobs]
        )
        defer { shell.end() }
        shell.root.navigation.open(.place(.utility(.pinned)))
        #expect(await shell.settles { shell.cell("pin_JobsView0014")?.accessibilityLabel == "Jobs, Write the release notes" })
        #expect(shell.cell("pin_OldView00015")?.accessibilityLabel == "retired-view, Write the release notes")
        _ = await shell.scope.settle()
    }

    /// On iPhone the drawer's Pinned row makes Pinned the main pane's place,
    /// on All Sessions, and the drawer highlights it; a pinned folder opens in
    /// the main stack as the File Browser at that folder.
    @Test func onIPhoneTheDrawerOpensPinnedAndAFolderOpensInTheStack() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false)
        defer { shell.end() }
        let sidebar = try #require(shell.sidebar)
        #expect(await shell.settles { shell.element("workspace.pinned.open", in: sidebar) != nil }, "the drawer offers Pinned")
        try #require(shell.element("workspace.pinned.open", in: sidebar)).sendActions(for: .touchUpInside)
        #expect(await shell.settles { shell.cell("pin_Notebook0001") != nil })
        #expect(await shell.settles {
            shell.element("workspace.pinned.open", in: sidebar)?.accessibilityTraits.contains(.selected) == true
        }, "the drawer highlights Pinned")

        try shell.tap("pin_Notebook0001")
        let target = FileBrowserNavTarget(serverId: shell.serverId, scope: .hostHome, path: "notebook/")
        #expect(await shell.settles { shell.root.navigation.workspaceStackRouteElements.last == .fileBrowser(target) },
                "the File Browser at ~/notebook: \(shell.root.navigation.workspaceStackRouteElements)")
        _ = await shell.scope.settle()
    }

    // MARK: Pin and Unpin on session rows

    /// A session row's menu and swipe say Pin for a session not pinned, and
    /// Pin saves that one session; a pinned one says Unpin, which removes it.
    @Test func aSessionRowPinsAndUnpinsItsSession() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false, requests: requests)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        let view = shell.controller.view!
        let actions = SessionListRowActions(
            open: { _ in }, toggleThread: { _ in }, toggleStoppedMembers: { _ in },
            stop: { _ in }, resume: { _ in }, delete: { _ in nil }, lockTarget: { _ in nil },
            pin: { PinMenu.sessionRowToggle($0, connection: connection, view: view) }
        )
        let palette = ThemeID.dark.palette

        let other = makeTestSession(id: "sess-other", name: "Not pinned", status: .ready)
        let menu = SessionListRowMenus.menu(for: other, actions: actions, in: view)
        let pin = try #require(Self.actions(in: menu).first { $0.accessibilityIdentifier == "session.pin.sess-other" })
        #expect(pin.title == "Pin")
        let swipe = SessionListRowMenus.trailingSwipe(for: other, actions: actions, palette: palette)
        #expect(swipe.actions.map(\.title) == ["Stop", "Pin"], "Stop stays the full swipe")
        pin.performWithSender(nil, target: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { requests.withLock { !$0.isEmpty } })
        let post = try #require(requests.withLock { $0.first })
        #expect(post.hasPrefix("POST "))
        let body = try JSONSerialization.jsonObject(with: Data(post.dropFirst(5).utf8)) as? NSDictionary
        #expect(body == ["target": ["kind": "session", "id": "sess-other"]] as NSDictionary)

        let pinned = try #require(connection.sessionStore.session(id: "sess-release"))
        let unpin = try #require(Self.actions(in: SessionListRowMenus.menu(for: pinned, actions: actions, in: view))
            .first { $0.accessibilityIdentifier == "session.unpin.sess-release" })
        #expect(unpin.title == "Unpin")
        unpin.performWithSender(nil, target: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { requests.withLock { $0.count == 2 } })
        let put = try #require(requests.withLock { $0.last })
        #expect(put.hasPrefix("PUT "))
        #expect(!put.contains("pin_Release00002") && put.contains("pin_Review000006"), "only that session's pin goes: \(put)")
        _ = await shell.scope.settle()
    }

    /// The chat's … menu names the session: Pin Session, or Unpin Session once pinned.
    @Test func theChatMenuSaysPinSessionOrUnpinSession() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        let api = try #require(connection.apiClient)
        let view = shell.controller.view!
        let titles = (pin: "Pin Session", unpin: "Unpin Session")
        let pinned = PinMenu.toggle(
            route: .session("sess-release"), titles: titles, identifiers: ("chat.toolbar.menu.pin", "chat.toolbar.menu.unpin"),
            pins: connection.pins, api: api, view: view
        )
        #expect((pinned.title, pinned.identifier) == ("Unpin Session", "chat.toolbar.menu.unpin"))
        let other = PinMenu.toggle(
            route: .session("sess-other"), titles: titles, identifiers: ("chat.toolbar.menu.pin", "chat.toolbar.menu.unpin"),
            pins: connection.pins, api: api, view: view
        )
        #expect((other.title, other.identifier) == ("Pin Session", "chat.toolbar.menu.pin"))
        _ = await shell.scope.settle()
    }

    // MARK: Pinned in the session lists

    /// All Sessions lists its pinned sessions first, one line each in pin order, and lists them
    /// nowhere else; a deleted session's pin lists nowhere.
    @Test func allSessionsListsItsPinnedSessionsFirstAndOnce() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        connection.sessionStore.upsert(makeTestSession(id: "sess-other", name: "Not pinned", status: .busy))
        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: SessionInboxViewController.self)
            return list.map { shell.sessionRows(of: $0).map(\.id) } == ["sess-release", "sess-review", "sess-other"]
        }, "Pinned leads, in pin order, and lists its sessions nowhere else")
        let inbox = try #require(list)

        let rows = shell.sessionRows(of: inbox)
        try #require(rows.count == 3)
        #expect(rows.map(\.layout) == [.pinned, .pinned, .full], "One line each in Pinned")
        #expect(rows[1].section == rows[0].section && rows[2].section > rows[0].section, "Pinned is a section of its own")
        let header = try #require(inbox.supplementaryView(
            forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: rows[0].section)
        ))
        #expect(shell.descendants(of: header).contains { ($0 as? UILabel)?.text == "Pinned" })
        _ = await shell.scope.settle()
    }

    /// A pinned lead lists one line over its thread strip, closed: its crew is listed nowhere,
    /// Working included, until the strip opens it under the lead, in Pinned.
    @Test func aPinnedLeadsCrewWaitsInItsClosedStrip() async throws {
        let pins = #"{"revision":2,"pins":[\#(Self.session("pin_Lead00000001", "sess-lead", "ok"))]}"#
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 1_400), regular: false, pins: pins)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        connection.sessionStore.upsert(makeTestSession(id: "sess-lead", name: "Build 60 lead", status: .busy))
        for id in ["sess-worker", "sess-reviewer"] {
            var member = makeTestSession(id: id, name: id, status: .busy)
            member.parentSessionId = "sess-lead"
            connection.sessionStore.upsert(member)
        }
        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: SessionInboxViewController.self)
            guard let rows = list.map({ shell.sessionRows(of: $0) }) else { return false }
            return rows.first?.id == "sess-lead" && rows.first?.layout == .pinned
                && Set(rows.map(\.id)) == ["sess-lead", "sess-review", "sess-release"]
        }, "Pinned lists the lead alone, and its crew is listed nowhere")
        let inbox = try #require(list)
        let strip = try #require(shell.descendants(of: inbox).compactMap { $0 as? UIControl }
            .first { $0.accessibilityIdentifier == "thread.nav.sess-lead" })
        #expect(strip.accessibilityValue == "Collapsed")

        strip.sendActions(for: .touchUpInside)
        #expect(await shell.settles {
            let rows = shell.sessionRows(of: inbox)
            return rows.count == 5 && rows[0].id == "sess-lead"
                && Set(rows[1...2].map(\.id)) == ["sess-worker", "sess-reviewer"]
                && rows[1...2].allSatisfy { $0.section == rows[0].section }
        }, "open, the strip lists the crew under the lead, in Pinned: \(shell.sessionRows(of: inbox))")
        _ = await shell.scope.settle()
    }

    /// Pins that name no session the list can show (a file, a deleted session) leave it without
    /// a Pinned section: no empty header, no Edit, every session in its usual section.
    @Test func pinsThatNameNoListedSessionLeaveNoPinnedSection() async throws {
        let entries = [Self.place("pin_Book00000003", "~/Books/report.pdf", "file", "ok"),
                       Self.session("pin_OldChat00005", "sess-deleted", "missing")]
        let pins = #"{"revision":4,"pins":[\#(entries.joined(separator: ","))]}"#
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false, pins: pins)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        #expect(connection.pins.pins.count == 2, "the list has pins to consider")
        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: SessionInboxViewController.self)
            return list.map { shell.sessionRows(of: $0).map(\.id).sorted() } == ["sess-release", "sess-review"]
        })
        let inbox = try #require(list)

        #expect(shell.sessionRows(of: inbox).map(\.layout) == [.full, .full], "no row is a pinned one")
        let views = shell.descendants(of: inbox)
        #expect(!views.contains { ($0 as? UILabel)?.text == "Pinned" }, "no Pinned header")
        #expect(!views.contains { $0.accessibilityIdentifier == "workspace.sessionList.pinned.edit" }, "no Edit")
        _ = await shell.scope.settle()
    }

    /// Pinned's Edit moves a pinned session's row, and Done saves the order: All Sessions' pins
    /// swap the places they held, and every other pin keeps its own.
    @Test func pinnedEditMovesASessionAndDoneSavesTheOrder() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false, requests: requests)
        defer { shell.end() }
        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: SessionInboxViewController.self)
            return list.map { shell.sessionRows(of: $0).map(\.id) } == ["sess-release", "sess-review"]
        })
        let inbox = try #require(list)
        let edit = try #require(shell.descendants(of: inbox).compactMap { $0 as? UIButton }
            .first { $0.accessibilityIdentifier == "workspace.sessionList.pinned.edit" })
        #expect(edit.configuration?.title == "Edit")

        edit.sendActions(for: .primaryActionTriggered)
        #expect(await shell.settles { inbox.isEditing && edit.configuration?.title == "Done" })
        // Read now: a notice above Pinned (the failed refresh's cached-data warning) can come in meanwhile.
        let pinned = try #require(shell.sessionRows(of: inbox).first?.section)
        let first = try #require(inbox.layoutAttributesForItem(at: IndexPath(item: 0, section: pinned)))
        // The second pin dragged above the first, as its reorder control moves it.
        #expect(inbox.beginInteractiveMovementForItem(at: IndexPath(item: 1, section: pinned)))
        inbox.updateInteractiveMovementTargetPosition(CGPoint(x: first.frame.midX, y: first.frame.minY + 2))
        inbox.endInteractiveMovement()
        #expect(await shell.settles { shell.sessionRows(of: inbox).map(\.id) == ["sess-review", "sess-release"] },
                "both pins stay in Pinned, in the new order: \(shell.sessionRows(of: inbox))")
        #expect(requests.withLock { !$0.contains { $0.hasPrefix("PUT ") } }, "nothing is saved before Done")
        edit.sendActions(for: .primaryActionTriggered)
        #expect(await shell.settles { !inbox.isEditing })

        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { requests.withLock { $0.contains { $0.hasPrefix("PUT ") } } })
        let put = try #require(requests.withLock { $0.first { $0.hasPrefix("PUT ") } })
        let order = ["pin_Notebook0001", "pin_Review000006", "pin_Book00000003", "pin_OldPlan00004", "pin_OldChat00005", "pin_Release00002"]
        let places = order.compactMap { put.range(of: $0)?.lowerBound }
        #expect(places.count == order.count && places == places.sorted(), "Review takes Release's place: \(put)")
        _ = await shell.scope.settle()
    }

    /// Past six pins, Pinned lists the first five and folds the rest behind "N More"; a
    /// folded pin's session stays in its usual section until the fold opens.
    @Test func pastSixPinsTheRestFoldBehindMore() async throws {
        let ids = (1...7).map { "sess-\($0)" }
        let entries = ids.enumerated().map { Self.session("pin_Fold\($0.offset)", $0.element, "ok") }
        let pins = #"{"revision":3,"pins":[\#(entries.joined(separator: ","))]}"#
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 1_400), regular: false, pins: pins)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        for id in ids {
            connection.sessionStore.upsert(makeTestSession(id: id, name: "Session \(id)", status: .busy))
        }
        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: SessionInboxViewController.self)
            return list.map { shell.sessionRows(of: $0).filter { $0.layout == .pinned }.map(\.id) } == Array(ids.prefix(5))
        }, "the first five pins")
        let inbox = try #require(list)
        let folded = shell.sessionRows(of: inbox).filter { ["sess-6", "sess-7"].contains($0.id) }
        #expect(folded.map(\.layout) == [.full, .full], "a folded pin's session keeps its usual row: \(folded)")

        let more = try #require(shell.descendants(of: inbox).compactMap { $0 as? SessionListFoldControl }
            .first { $0.accessibilityIdentifier == "workspace.sessionList.pinned.more" })
        #expect(more.accessibilityLabel == "2 More" && more.accessibilityValue == "Collapsed")
        #expect(more.accessibilityActivate())
        #expect(await shell.settles {
            shell.sessionRows(of: inbox).filter { $0.layout == .pinned }.map(\.id) == ids
        }, "open, the fold lists every pin in Pinned: \(shell.sessionRows(of: inbox))")
        #expect(shell.sessionRows(of: inbox).filter { ids.contains($0.id) }.count == ids.count, "and each once")
        _ = await shell.scope.settle()
    }

    /// A workspace's list leads with its own pinned sessions, in any worktree; a pin of a
    /// session elsewhere stays out of it.
    @Test func aWorkspaceListLeadsWithOnlyItsOwnPinnedSessions() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        let workspace = makeTestWorkspace(id: "ws-oppi", name: "oppi")
        connection.workspaceStore.upsert(workspace, serverId: shell.serverId)
        var review = makeTestSession(id: "sess-review", workspaceId: "ws-oppi", name: "Review the pins change", status: .ready)
        review.worktreeId = "wt_feature-aQRrdvpH"
        connection.sessionStore.upsert(review)
        connection.sessionStore.upsert(makeTestSession(id: "sess-local", workspaceId: "ws-oppi", name: "Not pinned", status: .busy))
        shell.root.navigation.open(.place(.sessions(WorkspaceNavTarget(serverId: shell.serverId, workspace: workspace))))

        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: WorkspaceDetailViewController.self)
            return list.map { shell.sessionRows(of: $0).map(\.id) } == ["sess-review", "sess-local"]
        }, "Only this workspace's pin, from another worktree, then its own sessions; Release runs elsewhere")
        let rows = shell.sessionRows(of: try #require(list))
        #expect(rows.map(\.layout) == [.pinned, .full])
        _ = await shell.scope.settle()
    }

    /// A pinned worker lists at its own pin, always: its pinned lead's open thread does not
    /// list it again as a child row, and the lead's strip still counts the crew.
    @Test func aPinnedWorkerListsOnceBesideItsPinnedLead() async throws {
        let pins = #"{"revision":2,"pins":[\#(Self.session("pin_Lead00000001", "sess-lead", "ok")),\#(Self.session("pin_Worker00002", "sess-worker", "ok"))]}"#
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 1_400), regular: false, pins: pins)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        connection.sessionStore.upsert(makeTestSession(id: "sess-lead", name: "Build 60 lead", status: .busy))
        var worker = makeTestSession(id: "sess-worker", name: "Worker", status: .busy)
        worker.parentSessionId = "sess-lead"
        connection.sessionStore.upsert(worker)

        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: SessionInboxViewController.self)
            guard let rows = list.map({ shell.sessionRows(of: $0) }) else { return false }
            return Set(rows.map(\.id)) == ["sess-lead", "sess-worker", "sess-review", "sess-release"]
                && rows.count == 4
                && rows.filter { $0.id == "sess-worker" }.map(\.layout) == [.pinned]
        }, "The worker lists at its own pin: \(list.map { shell.sessionRows(of: $0) } ?? [])")
        let inbox = try #require(list)

        // Opening the lead's thread adds no second row for the worker.
        let strip = try #require(shell.descendants(of: inbox).compactMap { $0 as? UIControl }
            .first { $0.accessibilityIdentifier == "thread.nav.sess-lead" })
        strip.sendActions(for: .touchUpInside)
        #expect(await shell.settles {
            let rows = shell.sessionRows(of: inbox)
            return rows.count == 4
                && rows.filter { $0.id == "sess-worker" }.map(\.layout) == [.pinned]
                && rows.filter { $0.id == "sess-lead" }.count == 1
        }, "one row each, opened: \(shell.sessionRows(of: inbox))")
        _ = await shell.scope.settle()
    }

    /// A workspace whose only session is pinned in another worktree lists Pinned, and no empty
    /// state under it: a pinned row is a row, so the list is not empty.
    @Test func aWorkspaceWhoseOnlySessionIsPinnedShowsNoEmptyState() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        let workspace = makeTestWorkspace(id: "ws-oppi", name: "oppi")
        connection.workspaceStore.upsert(workspace, serverId: shell.serverId)
        var review = makeTestSession(id: "sess-review", workspaceId: "ws-oppi", name: "Review the pins change", status: .ready)
        review.worktreeId = "wt_feature-aQRrdvpH"
        connection.sessionStore.upsert(review)
        shell.root.navigation.open(.place(.sessions(WorkspaceNavTarget(serverId: shell.serverId, workspace: workspace))))

        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: WorkspaceDetailViewController.self)
            return list.map { shell.sessionRows(of: $0).map(\.id) } == ["sess-review"]
        }, "The workspace's other-worktree pin lists in Pinned")
        let open = try #require(list)
        #expect(open.numberOfSections == 1, "Pinned is the list's only section, with no empty state under it")
        _ = await shell.scope.settle()
    }

    private static func actions(in menu: UIMenu) -> [UIAction] {
        menu.children.flatMap { element -> [UIAction] in
            if let action = element as? UIAction { return [action] }
            if let menu = element as? UIMenu { return actions(in: menu) }
            return []
        }
    }
}

/// The real workspace shell in a window of its own: the split layout at a
/// regular width, the drawer at a compact one.
@MainActor
private struct ShellWindow {
    let root: AppRootEnvironment
    let serverId: String
    let scope: TestURLProtocol.RouteScope
    let window: UIWindow
    let controller: WorkspaceShellController

    init(root: AppRootEnvironment, serverId: String, scope: TestURLProtocol.RouteScope, size: CGSize, regular: Bool) throws {
        self.root = root
        self.serverId = serverId
        self.scope = scope
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = regular ? .regular : .compact
        window.traitOverrides.verticalSizeClass = .regular
        window.traitOverrides.appRootEnvironment = root
        // New Panes settings of the test's own: the simulator's saved sides never reach it.
        root.navigation.panes.preferences = UserDefaults(suiteName: "PinnedScreenTests-\(UUID().uuidString)") ?? .standard
        root.navigation.window = window
        root.opener.launchDidFinish()
        controller = WorkspaceShellController(root: root)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
    }

    /// The shell's sidebar: the split's primary column, or the drawer's.
    var sidebar: WorkspaceSidebarViewController? {
        Self.first(WorkspaceSidebarViewController.self, in: controller)
    }

    var pinned: PinnedViewController? {
        Self.first(PinnedViewController.self, in: controller)
    }

    /// The session list of the first `Screen` in the shell (All Sessions, a workspace's list),
    /// brought up to date.
    func sessionList<Screen: UIViewController>(of type: Screen.Type) -> UICollectionView? {
        guard let screen = Self.first(type, in: controller) else { return nil }
        screen.updatePropertiesIfNeeded()
        screen.view.layoutIfNeeded()
        return descendants(of: screen.view).compactMap { $0 as? UICollectionView }
            .first { $0.accessibilityIdentifier == "workspace.sessionList" }
    }

    /// The list's session rows on screen, top to bottom: each row's section, session, and layout.
    /// Other rows (a prompt, the cached-data warning) are left out.
    func sessionRows(of list: UICollectionView) -> [(section: Int, id: String, layout: SessionRowView.Layout)] {
        list.layoutIfNeeded()
        return (0..<list.numberOfSections).flatMap { section in
            (0..<list.numberOfItems(inSection: section)).compactMap { item in
                ((list.cellForItem(at: IndexPath(item: item, section: section)) as? UICollectionViewListCell)?
                    .contentConfiguration as? SessionListEntryConfiguration)
                    .map { (section, $0.row.entry.session.id, $0.row.layout) }
            }
        }
    }

    var split: UISplitViewController? {
        Self.first(UISplitViewController.self, in: controller)
    }

    /// The window's pane area, the split's detail column.
    var host: PaneHostController? {
        Self.first(PaneHostController.self, in: controller)
    }

    /// The routed stack inside the pane area.
    var routedStack: ShellNavigationController? {
        host.flatMap { Self.first(ShellNavigationController.self, in: $0) }
    }

    /// The sidebar row button with `identifier`, on screen.
    func element(_ identifier: String, in sidebar: WorkspaceSidebarViewController) -> SidebarRowElement? {
        sidebarCells(sidebar).map(\.element).first { $0.accessibilityIdentifier == identifier && !$0.isHidden }
    }

    /// Sidebar row identifiers from top to bottom.
    func elementOrder(in sidebar: WorkspaceSidebarViewController) -> [String] {
        sidebarCells(sidebar).sorted { $0.frame.minY < $1.frame.minY }.compactMap {
            $0.element.isHidden ? $0.accessibilityIdentifier : $0.element.accessibilityIdentifier
        }
    }

    func list(in screen: PinnedViewController) -> UICollectionView? {
        descendants(of: screen.view).compactMap { $0 as? UICollectionView }.first { $0.accessibilityIdentifier == "pinned.list" }
    }

    /// The pin ids the Pinned screen lists in `section`.
    func items(in section: PinnedViewController.Section) -> [String] {
        guard let screen = pinned, let list = list(in: screen),
              let source = list.dataSource as? UICollectionViewDiffableDataSource<PinnedViewController.Section, String>,
              source.snapshot().sectionIdentifiers.contains(section) else { return [] }
        return source.snapshot().itemIdentifiers(inSection: section)
    }

    /// The Pinned screen's cell for pin `id` (a session card or a tile), on screen.
    func cell(_ id: String) -> UICollectionViewCell? {
        guard let screen = pinned, let list = list(in: screen),
              let source = list.dataSource as? UICollectionViewDiffableDataSource<PinnedViewController.Section, String>,
              let indexPath = source.indexPath(for: id) else { return nil }
        list.layoutIfNeeded()
        return list.cellForItem(at: indexPath)
    }

    /// A tap on a pin row, as the list delivers it.
    func tap(_ id: String) throws {
        let screen = try #require(pinned)
        let list = try #require(list(in: screen))
        let cell = try #require(cell(id))
        let indexPath = try #require(list.indexPath(for: cell))
        list.delegate?.collectionView?(list, didSelectItemAt: indexPath)
    }

    private func sidebarCells(_ sidebar: WorkspaceSidebarViewController) -> [SidebarListCell] {
        guard let list = descendants(of: sidebar.view).compactMap({ $0 as? UICollectionView })
            .first(where: { $0.accessibilityIdentifier == "workspace.sidebar.scroll" }) else { return [] }
        return list.visibleCells.compactMap { $0 as? SidebarListCell }.filter { !$0.isHidden }
    }

    /// Lays the window out until `condition` holds.
    func settles(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(5)) {
            controller.updatePropertiesIfNeeded()
            sidebar?.loadViewIfNeeded()
            sidebar?.updatePropertiesIfNeeded()
            pinned?.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            sidebar?.view.layoutIfNeeded()
            pinned?.view.layoutIfNeeded()
            return condition()
        }
    }

    func end() {
        hideTestWindow(window)
        window.rootViewController = nil
        scope.end()
    }

    func descendants(of view: UIView) -> [UIView] {
        view.subviews + view.subviews.flatMap(descendants(of:))
    }

    private static func first<T: UIViewController>(_ type: T.Type, in controller: UIViewController) -> T? {
        (controller as? T) ?? (controller.presentedViewController.flatMap { first(type, in: $0) })
            ?? controller.children.lazy.compactMap { first(type, in: $0) }.first
    }
}
