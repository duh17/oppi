import Foundation
import Testing
import UIKit
@testable import Oppi

@Suite("Guided control composer workspace context", .serialized)
@MainActor
struct GuidedControlComposerModelTests {
    private func makeModel(
        domain: ControlSessionDomain,
        connection: ServerConnection
    ) -> GuidedControlComposerModel {
        GuidedControlComposerModel(
            configuration: GuidedControlComposerConfiguration(
                domain: domain,
                intent: .create,
                placeholder: "Describe it…"
            ),
            connection: { connection },
            navigation: SceneNavigation()
        )
    }

    private func makeConnection(workspaces: [Workspace]) async -> ServerConnection {
        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())
        connection.workspaceStore.workspaces = workspaces
        return connection
    }

    /// A connection whose requests go to `server`, with its one workspace.
    private func makeConnection(to server: GuidedLaunchServer) async -> ServerConnection {
        let connection = ServerConnection()
        _ = await configureTestConnection(
            connection,
            credentials: makeTestCredentials(host: "guided-send.test", fingerprint: "sha256:guided-send"),
            apiClient: makeTestURLProtocolClient(host: "guided-send.test")
        )
        connection.workspaceStore.workspaces = [makeTestWorkspace(id: "guided-send-ws", name: "Send")]
        return connection
    }

    /// Runs the composer's real setup and waits for it.
    private func appear(_ model: GuidedControlComposerModel) async throws {
        model.appear()
        let ready = await waitForMainActorCondition(timeout: .seconds(20)) { model.isInitialized }
        try #require(ready)
        model.disappear()
    }

    @Test(arguments: [
        ControlSessionDomain.agents, .extensions, .schedules, .skills, .themes, .workspaces,
    ])
    func workspacePillShowsOnlyForAgentsAndSchedulesWithAServerWorkspace(domain: ControlSessionDomain) async {
        let withWorkspace = makeModel(domain: domain, connection: await makeConnection(workspaces: [makeTestWorkspace()]))
        let withoutWorkspace = makeModel(domain: domain, connection: await makeConnection(workspaces: []))
        let takesWorkspace = domain == .agents || domain == .schedules

        #expect(withWorkspace.showsWorkspacePicker == takesWorkspace)
        #expect(!withoutWorkspace.showsWorkspacePicker)
    }

    /// A Send made while the composer's setup still runs waits for it, counts as sending
    /// (the bar's progress and VoiceOver state), and asks consent once and starts one
    /// session: repeat taps or a hardware Return do nothing meanwhile.
    @Test func repeatSendsDuringSetupAskOnceAndStartOneSession() async throws {
        let server = GuidedLaunchServer()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { try server.route($0) })
        defer { routes.end() }

        let connection = await makeConnection(to: server)
        let serverId = try #require(connection.currentServerId)
        defer { AISharingConsent.device.withdrawAll(serverId: serverId) }

        var targets: [WorkspaceSessionNavTarget] = []
        let controller = GuidedControlComposerController(
            configuration: GuidedControlComposerConfiguration(
                domain: .workspaces,
                intent: .create,
                sessionWorkspaceId: "guided-send-ws",
                placeholder: "Describe it…"
            ),
            root: makeTestAppRoot(),
            connection: { connection },
            onSessionPrepared: { targets.append($0) }
        )
        // The consent sheet presents over the front window's screen: the composer's.
        let window = makeSceneWindow()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.rootViewController?.dismiss(animated: false)
            hideTestWindow(window)
            window.rootViewController = nil
        }
        let model = controller.model
        model.appear()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { server.setupReads >= 1 })
        #expect(!model.acceptsInput, "Setup still runs while its model list is held")
        model.request = "A workspace for my notes"

        model.send()
        model.send()
        model.send()
        #expect(model.isSending, "A Send waiting for the setup counts as sending")
        #expect(controller.composerContent.isSending, "The bar shows the wait as sending")

        server.openSetup()
        let sheet = try #require(await ConsentSheet.find(in: window))
        #expect(sheet.title == "Send to Anthropic?")
        sheet.answer(.allow)
        #expect(await ConsentSheet.closes(in: window))
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { targets.count == 1 })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) {
            window.rootViewController?.presentedViewController == nil
        }, "One Send asks once")
        #expect(server.creates == 1, "Repeat Sends during setup start one session")
        #expect(targets.count == 1)
        #expect(model.request.isEmpty, "The request that went out is cleared")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { !model.isSending })
        model.disappear()
    }

    /// A sheet dismissed while its setup ran sets up again when it reappears; the draft
    /// typed over the starting request stays: the starting request fills only an empty field.
    @Test func aDraftTypedBeforeACancelledSetupSurvivesTheNextSetup() async throws {
        let server = GuidedLaunchServer()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { try server.route($0) })
        defer { routes.end() }

        let connection = await makeConnection(to: server)
        let model = GuidedControlComposerModel(
            configuration: GuidedControlComposerConfiguration(
                domain: .workspaces,
                intent: .create,
                initialRequest: "The page's starting request",
                placeholder: "Describe it…"
            ),
            connection: { connection },
            navigation: SceneNavigation()
        )

        model.appear()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { server.setupReads >= 1 })
        #expect(model.request == "The page's starting request")
        model.request = "My own request"
        model.disappear()
        model.appear()

        // The second setup seeds before its model list read.
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { server.setupReads >= 2 })
        #expect(model.request == "My own request", "The second setup keeps the draft")
        server.openSetup()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { model.isInitialized })
        model.disappear()
    }

    /// A composer on screen in a key window, so a consent ask presents over it;
    /// `teardown` takes the window down.
    private func present(
        _ connection: ServerConnection, configuration: GuidedControlComposerConfiguration
    ) -> (model: GuidedControlComposerModel, window: UIWindow, teardown: () -> Void) {
        let controller = GuidedControlComposerController(
            configuration: configuration,
            root: makeTestAppRoot(),
            connection: { connection },
            onSessionPrepared: { _ in }
        )
        let window = makeSceneWindow()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        return (controller.model, window, {
            window.rootViewController?.dismiss(animated: false)
            hideTestWindow(window)
            window.rootViewController = nil
        })
    }

    private static let sendConfiguration = GuidedControlComposerConfiguration(
        domain: .workspaces, intent: .create, sessionWorkspaceId: "guided-send-ws", placeholder: "Describe it…"
    )

    /// A Send waiting for setup when the composer leaves the screen goes nowhere once
    /// that setup's read answers: no consent ask and no session from a dismissed sheet,
    /// and the request stays in the bar.
    @Test func aSendWaitingOnSetupWhenTheComposerLeavesStartsNothing() async throws {
        let server = GuidedLaunchServer()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { try server.route($0) })
        defer { routes.end() }
        let connection = await makeConnection(to: server)
        let serverId = try #require(connection.currentServerId)
        AISharingConsent.device.withdrawAll(serverId: serverId)
        defer { AISharingConsent.device.withdrawAll(serverId: serverId) }
        let (model, window, teardown) = present(connection, configuration: Self.sendConfiguration)
        defer { teardown() }

        model.appear()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { server.setupReads >= 1 })
        model.request = "A workspace for my notes"
        model.send()
        // The Send is waiting on the setup when the composer leaves.
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { model.isSending })
        model.disappear()
        server.openSetup()

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { !model.isSending })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) {
            window.rootViewController?.presentedViewController == nil && server.creates == 0
        }, "A dismissed composer asks nothing and starts nothing")
        #expect(!model.isInitialized, "A cancelled setup is not a finished one")
        #expect(model.request == "A workspace for my notes")
    }

    /// Allow on a consent ask that outlived its composer starts no session, and Return on an
    /// empty bar sends nothing, so it asks no consent either.
    @Test func allowingAfterTheComposerLeftStartsNoSessionAndAnEmptyRequestAsksNoConsent() async throws {
        let server = GuidedLaunchServer()
        server.openSetup()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { try server.route($0) })
        defer { routes.end() }
        let connection = await makeConnection(to: server)
        let serverId = try #require(connection.currentServerId)
        AISharingConsent.device.withdrawAll(serverId: serverId)
        defer { AISharingConsent.device.withdrawAll(serverId: serverId) }
        let (model, window, teardown) = present(connection, configuration: Self.sendConfiguration)
        defer { teardown() }

        model.appear()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { model.isInitialized })

        model.request = "  \n"
        model.send()

        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) {
            window.rootViewController?.presentedViewController == nil
        }, "No consent sheet for an empty request")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { !model.isSending })
        #expect(server.creates == 0)

        model.request = "A workspace for my notes"
        model.send()
        let sheet = try #require(await ConsentSheet.find(in: window))
        model.disappear()
        sheet.answer(.allow)
        #expect(await ConsentSheet.closes(in: window))

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { !model.isSending })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { server.creates == 0 })
        #expect(model.request == "A workspace for my notes")
    }

    @Test func agentsComposerWithNoSelectedWorkspaceStillAcceptsInputAndNamesNoWorkspace() async throws {
        let connection = await makeConnection(workspaces: [])
        let model = makeModel(domain: .agents, connection: connection)
        try await appear(model)
        // Workspaces arrive after setup: the pill appears, nothing is selected.
        connection.workspaceStore.workspaces = [makeTestWorkspace(id: "w1", name: "Oppi")]

        #expect(model.selectedWorkspace == nil)
        #expect(model.showsWorkspacePicker)
        #expect(model.acceptsInput)
        // The session still needs somewhere to run: the server's host workspace.
        #expect(model.sessionWorkspace?.id == "w1")
        let launch = model.makeLaunch(cleanRequest: "A careful reviewer", sessionWorkspaceId: "w1")
        #expect(launch.request.workspaceId == "w1")
        #expect(launch.request.text.contains("`oppi agent`"))
        #expect(launch.request.text.hasSuffix("My request:\nA careful reviewer"))
        #expect(!launch.request.text.contains("It is for the workspace"))
    }

    /// The `oppi` CLI on a Pi Roam's computer reaches the owner's Oppi server, not that Pi's schedules.
    @Test(arguments: [ControlSessionIntent.create, .revise])
    func aServerWithPlacesProposesSchedulesWithItsOwnTools(intent: ControlSessionIntent) async throws {
        let connection = await makeConnection(workspaces: [makeTestWorkspace(id: "w1", name: "Oppi")])
        connection.setSplitStreamCapabilitiesForTesting()
        let model = GuidedControlComposerModel(
            configuration: GuidedControlComposerConfiguration(
                domain: .schedules, intent: intent, targetId: "s1", targetName: "Vent check", placeholder: "Describe it…"
            ),
            connection: { connection },
            navigation: SceneNavigation()
        )
        func text() -> String { model.makeLaunch(cleanRequest: "Every day at 7", sessionWorkspaceId: "w1").request.text }

        #expect(text().contains("with the `oppi schedule` CLI"), "An ordinary server's text is unchanged")
        #expect(!text().contains("Inbox"))

        connection.serverCapabilities?.places = .init(version: 2)
        #expect(!text().contains("oppi schedule"))
        #expect(text().contains("this Pi's own schedule tools"))
        #expect(text().contains("Never use the `oppi` command"))
        #expect(text().contains("You can only propose it; I decide in the Inbox."))
        #expect(text().hasSuffix("My request:\nEvery day at 7"))
        if intent == .revise { #expect(text().contains("“Vent check” (`s1`)")) }
    }

    @Test func aMessageAServerWithPlacesDidNotSendWaitsInTheNewChatsComposer() async throws {
        let server = GuidedLaunchServer()
        server.openSetup()
        server.saysUnsent()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { try server.route($0) })
        defer { routes.end() }
        let connection = await makeConnection(to: server)
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.places = .init(version: 2)
        let serverId = try #require(connection.currentServerId)
        let model = makeModel(domain: .schedules, connection: connection)
        let drafts = ComposerDraftStore(
            fileURL: FileManager.default.temporaryDirectory.appending(path: "guided-\(UUID().uuidString)/drafts.json"),
            saveDelay: .seconds(60)
        )
        model.drafts = drafts
        var targets: [WorkspaceSessionNavTarget] = []
        model.onSessionPrepared = { targets.append($0) }
        try await appear(model)
        model.request = "Water the seedlings at 7"

        await model.createSession()

        #expect(targets.map(\.sessionId) == ["s1"], "The new chat opens")
        let key = try #require(ComposerDraftKey(serverID: serverId, workspaceID: "guided-send-ws", sessionID: "s1"))
        let kept = try #require(drafts.record(for: key)?.payload.text)
        #expect(kept.hasSuffix("My request:\nWater the seedlings at 7"))
        #expect(kept.contains("this Pi's own schedule tools"))
        #expect(server.creates == 1)
        #expect(model.error == nil)
    }

    /// An agent sees only its own project's schedules, so a revise session runs in the schedule's.
    @Test func aRevisionOnAServerWithPlacesRunsInTheSchedulesOwnProject() async throws {
        let server = GuidedLaunchServer()
        server.openSetup()
        server.saysUnsent()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { try server.route($0) })
        defer { routes.end() }
        let connection = await makeConnection(to: server)
        let global = makeTestWorkspace(id: "guided-global-ws", name: "Global")
        connection.workspaceStore.workspaces = [global, makeTestWorkspace(id: "guided-send-ws", name: "Greenhouse")]
        connection.setSplitStreamCapabilitiesForTesting()
        let serverId = try #require(connection.currentServerId)
        let model = GuidedControlComposerModel(
            configuration: GuidedControlComposerConfiguration(
                domain: .schedules, intent: .revise, targetId: "vents", targetName: "Vent check",
                targetWorkspaceId: "guided-send-ws", placeholder: "Describe a change…"
            ),
            connection: { connection },
            navigation: SceneNavigation()
        )
        let drafts = ComposerDraftStore(
            fileURL: FileManager.default.temporaryDirectory.appending(path: "guided-\(UUID().uuidString)/drafts.json"),
            saveDelay: .seconds(60)
        )
        model.drafts = drafts
        var targets: [WorkspaceSessionNavTarget] = []
        model.onSessionPrepared = { targets.append($0) }
        try await appear(model)
        model.selectWorkspace(global)

        // An ordinary server's runs where the person chose, as before.
        #expect(model.showsWorkspacePicker)
        #expect(model.sessionWorkspace?.id == "guided-global-ws")
        #expect(model.makeLaunch(cleanRequest: "Later", sessionWorkspaceId: "guided-global-ws")
            .request.text.contains("the workspace “Global”"))

        connection.serverCapabilities?.places = .init(version: 2)
        #expect(!model.showsWorkspacePicker, "The project isn't a choice here")
        model.request = "Check the vents only in the morning"
        await model.createSession()

        #expect(server.sessionRequests == ["POST /workspaces/guided-send-ws/sessions"])
        #expect(targets.map(\.workspaceId) == ["guided-send-ws"])
        let key = try #require(ComposerDraftKey(serverID: serverId, workspaceID: "guided-send-ws", sessionID: "s1"))
        let sent = try #require(drafts.record(for: key)?.payload.text)
        #expect(sent.contains("It is for the project “Greenhouse” (`guided-send-ws`)."))
        #expect(!sent.contains("Global"))
    }

    /// Text edited while the create is out stays in the bar, so the new chat doesn't open; the
    /// app says where the first request waits.
    @Test func anEditDuringASendThatIsNotPromptedStaysAndSaysWhereTheRequestWaits() async throws {
        let server = GuidedLaunchServer()
        server.openSetup()
        server.saysUnsent()
        server.create.close()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { try server.route($0) })
        defer { routes.end() }
        let connection = await makeConnection(to: server)
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.places = .init(version: 2)
        let serverId = try #require(connection.currentServerId)
        let model = makeModel(domain: .schedules, connection: connection)
        let drafts = ComposerDraftStore(
            fileURL: FileManager.default.temporaryDirectory.appending(path: "guided-\(UUID().uuidString)/drafts.json"),
            saveDelay: .seconds(60)
        )
        model.drafts = drafts
        var targets: [WorkspaceSessionNavTarget] = []
        model.onSessionPrepared = { targets.append($0) }
        try await appear(model)
        model.request = "Water the seedlings at 7"

        let send = Task { await model.createSession() }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { server.create.arrivals == 1 })
        model.request = "Water the seedlings at 8"
        server.create.open()
        await send.value

        #expect(server.creates == 1)
        #expect(model.request == "Water the seedlings at 8")
        #expect(targets.isEmpty)
        let said = try #require(model.error)
        #expect(!said.contains("delivered"))
        #expect(said.contains("wasn't sent") && said.contains("Water the seedlings at 7”"), "\(said)")
        let key = try #require(ComposerDraftKey(serverID: serverId, workspaceID: "guided-send-ws", sessionID: "s1"))
        #expect(drafts.record(for: key)?.payload.text.hasSuffix("My request:\nWater the seedlings at 7") == true)
    }

    /// The first request went out, on any server; what the person typed over it meanwhile stays.
    @Test(arguments: [false, true])
    func anEditDuringASendThatSucceedsStays(hasPlaces: Bool) async throws {
        let server = GuidedLaunchServer()
        server.openSetup()
        server.saysSent()
        server.create.close()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { try server.route($0) })
        defer { routes.end() }
        let connection = await makeConnection(to: server)
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.places = hasPlaces ? .init(version: 2) : nil
        let model = makeModel(domain: .schedules, connection: connection)
        model.onSessionPrepared = { _ in }
        try await appear(model)
        model.request = "Water the seedlings at 7"

        let send = Task { await model.createSession() }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { server.create.arrivals >= 1 })
        model.request = "Water the seedlings at 8"
        server.create.open()
        await send.value

        #expect(server.creates == 1)
        #expect(model.request == "Water the seedlings at 8")
        #expect(model.error == "Your earlier request was delivered. Revised text or comments are still ready to send.")
    }

    @Test func aComposerForWhatAServerWithPlacesLacksIsNotThere() async throws {
        let connection = await makeConnection(workspaces: [makeTestWorkspace()])
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.places = .init(version: 2)
        func isHidden(_ domain: ControlSessionDomain) -> Bool {
            let controller = GuidedControlComposerController(
                configuration: GuidedControlComposerConfiguration(domain: domain, intent: .create, placeholder: "Describe it…"),
                root: makeTestAppRoot(),
                connection: { connection }
            )
            controller.loadViewIfNeeded()
            controller.setHidden(false)
            return controller.view.isHidden
        }
        #expect(isHidden(.themes) && isHidden(.agents))
        #expect(!isHidden(.schedules))
        connection.serverCapabilities?.places = nil
        #expect(!isHidden(.themes))
    }

    @Test func agentsComposerLaunchNamesItsWorkspace() async throws {
        // No shared preference: other suites write the last-used workspace key, so this
        // test relies only on the first-workspace fallback, with IDs no other suite uses.
        let connection = await makeConnection(workspaces: [
            makeTestWorkspace(id: "composer-only-ws", name: "Composer Only"),
        ])
        let model = makeModel(domain: .agents, connection: connection)
        try await appear(model)

        let prompt = model.makeLaunch(cleanRequest: "A reviewer", sessionWorkspaceId: "composer-only-ws").request.text
        #expect(prompt.contains("It is for the workspace “Composer Only” (`composer-only-ws`)."))
    }

    /// A sandbox workspace is what the Agent is for, but its session could reach neither
    /// the host's files nor the `oppi` CLI: the session runs in a host workspace.
    @Test func aSandboxWorkspaceIsContextAndAHostWorkspaceRunsTheSession() async throws {
        var sandbox = makeTestWorkspace(id: "composer-sandbox-ws", name: "Sandbox")
        sandbox.runtime = .sandbox
        let connection = await makeConnection(workspaces: [
            sandbox, makeTestWorkspace(id: "composer-host-ws", name: "Host"),
        ])
        let model = makeModel(domain: .agents, connection: connection)
        try await appear(model)
        model.selectWorkspace(sandbox)

        let session = try #require(model.sessionWorkspace)
        #expect(session.id == "composer-host-ws")
        let launch = model.makeLaunch(cleanRequest: "A reviewer", sessionWorkspaceId: session.id)
        #expect(launch.request.workspaceId == "composer-host-ws")
        #expect(launch.request.text.contains("It is for the workspace “Sandbox” (`composer-sandbox-ws`)."))
    }

    @Test func themesComposerSendsNoWorkspaceEvenWithServerWorkspaces() async throws {
        let connection = await makeConnection(workspaces: [
            makeTestWorkspace(id: "composer-only-ws", name: "Composer Only"),
        ])
        let model = makeModel(domain: .themes, connection: connection)
        try await appear(model)

        #expect(model.acceptsInput)
        #expect(model.selectedWorkspace == nil)
        #expect(!model.showsWorkspacePicker)
        let prompt = model.makeLaunch(cleanRequest: "A warm dark theme", sessionWorkspaceId: "composer-only-ws").request.text
        #expect(prompt.contains("themes folder"))
        #expect(!prompt.contains("It is for the workspace"))
    }
}

