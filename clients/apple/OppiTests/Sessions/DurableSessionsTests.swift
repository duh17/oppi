import Foundation
import os
import Testing
@testable import Oppi

/// A `/server/info` whose `capabilities` hold `sessionStream` and `extra`, as a server sends them.
private func serverInfo(capabilities extra: String) throws -> ServerInfo {
    let json = """
    {"name":"t","version":"0.50.0","uptime":1,"os":"darwin","arch":"arm64","hostname":"t",
     "nodeVersion":"v24","piVersion":"0.85.0","configVersion":1,"identity":null,
     "capabilities":{"sessionStream":{"version":1}\(extra)},
     "stats":{"workspaceCount":0,"activeSessionCount":0,"totalSessionCount":0,"skillCount":0,"modelCount":0}}
    """
    return try JSONDecoder().decode(ServerInfo.self, from: Data(json.utf8))
}

/// The `capabilities` members of each server generation, beside `sessionStream`.
private enum EngineCapability {
    static let durableDefault = #","sessionEngines":{"version":1,"default":"durable"}"#
    static let classicDefault = #","sessionEngines":{"version":1,"default":"classic"}"#
    /// A server from before `sessionEngines`, with Durable Sessions on. Off, it sends nothing.
    static let olderServerOn = #","durableSessions":{"version":1}"#
}

@Suite("Durable Sessions")
struct DurableSessionsTests {
    private func decide(
        offered: Bool,
        durableDefault: Bool = false,
        incognito: Bool = false,
        chose engine: SessionEngine? = nil,
        agent resolution: DurableSessions.AgentResolution = .resolved,
        agentRequires required: SessionEngine? = nil
    ) -> DurableSessions.LaunchDecision {
        DurableSessions.launchDecision(
            serverOffersDurable: offered,
            durableByDefault: durableDefault,
            incognito: incognito,
            chosenEngine: engine,
            agentResolution: resolution,
            agentRequiredEngine: required
        )
    }

    @Test func aDurableOnlyAgentLaunchesDurableWithAFixedPillWhateverWasChosen() {
        for chose in [nil, SessionEngine.classic, .durable] {
            let fixed = decide(offered: true, chose: chose, agentRequires: .durable)
            #expect(fixed.engine == .durable, "chose \(String(describing: chose))")
            #expect(fixed.showsPill)
            #expect(!fixed.canToggle)
            #expect(!fixed.blocksLaunch)
            #expect(fixed.fixedReason != nil)
        }
        // An unresolved Agent still holds the launch.
        #expect(decide(offered: true, agent: .pending, agentRequires: .durable).blocksLaunch)
    }

    @Test func newSessionsStartClassicWithASwitchUnlessDurableIsTheDefault() {
        let classic = decide(offered: true)
        #expect(classic.engine == .classic)
        #expect(classic.showsPill)
        #expect(classic.canToggle)
        #expect(classic.fixedReason == nil)

        let durable = decide(offered: true, durableDefault: true)
        #expect(durable.engine == .durable)
        #expect(durable.showsPill)
        #expect(durable.canToggle)
    }

    @Test func durableNeedsTheServerEvenWhenItIsTheDefault() {
        let classic = decide(offered: false, durableDefault: true, chose: .durable)
        #expect(classic.engine == .classic)
        #expect(!classic.showsPill)
        #expect(!classic.canToggle)
        #expect(classic.fixedReason == nil)
    }

    @Test func thePillChoiceOverridesTheDefaultForOneLaunchInEitherDirection() {
        let durable = decide(offered: true, chose: .durable)
        #expect(durable.engine == .durable)
        #expect(durable.canToggle)

        let classic = decide(offered: true, durableDefault: true, chose: .classic)
        #expect(classic.engine == .classic)
        #expect(classic.canToggle)
        #expect(classic.fixedReason == nil)
    }

    @Test func incognitoLaunchRunsClassicWithoutAnEnginePillEvenWhenDurableWasChosen() {
        for chose in [nil, SessionEngine.durable] {
            let incognito = decide(offered: true, durableDefault: true, incognito: true, chose: chose)
            #expect(incognito.engine == .classic)
            #expect(!incognito.showsPill)
            #expect(!incognito.canToggle)
        }
    }

    @Test func theRequestNamesAnEngineOnlyWhenThePillShowedTheChoice() {
        // The pill's engine, Classic included: a server with Durable Sessions on would start a
        // request that names none durable.
        #expect(decide(offered: true, durableDefault: true).requestedEngine == .durable)
        #expect(decide(offered: true, durableDefault: true, chose: .classic).requestedEngine == .classic)
        #expect(decide(offered: true, agentRequires: .durable).requestedEngine == .durable)
        // No pill, no engine: the server's default applies, which is classic for Incognito and
        // on a server with Durable Sessions off.
        #expect(decide(offered: true, durableDefault: true, incognito: true).requestedEngine == nil)
        #expect(decide(offered: false, durableDefault: true, chose: .durable).requestedEngine == nil)
    }

