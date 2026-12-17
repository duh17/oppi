import Darwin
import Foundation
import JavaScriptCore
import Synchronization

/// A one-tap measure of codemode on this device: how fast quickjs.wasm compiles and a VM starts, a fixed CPU
/// benchmark, how fast a spinning script stops, what a script that fills its heap gets, and what a full VM costs
/// in memory. Runs the same worker as codemode itself, with no network and no session.
public enum CodemodeSpeedTest {
    /// One measured line, with its gate when the design sets one.
    public struct Line: Sendable, Equatable {
        public var name: String
        public var value: String
        public var gate: String?
        /// Nil when the line has no gate.
        public var passed: Bool?
    }

    public struct Report: Sendable, Equatable {
        public var lines: [Line]
        /// Every gated line passed.
        public var passed: Bool { lines.allSatisfy { $0.passed != false } }

        /// Plain text to paste into a chat.
        public var text: String {
            var rows = ["Oppi codemode speed test: \(passed ? "PASS" : "FAIL")"]
            for line in lines {
                var row = "\(line.name): \(line.value)"
                if let gate = line.gate, let passed = line.passed {
                    row += " (\(gate): \(passed ? "pass" : "FAIL"))"
                }
                rows.append(row)
            }
            return rows.joined(separator: "\n")
        }
    }

    /// The design's gates (Stage 4a).
    public static let compileGateMs = 100.0
    public static let interruptGateMs = 100.0

    /// False when WebAssembly is disabled in JavaScriptCore (for example, iOS Lockdown Mode).
    /// Checked once on demand so nothing runs while the on-device host is off.
    public static var isWebAssemblyAvailable: Bool {
        webAssemblyAvailable
    }

    private static let webAssemblyAvailable: Bool = {
        JSContext()?.evaluateScript("typeof WebAssembly")?.toString() == "object"
    }()

    /// The benchmark script: integer math, string building and JSON, about what a data-processing script does.
    /// About 0.1 s with a JIT and about 1 s without one (macOS jsc with `JSC_useJIT=0`, which iOS apps get).
    static let benchmarkScript = """
    let primes = 0;
    for (let n = 2; n < 20000; n++) {
      let prime = true;
      for (let d = 2; d * d <= n; d++) if (n % d === 0) { prime = false; break; }
      if (prime) primes++;
    }
    let text = "";
    for (let i = 0; i < 5000; i++) text += i.toString(36);
    const rows = JSON.parse(JSON.stringify(Array.from({ length: 5000 }, (_, i) => ({ i, name: "row" + i }))));
    return primes + ":" + text.length + ":" + rows.length;
    """

