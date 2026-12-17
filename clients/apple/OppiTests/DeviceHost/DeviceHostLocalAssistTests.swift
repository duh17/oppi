import Foundation
import PiDeviceKit
import Testing
@testable import Oppi

/// The on-device helper on This iPhone: the plugins' bundled contracts, when it runs, and what the
/// app receives (the session name, `oppi.extension-ui` suggestions) through the device host.
@Suite("Device Host Local Assist")
@MainActor
struct DeviceHostLocalAssistTests {
    // MARK: - Contracts (the server plugins' JSON, read from the app bundle)

    private struct TitleFixtures: Decodable {
        struct Prompt: Decodable { let name: String; let firstMessage: String; let prompt: String }
        struct Normalize: Decodable { let name: String; let raw: String; let expected: String? }
        let instructions: String
        let prompts: [Prompt]
        let normalize: [Normalize]
    }

    private struct SuggestionFixtures: Decodable {
        struct Prompt: Decodable { let name: String; let user: String; let reply: String; let prompt: String }
        struct Parse: Decodable { let name: String; let raw: String; let expected: [String] }
        let instructions: String
        let prompts: [Prompt]
        let parse: [Parse]
    }

    @Test("Titles follow auto-name's session-title.json: instructions, prompts, normalization")
    func titleContractMatchesPluginFixtures() {
        let fixtures: TitleFixtures = LocalAssistContractFile.load("session-title")
        let contract = SessionTitleContract.bundled
        #expect(contract.instructions == fixtures.instructions)
        for fixture in fixtures.prompts {
            let request = contract.request(firstMessage: fixture.firstMessage)
            #expect(request?.prompt == fixture.prompt, "\(fixture.name)")
            #expect(request?.instructions == fixtures.instructions)
        }
        for fixture in fixtures.normalize {
            #expect(SessionTitleContract.normalize(fixture.raw) == fixture.expected, "\(fixture.name)")
        }
        // As auto-name: a first message under 15 characters gets no title.
        #expect(contract.request(firstMessage: "  fix the bug  ") == nil)
        #expect(contract.request(firstMessage: "fix the db bug!") != nil)
    }

    @Test("A long title is cut between characters, never through an emoji")
    func titleCutKeepsWholeCharacters() {
        let raw = String(repeating: "a", count: 47) + "😀b"
        #expect(SessionTitleContract.normalize(raw) == String(repeating: "a", count: 47))
    }

