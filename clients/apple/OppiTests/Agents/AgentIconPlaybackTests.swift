import Foundation
import Testing
import UIKit
@testable import Oppi

/// An Agent's icon at the top of its page opens the icon picker.
///
/// The fixture answers one URL protocol, so the suite's tests run one at a time.
@MainActor
@Suite("An Agent's icon", .serialized)
struct AgentIconPlaybackTests {
    private static let agentId = "nanny"

    @Test func tappingTheCircleOpensTheIconPicker() async throws {
        let (screen, window) = try await Self.showDetail()
        defer { hideTestWindow(window) }

        _ = try #require(await Self.waitForHero(in: window))
        let icons = Self.buttons(in: screen.view).filter { $0.accessibilityLabel == "Icon" }
        #expect(icons.count == 1, "the icon is in one place: the circle, not a Definition row")
        let hero = try #require(icons.first)

        hero.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            let presented = screen.presentedViewController ?? screen.navigationController?.presentedViewController
            return (presented as? UINavigationController)?.topViewController is IconPickerViewController
                || presented is IconPickerViewController
        }, "the circle opens the Agent icon picker")
    }

    // MARK: - Fixture

    private static func appRoot() async throws -> AppRootEnvironment {
        let client = AgentIconFixtureURLProtocol.makeClient()
        return try await makeTestAppRoot(readyServerId: "agent-icon-tests", apiClient: client)
    }

    private static func showDetail() async throws -> (AgentDetailViewController, UIWindow) {
        let root = try await appRoot()
        let screen = AgentDetailViewController(root: root, agentId: agentId) { _ in }
        return (screen, try show(screen))
    }

    private static func show(_ controller: UIViewController) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: controller)
        window.makeKeyAndVisible()
        return window
    }

    // MARK: - Reading the screen

    private static func hero(in window: UIWindow) -> IconChoiceUIView? {
        views(in: window).first { $0.accessibilityIdentifier == "agents.detail.iconImage" }
    }

    private static func waitForHero(in window: UIWindow) async -> IconChoiceUIView? {
        var found: IconChoiceUIView?
        _ = await waitForMainActorCondition(timeout: .seconds(5)) {
            found = hero(in: window)
            return found != nil
        }
        return found
    }

    private static func views(in root: UIView) -> [IconChoiceUIView] {
        var found = (root as? IconChoiceUIView).map { [$0] } ?? []
        for subview in root.subviews { found += views(in: subview) }
        return found
    }

    private static func buttons(in root: UIView) -> [UIButton] {
        var found = (root as? UIButton).map { [$0] } ?? []
        for subview in root.subviews { found += buttons(in: subview) }
        return found
    }
}

/// Answers the saved Agent, its animated icon asset, and the Agents list; every
/// other request is a 404, so the page's resource catalogs stay empty.
private final class AgentIconFixtureURLProtocol: URLProtocol, @unchecked Sendable {
    static let host = "agent-icon.test"
    private static let agentId = "nanny"
    /// An id `IconChoice` accepts (`ia_` and 43 URL-safe characters); any other
    /// string decodes as the default icon.
    private static let assetId = "ia_" + String(repeating: "a", count: 43)

    static func makeClient() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AgentIconFixtureURLProtocol.self]
        return APIClient(
            baseURL: URL(string: "https://\(host)") ?? URL(fileURLWithPath: "/"),
            token: "test-token",
            configuration: config
        )
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == host
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let path = request.url?.path ?? ""
        if path == "/agents/\(Self.agentId)" {
            respond(with: Self.json(["agent": Self.agent]))
        } else if path == "/agents" {
            respond(with: Self.json(["agents": [Self.summary]]))
        } else if path == "/icon-assets/\(Self.assetId)" {
            respond(with: (try? Self.iconData()) ?? Data())
        } else {
            respond(status: 404, with: Data(#"{"error":"not found"}"#.utf8))
        }
    }

    override func stopLoading() {}

    private func respond(status: Int = 200, with body: Data) {
        guard let url = request.url, let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func json(_ value: some Encodable) -> Data {
        (try? JSONEncoder().encode(value)) ?? Data()
    }

    private static let agent = StoredAgentDefinition(
        id: agentId,
        name: "Nanny",
        icon: .image(assetId: assetId),
        description: "Chores and life admin.",
        status: .active,
        version: 3,
        definition: AgentDefinition(
            name: "Nanny",
            icon: .image(assetId: assetId),
            instructions: AgentInstructions(text: "You are Nanny.")
        ),
        createdAt: Date(timeIntervalSince1970: 1),
        updatedAt: Date(timeIntervalSince1970: 2),
        archivedAt: nil
    )

    private static let summary = AgentDefinitionSummary(
        id: agent.id,
        name: agent.name,
        icon: agent.icon,
        description: agent.description,
        status: agent.status,
        version: agent.version,
        createdAt: agent.createdAt,
        updatedAt: agent.updatedAt,
        archivedAt: nil
    )

    /// The Agent's icon asset bytes.
    static func iconData() throws -> Data {
        IconWebPFixtures.threeColour
    }
}
