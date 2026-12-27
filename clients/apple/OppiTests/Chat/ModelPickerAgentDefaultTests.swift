import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// The model picker reads an Agent's default model through the connection's
/// current client, including one that arrives after the picker opened.
@Suite("Model picker agent default")
@MainActor
struct ModelPickerAgentDefaultTests {
    private nonisolated static let agentId = "planter"

    private nonisolated static func agent(defaultModel: String) -> StoredAgentDefinition {
        StoredAgentDefinition(
            id: agentId,
            name: "Planter",
            icon: .defaultValue,
            description: nil,
            status: .active,
            version: 1,
            definition: AgentDefinition(
                name: "Planter",
                sessionDefaults: AgentSessionDefaults(model: defaultModel)
            ),
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 1),
            archivedAt: nil
        )
    }

    /// A picker opened while the connection still has no client shows the
    /// server's catalog but no Agent default; when the client arrives it reads
    /// the Agent and marks its default model.
    @Test func theAgentsDefaultLoadsWhenTheClientArrivesAfterOpening() async throws {
        let asked = OSAllocatedUnfairLock<[String]>(initialState: [])
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard let path = request.url?.path else { return nil }
            switch path {
            case "/server/provider-quotas":
                return try mockJSONResponse(json: #"{"providers":[],"fetchedAt":0}"#, for: request)
            case "/agents/\(Self.agentId)":
                asked.withLock { $0.append(path) }
                let encoded = try JSONEncoder().encode(Self.agent(defaultModel: "lab/m"))
                let json = try #require(String(data: encoded, encoding: .utf8))
                return try mockJSONResponse(json: #"{"agent":\#(json)}"#, for: request)
            default:
                return nil
            }
        })
        defer { routes.end() }

        let chatState = ChatSessionState()
        chatState.cachedModels = [ModelInfo(id: "lab/m", name: "M", provider: "lab", contextWindow: 1000)]
        chatState.modelsCacheReady = true
        let client = OSAllocatedUnfairLock<APIClient?>(initialState: nil)
        let picker = ModelPickerViewController(
            currentModel: nil,
            chatState: chatState,
            apiClient: { client.withLock { $0 } },
            defaultAgentId: Self.agentId,
            onSelect: { _ in },
            onSetDefault: { _ in }
        )
        let window = makeSceneWindow()
        window.rootViewController = UINavigationController(rootViewController: picker)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }

        func star() -> UIButton? {
            func find(_ view: UIView) -> UIButton? {
                if let button = view as? UIButton, button.accessibilityIdentifier == "model.picker.star.lab/m" { return button }
                return view.subviews.lazy.compactMap(find).first
            }
            return find(picker.view)
        }
        var starButton: UIButton?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            picker.setNeedsUpdateProperties()
            picker.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            starButton = star()
            return starButton != nil
        }, "the model row never showed")
        #expect(starButton?.accessibilityLabel == "Set as default", "no client yet: \(starButton?.accessibilityLabel ?? "no star")")
        #expect(asked.withLock { $0.isEmpty }, "no client, no Agent read")
        // Give the picker's own opening work its turn while the client is still
        // missing, so nothing it started can be what loads the Agent later.
        let stayedUnread = await waitForMainActorConditionToStayTrue(for: .milliseconds(250), poll: .milliseconds(10)) {
            picker.setNeedsUpdateProperties()
            picker.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return star()?.accessibilityLabel == "Set as default"
        }
        #expect(stayedUnread, "no client: the Agent's default stays unread")

        client.withLock { $0 = makeTestURLProtocolClient(host: "model-picker.test") }
        picker.setNeedsUpdateProperties()
        let loaded = await waitForMainActorCondition(timeout: .seconds(5)) {
            picker.setNeedsUpdateProperties()
            picker.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return star()?.accessibilityLabel == "Default model"
        }
        #expect(loaded, "the Agent's default loads once the client arrives: star says \(star()?.accessibilityLabel ?? "nil")")
        #expect(asked.withLock { $0 == ["/agents/\(Self.agentId)"] })
        _ = await routes.settle()
    }
}