    /// Runs every measure in turn. `memoryLimitBytes` is the heap a script gets on this device.
    public static func run(memoryLimitBytes: Int, deviceName: String) async -> Report {
        var lines: [Line] = [Line(name: "Device", value: deviceName)]
        let context = JSContext()
        let hasWasm = context?.evaluateScript("typeof WebAssembly")?.toString() == "object"
        lines.append(Line(
            name: "WebAssembly",
            value: hasWasm ? "available" : "unavailable (Lockdown Mode?)",
            gate: "available",
            passed: hasWasm
        ))
        guard hasWasm else { return Report(lines: lines) }
        lines.append(Line(name: "Heap limit", value: "\(memoryLimitBytes / 1024 / 1024) MiB"))
        let limits = CodemodeLimits(memoryLimitBytes: memoryLimitBytes, computeBudget: .seconds(60), wallClockLimit: .seconds(120))

        do {
            let probe = try json(try await probe(limits: limits))
            let compileMs = (probe["compileMs"] as? Double) ?? .nan
            let createMs = (probe["createMs"] as? Double) ?? .nan
            lines.append(Line(name: "quickjs.wasm compile", value: ms(compileMs), gate: "< \(Int(compileGateMs)) ms", passed: compileMs < compileGateMs))
            lines.append(Line(name: "QuickJS create", value: ms(createMs)))
        } catch {
            lines.append(Line(name: "quickjs.wasm compile", value: "failed: \(error)", gate: "< \(Int(compileGateMs)) ms", passed: false))
        }

        let benchmark = await runScript(benchmarkScript, limits: limits)
        lines.append(Line(
            name: "CPU benchmark (VM start included)",
            value: benchmark.ok ? "\(ms(benchmark.elapsedMs)) → \(benchmark.detail)" : "failed: \(benchmark.detail)"
        ))

        let stop = await stopLatency(limits: limits)
        lines.append(Line(
            name: "Stop latency, while (true) {}",
            value: stop.map(ms) ?? "did not stop within 10 s",
            gate: "< \(Int(interruptGateMs)) ms",
            passed: stop.map { $0 < interruptGateMs } ?? false
        ))

        let before = physicalFootprint()
        let oom = await runScript(#"const a = []; while (true) a.push("x".repeat(1048576) + a.length);"#, limits: limits, sampleFootprint: true)
        // Give the allocator a second to reclaim pages from the exited VM before reading the footprint.
        try? await Task.sleep(for: .seconds(1))
        let after = physicalFootprint()
        let clean = !oom.ok && oom.detail.lowercased().contains("out of memory")
        lines.append(Line(
            name: "\(memoryLimitBytes / 1024 / 1024) MiB out of memory",
            value: clean ? "returned cleanly in \(ms(oom.elapsedMs))" : "unexpected: \(oom.detail)",
            gate: "returns cleanly",
            passed: clean
        ))
        lines.append(Line(name: "Footprint with a full VM", value: "+\(mib(Int64(oom.footprint) - Int64(before)))"))
        lines.append(Line(name: "Footprint after the VM exits", value: "\(Int64(after) >= Int64(before) ? "+" : "")\(mib(Int64(after) - Int64(before)))"))
        return Report(lines: lines)
    }

    // MARK: Measures

    private static func probe(limits: CodemodeLimits) async throws -> String {
        let worker = try CodemodeWorker(limits: limits, callbacks: .init(message: { _ in }, failure: { _, _ in }))
        defer { worker.stop() }
        return try await withCheckedThrowingContinuation { continuation in
            worker.probe(memoryLimitBytes: limits.memoryLimitBytes) { continuation.resume(with: $0) }
        }
    }

    private struct ScriptOutcome {
        var ok: Bool
        var detail: String
        var elapsedMs: Double
        var footprint: UInt64 = 0
    }

    /// Runs `code` as a script with no tools and waits for its result.
    private static func runScript(_ code: String, limits: CodemodeLimits, sampleFootprint: Bool = false) async -> ScriptOutcome {
        let data: [String: Any] = [
            "code": code, "tools": [], "globals": [], "pendingNamespaces": [],
            "memoryLimitBytes": limits.memoryLimitBytes, "store": [:],
        ]
        guard let dataJSON = try? String(decoding: JSONSerialization.data(withJSONObject: data), as: UTF8.self) else {
            return ScriptOutcome(ok: false, detail: "bad start data", elapsedMs: 0)
        }
        let once = Once<ScriptOutcome>()
        let started = ContinuousClock.now
        let elapsed: @Sendable () -> Double = { milliseconds(ContinuousClock.now - started) }
        do {
            let worker = try CodemodeWorker(limits: limits, callbacks: .init(
                message: { text in
                    guard let message = try? json(text), message["type"] as? String == "done" || message["type"] as? String == "crash" else { return }
                    let footprint = sampleFootprint ? physicalFootprint() : 0
                    if message["ok"] as? Bool == true {
                        once.set(ScriptOutcome(ok: true, detail: (message["value"] as? String) ?? "", elapsedMs: elapsed(), footprint: footprint))
                    } else {
                        let error = (message["error"] as? String).flatMap { try? json($0)["message"] as? String }
                        once.set(ScriptOutcome(ok: false, detail: error ?? (message["message"] as? String) ?? text, elapsedMs: elapsed(), footprint: footprint))
                    }
                },
                failure: { kind, text in once.set(ScriptOutcome(ok: false, detail: "\(kind): \(text)", elapsedMs: elapsed())) }
            ))
            worker.start(dataJSON: dataJSON)
            let outcome = await once.value(timeout: .seconds(30)) ?? ScriptOutcome(ok: false, detail: "no result within 30 s", elapsedMs: elapsed())
            worker.stop()
            await waitForExit()
            return outcome
        } catch {
            return ScriptOutcome(ok: false, detail: "\(error)", elapsedMs: 0)
        }
    }

    /// Milliseconds from asking a spinning script's VM to stop until its thread has exited.
    private static func stopLatency(limits: CodemodeLimits) async -> Double? {
        let data = #"{"code":"while (true) {}","tools":[],"globals":[],"pendingNamespaces":[],"store":{}}"#
        let exited = Once<ContinuousClock.Instant>()
        guard let worker = try? CodemodeWorker(limits: limits, callbacks: .init(
            message: { _ in }, failure: { _, _ in }, exit: { exited.set(ContinuousClock.now) }
        )) else { return nil }
        worker.start(dataJSON: data)
        // Let the VM start and spin.
        try? await Task.sleep(for: .milliseconds(500))
        let asked = ContinuousClock.now
        worker.stop()
        guard let end = await exited.value(timeout: .seconds(10)) else { return nil }
        return milliseconds(end - asked)
    }

    private static func waitForExit() async {
        let deadline = ContinuousClock.now + .seconds(10)
        while CodemodeAdmission.running > 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: Helpers

    private static func json(_ text: String) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw PiRuntime.Failure.script("not a JSON object: \(text)")
        }
        return object
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func ms(_ value: Double) -> String {
        String(format: value < 10 ? "%.1f ms" : "%.0f ms", value)
    }

    private static func mib(_ bytes: Int64) -> String {
        String(format: "%.1f MiB", Double(bytes) / 1024 / 1024)
    }

    /// The process's physical footprint, the number jetsam judges.
    static func physicalFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(task_self_trap(), task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}

/// A value set once from any thread and awaited with a timeout.
private final class Once<Value: Sendable>: Sendable {
    private let state = Mutex<(value: Value?, waiters: [CheckedContinuation<Value?, Never>])>((nil, []))

    func set(_ value: Value) {
        let waiters: [CheckedContinuation<Value?, Never>] = state.withLock { state in
            guard state.value == nil else { return [] }
            state.value = value
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(returning: value) }
    }

    func value(timeout: Duration) async -> Value? {
        await withTaskGroup(of: Value?.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    let ready: Value? = self.state.withLock { state in
                        if let value = state.value { return value }
                        state.waiters.append(continuation)
                        return nil
                    }
                    if let ready { continuation.resume(returning: ready) }
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if first == nil {
                // Release a waiter still parked so the group can finish.
                let waiters = state.withLock { state in
                    defer { state.waiters.removeAll() }
                    return state.waiters
                }
                for waiter in waiters { waiter.resume(returning: nil) }
            }
            return first
        }
    }
}