@Suite("Guided control composer connection words", .serialized)
@MainActor
struct GuidedControlComposerConnectionWordsTests {    private func placeholder(connection: ServerConnection) -> String {
        GuidedControlComposerModel(
            configuration: GuidedControlComposerConfiguration(
                domain: .themes,
                intent: .create,
                placeholder: "Describe a new theme…"
            ),
            connection: { connection },
            navigation: SceneNavigation()
        ).placeholder
    }

    @Test func aRebuildingRouteSaysItIsReconnectingNotConnectToUseSetup() async {
        let connection = ServerConnection()
        _ = await configureTestConnection(connection)
        // A rebuild holds between its teardown and its commit: the client is gone
        // while a replacement is on its way.
        let gate = RebuildGate()
        let rebuild = Task { [credentials = makeTestCredentials()] in
            await connection.route.reconfigureForExplicitRetry(
                credentials: credentials,
                apiClientFactory: { _, _ in makeTestURLProtocolClient(host: credentials.host) },
                serverInfoBootstrap: { _, _ in
                    await gate.wait()
                    return makeTestServerInfo()
                }
            )
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            connection.apiClient == nil && connection.route.isTransportDemoting
        })
        #expect(connection.availability == .reconnecting)
        #expect(placeholder(connection: connection) == "Reconnecting to the server…")
        gate.open()
        _ = await rebuild.value
    }

    @Test func aRebuildThatFailedWithNothingPendingAsksThePersonToConnect() async {
        let connection = ServerConnection()
        _ = await configureTestConnection(connection)
        // A rebuild that ends on an answer waiting does not clear: nothing retries
        // it but the next foreground or path boundary, so the bar promises no
        // attempt of its own.
        let credentials = makeTestCredentials()
        _ = await connection.route.configureForUse(
            credentials: credentials,
            apiClientFactory: { _, _ in makeTestURLProtocolClient(host: credentials.host) },
            serverInfoBootstrap: { _, _ in throw APIError.server(status: 401, message: "refused") }
        )
        await connection.route.reevaluateNetworkEndpointAtBoundary()
        #expect(connection.apiClient == nil)
        #expect(connection.availability == .offline)
        #expect(placeholder(connection: connection) == "Connect to use guided theme setup")
    }

    @Test func aConnectionWithNoServerAsksThePersonToConnect() {
        let connection = ServerConnection()
        #expect(connection.availability == .offline)
        #expect(placeholder(connection: connection) == "Connect to use guided theme setup")
    }
}

