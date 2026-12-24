import Foundation
import os
import Testing
@testable import Oppi

/// Quick Session where the server keeps what new sessions start with by workspace
/// (`capabilities.sessionDefaults`): the composer shows it, and the create sends what it shows.
@MainActor
@Suite("Quick Session takes a workspace's own defaults", .serialized)
struct QuickSessionWorkspaceDefaultsTests {
    private struct Launch {
        let model: QuickSessionModel
        /// The device's last choice as Quick Session opened, and the level the workspace sets, another one.
        let last: ThinkingLevel
        let set: ThinkingLevel
        /// The workspaces whose defaults were asked for.
        let asked: [String]
        let create: [String: Any]
        /// The first message handed to the new chat, of a launch that succeeds.
        let message: String?
    }

    /// What becomes of the request for the workspace's defaults.
    private enum Answer { case given, fails, never }

    private struct Created: Encodable { let session: Session }

    /// Opens Quick Session on `w1`, runs `before` once the defaults are there, and sends at once.
    private func launch(
        version: Int?,
        setsThinking: Bool,
        answer: Answer = .given,
        createSucceeds: Bool = false,
        before: ((QuickSessionModel) -> Void)? = nil,
        whileWaiting: ((QuickSessionModel) -> Void)? = nil
    ) async throws -> Launch {
        let serverId = "sha256:workspace-defaults-\(UUID().uuidString)"
        let asked = OSAllocatedUnfairLock(initialState: [String]())
        let creates = OSAllocatedUnfairLock(initialState: [Data]())
        let level = OSAllocatedUnfairLock(initialState: "")
        let gate = TestURLProtocol.Gate(isOpen: answer != .never)
        let created = Created(session: makeTestSession(id: "s-new", workspaceId: "w1"))
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard let url = request.url else { return nil }
            let place = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "place" }?.value
            if url.path == "/models", let place {
                asked.withLock { $0.append(place) }
                try gate.pass()
                if answer == .fails { throw URLError(.networkConnectionLost) }
                return try mockJSONResponse(
                    json: #"{"models":[],"defaults":{"place":"w1","title":"Orchard","model":"seedling/bean","canSet":true\#(level.withLock { $0 })}}"#, for: request
                )
            }
            if request.httpMethod == "POST", url.path == "/workspaces/w1/sessions" {
                creates.withLock { $0.append(Self.bodyData(request)) }
                if createSucceeds { return try mockJSONResponse(encoding: created, for: request) }
                // The request is what this test reads; failing it ends the launch with nothing opened.
                return try mockJSONResponse(status: 500, json: #"{"error":"answered by this test"}"#, for: request)
            }
            if url.path.hasPrefix("/workspaces/w1/") || url.path == "/skills" {
                return try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
            }
            return nil
        })
        defer { routes.end() }
        let root = try await makeTestAppRoot(
            readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "workspace-defaults.test")
        )
        let connection = root.coordinator.activeConnection
        connection.serverCapabilities?.sessionDefaults = version.map { .init(version: $0) }
        connection.chatState.cachedModels = [
            ModelInfo(id: "gardener/pea", name: "Pea", provider: "gardener", contextWindow: 200_000, isDefault: true),
        ]
        // This device already allowed both, so Send goes out.
        for name in ["gardener", "seedling"] {
            AISharingConsent.device.grant(try #require(AISharingConsent.Recipient.modelProvider(name)), serverId: serverId)
        }
        defer { AISharingConsent.device.withdrawAll(serverId: serverId) }

        let last = AppPreferences.QuickSession.lastThinkingLevel
        let model = QuickSessionModel(root: root)
        let set: ThinkingLevel = last == .high ? .low : .high
        if setsThinking { level.withLock { $0 = #","thinking":"\#(set.rawValue)""# } }
        model.selectedServerId = serverId
        model.selectedWorkspace = makeTestWorkspace()
        model.text = "Plan the beds"
        model.syncLoads()
        if let before {
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) { !model.isLoadingWorkspaceDefaults })
            before(model)
        }
        // Without `before`, sent while the workspace's answer is still on its way.
        model.handleSend()
        whileWaiting?(model)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            model.error != nil || root.navigation.pendingQuickSessionNav != nil
        })
        model.tearDown()
        gate.open()
        _ = await routes.settle()
        let bodies = creates.withLock { $0 }
        #expect(bodies.count == 1)
        return Launch(
            model: model,
            last: last,
            set: set,
            asked: asked.withLock { $0 },
            create: try #require(bodies.first.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
            message: root.navigation.pendingQuickSessionNav?.autoSendMessage
        )
    }

    @Test func theLevelAndModelTheWorkspaceSetsAreShownAndSent() async throws {
        let launch = try await launch(version: 2, setsThinking: true)
        #expect(launch.asked == ["w1"])
        #expect(launch.model.effectiveThinkingLevel == launch.set)
        #expect(launch.create["thinking"] as? String == launch.set.rawValue)
        #expect(launch.model.displayedModelId == "seedling/bean")
        #expect(launch.create["model"] as? String == "seedling/bean")
        #expect(AppPreferences.QuickSession.lastThinkingLevel != launch.set, "nobody picked it on this device")
    }

    @Test func aLevelPickedInTheComposerWins() async throws {
        let last = AppPreferences.QuickSession.lastThinkingLevel
        defer { AppPreferences.QuickSession.saveThinkingLevel(last) }
        let launch = try await launch(version: 2, setsThinking: true) { $0.selectThinkingLevel(.max) }
        #expect(launch.model.effectiveThinkingLevel == .max)
        #expect(launch.create["thinking"] as? String == "max")
    }

    @Test func whereNothingIsSetTheDevicesLastLevelStays() async throws {
        let launch = try await launch(version: 2, setsThinking: false)
        #expect(launch.model.effectiveThinkingLevel == launch.last)
        #expect(launch.create["thinking"] as? String == launch.last.rawValue)
    }

    /// Send doesn't hang on a lost connection: the level on screen goes, and no model, so the
    /// server takes the workspace's own.
    @Test(arguments: [false, true])
    func withoutAnAnswerWhatIsShownGoes(never: Bool) async throws {
        let launch = try await launch(version: 2, setsThinking: true, answer: never ? .never : .fails)
        #expect(launch.model.effectiveThinkingLevel == launch.last)
        #expect(launch.create["thinking"] as? String == launch.last.rawValue)
        #expect(launch.create["model"] == nil)
    }

    @Test func aModelPickedInTheComposerGoesAlsoWithoutAnAnswer() async throws {
        let launch = try await launch(version: 2, setsThinking: true, answer: .never, whileWaiting: {
            $0.selectModel(ModelInfo(id: "gardener/pea", name: "Pea", provider: "gardener", contextWindow: 200_000))
        })
        #expect(launch.create["model"] as? String == "gardener/pea")
    }

    /// While it waits, Send reads as working, a second tap does nothing, and the text on screen
    /// at the end is what goes.
    @Test func twoTapsSendOnceWithTheTextAsItStandsAtTheEnd() async throws {
        let workspace = AppPreferences.QuickSession.lastWorkspaceId
        let agent = AppPreferences.QuickSession.lastAgentId
        defer {
            if let workspace {
                AppPreferences.QuickSession.saveWorkspaceId(workspace)
            } else {
                UserDefaults.standard.removeObject(forKey: "\(AppIdentifiers.subsystem).quickSession.lastWorkspaceId")
            }
            AppPreferences.QuickSession.saveAgentId(agent)
        }
        // `launch` itself expects one create.
        let launch = try await launch(version: 2, setsThinking: true, answer: .never, createSucceeds: true, whileWaiting: {
            #expect($0.isCreating)
            $0.handleSend()
            $0.text = "Plan the beds, then water"
        })
        #expect(launch.message == "Plan the beds, then water")
    }

    /// Any server without it, an Oppi server among them, is not asked and starts sessions as before.
    @Test(arguments: [nil, 1])
    func aServerWithoutThemStaysAsItWas(version: Int?) async throws {
        let launch = try await launch(version: version, setsThinking: true)
        #expect(launch.asked.isEmpty)
        #expect(launch.create["thinking"] as? String == launch.last.rawValue)
        #expect(launch.create["model"] == nil)
        #expect(launch.model.displayedModelId == "gardener/pea")
    }

    /// URLProtocol hands over a body as a stream.
    private nonisolated static func bodyData(_ request: URLRequest) -> Data {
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
