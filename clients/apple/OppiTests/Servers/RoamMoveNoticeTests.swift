import Testing
import UIKit
@testable import Oppi

/// "Oppi is moving to Pi Roam": a card in All Sessions on a server without places, once per server, and
/// the same words for good in About This Server.
@MainActor
@Suite("Move to Pi Roam", .serialized)
struct RoamMoveNoticeTests {
    private static let card = "workspace.roamMove.notice"

    private static func info(places: Bool) throws -> ServerInfo {
        guard places else { return makeTestServerInfo() }
        var object = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(makeTestServerInfo())) as? [String: Any]
        )
        var capabilities = try #require(object["capabilities"] as? [String: Any])
        capabilities["places"] = ["version": 2]
        object["capabilities"] = capabilities
        return try JSONDecoder().decode(ServerInfo.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func withSessionList(
        serverId: String,
        places: Bool = false,
        _ body: (SessionInboxViewController, ServerConnection) async throws -> Void
    ) async throws {
        // The list's own reads answer as an unreachable server; the card reads only the capabilities.
        let routes = TestURLProtocol.routeScope(mockPageRoutes { _ in throw URLError(.cannotConnectToHost) })
        defer { routes.end() }
        let root = try await makeTestAppRoot(
            readyServerId: serverId,
            apiClient: makeTestURLProtocolClient(host: "roam-move.test"),
            serverInfo: Self.info(places: places)
        )
        let connection = try #require(root.coordinator.connection(for: serverId))
        let list = SessionInboxViewController(root: root)
        let window = makeSceneWindow()
        defer { hideTestWindow(window) }
        window.rootViewController = UINavigationController(rootViewController: list)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        try await body(list, connection)
    }

    private static func views(in view: UIView) -> [UIView] {
        view.isHidden ? [] : [view] + view.subviews.flatMap(views)
    }

    private static func view(_ id: String, in list: UIViewController) -> UIView? {
        list.view.layoutIfNeeded()
        return views(in: list.view).first { $0.accessibilityIdentifier == id }
    }

    private static func shows(_ list: UIViewController) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(5)) { view(card, in: list) != nil }
    }

    private static func staysAway(_ list: UIViewController) async -> Bool {
        let drew = await waitForMainActorCondition(timeout: .seconds(5)) {
            (view("workspace.sessionList", in: list) as? UICollectionView)?.visibleCells.isEmpty == false
                && view(card, in: list) == nil
        }
        guard drew else { return false }
        return await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { view(card, in: list) == nil }
    }

    @Test("The card stays away once closed, and comes for another server")
    func onceForEachServer() async throws {
        let first = "sha256:move-\(UUID().uuidString)", second = "sha256:move-\(UUID().uuidString)"
        defer { for id in [first, second] { RoamMoveNotice.device.forget(serverId: id) } }
        try await withSessionList(serverId: first) { list, connection in
            #expect(await Self.shows(list))
            // Connecting anew, the server says nothing for a moment.
            connection.serverCapabilities = nil
            #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { Self.view(Self.card, in: list) != nil })
            let close = try #require(Self.view("workspace.roamMove.close", in: list) as? UIButton)
            close.sendActions(for: .touchUpInside)
            #expect(await Self.staysAway(list))
        }
        #expect(RoamMoveNotice(defaults: .standard).isClosed(serverId: first), "kept for the next launch")
        try await withSessionList(serverId: first) { list, _ in #expect(await Self.staysAway(list)) }
        try await withSessionList(serverId: second) { list, _ in #expect(await Self.shows(list)) }
    }

    @Test("Set Up Pi Roam opens the page with the sentence")
    func opensTheSetUp() async throws {
        try await withSessionList(serverId: "sha256:move-\(UUID().uuidString)") { list, _ in
            #expect(await Self.shows(list))
            let open = try #require(Self.view("workspace.roamMove.open", in: list) as? UIButton)
            open.sendActions(for: .touchUpInside)
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                var shown = list.view.window?.rootViewController?.presentedViewController
                if let stack = shown as? UINavigationController { shown = stack.topViewController }
                return shown.map { Self.view("onboarding.whatIsPiRoam", in: $0) != nil } == true
            })
        }
    }

    @Test("A Pi Roam never shows it")
    func neverOnAPiRoam() async throws {
        try await withSessionList(serverId: "sha256:move-\(UUID().uuidString)", places: true) { list, _ in
            #expect(await Self.staysAway(list))
        }
    }

    @Test("About This Server keeps the words, on an Oppi server only", arguments: [true, false])
    func aboutKeepsTheWords(places: Bool) async throws {
        let answer = try JSONEncoder().encode(Self.info(places: places))
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.url?.path == "/server/info" else { throw URLError(.cannotConnectToHost) }
            return try mockBinaryResponse(contentType: "application/json", body: answer, for: request)
        })
        defer { routes.end() }
        let id = "sha256:move-\(UUID().uuidString)"
        let root = try await makeTestAppRoot(
            readyServerId: id, apiClient: makeTestURLProtocolClient(host: "roam-move.test"), serverInfo: Self.info(places: places)
        )
        RoamMoveNotice.device.close(serverId: id)
        defer { RoamMoveNotice.device.forget(serverId: id) }
        let model = ServerSettingsModel(coordinator: root.coordinator, serverId: id)
        await model.load()
        try #require(model.info != nil)
        let about = ServerAboutViewController(
            model: model, server: try #require(root.coordinator.serverStore.server(for: id)), root: root
        )
        #expect(about.sections().contains { $0.id == .roamMove } == !places)
    }
}
