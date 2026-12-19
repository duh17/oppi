import Foundation
import Testing
import UIKit
@testable import Oppi

/// Providers' layout: which rows go under Connected, under the host's own machine, and into Add
/// Provider; how Add Provider groups and searches; and the folds the page keeps on this device.
@Suite("Providers page layout")
@MainActor
struct ProvidersPageLayoutTests {
    private func status(
        _ id: String,
        name: String? = nil,
        authenticated: Bool,
        destination: ModelDestination.Kind = .cloud,
        suggested: Bool? = nil
    ) -> ProviderAuthProviderStatus {
        ProviderAuthProviderStatus(
            id: id, name: name ?? id, supportsApiKey: true, oauth: nil, authenticated: authenticated,
            credentialType: nil, expiresAt: nil, maskedKey: nil,
            destination: ModelDestination(kind: destination, name: name ?? id),
            suggested: suggested
        )
    }

    private func endpoint(_ id: String, destination: ModelDestination.Kind) -> ModelEndpoint {
        ModelEndpoint(
            id: id, name: id, api: .openAICompletions, baseUrl: "http://127.0.0.1:8000/v1",
            models: [ModelEndpointModel(id: "m")], hasApiKey: false,
            destination: ModelDestination(kind: destination, name: id)
        )
    }

    private let local = ProviderLocalSection(
        title: "On this Mac",
        services: [ProviderLocalService(
            id: "http://127.0.0.1:7936", name: "Yuwp", state: "ready",
            serves: ["Dictation"], detail: nil, capabilities: nil
        )]
    )

