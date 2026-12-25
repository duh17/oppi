import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// Pin on a link's long-press menu, on the phone's compact window and the iPad
/// mini's wide one. A pane's grip menu pins what a pane shows, and a pane
/// needs a wide window; a link's own Pin is on both, for a web page and for
/// every file-like link that resolves to something Oppi can show.
@Suite("Link pin menu", .serialized)
@MainActor
struct LinkPinMenuTests {
    private nonisolated static let workspaceId = "ws-link"
    private nonisolated static let webURL = URL(string: "https://oppi.example.invalid/timeline")
        ?? URL(filePath: "/timeline")
    /// The workspace's root: a folder and a file.
    private nonisolated static let rootListing = #"""
    {"path":"","truncated":false,"entries":[
    {"name":"Sources","type":"directory","size":0,"modifiedAt":1},
    {"name":"Route.md","type":"file","size":420,"modifiedAt":1}]}
    """#
    private nonisolated static let sourcesListing = #"""
    {"path":"Sources/","truncated":false,"entries":[
    {"name":"App.swift","type":"file","size":900,"modifiedAt":1}]}
    """#

    /// A wide-window web page pin, as the pane menu saves it.
    private nonisolated static var webPin: String {
        #"{"revision":1,"pins":[{"id":"pin_WebPage000001","target":{"kind":"browser","url":"\#(webURL.absoluteString)"},"createdAt":1,"status":"ok"}]}"#
    }

    /// A pin of the workspace file a `[[Route.md]]` link names.
    private nonisolated static var filePin: String {
        #"{"revision":2,"pins":[{"id":"pin_RouteMd000002","target":{"kind":"file","origin":"workspace","workspace":"\#(workspaceId)","worktree":null,"path":"Route.md","line":null},"createdAt":2,"status":"ok"}]}"#
    }

    private nonisolated static let noPins = #"{"revision":0,"pins":[]}"#

    /// A session a link names (`oppi://session/…`).
    private nonisolated static let sessionId = "sess-route-notes"

    /// That session, already pinned, as a row's Pin saves it.
    private nonisolated static var sessionPin: String {
        #"{"revision":1,"pins":[{"id":"pin_Session00001","target":{"kind":"session","id":"\#(sessionId)"},"createdAt":1,"status":"ok"}]}"#
    }

    /// A home file a `[[~/…]]` link names, and the real path the server's
    /// lookup answers with.
    private nonisolated static let homeLink = "~/notes/todo.md"
    private nonisolated static let homeRealPath = "/Users/someone/notes/todo.md"

    // MARK: Link kinds

    /// Every link kind a pin names gets a Pin in its own
    /// long-press menu, added where the menu is built for chat and readers
    /// alike; a link that names no place a pin saves gets no item at all.
    @Test func everyLinkKindThatAPinNamesOffersPin() async throws {
        let fixture = try await Window(regular: false, pins: Self.noPins)
        defer { fixture.end() }
        let requests: [(String, AppOpenRequest)] = [
            ("a web page", .webLink(Self.webURL)),
            ("a workspace file", .resourceReference(Self.wikiLink("Route.md", serverId: fixture.serverId))),
            ("a folder", .resourceReference(Self.wikiLink("Sources", serverId: fixture.serverId))),
            ("a file:// link", Self.fileLinkRequest()),
            ("a home file", Self.homeLinkRequest(serverId: fixture.serverId)),
            ("a session link", .session(SessionOpen(sessionId: Self.sessionId, origin: .link))),
            ("a thread link", .thread(SessionOpen(sessionId: Self.sessionId, origin: .link))),
            ("an oppi:// file link", .pane(PaneLink(server: nil, route: .file(.workspace(id: Self.workspaceId, worktree: nil), path: "Route.md", line: 4)), sourceServerID: fixture.serverId)),
            ("an oppi://browser link", .pane(PaneLink(server: nil, route: .browser(Self.webURL)), sourceServerID: fixture.serverId)),
        ]
        for (name, request) in requests {
            #expect(LinkPinMenu.offers(request), "\(name) offers Pin")
            let items = MarkdownLinkInteractionSupport.linkItems(for: request, textView: fixture.textView)
            #expect(items.contains { $0 is UIDeferredMenuElement }, "\(name)'s menu holds the Pin")
        }
        let others: [(String, AppOpenRequest)] = [
            ("a workspace's Git", .pane(PaneLink(server: nil, route: .git(workspace: Self.workspaceId, worktree: nil)), sourceServerID: fixture.serverId)),
            ("an absolute host path", .resourceReference(ResourceReference(
                target: "/tmp/elsewhere.md", sourceServerID: fixture.serverId, workspaceID: nil,
                sourceSessionID: nil, fileCandidatePath: "/tmp/elsewhere.md", kind: .hostFile,
                lineAnchor: nil, visibleLabel: "elsewhere.md"
            ))),
            ("a mailto: link", .system(try #require(URL(string: "mailto:someone@example.invalid")))),
        ]
        for (name, request) in others {
            #expect(!LinkPinMenu.offers(request), "\(name) has no pin to offer")
            let items = MarkdownLinkInteractionSupport.linkItems(for: request, textView: fixture.textView)
            #expect(!items.contains { $0 is UIDeferredMenuElement }, "\(name)'s menu shows no dead Pin")
        }
    }

    /// A session's `oppi://session/…` link pins the session on the server the
    /// link opens on: the route a session row's Pin saves, so one pin.
    @Test func aSessionLinkPinsTheSession() async throws {
        let fixture = try await Window(regular: false, pins: Self.noPins)
        defer { fixture.end() }
        let request = AppOpenRequest.session(SessionOpen(sessionId: Self.sessionId, origin: .link))
        let place = try #require(await LinkPinMenu.place(for: request, opener: fixture.root.opener))
        #expect(place.route == .session(Self.sessionId))
        #expect(place.serverId == fixture.serverId)

        let toggle = try #require(await LinkPinMenu.toggle(for: request, in: fixture.textView))
        #expect(toggle.title == "Pin")
        #expect(toggle.identifier == "link.menu.pin")
        toggle.run()
        #expect(await fixture.addedTarget() == .session(Self.sessionId))
    }

    /// A server that pins only sessions (`capabilities.pins.targets`): its session links offer Pin,
    /// and a page's or a file's menu fills in none, since the server would refuse it.
    @Test func aServerThatPinsOnlySessionsOffersPinOnTheirLinksAlone() async throws {
        let fixture = try await Window(regular: false, pins: Self.noPins, pinTargets: ["session"])
        defer { fixture.end() }
        let session = AppOpenRequest.session(SessionOpen(sessionId: Self.sessionId, origin: .link))
        let toggle = try #require(await LinkPinMenu.toggle(for: session, in: fixture.textView))
        toggle.run()
        #expect(await fixture.addedTarget() == .session(Self.sessionId))
        for request in [
            AppOpenRequest.webLink(Self.webURL),
            .resourceReference(Self.wikiLink("Route.md", serverId: fixture.serverId)),
            .resourceReference(Self.wikiLink("Sources", serverId: fixture.serverId)),
        ] {
            #expect(await LinkPinMenu.place(for: request, opener: fixture.root.opener) != nil)
            #expect(await LinkPinMenu.item(for: request, in: fixture.textView) == nil)
        }
    }

    /// A pinned session's link reads Unpin, and choosing it takes that pin out
    /// of the list the server keeps, as the row's Unpin does.
    @Test func aPinnedSessionLinkUnpinsThatSession() async throws {
        let fixture = try await Window(regular: false, pins: Self.sessionPin)
        defer { fixture.end() }
        let request = AppOpenRequest.session(SessionOpen(sessionId: Self.sessionId, origin: .link))
        let toggle = try #require(await LinkPinMenu.toggle(for: request, in: fixture.textView))
        #expect(toggle.title == "Unpin")
        #expect(toggle.identifier == "link.menu.unpin")
        toggle.run()
        #expect(await fixture.savedPinIds() == [], "Unpin saved the list without the session")
    }

    /// A home file link written `~/…` pins the file as the File Browser names
    /// it: the lookup's absolute answer is not what a pin stores.
    @Test func aHomeFileLinkPinsTheHomePathTheFileBrowserNames() async throws {
        let fixture = try await Window(regular: false, pins: Self.noPins)
        defer { fixture.end() }
        let request = Self.homeLinkRequest(serverId: fixture.serverId)
        let place = try #require(await LinkPinMenu.place(for: request, opener: fixture.root.opener))
        #expect(place.route == .file(.host, path: Self.homeLink, line: nil))
        #expect(place.serverId == fixture.serverId)

        let toggle = try #require(await LinkPinMenu.toggle(for: request, in: fixture.textView))
        toggle.run()
        #expect(await fixture.addedTarget() == .file(.host, path: Self.homeLink, line: nil))
    }

    /// The `.md` a home link leaves out comes from the file the lookup found,
    /// and another file is no pin for that link; a path written `/…` has none.
    @Test func aHomeLinksPathIsTheFileTheLookupFound() {
        let bare = ResourceReference(
            target: "~/notes/todo", sourceServerID: "s", workspaceID: nil, sourceSessionID: nil,
            fileCandidatePath: "~/notes/todo", kind: .hostFile, lineAnchor: nil, visibleLabel: "todo"
        )
        #expect(bare.pinnedHomePath(found: Self.homeRealPath) == Self.homeLink)
        #expect(bare.pinnedHomePath(found: "/Users/someone/notes/other.md") == nil)
        let absolute = ResourceReference(
            target: Self.homeRealPath, sourceServerID: "s", workspaceID: nil, sourceSessionID: nil,
            fileCandidatePath: Self.homeRealPath, kind: .hostFile, lineAnchor: nil, visibleLabel: "todo.md"
        )
        #expect(absolute.pinnedHomePath(found: Self.homeRealPath) == nil)
    }

    // MARK: Targets and devices

    /// A reported bug: a page in a chat offers Pin on the phone, where no
    /// pane can hold it, and the same page on the iPad's wide window keeps its
    /// pane items beside the Pin.
    @Test func aWebLinkOffersPinOnThePhoneAndOnTheIPad() async throws {
        for regular in [false, true] {
            let fixture = try await Window(regular: regular, pins: Self.noPins)
            defer { fixture.end() }
            let request = AppOpenRequest.webLink(Self.webURL)
            // A wide window adds its pane items once the shell has laid the
            // pane out; the Pin belongs to both.
            let expected = regular ? 2 : 1
            var items: [UIMenuElement] = []
            _ = await waitForMainActorCondition(timeout: .seconds(5)) {
                fixture.settle()
                items = MarkdownLinkInteractionSupport.linkItems(for: request, textView: fixture.textView)
                return items.count == expected
            }
            #expect(items.count == expected, "\(regular ? "wide" : "compact"): pane items then Pin")
            #expect(items.last is UIDeferredMenuElement, "the Pin is read when the menu opens")

            let item = try #require(await LinkPinMenu.item(for: request, in: fixture.textView))
            #expect(item.accessibilityIdentifier == "link.menu.pin")
            #expect((item as? UIAction)?.title == "Pin")
            let place = try #require(await LinkPinMenu.place(for: request, opener: fixture.root.opener))
            #expect(place.route == .browser(Self.webURL))
            #expect(place.serverId == fixture.serverId)
        }
    }

    /// A page pinned from the phone's chat menu is the page the pane menu pins:
    /// one pin, so the same page reads Unpin everywhere.
    @Test func aPinnedWebPageOffersUnpinOnBothWindows() async throws {
        for regular in [false, true] {
            let fixture = try await Window(regular: regular, pins: Self.webPin)
            defer { fixture.end() }
            let request = AppOpenRequest.webLink(Self.webURL)
            let item = try #require(await LinkPinMenu.item(for: request, in: fixture.textView))
            #expect(item.accessibilityIdentifier == "link.menu.unpin", "\(regular ? "wide" : "compact"): the page is pinned")
            #expect((item as? UIAction)?.title == "Unpin")
        }
    }

    /// A `[[Route.md]]` link resolves against its checkout, and Pin saves the
    /// file the tap would open; on the phone as on the iPad.
    @Test func aWikiLinkPinsTheFileItResolvesToOnBothWindows() async throws {
        for regular in [false, true] {
            let fixture = try await Window(regular: regular, pins: Self.noPins)
            defer { fixture.end() }
            let request = AppOpenRequest.resourceReference(Self.wikiLink("Route.md", serverId: fixture.serverId))
            let place = try #require(await LinkPinMenu.place(for: request, opener: fixture.root.opener))
            #expect(place.route == .file(.workspace(id: Self.workspaceId, worktree: nil), path: "Route.md", line: nil))
            #expect(place.serverId == fixture.serverId)
            #expect(await LinkPinMenu.item(for: request, in: fixture.textView) != nil, "the link's menu offers Pin")
        }
    }

    /// A link that names a folder pins the folder as the File Browser does: no
    /// trailing slash, so it is one pin wherever it was saved.
    @Test func aFolderLinkPinsTheFolderAsTheFileBrowserDoes() async throws {
        let fixture = try await Window(regular: true, pins: Self.noPins)
        defer { fixture.end() }
        let request = AppOpenRequest.resourceReference(Self.wikiLink("Sources", serverId: fixture.serverId))
        let place = try #require(await LinkPinMenu.place(for: request, opener: fixture.root.opener))
        #expect(place.route == .files(workspace: Self.workspaceId, path: "Sources"))
    }

    /// A `file://` link in a workspace pins the workspace file it names, and
    /// gives the wide window's pane items too.
    @Test func aFileURLLinkPinsItsWorkspaceFile() async throws {
        let fixture = try await Window(regular: false, pins: Self.noPins)
        defer { fixture.end() }
        let url = try #require(URL(string: "file:///Users/someone/Projects/route/Route.md"))
        let request = AppOpenRequest.fileLink(FileLinkPayload(
            workspaceID: Self.workspaceId, filePath: url.path, originalURL: url
        ))
        let place = try #require(await LinkPinMenu.place(for: request, opener: fixture.root.opener))
        #expect(place.route == .file(.workspace(id: Self.workspaceId, worktree: nil), path: "Route.md", line: nil))
    }

    /// The route a pin stores, from any place that names it: a folder without
    /// its slash, the home folder as none, a file without a line, and nothing
    /// for a place no pin names.
    @Test func aPinStoresThePlaceTheServerNormalizes() {
        #expect(PaneRoute.files(workspace: "ws", path: "Sources/").pinTarget == .files(workspace: "ws", path: "Sources"))
        #expect(PaneRoute.files(workspace: "ws", path: "").pinTarget == .files(workspace: "ws", path: nil))
        #expect(PaneRoute.hostFiles(path: "~").pinTarget == .hostFiles(path: nil))
        #expect(PaneRoute.hostFiles(path: "~/notebook/").pinTarget == .hostFiles(path: "~/notebook"))
        #expect(PaneRoute.file(.host, path: "~/notes/todo.md", line: 12).pinTarget
            == .file(.host, path: "~/notes/todo.md", line: nil))
        #expect(PaneRoute.file(.workspace(id: "ws", worktree: "wt_a"), path: "src/app.ts", line: nil).pinTarget
            == .file(.workspace(id: "ws", worktree: "wt_a"), path: "src/app.ts", line: nil), "a pane pins a worktree's file")
        #expect(PaneRoute.git(workspace: "ws", worktree: nil).pinTarget == nil, "Git opens from links only")
        #expect(PaneRoute.browser(URL(string: "http://127.0.0.1:8080/") ?? Self.webURL).pinTarget == nil,
                "a loopback page has no link")
    }

    /// A host file outside `~/` has no pin route, and content no pin names has
    /// no place at all.
    @Test func aPlaceAPinCannotNameHasNoRoute() {
        let absolute = WorkspaceLinkedFileNavTarget.hostFile(
            serverId: "s", workspaceId: "", path: "/tmp/elsewhere.md"
        )
        #expect(absolute.pinRoute == nil)
        #expect(PaneOpenContent(place: .utility(.pinned), serverId: "s").pinPlace == nil)
        let entry = PaneStackEntry(serverId: "s", route: .git(workspace: "ws", worktree: nil))
        #expect(PaneOpenContent(entry: entry).pinPlace?.route.pinTarget == nil)
    }

    // MARK: Fixtures

    private nonisolated static func wikiLink(_ path: String, serverId: String) -> ResourceReference {
        ResourceReference(
            target: path,
            sourceServerID: serverId,
            workspaceID: workspaceId,
            sourceSessionID: nil,
            fileCandidatePath: path,
            kind: .workspaceFile,
            lineAnchor: nil,
            visibleLabel: path
        )
    }

    /// A `file://` link inside the workspace, as a reply writes one.
    private nonisolated static func fileLinkRequest() -> AppOpenRequest {
        let url = URL(filePath: "/Users/someone/Projects/route/Route.md")
        return .fileLink(FileLinkPayload(workspaceID: workspaceId, filePath: url.path, originalURL: url))
    }

    /// A `[[~/notes/todo.md]]` link: a home file, written the way a pin stores
    /// one.
    private nonisolated static func homeLinkRequest(serverId: String) -> AppOpenRequest {
        .resourceReference(ResourceReference(
            target: homeLink, sourceServerID: serverId, workspaceID: nil, sourceSessionID: nil,
            fileCandidatePath: homeLink, kind: .hostFile, lineAnchor: nil, visibleLabel: "todo.md"
        ))
    }

    /// One write the stub server answered: its method and its body.
    private struct Write {
        let method: String
        let body: Data
    }

    /// The workspace shell over a server that keeps pins, with a text view in
    /// the routed stack where a chat's reply would be: the pane items on a wide
    /// window are read from the panes that hold it.
    @MainActor
    private struct Window {
        let root: AppRootEnvironment
        let serverId: String
        let scope: TestURLProtocol.RouteScope
        let window: UIWindow
        let controller: WorkspaceShellController
        let textView: UITextView
        /// Every write to `/pins` the menu's own action sent.
        let writes: OSAllocatedUnfairLock<[Write]>

        init(regular: Bool, pins: String, pinTargets: [String]? = nil) async throws {
            let writes = OSAllocatedUnfairLock(initialState: [Write]())
            let scope = TestURLProtocol.routeScope { request in
                try LinkPinMenuTests.answer(request, pins: pins, writes: writes)
            }
            let client = makeTestURLProtocolClient()
            let serverId = "sha256:link-pin-\(UUID().uuidString)"
            let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: client)
            let connection = try #require(root.coordinator.connection(for: serverId))
            connection.setSplitStreamCapabilitiesForTesting(pins: true, pinTargets: pinTargets)
            connection.workspaceStore.upsert(makeTestWorkspace(
                id: LinkPinMenuTests.workspaceId, name: "Route", hostMount: "/Users/someone/Projects/route"
            ), serverId: serverId)
            await connection.pins.refresh(api: client)

            self.root = root
            self.serverId = serverId
            self.scope = scope
            self.writes = writes
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: regular ? CGSize(width: 1133, height: 744) : CGSize(width: 390, height: 844))
            window.traitOverrides.horizontalSizeClass = regular ? .regular : .compact
            window.traitOverrides.verticalSizeClass = .regular
            window.traitOverrides.appRootEnvironment = root
            root.navigation.window = window
            root.opener.launchDidFinish()
            controller = WorkspaceShellController(root: root)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            controller.view.layoutIfNeeded()
            // The routed stack inside the pane host, not a sidebar's: the pane
            // items are read from the panes that hold the reply.
            let host = try #require(Self.first(PaneHostController.self, in: controller), "the shell has a pane host")
            let stack = try #require(Self.first(ShellNavigationController.self, in: host), "the pane host has a routed stack")
            textView = UITextView(frame: CGRect(x: 0, y: 80, width: 320, height: 200))
            stack.view.addSubview(textView)
            stack.view.layoutIfNeeded()
        }

        func end() {
            hideTestWindow(window)
            window.rootViewController = nil
            scope.end()
        }

        /// One update pass, as the shell gets when a screen settles.
        func settle() {
            controller.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
        }

        /// The target of the Pin the menu's own action saved, once the server
        /// has it.
        func addedTarget() async -> PaneRoute? {
            let arrived = await waitForMainActorCondition(timeout: .seconds(5)) {
                writes.withLock { $0.contains { $0.method == "POST" } }
            }
            guard arrived, let body = writes.withLock({ $0.first { $0.method == "POST" }?.body }),
                  let added = try? JSONDecoder().decode(Added.self, from: body) else { return nil }
            return added.target
        }

        /// The pins the menu's Unpin left, in the order it saved them.
        func savedPinIds() async -> [String]? {
            let arrived = await waitForMainActorCondition(timeout: .seconds(5)) {
                writes.withLock { $0.contains { $0.method == "PUT" } }
            }
            guard arrived, let body = writes.withLock({ $0.first { $0.method == "PUT" }?.body }),
                  let saved = try? JSONDecoder().decode(Saved.self, from: body) else { return nil }
            return saved.pins.map(\.id)
        }

        private struct Added: Decodable { let target: PaneRoute }
        private struct Saved: Decodable {
            struct Entry: Decodable { let id: String }
            let pins: [Entry]
        }

        private static func first<T: UIViewController>(_ type: T.Type, in controller: UIViewController) -> T? {
            (controller as? T) ?? controller.children.lazy.compactMap { first(type, in: $0) }.first
        }
    }

    /// The server's side: the pins it keeps, the two listings a wiki link
    /// reads, and a home file's own read; every write to `/pins` is recorded
    /// and answered with the list it would leave, and everything else is a 404.
    private nonisolated static func answer(
        _ request: URLRequest,
        pins: String,
        writes: OSAllocatedUnfairLock<[Write]>
    ) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let method = request.httpMethod ?? "GET"
        func response(_ body: String, status: Int = 200, headers: [String: String] = [:]) throws -> (Data, HTTPURLResponse) {
            (Data(body.utf8), try #require(HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"].merging(headers) { $1 }
            )))
        }
        if url.path == "/pins", method != "GET" {
            let body = Self.body(request)
            writes.withLock { $0.append(Write(method: method, body: body)) }
            // A Pin answers the list with the route it saved; an Unpin the list
            // it kept.
            guard method == "POST",
                  let json = try? JSONSerialization.jsonObject(with: body),
                  let added = json as? [String: Any],
                  let target = added["target"] else {
                return try response(#"{"revision":1,"pins":[]}"#)
            }
            let saved: [String: Any] = ["revision": 1, "pins": [
                ["id": "pin_Saved00001", "target": target, "createdAt": 1, "status": "ok"],
            ], "pinId": "pin_Saved00001"]
            return try response(String(decoding: try JSONSerialization.data(withJSONObject: saved), as: UTF8.self))
        }
        // A home file's read answers with the real path a pin cannot name.
        if url.path == "/files/current", method == "HEAD" {
            return try response("", headers: ["X-Oppi-Resolved-Path": homeRealPath])
        }
        let body: String? = switch url.path {
        case "/pins": pins
        case "/workspaces/\(workspaceId)/contents", "/workspaces/\(workspaceId)/contents/": rootListing
        case "/workspaces/\(workspaceId)/contents/Sources", "/workspaces/\(workspaceId)/contents/Sources/": sourcesListing
        default: nil
        }
        return try response(body ?? #"{"error":"Not found"}"#, status: body == nil ? 404 : 200)
    }

    /// A request's body: URLSession hands it over as a stream.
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
}
