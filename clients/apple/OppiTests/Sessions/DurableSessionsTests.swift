import Foundation
import os
import Testing
import UIKit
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
    /// A durable-only server: Durable is the one engine it runs.
    static let durableOnly = #","sessionEngines":{"version":1,"default":"durable","engines":["durable"]}"#
}

@Suite("Durable Sessions")
struct DurableSessionsTests {
    private func decide(
        offered: Bool,
        classicOffered: Bool = true,
        durableDefault: Bool = false,
        incognito: Bool = false,
        chose engine: SessionEngine? = nil,
        agent resolution: DurableSessions.AgentResolution = .resolved,
        agentRequires required: SessionEngine? = nil
    ) -> DurableSessions.LaunchDecision {
        DurableSessions.launchDecision(
            serverOffersDurable: offered,
            serverOffersClassic: classicOffered,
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

    @Test func aServerWithoutClassicLaunchesDurableWithNoPillAndNamesNoEngine() {
        for chose in [nil, SessionEngine.classic] {
            for durableDefault in [false, true] {
                let launch = decide(offered: true, classicOffered: false, durableDefault: durableDefault, chose: chose)
                #expect(launch.engine == .durable)
                #expect(!launch.showsPill)
                #expect(!launch.canToggle)
                #expect(launch.requestedEngine == nil, "the server's default is durable")
                #expect(!launch.blocksLaunch)
            }
        }
        // A saved Agent still loading holds the launch there too.
        #expect(decide(offered: true, classicOffered: false, agent: .pending).blocksLaunch)
    }

    @Test func aServerThatRunsOnlyDurableLeavesOutClassicAndClassicResume() throws {
        let classic = makeTestSession(status: .stopped)
        var durable = classic
        durable.engine = .durable

        // No `engines` (every server that runs both, and every older one): both are offered.
        let bothListed = #","sessionEngines":{"version":1,"default":"durable","engines":["classic","durable"]}"#
        for extra in [EngineCapability.durableDefault, EngineCapability.classicDefault, "", bothListed] {
            let full = try #require(serverInfo(capabilities: extra).capabilities)
            #expect(full.offersClassicSessions)
            #expect(full.resumes(classic))
            #expect(full.resumes(durable))
        }

        let durableOnly = try #require(serverInfo(capabilities: EngineCapability.durableOnly).capabilities)
        #expect(!durableOnly.offersClassicSessions)
        #expect(!durableOnly.resumes(classic))
        #expect(durableOnly.resumes(durable))
        #expect(durableOnly.offersDurableSessions)

        // A saved Durable Sessions switch keeps the engines the server runs.
        var saved = durableOnly
        saved.noteDurableSessions(true)
        #expect(!saved.offersClassicSessions)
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

    /// Quick Session against a durable-only server offers neither the engine pill nor Incognito;
    /// without a profile both stay as they were.
    @Test(arguments: [(EngineCapability.durableOnly, false), (EngineCapability.durableDefault, true), ("", true)])
    func quickSessionOffersIncognitoAndClassicOnlyWhereTheServerRunsThem(capability: String, offered: Bool) async throws {
        let root = try await makeTestAppRoot(
            readyServerId: "sha256:durable-only-\(UUID().uuidString)",
            apiClient: makeTestURLProtocolClient(host: "durable-only.test"),
            serverInfo: serverInfo(capabilities: capability)
        )
        let model = QuickSessionModel(root: root)
        model.selectedWorkspace = makeTestWorkspace()

        #expect(model.offersIncognito == offered)
        model.toggleIncognito()
        #expect(model.launchesIncognito == offered)
        if !offered {
            #expect(!model.engineDecision.showsPill)
            #expect(model.engine == .durable)
            model.toggleEngine()
            #expect(model.engine == .durable, "no Classic to switch to")
        }
    }

    /// A durable launch never expands a prompt template, so Quick Session offers its Skills only;
    /// a classic launch offers both.
    @Test(arguments: [(EngineCapability.durableOnly, SessionEngine.durable), ("", .classic)])
    func quickSessionOffersPromptTemplatesOnlyToAClassicLaunch(capability: String, engine: SessionEngine) async throws {
        let root = try await makeTestAppRoot(
            readyServerId: "sha256:slash-\(UUID().uuidString)",
            apiClient: makeTestURLProtocolClient(host: "slash.test"),
            serverInfo: serverInfo(capabilities: capability)
        )
        let model = QuickSessionModel(root: root)
        model.selectedWorkspace = makeTestWorkspace()
        model.promptTemplateSlashCommands = [SlashCommand(name: "review", description: nil, source: .prompt)]
        model.skillSlashCommands = [SlashCommand(name: "skill:lint", description: nil, source: .skill)]

        #expect(model.engine == engine)
        #expect(model.slashCommands.map(\.name) == (engine == .durable ? ["skill:lint"] : ["review", "skill:lint"]))
    }

    private func allSubviews(of view: UIView) -> [UIView] {
        [view] + view.subviews.flatMap { allSubviews(of: $0) }
    }

    private func renderRow(
        _ row: SessionListRowContent,
        in window: UIWindow
    ) -> (markerHidden: Bool?, label: String, spokenText: String) {
        let view = SessionRowView(combinesAccessibility: true)
        view.frame = CGRect(x: 0, y: 0, width: 360, height: 64)
        window.addSubview(view)
        defer { view.removeFromSuperview() }
        view.apply(
            SessionRowView.Content(presentation: row.presentation, isDurable: row.isDurable),
            display: .standard,
            themeID: .dark,
            iconAssetCache: nil
        )
        window.layoutIfNeeded()
        let marker = allSubviews(of: view).first { $0.accessibilityIdentifier == "session.durableMarker.\(row.entry.session.id)" }
        let facts = (view.automationElements ?? []).compactMap { $0 as? UIView }
        let spokenText = facts.compactMap { $0.accessibilityLabel ?? ($0 as? UILabel)?.text }.joined(separator: ", ")
        return (marker?.isHidden, view.accessibilityLabel ?? "", spokenText)
    }

    @Test func durableOnlyServerHidesDurableMarkAndVoiceOverLabel() async throws {
        let root = try await makeTestAppRoot(
            readyServerId: "sha256:durable-only-row-\(UUID().uuidString)",
            apiClient: makeTestURLProtocolClient(host: "durable-only-row.test"),
            serverInfo: serverInfo(capabilities: EngineCapability.durableOnly)
        )
        let connection = root.coordinator.activeConnection
        var session = makeTestSession(id: "d-only-1", name: "Roam task")
        session.engine = .durable

        #expect(!connection.showsDurableMark(for: session))
        let row = SessionListRowContent.make(
            entry: SessionListEntry(session: session, thread: nil, outsideRoot: nil),
            connection: connection,
            searchSnippet: nil,
            lockTarget: { _ in nil }
        )
        #expect(!row.isDurable)

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 200))
        window.isHidden = false
        defer { hideTestWindow(window) }

        let rendered = renderRow(row, in: window)
        #expect(rendered.markerHidden == true)
        #expect(rendered.spokenText.contains("Roam task"))
        #expect(!rendered.spokenText.localizedCaseInsensitiveContains("durable"))
        #expect(!rendered.label.localizedCaseInsensitiveContains("durable"))
    }

    @Test func dualEngineServerShowsDurableMarkOnlyForDurableSessions() async throws {
        let bothListed = #","sessionEngines":{"version":1,"default":"durable","engines":["classic","durable"]}"#
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 200))
        window.isHidden = false
        defer { hideTestWindow(window) }

