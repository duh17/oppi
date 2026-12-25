import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// Saved Agents on a server where the app shows and starts them but changes none (`capabilities.readOnlyAgents`).
@MainActor
@Suite("Agents the app only shows and starts", .serialized)
struct ReadOnlyAgentsTests {
    nonisolated private static let agents = #"""
    {"agents":[
      {"id":"gardener","name":"Gardener","icon":{"kind":"symbol","name":"leaf"},"description":"Takes one bed from seed to harvest.","sessionDefaults":{"model":"seedling/bean","thinkingLevel":"low"},"launchConstraints":{"allowedWorkspaceIds":["w1"]},"status":"active","version":1,"createdAt":0,"updatedAt":0},
      {"id":"picker","name":"Picker","description":"Picks.","launchConstraints":{"allowedWorkspaceIds":[]},"cant":"Can't start. Its file is no valid JSON.","status":"active","version":1,"createdAt":0,"updatedAt":0}
    ]}
    """#
    nonisolated private static func page(_ more: String) -> String {
        #"""
        {"agent":{"id":"gardener","name":"Gardener","description":"Takes one bed from seed to harvest.","status":"active","version":1,"createdAt":0,"updatedAt":0,\#(more)
         "definition":{"name":"Gardener","instructions":{"mode":"append","text":"You keep the beds."}},
         "facts":[{"title":"Works in","text":"Orchard"},{"title":"Can do","text":"Read files · Run commands","note":"These limits are rules, not walls."},{"title":"Can start","agents":[{"id":"picker","name":"Picker"}]},{"title":"Model","text":"Bean · Low thinking"}],
         "file":{"path":"/agents/gardener.json","note":"To change this agent, edit this file."}}}
        """#
    }

    @MainActor
    private struct Fixture {
        let root: AppRootEnvironment
        let serverId: String
        var connection: ServerConnection { root.coordinator.activeConnection }
    }

    private func fixture() async throws -> Fixture {
        let serverId = "sha256:read-only-agents-\(UUID().uuidString)"
        let root = try await makeTestAppRoot(
            readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "read-only-agents.test")
        )
        let connection = root.coordinator.activeConnection
        connection.serverCapabilities?.places = .init(version: 2)
        connection.serverCapabilities?.readOnlyAgents = .init(version: 1)
        return Fixture(root: root, serverId: serverId)
    }

    private func routes(_ answer: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)?) -> TestURLProtocol.RouteScope {
        TestURLProtocol.routeScope(mockPageRoutes { request in
            if let given = try answer(request) { return given }
            if request.url?.path == "/agents" { return try mockJSONResponse(json: Self.agents, for: request) }
            return nil
        })
    }

    private func show(_ screen: UIViewController) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1800)
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        return window
    }

    private func hide(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    private func views(in view: UIView) -> [UIView] {
        view.isHidden ? [] : [view] + view.subviews.flatMap(views)
    }

    private func button(_ identifier: String, in screen: UIViewController) -> UIButton? {
        screen.view.layoutIfNeeded()
        return views(in: screen.view).lazy.compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == identifier }
    }

    private func texts(in screen: UIViewController) -> [String] {
        views(in: screen.view).compactMap { ($0 as? UILabel)?.text ?? ($0 as? UITextView)?.text }
    }

    nonisolated private static func bodyData(_ request: URLRequest) -> Data {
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

    // MARK: - Capability

    @Test("The capability offers Agents where an older app is told there are none, and changes nothing elsewhere")
    func theCapabilityDecides() throws {
        func capabilities(_ json: String) throws -> ServerInfo.Capabilities {
            try JSONDecoder().decode(ServerInfo.Capabilities.self, from: Data(json.utf8))
        }
        let surfaces = #""surfaces":{"version":1,"agents":false,"extensions":false,"pairingApprovals":true,"git":false,"serverSettings":false}"#
        let connection = ServerConnection()
        func sidebar() -> [NavigationPlace] {
            WorkspaceSidebarPlaces.items(
                plugins: [], places: [], layout: .defaultValue, offersAgents: connection.offersAgents, offersExtensions: connection.offersExtensions
            ) { connection.offers($0) }.map(\.place)
        }
        connection.serverCapabilities = try capabilities("{\(surfaces)}")
        #expect(!connection.offersAgents)
        #expect(!sidebar().contains(.utility(.agents)))
        connection.serverCapabilities = try capabilities(#"{"readOnlyAgents":{"version":1},\#(surfaces)}"#)
        #expect(connection.offersAgents && !connection.changesAgents)
        #expect(sidebar().starts(with: [.allSessions, .utility(.agents), .utility(.schedules)]))
        connection.serverCapabilities = try capabilities("{}")
        #expect(connection.offersAgents && connection.changesAgents)
        connection.serverCapabilities = nil
        #expect(connection.changesAgents)
    }

    // MARK: - Screens

    @Test("The list has the Agents alone, with why one can't start, and neither Pi nor a bar to describe a new one")
    func theList() async throws {
        let routes = routes { _ in nil }
        defer { routes.end() }
        let fixture = try await fixture()
        let screen = AgentListViewController(root: fixture.root)
        let window = try show(screen)
        defer { hide(window) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { button("agents.row.gardener", in: screen) != nil })
        #expect(button("agents.row.pi", in: screen) == nil)
        #expect(screen.children.allSatisfy { $0.view.isHidden })
        #expect(button("agents.row.gardener", in: screen)?.accessibilityLabel == "Gardener")
        #expect(button("agents.row.picker", in: screen)?.accessibilityValue == "Can't start. Its file is no valid JSON.")
        #expect(!texts(in: screen).contains("v1"))
    }

    @Test("The app says it knows such Agents, and an empty list says what is wrong with their files")
    func anUnreadableFolder() async throws {
        let queries = OSAllocatedUnfairLock(initialState: [String?]())
        let problem = "roam.json isn't valid JSON. No agent is offered."
        let routes = routes { request in
            guard request.url?.path == "/agents" else { return nil }
            queries.withLock { $0.append(request.url?.query) }
            return try mockJSONResponse(json: #"{"agents":[],"problem":"\#(problem)"}"#, for: request)
        }
        defer { routes.end() }
        let fixture = try await fixture()
        let screen = AgentListViewController(root: fixture.root)
        let window = try show(screen)
        defer { hide(window) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            screen.view.layoutIfNeeded()
            return texts(in: screen).contains(problem)
        })
        #expect(queries.withLock { $0 }.allSatisfy { $0 == "draws=readOnlyAgents" })
    }

    @Test("An Agent's page says what the server says of it, folds its instructions, and starts a session with it")
    func thePage() async throws {
        let routes = routes { request in
            request.url?.path == "/agents/gardener" ? try mockJSONResponse(json: Self.page(""), for: request) : nil
        }
        defer { routes.end() }
        let fixture = try await fixture()
        let screen = AgentPages.page(root: fixture.root, agentId: "gardener") { _ in }
        let window = try show(screen)
        defer { hide(window) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { button("agents.page.start", in: screen) != nil })
        #expect(button("agents.page.start", in: screen)?.accessibilityLabel == "New Session with Gardener")
        let shown = texts(in: screen)
        for text in ["Orchard", "These limits are rules, not walls.", "Bean · Low thinking", "/agents/gardener.json"] {
            #expect(shown.contains(text), "\(text) in \(shown)")
        }
        #expect(button("agents.page.agent.picker", in: screen)?.accessibilityLabel == "Picker")
        #expect(screen.navigationItem.rightBarButtonItems?.isEmpty ?? true, "nothing to edit")

        #expect(!shown.contains("You keep the beds."))
        button("agents.page.instructions", in: screen)?.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            screen.view.layoutIfNeeded()
            return texts(in: screen).contains("You keep the beds.")
        })
    }

    @Test("The page of one that can't start says why, and offers no start")
    func thePageOfOneThatCantStart() async throws {
        let routes = routes { request in
            request.url?.path == "/agents/gardener"
                ? try mockJSONResponse(json: Self.page(#""cant":"Can't start. There is no project.","#), for: request) : nil
        }
        defer { routes.end() }
        let fixture = try await fixture()
        let screen = AgentPages.page(root: fixture.root, agentId: "gardener") { _ in }
        let window = try show(screen)
        defer { hide(window) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            screen.view.layoutIfNeeded()
            return texts(in: screen).contains { $0.contains("There is no project.") }
        })
        #expect(button("agents.page.start", in: screen) == nil)
    }

    // MARK: - Start

    @Test("A failed start keeps text and files and says why; Try Again sends the same key, and the chat gets both")
    func aFailedStartKeepsWhatWasTyped() async throws {
        let bodies = OSAllocatedUnfairLock(initialState: [Data]())
        let created = #"{"receipt":{"accepted":true},"session":{"id":"s1","workspaceId":"w1","name":"Gardener: Plan the beds","status":"ready","createdAt":1000,"lastActivity":1000,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0,"runtime":"oppi","engine":"durable","agentId":"gardener"}}"#
        let others = OSAllocatedUnfairLock(initialState: [String]())
        let routes = routes { request in
            guard let path = request.url?.path, request.httpMethod == "POST" else { return nil }
            guard path == "/agents/gardener/sessions" else {
                others.withLock { $0.append(path) }
                return try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
            }
            let count = bodies.withLock { all -> Int in
                all.append(Self.bodyData(request))
                return all.count
            }
            return count == 1
                ? try mockJSONResponse(status: 400, json: #"{"error":"Gardener runs on seedling/bean, which isn't offered there. Nothing was started."}"#, for: request)
                : try mockJSONResponse(json: created, for: request)
        }
        defer { routes.end() }
        let fixture = try await fixture()
        AISharingConsent.device.grant(try #require(AISharingConsent.Recipient.modelProvider("seedling")), serverId: fixture.serverId)
        defer { AISharingConsent.device.withdrawAll(serverId: fixture.serverId) }
        fixture.connection.chatState.cachedModels = [
            ModelInfo(id: "seedling/bean", name: "Bean", provider: "seedling", contextWindow: 200_000, isDefault: true),
        ]
        let model = QuickSessionModel(root: fixture.root)
        defer { model.tearDown() }
        model.selectedServerId = fixture.serverId
        model.selectedWorkspace = makeTestWorkspace()
        await model.loadAgentsForSelectedServer(requestedAgentId: "gardener")
        #expect(model.availableAgents.map(\.id) == ["gardener"], "one that can't start isn't offered")
        #expect(model.displayedModelId == "seedling/bean")
        model.text = "Plan the beds"
        let file = PendingAttachment.localFile(name: "beds.txt", data: Data("beans".utf8), mimeType: "text/plain")
        model.pendingAttachments = [file]

        model.handleSend()
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { model.error != nil && !model.isCreating })
        #expect(model.error?.contains("which isn't offered there") == true)
        #expect(model.offersTryAgain)
        #expect(model.text == "Plan the beds")
        #expect(model.pendingAttachments.map(\.id) == [file.id])
        #expect(fixture.root.navigation.pendingQuickSessionNav == nil)

        model.handleSend()
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { fixture.root.navigation.pendingQuickSessionNav != nil })
        let nav = try #require(fixture.root.navigation.pendingQuickSessionNav)
        #expect(nav.sessionId == "s1")
        #expect(nav.autoSendMessage == "Plan the beds")
        #expect(nav.autoSendAttachments?.map(\.id) == [file.id])
        #expect(!model.offersTryAgain)

        let sent = try bodies.withLock { $0 }.map { try #require(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        #expect(sent.count == 2)
        #expect(sent[0]["idempotencyKey"] as? String == sent[1]["idempotencyKey"] as? String)
        #expect(sent[0]["about"] as? String == "Plan the beds")
        #expect(sent[0]["sharing"] != nil)
        #expect(sent[0]["prompt"] == nil)
        #expect((sent[0]["target"] as? [String: Any])?["workspaceId"] as? String == "w1")
        #expect((sent[0]["overrides"] as? [String: Any])?.isEmpty == true, "the Agent's own model")
        #expect(others.withLock { $0 }.isEmpty, "the chat sends the rest")
    }
}
