import Foundation
import PiDeviceKit
import Security
import Testing
import UIKit
@testable import Oppi

/// Collects raw in-process WebSocket frames delivered by `DeviceHostServer`.
private final class DeviceHostFrameLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [JSONValue] = []

    func append(_ text: String) {
        guard let data = text.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return }
        lock.withLock { storage.append(value) }
    }

    var frames: [JSONValue] {
        lock.withLock { storage }
    }
}

private final class RuntimeAsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !fired else { return [] }
            fired = true
            let list = waiters
            waiters.removeAll()
            return list
        }
        for continuation in toResume {
            continuation.resume()
        }
    }

    func wait(timeoutSeconds: Double = 10) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let alreadyFired: Bool = self.lock.withLock {
                        if self.fired { return true }
                        self.waiters.append(continuation)
                        return false
                    }
                    if alreadyFired {
                        continuation.resume()
                    }
                }
                return true
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            if !result {
                // Release parked waiters so the task group can exit on timeout instead of hanging.
                let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
                    let list = waiters
                    waiters.removeAll()
                    return list
                }
                for continuation in toResume {
                    continuation.resume()
                }
            }
            return result
        }
    }
}

/// Records `PiDeviceSessionRuntime`'s runtime calls and holds the next one of a given name until released.
private final class RuntimeCallGate: @unchecked Sendable {
    private struct Hold {
        let call: String
        let entered: RuntimeAsyncSignal
        let release: RuntimeAsyncSignal
    }

    private let lock = NSLock()
    private var hold: Hold?
    private var log: [String] = []

    var calls: [String] { lock.withLock { log } }

    /// Holds the next `call`; `entered` fires once it is held, and it runs on once `release` fires.
    func hold(_ call: String) -> (entered: RuntimeAsyncSignal, release: RuntimeAsyncSignal) {
        let next = Hold(call: call, entered: RuntimeAsyncSignal(), release: RuntimeAsyncSignal())
        lock.withLock { hold = next }
        return (next.entered, next.release)
    }

    func hook(_ sessionId: String, _ call: String) async {
        let held = lock.withLock { () -> Hold? in
            log.append(call)
            guard let hold, hold.call == call else { return nil }
            self.hold = nil
            return hold
        }
        guard let held else { return }
        held.entered.signal()
        _ = await held.release.wait(timeoutSeconds: 30)
        lock.withLock { log.append("\(call) released") }
    }
}

@Suite("Device Host Pi Runtime", .serialized)
@MainActor
struct DeviceHostPiRuntimeTests {
    private static let stubKey = "sk-ant-stub-device-runtime-key"
    private static let defaultModelId = PiDeviceCatalog.defaultAnthropicModelId

    private struct NoopCatalogPersonalizer: DeviceModelCatalogPersonalizing {
        func allowedModelIds(for providerId: String) async -> Set<String>? { nil }
        func cachedAllowedModelIds(for providerId: String) async -> Set<String>? { nil }
        func clearCache(for providerId: String) async {}
    }

    @MainActor
    private struct Fixture {
        let rootDir: URL
        let storage: DeviceHostStorage
        let credentialStore: KeychainDeviceProviderCredentialStore
        let runtime: PiDeviceSessionRuntime
        let server: DeviceHostServer
        let transport: DeviceHostTransport
        let apiClient: APIClient
        let environment: OppiClientEnvironment

        init(rootDir: URL? = nil, baseURL: String, gate: RuntimeCallGate? = nil, codemodeLimits: CodemodeLimits? = nil) async throws {
            let root = rootDir ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("oppi-device-pi-\(UUID().uuidString)", isDirectory: true)
            let docs = root.appendingPathComponent("Documents", isDirectory: true)
            let stores = root.appendingPathComponent("AppSupport/stores", isDirectory: true)
            try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: stores, withIntermediateDirectories: true)
            let storage = DeviceHostStorage(workspacesRootURL: docs, storesRootURL: stores)
            let credentialStore = KeychainDeviceProviderCredentialStore(
                service: "dev.chenda.Oppi.tests.device-pi.\(root.lastPathComponent)"
            )
            var hook: (@Sendable (String, String) async -> Void)?
            if let gate {
                hook = { @Sendable sessionId, call in await gate.hook(sessionId, call) }
            }
            let endpointStore = FileDeviceModelEndpointStore(fileURL: storage.modelEndpointsURL)
            let credentials = PiCredentialStore(backing: credentialStore)
            let runtime = PiDeviceSessionRuntime(configuration: .init(
                credentials: credentials,
                customEndpointsProvider: { endpointStore.list() },
                baseURL: baseURL,
                partialIntervalMs: 1,
                beforeRuntimeCallForTesting: hook,
                codemodeLimits: codemodeLimits
            ))
            let server = DeviceHostServer(
                displayName: "This iPhone",
                storage: storage,
                runtime: runtime,
                providerCredentialStore: credentialStore,
                credentials: credentials,
                installationId: { "00000000-0000-4000-8000-000000000001" },
                endpointStore: endpointStore,
                modelCatalogPersonalizer: NoopCatalogPersonalizer()
            )
            let transport = DeviceHostTransport(server: server)
            let base = try #require(URL(string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)"))
            let environment = OppiClientEnvironment(baseURL: base, bearerToken: DeviceHostIdentity.token)
            self.rootDir = root
            self.storage = storage
            self.credentialStore = credentialStore
            self.runtime = runtime
            self.server = server
            self.transport = transport
            self.environment = environment
            apiClient = transport.makeAPIClient(environment: environment)
        }

        func closeRuntime() async {
            await server.stop()
            await runtime.close()
        }