/// A rebuild's bootstrap, held open until the test lets it answer.
@MainActor
private final class RebuildGate {
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        continuation?.resume()
        continuation = nil
    }
}

/// A guided composer's server: it holds the setup's `/models` read until the test opens
/// it, then answers the launch of `guided-send-ws`, recorded so a repeated Send can be seen.
private final class GuidedLaunchServer: @unchecked Sendable {
    /// They hold the setup's `/models` read and the create while closed.
    private let setup = TestURLProtocol.Gate(isOpen: false)
    let create = TestURLProtocol.Gate(isOpen: true)
    private let lock = NSLock()
    private var recorded: [String] = []
    /// What the create says of its message; nil leaves the word out.
    private var prompted: Bool?

    var setupReads: Int { setup.arrivals }
    var creates: Int { sessionRequests.filter { $0 == "POST /workspaces/guided-send-ws/sessions" }.count }
    /// The answered requests about sessions, as "METHOD path".
    var sessionRequests: [String] { lock.withLock { recorded } }

    /// The create makes the session and says its message waits (`prompted: false`).
    func saysUnsent() { lock.withLock { prompted = false } }
    /// The create says its message went out (`prompted: true`).
    func saysSent() { lock.withLock { prompted = true } }

    func openSetup() { setup.open() }

