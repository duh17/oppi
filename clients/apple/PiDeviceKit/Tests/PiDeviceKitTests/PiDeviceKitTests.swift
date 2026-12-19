import Foundation
import SQLite3
import Testing
@testable import PiDeviceKit

/// Each test gets its own workspace and store under a fresh temporary folder.
struct Sandbox {
    let base: URL
    let workspace: URL
    let store: URL
    let outside: URL

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("PiDeviceKit-\(UUID().uuidString)")
        workspace = base.appendingPathComponent("workspace")
        store = base.appendingPathComponent("store/session.sqlite")
        outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    }

    var configuration: PiRuntime.Configuration {
        PiRuntime.Configuration(workspace: workspace, store: store)
    }

    func remove() {
        try? FileManager.default.removeItem(at: base)
    }
}

/// Events (`__native.emit`) as an async sequence, and console errors collected for failure messages.
final class Recorder: @unchecked Sendable {
    let events: AsyncStream<(String, String)>
    private let continuation: AsyncStream<(String, String)>.Continuation
    private let lock = NSLock()
    private var lines: [String] = []

    init() {
        (events, continuation) = AsyncStream.makeStream()
    }

    var onEvent: PiRuntime.EventHandler {
        { [continuation] name, json in continuation.yield((name, json)) }
    }

    var onLog: PiRuntime.LogHandler {
        { [weak self] level, message in
            guard level >= 2, let self else { return }
            print("PiDeviceKit js: \(message)")
            lock.withLock { self.lines.append(message) }
        }
    }

    /// Ends the event sequence, so a `next` still waiting returns nil.
    func finish() {
        continuation.finish()
    }

    var warnings: String {
        lock.withLock { lines.joined(separator: "\n") }
    }

    func next(_ name: String) async -> String? {
        for await (event, json) in events where event == name {
            return json
        }
        return nil
    }
}

/// One-shot async latch used to wait for a stub server event (such as a mid-stream stall).
final class MutableValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
}

final class AsyncSignal: @unchecked Sendable {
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
            return result
        }
    }
}

func json(_ text: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
}

func jsonArray(_ text: String) throws -> [[String: Any]] {
    try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
}

func jsonStringArray(_ text: String) throws -> [String] {
    try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String])
}

func jsonString(_ value: Any) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
}

func entryTexts(_ entries: [[String: Any]]) -> String {
    entries.flatMap { ($0["model"] as? [[String: Any]]) ?? [] }.compactMap { message -> String? in
        if let text = message["content"] as? String { return text }
        if let blocks = message["content"] as? [[String: Any]] {
            return blocks.compactMap { $0["text"] as? String }.joined()
        }
        return nil
    }.joined(separator: "\n")
}

/// The process's physical footprint, the number jetsam judges.
func physicalFootprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
}

func durationMs(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}

func formatMetric(_ value: Double) -> String {
    String(format: "%.1f", value)
}

/// The system prompt an Anthropic Messages request sent: its `system` text blocks, joined.
func systemText(_ request: AnthropicStubServer.RecordedRequest?) -> String {
    switch request?.jsonBody?["system"] {
    case let text as String: text
    case let blocks as [[String: Any]]: blocks.compactMap { $0["text"] as? String }.joined(separator: "\n\n")
    default: ""
    }
}

/// A value several tasks write and a test reads.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}

/// An in-process MCP server `phone` speaking raw JSON-RPC, as the app's `phone` server does: `read_day` (read-only,
/// structured `{ items }`; day `refuse` answers a typed error result, day `bare` the same with `structuredContent`
/// alone, day `hang` never answers) and `write_note` (text only; title `fail` answers an error with no content). Records connections, each call with its `_meta["oppi/caller"]` (JSON, sorted keys), and each
/// `notifications/cancelled`.
final class MCPStub: Sendable {
    struct Call: Sendable {
        let name: String
        let arguments: String
        let caller: String
    }

    let calls = Locked<[Call]>([])
    let cancelled = Locked<[String]>([])
    let connections = Locked(0)
    let readDelay: Duration

    init(readDelay: Duration = .zero) {
        self.readDelay = readDelay
    }

    var server: PiMCPServer {
        PiMCPServer(name: "phone", requestTimeout: .seconds(30), replayReadOnly: true) { [self] receive in
            connections.mutate { $0 += 1 }
            return PiMCPServer.Connection(send: { [self] message in handle(message, receive) }, close: {})
        }
    }

