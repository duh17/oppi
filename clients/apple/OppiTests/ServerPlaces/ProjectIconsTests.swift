import Foundation
import Testing
import UIKit
@testable import Oppi

/// The icons people choose for a server's projects: where each comes from, how a row draws it, and what
/// choosing one asks of the server.
@Suite("Project icons", .serialized)
@MainActor
struct ProjectIconsTests {
    private static let serverId = "sha256:project-icons"
    private static let assetId = "ia_" + String(repeating: "B", count: 43)
    private static let tree = #"""
    {"places":[{"id":"g","title":"Global","symbol":"globe"},{"id":"o","title":"Orchard","icon":{"kind":"emoji","value":"🌱"}},
    {"id":"h","parent":"o","title":"Greenhouse"},{"id":"w","title":"Website","icon":{"kind":"symbol","name":"leaf"}}]}
    """#
    private static let treePage = "\(ServerPlaces.treeEntry)/\(ServerPlaces.treePage)"

    private struct Fixture {
        let root: AppRootEnvironment
        let connection: ServerConnection
        let places: ScriptedPlaces
    }

    /// A server with places, and with their icons when `icons`.
    private func open(icons: Bool = true) async throws -> Fixture {
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        let places = ScriptedPlaces(on: connection)
        if icons { connection.serverCapabilities?.placeIcons = .init(version: 1) }
        try places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.tree)
        return Fixture(root: root, connection: connection, places: places)
    }

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10), predicate)
    }

    private static func workspace(_ id: String, icon: IconChoice = .defaultValue) -> Workspace {
        var workspace = makeTestWorkspace(id: id, name: id)
        workspace.icon = icon
        return workspace
    }

    // MARK: Which icon

    @Test func aProjectsIconIsItsPlacesAndFollowsTheTree() async throws {
        let fixture = try await open()
        let icons = ProjectIcons()
        icons.follow([fixture.connection, nil])
        #expect(await eventually { ProjectIcons.icon(of: "o", on: fixture.connection) == .emoji("🌱") })
        #expect(fixture.places.draws[Self.treePage] == ["icon"])
        // What `/workspaces` said once stays unheard: the app keeps its first copy.
        #expect(ProjectIcons.entity(of: Self.workspace("o", icon: .symbol("star")), on: fixture.connection) == .project(.emoji("🌱")))
        #expect(ProjectIcons.entity(of: Self.workspace("h"), on: fixture.connection) == .project(nil))
        #expect(ProjectIcons.entity(of: Self.workspace("g"), on: fixture.connection) == .project(.symbol("globe")))

        try fixture.places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, #"{"places":[{"id":"o","title":"Orchard"}]}"#)
        #expect(await eventually { ProjectIcons.entity(of: Self.workspace("o"), on: fixture.connection) == .project(nil) })
    }

    @Test func aServerWithoutThemIsAskedForNothingAndDrawsItsWorkspacesIcon() async throws {
        let fixture = try await open(icons: false)
        let icons = ProjectIcons()
        icons.follow([fixture.connection])
        #expect(fixture.connection.heldPlaceTree == nil)
        #expect(ProjectIcons.icon(of: "o", on: fixture.connection) == nil)
        #expect(ProjectIcons.entity(of: Self.workspace("o", icon: .symbol("star")), on: fixture.connection)
            == .workspace(.symbol("star"), sandbox: false))
        // The sidebar's own watch of the tree says what it did before there were icons.
        let tree = fixture.connection.placeTree
        tree.resume()
        #expect(await eventually { tree.value != nil })
        #expect(fixture.places.draws[Self.treePage] == nil)
        #expect(!ProjectIcons.offersChoice(of: "o", on: fixture.connection))
    }

    /// Icons are turned off and on again on the computer while the tree shows.
    @Test func theTreeIsWatchedAnewAsTheServerOffersIconsOrStops() async throws {
        let fixture = try await open()
        let tree = fixture.connection.placeTree
        tree.resume()
        #expect(await eventually { tree.value != nil })
        #expect(ProjectIcons.offersChoice(of: "o", on: fixture.connection))
        #expect(!ProjectIcons.offersChoice(of: "g", on: fixture.connection), "Global's symbol is the server's own")

        fixture.connection.serverCapabilities?.placeIcons = nil
        tree.resume()
        #expect(await eventually { fixture.places.draws[Self.treePage] == nil })
        #expect(ProjectIcons.icon(of: "o", on: fixture.connection) == nil)
        #expect(!ProjectIcons.offersChoice(of: "o", on: fixture.connection))
        #expect(tree.value != nil, "the rows stay meanwhile")

        fixture.connection.serverCapabilities?.placeIcons = .init(version: 1)
        tree.resume()
        #expect(await eventually { fixture.places.draws[Self.treePage] == ["icon"] })

        // A new route has not read the capabilities yet: what shows stays.
        fixture.connection.serverCapabilities = nil
        #expect(ProjectIcons.icon(of: "o", on: fixture.connection) == .emoji("🌱"))
    }

    /// A tree the server refused is asked for again when what the app draws of it changes.
    @Test func aRefusedTreeHealsAsTheServerOffersIcons() async throws {
        let fixture = try await open(icons: false)
        let tree = fixture.connection.placeTree
        tree.resume()
        #expect(await eventually { tree.value != nil })
        fixture.places.refuse(ServerPlaces.treeEntry, ServerPlaces.treePage, "Reloading")
        #expect(await eventually { tree.end == .refused("Reloading") })
        fixture.connection.serverCapabilities?.placeIcons = .init(version: 1)
        tree.resume()
        #expect(await eventually { fixture.places.draws[Self.treePage] == ["icon"] && tree.end == nil })
    }

    // MARK: How a row draws it

    @Test func aRowDrawsTheSymbolToTintTheEmojiAsItIsAndElseTheFolder() async throws {
        let folder = UIImage.icon(.entityWorkspace)
        func drawn(_ icon: IconChoice?, symbol: String? = nil, assets: IconAssetCache? = nil) -> UIImage {
            ServerPlaceRows.image(icon, symbol: symbol, assets: assets)
        }
        #expect(drawn(.symbol("leaf"), symbol: "folder") == UIImage(systemName: "leaf"))
        #expect(drawn(nil, symbol: "globe") == UIImage(systemName: "globe"))
        for icon in [nil, .defaultValue, .symbol("no.such.symbol"), .image(assetId: Self.assetId)] as [IconChoice?] {
            #expect(drawn(icon) == folder, "\(String(describing: icon))")
        }
        let emoji = drawn(.emoji("🌱"))
        #expect(emoji.renderingMode == .alwaysOriginal && !emoji.isSymbolImage)
        #expect(emoji.size.height <= UIFont.scaled(.subheadline).lineHeight, "no row grows")

        // The folder until the picture is here, then the picture.
        let png = try #require(UIGraphicsImageRenderer(size: CGSize(width: 40, height: 90)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 90))
        }.pngData())
        let assets = IconAssetCache(fetch: { _ in png })
        #expect(drawn(.image(assetId: Self.assetId), assets: assets) == folder)
        #expect(await eventually { !drawn(.image(assetId: Self.assetId), assets: assets).isSymbolImage })
        let picture = drawn(.image(assetId: Self.assetId), assets: assets)
        #expect(picture.size == emoji.size, "as large as an emoji, whatever its shape")
    }

    /// Names in All Sessions start at one edge, and VoiceOver says the name alone.
    @Test func aSessionRowKeepsItsNameWhereTheFolderHadIt() {
        func name(_ icon: IconChoice?) -> (x: CGFloat, height: CGFloat, spoken: String?) {
            let view = SessionRowWorkspaceView()
            view.apply("Orchard", isProject: true, icon: icon, assets: nil, color: .label)
            view.frame.size = view.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
            view.layoutIfNeeded()
            let label = view.arrangedSubviews.last
            return (label?.frame.minX ?? 0, view.frame.height, view.accessibilityLabel)
        }
        let folder = name(nil)
        for icon in [.emoji("🌱"), .symbol("leaf"), .symbol("chevron.left.forwardslash.chevron.right"), .symbol("no.such.symbol")] as [IconChoice] {
            let drawn = name(icon)
            #expect(abs(drawn.x - folder.x) < 0.5, "\(icon)")
            #expect(abs(drawn.height - folder.height) < 1, "\(icon)")
            #expect(drawn.spoken == "Project Orchard")
        }
    }

    // MARK: Choosing

    private struct Sent: Equatable {
        let method: String
        let path: String
        let type: String?
        let body: String
    }

    nonisolated private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[0..<count]) }
        return body
    }

    @Test func choosingAsksTheServerInOneRequestEach() async throws {
        let fixture = try await open()
        let icons = ProjectIcons()
        icons.follow([fixture.connection])
        #expect(await eventually { ProjectIcons.icon(of: "o", on: fixture.connection) != nil })
        nonisolated(unsafe) var sent: [Sent] = []
        let assetId = Self.assetId
        let scope = TestURLProtocol.routeScope { request in
            let type = request.value(forHTTPHeaderField: "Content-Type")
            let body = Self.body(of: request)
            sent.append(.init(
                method: request.httpMethod ?? "", path: request.url?.path ?? "", type: type,
                body: type == "image/png" ? "\(body.count) bytes" : String(decoding: body, as: UTF8.self)
            ))
            return try mockJSONResponse(status: 200, json: #"{"icon":{"kind":"image","assetId":"\#(assetId)"}}"#, for: request)
        }
        defer { scope.end() }

        let chosen = IconPickerViewController.Source.project("o", on: fixture.connection)
        #expect(chosen.savedValue == .emoji("🌱"))
        // A project without an icon has the folder chosen, and choosing the folder takes an icon away.
        #expect(IconPickerViewController.Source.project("h", on: fixture.connection).savedValue == .symbol("folder"))
        // One from a newer server draws as the folder and is not it: the folder can still be chosen.
        try fixture.places.set(
            ServerPlaces.treeEntry, ServerPlaces.treePage,
            #"{"places":[{"id":"o","title":"Orchard","icon":{"kind":"hologram"}}]}"#
        )
        #expect(await eventually { ProjectIcons.icon(of: "o", on: fixture.connection) == nil })
        #expect(IconPickerViewController.Source.project("o", on: fixture.connection).savedValue == .defaultValue)

        try await chosen.commit(.emoji("🌻"))
        try await chosen.commit(.symbol("folder"))
        let uploaded = try await chosen.uploadAsset(Data([1, 2, 3]), "image/png")
        #expect(uploaded == assetId)
        try await chosen.commit(.image(assetId: uploaded))
        #expect(sent == [
            .init(method: "PUT", path: "/workspaces/o/icon", type: "application/json", body: sent.first?.body ?? ""),
            .init(method: "DELETE", path: "/workspaces/o/icon", type: nil, body: ""),
            .init(method: "PUT", path: "/workspaces/o/icon", type: "image/png", body: "3 bytes"),
        ])
        let body = try JSONDecoder().decode(IconChoice.self, from: Data((sent.first?.body ?? "").utf8))
        #expect(body == .emoji("🌻"))
    }

    /// The server's reason, but for a bare 404: it says neither that the project is gone nor whose it is.
    @Test func aRefusalSaysWhy() async throws {
        let fixture = try await open()
        let scope = TestURLProtocol.routeScope { request in
            request.httpMethod == "DELETE"
                ? try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
                : try mockJSONResponse(status: 400, json: #"{"error":"This picture is too large."}"#, for: request)
        }
        defer { scope.end() }
        let source = IconPickerViewController.Source.project("o", on: fixture.connection)
        let tooLarge = await #expect(throws: APIError.self) { _ = try await source.uploadAsset(Data([1]), "image/png") }
        #expect(tooLarge?.localizedDescription == "This picture is too large.")
        let refused = await #expect(throws: APIError.self) { try await source.commit(.symbol("folder")) }
        #expect(refused?.localizedDescription == "This project isn’t there any more, or you may not change it.")
    }

    /// A project at the top has no way up, so its name's menu has only its icon and its lock.
    @Test func aProjectsPageOffersItsIconWhereTheServerKeepsThem() async throws {
        let fixture = try await open()
        for id in ["o", "h", "g"] {
            try fixture.places.set(ServerPlaces.placeEntry, id, #"{"title":"P","sections":[]}"#)
        }
        let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        defer { hideTestWindow(window) }
        func titles(_ menu: UIMenu?) -> [String] {
            menu?.children.flatMap { ($0 as? UIMenu).map { titles($0) } ?? [$0.title] } ?? []
        }
        // The tree is there before the first page, so a page without a menu has none for good.
        let icons = ProjectIcons()
        icons.follow([fixture.connection])
        #expect(await eventually { fixture.connection.heldPlaceTree?.value != nil })
        func offered(_ id: String) async -> [String] {
            let screen = ServerPlaceViewController(target: .init(serverId: Self.serverId, placeId: id), root: fixture.root)
            window.rootViewController = UINavigationController(rootViewController: screen)
            window.makeKeyAndVisible()
            #expect(await eventually { screen.navigationItem.title == "P" }, "\(id) is drawn")
            return titles((screen.navigationItem.titleView as? UIButton)?.menu)
        }
        #expect(await offered("o") == ["Icon…", "Lock"])
        #expect(await offered("h") == ["Orchard", "Icon…", "Lock"])
        #expect(await offered("g") == ["Lock"])
        #expect(fixture.places.draws["\(ServerPlaces.placeEntry)/h"] == ["icon"])

        fixture.connection.serverCapabilities?.placeIcons = nil
        #expect(await offered("o") == ["Lock"])
        #expect(await offered("h") == ["Orchard", "Lock"])
        #expect(fixture.places.draws["\(ServerPlaces.placeEntry)/h"] == nil)
    }
}
