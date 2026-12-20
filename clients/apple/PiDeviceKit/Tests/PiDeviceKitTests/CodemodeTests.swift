import CryptoKit
import Foundation
import Testing
@testable import PiDeviceKit

// On-device codemode (design: .internal/reports/2026-12-16-on-device-codemode-design.md, section 5.2). Every
// test drives the real Pi session with the faux provider: the model's "codemode" call runs in a QuickJS VM on its
// own JSVirtualMachine and thread, and its nested calls run the session's workspace tools. No network.

func codemodeCall(_ code: String, id: String) -> [String: Any] {
    toolCall("codemode", ["code": code], id: id)
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// Waits until every codemode worker thread has exited, so one test's VMs never hold another's slots.
func waitForCodemodeIdle(timeoutSeconds: Double = 10) async {
    let deadline = ContinuousClock.now + .milliseconds(Int(timeoutSeconds * 1000))
    while CodemodeAdmission.running > 0, ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
}

/// One Pi session with codemode on, over a fresh workspace and store.
final class CodemodeSession {
    let sandbox: Sandbox
    let recorder = Recorder()
    let runtime: PiRuntime
    private var turns = 0

    init(
        limits: CodemodeLimits = CodemodeLimits(memoryLimitBytes: 16 * 1024 * 1024, computeBudget: .seconds(10)),
        steps: [[String: Any]],
        sandbox: Sandbox? = nil,
        waitForIdle: Bool = true,
        mcpServers: [PiMCPServer] = [],
        remoteMCPServers: [PiRemoteMCPServer] = [],
        sessionName: String? = nil,
        beforeOpen: ((PiRuntime) async throws -> Void)? = nil
    ) async throws {
        if waitForIdle { await waitForCodemodeIdle() }
        self.sandbox = try sandbox ?? Sandbox()
        var configuration = self.sandbox.configuration
        configuration.codemode = limits
        configuration.mcpServers = mcpServers
        configuration.remoteMCPServers = remoteMCPServers
        configuration.sessionName = { sessionName }
        runtime = try await PiRuntime(configuration: configuration, onLog: recorder.onLog, onEvent: recorder.onEvent)
        try await beforeOpen?(runtime)
        _ = try await runtime.call("open", fauxOpen(steps))
    }

    func write(_ path: String, _ text: String) throws {
        let url = sandbox.workspace.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func read(_ path: String) throws -> String {
        try String(contentsOf: sandbox.workspace.appendingPathComponent(path), encoding: .utf8)
    }

    /// Submits a prompt and waits for the turn to settle.
    @discardableResult
    func turn(_ text: String = "run the script") async throws -> [String: Any] {
        turns += 1
        let submitted = try json(try await runtime.call("submit", text, "codemode-\(turns)"))
        let submissionId = try #require(submitted["submissionId"] as? String)
        return try json(try await runtime.call("wait", submissionId))
    }

    /// The text of every tool result, oldest first, with its error flag.
    func results() async throws -> [(text: String, isError: Bool)] {
        let transcript = try jsonArray(try await runtime.call("transcript"))
        return transcript
            .filter { $0["kind"] as? String == "pi.tool-result" }
            .map { (($0["text"] as? String) ?? "", ($0["isError"] as? Bool) == true) }
    }

    /// Projected snapshot entries, as the host receives them.
    func entries() async throws -> [[String: Any]] {
        let frame = try json(try await runtime.call("snapshot"))["frame"] as? [String: Any]
        return (frame?["entries"] as? [[String: Any]]) ?? []
    }

    func close() async {
        _ = try? await runtime.call("close")
        await runtime.tearDown(retainDatabase: false)
        recorder.finish()
        sandbox.remove()
        await waitForCodemodeIdle()
    }
}

/// A 1x1 transparent PNG.
let onePixelPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")!

@Suite(.serialized)
struct CodemodeTests {
    // MARK: 1. Contract and output parity

    @Test func scriptsSeeTheServerContractAndCallWorkspaceTools() async throws {
        let session = try await CodemodeSession(steps: [
            codemodeCall("""
            text("first");
            text("second");
            console.log("logged");
            console.warn("warned");
            console.error("errored");
            const hello = await tools.read({ path: "hello.txt" });
            await tools.write({ path: "out.txt", content: hello.toUpperCase() });
            await tools.edit({ path: "out.txt", edits: [{ oldText: "HELLO", newText: "HI" }] });
            const listing = await tools.ls({});
            const found = await tools.find({ pattern: "*.txt" });
            const matches = await tools.grep({ pattern: "HI" });
            text(JSON.stringify(ALL_TOOLS.map((tool) => tool.name).sort()));
            return { listing, found, matches };
            """, id: "cm-tools"),
            codemodeCall("""
            const pixel = await tools.read({ path: "pixel.png" });
            image(pixel);
            text(await api("read"));
            exit();
            text("never");
            """, id: "cm-image"),
            codemodeCall("""
            // @options: {"max_output_tokens": 50, "timeout_ms": 5000}
            text("x".repeat(4000));
            """, id: "cm-truncated"),
            codemodeCall("""
            text("ok");
            // @options: {"max_output_tokens": 50}
            """, id: "cm-misplaced-options"),
            codemodeCall(#"// @options: {"bogus": 1}"# + "\n" + #"text("ok");"#, id: "cm-unknown-option"),
            ["type": "text", "text": "Done."],
        ])
        defer { Task { await session.close() } }
        try session.write("hello.txt", "hello device\n")
        try onePixelPNG.write(to: session.sandbox.workspace.appendingPathComponent("pixel.png"))

        let settled = try await session.turn()
        #expect(settled["status"] as? String == "done", "\(settled) \(session.recorder.warnings)")
        let results = try await session.results()
        try #require(results.count == 5, "\(results)")

        let tools = results[0]
        #expect(!tools.isError, "\(tools.text)")
        #expect(tools.text.contains("==> text 1/"), "\(tools.text)")
        #expect(tools.text.contains("first") && tools.text.contains("second"))
        #expect(tools.text.contains("<console_output>") && tools.text.contains("logged") && tools.text.contains("warned") && tools.text.contains("errored"))
        #expect(tools.text.contains(#"["edit","find","grep","ls","read","write"]"#), "\(tools.text)")
        #expect(tools.text.contains("out.txt"))
        #expect(try session.read("out.txt") == "HI DEVICE\n")

        let image = results[1]
        #expect(!image.isError, "\(image.text)")
        #expect(image.text.contains("read"), "\(image.text)")
        #expect(!image.text.contains("never"))

        let truncated = results[2]
        #expect(!truncated.isError, "\(truncated.text)")
        #expect(truncated.text.contains("[Full output:"), "\(truncated.text)")
        #expect(truncated.text.count < 4000)
        // Verify the spilled full output file was written inside the workspace and is readable.
        if let start = truncated.text.range(of: "[Full output: ")?.upperBound,
           let end = truncated.text[start...].range(of: " (read")?.lowerBound {
            let spillPath = String(truncated.text[start..<end])
            let spillContent = try String(contentsOfFile: spillPath, encoding: .utf8)
            #expect(spillContent.count >= 4000, "spilled file too small: \(spillContent.count)")
        } else {
            Issue.record("missing full output path in \(truncated.text)")
        }

        #expect(results[3].isError, "\(results[3].text)")
        #expect(results[4].isError, "\(results[4].text)")

        // The image reached the tool result, and every nested call reached the timeline projection in the
        // server's protocol shape: `<callId>/c<n>` ids, names, statuses.
        let entries = try await session.entries()
        let toolResults = entries.filter { $0["kind"] as? String == "pi.tool-result" }
        let imageResult = try #require(toolResults.dropFirst().first)
        let imageBlocks = ((imageResult["model"] as? [[String: Any]])?.first?["content"] as? [[String: Any]]) ?? []
        #expect(imageBlocks.contains { $0["type"] as? String == "image" }, "\(imageResult)")
        let nested = try #require((toolResults.first?["toolResult"] as? [String: Any])?["nestedCalls"] as? [String: Any])
        let calls = try #require(nested["calls"] as? [[String: Any]])
        #expect(calls.map { $0["id"] as? String } == (1...6).map { "cm-tools/c\($0)" }, "\(calls)")
        #expect(calls.map { $0["name"] as? String } == ["read", "write", "edit", "ls", "find", "grep"])
        #expect(calls.allSatisfy { $0["status"] as? String == "ok" }, "\(calls)")
        #expect((calls.first?["arguments"] as? [String: Any])?["path"] as? String == "hello.txt")

        // Server built-in tool facts reach the projected entry: code input presentation and statusHeader output presentation.
        let assistantEntry = try #require(entries.first { $0["kind"] as? String == "pi.assistant" })
        let callView = try #require((assistantEntry["toolCalls"] as? [String: Any])?["cm-tools"] as? [String: Any])
        let codeField = ((callView["inputPresentation"] as? [String: Any])?["fields"] as? [String: Any])?["code"] as? [String: Any]
        #expect(codeField?["role"] as? String == "code" && codeField?["language"] as? String == "javascript", "\(callView)")
        let outputPresentation = (toolResults.first?["toolResult"] as? [String: Any])?["outputPresentation"] as? [String: Any]
        #expect((outputPresentation?["statusHeader"] as? String)?.contains("Script") == true, "\(String(describing: outputPresentation))")
    }

    @Test func storePersistsAcrossTurnsAndFailedScriptsDiscardWrites() async throws {
        let session = try await CodemodeSession(steps: [
            codemodeCall(#"store("k", { n: 1 }); return "stored";"#, id: "cm-store"),
            ["type": "text", "text": "Stored."],
            codemodeCall(#"store("k", { n: 2 }); throw new Error("boom");"#, id: "cm-fail"),
            ["type": "text", "text": "Failed."],
            codemodeCall(#"return JSON.stringify(load("k"));"#, id: "cm-load"),
            ["type": "text", "text": "Loaded."],
        ])
        defer { Task { await session.close() } }
        for _ in 0..<3 {
            let settled = try await session.turn()
            #expect(settled["status"] as? String == "done", "\(settled)")
        }
        let results = try await session.results()
        try #require(results.count == 3, "\(results)")
        #expect(!results[0].isError)
        #expect(results[1].isError && results[1].text.contains("boom"), "\(results[1].text)")
        #expect(results[2].text.contains(#"{\"n\":1}"#) || results[2].text.contains(#"{"n":1}"#), "\(results[2].text)")
    }

    // MARK: 2. Isolation

    @Test func scriptsReachNothingButTools() async throws {
        let outside = try Sandbox()
        defer { outside.remove() }
        let remote = try MCPHTTPStub()
        defer { remote.stop() }
        // An in-process and a remote MCP server are on, so their native hooks exist in the Pi context (the remote one's
        // approval hook among them); scripts still never see them.
        let session = try await CodemodeSession(steps: [
            codemodeCall("""
            const names = ["fetch", "setTimeout", "setInterval", "WebAssembly", "require", "process", "WeakRef",
              "FinalizationRegistry", "__native", "__codemodeHost", "__codemodeWorker", "PiDevice", "credentialRead",
              "XMLHttpRequest", "WebSocket", "mcpServers", "mcpConnect", "mcpSend", "mcpClose", "sessionName",
              "mcpRemoteServers", "mcpApprove", "mcpApproveCancel", "fetchStart"];
            const seen = {};
            const global = Function("return this")();
            for (const name of names) seen[name] = typeof global[name];
            try { seen.escape = typeof this.constructor.constructor("return __native")(); }
            catch (error) { seen.escape = error.name; }
            return JSON.stringify(seen);
            """, id: "cm-globals"),
            codemodeCall("""
            try { Array.prototype.toJSON = () => "bad"; } catch (error) {}
            return JSON.stringify([1, 2]);
            """, id: "cm-tamper"),
            codemodeCall("""
            const errors = [];
            try { await tools.read({ path: "link/secret.txt" }); errors.push("read"); } catch (error) { errors.push(String(error.message)); }
            try { image("https://example.com/a.png"); errors.push("image"); } catch (error) { errors.push("image rejected"); }
            return JSON.stringify(errors);
            """, id: "cm-escape"),
            codemodeCall(#"return "still healthy";"#, id: "cm-after"),
            ["type": "text", "text": "Done."],
        ], mcpServers: [MCPStub().server], remoteMCPServers: [remote.server])
        defer { Task { await session.close() } }
        try "top-secret\n".write(to: outside.outside.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            at: session.sandbox.workspace.appendingPathComponent("link"),
            withDestinationURL: outside.outside
        )

        let settled = try await session.turn()
        #expect(settled["status"] as? String == "done", "\(settled)")
        let results = try await session.results()
        try #require(results.count == 4, "\(results)")

        let globals = results[0].text
        for name in ["fetch", "setTimeout", "setInterval", "WebAssembly", "require", "process", "WeakRef",
                     "FinalizationRegistry", "__native", "__codemodeHost", "__codemodeWorker", "PiDevice",
                     "credentialRead", "XMLHttpRequest", "WebSocket", "mcpServers", "mcpConnect", "mcpSend", "mcpClose",
                     "sessionName", "mcpRemoteServers", "mcpApprove", "mcpApproveCancel", "fetchStart"] {
            #expect(globals.contains("\\\"\(name)\\\":\\\"undefined\\\"") || globals.contains("\"\(name)\":\"undefined\""), "\(name): \(globals)")
        }
        #expect(globals.contains("ReferenceError") || globals.contains("\"escape\":\"undefined\""), "\(globals)")
        #expect(!globals.contains("\"object\"") && !globals.contains("\"function\""), "\(globals)")

        #expect(results[1].text.contains("[1,2]"), "\(results[1].text)")
        #expect(!results[1].text.contains("bad"))

        let escape = results[2].text
        #expect(!escape.contains("top-secret"))
        #expect(escape.contains("outside the workspace") || escape.contains("permission_denied") || escape.contains("cannot be resolved"), "\(escape)")
        #expect(escape.contains("image rejected"), "\(escape)")
        #expect(results[3].text.contains("still healthy"))
    }

    // MARK: 2b. MCP servers in process

    /// Through the in-process MCP hooks, a script gets a tool's structured value as an object, and an error result's
    /// `{ error }` as a value it can branch on, also when the result has no content; a tool without an output schema
    /// resolves to its text, and its contentless error fails with the server's fallback text; the server's
    /// wait (an approval on screen) never counts against the compute budget.
    @Test func scriptsGetMCPToolObjectsAndWaitPastTheComputeBudget() async throws {
        let stub = MCPStub(readDelay: .milliseconds(1_500))
        let session = try await CodemodeSession(
            limits: CodemodeLimits(memoryLimitBytes: 16 * 1024 * 1024, computeBudget: .milliseconds(600)),
            steps: [
                codemodeCall("""
                const first = await tools.mcp__phone__read_day({ day: "2026-12-18" });
                const refused = await tools.mcp__phone__read_day({ day: "refuse" });
                const bare = await tools.mcp__phone__read_day({ day: "bare" });
                const write = await tools.mcp__phone__write_note({ title: "Lunch" });
                let failed;
                try { await tools.mcp__phone__write_note({ title: "fail" }); failed = "resolved"; } catch (error) { failed = String(error?.message ?? error); }
                text(await api("mcp__phone__read_day"));
                return JSON.stringify({ items: first.items, firstType: typeof first, refused, bare, write, failed });
                """, id: "cm-mcp"),
                ["type": "text", "text": "Done."],
            ],
            mcpServers: [stub.server]
        )
        defer { Task { await session.close() } }
        let settled = try await session.turn()
        #expect(settled["status"] as? String == "done", "\(settled)")
        let results = try await session.results()
        let text = try #require(results.first?.text).replacingOccurrences(of: #"\""#, with: #"""#)
        #expect(results.first?.isError == false, "\(text)")
        #expect(text.contains(#""items":["2026-12-18"]"#) && text.contains(#""firstType":"object""#), "\(text)")
        #expect(text.contains(#""refused":{"error":{"code":"permission_denied","message":"Refused on the phone."}}"#), "\(text)")
        #expect(text.contains(#""bare":{"error":{"code":"unavailable","message":"Not on the phone."}}"#), "\(text)")
        #expect(text.contains(#""write":"Wrote Lunch""#), "\(text)")
        #expect(text.contains("MCP tool phone/write_note returned an error"), "\(text)")
        #expect(stub.calls.value.map(\.name) == ["read_day", "read_day", "read_day", "write_note", "write_note"])

        // api() gives the script the tool's declaration with its typed return, from the output schema.
        #expect(text.contains("string[]") && text.contains("Reads the phone."), "\(text)")
    }

    /// A stopped turn aborts a script's MCP call still waiting on the server: the client sends
    /// `notifications/cancelled` for that request, so the app can take its sheet away.
    @Test func stoppingATurnCancelsItsMCPCall() async throws {
        let stub = MCPStub()
        let session = try await CodemodeSession(
            steps: [
                codemodeCall(#"return await tools.mcp__phone__read_day({ day: "hang" });"#, id: "cm-mcp-hang"),
                ["type": "text", "text": "Stopped."],
            ],
            mcpServers: [stub.server]
        )
        defer { Task { await session.close() } }
        let submitted = try json(try await session.runtime.call("submit", "wait on the phone", "mcp-abort-1"))
        let deadline = ContinuousClock.now + .seconds(10)
        while stub.calls.value.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(stub.calls.value.map(\.name) == ["read_day"])
        _ = try await session.runtime.call("abort")
        _ = try await session.runtime.call("wait", try #require(submitted["submissionId"] as? String))
        while stub.cancelled.value.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(stub.cancelled.value.count == 1, "\(stub.cancelled.value)")
    }

    @Test func lockdownModeLeavesCodemodeOutWithAReason() async throws {
        let session = try await CodemodeSession(
            steps: [codemodeCall("return 1;", id: "cm-lockdown"), ["type": "text", "text": "Done."]],
            beforeOpen: { runtime in _ = try await runtime.evaluate("delete globalThis.WebAssembly; typeof WebAssembly") }
        )
        defer { Task { await session.close() } }
        let status = try json(try await session.runtime.call("codemodeStatus"))
        #expect(status["available"] as? Bool == false)
        #expect((status["reason"] as? String)?.contains("Lockdown Mode") == true, "\(status)")
        try await session.turn()
        let results = try await session.results()
        #expect(results.first?.isError == true, "\(results)")
    }

    @Test func codemodeIsOffWithoutHostLimits() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let runtime = try await PiRuntime(configuration: sandbox.configuration)
        _ = try await runtime.call("open", fauxOpen([["type": "text", "text": "hi"]]))
        let status = try json(try await runtime.call("codemodeStatus"))
        #expect(status["available"] as? Bool == false, "\(status)")
        _ = try await runtime.call("close")
        await runtime.tearDown(retainDatabase: false)
    }

    // MARK: 3. Runaway CPU

    @Test func runawayScriptsStopAtTheComputeBudgetWithoutBlockingPi() async throws {
        let scripts = [
            "while (true) {}",
            "while (true) await null;",
            "try { while (true) {} } catch { while (true) {} }",
        ]
        var steps = scripts.enumerated().map { codemodeCall($1, id: "cm-spin-\($0)") }
        steps.append(["type": "text", "text": "Done."])
        let session = try await CodemodeSession(
            limits: CodemodeLimits(memoryLimitBytes: 16 * 1024 * 1024, computeBudget: .milliseconds(600)),
            steps: steps
        )
        defer { Task { await session.close() } }

        let started = ContinuousClock.now
        let submitted = try json(try await session.runtime.call("submit", "spin", "spin-1"))
        // While the first script spins, Pi's queue still answers.
        try await Task.sleep(for: .milliseconds(250))
        let probeStart = ContinuousClock.now
        #expect(try await session.runtime.evaluate("1 + 1") == "2")
        let probe = ContinuousClock.now - probeStart
        #expect(probe < .milliseconds(200), "Pi queue blocked for \(probe)")

        let settled = try json(try await session.runtime.call("wait", try #require(submitted["submissionId"] as? String)))
        let elapsed = ContinuousClock.now - started
        #expect(settled["status"] as? String == "done", "\(settled)")
        #expect(elapsed < .seconds(15), "took \(elapsed)")
        let results = try await session.results()
        try #require(results.count == scripts.count, "\(results)")
        for result in results {
            #expect(result.isError, "\(result.text)")
            #expect(result.text.contains("compute budget"), "\(result.text)")
        }
        await waitForCodemodeIdle()
        #expect(CodemodeAdmission.running == 0)
    }

    @Test func aScriptWaitingOnNothingFailsAtOnce() async throws {
        let session = try await CodemodeSession(steps: [
            codemodeCall("await new Promise(() => {});", id: "cm-stalled"),
            ["type": "text", "text": "Done."],
        ])
        defer { Task { await session.close() } }
        let started = ContinuousClock.now
        try await session.turn()
        #expect(ContinuousClock.now - started < .seconds(5))
        let results = try await session.results()
        #expect(results.first?.isError == true, "\(results)")
    }

    @Test func abortStopsASpinningScript() async throws {
        let session = try await CodemodeSession(
            limits: CodemodeLimits(memoryLimitBytes: 16 * 1024 * 1024, computeBudget: .seconds(60)),
            steps: [codemodeCall("while (true) {}", id: "cm-abort"), ["type": "text", "text": "never"]]
        )
        defer { Task { await session.close() } }
        let submitted = try json(try await session.runtime.call("submit", "spin", "abort-1"))
        let deadline = ContinuousClock.now + .seconds(5)
        while await session.runtime.runningCodemodeScripts() == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(200))
        let abortStart = ContinuousClock.now
        _ = try await session.runtime.call("abort")
        _ = try await session.runtime.call("wait", try #require(submitted["submissionId"] as? String))
        await waitForCodemodeIdle(timeoutSeconds: 5)
        let stopped = ContinuousClock.now - abortStart
        #expect(CodemodeAdmission.running == 0)
        #expect(stopped < .seconds(2), "stop took \(stopped)")
    }

    @Test func appAbortFailsRunningScriptsWithAReadableError() async throws {
        let session = try await CodemodeSession(
            limits: CodemodeLimits(memoryLimitBytes: 16 * 1024 * 1024, computeBudget: .seconds(60)),
            steps: [codemodeCall("while (true) {}", id: "cm-app-abort"), ["type": "text", "text": "Stopped."]]
        )
        defer { Task { await session.close() } }
        let submitted = try json(try await session.runtime.call("submit", "spin", "app-abort-1"))
        let deadline = ContinuousClock.now + .seconds(5)
        while await session.runtime.runningCodemodeScripts() == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        CodemodeAdmission.abortAll(.memoryPressure)
        let settled = try json(try await session.runtime.call("wait", try #require(submitted["submissionId"] as? String)))
        #expect(settled["status"] as? String == "done", "\(settled)")
        await waitForCodemodeIdle(timeoutSeconds: 5)
        #expect(CodemodeAdmission.running == 0)
        let results = try await session.results()
        #expect(results.first?.isError == true && results.first?.text.contains("low on memory") == true, "\(results)")
    }

    // MARK: 4. Memory, stack and store limits

    @Test func memoryStackAndStoreLimitsFailCleanly() async throws {
        let session = try await CodemodeSession(steps: [
            codemodeCall(#"const a = []; while (true) a.push("x".repeat(1048576) + a.length);"#, id: "cm-grow"),
            codemodeCall("const big = new Uint8Array(64 * 1024 * 1024); return big.length;", id: "cm-big"),
            codemodeCall("function f() { return f(); } return f();", id: "cm-recurse"),
            codemodeCall(#"store("big", "x".repeat(300 * 1024));"#, id: "cm-store-value"),
            codemodeCall(#"for (let i = 0; i < 6; i++) store("k" + i, "x".repeat(200 * 1024));"#, id: "cm-store-total"),
            codemodeCall(#"for (let i = 0; i <= 100000; i++) text("a");"#, id: "cm-output-items"),
            codemodeCall(#"return "healthy";"#, id: "cm-healthy"),
            ["type": "text", "text": "Done."],
        ])
        defer { Task { await session.close() } }
        let before = physicalFootprint()
        let settled = try await session.turn()
        let after = physicalFootprint()
        #expect(settled["status"] as? String == "done", "\(settled)")
        let results = try await session.results()
        try #require(results.count == 7, "\(results)")
        #expect(results[0].isError && results[0].text.lowercased().contains("out of memory"), "\(results[0].text)")
        #expect(results[1].isError && (results[1].text.lowercased().contains("out of memory") || results[1].text.contains("RangeError")), "\(results[1].text)")
        #expect(results[2].isError && (results[2].text.contains("stack") || results[2].text.contains("RangeError")), "\(results[2].text)")
        #expect(results[3].isError && results[3].text.contains("RangeError"), "\(results[3].text)")
        #expect(results[4].isError && results[4].text.contains("RangeError"), "\(results[4].text)")
        #expect(results[5].isError && results[5].text.contains("RangeError"), "\(results[5].text)")
        #expect(!results[6].isError && results[6].text.contains("healthy"), "\(results[6].text)")
        let grown = after > before ? after - before : 0
        #expect(grown < 256 * 1024 * 1024, "footprint grew \(grown / 1024 / 1024) MiB")
    }

    // MARK: 5. Durable replay and concurrency

    @Test func aKilledScriptResumesFromItsJournalWithoutRerunningCalls() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let limits = CodemodeLimits(memoryLimitBytes: 16 * 1024 * 1024, computeBudget: .seconds(120))
        // Call 1 records what the VM saw; the spin keeps the script running while the test kills the runtime; call 2
        // runs only in the second life.
        let script = """
        const seen = JSON.stringify([Date.now(), Math.random(), new Date(0).getTimezoneOffset()]);
        await tools.write({ path: "first.txt", content: seen });
        let i = 0;
        while (i < 8000000) i++;
        const gate = await tools.read({ path: "gate.txt" });
        store("resumed", true);
        return seen + " " + gate;
        """
        try "open\n".write(to: sandbox.workspace.appendingPathComponent("gate.txt"), atomically: true, encoding: .utf8)
        var configuration = sandbox.configuration
        configuration.codemode = limits

        await waitForCodemodeIdle()
        let first = try await PiRuntime(configuration: configuration)
        _ = try await first.call("open", fauxOpen([codemodeCall(script, id: "cm-durable"), ["type": "text", "text": "never"]]))
        let submitted = try json(try await first.call("submit", "durable", "durable-1"))
        let submissionId = try #require(submitted["submissionId"] as? String)
        let firstURL = sandbox.workspace.appendingPathComponent("first.txt")
        let deadline = ContinuousClock.now + .seconds(20)
        while !FileManager.default.fileExists(atPath: firstURL.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let firstSeen = try String(contentsOf: firstURL, encoding: .utf8)
        // Let the journal commit land, then kill while the script spins.
        try await Task.sleep(for: .milliseconds(300))
        #expect(await first.runningCodemodeScripts() == 1)
        await first.tearDown()
        await waitForCodemodeIdle()
        try "changed after the call".write(to: firstURL, atomically: true, encoding: .utf8)

        let second = try await PiRuntime(configuration: configuration)
        _ = try await second.call("open", fauxOpen([
            ["type": "text", "text": "Resumed."],
            codemodeCall(#"return "loaded " + JSON.stringify(load("resumed"));"#, id: "cm-after-resume"),
            ["type": "text", "text": "Done."],
        ]))
        _ = try await second.call("resume")
        let settled = try json(try await second.call("wait", submissionId))
        #expect(settled["status"] as? String == "done", "\(settled)")
        // Call 1 replayed from the journal: the file keeps the change made after it.
        #expect(try String(contentsOf: firstURL, encoding: .utf8) == "changed after the call")

        let submittedAgain = try json(try await second.call("submit", "load", "durable-2"))
        _ = try await second.call("wait", try #require(submittedAgain["submissionId"] as? String))
        let transcript = try jsonArray(try await second.call("transcript"))
        let results = transcript.filter { $0["kind"] as? String == "pi.tool-result" }.compactMap { $0["text"] as? String }
        try #require(results.count == 2, "\(transcript)")
        // The replay saw the same clock, randomness and timezone as the first life, and call 2 ran live.
        #expect(results[0].contains(firstSeen), "\(results[0]) vs \(firstSeen)")
        #expect(results[0].contains("open"), "\(results[0])")
        #expect(results[1].contains("loaded true"), "\(results[1])")
        _ = try await second.call("close")
        await second.tearDown(retainDatabase: false)
    }

    @Test func aThirdConcurrentScriptWaitsForASlot() async throws {
        await waitForCodemodeIdle()
        #expect(CodemodeAdmission.maxConcurrent == 2)
        let limits = CodemodeLimits(memoryLimitBytes: 16 * 1024 * 1024)
        let ignore = CodemodeWorker.Callbacks(message: { _ in }, failure: { _, _ in })
        let first = try CodemodeWorker(limits: limits, callbacks: ignore)
        let second = try CodemodeWorker(limits: limits, callbacks: ignore)
        #expect(throws: CodemodeWorker.Failure.self) { try CodemodeWorker(limits: limits, callbacks: ignore) }

        // A session's script fails to start while both slots are taken, with the admission error.
        let session = try await CodemodeSession(steps: [
            codemodeCall(#"return "ran";"#, id: "cm-busy"),
            ["type": "text", "text": "Busy."],
            codemodeCall(#"return "ran";"#, id: "cm-free"),
            ["type": "text", "text": "Free."],
        ], waitForIdle: false)
        defer { Task { await session.close() } }
        try await session.turn()
        first.stop()
        second.stop()
        await waitForCodemodeIdle()
        try await session.turn()
        let results = try await session.results()
        try #require(results.count == 2, "\(results)")
        #expect(results[0].isError && results[0].text.contains("already running"), "\(results[0].text)")
        #expect(!results[1].isError && results[1].text.contains("ran"), "\(results[1].text)")
    }

    @Test func performAfterWorkerExitDropsBlocksAndFreesWorker() async throws {
        await waitForCodemodeIdle()
        weak var weakWorker: CodemodeWorker?
        do {
            let worker = try CodemodeWorker(
                limits: CodemodeLimits(memoryLimitBytes: 16 * 1024 * 1024),
                callbacks: .init(message: { _ in }, failure: { _, _ in })
            )
            weakWorker = worker
            worker.stop()
            await waitForCodemodeIdle()
            // Calls after thread exit must not queue strongly-capturing blocks into pending.
            worker.post("{}")
            worker.stop()
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while weakWorker != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(weakWorker == nil, "CodemodeWorker leaked after post-exit perform")
    }

    // MARK: Bundle pin

    @Test func bundledWasmMatchesTheLock() throws {
        let lockURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("bundle.lock")
        let lock = try json(String(contentsOf: lockURL, encoding: .utf8))
        let pinned = try #require(((lock["codemode"] as? [String: Any])?["quickjsWasm"] as? [String: Any])?["sha256"] as? String)
        let wasm = try Data(contentsOf: try CodemodeWorker.resource("quickjs", "wasm"))
        #expect(sha256Hex(wasm) == pinned)
    }
}
