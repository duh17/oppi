import Foundation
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

    // MARK: Targets and devices

    /// The owner's report: a page in a chat offers Pin on the phone, where no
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

        init(regular: Bool, pins: String) async throws {
            let scope = TestURLProtocol.routeScope { request in
                try LinkPinMenuTests.answer(request, pins: pins)
            }
            let client = makeTestURLProtocolClient()
            let serverId = "sha256:link-pin-\(UUID().uuidString)"
            let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: client)
            let connection = try #require(root.coordinator.connection(for: serverId))
            connection.setSplitStreamCapabilitiesForTesting(pins: true)
            connection.workspaceStore.upsert(makeTestWorkspace(
                id: LinkPinMenuTests.workspaceId, name: "Route", hostMount: "/Users/someone/Projects/route"
            ), serverId: serverId)
            await connection.pins.refresh(api: client)

            self.root = root
            self.serverId = serverId
            self.scope = scope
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

        private static func first<T: UIViewController>(_ type: T.Type, in controller: UIViewController) -> T? {
            (controller as? T) ?? controller.children.lazy.compactMap { first(type, in: $0) }.first
        }
    }

    /// The server's side: the pins it keeps and the two listings a wiki link
    /// reads; everything else is a 404.
    private nonisolated static func answer(_ request: URLRequest, pins: String) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let body: String? = switch url.path {
        case "/pins": pins
        case "/workspaces/\(workspaceId)/contents", "/workspaces/\(workspaceId)/contents/": rootListing
        case "/workspaces/\(workspaceId)/contents/Sources", "/workspaces/\(workspaceId)/contents/Sources/": sourcesListing
        default: nil
        }
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: body == nil ? 404 : 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ))
        return (Data((body ?? #"{"error":"Not found"}"#).utf8), response)
    }
}