        func clearKeychainAndFiles() {
            SecItemDelete([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: credentialStore.service,
                kSecAttrSynchronizable as String: false,
            ] as CFDictionary)
            try? FileManager.default.removeItem(at: rootDir)
        }
    }

    @Test("Runs a real Pi turn through the device host, records usage/messageCount, and persists across reopen")
    func realPiTurnWritesIndexHTMLAndPersistsSession() async throws {
        let expectedHTML = "<!doctype html>\n<html><body><h1>Hello from device Pi</h1></body></html>\n"
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.toolUse(
                messageId: "msg_turn_1",
                model: Self.defaultModelId,
                toolCallId: "toolu_write_index",
                toolName: "write",
                input: ["path": "index.html", "content": expectedHTML]
            ), chunkDelayMs: 5),
            .sse(try AnthropicSSE.text(
                messageId: "msg_turn_2",
                model: Self.defaultModelId,
                chunks: ["Wrote ", "index.html."]
            ), chunkDelayMs: 5),
        ])
        defer { stub.stop() }

        let fixture = try await Fixture(baseURL: stub.baseURL)
        defer { fixture.clearKeychainAndFiles() }
        try fixture.credentialStore.save(.apiKey(Self.stubKey), for: "anthropic")

        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let created = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Local Game",
            engine: .durable
        )
        let sessionId = created.session.id
        #expect(created.session.model == "anthropic/\(Self.defaultModelId)")

        let folder = try #require(await fixture.server.workspaceFolderURL(for: workspaceId))
        let socketURL = try #require(URL(
            string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(sessionId)/stream"
        ))
        let frames = DeviceHostFrameLog()
        let socketId = UUID()
        let accepted = await fixture.server.connectWebSocket(id: socketId, url: socketURL) { text in
            frames.append(text)
        }
        #expect(accepted)
        await fixture.server.receiveWebSocketText(
            id: socketId,
            text: #"{"type":"attach","requestId":"attach-1"}"#
        )
        await fixture.server.receiveWebSocketText(
            id: socketId,
            text: #"{"type":"prompt","requestId":"prompt-1","message":"Create index.html"}"#
        )

        let fileURL = folder.appendingPathComponent("index.html")
        let settled = await Self.waitUntil(timeout: .seconds(20)) {
            let fileContents = (try? Data(contentsOf: fileURL)).map { String(decoding: $0, as: UTF8.self) }
            guard fileContents == expectedHTML,
                  frames.frames.contains(where: { $0.objectValue?["type"]?.stringValue == "agent_settled" }),
                  let transcript = try? await fixture.runtime.sessionTranscript(id: sessionId),
                  transcript.summary.status == .ready else { return false }
            return transcript.entries.contains { entry in
                entry.model?.first?.objectValue?["role"]?.stringValue == "assistant"
                    && Self.text(of: entry).contains("Wrote index.html.")
            }
        }
        #expect(settled, "Pi turn did not finish; frames: \(frames.frames)")

        let transcript = try #require(try await fixture.runtime.sessionTranscript(id: sessionId))
        #expect(transcript.entries.contains { $0.kind == "pi.user" })
        #expect(transcript.entries.contains { $0.kind == "pi.assistant" })
        #expect(transcript.entries.contains { $0.kind == "pi.tool-result" })
        #expect(transcript.entries.contains { $0.kind == "pi.assistant" && $0.toolCalls?.isEmpty == false })
        #expect(transcript.summary.firstMessage == "Create index.html")
        #expect(transcript.summary.lastMessage == "Wrote index.html.")
        // messageCount counts only user + assistant entries (1 user + 2 assistant = 3), not pi.system / pi.tool-result.
        #expect(transcript.summary.messageCount == 3)
        #expect(transcript.summary.tokens.input > 0)
        #expect(transcript.summary.tokens.output > 0)
        #expect(transcript.summary.cost > 0)

        // Tool result strips `<harness>` diagnostics.
        let toolResults = transcript.entries.filter { $0.kind == "pi.tool-result" }
        #expect(!toolResults.map(Self.text(of:)).joined().contains("<harness>"))

        #expect(frames.frames.contains { $0.objectValue?["type"]?.stringValue == "agent_start" })
        #expect(frames.frames.contains { $0.objectValue?["type"]?.stringValue == "agent_settled" })

        let requests = stub.requests
        #expect(requests.count == 2)
        #expect(requests.first?.headers["x-api-key"] == Self.stubKey)

        // Reopen over the same store: session metadata and transcript survive.
        await fixture.closeRuntime()
        let reopened = try await Fixture(rootDir: fixture.rootDir, baseURL: stub.baseURL)
        let listed = try await reopened.apiClient.listRecentWorkspaceSessionSummaries()
        #expect(listed.map(\.id) == [sessionId])
        #expect(listed.first?.name == "Local Game")
        #expect(listed.first?.messageCount == 3)
        let reopenedTranscript = try #require(try await reopened.runtime.sessionTranscript(id: sessionId))
        #expect(reopenedTranscript.entries.contains { $0.kind == "pi.tool-result" })
        #expect(reopenedTranscript.entries.contains { Self.text(of: $0).contains("Wrote index.html.") })
        await reopened.closeRuntime()
    }

    @Test("Context sheet commands run the server's stats code on device, and the session row carries the context window and size")
    func contextSheetCommandsRunOnDevice() async throws {
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.text(messageId: "msg_stats_1", model: Self.defaultModelId, chunks: ["Ahoy."]), chunkDelayMs: 5),
        ])
        defer { stub.stop() }
        let fixture = try await Fixture(baseURL: stub.baseURL)
        defer { fixture.clearKeychainAndFiles() }
        try fixture.credentialStore.save(.apiKey(Self.stubKey), for: "anthropic")

        let commands = try #require(try await fixture.apiClient.serverInfo().capabilities?.sessionCommands)
        #expect(commands.commands.contains("get_session_stats"))
        #expect(commands.commands.contains("get_prompt_section"))
        #expect(!commands.commands.contains("compact"))

        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let sessionId = try await fixture.apiClient.createWorkspaceSession(workspaceId: workspaceId, engine: .durable).session.id
        let socketURL = try #require(URL(
            string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(sessionId)/stream"
        ))
        let frames = DeviceHostFrameLog()
        let socketId = UUID()
        #expect(await fixture.server.connectWebSocket(id: socketId, url: socketURL) { frames.append($0) })
        await fixture.server.receiveWebSocketText(id: socketId, text: #"{"type":"attach","requestId":"attach-1"}"#)
        await fixture.server.receiveWebSocketText(id: socketId, text: #"{"type":"prompt","requestId":"prompt-1","message":"Hello"}"#)
        let settled = await Self.waitUntil(timeout: .seconds(20)) {
            guard frames.frames.contains(where: { $0.objectValue?["type"]?.stringValue == "agent_settled" }) else { return false }
            return (try? await fixture.runtime.sessionSummary(id: sessionId))?.status == .ready
        }
        #expect(settled, "turn did not settle; frames: \(frames.frames)")

        // The session row: the model's window from the bundled catalog, the context's size from the answer's usage.
        let window = try #require(try PiDeviceCatalog.anthropicModels().first { $0.id == Self.defaultModelId }?.contextWindow)
        let state = await fixture.server.processSessionCommand(
            text: #"{"type":"get_state","requestId":"state-1"}"#,
            workspaceId: workspaceId,
            sessionId: sessionId,
            socketId: nil
        )
        let session = try #require(state.first?.objectValue?["session"]?.objectValue)
        #expect(session["contextWindow"]?.numberValue == Double(window))
        #expect(session["contextTokens"]?.numberValue == Double(140 + 18))

        func result(_ text: String) async throws -> JSONValue? {
            let answer = await fixture.server.processSessionCommand(text: text, workspaceId: workspaceId, sessionId: sessionId, socketId: nil)
            let frame = try #require(answer.last?.objectValue)
            #expect(frame["type"]?.stringValue == "command_result")
            #expect(frame["success"]?.boolValue == true, "\(frame)")
            return frame["data"]
        }
        // The Context sheet's own parser reads what the device answers.
        let stats = try #require(ServerConnection.parseSessionStats(from: try await result(#"{"type":"get_session_stats","requestId":"stats-1"}"#)))
        #expect(stats.tokens.input == 140)
        #expect(stats.tokens.output == 18)
        #expect(stats.cost > 0)
        #expect(stats.modelBreakdown.first?.model == Self.defaultModelId)
        let composition = try #require(stats.contextComposition)
        #expect(composition.piSystemPromptTokens > 0)
        #expect(composition.compactionReserveTokens == 16384)
        #expect(Set(composition.tools.map(\.name)) == ["read", "write", "edit", "ls", "find", "grep"])
        let workspaceRow = try #require(composition.promptSections.first { $0.key == "workspace" })
        #expect(workspaceRow.sourceKind == .plugin)
        #expect(workspaceRow.sourceName == "device-workspace")

        let section = try await result(#"{"type":"get_prompt_section","key":"workspace","requestId":"section-1"}"#)
        #expect(section?.objectValue?["text"]?.stringValue?.contains("Your files live in") == true)

        // A row the prompt does not have fails with the server's own message, not a stack.
        let missing = await fixture.server.processSessionCommand(
            text: #"{"type":"get_prompt_section","key":"nope","requestId":"section-2"}"#,
            workspaceId: workspaceId,
            sessionId: sessionId,
            socketId: nil
        )
        #expect(missing.last?.objectValue?["error"]?.stringValue == #"This session's prompt has no section "nope""#)
        await fixture.closeRuntime()
    }

    @Test("Missing API key surfaces an error frame and settles the session to ready")
    func missingKeyFailureSurfacesErrorFrame() async throws {
        let stub = try AnthropicStubServer(responses: [])
        defer { stub.stop() }

        let fixture = try await Fixture(baseURL: stub.baseURL)
        defer { fixture.clearKeychainAndFiles() }
        // Intentionally save NO API key in Keychain!

        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let created = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "No Key Test",
            engine: .durable
        )
        let sessionId = created.session.id
        let socketURL = try #require(URL(
            string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(sessionId)/stream"
        ))
        let frames = DeviceHostFrameLog()
        let socketId = UUID()
        #expect(await fixture.server.connectWebSocket(id: socketId, url: socketURL) { frames.append($0) })
        await fixture.server.receiveWebSocketText(id: socketId, text: #"{"type":"attach","requestId":"a-1"}"#)
        await fixture.server.receiveWebSocketText(
            id: socketId,
            text: #"{"type":"prompt","requestId":"p-1","message":"Hello without key"}"#
        )

        let sawErrorAndSettled = await Self.waitUntil(timeout: .seconds(15)) {
            let list = frames.frames
            let hasError = list.contains { $0.objectValue?["type"]?.stringValue == "error" }
            let hasSettled = list.contains { $0.objectValue?["type"]?.stringValue == "agent_settled" }
            return hasError && hasSettled
        }
        #expect(sawErrorAndSettled, "Expected error + agent_settled frames for missing API key; got \(frames.frames)")
        #expect(frames.frames.contains { $0.objectValue?["type"]?.stringValue == "agent_end" })
        #expect(frames.frames.contains {
            $0.objectValue?["type"]?.stringValue == "state"
                && $0.objectValue?["session"]?.objectValue?["status"]?.stringValue == "ready"
        })
        #expect(stub.requests.isEmpty)
        await fixture.closeRuntime()
    }

    @Test("Kill mid-turn then resume through the device host finishes without re-running the tool")
    func killMidTurnThenResumeThroughDeviceHost() async throws {
        let stalledSignal = RuntimeAsyncSignal()
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.toolUse(
                messageId: "msg_res_1",
                model: Self.defaultModelId,
                toolCallId: "toolu_note",
                toolName: "write",
                input: ["path": "note.txt", "content": "written before kill"]
            ), chunkDelayMs: 2),
            .sse(try AnthropicSSE.partialText(
                messageId: "msg_res_2",
                model: Self.defaultModelId,
                chunks: ["Before ", "crash..."]
            ), chunkDelayMs: 2, stallAfterChunks: true, onStalled: { stalledSignal.signal() }),
            .sse(try AnthropicSSE.text(
                messageId: "msg_res_3",
                model: Self.defaultModelId,
                chunks: ["Resumed ", "and finished."]
            ), chunkDelayMs: 2),
        ])
        defer { stub.stop() }

        let fixture = try await Fixture(baseURL: stub.baseURL)
        defer { fixture.clearKeychainAndFiles() }
        try fixture.credentialStore.save(.apiKey(Self.stubKey), for: "anthropic")

        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let created = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Resume Test",
            engine: .durable
        )
        let sessionId = created.session.id
        let folder = try #require(await fixture.server.workspaceFolderURL(for: workspaceId))
        let noteURL = folder.appendingPathComponent("note.txt")

        let socketURL = try #require(URL(
            string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(sessionId)/stream"
        ))
        let socketId = UUID()
        #expect(await fixture.server.connectWebSocket(id: socketId, url: socketURL) { _ in })
        await fixture.server.receiveWebSocketText(id: socketId, text: #"{"type":"attach","requestId":"a-1"}"#)
        await fixture.server.receiveWebSocketText(
            id: socketId,
            text: #"{"type":"prompt","requestId":"p-1","message":"Write note.txt and confirm"}"#
        )

        #expect(await stalledSignal.wait(timeoutSeconds: 15), "stub never reached mid-stream stall")
        try await Task.sleep(for: .milliseconds(80))

        // Simulate abrupt OS kill (no clean close, SQLite WAL preserved).
        await fixture.server.stop()
        await fixture.runtime.simulateProcessKillForTesting()

        // Mutate note.txt after the tool ran so a re-run would overwrite it.
        #expect(try String(contentsOf: noteURL, encoding: .utf8) == "written before kill")
        try "edited after tool".write(to: noteURL, atomically: true, encoding: .utf8)

        // Second life: fresh DeviceHostServer + PiDeviceSessionRuntime over the exact same rootDir.
        let reopened = try await Fixture(rootDir: fixture.rootDir, baseURL: stub.baseURL)
        let reopenedAppFrames = DeviceHostFrameLog()
        let appStreamURL = try #require(URL(
            string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/app/events/stream"
        ))
        let appSocketId = UUID()
        #expect(await reopened.server.connectWebSocket(id: appSocketId, url: appStreamURL) {
            reopenedAppFrames.append($0)
        })

        let finished = await Self.waitUntil(timeout: .seconds(20)) {
            guard let transcript = try? await reopened.runtime.sessionTranscript(id: sessionId),
                  transcript.summary.status == .ready else { return false }
            return transcript.entries.contains { Self.text(of: $0).contains("Resumed and finished.") }
        }
        #expect(finished, "Interrupted turn did not resume and finish through DeviceHostServer")
        #expect(try String(contentsOf: noteURL, encoding: .utf8) == "edited after tool")
        #expect(stub.requests.count == 3)
        await reopened.closeRuntime()
    }

    @Test("Turning This iPhone off mid-turn stops the turn, and the next host resumes it without re-running the tool")
    func shutDownMidTurnStopsTheTurnAndKeepsItResumable() async throws {
        let stalledSignal = RuntimeAsyncSignal()
        let disconnectedSignal = RuntimeAsyncSignal()
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.toolUse(
                messageId: "msg_off_1",
                model: Self.defaultModelId,
                toolCallId: "toolu_note",
                toolName: "write",
                input: ["path": "note.txt", "content": "written before off"]
            ), chunkDelayMs: 2),
            .sse(try AnthropicSSE.partialText(
                messageId: "msg_off_2",
                model: Self.defaultModelId,
                chunks: ["Before ", "off..."]
            ), chunkDelayMs: 2, stallAfterChunks: true, onStalled: { stalledSignal.signal() },
               onDisconnect: { disconnectedSignal.signal() }),
            .sse(try AnthropicSSE.text(
                messageId: "msg_off_3",
                model: Self.defaultModelId,
                chunks: ["Resumed ", "after on."]
            ), chunkDelayMs: 2),
        ])
        defer { stub.stop() }

        let fixture = try await Fixture(baseURL: stub.baseURL)
        defer { fixture.clearKeychainAndFiles() }
        try fixture.credentialStore.save(.apiKey(Self.stubKey), for: "anthropic")
        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let sessionId = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Off Mid-Turn",
            engine: .durable
        ).session.id
        let folder = try #require(await fixture.server.workspaceFolderURL(for: workspaceId))
        let noteURL = folder.appendingPathComponent("note.txt")
        let socketURL = try #require(URL(
            string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(sessionId)/stream"
        ))
        let socketId = UUID()
        #expect(await fixture.server.connectWebSocket(id: socketId, url: socketURL) { _ in })
        await fixture.server.receiveWebSocketText(id: socketId, text: #"{"type":"attach","requestId":"a-1"}"#)
        await fixture.server.receiveWebSocketText(
            id: socketId,
            text: #"{"type":"prompt","requestId":"p-1","message":"Write note.txt and confirm"}"#
        )
        #expect(await stalledSignal.wait(timeoutSeconds: 15), "stub never reached mid-stream stall")
        try await Task.sleep(for: .milliseconds(80))

        await fixture.transport.shutDown()

        // The provider stream is dropped and no new request starts: the turn stopped in memory.
        #expect(await disconnectedSignal.wait(timeoutSeconds: 10), "turn kept its provider stream after off")
        #expect(await fixture.runtime.openSessionIdsForTesting().isEmpty)
        try await Task.sleep(for: .milliseconds(300))
        #expect(stub.requests.count == 2)
        #expect(try String(contentsOf: noteURL, encoding: .utf8) == "written before off")
        try "edited while off".write(to: noteURL, atomically: true, encoding: .utf8)

        // On again: a new host over the same storage resumes the turn from its durable state.
        let reopened = try await Fixture(rootDir: fixture.rootDir, baseURL: stub.baseURL)
        await reopened.server.prepareIfNeeded()
        let finished = await Self.waitUntil(timeout: .seconds(20)) {
            guard let transcript = try? await reopened.runtime.sessionTranscript(id: sessionId),
                  transcript.summary.status == .ready else { return false }
            return transcript.entries.contains { Self.text(of: $0).contains("Resumed after on.") }
        }
        #expect(finished, "turn stopped by off did not resume on the next host")
        #expect(try String(contentsOf: noteURL, encoding: .utf8) == "edited while off")
        #expect(stub.requests.count == 3)
        await reopened.closeRuntime()
    }

    @Test("Turning This iPhone off while its host prepares opens and resumes nothing afterwards")
    func shutDownDuringPrepareOpensAndResumesNothing() async throws {
        let stalledSignal = RuntimeAsyncSignal()
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.partialText(
                messageId: "msg_prep_1",
                model: Self.defaultModelId,
                chunks: ["Before ", "kill..."]
            ), chunkDelayMs: 2, stallAfterChunks: true, onStalled: { stalledSignal.signal() }),
            .sse(try AnthropicSSE.text(
                messageId: "msg_prep_2",
                model: Self.defaultModelId,
                chunks: ["Resumed ", "once."]
            ), chunkDelayMs: 2),
        ])
        defer { stub.stop() }

        // A turn cut off by a kill, so the next host's prepare resumes it.
        let killed = try await Fixture(baseURL: stub.baseURL)
        defer { killed.clearKeychainAndFiles() }
        try killed.credentialStore.save(.apiKey(Self.stubKey), for: "anthropic")
        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let sessionId = try await killed.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Off During Prepare",
            engine: .durable
        ).session.id
        let socketURL = try #require(URL(
            string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(sessionId)/stream"
        ))
        let socketId = UUID()
        #expect(await killed.server.connectWebSocket(id: socketId, url: socketURL) { _ in })
        await killed.server.receiveWebSocketText(id: socketId, text: #"{"type":"attach","requestId":"a-1"}"#)
        await killed.server.receiveWebSocketText(
            id: socketId,
            text: #"{"type":"prompt","requestId":"p-1","message":"Say something"}"#
        )
        #expect(await stalledSignal.wait(timeoutSeconds: 15), "stub never reached mid-stream stall")
        try await Task.sleep(for: .milliseconds(80))
        await killed.server.stop()
        await killed.runtime.simulateProcessKillForTesting()

        // Turn off while the new host's prepare is held at its first `openWorkspace`.
        let gate = RuntimeCallGate()
        let host = try await Fixture(rootDir: killed.rootDir, baseURL: stub.baseURL, gate: gate)
        let held = gate.hold("openWorkspace")
        let prepare = Task { await host.server.prepareIfNeeded() }
        #expect(await held.entered.wait())
        let shutDown = Task { await host.transport.shutDown() }
        let stopped = await Self.waitUntil(timeout: .seconds(5)) { await host.server.isStopped }
        #expect(stopped, "the host did not stop while its prepare was held")
        held.release.signal()
        await shutDown.value
        await prepare.value
        let health = DeviceHostHTTPRequest(
            method: "GET",
            url: try #require(URL(string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/health")),
            headers: [:],
            body: nil
        )
        #expect(await host.server.handleHTTP(health).statusCode == 503)

        #expect(!gate.calls.contains("open"), "a session opened after off: \(gate.calls)")
        #expect(await host.runtime.openSessionIdsForTesting().isEmpty)
        #expect(try await host.runtime.listSessions(workspaceId: nil).isEmpty)
        try await Task.sleep(for: .milliseconds(300))
        #expect(stub.requests.count == 1)

        // The interrupted turn is still on disk for the next host.
        let reopened = try await Fixture(rootDir: killed.rootDir, baseURL: stub.baseURL)
        await reopened.server.prepareIfNeeded()
        let finished = await Self.waitUntil(timeout: .seconds(20)) {
            guard let transcript = try? await reopened.runtime.sessionTranscript(id: sessionId),
                  transcript.summary.status == .ready else { return false }
            return transcript.entries.contains { Self.text(of: $0).contains("Resumed once.") }
        }
        #expect(finished, "interrupted turn did not resume after the host stopped mid-prepare")
        #expect(stub.requests.count == 2)
        await reopened.closeRuntime()
    }

    @Test("Delete aborts active turn, removes per-session SQLite store files, and session does not resurrect on reopen")
    func deleteRemovesStoreFilesAndDoesNotResurrectAfterReopen() async throws {
        let stalledSignal = RuntimeAsyncSignal()
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.partialText(
                messageId: "msg_del_1",
                model: Self.defaultModelId,
                chunks: ["Still ", "running..."]
            ), chunkDelayMs: 2, stallAfterChunks: true, onStalled: { stalledSignal.signal() }),
        ])
        defer { stub.stop() }

        let fixture = try await Fixture(baseURL: stub.baseURL)
        defer { fixture.clearKeychainAndFiles() }
        try fixture.credentialStore.save(.apiKey(Self.stubKey), for: "anthropic")

        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let created = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Secret Chat",
            engine: .durable
        )
        let sessionId = created.session.id
        let socketURL = try #require(URL(
            string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(sessionId)/stream"
        ))
        let socketId = UUID()
        #expect(await fixture.server.connectWebSocket(id: socketId, url: socketURL) { _ in })
        await fixture.server.receiveWebSocketText(id: socketId, text: #"{"type":"attach","requestId":"a-1"}"#)
        await fixture.server.receiveWebSocketText(
            id: socketId,
            text: #"{"type":"prompt","requestId":"p-1","message":"Sensitive prompt to delete"}"#
        )

        #expect(await stalledSignal.wait(timeoutSeconds: 15), "stub never stalled")
        let storeDir = fixture.storage.sessionStoreDirectoryURL(workspaceId: workspaceId, sessionId: sessionId)
        let sqliteFile = fixture.storage.sessionStoreURL(workspaceId: workspaceId, sessionId: sessionId)
        #expect(FileManager.default.fileExists(atPath: sqliteFile.path))

        // Delete while active: aborts turn, closes runtime, deletes store directory & files.
        try await fixture.apiClient.deleteSession(scope: .workspace(workspaceId), sessionId: sessionId)
        #expect(!FileManager.default.fileExists(atPath: storeDir.path))
        #expect(!FileManager.default.fileExists(atPath: sqliteFile.path))
        #expect(!FileManager.default.fileExists(atPath: sqliteFile.path + "-wal"))
        #expect(!FileManager.default.fileExists(atPath: sqliteFile.path + "-shm"))
        #expect(try await fixture.apiClient.listRecentWorkspaceSessionSummaries().isEmpty)

        // Reopen over the same rootDir: deleted session does NOT resurrect.
        await fixture.closeRuntime()
        let reopened = try await Fixture(rootDir: fixture.rootDir, baseURL: stub.baseURL)
        #expect(try await reopened.apiClient.listRecentWorkspaceSessionSummaries().isEmpty)
        await reopened.closeRuntime()
    }

    @Test("Abort, rename + reopen, and multi-session store isolation work end-to-end")
    func abortRenameAndMultiSessionIsolation() async throws {
        let stalledSignal = RuntimeAsyncSignal()
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.text(
                messageId: "msg_a",
                model: Self.defaultModelId,
                chunks: ["Reply A"]
            ), chunkDelayMs: 2),
            .sse(try AnthropicSSE.partialText(
                messageId: "msg_b",
                model: Self.defaultModelId,
                chunks: ["Working on B..."]
            ), chunkDelayMs: 2, stallAfterChunks: true, onStalled: { stalledSignal.signal() }),
        ])
        defer { stub.stop() }

        let fixture = try await Fixture(baseURL: stub.baseURL)
        defer { fixture.clearKeychainAndFiles() }
        try fixture.credentialStore.save(.apiKey(Self.stubKey), for: "anthropic")

        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let sessionA = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Session A",
            engine: .durable
        ).session
        let sessionB = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Session B",
            engine: .durable
        ).session

        // Run session A to completion and rename it over WebSocket.
        let urlA = try #require(URL(
            string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(sessionA.id)/stream"
        ))
        let sockA = UUID()
        #expect(await fixture.server.connectWebSocket(id: sockA, url: urlA) { _ in })
        await fixture.server.receiveWebSocketText(id: sockA, text: #"{"type":"attach","requestId":"a-1"}"#)
        await fixture.server.receiveWebSocketText(id: sockA, text: #"{"type":"prompt","requestId":"p-a","message":"Hello A"}"#)

        let doneA = await Self.waitUntil(timeout: .seconds(15)) {
            guard let t = try? await fixture.runtime.sessionTranscript(id: sessionA.id) else { return false }
            return t.summary.status == .ready && t.entries.contains { Self.text(of: $0).contains("Reply A") }
        }
        #expect(doneA)
        await fixture.server.receiveWebSocketText(id: sockA, text: #"{"type":"set_session_name","name":"Renamed A","requestId":"r-1"}"#)

        // Start session B, stall mid-turn, and abort through DeviceHostServer.
        let urlB = try #require(URL(
            string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(sessionB.id)/stream"
        ))
        let framesB = DeviceHostFrameLog()
        let sockB = UUID()
        #expect(await fixture.server.connectWebSocket(id: sockB, url: urlB) { framesB.append($0) })
        await fixture.server.receiveWebSocketText(id: sockB, text: #"{"type":"attach","requestId":"b-1"}"#)
        await fixture.server.receiveWebSocketText(id: sockB, text: #"{"type":"prompt","requestId":"p-b","message":"Hello B"}"#)

        #expect(await stalledSignal.wait(timeoutSeconds: 15), "stub B never stalled")
        try await Task.sleep(for: .milliseconds(50))
        await fixture.server.receiveWebSocketText(id: sockB, text: #"{"type":"stop","requestId":"s-1"}"#)

        let abortedB = await Self.waitUntil(timeout: .seconds(15)) {
            let confirmed = framesB.frames.contains { $0.objectValue?["type"]?.stringValue == "stop_confirmed" }
            let ready = (try? await fixture.runtime.sessionSummary(id: sessionB.id)?.status) == .ready
            return confirmed && ready
        }
        #expect(abortedB)

        // Separate SQLite stores exist per session and transcripts stay strictly isolated.
        let storeA = fixture.storage.sessionStoreURL(workspaceId: workspaceId, sessionId: sessionA.id)
        let storeB = fixture.storage.sessionStoreURL(workspaceId: workspaceId, sessionId: sessionB.id)
        #expect(storeA != storeB)
        #expect(FileManager.default.fileExists(atPath: storeA.path))
        #expect(FileManager.default.fileExists(atPath: storeB.path))

        let transcriptA = try #require(try await fixture.runtime.sessionTranscript(id: sessionA.id))
        let transcriptB = try #require(try await fixture.runtime.sessionTranscript(id: sessionB.id))
        #expect(transcriptA.entries.map(Self.text(of:)).joined().contains("Reply A"))
        #expect(!transcriptA.entries.map(Self.text(of:)).joined().contains("Hello B"))
        #expect(!transcriptB.entries.map(Self.text(of:)).joined().contains("Reply A"))

        // Reopen and verify rename persisted.
        await fixture.closeRuntime()
        let reopened = try await Fixture(rootDir: fixture.rootDir, baseURL: stub.baseURL)
        let summaries = try await reopened.apiClient.listRecentWorkspaceSessionSummaries()
        #expect(summaries.first { $0.id == sessionA.id }?.name == "Renamed A")
        await reopened.closeRuntime()
    }

    @Test("Unattached createWorkspaceSession with prompt completes turn and writes to disk without tearing down mid-submit")
    func unattachedCreateWithPromptFinishesAndWritesToDisk() async throws {
        let expectedContent = "created without websocket\n"
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.toolUse(
                messageId: "msg_unattached_1",
                model: Self.defaultModelId,
                toolCallId: "toolu_unattached_write",
                toolName: "write",
                input: ["path": "unattached.txt", "content": expectedContent]
            ), chunkDelayMs: 5),
            .sse(try AnthropicSSE.text(
                messageId: "msg_unattached_2",
                model: Self.defaultModelId,
                chunks: ["Wrote unattached.txt."]
            ), chunkDelayMs: 5),
        ])
        defer { stub.stop() }

        let fixture = try await Fixture(baseURL: stub.baseURL)
        defer { fixture.clearKeychainAndFiles() }
        try fixture.credentialStore.save(.apiKey(Self.stubKey), for: "anthropic")

        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let folder = try #require(await fixture.server.workspaceFolderURL(for: workspaceId))
        let created = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Quick Unattached",
            prompt: "Write unattached.txt",
            engine: .durable
        )
        #expect(created.prompted == true)
        let sessionId = created.session.id

        let targetFile = folder.appendingPathComponent("unattached.txt")
        let finished = await Self.waitUntil(timeout: .seconds(20)) {
            let text = (try? Data(contentsOf: targetFile)).map { String(decoding: $0, as: UTF8.self) }
            guard text == expectedContent,
                  let summary = try? await fixture.runtime.sessionSummary(id: sessionId),
                  summary.status == .ready else { return false }
            return summary.lastMessage?.contains("Wrote unattached.txt.") == true
        }
        #expect(finished, "Unattached prompt did not finish and write file to disk")
        #expect(stub.requests.count == 2)
        await fixture.closeRuntime()
    }

    @Test("Reopening completed and failed idle sessions emits zero spurious lifecycle/error frames and preserves lastActivity")
    func reopenIdleSessionsEmitsNoSpuriousFramesAndPreservesLastActivity() async throws {
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.text(
                messageId: "msg_reopen_ok",
                model: Self.defaultModelId,
                chunks: ["Completed answer."]
            ), chunkDelayMs: 2),
        ])
        defer { stub.stop() }

        let fixture = try await Fixture(baseURL: stub.baseURL)
        defer { fixture.clearKeychainAndFiles() }
        let workspaceId = DeviceHostIdentity.defaultWorkspaceId

        // 1. Run a completed session with a key.
        try fixture.credentialStore.save(.apiKey(Self.stubKey), for: "anthropic")
        let completedId = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Completed Session",
            prompt: "Say done",
            engine: .durable
        ).session.id
        let completedDone = await Self.waitUntil(timeout: .seconds(15)) {
            guard let s = try? await fixture.runtime.sessionSummary(id: completedId) else { return false }
            return s.status == .ready && s.lastMessage?.contains("Completed answer.") == true
        }
        #expect(completedDone)

        // 2. Run a failed (missing-key) session.
        try fixture.credentialStore.delete(for: "anthropic")
        let failedId = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Failed Session",
            engine: .durable
        ).session.id
        let failedURL = try #require(URL(
            string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(failedId)/stream"
        ))
        let initialFailFrames = DeviceHostFrameLog()
        let initialFailSocket = UUID()
        #expect(await fixture.server.connectWebSocket(id: initialFailSocket, url: failedURL) { initialFailFrames.append($0) })
        await fixture.server.receiveWebSocketText(id: initialFailSocket, text: #"{"type":"attach","requestId":"fa-1"}"#)
        await fixture.server.receiveWebSocketText(id: initialFailSocket, text: #"{"type":"prompt","requestId":"fp-1","message":"Fail please"}"#)
        let failedDone = await Self.waitUntil(timeout: .seconds(15)) {
            initialFailFrames.frames.contains { $0.objectValue?["type"]?.stringValue == "error" }
                && initialFailFrames.frames.contains { $0.objectValue?["type"]?.stringValue == "agent_settled" }
        }
        #expect(failedDone)

        // Capture persisted lastActivity for both sessions, close, wait > 1s, then reopen.
        let originalCompletedActivity = try #require(try await fixture.runtime.sessionSummary(id: completedId)).lastActivity
        let originalFailedActivity = try #require(try await fixture.runtime.sessionSummary(id: failedId)).lastActivity
        await fixture.closeRuntime()
        try await Task.sleep(for: .milliseconds(1100))

        // Reopen fresh runtime + server over the same disk state.
        let reopened = try await Fixture(rootDir: fixture.rootDir, baseURL: stub.baseURL)
        let appFrames = DeviceHostFrameLog()
        let appStreamURL = try #require(URL(
            string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/app/events/stream"
        ))
        #expect(await reopened.server.connectWebSocket(id: UUID(), url: appStreamURL) { appFrames.append($0) })

        // Reading trace-page + attaching over WebSocket for BOTH sessions must emit zero spurious
        // error / agent_end / agent_settled frames and leave lastActivity unchanged.
        for (sessionId, originalActivity) in [(completedId, originalCompletedActivity), (failedId, originalFailedActivity)] {
            let tracePage = try await reopened.apiClient.getSessionTracePage(
                scope: .workspace(workspaceId),
                sessionId: sessionId
            )
            #expect(abs(tracePage.session.lastActivity.timeIntervalSince(originalActivity)) < 0.1)

            let frames = DeviceHostFrameLog()
            let sockId = UUID()
            let url = try #require(URL(
                string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(sessionId)/stream"
            ))
            #expect(await reopened.server.connectWebSocket(id: sockId, url: url) { frames.append($0) })
            await reopened.server.receiveWebSocketText(id: sockId, text: #"{"type":"attach","requestId":"reopen-a"}"#)
            try await Task.sleep(for: .milliseconds(100))

            let types = frames.frames.compactMap { $0.objectValue?["type"]?.stringValue }
            #expect(types.contains("snapshot"))
            #expect(!types.contains("error"), "Unexpected error frame on reopen of \(sessionId): \(frames.frames)")
            #expect(!types.contains("agent_end"), "Unexpected agent_end frame on reopen of \(sessionId): \(frames.frames)")
            #expect(!types.contains("agent_settled"), "Unexpected agent_settled frame on reopen of \(sessionId): \(frames.frames)")
            let refreshed = try #require(try await reopened.runtime.sessionSummary(id: sessionId))
            #expect(abs(refreshed.lastActivity.timeIntervalSince(originalActivity)) < 0.1)
        }

        let appTypes = appFrames.frames.compactMap { $0.objectValue?["type"]?.stringValue }
        #expect(!appTypes.contains("session_summary"), "Unexpected app session_summary on idle reopen: \(appFrames.frames)")
        await reopened.closeRuntime()
    }

    @Test("setModel and setThinkingLevel on a closed session persist in SQLite pi.agent and sessions.json across reopen")
    func closedSessionConfigurePersistsModelAndThinkingLevel() async throws {
        let bundled = try PiDeviceCatalog.anthropicModels()
        let alternateModel = try #require(bundled.first { $0.id != Self.defaultModelId })
        let alternateCanonical = "anthropic/\(alternateModel.id)"

        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.text(
                messageId: "msg_cfg_1",
                model: Self.defaultModelId,
                chunks: ["Initial turn."]
            ), chunkDelayMs: 2),
        ])
        defer { stub.stop() }

        let fixture = try await Fixture(baseURL: stub.baseURL)
        defer { fixture.clearKeychainAndFiles() }
        try fixture.credentialStore.save(.apiKey(Self.stubKey), for: "anthropic")

        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let sessionId = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Config Persistence",
            prompt: "Create SQLite store",
            engine: .durable
        ).session.id

        // Wait for the unattached turn to finish and auto-close the idle store.
        let done = await Self.waitUntil(timeout: .seconds(15)) {
            guard let s = try? await fixture.runtime.sessionSummary(id: sessionId) else { return false }
            return s.status == .ready && s.lastMessage?.contains("Initial turn.") == true
        }
        #expect(done)
        let sqliteFile = fixture.storage.sessionStoreURL(workspaceId: workspaceId, sessionId: sessionId)
        #expect(FileManager.default.fileExists(atPath: sqliteFile.path))

        // Close and reopen fresh runtime so the session is definitely NOT open in memory.
        await fixture.closeRuntime()
        let closedHost = try await Fixture(rootDir: fixture.rootDir, baseURL: stub.baseURL)
        // Change both model and thinking level via HTTP command while session is closed & detached.
        let commandURL = try #require(URL(
            string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(sessionId)/command"
        ))
        let setModelResp = await closedHost.server.handleHTTP(DeviceHostHTTPRequest(
            method: "POST",
            url: commandURL,
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"type":"set_model","provider":"anthropic","modelId":"\#(alternateModel.id)","requestId":"m-1"}"#.utf8)
        ))
        #expect(setModelResp.statusCode == 200)
        let setThinkingResp = await closedHost.server.handleHTTP(DeviceHostHTTPRequest(
            method: "POST",
            url: commandURL,
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"type":"set_thinking_level","level":"high","requestId":"t-1"}"#.utf8)
        ))
        #expect(setThinkingResp.statusCode == 200)
        await closedHost.closeRuntime()

        // Reopen again: listRecentWorkspaceSessionSummaries prepares the server/workspaces,
        // and opening the SQLite store (via sessionTranscript) MUST keep the updated model and
        // thinking level rather than reverting to stale SQLite values.
        let reopened = try await Fixture(rootDir: fixture.rootDir, baseURL: stub.baseURL)
        let listed = try await reopened.apiClient.listRecentWorkspaceSessionSummaries()
        let summary = try #require(listed.first { $0.id == sessionId })
        #expect(summary.model == alternateCanonical)
        #expect(summary.thinkingLevel == "high")

        let transcript = try #require(try await reopened.runtime.sessionTranscript(id: sessionId))
        #expect(transcript.summary.model == alternateCanonical)
        #expect(transcript.summary.thinkingLevel == "high")
        await reopened.closeRuntime()
    }

    @Test("Delete restores summary when index write fails so retry succeeds, and corrupt resume store is isolated")
    func deleteIndexFailureRestoresSummaryAndCorruptResumeIsIsolated() async throws {
        let stub = try AnthropicStubServer(responses: [])
        defer { stub.stop() }

        let fixture = try await Fixture(baseURL: stub.baseURL)
        defer { fixture.clearKeychainAndFiles() }

        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let session = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Retry Delete",
            engine: .durable
        ).session

        // Block atomic write to sessions.json by replacing it with a non-empty directory.
        let indexURL = fixture.storage.workspaceSessionsIndexURL(workspaceId: workspaceId)
        try FileManager.default.removeItem(at: indexURL)
        try FileManager.default.createDirectory(at: indexURL, withIntermediateDirectories: true)
        try Data("blocker".utf8).write(to: indexURL.appendingPathComponent("lock"))

        var deleteFailed = false
        do {
            _ = try await fixture.runtime.deleteSession(id: session.id)
        } catch {
            deleteFailed = true
        }
        #expect(deleteFailed)
        // Summary MUST still be present in memory so the delete can be retried.
        #expect(try await fixture.runtime.sessionSummary(id: session.id) != nil)

        // Remove the blocker directory and retry delete: must succeed cleanly.
        try FileManager.default.removeItem(at: indexURL)
        #expect(try await fixture.runtime.deleteSession(id: session.id) == true)
        #expect(try await fixture.runtime.sessionSummary(id: session.id) == nil)

        // Corrupt interrupted session: one unreadable SQLite file with wasRunning=true must NOT
        // prevent prepare() from settling or break subsequent requests.
        let corruptId = "\(workspaceId)-corrupt1"
        let corruptSQLite = fixture.storage.sessionStoreURL(workspaceId: workspaceId, sessionId: corruptId)
        try FileManager.default.createDirectory(at: corruptSQLite.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not-a-valid-sqlite-database".utf8).write(to: corruptSQLite)
        let now = Date().timeIntervalSince1970
        let corruptIndex = """
        {"sessions":[{"conversationId":1,"cost":0,"createdAt":\(now),"id":"\(corruptId)","lastActivity":\(now),"messageCount":0,"model":"anthropic/\(Self.defaultModelId)","tokens":{"cacheRead":0,"cacheWrite":0,"input":0,"output":0},"wasRunning":true}]}
        """
        await fixture.closeRuntime()
        try Data(corruptIndex.utf8).write(to: indexURL, options: .atomic)

        let reopened = try await Fixture(rootDir: fixture.rootDir, baseURL: stub.baseURL)
        // Health and session listing succeed and the corrupt session is cleared to ready.
        #expect(try await reopened.apiClient.health())
        let summaries = try await reopened.apiClient.listRecentWorkspaceSessionSummaries()
        let corruptSummary = try #require(summaries.first { $0.id == corruptId })
        #expect(corruptSummary.status == .ready)
        await reopened.closeRuntime()
    }

    @Test("An idle close in flight holds back a reopen and a delete of the same session until its store is closed")
    func idleCloseSerializesReopenAndDelete() async throws {
        let stub = try AnthropicStubServer(responses: [])
        defer { stub.stop() }
        let gate = RuntimeCallGate()
        let fixture = try await Fixture(baseURL: stub.baseURL, gate: gate)
        defer { fixture.clearKeychainAndFiles() }

        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let sessionId = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Close Race",
            engine: .durable
        ).session.id
        #expect(try await fixture.runtime.attach(sessionId: sessionId, socketId: "test", generation: 1, frame: #"{"type":"attach"}"#) != nil)
        let storeDir = fixture.storage.sessionStoreDirectoryURL(workspaceId: workspaceId, sessionId: sessionId)
        #expect(FileManager.default.fileExists(atPath: storeDir.path))

        // Backing out and straight back in: the reopen waits for the idle close to finish.
        let firstClose = gate.hold("close")
        let detach = Task { await fixture.runtime.detach(sessionId: sessionId, socketId: "test") }
        #expect(await firstClose.entered.wait())
        let reattach = Task { try await fixture.runtime.attach(sessionId: sessionId, socketId: "test", generation: 1, frame: #"{"type":"attach"}"#) }
        let reopenedDuringClose = await Self.waitUntil(timeout: .seconds(1)) {
            gate.calls.filter { $0 == "open" }.count > 1
        }
        #expect(!reopenedDuringClose, "reopen started a second store connection mid-close: \(gate.calls)")
        firstClose.release.signal()
        await detach.value
        #expect(try await reattach.value != nil)
        let calls = gate.calls
        let released = try #require(calls.firstIndex(of: "close released"))
        #expect(calls.lastIndex(of: "open").map { $0 > released } == true, "\(calls)")
        #expect(await fixture.runtime.openSessionIdsForTesting() == [sessionId])

        // Backing out and straight to delete: the store is removed only after the idle close.
        let secondClose = gate.hold("close")
        let detachAgain = Task { await fixture.runtime.detach(sessionId: sessionId, socketId: "test") }
        #expect(await secondClose.entered.wait())
        let delete = Task { try await fixture.runtime.deleteSession(id: sessionId) }
        let removedDuringClose = await Self.waitUntil(timeout: .seconds(1)) {
            !FileManager.default.fileExists(atPath: storeDir.path)
        }
        #expect(!removedDuringClose, "delete removed the store while its connection was still closing")
        secondClose.release.signal()
        await detachAgain.value
        #expect(try await delete.value)
        #expect(!FileManager.default.fileExists(atPath: storeDir.path))
        #expect(await fixture.runtime.openSessionIdsForTesting().isEmpty)
        await fixture.closeRuntime()
    }

    @Test("Configure, a failed attach and a configure during the first open never leak an open store or a stale model")
    func configureAndAttachKeepTheOpenStoreLifecycle() async throws {
        let stub = try AnthropicStubServer(responses: [])
        defer { stub.stop() }
        let gate = RuntimeCallGate()
        let fixture = try await Fixture(baseURL: stub.baseURL, gate: gate)
        defer { fixture.clearKeychainAndFiles() }
        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let alternate = try #require(try PiDeviceCatalog.anthropicModels().first { $0.id != Self.defaultModelId })
        let alternateCanonical = "anthropic/\(alternate.id)"

        // A detach while a configure holds the session: the configure closes the idle store when it ends.
        let configured = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Configure",
            engine: .durable
        ).session.id
        #expect(try await fixture.runtime.attach(sessionId: configured, socketId: "test", generation: 1, frame: #"{"type":"attach"}"#) != nil)
        let configureHeld = gate.hold("configure")
        let setModel = Task { try await fixture.runtime.setModel(sessionId: configured, model: alternateCanonical) }
        #expect(await configureHeld.entered.wait())
        await fixture.runtime.detach(sessionId: configured, socketId: "test")
        configureHeld.release.signal()
        _ = try await setModel.value
        #expect(await fixture.runtime.openSessionIdsForTesting().isEmpty)

        // A failed attach leaves the session detached, so a later read closes its store again.
        let unreadable = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Unreadable",
            engine: .durable
        ).session.id
        let unreadableStore = fixture.storage.sessionStoreURL(workspaceId: workspaceId, sessionId: unreadable)
        try FileManager.default.createDirectory(
            at: unreadableStore.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("not-a-valid-sqlite-database".utf8).write(to: unreadableStore)
        await #expect(throws: (any Error).self) { try await fixture.runtime.attach(sessionId: unreadable, socketId: "test", generation: 1, frame: #"{"type":"attach"}"#) }
        try FileManager.default.removeItem(at: unreadableStore.deletingLastPathComponent())
        #expect(try await fixture.runtime.sessionTranscript(id: unreadable) != nil)
        #expect(await fixture.runtime.openSessionIdsForTesting().isEmpty)

        // A model change while a brand-new session's first open is in flight survives that open.
        let fresh = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Fresh",
            engine: .durable
        ).session.id
        let openHeld = gate.hold("open")
        let attach = Task { try await fixture.runtime.attach(sessionId: fresh, socketId: "test", generation: 1, frame: #"{"type":"attach"}"#) }
        #expect(await openHeld.entered.wait())
        let freshSetModel = Task { try await fixture.runtime.setModel(sessionId: fresh, model: alternateCanonical) }
        // Give a set_model that does not wait for the open the chance to finish first.
        _ = await Self.waitUntil(timeout: .milliseconds(500)) {
            (try? await fixture.runtime.sessionSummary(id: fresh))?.model == alternateCanonical
        }
        openHeld.release.signal()
        #expect(try await attach.value != nil)
        _ = try await freshSetModel.value
        #expect(try await fixture.runtime.sessionSummary(id: fresh)?.model == alternateCanonical)
        await fixture.closeRuntime()
    }

    @Test("Deleting a workspace refuses new sessions in it at once and closes it in the runtime")
    func deleteWorkspaceRefusesInterleavedWritesAndClosesRuntimeWorkspace() async throws {
        let stub = try AnthropicStubServer(responses: [])
        defer { stub.stop() }
        let gate = RuntimeCallGate()
        let fixture = try await Fixture(baseURL: stub.baseURL, gate: gate)
        defer { fixture.clearKeychainAndFiles() }

        let workspace = try await fixture.apiClient.createWorkspace(CreateWorkspaceRequest(name: "Doomed"))
        let sessionId = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspace.id,
            name: "Open",
            engine: .durable
        ).session.id
        #expect(try await fixture.runtime.attach(sessionId: sessionId, socketId: "test", generation: 1, frame: #"{"type":"attach"}"#) != nil)
        let storeDir = fixture.storage.workspaceStoreDirectoryURL(workspaceId: workspace.id)
        let base = "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)"

        // Hold the delete while it closes the open session, and create a session in the workspace meanwhile.
        let closeHeld = gate.hold("close")
        let workspaceURL = try #require(URL(string: "\(base)/workspaces/\(workspace.id)"))
        let delete = Task {
            await fixture.server.handleHTTP(DeviceHostHTTPRequest(method: "DELETE", url: workspaceURL, headers: [:], body: nil))
        }
        #expect(await closeHeld.entered.wait())
        let created = await fixture.server.handleHTTP(DeviceHostHTTPRequest(
            method: "POST",
            url: try #require(URL(string: "\(base)/workspaces/\(workspace.id)/sessions")),
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"name":"Late"}"#.utf8)
        ))
        #expect(created.statusCode == 404)
        closeHeld.release.signal()
        #expect(await delete.value.statusCode == 200)

        #expect(!FileManager.default.fileExists(atPath: storeDir.path))
        #expect(try await fixture.runtime.listSessions(workspaceId: workspace.id).isEmpty)
        // The runtime no longer knows the workspace, so nothing writes its session index back.
        await #expect(throws: (any Error).self) {
            try await fixture.runtime.createSession(workspaceId: workspace.id, name: nil, model: nil)
        }
        #expect(!FileManager.default.fileExists(atPath: storeDir.path))
        await fixture.closeRuntime()
    }

    @Test("Workspace instructions reach new and open sessions' model requests")
    func workspaceInstructionsReachModelRequests() async throws {
        let stub = try AnthropicStubServer(responses: try ["First reply.", "Second reply."].enumerated().map { index, text in
            .sse(try AnthropicSSE.text(messageId: "msg_instr_\(index)", model: Self.defaultModelId, chunks: [text]), chunkDelayMs: 2)
        })
        defer { stub.stop() }
        let fixture = try await Fixture(baseURL: stub.baseURL)
        defer { fixture.clearKeychainAndFiles() }
        try fixture.credentialStore.save(.apiKey(Self.stubKey), for: "anthropic")
        let workspaceId = DeviceHostIdentity.defaultWorkspaceId

        // Saved instructions open with the next session.
        _ = try await fixture.apiClient.updateWorkspace(
            id: workspaceId,
            UpdateWorkspaceRequest(systemPrompt: .string("Answer like a pirate."), systemPromptMode: .append)
        )
        let sessionId = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Instructions",
            prompt: "One",
            engine: .durable
        ).session.id
        let firstDone = await Self.waitUntil(timeout: .seconds(15)) {
            (try? await fixture.runtime.sessionSummary(id: sessionId))?.lastMessage == "First reply."
        }
        #expect(firstDone)

        // A change reaches a session that is already open from its next request.
        #expect(try await fixture.runtime.attach(sessionId: sessionId, socketId: "test", generation: 1, frame: #"{"type":"attach"}"#) != nil)
        _ = try await fixture.apiClient.updateWorkspace(
            id: workspaceId,
            UpdateWorkspaceRequest(systemPrompt: .string("Answer in French."), systemPromptMode: .append)
        )
        try await fixture.runtime.prompt(sessionId: sessionId, text: "Two", requestId: "instr-2")
        let secondDone = await Self.waitUntil(timeout: .seconds(15)) {
            (try? await fixture.runtime.sessionSummary(id: sessionId))?.lastMessage == "Second reply."
        }
        #expect(secondDone)

        let bodies = stub.requests.map { String(decoding: $0.body, as: UTF8.self) }
        #expect(bodies.count == 2)
        #expect(bodies.first?.contains("Answer like a pirate.") == true)
        #expect(bodies.last?.contains("Answer in French.") == true, "\(bodies.last ?? "")")
        await fixture.closeRuntime()
    }

    @Test("A codemode script's nested calls reach the host's entries and frames in the server's protocol shape")
    func codemodeNestedCallsReachTheTimeline() async throws {
        let script = """
        await tools.write({ path: "notes.txt", content: "from a script" });
        const text = await tools.read({ path: "notes.txt" });
        return text.toUpperCase();
        """
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.toolUse(
                messageId: "msg_codemode_1",
                model: Self.defaultModelId,
                toolCallId: "toolu_codemode",
                toolName: "codemode",
                input: ["code": script]
            ), chunkDelayMs: 2),
            .sse(try AnthropicSSE.text(
                messageId: "msg_codemode_2",
                model: Self.defaultModelId,
                chunks: ["Script done."]
            ), chunkDelayMs: 2),
        ])
        defer { stub.stop() }

        let fixture = try await Fixture(baseURL: stub.baseURL, codemodeLimits: CodemodeLimits())
        defer { fixture.clearKeychainAndFiles() }
        try fixture.credentialStore.save(.apiKey(Self.stubKey), for: "anthropic")

        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let created = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Codemode",
            engine: .durable
        )
        let sessionId = created.session.id
        let socketURL = try #require(URL(
            string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(sessionId)/stream"
        ))
        let frames = DeviceHostFrameLog()
        let socketId = UUID()
        #expect(await fixture.server.connectWebSocket(id: socketId, url: socketURL) { frames.append($0) })
        await fixture.server.receiveWebSocketText(id: socketId, text: #"{"type":"attach","requestId":"a-1"}"#)
        await fixture.server.receiveWebSocketText(
            id: socketId,
            text: #"{"type":"prompt","requestId":"p-1","message":"Use a script"}"#
        )

        let finished = await Self.waitUntil(timeout: .seconds(30)) {
            let summary = try? await fixture.runtime.sessionSummary(id: sessionId)
            return summary?.lastMessage == "Script done." && summary?.status.isRunning == false
        }
        #expect(finished, "frames: \(frames.frames)")

        let folder = try #require(await fixture.server.workspaceFolderURL(for: workspaceId))
        #expect(try String(contentsOf: folder.appendingPathComponent("notes.txt"), encoding: .utf8) == "from a script")

        // The committed result carries `toolResult.nestedCalls` with `<callId>/c<n>` ids, as the server sends it.
        let transcript = try #require(try await fixture.runtime.sessionTranscript(id: sessionId))
        let result = try #require(transcript.entries.first { $0.kind == "pi.tool-result" })
        #expect(Self.text(of: result).contains("FROM A SCRIPT"), "\(result)")
        let calls = try #require(result.toolResult?.nestedCalls?.calls)
        #expect(calls.map(\.id) == ["toolu_codemode/c1", "toolu_codemode/c2"])
        #expect(calls.map(\.name) == ["write", "read"])
        #expect(calls.allSatisfy { $0.status == "ok" })
        #expect(result.toolResult?.outputAvailability?.complete == true)
        #expect(result.toolResult?.outputPresentation?.statusHeader?.contains("Script") == true)
        let callEntry = try #require(transcript.entries.first { $0.toolCalls?["toolu_codemode"] != nil })
        #expect(callEntry.toolCalls?["toolu_codemode"]?.inputPresentation?.fields["code"]?.language == "javascript")

        // The same calls went out to the attached client, in the conversation stream's next frame.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let sentCalls = await Self.waitUntil(timeout: .seconds(5)) {
            let sent = frames.frames.map { String(decoding: (try? encoder.encode($0)) ?? Data(), as: UTF8.self) }.joined()
            return sent.contains("toolu_codemode/c1") && sent.contains("toolu_codemode/c2") && sent.contains("nestedCalls")
        }
        #expect(sentCalls, "frames: \(frames.frames)")

        if let shotDir = ProcessInfo.processInfo.environment["OPPI_REVIEW_SHOT_DIR"], !shotDir.isEmpty {
            let server = DeviceHostIdentity.pairedServer(deviceModel: "iPhone")
            let connection = ServerConnection()
            let apiFactory = fixture.transport.configure(connection, for: server.credentials)
            _ = await connection.route.configureForUse(
                credentials: server.credentials,
                apiClientFactory: apiFactory ?? { APIClient(environment: $0, availabilityObserver: $1) },
                serverInfoBootstrap: { try await $0.serverInfo(bootstrapDeadline: $1) }
            )
            connection.sessionStore.upsert(created.session)
            let chat = ChatViewController(sessionId: sessionId, connection: connection, navigation: SceneNavigation())
            let stack = UINavigationController(rootViewController: chat)
            let window = makeSceneWindow()
            window.traitOverrides.appRootEnvironment = makeTestAppRoot()
            window.rootViewController = stack
            window.makeKeyAndVisible()
            defer {
                hideTestWindow(window)
                chat.sessionManager.cleanup()
                connection.disconnectSession()
            }
            _ = await Self.waitUntil(timeout: .seconds(10)) {
                window.layoutIfNeeded()
                return chat.reducer.items.contains { item in
                    if case .toolCall(_, let tool, _, _, _, _, _) = item { return tool == "codemode" }
                    return false
                }
            }
            chat.reducer.applyExtensionToolsExpanded(true)
            try await Task.sleep(for: .milliseconds(400))
            window.layoutIfNeeded()
            try Self.writeWindowScreenshot(window, toDirectory: shotDir, filename: "codemode-chat.png")
        }
        await fixture.closeRuntime()
    }

    @Test("Suspending a running codemode session for background resumes from its journal on foreground without re-running completed calls, and the open chat follows the resumed run")
    func codemodeBackgroundSuspendResumesFromJournal() async throws {
        let script = """
        await tools.write({ path: "step1.txt", content: "first-life" });
        await tools.write({ path: "step1.done", content: "1" });
        let primes = 0;
        for (let n = 2; n < 150000; n++) {
          let prime = true;
          for (let d = 2; d * d <= n; d++) if (n % d === 0) { prime = false; break; }
          if (prime) primes++;
        }
        const step2 = await tools.read({ path: "step2.txt" });
        return "replayed:" + step2.trim() + ":" + primes;
        """
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.toolUse(
                messageId: "msg_bg_1",
                model: Self.defaultModelId,
                toolCallId: "toolu_bg_cm",
                toolName: "codemode",
                input: ["code": script]
            ), chunkDelayMs: 2),
            .sse(try AnthropicSSE.text(
                messageId: "msg_bg_2",
                model: Self.defaultModelId,
                chunks: ["Resumed from background."]
            ), chunkDelayMs: 2),
        ])
        defer { stub.stop() }

        let fixture = try await Fixture(
            baseURL: stub.baseURL,
            codemodeLimits: CodemodeLimits(memoryLimitBytes: 16 * 1024 * 1024, computeBudget: .seconds(120))
        )
        defer { fixture.clearKeychainAndFiles() }
        try fixture.credentialStore.save(.apiKey(Self.stubKey), for: "anthropic")

        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let folder = try #require(await fixture.server.workspaceFolderURL(for: workspaceId))
        try "second-life\n".write(to: folder.appendingPathComponent("step2.txt"), atomically: true, encoding: .utf8)

        let created = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Background Codemode",
            engine: .durable
        )
        let sessionId = created.session.id

        // The chat is open on the session over the app's own in-process socket.
        let deviceServer = DeviceHostIdentity.makePairedServer()
        let store = ServerStore(loadServers: { .init(records: [], unreadableIds: []) }, saveServer: { _, _ in })
        store.load()
        let transport = fixture.transport
        let coordinator = ConnectionCoordinator(
            serverStore: store,
            deviceHost: DeviceHostProvision(server: deviceServer, makeTransport: { transport }, isEnabled: { true })
        )
        let connection = await coordinator.ensureConnectionReady(for: deviceServer)
        await connection.refreshWorkspaceAndSessionLists(force: true)
        connection.sessionStore.upsert(created.session)
        let reducer = TimelineReducer()
        let adapter = IOSChatSessionRuntimeAdapter()
        adapter.bind(connection: connection, sessionStore: connection.sessionStore)
        let manager = ChatSessionManager(
            sessionId: sessionId,
            workspaceIdHint: workspaceId,
            historyPort: adapter,
            focusedStreamPort: adapter,
            effectsStatePort: adapter,
            reducer: reducer,
            coalescer: DeltaCoalescer()
        )
        manager.ensureConnected()
        defer { manager.cleanup() }
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            manager.entryState == .streaming && manager.conversationStream?.replica.conversationId != nil
        })
        try await connection.sendPrompt("Run script", sessionIdOverride: sessionId)

        let step1URL = folder.appendingPathComponent("step1.txt")
        let step1DoneURL = folder.appendingPathComponent("step1.done")
        let wroteStep1 = await Self.waitUntil(timeout: .seconds(20)) {
            FileManager.default.fileExists(atPath: step1DoneURL.path)
        }
        #expect(wroteStep1, "script did not complete step1.txt before suspend")

        let stopped = await fixture.runtime.suspendCodemodeSessions()
        #expect(stopped == 1)
        // Mutate step1.txt so any re-execution of the write tool on resume would overwrite it.
        try "kept-across-replay".write(to: step1URL, atomically: true, encoding: .utf8)

        await fixture.runtime.resumeSuspendedSessions()

        let finished = await Self.waitUntil(timeout: .seconds(30)) {
            let summary = try? await fixture.runtime.sessionSummary(id: sessionId)
            return summary?.lastMessage == "Resumed from background." && summary?.status.isRunning == false
        }
        #expect(finished)
        #expect(try String(contentsOf: step1URL, encoding: .utf8) == "kept-across-replay")
        let transcript = try #require(try await fixture.runtime.sessionTranscript(id: sessionId))
        let result = try #require(transcript.entries.first { $0.kind == "pi.tool-result" })
        #expect(Self.text(of: result).contains("replayed:second-life"), "\(result)")

        // The suspend closed the chat's socket with its runtime; the chat reconnected, attached again from its
        // cursor, and its timeline shows what the resumed run answered.
        let followed = await waitForMainActorCondition(timeout: .seconds(15)) {
            reducer.items.contains { item in
                if case .assistantMessage(_, let text, _) = item { return text.contains("Resumed from background.") }
                return false
            } && !manager.isBusy
        }
        #expect(followed, "the open chat did not follow the resumed run: \(reducer.items)")
        await fixture.closeRuntime()
    }

    @Test("Foreground return during codemode suspend teardown waits for teardown before reopening and resuming")
    func codemodeForegroundReturnDuringSuspendTearDownWaitsAndResumes() async throws {
        let script = """
        await tools.write({ path: "step1.txt", content: "first-life" });
        await tools.write({ path: "step1.done", content: "1" });
        let primes = 0;
        for (let n = 2; n < 150000; n++) {
          let prime = true;
          for (let d = 2; d * d <= n; d++) if (n % d === 0) { prime = false; break; }
          if (prime) primes++;
        }
        const step2 = await tools.read({ path: "step2.txt" });
        return "replayed:" + step2.trim() + ":" + primes;
        """
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.toolUse(
                messageId: "msg_bg_race_1",
                model: Self.defaultModelId,
                toolCallId: "toolu_bg_race_cm",
                toolName: "codemode",
                input: ["code": script]
            ), chunkDelayMs: 2),
            .sse(try AnthropicSSE.text(
                messageId: "msg_bg_race_2",
                model: Self.defaultModelId,
                chunks: ["Resumed after mid-teardown foreground."]
            ), chunkDelayMs: 2),
        ])
        defer { stub.stop() }

        let gate = RuntimeCallGate()
        let fixture = try await Fixture(
            baseURL: stub.baseURL,
            gate: gate,
            codemodeLimits: CodemodeLimits(memoryLimitBytes: 16 * 1024 * 1024, computeBudget: .seconds(120))
        )
        defer { fixture.clearKeychainAndFiles() }
        try fixture.credentialStore.save(.apiKey(Self.stubKey), for: "anthropic")

        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let folder = try #require(await fixture.server.workspaceFolderURL(for: workspaceId))
        try "second-life\n".write(to: folder.appendingPathComponent("step2.txt"), atomically: true, encoding: .utf8)

        let created = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Background Codemode Race",
            engine: .durable
        )
        let sessionId = created.session.id
        let socketURL = try #require(URL(
            string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(sessionId)/stream"
        ))
        let socketId = UUID()
        #expect(await fixture.server.connectWebSocket(id: socketId, url: socketURL) { _ in })
        await fixture.server.receiveWebSocketText(id: socketId, text: #"{"type":"attach","requestId":"a-bg-race"}"#)
        await fixture.server.receiveWebSocketText(
            id: socketId,
            text: #"{"type":"prompt","requestId":"p-bg-race","message":"Run script"}"#
        )

        let step1URL = folder.appendingPathComponent("step1.txt")
        let step1DoneURL = folder.appendingPathComponent("step1.done")
        let wroteStep1 = await Self.waitUntil(timeout: .seconds(20)) {
            FileManager.default.fileExists(atPath: step1DoneURL.path)
        }
        #expect(wroteStep1, "script did not complete step1.txt before suspend")

        // Hold suspend teardown mid-flight and simulate returning to the foreground right then.
        let tearDownHeld = gate.hold("tearDown")
        let suspend = Task { await fixture.runtime.suspendCodemodeSessions() }
        #expect(await tearDownHeld.entered.wait())

        try "kept-across-replay".write(to: step1URL, atomically: true, encoding: .utf8)
        let resume = Task { await fixture.runtime.resumeSuspendedSessions() }

        // Resume must see the session in suspendedSessions and wait on closingSessionTasks instead
        // of opening a second runtime on the same store while teardown is still running.
        let reopenedDuringTearDown = await Self.waitUntil(timeout: .milliseconds(250)) {
            gate.calls.filter { $0 == "open" }.count > 1
        }
        #expect(!reopenedDuringTearDown, "resume opened a second runtime mid-teardown: \(gate.calls)")

        tearDownHeld.release.signal()
        #expect(await suspend.value == 1)
        await resume.value

        let calls = gate.calls
        let released = try #require(calls.firstIndex(of: "tearDown released"), "\(calls)")
        #expect(calls.lastIndex(of: "open").map { $0 > released } == true, "\(calls)")

        let finished = await Self.waitUntil(timeout: .seconds(30)) {
            let summary = try? await fixture.runtime.sessionSummary(id: sessionId)
            return summary?.lastMessage == "Resumed after mid-teardown foreground." && summary?.status.isRunning == false
        }
        #expect(finished)
        #expect(try String(contentsOf: step1URL, encoding: .utf8) == "kept-across-replay")
        let transcript = try #require(try await fixture.runtime.sessionTranscript(id: sessionId))
        let result = try #require(transcript.entries.first { $0.kind == "pi.tool-result" })
        #expect(Self.text(of: result).contains("replayed:second-life"), "\(result)")
        await fixture.closeRuntime()
    }

    @Test("Two sockets on one session: a re-attach mid-run drops its earlier stream's late frames and starts with its snapshot, and a detach mid-run ends only that socket's stream")
    func twoSocketsOnOneSessionMidRun() async throws {
        let words = (0..<120).map { "word\($0) " }
        let answer = words.joined()
        // The answer streams to word 39, then waits for `midway`; it streams to word 109, then waits for `ending`.
        // Chunks 0 and 1 are `message_start` and `content_block_start`.
        let midway = DispatchSemaphore(value: 0)
        let ending = DispatchSemaphore(value: 0)
        let stub = try AnthropicStubServer(responses: [
            .sse(
                try AnthropicSSE.text(messageId: "msg_two_sockets", model: Self.defaultModelId, chunks: words),
                chunkDelayMs: 20,
                holds: [2 + 40: midway, 2 + 110: ending]
            ),
        ])
        defer { stub.stop() }
        let gate = RuntimeCallGate()
        let fixture = try await Fixture(baseURL: stub.baseURL, gate: gate)
        defer { fixture.clearKeychainAndFiles() }
        try fixture.credentialStore.save(.apiKey(Self.stubKey), for: "anthropic")

        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let created = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "Two Sockets",
            engine: .durable
        )
        let sessionId = created.session.id
        let url = try #require(URL(
            string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(sessionId)/stream"
        ))
        let socketA = UUID()
        let socketB = UUID()
        let framesA = DeviceHostFrameLog()
        let framesB = DeviceHostFrameLog()
        #expect(await fixture.server.connectWebSocket(id: socketA, url: url) { framesA.append($0) })
        #expect(await fixture.server.connectWebSocket(id: socketB, url: url) { framesB.append($0) })
        await fixture.server.receiveWebSocketText(id: socketA, text: #"{"type":"attach","requestId":"a-1"}"#)
        await fixture.server.receiveWebSocketText(id: socketB, text: #"{"type":"attach","requestId":"b-1"}"#)
        await fixture.server.receiveWebSocketText(
            id: socketA,
            text: #"{"type":"prompt","requestId":"p-1","message":"Stream a while"}"#
        )

        // Both streams follow the answer as it streams.
        #expect(await Self.waitUntil(timeout: .seconds(20)) {
            Self.liveUpdates(framesA.frames) >= 1 && Self.liveUpdates(framesB.frames) >= 1
        }, "A: \(framesA.frames.count) frames, B: \(framesB.frames.count) frames")

        // B attaches again; the runtime holds that attach while the answer streams on, to A and to B's earlier stream.
        let held = gate.hold("attach")
        let reattachedFrom = framesB.frames.count
        let reattach = Task { await fixture.server.receiveWebSocketText(id: socketB, text: #"{"type":"attach","requestId":"b-2"}"#) }
        #expect(await held.entered.wait())
        let streamedToA = Self.liveUpdates(framesA.frames)
        midway.signal()
        #expect(await Self.waitUntil(timeout: .seconds(10)) { Self.liveUpdates(framesA.frames) >= streamedToA + 2 })
        held.release.signal()
        await reattach.value

        // The answer reaches its second hold, and A has followed it there.
        #expect(await Self.waitUntil(timeout: .seconds(10)) {
            (try? Self.liveText(Self.replica(Self.conversationFrames(framesA.frames))))?.contains("word109") == true
        })

        // B's new stream starts with its snapshot, and a client applying every frame after it follows the same
        // answer: each step of its running answer is a prefix of the full one, with no word repeated.
        let streamB = {
            let frames = Self.conversationFrames(Array(framesB.frames[reattachedFrom...]))
            let start = frames.firstIndex { if case .snapshot = $0 { true } else { false } }
            return start.map { Array(frames[$0...]) } ?? []
        }
        #expect(await Self.waitUntil(timeout: .seconds(10)) {
            (try? Self.liveText(Self.replica(streamB())))?.contains("word109") == true
        }, "\(streamB())")
        var replicaB = ConversationReplica()
        for frame in streamB() {
            try replicaB.apply(frame)
            let live = Self.liveText(replicaB)
            #expect(live.map(answer.hasPrefix) ?? true, "B's answer after its snapshot: \(live ?? "")")
        }
        #expect(replicaB.entries.contains { Self.text(of: $0) == "Stream a while" })

        // B detaches while the answer still streams: its stream ends, A's goes on, and both hear the run settle.
        await fixture.server.receiveWebSocketText(id: socketB, text: #"{"type":"detach","requestId":"b-3"}"#)
        let detachedFrom = framesB.frames.count
        #expect(try await fixture.runtime.sessionSummary(id: sessionId)?.status.isRunning == true)
        ending.signal()
        let finished = await Self.waitUntil(timeout: .seconds(30)) {
            framesA.frames.contains { $0.objectValue?["type"]?.stringValue == "agent_settled" }
                && framesB.frames.contains { $0.objectValue?["type"]?.stringValue == "agent_settled" }
        }
        #expect(finished)
        let late = Array(framesB.frames[detachedFrom...])
        #expect(Self.conversationFrames(late).isEmpty, "B got conversation frames after its detach: \(late)")

        // The committed answer follows the settle within the stream's pacing.
        #expect(await Self.waitUntil(timeout: .seconds(5)) {
            Self.conversationFrames(framesA.frames).contains { frame in
                guard case .update(let update) = frame else { return false }
                return update.entries?.contains { Self.text(of: $0).contains("word119") } == true
            }
        })
        var replicaA = ConversationReplica()
        for frame in Self.conversationFrames(framesA.frames) { try replicaA.apply(frame) }
        #expect(replicaA.entries.contains { Self.text(of: $0).contains("word0 word1") && Self.text(of: $0).contains("word119") })
        await fixture.closeRuntime()
    }

    /// The conversation stream frames among a socket's frames, in order.
    private static func conversationFrames(_ frames: [JSONValue]) -> [ConversationStreamServerMessage] {
        frames.compactMap { frame in
            guard let type = frame.objectValue?["type"]?.stringValue, type == "snapshot" || type == "update",
                  let data = try? JSONEncoder().encode(frame) else { return nil }
            return try? JSONDecoder().decode(ConversationStreamServerMessage.self, from: data)
        }
    }

    /// A client's copy after applying `frames` in order.
    private static func replica(_ frames: [ConversationStreamServerMessage]) throws -> ConversationReplica {
        var replica = ConversationReplica()
        for frame in frames { try replica.apply(frame) }
        return replica
    }

    /// The running answer's text (`pi.live`), when one is streaming.
    private static func liveText(_ replica: ConversationReplica) -> String? {
        guard let content = replica.docs["pi.live"]?.objectValue?["generation"]?.objectValue?["message"]?
            .objectValue?["content"]?.arrayValue else { return nil }
        return content.compactMap { block -> String? in
            guard let object = block.objectValue, object["type"]?.stringValue == "text" else { return nil }
            return object["text"]?.stringValue
        }.joined()
    }

    /// Updates that changed the running answer (`pi.live`).
    private static func liveUpdates(_ frames: [JSONValue]) -> Int {
        frames.filter { frame in
            frame.objectValue?["type"]?.stringValue == "update" && frame.objectValue?["docs"]?.objectValue?["pi.live"] != nil
        }.count
    }

    @Test("Codemode speed test screen completes and passes OOM check on iOS Simulator")
    func codemodeSpeedTestPassesOnSimulator() async throws {
        let controller = CodemodeSpeedTestViewController()
        let stack = UINavigationController(rootViewController: controller)
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = makeTestAppRoot()
        window.rootViewController = stack
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        window.layoutIfNeeded()
        controller.run()

        let finished = await Self.waitUntil(timeout: .seconds(30)) {
            controller.report != nil
        }
        #expect(finished, "speed test did not finish")
        let report = try #require(controller.report)
        print(report.text)
        let oomLine = try #require(report.lines.first { $0.name.contains("out of memory") }, "\(report.text)")
        #expect(oomLine.passed == true, "\(report.text)")
        #expect(report.lines.contains { $0.name == "Footprint after the VM exits" }, "\(report.text)")

        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        if let wasmIndex = report.lines.firstIndex(where: { $0.name == "WebAssembly" }),
           let cell = controller.collectionView.cellForItem(at: IndexPath(item: wasmIndex, section: 1)) as? UICollectionViewListCell,
           let content = cell.contentConfiguration as? UIListContentConfiguration {
            #expect(content.secondaryText == "available")
        }
        if let shotDir = ProcessInfo.processInfo.environment["OPPI_REVIEW_SHOT_DIR"], !shotDir.isEmpty {
            try Self.writeWindowScreenshot(window, toDirectory: shotDir, filename: "codemode-speed-test.png")
        }
    }

    private static func writeWindowScreenshot(_ window: UIWindow, toDirectory shotDir: String, filename: String) throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds, format: format)
        let image = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let dirURL = URL(fileURLWithPath: shotDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let png = try #require(image.pngData())
        try png.write(to: dirURL.appendingPathComponent(filename))
    }

    @Test("OpenRouter model runs a tool-call turn through DeviceHostServer and PiDeviceSessionRuntime")
    func openRouterSessionRunsToolCallTurnThroughDeviceHost() async throws {
        let modelId = "~deepseek/deepseek-flash-latest"
        let openRouterKey = "sk-or-v1-stub-device-host-key"
        let expectedText = "hi\n"
        let stub = try AnthropicStubServer(responses: [
            .sse(try OpenAICompletionsSSE.toolCall(
                completionId: "chatcmpl_host_1",
                model: modelId,
                toolCallId: "call_host_write",
                toolName: "write",
                arguments: ["path": "hello.txt", "content": expectedText]
            ), chunkDelayMs: 2),
            .sse(try OpenAICompletionsSSE.text(
                completionId: "chatcmpl_host_2",
                model: modelId,
                chunks: ["Wrote hello.txt."]
            ), chunkDelayMs: 2),
        ])
        defer { stub.stop() }

        let fixture = try await Fixture(baseURL: stub.baseURL)
        defer { fixture.clearKeychainAndFiles() }
        try fixture.credentialStore.save(.apiKey(openRouterKey), for: "openrouter")

        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let created = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "OpenRouter Turn",
            model: "openrouter/\(modelId)",
            prompt: "Write hello.txt containing hi",
            engine: .durable
        )
        #expect(created.session.model == "openrouter/\(modelId)")

        let finished = await Self.waitUntil(timeout: .seconds(15)) {
            let summary = try? await fixture.runtime.sessionSummary(id: created.session.id)
            return summary?.lastMessage == "Wrote hello.txt." && summary?.status.isRunning == false
        }
        #expect(finished)

        let workspaceFolder = try #require(await fixture.server.workspaceFolderURL(for: workspaceId))
        let written = try String(contentsOf: workspaceFolder.appendingPathComponent("hello.txt"), encoding: .utf8)
        #expect(written == expectedText)

        #expect(stub.requests.count == 2)
        #expect(stub.requests[0].path.hasSuffix("/chat/completions"))
        #expect(stub.requests[0].headers["authorization"] == "Bearer \(openRouterKey)")
        await fixture.closeRuntime()
    }

    @Test("Adds a custom endpoint via APIClient, probes /models, lists it, and runs a tool turn")
    func customEndpointProbeRegisterAndToolTurnThroughDeviceHost() async throws {
        let modelId = "qwen4-35b-a3b"
        let stub = try AnthropicStubServer(responses: [
            .json(status: 200, statusText: "OK", body: #"{"data":[{"id":"qwen4-35b-a3b"}]}"#),
            .sse(try OpenAICompletionsSSE.toolCall(
                completionId: "chatcmpl_ep_1",
                model: modelId,
                toolCallId: "call_ep_write_1",
                toolName: "write",
                arguments: ["path": "omlx.txt", "content": "from custom endpoint"]
            ), chunkDelayMs: 2),
            .sse(try OpenAICompletionsSSE.text(
                completionId: "chatcmpl_ep_2",
                model: modelId,
                chunks: ["Saved omlx.txt."]
            ), chunkDelayMs: 2),
        ])
        defer { stub.stop() }

        let fixture = try await Fixture(baseURL: stub.baseURL)
        defer { fixture.clearKeychainAndFiles() }

        let endpointBaseURL = "\(stub.baseURL)/v1"
        let probed = try await fixture.apiClient.probeModelEndpoint(
            ProbeModelEndpointRequest(api: .openAICompletions, baseUrl: endpointBaseURL)
        )
        #expect(probed.modelIds == [modelId])
        #expect(probed.destination == ModelDestination(kind: .network, name: "127.0.0.1"))

        let saved = try await fixture.apiClient.putModelEndpoint(
            id: "studio-omlx",
            request: PutModelEndpointRequest(
                name: "Studio oMLX",
                api: .openAICompletions,
                baseUrl: endpointBaseURL,
                models: [ModelEndpointModel(id: modelId, name: "Qwen4 35B A3B")],
                compat: ["maxTokensField": .string("max_tokens")]
            )
        )
        #expect(saved.id == "studio-omlx")
        #expect(saved.destination == ModelDestination(kind: .network, name: "127.0.0.1"))

        // Model appears in /models with no API key stored.
        let models = try await fixture.apiClient.listModels()
        let listed = try #require(models.first { $0.id == "studio-omlx/\(modelId)" })
        #expect(listed.destination == ModelDestination(kind: .network, name: "127.0.0.1"))

        // Run a real Pi session turn on the custom endpoint.
        let workspaceId = DeviceHostIdentity.defaultWorkspaceId
        let created = try await fixture.apiClient.createWorkspaceSession(
            workspaceId: workspaceId,
            name: "oMLX Turn",
            model: "studio-omlx/\(modelId)",
            prompt: "Write omlx.txt",
            engine: .durable
        )
        let finished = await Self.waitUntil(timeout: .seconds(15)) {
            let summary = try? await fixture.runtime.sessionSummary(id: created.session.id)
            return summary?.lastMessage == "Saved omlx.txt." && summary?.status.isRunning == false
        }
        #expect(finished)

        let workspaceFolder = try #require(await fixture.server.workspaceFolderURL(for: workspaceId))
        let written = try String(contentsOf: workspaceFolder.appendingPathComponent("omlx.txt"), encoding: .utf8)
        #expect(written == "from custom endpoint")

        #expect(stub.requests.count == 3)
        #expect(stub.requests[0].path == "/v1/models")
        #expect(stub.requests[1].path == "/v1/chat/completions")
        await fixture.closeRuntime()
    }

    private static func waitUntil(
        timeout: Duration,
        condition: @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return await condition()
    }

    private static func text(of entry: ConversationEntryView) -> String {
        guard let message = entry.model?.first?.objectValue else { return "" }
        switch message["content"] {
        case .string(let text):
            return text
        case .array(let blocks):
            return blocks.compactMap { block -> String? in
                guard let object = block.objectValue,
                      object["type"]?.stringValue == "text" else { return nil }
                return object["text"]?.stringValue
            }.joined()
        default:
            return ""
        }
    }
}