    @Test("A side call that outlives the timeout stops with timedOut")
    func sideCallTimesOut() async {
        struct Stalled: LocalAssistBackend {
            var availability: LocalAssistAvailability { .ready }
            func respond(to request: LocalAssistRequest) async throws -> LocalAssistReply {
                try await Task.sleep(for: .seconds(60))
                return LocalAssistReply(text: "late")
            }
        }
        let request = LocalAssistRequest(instructions: "", prompt: "", maximumResponseTokens: 1)
        let clock = ContinuousClock()
        let started = clock.now
        await #expect(throws: LocalAssistError.timedOut) {
            try await LocalAssist.respond(using: Stalled(), to: request, timeout: .milliseconds(50))
        }
        #expect(clock.now - started < .seconds(5))
    }

    @Test("Suggestions follow composer-suggestions-contract.json: instructions, prompts, parsing")
    func suggestionContractMatchesPluginFixtures() {
        let fixtures: SuggestionFixtures = LocalAssistContractFile.load("composer-suggestions-contract")
        let contract = ComposerSuggestionContract.bundled
        #expect(contract.instructions == fixtures.instructions)
        for fixture in fixtures.prompts {
            let request = contract.request(for: ComposerSuggestionTurn(user: fixture.user, reply: fixture.reply))
            #expect(request.prompt == fixture.prompt, "\(fixture.name)")
            #expect(request.instructions == fixtures.instructions)
        }
        for fixture in fixtures.parse {
            #expect(ComposerSuggestionContract.parse(fixture.raw) == fixture.expected, "\(fixture.name)")
        }
    }

    // MARK: - Which turns get suggestions

    private static func entry(_ id: Int, _ role: String, text: String? = nil, toolCall: String? = nil, stopReason: String? = nil) -> ConversationEntryView {
        var content: [JSONValue] = []
        if let text { content.append(.object(["type": .string("text"), "text": .string(text)])) }
        if let toolCall {
            content.append(.object(["type": .string("toolCall"), "id": .string("c\(id)"), "name": .string(toolCall), "arguments": .object([:])]))
        }
        var message: [String: JSONValue] = ["role": .string(role), "content": .array(content)]
        if let stopReason { message["stopReason"] = .string(stopReason) }
        return ConversationEntryView(id: id, kind: "pi.\(role)", model: [.object(message)])
    }

    @Test("Only a turn that ended in a reply gets suggestions, never a subagent's or one under a dialog")
    func suggestionGate() {
        let user = Self.entry(1, "user", text: "Set it up")
        let reply = Self.entry(4, "assistant", text: "Set up with Postgres.", stopReason: "stop")
        let toolRound = [Self.entry(2, "assistant", toolCall: "bash", stopReason: "toolUse"), Self.entry(3, "toolResult", text: "ok")]
        let answered = [user] + toolRound + [reply]

        #expect(ComposerSuggestionTurn.read(answered) == ComposerSuggestionTurn(user: "Set it up", reply: "Set up with Postgres."))
        #expect(DeviceHostLocalAssist.suggestionTurn(entries: answered, isSubagent: false, hasPendingDialog: false) != nil)
        #expect(DeviceHostLocalAssist.suggestionTurn(entries: answered, isSubagent: true, hasPendingDialog: false) == nil)
        #expect(DeviceHostLocalAssist.suggestionTurn(entries: answered, isSubagent: false, hasPendingDialog: true) == nil)

        for stopReason in ["error", "aborted"] {
            let failed = [user, Self.entry(2, "assistant", text: "Partial", stopReason: stopReason)]
            #expect(ComposerSuggestionTurn.read(failed) == nil, "\(stopReason)")
        }
        // Ended on a tool round, or on a reply with no text.
        #expect(ComposerSuggestionTurn.read([user] + toolRound) == nil)
        #expect(ComposerSuggestionTurn.read([user, Self.entry(2, "assistant", text: "  ", stopReason: "stop")]) == nil)
        // The round right before the reply asked the person: that question is the answer to give.
        let asked = [user, Self.entry(2, "assistant", toolCall: "ask", stopReason: "toolUse"), Self.entry(3, "toolResult", text: "Yes"), reply]
        #expect(ComposerSuggestionTurn.read(asked) == nil)
    }

    @Test("The suggestions doc has the server's oppi.extension-ui client shape")
    func extensionUIWireShape() throws {
        let data = try ProtocolFixtures.data("conversation-stream.json")
        let fixture = try JSONDecoder().decode(JSONValue.self, from: data)
        let serverDoc = try #require(
            fixture.objectValue?["messages"]?.objectValue?["server.snapshot"]?.objectValue?["docs"]?.objectValue?["oppi.extension-ui"]?.objectValue
        )
        let serverSuggestions = try #require(serverDoc["suggestions"]?.arrayValue)
        let texts = serverSuggestions.compactMap { $0.objectValue?["text"]?.stringValue }

        let view = try #require(DeviceHostEventMapper.extensionUIView(suggestions: texts).objectValue)
        #expect(view["suggestions"]?.arrayValue == serverSuggestions)
        #expect(Set(view.keys) == Set(serverDoc.keys))
        // No suggestions: the key is absent, as the server's view leaves it out.
        #expect(DeviceHostEventMapper.extensionUIView(suggestions: []).objectValue?["suggestions"] == nil)
    }

    // MARK: - Through the device host

    private final class FakeBackend: LocalAssistBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [LocalAssistRequest] = []
        private var gates: [CheckedContinuation<Void, Never>] = []
        private var holds = false
        let availability: LocalAssistAvailability
        let reply: @Sendable (LocalAssistRequest) throws -> LocalAssistReply

        init(availability: LocalAssistAvailability = .ready, reply: @escaping @Sendable (LocalAssistRequest) throws -> LocalAssistReply) {
            self.availability = availability
            self.reply = reply
        }

        convenience init(availability: LocalAssistAvailability = .ready, text: @escaping @Sendable (LocalAssistRequest) -> String) {
            self.init(availability: availability) { LocalAssistReply(text: text($0)) }
        }

        var requests: [LocalAssistRequest] { lock.withLock { _requests } }

        /// Holds every later reply until `release()`.
        func hold() { lock.withLock { holds = true } }

        func release() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                holds = false
                defer { gates = [] }
                return gates
            }
            for gate in waiting { gate.resume() }
        }

        func respond(to request: LocalAssistRequest) async throws -> LocalAssistReply {
            lock.withLock { _requests.append(request) }
            // Whether to wait is read under the same lock that parks the call, so a release in
            // between cannot be missed.
            await withCheckedContinuation { continuation in
                let parked = lock.withLock { () -> Bool in
                    guard holds else { return false }
                    gates.append(continuation)
                    return true
                }
                if !parked { continuation.resume() }
            }
            return try reply(request)
        }
    }

    /// Frames one socket received, readable from a synchronous wait.
    private final class FrameLog: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [JSONValue] = []

        func append(_ text: String) {
            guard let value = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else { return }
            lock.withLock { frames.append(value) }
        }

        var all: [JSONValue] { lock.withLock { frames } }

        func count(type: String) -> Int {
            all.filter { $0.objectValue?["type"]?.stringValue == type }.count
        }

        /// The chips the app's own conversation reader takes from this stream's frames; nil
        /// before a snapshot.
        @MainActor var suggestions: [String]? {
            let driver = ConversationStreamDriver()
            let reducer = TimelineReducer()
            _ = driver.attachRequest(fresh: false)
            var sawSnapshot = false
            for frame in all {
                guard let data = try? JSONEncoder().encode(frame),
                      let message = try? JSONDecoder().decode(ConversationStreamServerMessage.self, from: data) else { continue }
                if case .snapshot = message { sawSnapshot = true }
                #expect(driver.receive(message, into: reducer, presentationPaused: false) != .ignored || !sawSnapshot)
            }
            return sawSnapshot ? driver.composerSuggestions.items : nil
        }

        /// Names the app event stream reported for `sessionId`.
        func names(sessionId: String) -> [String] {
            all.compactMap { frame in
                guard frame.objectValue?["type"]?.stringValue == "session_summary",
                      frame.objectValue?["sessionId"]?.stringValue == sessionId else { return nil }
                return frame.objectValue?["summary"]?.objectValue?["name"]?.stringValue
            }
        }
    }

    private struct Host {
        let rootDir: URL
        let storage: DeviceHostStorage
        let runtime: ScriptedDeviceSessionRuntime
        let server: DeviceHostServer
        let backend: FakeBackend
        let sessionLog = FrameLog()
        let appLog = FrameLog()

        init(backend: FakeBackend, rootDir: URL? = nil) {
            let rootDir = rootDir ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("oppi-local-assist-test-\(UUID().uuidString)", isDirectory: true)
            let storage = DeviceHostStorage(
                workspacesRootURL: rootDir.appendingPathComponent("Documents", isDirectory: true),
                storesRootURL: rootDir.appendingPathComponent("AppSupport/stores", isDirectory: true)
            )
            runtime = ScriptedDeviceSessionRuntime { prompt in
                .init(textChunks: ["Reply to: ", prompt], chunkDelay: .milliseconds(prompt.hasPrefix("slow") ? 400 : 2))
            }
            self.storage = storage
            let credentialStore = KeychainDeviceProviderCredentialStore(service: "dev.chenda.Oppi.tests.local-assist.\(rootDir.lastPathComponent)")
            server = DeviceHostServer(
                storage: storage,
                runtime: runtime,
                providerCredentialStore: credentialStore,
                credentials: PiCredentialStore(backing: credentialStore),
                localAssistBackend: backend
            )
            self.rootDir = rootDir
            self.backend = backend
        }

        func http(_ method: String, _ path: String, body: String? = nil) async throws -> (Int, JSONValue?) {
            let url = try #require(URL(string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)\(path)"))
            let response = await server.handleHTTP(DeviceHostHTTPRequest(method: method, url: url, headers: [:], body: body.map { Data($0.utf8) }))
            return (response.statusCode, try? JSONDecoder().decode(JSONValue.self, from: response.body))
        }

        func setEnabled(_ plugin: DeviceHostBuiltInPlugin, _ on: Bool) async throws {
            let (status, _) = try await http("PUT", "/server/resources/extensions/\(plugin.rawValue)/enabled", body: #"{"enabled":\#(on)}"#)
            #expect(status == 200)
        }

        /// A new session with an attached stream and an app event stream.
        func openSession(name: String? = nil) async throws -> (sessionId: String, socket: UUID) {
            let body = name.map { #"{"name":"\#($0)"}"# } ?? "{}"
            let (status, created) = try await http("POST", "/workspaces/\(DeviceHostIdentity.defaultWorkspaceId)/sessions", body: body)
            #expect(status == 201)
            let sessionId = try #require(created?.objectValue?["session"]?.objectValue?["id"]?.stringValue)
            let appLog = appLog
            let appURL = try #require(URL(string: "wss://\(DeviceHostIdentity.host)/app/events/stream"))
            _ = await server.connectWebSocket(id: UUID(), url: appURL) { appLog.append($0) }
            let socket = UUID()
            let sessionLog = sessionLog
            let streamURL = try #require(URL(string: "wss://\(DeviceHostIdentity.host)/workspaces/\(DeviceHostIdentity.defaultWorkspaceId)/sessions/\(sessionId)/stream"))
            let connected = await server.connectWebSocket(id: socket, url: streamURL) { sessionLog.append($0) }
            #expect(connected)
            await server.receiveWebSocketText(id: socket, text: #"{"type":"attach"}"#)
            return (sessionId, socket)
        }

        /// Sends `text` and waits for its run to settle.
        func send(_ text: String, socket: UUID) async {
            let settled = sessionLog.count(type: "agent_settled")
            await server.receiveWebSocketText(id: socket, text: #"{"type":"prompt","message":"\#(text)"}"#)
            let log = sessionLog
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) { log.count(type: "agent_settled") > settled })
        }

        func cleanup() async {
            await server.stop()
            await runtime.close()
            try? FileManager.default.removeItem(at: rootDir)
        }
    }

    private static let firstMessage = "Fix the flaky login test in CI"

    @Test("Switched on: a first message names the session and a reply gets chips until the next message")
    func namesSessionAndSuggestsAfterReply() async throws {
        let backend = FakeBackend { request in
            request.instructions == SessionTitleContract.bundled.instructions
                ? "Title: \"Fix Flaky Login Test.\""
                : "1. Run the tests\n- Show me the diff\nNONE"
        }
        let host = Host(backend: backend)
        defer { Task { await host.cleanup() } }
        try await host.setEnabled(.autoName, true)
        try await host.setEnabled(.composerSuggestions, true)
        let (sessionId, socket) = try await host.openSession()
        #expect(host.sessionLog.suggestions == [])

        await host.send(Self.firstMessage, socket: socket)
        let log = host.sessionLog, appLog = host.appLog
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { log.suggestions == ["Run the tests", "Show me the diff"] })
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { appLog.names(sessionId: sessionId).last == "Fix Flaky Login Test" })
        let titleRequest = try #require(backend.requests.first { $0.instructions == SessionTitleContract.bundled.instructions })
        #expect(titleRequest.prompt == SessionTitleContract.prompt(firstMessage: Self.firstMessage))
        let suggestionRequest = try #require(backend.requests.first { $0.instructions == ComposerSuggestionContract.bundled.instructions })
        #expect(suggestionRequest.prompt == ComposerSuggestionContract.bundled.prompt(
            for: ComposerSuggestionTurn(user: Self.firstMessage, reply: "Reply to: \(Self.firstMessage)")
        ))

        // The next message takes them down; only its own reply brings new ones. No second title.
        backend.hold()
        await host.send("Now push the branch", socket: socket)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { log.suggestions == [] })
        backend.release()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { log.suggestions == ["Run the tests", "Show me the diff"] })
        #expect(backend.requests.filter { $0.instructions == SessionTitleContract.bundled.instructions }.count == 1)

        // A reconnecting chat's snapshot carries them.
        let snapshotLog = FrameLog()
        let streamURL = try #require(URL(string: "wss://\(DeviceHostIdentity.host)/workspaces/\(DeviceHostIdentity.defaultWorkspaceId)/sessions/\(sessionId)/stream"))
        let second = UUID()
        _ = await host.server.connectWebSocket(id: second, url: streamURL) { snapshotLog.append($0) }
        await host.server.receiveWebSocketText(id: second, text: #"{"type":"attach"}"#)
        #expect(snapshotLog.suggestions == ["Run the tests", "Show me the diff"])
    }

    @Test("Never overwrites a name: one set at creation, or one set while the title was generating")
    func neverOverwritesAName() async throws {
        let backend = FakeBackend { _ in "Generated Title" }
        let host = Host(backend: backend)
        defer { Task { await host.cleanup() } }
        try await host.setEnabled(.autoName, true)

        let named = try await host.openSession(name: "Mine")
        await host.send(Self.firstMessage, socket: named.socket)
        #expect(backend.requests.isEmpty)

        backend.hold()
        let (sessionId, socket) = try await host.openSession()
        await host.send(Self.firstMessage, socket: socket)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { backend.requests.count == 1 })
        await host.server.receiveWebSocketText(id: socket, text: #"{"type":"set_session_name","name":"Renamed"}"#)
        backend.release()
        let appLog = host.appLog
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            let names = appLog.names(sessionId: sessionId)
            return names.last == "Renamed" && !names.contains("Generated Title")
        })
        #expect(try await host.runtime.sessionSummary(id: sessionId)?.name == "Renamed")
    }

    @Test("Nothing runs while switched off, with the model unavailable, or after an aborted run")
    func runsNothingWhenOffUnavailableOrAborted() async throws {
        let off = FakeBackend { _ in "Run the tests" }
        let offHost = Host(backend: off)
        defer { Task { await offHost.cleanup() } }
        let (_, offSocket) = try await offHost.openSession()
        await offHost.send(Self.firstMessage, socket: offSocket)

        let unavailable = FakeBackend(availability: .unavailable(.appleIntelligenceOff)) { _ in "Run the tests" }
        let unavailableHost = Host(backend: unavailable)
        defer { Task { await unavailableHost.cleanup() } }
        try await unavailableHost.setEnabled(.autoName, true)
        try await unavailableHost.setEnabled(.composerSuggestions, true)
        let (_, unavailableSocket) = try await unavailableHost.openSession()
        await unavailableHost.send(Self.firstMessage, socket: unavailableSocket)

        let aborted = FakeBackend { _ in "Run the tests" }
        let abortedHost = Host(backend: aborted)
        defer { Task { await abortedHost.cleanup() } }
        try await abortedHost.setEnabled(.composerSuggestions, true)
        let (_, abortedSocket) = try await abortedHost.openSession()
        await abortedHost.server.receiveWebSocketText(id: abortedSocket, text: #"{"type":"prompt","message":"slow answer please"}"#)
        let abortedLog = abortedHost.sessionLog
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { abortedLog.count(type: "agent_start") == 1 })
        await abortedHost.server.receiveWebSocketText(id: abortedSocket, text: #"{"type":"stop"}"#)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { abortedLog.count(type: "agent_settled") == 1 })

        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            off.requests.isEmpty && unavailable.requests.isEmpty && aborted.requests.isEmpty
        })
        #expect(offHost.sessionLog.suggestions == [])
        #expect(abortedLog.suggestions == [])
    }

    @Test("Extensions lists both built-ins off by default, persists the switch, and says why the model cannot run")
    func extensionsRowsAndSwitch() async throws {
        let rootDir = FileManager.default.temporaryDirectory.appendingPathComponent("oppi-local-assist-test-\(UUID().uuidString)", isDirectory: true)
        let backend = FakeBackend(availability: .unavailable(.appleIntelligenceOff)) { _ in "" }
        let host = Host(backend: backend, rootDir: rootDir)

        let (_, withoutPlugins) = try await host.http("GET", "/server/resources/extensions")
        #expect(withoutPlugins?.objectValue?["extensions"]?.arrayValue == [])
        let (status, catalogValue) = try await host.http("GET", "/server/resources/extensions?plugins=true")
        #expect(status == 200)
        let catalog = try JSONDecoder().decode(ServerExtensionCatalog.self, from: JSONEncoder().encode(catalogValue))
        #expect(catalog.extensions.map(\.id) == ["composer-suggestions", "auto-name"])
        #expect(catalog.extensions.allSatisfy { $0.state == .off && $0.plugin?.required == false })
        #expect(catalog.extensions.allSatisfy { $0.warnings == ["Apple Intelligence is off"] })

        try await host.setEnabled(.composerSuggestions, true)
        await host.server.stop()
        await host.runtime.close()

        // A new host on the same storage keeps the choice.
        let reopened = Host(backend: backend, rootDir: rootDir)
        defer { Task { await reopened.cleanup() } }
        let (_, detailValue) = try await reopened.http("GET", "/server/resources/extensions/composer-suggestions")
        let detail = try JSONDecoder().decode(ServerExtensionDetail.self, from: JSONEncoder().encode(detailValue))
        #expect(detail.summary.state == .on)
        let (_, autoName) = try await reopened.http("GET", "/server/resources/extensions/auto-name")
        #expect(autoName?.objectValue?["summary"]?.objectValue?["state"]?.stringValue == "off")
        #expect(try await reopened.http("GET", "/server/resources/extensions/ask").0 == 404)

        // The switch's errors, and off persisting too.
        #expect(try await reopened.http("PUT", "/server/resources/extensions/ask/enabled", body: #"{"enabled":true}"#).0 == 404)
        #expect(try await reopened.http("PUT", "/server/resources/extensions/auto-name/enabled", body: #"{"on":true}"#).0 == 400)
        #expect(try await reopened.http("PUT", "/server/resources/extensions/auto-name/enabled").0 == 400)
        try await reopened.setEnabled(.composerSuggestions, false)
        let saved = try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: reopened.storage.builtInPluginsURL))
        #expect(saved == ["enabled": []])
        // This iPhone loads no Pi extensions: the workspace list is not served.
        #expect(try await reopened.http("GET", "/extensions?workspaceId=\(DeviceHostIdentity.defaultWorkspaceId)").0 == 404)
    }

    @Test("A switch a newer build saved is skipped, and the known ones stay on")
    func settingsKeepKnownSwitchesBesideUnknownOnes() async throws {
        let rootDir = FileManager.default.temporaryDirectory.appendingPathComponent("oppi-local-assist-test-\(UUID().uuidString)", isDirectory: true)
        let first = Host(backend: FakeBackend { _ in "" }, rootDir: rootDir)
        await first.server.stop()
        try FileManager.default.createDirectory(at: first.storage.builtInPluginsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"enabled":["auto-name","future-plugin"]}"#.utf8).write(to: first.storage.builtInPluginsURL)

        let host = Host(backend: FakeBackend { _ in "" }, rootDir: rootDir)
        defer { Task { await host.cleanup() } }
        let (_, autoName) = try await host.http("GET", "/server/resources/extensions/auto-name")
        #expect(autoName?.objectValue?["summary"]?.objectValue?["state"]?.stringValue == "on")
    }

    @Test("Suggestions for a turn that is no longer the last never show")
    func staleSuggestionsNeverShow() async throws {
        let backend = FakeBackend { request in
            request.prompt.contains("first turn") ? "Old chip one\nOld chip two" : "New chip one"
        }
        let host = Host(backend: backend)
        defer { Task { await host.cleanup() } }
        try await host.setEnabled(.composerSuggestions, true)
        let (_, socket) = try await host.openSession()

        backend.hold()
        await host.send("Answer the first turn", socket: socket)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { backend.requests.count == 1 })
        await host.send("Answer the second turn", socket: socket)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { backend.requests.count == 2 })
        backend.release()

        let log = host.sessionLog
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { log.suggestions == ["New chip one"] })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { log.suggestions == ["New chip one"] })
        #expect(!log.all.contains { String(describing: $0).contains("Old chip") })
    }

    @Test("A session created with its prompt is named once, and two first prompts make one title call")
    func createWithPromptAndRacingFirstPromptsTitleOnce() async throws {
        let backend = FakeBackend { _ in "Quick Session Title" }
        let host = Host(backend: backend)
        defer { Task { await host.cleanup() } }
        try await host.setEnabled(.autoName, true)

        let (status, created) = try await host.http(
            "POST", "/workspaces/\(DeviceHostIdentity.defaultWorkspaceId)/sessions",
            body: #"{"prompt":"\#(Self.firstMessage)"}"#
        )
        #expect(status == 201)
        let createdId = try #require(created?.objectValue?["session"]?.objectValue?["id"]?.stringValue)
        let runtime = host.runtime
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            backend.requests.count == 1
        })
        #expect(await waitForTestCondition(timeout: .seconds(5)) {
            await (try? runtime.sessionSummary(id: createdId))??.name == "Quick Session Title"
        })

        let (sessionId, socket) = try await host.openSession()
        async let first: Void = host.server.receiveWebSocketText(id: socket, text: #"{"type":"prompt","message":"\#(Self.firstMessage)"}"#)
        async let second: Void = host.server.receiveWebSocketText(id: socket, text: #"{"type":"prompt","message":"Also check the flaky signup test","streamingBehavior":"followUp"}"#)
        _ = await (first, second)
        let appLog = host.appLog
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { appLog.names(sessionId: sessionId).last == "Quick Session Title" })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { backend.requests.count == 2 })
    }

    @Test("A failing model, or one that ran to its cap, makes no name and no chips; the run is unharmed")
    func failedSideCallsShowNothing() async throws {
        struct Refused: Error {}
        let failing = FakeBackend { _ in throw Refused() }
        let failingHost = Host(backend: failing)
        defer { Task { await failingHost.cleanup() } }
        try await failingHost.setEnabled(.autoName, true)
        try await failingHost.setEnabled(.composerSuggestions, true)
        let (failingId, failingSocket) = try await failingHost.openSession()
        await failingHost.send(Self.firstMessage, socket: failingSocket)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { failing.requests.count == 2 })

        // Hitting the token cap means the model answered the message instead of titling it.
        let capped = FakeBackend { _ in LocalAssistReply(text: "Sure, here is how to fix the flaky", hitTokenLimit: true) }
        let cappedHost = Host(backend: capped)
        defer { Task { await cappedHost.cleanup() } }
        try await cappedHost.setEnabled(.autoName, true)
        let (cappedId, cappedSocket) = try await cappedHost.openSession()
        await cappedHost.send(Self.firstMessage, socket: cappedSocket)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { capped.requests.count == 1 })

        let failingLog = failingHost.sessionLog
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            failingHost.appLog.names(sessionId: failingId).isEmpty
                && cappedHost.appLog.names(sessionId: cappedId).isEmpty
                && failingLog.suggestions == []
        })
        #expect(try await failingHost.runtime.sessionSummary(id: failingId)?.name == nil)
        #expect(try await cappedHost.runtime.sessionSummary(id: cappedId)?.name == nil)
        // The session still takes its next message.
        await failingHost.send("Try again please", socket: failingSocket)
    }

    @Test("Switching auto-name off while a title generates keeps the session unnamed")
    func switchingOffMidCallNamesNothing() async throws {
        let backend = FakeBackend { _ in "Generated Title" }
        let host = Host(backend: backend)
        defer { Task { await host.cleanup() } }
        try await host.setEnabled(.autoName, true)
        backend.hold()
        let (sessionId, socket) = try await host.openSession()
        await host.send(Self.firstMessage, socket: socket)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { backend.requests.count == 1 })
        try await host.setEnabled(.autoName, false)
        backend.release()
        let appLog = host.appLog
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { appLog.names(sessionId: sessionId).isEmpty })
        #expect(try await host.runtime.sessionSummary(id: sessionId)?.name == nil)
    }
}