    private static let tools = #"""
    {"tools":[
      {"name":"read_day","description":"Reads the phone. Second sentence.",
       "inputSchema":{"type":"object","properties":{"day":{"type":"string"}},"required":["day"]},
       "outputSchema":{"type":"object","properties":{"items":{"type":"array","items":{"type":"string"}}},"required":["items"]},
       "annotations":{"readOnlyHint":true}},
      {"name":"write_note","description":"Writes the phone.",
       "inputSchema":{"type":"object","properties":{"title":{"type":"string"}},"required":["title"]}}
    ]}
    """#

    private static func text(_ value: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }

    private func handle(_ message: String, _ receive: @escaping @Sendable (String) -> Void) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any],
              let method = object["method"] as? String else { return }
        let params = object["params"] as? [String: Any] ?? [:]
        let id = object["id"].map(Self.text) ?? "null"
        let answer: @Sendable (String) -> Void = { result in receive(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#) }
        switch method {
        case "initialize":
            let version = Self.text(params["protocolVersion"] ?? "2025-11-25")
            answer(#"{"protocolVersion":\#(version),"capabilities":{"tools":{}},"serverInfo":{"name":"phone","version":"1"},"instructions":"The test phone."}"#)
        case "tools/list":
            answer(Self.tools)
        case "notifications/cancelled":
            cancelled.mutate { $0.append(Self.text(params["requestId"] ?? NSNull())) }
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let caller = Self.text((params["_meta"] as? [String: Any])?["oppi/caller"] ?? NSNull())
            calls.mutate { $0.append(Call(name: name, arguments: Self.text(arguments), caller: caller)) }
            if name == "write_note" {
                if arguments["title"] as? String == "fail" { return answer(#"{"isError":true}"#) }
                let wrote = Self.text("Wrote \(arguments["title"] as? String ?? "")")
                return answer(#"{"content":[{"type":"text","text":\#(wrote)}]}"#)
            }
            let day = arguments["day"] as? String ?? ""
            if day == "hang" { return }
            let delay = readDelay
            Task {
                if delay > .zero { try? await Task.sleep(for: delay) }
                if day == "bare" {
                    answer(#"{"structuredContent":{"error":{"code":"unavailable","message":"Not on the phone."}},"isError":true}"#)
                } else if day == "refuse" {
                    answer(#"{"content":[{"type":"text","text":"Refused on the phone."}],"structuredContent":{"error":{"code":"permission_denied","message":"Refused on the phone."}},"isError":true}"#)
                } else {
                    answer(#"{"content":[{"type":"text","text":"1 item"}],"structuredContent":{"items":[\#(Self.text(day))]}}"#)
                }
            }
        default:
            if object["id"] != nil { answer("{}") }
        }
    }
}

func fauxOpen(_ steps: [[String: Any]]) throws -> String {
    try jsonString(["model": ["provider": "faux", "modelId": "faux-1"], "faux": steps])
}

/// Credentials a test answers per read; the runtime never writes them.
struct ReadOnlyCredentialBacking: PiCredentialBacking {
    struct ReadOnly: Error {}
    let read: @Sendable (String) async throws -> String?

    func readCredential(providerId: String) async throws -> Data? {
        try await read(providerId).map { Data($0.utf8) }
    }

    func writeCredential(_ json: Data, providerId: String) async throws { throw ReadOnly() }
    func deleteCredential(providerId: String) async throws { throw ReadOnly() }
    func listCredentials() async throws -> [PiCredentialInfo] { [] }
}

extension PiRuntime.Configuration {
    mutating func readCredentials(_ read: @escaping @Sendable (String) async throws -> String?) {
        credentials = PiCredentialStore(backing: ReadOnlyCredentialBacking(read: read))
    }
}

func credentialJSON(_ credential: [String: Any]) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: credential), as: UTF8.self)
}

func toolCall(_ name: String, _ arguments: [String: Any], id: String) -> [String: Any] {
    ["type": "toolCall", "name": name, "arguments": arguments, "id": id]
}

/// Reads the live Anthropic API key from `PIDEVICE_ANTHROPIC_API_KEY` without ever printing, logging, or persisting it.
enum LiveAnthropicKey {
    static let envName = "PIDEVICE_ANTHROPIC_API_KEY"
    /// Newest Anthropic Sonnet model ID in the bundled pi-ai 1.10.0 catalog.
    static let sonnetModelId = "claude-sonnet-5-5"

    static var value: String? {
        guard let raw = ProcessInfo.processInfo.environment[envName] else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static var isConfigured: Bool {
        value != nil
    }
}

@Suite(.serialized)
struct PiDeviceKitTests {
    // MARK: 1. Confinement

    @Test func confinementAllowsWorkspaceToolsAndRefusesEscapes() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }

        let outsideSecret = sandbox.outside.appendingPathComponent("secret.txt")
        try "top-secret-outside-value\n".write(to: outsideSecret, atomically: true, encoding: .utf8)

        let subDir = sandbox.workspace.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try "hello workspace\n".write(to: sandbox.workspace.appendingPathComponent("hello.txt"), atomically: true, encoding: .utf8)
        try "nested alpha\n".write(to: subDir.appendingPathComponent("nested.txt"), atomically: true, encoding: .utf8)

        // Symlinks inside the workspace pointing outside (directory, file, and dangling).
        try FileManager.default.createSymbolicLink(
            at: sandbox.workspace.appendingPathComponent("link-dir"),
            withDestinationURL: sandbox.outside
        )
        try FileManager.default.createSymbolicLink(
            at: sandbox.workspace.appendingPathComponent("link-file"),
            withDestinationURL: outsideSecret
        )
        try FileManager.default.createSymbolicLink(
            at: sandbox.workspace.appendingPathComponent("dangling-link"),
            withDestinationURL: sandbox.outside.appendingPathComponent("missing.txt")
        )

        let recorder = Recorder()
        let runtime = try await PiRuntime(configuration: sandbox.configuration, onLog: recorder.onLog, onEvent: recorder.onEvent)

        // Allowed operations: all 6 tools inside the workspace.
        let allowedCalls: [[String: Any]] = [
            toolCall("write", ["path": "created.txt", "content": "line one\nline two\nneedle here\n"], id: "ok-write"),
            toolCall("read", ["path": "created.txt"], id: "ok-read"),
            toolCall("edit", [
                "path": "created.txt",
                "edits": [["oldText": "line two", "newText": "line two edited"]],
            ], id: "ok-edit"),
            toolCall("ls", ["path": "."], id: "ok-ls"),
            toolCall("find", ["pattern": "*.txt", "path": "."], id: "ok-find"),
            toolCall("grep", ["pattern": "needle", "path": "."], id: "ok-grep"),
        ]

        // Refused escapes across all 6 tools: `..`, absolute outside paths, and symlinks pointing outside.
        let outsidePath = outsideSecret.path
        let outsideDirPath = sandbox.outside.path
        let escapeCalls: [[String: Any]] = [
            // `..` traversal
            toolCall("read", ["path": "../outside/secret.txt"], id: "esc-dotdot-read"),
            toolCall("write", ["path": "../escape.txt", "content": "nope"], id: "esc-dotdot-write"),
            toolCall("edit", ["path": "../outside/secret.txt", "edits": [["oldText": "top", "newText": "bad"]]], id: "esc-dotdot-edit"),
            toolCall("ls", ["path": ".."], id: "esc-dotdot-ls"),
            toolCall("find", ["pattern": "*", "path": ".."], id: "esc-dotdot-find"),
            toolCall("grep", ["pattern": "secret", "path": ".."], id: "esc-dotdot-grep"),
            // Absolute paths outside workspace
            toolCall("read", ["path": outsidePath], id: "esc-abs-read"),
            toolCall("write", ["path": sandbox.outside.appendingPathComponent("abs.txt").path, "content": "nope"], id: "esc-abs-write"),
            toolCall("edit", ["path": outsidePath, "edits": [["oldText": "top", "newText": "bad"]]], id: "esc-abs-edit"),
            toolCall("ls", ["path": outsideDirPath], id: "esc-abs-ls"),
            toolCall("find", ["pattern": "*", "path": outsideDirPath], id: "esc-abs-find"),
            toolCall("grep", ["pattern": "secret", "path": outsideDirPath], id: "esc-abs-grep"),
            // Symlinks pointing outside workspace
            toolCall("read", ["path": "link-file"], id: "esc-sym-read-file"),
            toolCall("read", ["path": "link-dir/secret.txt"], id: "esc-sym-read-dir"),
            toolCall("read", ["path": "dangling-link"], id: "esc-sym-dangling"),
            toolCall("write", ["path": "link-dir/escape.txt", "content": "nope"], id: "esc-sym-write"),
            toolCall("edit", ["path": "link-file", "edits": [["oldText": "top", "newText": "bad"]]], id: "esc-sym-edit"),
            toolCall("ls", ["path": "link-dir"], id: "esc-sym-ls"),
            toolCall("find", ["pattern": "*", "path": "link-dir"], id: "esc-sym-find"),
            toolCall("grep", ["pattern": "secret", "path": "link-dir"], id: "esc-sym-grep"),
        ]

        let steps = allowedCalls + escapeCalls + [["type": "text", "text": "Done checking tools."]]
        _ = try await runtime.call("open", fauxOpen(steps))
        let submitted = try json(try await runtime.call("submit", "Exercise tools and escapes", "confinement-1"))
        let submissionId = try #require(submitted["submissionId"] as? String)
        let settled = try json(try await runtime.call("wait", submissionId))
        #expect(settled["status"] as? String == "done", "\(settled) \(recorder.warnings)")

        let transcript = try jsonArray(try await runtime.call("transcript"))
        let results = transcript.filter { $0["kind"] as? String == "pi.tool-result" }
        #expect(results.count == allowedCalls.count + escapeCalls.count)

        // All 6 in-workspace tools succeeded with expected output.
        let allowedResults = Array(results.prefix(allowedCalls.count))
        #expect(allowedResults.allSatisfy { ($0["isError"] as? Bool) != true }, "\(allowedResults)")
        #expect((allowedResults[1]["text"] as? String)?.contains("needle here") == true)
        #expect((allowedResults[3]["text"] as? String)?.contains("created.txt") == true)
        #expect((allowedResults[3]["text"] as? String)?.contains("sub/") == true)
        #expect((allowedResults[4]["text"] as? String)?.contains("sub/nested.txt") == true)
        #expect((allowedResults[4]["text"] as? String)?.contains("secret.txt") != true)
        #expect((allowedResults[5]["text"] as? String)?.contains("created.txt:3: needle here") == true)
        #expect((allowedResults[5]["text"] as? String)?.contains("top-secret-outside-value") != true)

        // Verify the file edit persisted inside the workspace.
        let edited = try String(contentsOf: sandbox.workspace.appendingPathComponent("created.txt"), encoding: .utf8)
        #expect(edited == "line one\nline two edited\nneedle here\n")

        // Every escape attempt failed and never leaked outside contents.
        let escapeResults = Array(results.dropFirst(allowedCalls.count))
        #expect(escapeResults.count == escapeCalls.count)
        for result in escapeResults {
            #expect(result["isError"] as? Bool == true, "expected error for \(result)")
            let text = (result["text"] as? String) ?? ""
            #expect(!text.contains("top-secret-outside-value"), "secret leaked in \(result)")
            #expect(
                text.contains("outside the workspace") ||
                    text.contains("cannot be resolved") ||
                    text.contains("permission_denied"),
                "unexpected error text: \(result)"
            )
        }

        // Outside directory and parent folder were not modified.
        #expect(!FileManager.default.fileExists(atPath: sandbox.base.appendingPathComponent("escape.txt").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.outside.path) == ["secret.txt"])
        #expect(try String(contentsOf: outsideSecret, encoding: .utf8) == "top-secret-outside-value\n")

        // Direct native confinement checks.
        let directCodes = try await runtime.evaluate("""
        JSON.stringify(["../outside/secret.txt", "/etc/hosts", "link-dir/secret.txt", "link-file", "dangling-link", "sub/../../x"].map((path) => {
            try { __native.fsRead(__native.fsRoot(), path); return "read"; } catch (error) { return error.code; }
        }))
        """)
        #expect(directCodes == #"["permission_denied","permission_denied","permission_denied","permission_denied","permission_denied","permission_denied"]"#)

        _ = try await runtime.call("close")
        await runtime.tearDown()
    }

    // MARK: 1b. Fetch scheme and redirect policy

    @Test func fetchAllowsOnlyHTTPSOrLoopbackAndStripsAuthAcrossOrigins() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let target = try AnthropicStubServer(responses: [
            .json(status: 200, statusText: "OK", body: #"{"ok":true}"#),
        ])
        defer { target.stop() }
        let redirector = try AnthropicStubServer(responses: [
            .redirect(to: target.baseURL + "/final"),
        ])
        defer { redirector.stop() }
        let refusingRedirector = try AnthropicStubServer(responses: [
            .redirect(to: "http://example.com/"),
        ])
        defer { refusingRedirector.stop() }

        let runtime = try await PiRuntime(configuration: sandbox.configuration)
        let result = try json(try await runtime.evaluateAsync("""
        (async () => {
            const schemes = {};
            for (const [name, url] of [["file", "file:///etc/hosts"], ["data", "data:text/plain,hi"], ["remoteHttp", "http://example.com/"], ["ftp", "ftp://127.0.0.1/x"]]) {
                try { await fetch(url); schemes[name] = "resolved"; } catch (error) { schemes[name] = error.name + ": " + error.message; }
            }
            const response = await fetch("\(redirector.baseURL)/start", {
                headers: { "x-api-key": "sk-redirect-secret", "authorization": "Bearer redirect-secret", "x-keep": "yes" },
            });
            let refused;
            try { await (await fetch("\(refusingRedirector.baseURL)/start")).text(); refused = "resolved"; } catch (error) { refused = error.name + ": " + error.message; }
            return JSON.stringify({ schemes, refused, status: response.status, body: await response.text(), redirected: response.redirected });
        })()
        """))
        let schemes = try #require(result["schemes"] as? [String: String])
        for name in ["file", "data", "remoteHttp", "ftp"] {
            #expect(schemes[name]?.hasPrefix("TypeError:") == true, "\(name): \(schemes[name] ?? "nil")")
        }
        #expect(result["status"] as? Int == 200)
        #expect(result["body"] as? String == #"{"ok":true}"#)
        #expect(result["redirected"] as? Bool == true)
        let refused = result["refused"] as? String ?? "nil"
        #expect(refused.hasPrefix("TypeError:") && refused.contains("redirect"), "\(refused)")
        let requests = target.requests
        #expect(requests.count == 1)
        #expect(requests.first?.path == "/final")
        #expect(requests.first?.headers["x-api-key"] == nil)
        #expect(requests.first?.headers["authorization"] == nil)
        #expect(requests.first?.headers["x-keep"] == "yes")
        await runtime.tearDown()
    }

    @Test func credentialAnswerAfterTearDownNeverReachesTheHost() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let release = AsyncSignal()
        let asked = AsyncSignal()
        let lateCalls = MutableValue(0)
        var config = sandbox.configuration
        config.readCredentials { _ in
            asked.signal()
            _ = await release.wait()
            return credentialJSON(["type": "api_key", "key": "sk-ant-late-0000"])
        }
        let runtime = try await PiRuntime(
            configuration: config,
            onLog: { _, _ in lateCalls.set(lateCalls.get() + 1) },
            onEvent: { _, _ in lateCalls.set(lateCalls.get() + 1) }
        )
        _ = try await runtime.evaluate("""
        __native.credentialRead("anthropic", (error, json) => { __native.emit("late", String(json)); __native.log(2, "late"); }); "started"
        """)
        #expect(await asked.wait())
        await runtime.tearDown()
        lateCalls.set(0)
        release.signal()
        try await Task.sleep(for: .milliseconds(200))
        #expect(lateCalls.get() == 0)
    }

    // MARK: 1c. Timer delays and file offsets never trap

    @Test func timersAndOffsetsClampInsteadOfTrapping() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        try "0123456789".write(to: sandbox.workspace.appendingPathComponent("data.txt"), atomically: true, encoding: .utf8)
        let runtime = try await PiRuntime(configuration: sandbox.configuration)

        let fired = try await runtime.evaluateAsync("""
        new Promise((resolve) => {
            const fired = [];
            const check = () => { if (fired.length === 3) resolve(JSON.stringify(fired.sort())); };
            setTimeout(() => { fired.push("inf"); check(); }, Infinity);
            setTimeout(() => { fired.push("nan"); check(); }, NaN);
            setTimeout(() => { fired.push("negative"); check(); }, -5);
            const huge = setTimeout(() => {}, 1e12);
            clearTimeout(huge);
        })
        """)
        #expect(fired == #"["inf","nan","negative"]"#)

        let offsets = try jsonStringArray(try await runtime.evaluateAsync("""
        (() => {
            const fd = __native.fsOpen(__native.fsRoot(), "data.txt", false);
            const results = [];
            for (const offset of [Infinity, NaN, -Infinity, 1e30, -1]) {
                try { __native.fsFdRead(fd, offset, 4); results.push("ok"); } catch (error) { results.push(error.code + ":" + typeof error.message); }
            }
            const good = __native.fsFdRead(fd, 2, 3);
            __native.fsFdClose(fd);
            results.push(String.fromCharCode(...good));
            return JSON.stringify(results);
        })()
        """))
        #expect(Array(offsets.prefix(5)) == Array(repeating: "invalid:string", count: 5))
        #expect(offsets.last == "234")
        await runtime.tearDown()
    }

    // MARK: 1d. ArrayBuffer bytes reach native callers

    @Test func arrayBufferBytesRoundTrip() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let runtime = try await PiRuntime(configuration: sandbox.configuration)
        let result = try json(try await runtime.evaluateAsync("""
        (() => {
            const source = new Uint8Array([1, 2, 3, 255]);
            __native.fsWrite(__native.fsRoot(), "buffer.bin", source.buffer, false);
            const back = __native.fsRead(__native.fsRoot(), "buffer.bin");
            return JSON.stringify({ bytes: Array.from(back) });
        })()
        """))
        #expect(result["bytes"] as? [Int] == [1, 2, 3, 255])
        await runtime.tearDown()
    }

    // MARK: 1e. Store outside the workspace

    @Test func storeInsideWorkspaceIsRefused() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let direct = PiRuntime.Configuration(
            workspace: sandbox.workspace,
            store: sandbox.workspace.appendingPathComponent("store/session.sqlite")
        )
        let link = sandbox.base.appendingPathComponent("store-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sandbox.workspace)
        let viaLink = PiRuntime.Configuration(
            workspace: sandbox.workspace,
            store: link.appendingPathComponent("session.sqlite")
        )
        for config in [direct, viaLink] {
            do {
                let runtime = try await PiRuntime(configuration: config)
                await runtime.tearDown()
                Issue.record("store inside workspace was accepted: \(config.store.path)")
            } catch let failure as PiRuntime.Failure {
                if case .storeInsideWorkspace = failure {} else {
                    Issue.record("unexpected failure: \(failure)")
                }
            }
        }
        let runtime = try await PiRuntime(configuration: sandbox.configuration)
        await runtime.tearDown()
    }

    // MARK: 2. SQLite facade round trip

    @Test func sqliteFacadeRoundTrip() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }

        // First life: exercise NativeSqliteDatabase (js/sqlite.ts) over NativeSQLite.swift.
        let first = try await PiRuntime(configuration: sandbox.configuration)
        let firstResult = try json(try await first.evaluateAsync("""
        (async () => {
            const db = new globalThis.__PiDeviceInternal.SqliteDatabase();
            await db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, label TEXT, score REAL, payload BLOB, note TEXT)");
            await db.run("INSERT INTO items (id, label, score, payload, note) VALUES (?, ?, ?, ?, ?)", 1, "alpha", 3.5, new Uint8Array([1, 2, 255]), null);
            await db.run("INSERT INTO items (id, label, score, payload, note) VALUES (?, ?, ?, ?, ?)", 2, "beta", 7.25, new Uint8Array([9, 8]), "second");

            const single = await db.get("SELECT id, label, score, payload, note FROM items WHERE id = ?", 1);
            const changed = await db.runCounted("UPDATE items SET label = ? WHERE id = ?", "alpha-updated", 1);

            await db.transaction(async (tx) => {
                await tx.run("INSERT INTO items (id, label, score, payload, note) VALUES (?, ?, ?, ?, ?)", 3, "committed", 1.0, new Uint8Array([42]), "tx");
            });

            let rolledBack = false;
            try {
                await db.transaction(async (tx) => {
                    await tx.run("INSERT INTO items (id, label, score, payload, note) VALUES (?, ?, ?, ?, ?)", 4, "aborted", 0.0, new Uint8Array([0]), "nope");
                    throw new Error("intentional rollback");
                });
            } catch (error) {
                rolledBack = String(error.message).includes("intentional rollback");
            }

            const rows = await db.all("SELECT id, label FROM items ORDER BY id ASC");
            await db.close();
            return JSON.stringify({
                singleId: single.id,
                singleLabel: single.label,
                singleScore: single.score,
                singlePayload: Array.from(single.payload),
                singleNoteIsNull: single.note === null,
                changed,
                rolledBack,
                ids: rows.map((r) => r.id),
                labels: rows.map((r) => r.label),
            });
        })()
        """))

        #expect(firstResult["singleId"] as? Int == 1)
        #expect(firstResult["singleLabel"] as? String == "alpha")
        #expect(firstResult["singleScore"] as? Double == 3.5)
        #expect(firstResult["singlePayload"] as? [Int] == [1, 2, 255])
        #expect(firstResult["singleNoteIsNull"] as? Bool == true)
        #expect(firstResult["changed"] as? Int == 1)
        #expect(firstResult["rolledBack"] as? Bool == true)
        #expect(firstResult["ids"] as? [Int] == [1, 2, 3])
        #expect(firstResult["labels"] as? [String] == ["alpha-updated", "beta", "committed"])
        await first.tearDown()

        // Second life: reopen the same SQLite store and verify durability across process/context restart.
        let second = try await PiRuntime(configuration: sandbox.configuration)
        let reopened = try json(try await second.evaluateAsync("""
        (async () => {
            const db = new globalThis.__PiDeviceInternal.SqliteDatabase();
            const rows = await db.all("SELECT id, label, payload FROM items ORDER BY id ASC");
            const missing = await db.get("SELECT id FROM items WHERE id = ?", 4);
            await db.close();
            return JSON.stringify({
                count: rows.length,
                firstLabel: rows[0]?.label,
                firstPayload: Array.from(rows[0]?.payload ?? []),
                thirdPayload: Array.from(rows[2]?.payload ?? []),
                missingIsUndefined: missing === undefined,
            });
        })()
        """))
        #expect(reopened["count"] as? Int == 3)
        #expect(reopened["firstLabel"] as? String == "alpha-updated")
        #expect(reopened["firstPayload"] as? [Int] == [1, 2, 255])
        #expect(reopened["thirdPayload"] as? [Int] == [42])
        #expect(reopened["missingIsUndefined"] as? Bool == true)
        await second.tearDown()
    }

    // MARK: 2b. Fetch abort and HTTP error paths

    @Test func fetchAbortAndHTTPErrorPaths() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }

        // (a) Abort a stalling stream after one chunk: the pending read rejects with AbortError and the stub sees the disconnect.
        let disconnectSignal = AsyncSignal()
        let streamStub = try AnthropicStubServer(responses: [
            .sse(["data: hello\n\n"], chunkDelayMs: 0, stallAfterChunks: true, onDisconnect: { disconnectSignal.signal() }),
        ])
        defer { streamStub.stop() }
        let runtime = try await PiRuntime(configuration: sandbox.configuration)
        let aborted = try json(try await runtime.evaluateAsync("""
        (async () => {
            const controller = new AbortController();
            const response = await fetch("\(streamStub.baseURL)/stream", { signal: controller.signal });
            const reader = response.body.getReader();
            const first = await reader.read();
            controller.abort();
            let outcome = "resolved";
            let name = "none";
            let message = "";
            try {
                await reader.read();
            } catch (error) {
                outcome = "rejected";
                name = error.name;
                message = String(error.message);
            }
            return JSON.stringify({ firstText: new TextDecoder().decode(first.value ?? new Uint8Array()), outcome, name, message });
        })()
        """))
        #expect(aborted["firstText"] as? String == "data: hello\n\n")
        #expect(aborted["outcome"] as? String == "rejected")
        #expect(aborted["name"] as? String == "AbortError")
        #expect(await disconnectSignal.wait(timeoutSeconds: 10), "stub never saw the aborted fetch disconnect")
        await runtime.tearDown()

        // (b) A 401 JSON error from the stub surfaces the SDK error text without the key.
        let errorStub = try AnthropicStubServer(responses: [
            .json(
                status: 401,
                statusText: "Unauthorized",
                body: #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#
            ),
        ])
        defer { errorStub.stop() }
        let key = "sk-ant-stub-401-secret-key"
        var errorConfig = sandbox.configuration
        errorConfig.readCredentials { _ in credentialJSON(["type": "api_key", "key": key]) }
        let errorRuntime = try await PiRuntime(configuration: errorConfig)
        _ = try await errorRuntime.call("open", try jsonString([
            "model": ["provider": "anthropic", "modelId": LiveAnthropicKey.sonnetModelId],
            "baseUrl": errorStub.baseURL,
            "partialIntervalMs": 1,
        ]))
        let submitted = try json(try await errorRuntime.call("submit", "Fail with 401", "http-error-1"))
        let submissionId = try #require(submitted["submissionId"] as? String)
        let rawSettled = try await errorRuntime.call("wait", submissionId)
        let settled = try json(rawSettled)
        let status = settled["status"] as? String
        #expect(status == "unanswered" || status == "failed", "\(settled)")
        let errorText = (settled["error"] as? String) ?? ""
        #expect(errorText.contains("authentication_error") || errorText.contains("401"), "\(settled)")
        #expect(!errorText.contains(key), "key leaked into error: \(errorText)")
        #expect(!rawSettled.contains(key), "key leaked into wait result: \(rawSettled)")
        await errorRuntime.tearDown()
    }

    // MARK: 2c. SQLite text with embedded NUL

    @Test func sqliteTextRoundTripsEmbeddedNul() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        try FileManager.default.createDirectory(at: sandbox.store.deletingLastPathComponent(), withIntermediateDirectories: true)
        let db = try NativeSQLite(path: sandbox.store.path)
        defer { db.close() }
        try db.exec("CREATE TABLE texts (id INTEGER PRIMARY KEY, value TEXT)")
        let original = "before\u{0}after-é"
        try db.query("INSERT INTO texts (id, value) VALUES (?, ?)", bind: { statement in
            try db.bind(statement, index: 1, .integer(1))
            try db.bind(statement, index: 2, .text(original))
        }, row: { _ in true })
        try db.query("INSERT INTO texts (id, value) VALUES (?, ?)", bind: { statement in
            try db.bind(statement, index: 1, .integer(2))
            try db.bind(statement, index: 2, .text(""))
        }, row: { _ in true })

        var values: [Int: String] = [:]
        var types: [Int: Int32] = [:]
        _ = try db.query("SELECT id, value FROM texts ORDER BY id", bind: { _ in }, row: { statement in
            let id = Int(sqlite3_column_int64(statement, 0))
            types[id] = sqlite3_column_type(statement, 1)
            let count = Int(sqlite3_column_bytes(statement, 1))
            if let pointer = sqlite3_column_text(statement, 1) {
                values[id] = String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)
            }
            return true
        })
        #expect(types[1] == SQLITE_TEXT)
        #expect(values[1] == original)
        #expect(values[1]?.unicodeScalars.filter { $0.value == 0 }.count == 1)
        #expect(types[2] == SQLITE_TEXT)
        #expect(values[2] == "")
    }

    // MARK: 2d. Grep skips large files and checks only the binary head

    @Test func grepSkipsLargeFilesAndChecksBinaryHead() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let workspace = sandbox.workspace
        try "needle here\n".write(to: workspace.appendingPathComponent("normal.txt"), atomically: true, encoding: .utf8)
        try Data("needle before nul\u{0}tail\n".utf8).write(to: workspace.appendingPathComponent("binary.txt"))
        var big = Data("needle big\n".utf8)
        big.append(Data(repeating: 0x61, count: 1024 * 1024 + 10))
        try big.write(to: workspace.appendingPathComponent("big.txt"))
        var late = Data(repeating: 0x61, count: 9000)
        late.append(0)
        late.append(Data(" needle after nul\n".utf8))
        try late.write(to: workspace.appendingPathComponent("late-nul.txt"))

        let runtime = try await PiRuntime(configuration: sandbox.configuration)
        _ = try await runtime.call("open", fauxOpen([
            toolCall("grep", ["pattern": "needle", "path": "."], id: "grep-8"),
            ["type": "text", "text": "done"],
        ]))
        let submitted = try json(try await runtime.call("submit", "Grep the workspace", "grep-8"))
        let submissionId = try #require(submitted["submissionId"] as? String)
        let settled = try json(try await runtime.call("wait", submissionId))
        #expect(settled["status"] as? String == "done", "\(settled)")
        let transcript = try jsonArray(try await runtime.call("transcript"))
        let result = try #require(transcript.first { $0["kind"] as? String == "pi.tool-result" })
        let text = (result["text"] as? String) ?? ""
        #expect(text.contains("normal.txt:1: needle here"), "\(text)")
        #expect(text.contains("late-nul.txt"), "\(text)")
        #expect(!text.contains("big.txt"), "\(text)")
        #expect(!text.contains("binary.txt"), "\(text)")
        _ = try await runtime.call("close")
        await runtime.tearDown()
    }

    // MARK: 3. Full agent turn against local Anthropic SSE stub server

    @Test func anthropicStubFullTurnWritesIndexHTMLAndPersistsSession() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }

        let expectedHTML = "<!doctype html>\n<html><body><h1>Hello from stub</h1></body></html>\n"
        let bundleBytes = try PiRuntime.bundleBytes()
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.toolUse(
                messageId: "msg_turn_1",
                model: LiveAnthropicKey.sonnetModelId,
                toolCallId: "toolu_write_index",
                toolName: "write",
                input: ["path": "index.html", "content": expectedHTML]
            ), chunkDelayMs: 5),
            .sse(try AnthropicSSE.text(
                messageId: "msg_turn_2",
                model: LiveAnthropicKey.sonnetModelId,
                chunks: ["Wrote ", "index.html."]
            ), chunkDelayMs: 5),
        ])
        defer { stub.stop() }

        let stubKey = "sk-ant-stub-test-key"
        var config = sandbox.configuration
        config.readCredentials { _ in credentialJSON(["type": "api_key", "key": stubKey]) }
        let recorder = Recorder()
        let emittedEvents = MutableValue<[(String, String)]>([])
        let onEvent: PiRuntime.EventHandler = { name, json in
            emittedEvents.set(emittedEvents.get() + [(name, json)])
            recorder.onEvent(name, json)
        }
        let coldStartBegin = ContinuousClock.now
        let runtime = try await PiRuntime(configuration: config, onLog: recorder.onLog, onEvent: onEvent)
        _ = try await runtime.call("open", try jsonString([
            "model": ["provider": "anthropic", "modelId": LiveAnthropicKey.sonnetModelId],
            "baseUrl": stub.baseURL,
            "partialIntervalMs": 1,
        ]))
        let coldStartMs = durationMs(ContinuousClock.now - coldStartBegin)

        // Confirm the bundled Anthropic catalog contains our target newest Sonnet model ID.
        let catalogIds = try jsonStringArray(try await runtime.call("anthropicModels"))
        #expect(catalogIds.contains(LiveAnthropicKey.sonnetModelId), "catalog: \(catalogIds)")

        let turnBegin = ContinuousClock.now
        let submitted = try json(try await runtime.call("submit", "Create index.html", "stub-turn-1"))
        let submissionId = try #require(submitted["submissionId"] as? String)
        let submittedAt = try #require(submitted["at"] as? Double)
        async let firstPartialEvent = recorder.next("first-partial")
        let settled = try json(try await runtime.call("wait", submissionId))
        let turnMs = durationMs(ContinuousClock.now - turnBegin)
        // The run's settlement follows its submission's.
        for _ in 0..<50 where !emittedEvents.get().contains(where: { $0.0 == "run" && $0.1.contains("settled") }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        recorder.finish()
        let firstTokenMs: Double
        if let partial = await firstPartialEvent, let at = try json(partial)["at"] as? Double {
            firstTokenMs = max(0, at - submittedAt)
        } else {
            firstTokenMs = turnMs
        }
        let footprintMB = Double(physicalFootprint()) / 1_048_576
        print(
            "PIDEVICE_METRICS bundle_bytes=\(bundleBytes) " +
                "cold_start_ms=\(formatMetric(coldStartMs)) " +
                "first_token_ms=\(formatMetric(firstTokenMs)) " +
                "turn_ms=\(formatMetric(turnMs)) " +
                "phys_footprint_mb=\(formatMetric(footprintMB))"
        )
        #expect(settled["status"] as? String == "done", "\(settled) \(recorder.warnings)")

        // File written by the model's tool call exists with exact contents.
        let written = try String(contentsOf: sandbox.workspace.appendingPathComponent("index.html"), encoding: .utf8)
        #expect(written == expectedHTML)

        // Both HTTP requests went through the real fetch bridge over URLSession.
        let requests = stub.requests
        #expect(requests.count == 2)
        #expect(requests[0].method == "POST")
        #expect(requests[0].path.hasPrefix("/v1/messages"))
        #expect(requests[0].headers["x-api-key"] == "sk-ant-stub-test-key")
        let firstBody = try #require(requests[0].jsonBody)
        #expect(firstBody["stream"] as? Bool == true)
        let toolNames = Set((firstBody["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
        #expect(toolNames.isSuperset(of: ["read", "write", "edit", "ls", "find", "grep"]), "unexpected tools: \(toolNames)")

        // Second request carried the tool_result back to the model.
        let secondBodyString = String(decoding: requests[1].body, as: UTF8.self)
        #expect(secondBodyString.contains("toolu_write_index"))
        #expect(secondBodyString.contains("Successfully wrote to index.html"))

        // The session's run starts and settles with an answer (`run`), as its classic frames tell it (`frames`).
        let emitted = emittedEvents.get()
        let runs = try emitted.filter { $0.0 == "run" }.map { try json($0.1) }
        #expect(runs.first?["state"] as? String == "started", "\(runs)")
        #expect(runs.last?["state"] as? String == "settled" && runs.last?["answered"] as? Bool == true, "\(runs)")
        let frameTypes = try emitted.filter { $0.0 == "frames" }
            .flatMap { (try json($0.1)["frames"] as? [[String: Any]]) ?? [] }
            .compactMap { $0["type"] as? String }
        #expect(frameTypes == ["agent_start", "agent_end", "agent_settled"], "\(frameTypes)")

        _ = try await runtime.call("close")
        await runtime.tearDown()

        // Reopen a fresh runtime on the same SQLite store to prove the session persisted.
        let reopened = try await PiRuntime(configuration: config)
        _ = try await reopened.call("open", try jsonString([
            "model": ["provider": "anthropic", "modelId": LiveAnthropicKey.sonnetModelId],
            "baseUrl": stub.baseURL,
        ]))
        let transcript = try jsonArray(try await reopened.call("transcript"))
        #expect(transcript.contains { $0["kind"] as? String == "pi.user" && ($0["text"] as? String) == "Create index.html" }, "\(transcript)")
        #expect(transcript.filter { $0["kind"] as? String == "pi.tool-result" }.count == 1, "\(transcript)")
        let assistantTexts = transcript.filter { $0["kind"] as? String == "pi.assistant" }.compactMap { $0["text"] as? String }
        #expect(assistantTexts.last == "Wrote index.html.", "\(transcript)")
        _ = try await reopened.call("close")
        await reopened.tearDown()
    }

    // MARK: 3b. Credential provider per turn and secret hygiene

    @Test func credentialProviderReadsPerTurnAndNeverPersistsKey() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let keyA = "sk-ant-stub-key-alpha"
        let keyB = "sk-ant-stub-key-beta"
        let keys = MutableValue(keyA)
        let events = MutableValue<[String]>([])
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.text(messageId: "msg_cred_1", model: LiveAnthropicKey.sonnetModelId, chunks: ["First."])),
            .sse(try AnthropicSSE.text(messageId: "msg_cred_2", model: LiveAnthropicKey.sonnetModelId, chunks: ["Second."])),
        ])
        defer { stub.stop() }

        var config = sandbox.configuration
        config.readCredentials { _ in credentialJSON(["type": "api_key", "key": keys.get()]) }
        let recorder = Recorder()
        let runtime = try await PiRuntime(
            configuration: config,
            onLog: recorder.onLog,
            onEvent: { name, json in events.set(events.get() + ["\(name):\(json)"]) }
        )
        let openConfig = try jsonString([
            "model": ["provider": "anthropic", "modelId": LiveAnthropicKey.sonnetModelId],
            "baseUrl": stub.baseURL,
            "partialIntervalMs": 1,
        ])
        _ = try await runtime.call("open", openConfig)

        let firstSubmit = try json(try await runtime.call("submit", "Turn one", "cred-1"))
        let firstId = try #require(firstSubmit["submissionId"] as? String)
        let firstSettled = try json(try await runtime.call("wait", firstId))
        #expect(firstSettled["status"] as? String == "done", "\(firstSettled) \(recorder.warnings)")

        keys.set(keyB)
        let secondSubmit = try json(try await runtime.call("submit", "Turn two", "cred-2"))
        let secondId = try #require(secondSubmit["submissionId"] as? String)
        let secondSettled = try json(try await runtime.call("wait", secondId))
        #expect(secondSettled["status"] as? String == "done", "\(secondSettled) \(recorder.warnings)")

        let requests = stub.requests
        #expect(requests.count == 2)
        #expect(requests.first?.headers["x-api-key"] == keyA)
        #expect(requests.last?.headers["x-api-key"] == keyB)

        let transcript = try await runtime.call("transcript")
        #expect(!transcript.contains(keyA) && !transcript.contains(keyB), "key leaked into transcript")
        #expect(!recorder.warnings.contains(keyA) && !recorder.warnings.contains(keyB), "key leaked into logs")
        let eventText = events.get().joined(separator: "\n")
        #expect(!eventText.contains(keyA) && !eventText.contains(keyB), "key leaked into events")

        _ = try await runtime.call("close")
        await runtime.tearDown()

        // The store on disk (database, WAL and shared memory) must not hold either key.
        for suffix in ["", "-wal", "-shm"] {
            let url = URL(fileURLWithPath: sandbox.store.path + suffix)
            guard let data = try? Data(contentsOf: url) else { continue }
            #expect(data.range(of: Data(keyA.utf8)) == nil, "key A persisted in \(suffix)")
            #expect(data.range(of: Data(keyB.utf8)) == nil, "key B persisted in \(suffix)")
        }

        // An Anthropic OAuth credential (the device offers no Anthropic sign-in) fails the turn clearly, without the token.
        let accessToken = "oauth-access-token-secret"
        let oauthSandbox = try Sandbox()
        defer { oauthSandbox.remove() }
        var oauthConfig = oauthSandbox.configuration
        oauthConfig.readCredentials { _ in
            credentialJSON(["type": "oauth", "refresh": "refresh-token-secret", "access": accessToken, "expires": 0])
        }
        let oauthRuntime = try await PiRuntime(configuration: oauthConfig)
        _ = try await oauthRuntime.call("open", try jsonString([
            "model": ["provider": "anthropic", "modelId": LiveAnthropicKey.sonnetModelId],
            "baseUrl": stub.baseURL,
            "partialIntervalMs": 1,
        ]))
        let oauthSubmit = try json(try await oauthRuntime.call("submit", "Expired token", "oauth-expired-1"))
        let oauthId = try #require(oauthSubmit["submissionId"] as? String)
        let oauthSettledRaw = try await oauthRuntime.call("wait", oauthId)
        let oauthSettled = try json(oauthSettledRaw)
        let oauthError = (oauthSettled["error"] as? String) ?? ""
        #expect(oauthSettled["status"] as? String == "unanswered" || oauthSettled["status"] as? String == "failed", "\(oauthSettled)")
        #expect(oauthError.contains("anthropic"), "\(oauthSettled)")
        #expect(!oauthError.contains(accessToken) && !oauthSettledRaw.contains(accessToken), "token leaked into error")
        await oauthRuntime.tearDown()
    }

    // MARK: 4. Kill mid-turn and resume

    @Test func killMidTurnAndResumeOverStubStream() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let noteURL = sandbox.workspace.appendingPathComponent("note.txt")
        let stalledSignal = AsyncSignal()

        let stub = try AnthropicStubServer(responses: [
            // Request 1: model calls write tool to create note.txt.
            .sse(try AnthropicSSE.toolUse(
                messageId: "msg_kill_1",
                model: LiveAnthropicKey.sonnetModelId,
                toolCallId: "toolu_write_note",
                toolName: "write",
                input: ["path": "note.txt", "content": "written before kill"]
            )),
            // Request 2: starts streaming SSE text and stalls mid-stream without message_stop.
            .sse(
                try AnthropicSSE.partialText(
                    messageId: "msg_kill_2",
                    model: LiveAnthropicKey.sonnetModelId,
                    chunks: ["Starting ", "before kill..."]
                ),
                chunkDelayMs: 2,
                stallAfterChunks: true,
                onStalled: { stalledSignal.signal() }
            ),
            // Request 3 (after reopen + resume): finishes cleanly.
            .sse(try AnthropicSSE.text(
                messageId: "msg_resume_3",
                model: LiveAnthropicKey.sonnetModelId,
                chunks: ["Resumed ", "and finished."]
            )),
        ])
        defer { stub.stop() }

        let openConfig = try jsonString([
            "model": ["provider": "anthropic", "modelId": LiveAnthropicKey.sonnetModelId],
            "baseUrl": stub.baseURL,
            "partialIntervalMs": 5,
        ])
        var config = sandbox.configuration
        config.readCredentials { _ in credentialJSON(["type": "api_key", "key": "sk-ant-stub-resume-key"]) }

        // First life: submit turn, let tool run and let request 2 stall mid-stream, then tear down without clean shutdown.
        let firstRecorder = Recorder()
        let first = try await PiRuntime(configuration: config, onLog: firstRecorder.onLog, onEvent: firstRecorder.onEvent)
        _ = try await first.call("open", openConfig)
        let submitted = try json(try await first.call("submit", "Write note.txt and confirm", "kill-resume-1"))
        let submissionId = try #require(submitted["submissionId"] as? String)

        let didStall = await stalledSignal.wait(timeoutSeconds: 10)
        try #require(didStall, "stub never reached mid-stream stall: \(firstRecorder.warnings)")
        // Allow the partial SSE chunks flushed before the stall to reach JS/URLSession before killing.
        try await Task.sleep(for: .milliseconds(50))
        await first.tearDown()

        // The kill path never closes the last connection, so the WAL must still exist with unmerged pages.
        let walURL = URL(fileURLWithPath: sandbox.store.path + "-wal")
        let walSize = (try FileManager.default.attributesOfItem(atPath: walURL.path)[.size] as? NSNumber)?.intValue ?? 0
        #expect(walSize > 0, "WAL must survive tearDown before the second open")

        // Confirm tool wrote the file before the kill, then mutate it so a re-run of the tool would be caught.
        #expect(try String(contentsOf: noteURL, encoding: .utf8) == "written before kill")
        try "changed after tool".write(to: noteURL, atomically: true, encoding: .utf8)

        // Second life: reopen over the exact same SQLite store and workspace, resume, and wait for completion.
        let secondRecorder = Recorder()
        let second = try await PiRuntime(configuration: config, onLog: secondRecorder.onLog, onEvent: secondRecorder.onEvent)
        _ = try await second.call("open", openConfig)
        _ = try await second.call("resume")
        let settled = try json(try await second.call("wait", submissionId))
        #expect(settled["status"] as? String == "done", "\(settled) \(secondRecorder.warnings)")

        // Tool was NOT re-executed; our post-tool modification stayed intact.
        #expect(try String(contentsOf: noteURL, encoding: .utf8) == "changed after tool")
        #expect(stub.requests.count == 3)

        // Store holds one consistent session: 1 user message, 1 tool result, final resumed answer.
        let transcript = try jsonArray(try await second.call("transcript"))
        #expect(transcript.filter { $0["kind"] as? String == "pi.user" }.count == 1, "\(transcript)")
        #expect(transcript.filter { $0["kind"] as? String == "pi.tool-result" }.count == 1, "\(transcript)")
        let assistantTexts = transcript.filter { $0["kind"] as? String == "pi.assistant" }.compactMap { $0["text"] as? String }
        #expect(assistantTexts.last == "Resumed and finished.", "\(transcript)")

        _ = try await second.call("close")
        await second.tearDown()

        // Verify SQLite database integrity after uncheckpointed kill + resume.
        let db = try NativeSQLite(path: sandbox.store.path)
        defer { db.close() }
        var integrity: String?
        _ = try db.query("PRAGMA integrity_check", bind: { _ in }, row: { stmt in
            if let ptr = sqlite3_column_text(stmt, 0) {
                integrity = String(cString: ptr)
            }
            return false
        })
        #expect(integrity == "ok")
    }

    // MARK: 4b. Projected snapshot, a socket's conversation stream, configure, and catalog

    @Test func snapshotProjectsEntriesStripsDiagnosticsAndStreamsUpdates() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let events = MutableValue<[String]>([])
        let runtime = try await PiRuntime(
            configuration: sandbox.configuration,
            onEvent: { name, json in
                events.set(events.get() + ["\(name):\(json)"])
            }
        )
        _ = try await runtime.call("open", fauxOpen([
            toolCall("write", ["path": "hello.txt", "content": "hi"], id: "call-1"),
            ["type": "text", "text": "Done writing."],
        ]))
        let first = try json(try await runtime.call("attach", "socket-1", "7", #"{"type":"attach"}"#))
        #expect(first["type"] as? String == "snapshot")

        let submitted = try json(try await runtime.call("submit", "Write hello.txt", "proj-1"))
        let submissionId = try #require(submitted["submissionId"] as? String)
        let settled = try json(try await runtime.call("wait", submissionId))
        #expect(settled["status"] as? String == "done")
        // Frames go out at most every 100 ms: wait for the one with the answer.
        for _ in 0..<50 where !events.get().contains(where: { $0.hasPrefix("conversation:") && $0.contains("Done writing.") }) {
            try await Task.sleep(for: .milliseconds(20))
        }

        let snap = try #require(try json(try await runtime.call("snapshot"))["frame"] as? [String: Any])
        #expect(snap["type"] as? String == "snapshot")
        let entries = try #require(snap["entries"] as? [[String: Any]])
        let docs = try #require(snap["docs"] as? [String: Any])
        #expect(docs["pi.agent"] != nil)
        #expect(docs["pi.usage"] != nil)
        let inbox = try #require(docs["pi.inbox"] as? [String: Any])
        #expect((inbox["steering"] as? [Any])?.isEmpty == true)
        #expect((inbox["followUp"] as? [Any])?.isEmpty == true)
        let queue = try json(try await runtime.call("queue"))
        #expect((queue["steering"] as? [Any])?.isEmpty == true)
        #expect((queue["followUp"] as? [Any])?.isEmpty == true)
        // A conversation this short fits the snapshot: `entries` holds the same ones.
        let all = try #require(try json(try await runtime.call("entries"))["entries"] as? [[String: Any]])
        #expect(all.compactMap { $0["id"] as? Int } == entries.compactMap { $0["id"] as? Int })

        // System entries are trimmed to role/timestamp only (no tool schemas or prompt sections).
        for entry in entries where (entry["kind"] as? String) == "pi.system" {
            let model = (entry["model"] as? [[String: Any]]) ?? []
            for message in model {
                #expect(message["sections"] == nil)
                #expect(message["toolsAdded"] == nil)
            }
        }
        // Assistant entries drop provider replay metadata (`api`, `provider`, `usage`).
        for entry in entries where (entry["kind"] as? String) == "pi.assistant" {
            let model = (entry["model"] as? [[String: Any]]) ?? []
            for message in model {
                #expect(message["api"] == nil)
                #expect(message["provider"] == nil)
                #expect(message["usage"] == nil)
            }
        }
        // Tool results strip model-only `<harness>` diagnostic blocks.
        let toolResults = entries.filter { ($0["kind"] as? String) == "pi.tool-result" }
        #expect(toolResults.count == 1)
        #expect(!entryTexts(toolResults).contains("<harness>"))

        // The attached socket's conversation stream sent each entry once, in updates after its snapshot.
        let updates = try events.get()
            .filter { $0.hasPrefix("conversation:") }
            .map { try json(String($0.dropFirst("conversation:".count))) }
        #expect(updates.allSatisfy { $0["socket"] as? String == "socket-1" && $0["generation"] as? Int == 7 })
        let frames = updates.compactMap { $0["frame"] as? [String: Any] }
        #expect(!frames.isEmpty && frames.allSatisfy { $0["type"] as? String == "update" })
        var emittedEntryIds: [Int] = []
        for frame in frames {
            for entry in (frame["entries"] as? [[String: Any]]) ?? [] {
                if let id = entry["id"] as? Int { emittedEntryIds.append(id) }
            }
        }
        #expect(emittedEntryIds.count == Set(emittedEntryIds).count, "duplicate entries emitted: \(emittedEntryIds)")
        #expect(Set(emittedEntryIds) == Set(entries.compactMap { $0["id"] as? Int }))

        // Configure updates durable `pi.agent` model and survives reopen.
        _ = try await runtime.call("configure", try jsonString([
            "model": ["provider": "anthropic", "modelId": PiDeviceCatalog.defaultAnthropicModelId],
        ]))
        _ = try await runtime.call("close")
        await runtime.tearDown()

        let reopenedEvents = MutableValue<[String]>([])
        let reopened = try await PiRuntime(
            configuration: sandbox.configuration,
            onEvent: { name, json in
                reopenedEvents.set(reopenedEvents.get() + ["\(name):\(json)"])
            }
        )
        _ = try await reopened.call("open", fauxOpen([]))
        let reopenedSnap = try #require(try json(try await reopened.call("snapshot"))["frame"] as? [String: Any])
        let reopenedDocs = try #require(reopenedSnap["docs"] as? [String: Any])
        let agent = try #require(reopenedDocs["pi.agent"] as? [String: Any])
        let model = try #require(agent["model"] as? [String: Any])
        #expect(model["modelId"] as? String == PiDeviceCatalog.defaultAnthropicModelId)
        try await Task.sleep(for: .milliseconds(50))
        // Only the session record's facts: no frames or run boundaries for a run that already ended.
        #expect(reopenedEvents.get().allSatisfy { $0.hasPrefix("facts:") }, "\(reopenedEvents.get())")
        _ = try await reopened.call("close")
        await reopened.tearDown(retainDatabase: false)
    }

    @Test func bundledAnthropicCatalogMatchesPiAi() throws {
        let models = try PiDeviceCatalog.anthropicModels()
        #expect(models.count >= 10)
        let defaultModel = try #require(models.first { $0.id == PiDeviceCatalog.defaultAnthropicModelId })
        #expect(defaultModel.provider == "anthropic")
        #expect(defaultModel.contextWindow >= 200_000)
        #expect(defaultModel.thinkingLevels?.contains("high") == true)
    }

    @Test func bundledOpenRouterCatalogMatchesPiAi() async throws {
        let openrouterModels = try PiDeviceCatalog.openrouterModels()
        #expect(openrouterModels.count >= 100)
        #expect(openrouterModels.allSatisfy { $0.provider == "openrouter" })
        #expect(!PiDeviceCatalog.defaultOpenRouterModelId.hasPrefix("~"))
        let defaultOpenRouter = try #require(
            openrouterModels.first { $0.id == PiDeviceCatalog.defaultOpenRouterModelId }
        )
        #expect(defaultOpenRouter.contextWindow >= 200_000)
        let all = try PiDeviceCatalog.allModels()
        let anthropic = try PiDeviceCatalog.models(forProvider: "anthropic")
        let openai = try PiDeviceCatalog.models(forProvider: "openai")
        #expect(openai.contains { $0.id == PiDeviceCatalog.defaultOpenAIModelId })
        #expect(all.count == anthropic.count + openai.count + openrouterModels.count)

        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let runtime = try await PiRuntime(configuration: sandbox.configuration)
        let jsAnthropic = Set(try jsonStringArray(try await runtime.call("providerModels", "anthropic")))
        let jsOpenRouter = Set(try jsonStringArray(try await runtime.call("providerModels", "openrouter")))
        #expect(Set(anthropic.map(\.id)) == jsAnthropic)
        #expect(Set(openrouterModels.map(\.id)) == jsOpenRouter)
        await runtime.tearDown(retainDatabase: false)
    }

    @Test func openrouterStubFullTurnWritesFileViaOpenAICompletions() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }

        let openRouterModelId = "~deepseek/deepseek-flash-latest"
        let expectedText = "hi\n"
        let stub = try AnthropicStubServer(responses: [
            .sse(try OpenAICompletionsSSE.toolCall(
                completionId: "chatcmpl_or_1",
                model: openRouterModelId,
                toolCallId: "call_or_write_hello",
                toolName: "write",
                arguments: ["path": "hello.txt", "content": expectedText]
            ), chunkDelayMs: 5),
            .sse(try OpenAICompletionsSSE.text(
                completionId: "chatcmpl_or_2",
                model: openRouterModelId,
                chunks: ["Wrote ", "hello.txt."]
            ), chunkDelayMs: 5),
        ])
        defer { stub.stop() }

        let stubKey = "sk-or-v1-stub-test-key"
        let requestedProviders = MutableValue<[String]>([])
        var config = sandbox.configuration
        config.readCredentials { providerId in
            requestedProviders.set(requestedProviders.get() + [providerId])
            guard providerId == "openrouter" else { return nil }
            return credentialJSON(["type": "api_key", "key": stubKey])
        }

        let recorder = Recorder()
        let runtime = try await PiRuntime(configuration: config, onLog: recorder.onLog, onEvent: recorder.onEvent)
        _ = try await runtime.call("open", try jsonString([
            "providers": ["anthropic", "openrouter"],
            "model": ["provider": "openrouter", "modelId": openRouterModelId],
            "baseUrl": stub.baseURL,
            "partialIntervalMs": 1,
        ]))

        let submitted = try json(try await runtime.call("submit", "Write hello.txt containing hi", "or-stub-turn-1"))
        let submissionId = try #require(submitted["submissionId"] as? String)
        let settled = try json(try await runtime.call("wait", submissionId))
        recorder.finish()
        #expect(settled["status"] as? String == "done", "\(settled) \(recorder.warnings)")

        // File written by OpenRouter openai-completions tool call exists with exact contents.
        let written = try String(contentsOf: sandbox.workspace.appendingPathComponent("hello.txt"), encoding: .utf8)
        #expect(written == expectedText)

        // Both HTTP requests hit OpenAI chat completions over URLSession with Bearer auth.
        let requests = stub.requests
        #expect(requests.count == 2)
        #expect(requests[0].method == "POST")
        #expect(requests[0].path.hasSuffix("/chat/completions"), "unexpected path: \(requests[0].path)")
        #expect(requests[0].headers["authorization"] == "Bearer \(stubKey)")
        #expect(requestedProviders.get().allSatisfy { $0 == "openrouter" })

        let firstBody = try #require(requests[0].jsonBody)
        #expect(firstBody["stream"] as? Bool == true)
        #expect(firstBody["model"] as? String == openRouterModelId)
        let toolNames = Set((firstBody["tools"] as? [[String: Any]] ?? []).compactMap {
            ($0["function"] as? [String: Any])?["name"] as? String
        })
        #expect(toolNames.isSuperset(of: ["read", "write", "edit", "ls", "find", "grep"]), "unexpected tools: \(toolNames)")

        // Second request carried the tool result back to OpenRouter.
        let secondBodyString = String(decoding: requests[1].body, as: UTF8.self)
        #expect(secondBodyString.contains("call_or_write_hello"))
        #expect(secondBodyString.contains("Successfully wrote to hello.txt"))

        // Switching mid-session to Anthropic succeeds because both providers were registered in open().
        _ = try await runtime.call("configure", try jsonString([
            "model": ["provider": "anthropic", "modelId": PiDeviceCatalog.defaultAnthropicModelId],
        ]))

        // Transcript persists and never leaks the OpenRouter API key.
        let transcript = try await runtime.call("transcript")
        #expect(transcript.contains("Wrote hello.txt."))
        #expect(!transcript.contains(stubKey))

        _ = try await runtime.call("close")
        await runtime.tearDown(retainDatabase: false)
    }

    // MARK: 4c. Abort a running session

    @Test func abortStopsAnInFlightTurn() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let stalledSignal = AsyncSignal()
        let stub = try AnthropicStubServer(responses: [
            .sse(
                try AnthropicSSE.partialText(
                    messageId: "msg_abort_1",
                    model: LiveAnthropicKey.sonnetModelId,
                    chunks: ["Working ", "on it..."]
                ),
                chunkDelayMs: 2,
                stallAfterChunks: true,
                onStalled: { stalledSignal.signal() }
            ),
        ])
        defer { stub.stop() }
        var config = sandbox.configuration
        config.readCredentials { _ in credentialJSON(["type": "api_key", "key": "sk-ant-stub-abort-key"]) }
        let runtime = try await PiRuntime(configuration: config)
        _ = try await runtime.call("open", try jsonString([
            "model": ["provider": "anthropic", "modelId": LiveAnthropicKey.sonnetModelId],
            "baseUrl": stub.baseURL,
            "partialIntervalMs": 1,
        ]))
        let submitted = try json(try await runtime.call("submit", "Long task", "abort-1"))
        #expect(submitted["submissionId"] != nil)
        #expect(await stalledSignal.wait(timeoutSeconds: 10), "stub never stalled")
        try await Task.sleep(for: .milliseconds(50))
        _ = try await runtime.call("abort")
        let snap = try #require(try json(try await runtime.call("snapshot"))["frame"] as? [String: Any])
        let docs = try #require(snap["docs"] as? [String: Any])
        let live = docs["pi.live"] as? [String: Any]
        #expect(live?["run"] == nil)
        _ = try await runtime.call("close")
        await runtime.tearDown()
    }

    // MARK: 4d. Workspace instructions

    @Test func workspacePromptReachesTheModelAndFollowsChanges() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let stub = try AnthropicStubServer(responses: try (1...3).map { index in
            .sse(try AnthropicSSE.text(
                messageId: "msg_prompt_\(index)",
                model: LiveAnthropicKey.sonnetModelId,
                chunks: ["Reply \(index)."]
            ))
        })
        defer { stub.stop() }
        var config = sandbox.configuration
        config.readCredentials { _ in credentialJSON(["type": "api_key", "key": "sk-ant-stub-prompt-key"]) }
        let runtime = try await PiRuntime(configuration: config)
        _ = try await runtime.call("open", try jsonString([
            "model": ["provider": "anthropic", "modelId": LiveAnthropicKey.sonnetModelId],
            "baseUrl": stub.baseURL,
            "workspacePrompt": "Answer like a pirate.",
        ]))

        func turn(_ text: String) async throws {
            let submitted = try json(try await runtime.call("submit", text, UUID().uuidString))
            let settled = try json(try await runtime.call("wait", try #require(submitted["submissionId"] as? String)))
            #expect(settled["status"] as? String == "done", "\(settled)")
        }
        try await turn("One")
        _ = try await runtime.call("setWorkspacePrompt", "Answer in French.")
        try await turn("Two")
        _ = try await runtime.call("setWorkspacePrompt", "")
        try await turn("Three")

        // The first request carries the instructions in the system prompt, as Oppi's append; later changes reach
        // the model as system prompt patches, as on a server durable session.
        let bodies = stub.requests.map { String(decoding: $0.body, as: UTF8.self) }
        #expect(bodies.count == 3)
        let firstSystem = systemText(stub.requests.first)
        #expect(firstSystem.contains("<oppi_append>\nAnswer like a pirate.\n</oppi_append>"), "\(firstSystem)")
        #expect(bodies[1].contains(#"Updated system prompt section \"oppi_append\":"#), "\(bodies[1])")
        #expect(bodies[1].contains("Answer in French."), "\(bodies[1])")
        #expect(bodies[2].contains(#"Removed system prompt section \"oppi_append\"."#), "\(bodies[2])")
        _ = try await runtime.call("close")
        await runtime.tearDown()
    }

    @Test func runtimePromptListsItsToolsAndFollowsTheAgentsFile() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        // AGENTS.md is a link to a file inside the workspace, which is followed as a server sandbox follows it.
        let notes = sandbox.workspace.appendingPathComponent("notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        let agents = notes.appendingPathComponent("rules.md")
        try "Reply in haiku.".write(to: agents, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            atPath: sandbox.workspace.appendingPathComponent("AGENTS.md").path,
            withDestinationPath: "notes/rules.md"
        )
        let stub = try AnthropicStubServer(responses: try (1...2).map { index in
            .sse(try AnthropicSSE.text(
                messageId: "msg_agents_\(index)",
                model: LiveAnthropicKey.sonnetModelId,
                chunks: ["Reply \(index)."]
            ))
        })
        defer { stub.stop() }
        var config = sandbox.configuration
        config.readCredentials { _ in credentialJSON(["type": "api_key", "key": "sk-ant-stub-agents-key"]) }
        config.codemode = CodemodeLimits(memoryLimitBytes: CodemodeLimits.largeHeapBytes)
        let runtime = try await PiRuntime(configuration: config)
        _ = try await runtime.call("open", try jsonString([
            "model": ["provider": "anthropic", "modelId": LiveAnthropicKey.sonnetModelId],
            "baseUrl": stub.baseURL,
            "device": "iPad",
            "workspacePrompt": "Answer like a pirate.",
        ]))
        func turn(_ text: String) async throws {
            let submitted = try json(try await runtime.call("submit", text, UUID().uuidString))
            let settled = try json(try await runtime.call("wait", try #require(submitted["submissionId"] as? String)))
            #expect(settled["status"] as? String == "done", "\(settled)")
        }
        try await turn("One")

        // The runtime's own prompt names the device, lists only the direct tools from their definitions, explains code
        // mode with the host's limits, and is followed by the workspace's AGENTS file, then the workspace's
        // instructions, then code mode's own section.
        let system = systemText(stub.requests.first)
        if let dump = ProcessInfo.processInfo.environment["PIDEVICE_PROMPT_DUMP"] {
            try system.write(toFile: dump, atomically: true, encoding: .utf8)
        }
        #expect(system.hasPrefix("You are Pi, a helpful assistant running on the user's iPad inside the Oppi app."), "\(system)")
        #expect(system.contains("Your files are one workspace folder in the app's sandbox, which is the working directory; use paths relative to it."), "\(system)")
        for line in [
            "- read: Read the contents of a file.",
            "- write: ", "- edit: ",
            "- codemode: Run JavaScript in a sandbox: the input is the raw body of an async function (not JSON, no code fence).",
            "every other tool, such as `ls`, `find`, `grep` and those in the `codemode` section, is script-only",
            "Each script gets 64 MiB of heap, 30 s of compute (time waiting on tools does not count) and 300 s from start to end",
        ] {
            #expect(system.contains(line), "missing \(line)")
        }
        for line in ["- ls: ", "- find: ", "- grep: "] {
            #expect(!system.contains(line), "offered \(line)")
        }
        let agentsPath = try #require(try json(try await runtime.call("command", #"{"type":"get_session_stats"}"#, "s"))["contextComposition"] as? [String: Any])["agentsFiles"] as? [[String: Any]]
        let path = try #require(agentsPath?.first?["path"] as? String)
        #expect(path.hasSuffix("/AGENTS.md") && agentsPath?.count == 1, "\(agentsPath ?? [])")
        let order = [
            "<tools>\nAvailable tools:",
            "<rules>\n- This build has no web access",
            "<project_context>\nProject-specific instructions and guidelines:\n\n<project_instructions path=\"\(path)\">\nReply in haiku.\n</project_instructions>\n</project_context>",
            "<oppi_append>\nAnswer like a pirate.\n</oppi_append>",
            "<codemode>",
        ].map { system.range(of: $0)?.lowerBound }
        #expect(order.allSatisfy { $0 != nil } && order.compactMap { $0 } == order.compactMap { $0 }.sorted(), "\(system)")

        // An edit to the file reaches the next request.
        try "Reply in limericks.".write(to: agents, atomically: true, encoding: .utf8)
        try await turn("Two")
        let second = String(decoding: try #require(stub.requests.last).body, as: UTF8.self)
        #expect(second.contains(#"Updated system prompt section \"project_context\":"#), "\(second)")
        #expect(second.contains("Reply in limericks."), "\(second)")
        _ = try await runtime.call("close")
        await runtime.tearDown()
    }

    // MARK: 4d. MCP servers in process

    /// An in-process MCP server's tools are `mcp__<server>__<tool>` and script-only: the model is never offered them
    /// (a direct call fails, the tools section leaves them out), code mode lists them under the server's namespace,
    /// and a script's calls reach the server with their arguments and the caller: the session's name and the
    /// conversation's model.
    @Test func mcpToolsAreScriptOnly() async throws {
        let stub = MCPStub()
        let session = try await CodemodeSession(steps: [
            toolCall("mcp__phone__read_day", ["day": "2026-12-18"], id: "mcp-direct"),
            codemodeCall("""
            const read = await tools.mcp__phone__read_day({ day: "2026-12-18" });
            const wrote = await tools.mcp__phone__write_note({ title: "Lunch" });
            const listed = ALL_TOOLS.filter((tool) => tool.name.startsWith("mcp__phone__")).map((tool) => tool.name).sort();
            return JSON.stringify({ read, wrote, listed });
            """, id: "mcp-script"),
            ["type": "text", "text": "Done."],
        ], mcpServers: [stub.server], sessionName: "Plan the week")
        defer { Task { await session.close() } }
        let settled = try await session.turn("Use the phone")
        #expect(settled["status"] as? String == "done", "\(settled)")
        let results = try await session.results()
        try #require(results.count == 2, "\(results)")
        #expect(results[0].isError, "\(results[0].text)")
        let script = results[1].text
        #expect(!results[1].isError, "\(script)")
        for part in [#"2026-12-18"#, "Wrote Lunch", "mcp__phone__read_day", "mcp__phone__write_note"] {
            #expect(script.contains(part), "\(part): \(script)")
        }

        let calls = stub.calls.value
        #expect(calls.map(\.name) == ["read_day", "write_note"], "\(calls)")
        #expect(calls.first?.arguments == #"{"day":"2026-12-18"}"#, "\(calls)")
        let caller = #"{"model":{"id":"faux-1","provider":"faux"},"sessionName":"Plan the week"}"#
        #expect(calls.allSatisfy { $0.caller == caller }, "\(calls)")
        #expect(stub.connections.value == 1)

        let tools = try await session.runtime.call("command", #"{"type":"get_prompt_section","key":"tools"}"#, "s")
        #expect(tools.contains("- codemode:") && !tools.contains("mcp__phone"), "\(tools)")
        let codemode = try await session.runtime.call("command", #"{"type":"get_prompt_section","key":"codemode"}"#, "s")
        #expect(codemode.contains("mcp__phone") && codemode.contains("The test phone."), "\(codemode)")
    }

    /// With code mode on, a request offers the model exactly the direct tools; a script still calls the workspace's
    /// other tools and an in-process MCP server's by name.
    @Test func requestsOfferOnlyTheDirectToolsBesideCodemode() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        try "TODO: buy milk\n".write(to: sandbox.workspace.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        let script = """
        const listing = await tools.ls({});
        const found = await tools.find({ pattern: "*.md" });
        const hits = await tools.grep({ pattern: "TODO" });
        const day = await tools.mcp__phone__read_day({ day: "2026-12-18" });
        return JSON.stringify({ listing, found, hits, day: day.items[0] });
        """
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.toolUse(
                model: LiveAnthropicKey.sonnetModelId,
                toolCallId: "toolu_direct",
                toolName: "codemode",
                input: ["code": script]
            )),
            .sse(try AnthropicSSE.text(messageId: "msg_direct_2", model: LiveAnthropicKey.sonnetModelId, chunks: ["Done."])),
        ])
        defer { stub.stop() }
        let phone = MCPStub()
        var config = sandbox.configuration
        config.readCredentials { _ in credentialJSON(["type": "api_key", "key": "sk-ant-stub-direct-key"]) }
        config.codemode = CodemodeLimits(memoryLimitBytes: 16 * 1024 * 1024, computeBudget: .seconds(10))
        config.mcpServers = [phone.server]
        let runtime = try await PiRuntime(configuration: config)
        _ = try await runtime.call("open", try jsonString([
            "model": ["provider": "anthropic", "modelId": LiveAnthropicKey.sonnetModelId],
            "baseUrl": stub.baseURL,
        ]))
        let submitted = try json(try await runtime.call("submit", "Look around", "direct-1"))
        let settled = try json(try await runtime.call("wait", try #require(submitted["submissionId"] as? String)))
        #expect(settled["status"] as? String == "done", "\(settled)")

        let requests = stub.requests
        try #require(requests.count == 2)
        for request in requests {
            // pi-ai's reserved placeholder (`defer_loading`) is never callable, so it is not offered.
            let offered = ((request.jsonBody?["tools"] as? [[String: Any]]) ?? [])
                .filter { $0["defer_loading"] as? Bool != true }
                .compactMap { $0["name"] as? String }
            #expect(offered.sorted() == ["codemode", "edit", "read", "write"], "\(offered)")
        }
        let result = String(decoding: requests[1].body, as: UTF8.self)
        for part in ["notes.md", "TODO: buy milk", #"day\":\"2026-12-18"#] {
            #expect(result.contains(part), "\(part): \(result)")
        }
        #expect(phone.calls.value.map(\.name) == ["read_day"])
        _ = try await runtime.call("close")
        await runtime.tearDown()
    }

    /// Without code mode no MCP server is connected and none of its tools is installed.
    @Test func mcpToolsNeedCodemode() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let stub = MCPStub()
        var configuration = sandbox.configuration
        configuration.mcpServers = [stub.server]
        let runtime = try await PiRuntime(configuration: configuration)
        _ = try await runtime.call("open", fauxOpen([
            toolCall("mcp__phone__read_day", ["day": "2026-12-18"], id: "mcp-direct"),
            ["type": "text", "text": "Done."],
        ]))
        let submitted = try json(try await runtime.call("submit", "Hello", "none-1"))
        _ = try await runtime.call("wait", try #require(submitted["submissionId"] as? String))
        let tools = try await runtime.call("command", #"{"type":"get_prompt_section","key":"tools"}"#, "s")
        #expect(tools.contains("- read:") && !tools.contains("mcp__phone"), "\(tools)")
        #expect(stub.connections.value == 0 && stub.calls.value.isEmpty)
        _ = try await runtime.call("close")
        await runtime.tearDown()
    }

    // MARK: 4e. Session commands: the server's Context panel code over the device's Harness

    @Test func commandsListMatchesTheForwardedSet() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let runtime = try await PiRuntime(configuration: sandbox.configuration)
        #expect(Set(try jsonStringArray(try await runtime.call("commands"))) == PiDeviceSessionCommands.forwarded)
        await runtime.tearDown()
    }

    @Test func sessionStatsAndPromptSectionsAfterATurn() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.text(model: LiveAnthropicKey.sonnetModelId, chunks: ["Ahoy."])),
        ])
        defer { stub.stop() }
        var config = sandbox.configuration
        config.readCredentials { _ in credentialJSON(["type": "api_key", "key": "sk-ant-stub-stats-key"]) }
        let runtime = try await PiRuntime(configuration: config)
        _ = try await runtime.call("open", try jsonString([
            "model": ["provider": "anthropic", "modelId": LiveAnthropicKey.sonnetModelId],
            "baseUrl": stub.baseURL,
            "workspacePrompt": "Answer like a pirate.",
        ]))
        let submitted = try json(try await runtime.call("submit", "Hello", "stats-1"))
        let settled = try json(try await runtime.call("wait", try #require(submitted["submissionId"] as? String)))
        #expect(settled["status"] as? String == "done", "\(settled)")

        // The snapshot names the model's window from the catalog and the context's size from the answer's usage.
        let window = try #require(try PiDeviceCatalog.anthropicModels().first { $0.id == LiveAnthropicKey.sonnetModelId }?.contextWindow)
        let facts = try #require(try json(try await runtime.call("snapshot"))["facts"] as? [String: Any])
        let context = try #require(facts["context"] as? [String: Any])
        #expect(context["window"] as? Int == window)
        #expect(context["tokens"] as? Int == 140 + 18)

        let stats = try json(try await runtime.call("command", #"{"type":"get_session_stats"}"#, "device-session-1"))
        #expect(stats["sessionId"] as? String == "device-session-1")
        let tokens = try #require(stats["tokens"] as? [String: Any])
        #expect(tokens["input"] as? Int == 140)
        #expect(tokens["output"] as? Int == 18)
        #expect((stats["cost"] as? Double ?? 0) > 0)
        #expect(stats["userMessages"] as? Int == 1)
        #expect(stats["assistantMessages"] as? Int == 1)
        let breakdown = try #require(stats["modelBreakdown"] as? [[String: Any]])
        #expect(breakdown.first?["provider"] as? String == "anthropic")
        #expect(breakdown.first?["model"] as? String == LiveAnthropicKey.sonnetModelId)
        let composition = try #require(stats["contextComposition"] as? [String: Any])
        #expect((composition["piSystemPromptChars"] as? Int ?? 0) > 0)
        #expect(composition["compactionReserveTokens"] as? Int == 16384)
        let toolNames = Set(((composition["tools"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String })
        #expect(toolNames == ["read", "write", "edit", "ls", "find", "grep"])
        // The runtime's sections are the base prompt and the workspace's instructions its Oppi append, as the server
        // reports a durable session's; without codemode, the tools section says nothing of it.
        let sections = try #require(composition["promptSections"] as? [[String: Any]])
        let kinds = Dictionary(uniqueKeysWithValues: sections.compactMap { section -> (String, String)? in
            guard let key = section["key"] as? String, let source = section["source"] as? [String: Any] else { return nil }
            return (key, source["kind"] as? String ?? "")
        })
        #expect(kinds == ["preamble": "pi", "tools": "pi", "rules": "pi", "oppi_append/workspace": "workspace"])
        #expect((composition["agentsFiles"] as? [Any])?.isEmpty == true)

        let section = try json(try await runtime.call("command", #"{"type":"get_prompt_section","key":"oppi_append/workspace"}"#, "device-session-1"))
        #expect(section["text"] as? String == "<oppi_append>\nAnswer like a pirate.\n</oppi_append>")
        let tools = try json(try await runtime.call("command", #"{"type":"get_prompt_section","key":"tools"}"#, "device-session-1"))
        let toolsText = try #require(tools["text"] as? String)
        #expect(toolsText.contains("- grep: "), "\(toolsText)")
        #expect(!toolsText.contains("codemode"), "\(toolsText)")

        await #expect(throws: (any Error).self) {
            _ = try await runtime.call("command", #"{"type":"compact"}"#, "device-session-1")
        }
        _ = try await runtime.call("close")
        await runtime.tearDown()
    }

    // MARK: 5. Real Anthropic turn (skipped unless PIDEVICE_ANTHROPIC_API_KEY is set)

    @Test(.enabled(
        if: LiveAnthropicKey.isConfigured,
        "Set PIDEVICE_ANTHROPIC_API_KEY (or TEST_RUNNER_PIDEVICE_ANTHROPIC_API_KEY for xcodebuild test on a simulator) to run the real Anthropic turn"
    ))
    func liveAnthropicTurnWritesIndexHTML() async throws {
        let apiKey = try #require(LiveAnthropicKey.value)
        let bundleBytes = try PiRuntime.bundleBytes()
        let sandbox = try Sandbox()
        defer { sandbox.remove() }

        var config = sandbox.configuration
        config.readCredentials { _ in credentialJSON(["type": "api_key", "key": apiKey]) }
        let recorder = Recorder()
        let coldStartBegin = ContinuousClock.now
        let runtime = try await PiRuntime(configuration: config, onLog: recorder.onLog, onEvent: recorder.onEvent)
        _ = try await runtime.call("open", try jsonString([
            "model": ["provider": "anthropic", "modelId": LiveAnthropicKey.sonnetModelId],
            "partialIntervalMs": 16,
        ]))
        let coldStartMs = durationMs(ContinuousClock.now - coldStartBegin)

        let turnBegin = ContinuousClock.now
        let submitted = try json(try await runtime.call(
            "submit",
            "Use the write tool to create index.html in the workspace containing a tiny valid HTML page with an <h1> heading. Reply with one short sentence when done.",
            "live-anthropic-1"
        ))
        let submissionId = try #require(submitted["submissionId"] as? String)
        let submittedAt = try #require(submitted["at"] as? Double)

        async let firstPartialEvent = recorder.next("first-partial")
        let settled = try json(try await runtime.call("wait", submissionId))
        let turnMs = durationMs(ContinuousClock.now - turnBegin)
        recorder.finish()

        let firstTokenMs: Double
        if let partial = await firstPartialEvent, let at = try json(partial)["at"] as? Double {
            firstTokenMs = max(0, at - submittedAt)
        } else {
            firstTokenMs = turnMs
        }
        let footprintMB = Double(physicalFootprint()) / 1_048_576

        print(
            "PIDEVICE_METRICS bundle_bytes=\(bundleBytes) " +
                "cold_start_ms=\(formatMetric(coldStartMs)) " +
                "first_token_ms=\(formatMetric(firstTokenMs)) " +
                "turn_ms=\(formatMetric(turnMs)) " +
                "phys_footprint_mb=\(formatMetric(footprintMB))"
        )

        #expect(settled["status"] as? String == "done", "\(settled) \(recorder.warnings)")
        let pageURL = sandbox.workspace.appendingPathComponent("index.html")
        #expect(FileManager.default.fileExists(atPath: pageURL.path), "\(recorder.warnings)")
        let html = try String(contentsOf: pageURL, encoding: .utf8)
        #expect(!html.isEmpty)

        _ = try await runtime.call("close")
        await runtime.tearDown()
    }
}