    @Test func aLaunchWhoseSavedAgentIsNotResolvedIsBlockedAndNeverDurable() {
        for resolution in [DurableSessions.AgentResolution.pending, .failed] {
            for chose in [nil, SessionEngine.durable] {
                let held = decide(offered: true, durableDefault: true, chose: chose, agent: resolution)
                #expect(held.blocksLaunch, "\(resolution), chose \(String(describing: chose))")
                #expect(held.engine == .classic)
                #expect(!held.canToggle)
                #expect(held.fixedReason == resolution.blockReason)
            }
        }
        #expect(!decide(offered: true, agent: .resolved).blocksLaunch)
        // Without durable there is nothing to protect, so the hold does not apply.
        #expect(!decide(offered: false, agent: .pending).blocksLaunch)
        #expect(!decide(offered: false, agent: .failed).blocksLaunch)
    }

    @Test func theServerOffersDurableWhileItsDurableSessionsIsOnInEitherShape() throws {
        func offersDurable(_ extra: String) throws -> Bool {
            try serverInfo(capabilities: extra).capabilities?.offersDurableSessions == true
        }
        #expect(try offersDurable(EngineCapability.durableDefault))
        #expect(try !offersDurable(EngineCapability.classicDefault))
        // An engine this build does not know is not durable, and still decodes.
        #expect(try !offersDurable(#","sessionEngines":{"version":1,"default":"next"}"#))
        #expect(try offersDurable(EngineCapability.olderServerOn))
        #expect(try !offersDurable(""))
        // A server that sends both is a current one: its default decides.
        #expect(try !offersDurable(EngineCapability.classicDefault + EngineCapability.olderServerOn))
    }

    /// A save of the server's Durable Sessions switch moves the offer at once, on a current
    /// server and on an older one, whichever way it started.
    @Test(arguments: [EngineCapability.durableDefault, EngineCapability.classicDefault, EngineCapability.olderServerOn, ""])
    func aSavedDurableSessionsSwitchMovesTheOfferOnEitherShape(extra: String) throws {
        var capabilities = try #require(serverInfo(capabilities: extra).capabilities)
        capabilities.noteDurableSessions(false)
        #expect(!capabilities.offersDurableSessions)
        capabilities.noteDurableSessions(true)
        #expect(capabilities.offersDurableSessions)
        capabilities.noteDurableSessions(false)
        #expect(!capabilities.offersDurableSessions)
    }
}

/// Quick Session's create request on each `/server/info` shape. A server from before
/// `sessionEngines` starts a create that names no engine classic, so wherever the pill shows,
/// its engine goes out by name; without the pill the request names none.
@MainActor
@Suite("Durable Sessions by server shape", .serialized)
struct DurableSessionsServerShapeTests {
    struct Shape: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let capability: String
        let showsPill: Bool
    }

    nonisolated static let shapes = [
        Shape(testDescription: "older server, Durable Sessions on", capability: EngineCapability.olderServerOn, showsPill: true),
        Shape(testDescription: "older server, Durable Sessions off", capability: "", showsPill: false),
        Shape(testDescription: "current server, durable default", capability: EngineCapability.durableDefault, showsPill: true),
        Shape(testDescription: "current server, classic default", capability: EngineCapability.classicDefault, showsPill: false),
    ]

    @Test(arguments: shapes, [SessionEngine.durable, .classic])
    func quickSessionNamesThePillsEngine(shape: Shape, pill: SessionEngine) async throws {
        let serverId = "sha256:durable-shape-\(UUID().uuidString)"
        let creates = OSAllocatedUnfairLock<[Data]>(initialState: [])
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.httpMethod == "POST", request.url?.path == "/workspaces/w1/sessions" else { return nil }
            creates.withLock { $0.append(Self.bodyData(request)) }
            // The request is what this test reads; failing it ends the launch with nothing opened.
            return try mockJSONResponse(status: 500, json: #"{"error":"answered by this test"}"#, for: request)
        })
        defer { routes.end() }
        let root = try await makeTestAppRoot(
            readyServerId: serverId,
            apiClient: makeTestURLProtocolClient(host: "durable-shape.test"),
            serverInfo: serverInfo(capabilities: shape.capability)
        )
        // This device already allowed the server's default model provider, so Send goes out.
        root.coordinator.activeConnection.chatState.cachedModels = [
            ModelInfo(id: "anthropic/claude-sonnet-5", name: "Sonnet", provider: "anthropic", contextWindow: 200_000, isDefault: true),
        ]
        let provider = try #require(AISharingConsent.Recipient.modelProvider("anthropic"))
        AISharingConsent.device.grant(provider, serverId: serverId)
        defer { AISharingConsent.device.withdrawAll(serverId: serverId) }

        let model = QuickSessionModel(root: root)
        model.selectedWorkspace = makeTestWorkspace()
        model.text = "Plan the release"
        #expect(model.engineDecision.showsPill == shape.showsPill)
        if model.engine != pill { model.toggleEngine() }

        model.handleSend()

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { model.error != nil })
        let bodies = creates.withLock { $0 }
        #expect(bodies.count == 1)
        let create = try #require(bodies.first.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        if shape.showsPill {
            #expect(create["engine"] as? String == pill.rawValue)
        } else {
            #expect(create["engine"] == nil, "no pill, no engine: the server's default applies")
        }
        _ = await routes.settle()
    }

    /// URLSession hands a protocol a request body as a stream.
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
}