        for capability in [EngineCapability.durableDefault, bothListed] {
            let root = try await makeTestAppRoot(
                readyServerId: "sha256:dual-row-\(UUID().uuidString)",
                apiClient: makeTestURLProtocolClient(host: "dual-row.test"),
                serverInfo: serverInfo(capabilities: capability)
            )
            let connection = root.coordinator.activeConnection
            var durable = makeTestSession(id: "dual-d", name: "Durable task")
            durable.engine = .durable
            let classic = makeTestSession(id: "dual-c", name: "Classic task")

            let durableRow = SessionListRowContent.make(
                entry: SessionListEntry(session: durable, thread: nil, outsideRoot: nil),
                connection: connection,
                searchSnippet: nil,
                lockTarget: { _ in nil }
            )
            let classicRow = SessionListRowContent.make(
                entry: SessionListEntry(session: classic, thread: nil, outsideRoot: nil),
                connection: connection,
                searchSnippet: nil,
                lockTarget: { _ in nil }
            )
            #expect(durableRow.isDurable)
            #expect(!classicRow.isDurable)

            let renderedDurable = renderRow(durableRow, in: window)
            #expect(renderedDurable.markerHidden == false)
            #expect(renderedDurable.label.contains("Durable session"))

            let renderedClassic = renderRow(classicRow, in: window)
            #expect(renderedClassic.markerHidden == true)
            #expect(renderedClassic.spokenText.contains("Classic task"))
            #expect(!renderedClassic.spokenText.localizedCaseInsensitiveContains("durable"))
            #expect(!renderedClassic.label.localizedCaseInsensitiveContains("durable"))
        }
    }

    @Test func mixedServerListShowsDurableMarkPerServerCapability() async throws {
        let dualId = "sha256:mixed-dual-\(UUID().uuidString)"
        let durableOnlyId = "sha256:mixed-roam-\(UUID().uuidString)"
        let root = try await makeTestTwoServerRoot(firstId: dualId, otherId: durableOnlyId)
        let dualConnection = try #require(root.coordinator.connection(for: dualId))
        let durableOnlyConnection = try #require(root.coordinator.connection(for: durableOnlyId))
        dualConnection.serverCapabilities = try serverInfo(capabilities: EngineCapability.durableDefault).capabilities
        durableOnlyConnection.serverCapabilities = try serverInfo(capabilities: EngineCapability.durableOnly).capabilities

        var dualDurable = makeTestSession(id: "mixed-dual-d", name: "Mac task")
        dualDurable.engine = .durable
        let dualClassic = makeTestSession(id: "mixed-dual-c", name: "Mac classic")
        var roamDurable = makeTestSession(id: "mixed-roam-d", name: "Roam task")
        roamDurable.engine = .durable

        let dualDurableRow = SessionListRowContent.make(
            entry: SessionListEntry(session: dualDurable, thread: nil, outsideRoot: nil),
            connection: dualConnection,
            searchSnippet: nil,
            lockTarget: { _ in nil }
        )
        let dualClassicRow = SessionListRowContent.make(
            entry: SessionListEntry(session: dualClassic, thread: nil, outsideRoot: nil),
            connection: dualConnection,
            searchSnippet: nil,
            lockTarget: { _ in nil }
        )
        let roamDurableRow = SessionListRowContent.make(
            entry: SessionListEntry(session: roamDurable, thread: nil, outsideRoot: nil),
            connection: durableOnlyConnection,
            searchSnippet: nil,
            lockTarget: { _ in nil }
        )

        #expect(dualDurableRow.isDurable)
        #expect(!dualClassicRow.isDurable)
        #expect(!roamDurableRow.isDurable)

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 200))
        window.isHidden = false
        defer { hideTestWindow(window) }

        let renderedRoam = renderRow(roamDurableRow, in: window)
        #expect(renderedRoam.markerHidden == true)
        #expect(renderedRoam.spokenText.contains("Roam task"))
        #expect(!renderedRoam.spokenText.localizedCaseInsensitiveContains("durable"))
        #expect(!renderedRoam.label.localizedCaseInsensitiveContains("durable"))

        let renderedDual = renderRow(dualDurableRow, in: window)
        #expect(renderedDual.markerHidden == false)
        #expect(renderedDual.label.contains("Durable session"))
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