    func route(_ request: URLRequest) throws -> (Data, HTTPURLResponse)? {
        let route = "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"
        switch route {
        case "GET /models":
            try setup.pass()
            return try mockJSONResponse(
                json: #"{"models":[{"id":"claude","name":"Claude","provider":"anthropic","contextWindow":200000,"isDefault":true}]}"#,
                for: request
            )
        case "POST /workspaces/guided-send-ws/sessions":
            try create.pass()
            let prompted = lock.withLock {
                recorded.append(route)
                return self.prompted
            }
            return try mockJSONResponse(json: #"{"session":\#(Self.session)\#(prompted.map { #","prompted":\#($0)"# } ?? "")}"#, for: request)
        case "POST /workspaces/guided-send-ws/sessions/s1/resume", "GET /sessions/s1":
            lock.withLock { recorded.append(route) }
            return try mockJSONResponse(json: #"{"session":\#(Self.session)}"#, for: request)
        case "POST /workspaces/guided-send-ws/sessions/s1/command":
            lock.withLock { recorded.append(route) }
            return try mockJSONResponse(json: #"{"messages":[]}"#, for: request)
        default:
            return nil
        }
    }

    private static let session = #"{"id":"s1","workspaceId":"guided-send-ws","status":"ready","createdAt":0,"lastActivity":0,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0}"#
}