    @Test("loopback providers and endpoints go under the host's machine only when the host names it; a custom endpoint is one row")
    func providerGroupsSplitConnectedLocalAndAddable() {
        let statuses = [
            status("openrouter", name: "OpenRouter", authenticated: true),
            status("anthropic", name: "Anthropic", authenticated: true),
            status("omlx", name: "oMLX", authenticated: true, destination: .host),
            status("studio", authenticated: true, destination: .host),
            status("lan", authenticated: true, destination: .network),
            status("groq", name: "Groq", authenticated: false),
            status("deepseek", name: "DeepSeek", authenticated: false),
        ]
        let endpoints = [endpoint("studio", destination: .host), endpoint("lan", destination: .network)]

        let withLocal = ModelProvidersViewController.providerGroups(statuses: statuses, customEndpoints: endpoints, local: local)
        #expect(withLocal.connected == [.provider("anthropic"), .provider("openrouter"), .customEndpoint("lan")])
        #expect(withLocal.local == [.provider("omlx"), .customEndpoint("studio"), .localService("http://127.0.0.1:7936")])
        #expect(withLocal.addable == ["deepseek", "groq"])

        // An older host (or This iPhone) sends no `local`: everything connected stays under Connected.
        let older = ModelProvidersViewController.providerGroups(statuses: statuses, customEndpoints: [], local: nil)
        #expect(older.connected == [
            .provider("anthropic"), .provider("lan"), .provider("omlx"), .provider("openrouter"), .provider("studio"),
        ])
        #expect(older.local.isEmpty)
    }

    @Test("Add Provider lists the host's suggestions first, then the rest, and searches names, ids and the custom endpoint")
    func addProviderGroupsAndSearch() {
        let providers = [
            status("openai", name: "OpenAI", authenticated: false, suggested: true),
            status("amazon-bedrock", name: "Amazon Bedrock", authenticated: false),
            status("google", name: "Google", authenticated: false, suggested: true),
            status("groq", name: "Groq", authenticated: false),
        ]
        let all = ModelProviderAddViewController.groups(providers: providers, offersCustomEndpoint: true, query: "")
        #expect(all.suggested == ["google", "openai"])
        #expect(all.customEndpoint)
        #expect(all.all == ["amazon-bedrock", "groq"])

        let searched = ModelProviderAddViewController.groups(providers: providers, offersCustomEndpoint: true, query: "g")
        #expect(searched.suggested == ["google"])
        #expect(!searched.customEndpoint)
        #expect(searched.all == ["groq"])

        let byId = ModelProviderAddViewController.groups(providers: providers, offersCustomEndpoint: true, query: "bedrock")
        #expect(byId.all == ["amazon-bedrock"])
        #expect(ModelProviderAddViewController.groups(providers: providers, offersCustomEndpoint: true, query: "endpoint").customEndpoint)
        #expect(!ModelProviderAddViewController.groups(providers: providers, offersCustomEndpoint: false, query: "").customEndpoint)
    }

    @Test("a local service's line says how it is, then what it serves")
    func localServiceStatusLine() {
        func service(_ state: String, serves: [String]) -> ProviderLocalService {
            ProviderLocalService(id: "x", name: "Yuwp", state: state, serves: serves, detail: nil, capabilities: nil)
        }
        #expect(ModelProvidersViewController.localServiceStatus(service("ready", serves: ["Dictation", "Live Voice"]))
            == "Running · Dictation, Live Voice")
        #expect(ModelProvidersViewController.localServiceStatus(service("unreachable", serves: [])) == "Not reachable")
        // A state a newer host adds shows as sent.
        #expect(ModelProvidersViewController.localServiceStatus(service("warming", serves: ["Read aloud"])) == "warming · Read aloud")
    }

    @Test("a fold is kept per page and section on this device, expanded until folded")
    func foldMemoryPersistsPerPage() throws {
        let suite = "oppi.tests.listFolds.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let providers = ListFoldMemory(page: "providers", defaults: defaults)
        #expect(!providers.isFolded("connected"))
        providers.setFolded(true, for: "connected")
        providers.setFolded(true, for: "local")
        providers.setFolded(false, for: "local")

        let reopened = ListFoldMemory(page: "providers", defaults: defaults)
        #expect(reopened.isFolded("connected"))
        #expect(!reopened.isFolded("local"))
        #expect(!ListFoldMemory(page: "models", defaults: defaults).isFolded("connected"))
    }

    @Test("with Provider Sign-In off, Connected stays and its endpoints are read-only; there is no Add Provider, and one line says why")
    func signInOffKeepsConnectedReadOnly() async throws {
        let serverId = "providers-sign-in-off"
        let lan = ModelEndpoint(
            id: "lan", name: "LAN Box", api: .openAICompletions, baseUrl: "https://lan.example.ts.net/v1",
            models: [ModelEndpointModel(id: "m")], hasApiKey: true,
            destination: ModelDestination(kind: .network, name: "lan.example.ts.net")
        )
        let statusBody = try JSONEncoder().encode(ProviderAuthStatusResponse(providers: [
            status("anthropic", name: "Anthropic", authenticated: true),
            status("lan", name: "LAN Box", authenticated: true, destination: .network),
            status("groq", name: "Groq", authenticated: false),
        ]))
        let endpoints = try JSONEncoder().encode(ModelEndpointsListResponse(endpoints: [lan]))
        let scope = TestURLProtocol.routeScope(mockPageRoutes { request in
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            switch request.url?.path {
            case let path? where path.hasSuffix("/provider-auth/status"): return (statusBody, ok)
            case let path? where path.hasSuffix("/model-endpoints"): return (endpoints, ok)
            case let path? where path.hasSuffix("/server/provider-quotas"): return (Data(#"{"providers":[],"fetchedAt":0}"#.utf8), ok)
            default: return nil
            }
        })
        defer { scope.end() }
        let root = try await makeTestAppRoot(
            readyServerId: serverId,
            apiClient: makeTestURLProtocolClient(host: "ready-server.test"),
            serverInfo: makeTestServerInfo(credentialVault: false)
        )
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.setSplitStreamCapabilitiesForTesting(features: [ServerFeature.providerAuth.rawValue: false])
        connection.serverCapabilities?.customEndpoints = .init(version: 1, apis: ["openai-completions"])

        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: page)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.items(in: .connected) == [.provider("anthropic"), .customEndpoint("lan")]
        })
        let order = page.sections().map(\.id)
        #expect(order.firstIndex(of: .signInOff) == order.firstIndex(of: .connected).map { $0 + 1 },
                "the sign-in-off line sits right under Connected: \(order)")
        #expect(!page.shownItems.contains(.addProvider))
        #expect(!page.shownItems.contains(.onboarding))

        page.view.layoutIfNeeded()
        let endpointRow = try #require(page.indexPath(for: .customEndpoint("lan")).flatMap(page.collectionView.cellForItem(at:)) as? SidebarListCell)
        #expect(endpointRow.trailingControls.isEmpty, "no manage menu: the server refuses key changes")
        #expect(endpointRow.element.isHidden, "the row does not open the endpoint editor")
        #expect(Self.view(withIdentifier: "server.modelProviders.lan.manage", in: page.view) == nil)
        #expect(Self.view(withIdentifier: "server.modelProviders.anthropic.manage", in: page.view) == nil)
    }

    private static func view(withIdentifier identifier: String, in root: UIView) -> UIView? {
        if root.accessibilityIdentifier == identifier, !root.isHidden { return root }
        for subview in root.subviews {
            if let match = view(withIdentifier: identifier, in: subview) { return match }
        }
        return nil
    }

    @Test("a voice service on the host leaves the first step in place; a connected provider ends it")
    func onboardingIgnoresVoiceServices() async throws {
        let serverId = "providers-voice-only"
        let statusBody = try JSONEncoder().encode(ProviderAuthStatusResponse(
            providers: [status("groq", name: "Groq", authenticated: false)],
            local: local
        ))
        let scope = TestURLProtocol.routeScope(mockPageRoutes { request in
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            switch request.url?.path {
            case let path? where path.hasSuffix("/provider-auth/status"):
                return (statusBody, ok)
            case let path? where path.hasSuffix("/server/provider-quotas"):
                return (Data(#"{"providers":[],"fetchedAt":0}"#.utf8), ok)
            default: return nil
            }
        })
        defer { scope.end() }
        let root = try await makeTestAppRoot(
            readyServerId: serverId,
            apiClient: makeTestURLProtocolClient(host: "ready-server.test"),
            serverInfo: makeTestServerInfo(credentialVault: false)
        )
        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId), root: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: page)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.localService("http://127.0.0.1:7936"))
        })
        #expect(page.items(in: .connected) == [.onboarding])
        #expect(page.sections().map(\.id).filter { $0 != .state } == [.connected, .addProvider, .local])
    }

    @Test("folding Connected hides its rows and footer, and the page opens folded next time")
    func foldingConnectedPersists() async throws {
        let suite = "oppi.tests.listFolds.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let serverId = "providers-fold-server"
        let body = try JSONEncoder().encode(ProviderAuthStatusResponse(
            providers: [status("anthropic", name: "Anthropic", authenticated: true)],
            local: local
        ))
        let scope = TestURLProtocol.routeScope(mockPageRoutes { request in
            switch request.url?.path {
            case let path? where path.hasSuffix("/provider-auth/status"):
                return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            case let path? where path.hasSuffix("/server/provider-quotas"):
                return (Data(#"{"providers":[],"fetchedAt":0}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            default:
                return nil
            }
        })
        defer { scope.end() }
        let root = try await makeTestAppRoot(
            readyServerId: serverId,
            apiClient: makeTestURLProtocolClient(host: "ready-server.test"),
            serverInfo: makeTestServerInfo(credentialVault: false)
        )

        func open() throws -> (ModelProvidersViewController, UIWindow) {
            let page = ModelProvidersViewController(
                target: ModelProvidersNavTarget(serverId: serverId),
                root: root,
                folds: ListFoldMemory(page: "providers", defaults: defaults)
            )
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            window.rootViewController = UINavigationController(rootViewController: page)
            window.makeKeyAndVisible()
            return (page, window)
        }

        let (page, window) = try open()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems.contains(.provider("anthropic")) && page.shownItems.contains(.localService("http://127.0.0.1:7936"))
        })
        let connected = try #require(page.sections().first { $0.id == .connected })
        #expect(page.sections().first { $0.id == .local }?.header == "On this Mac")
        let fold = try #require(connected.fold)
        #expect(!fold.isFolded)
        #expect(fold.identifier == "server.modelProviders.section.connected")

        fold.toggle()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            !page.shownItems.contains(.provider("anthropic"))
        })
        let folded = try #require(page.sections().first { $0.id == .connected })
        #expect(folded.items.isEmpty && folded.footer == nil && folded.fold?.isFolded == true)
        #expect(page.shownItems.contains(.localService("http://127.0.0.1:7936")), "another section stays open")
        hideTestWindow(window)
        window.rootViewController = nil

        let (again, secondWindow) = try open()
        defer {
            hideTestWindow(secondWindow)
            secondWindow.rootViewController = nil
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            again.shownItems.contains(.localService("http://127.0.0.1:7936"))
        })
        #expect(again.sections().first { $0.id == .connected }?.fold?.isFolded == true)
        #expect(!again.shownItems.contains(.provider("anthropic")))
    }
}
