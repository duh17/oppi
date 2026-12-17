import Foundation
import JavaScriptCore
import os
import Synchronization

/// What a codemode script may use on this device. The app picks the heap per device class.
public struct CodemodeLimits: Sendable, Equatable {
    /// QuickJS heap cap of one script's VM.
    public var memoryLimitBytes: Int
    /// Time a script may spend computing, summed over its slices; waiting on a tool does not count.
    public var computeBudget: Duration
    /// Time from start to finish, waiting included.
    public var wallClockLimit: Duration

    public init(
        memoryLimitBytes: Int = CodemodeLimits.phoneHeapBytes,
        computeBudget: Duration = .seconds(30),
        wallClockLimit: Duration = .seconds(300)
    ) {
        self.memoryLimitBytes = memoryLimitBytes
        self.computeBudget = computeBudget
        self.wallClockLimit = wallClockLimit
    }

    /// iPhone heap per script.
    public static let phoneHeapBytes = 32 * 1024 * 1024
    /// iPad and Mac heap per script.
    public static let largeHeapBytes = 64 * 1024 * 1024
}

/// Why a host stopped scripts that were still running.
public enum CodemodeAbortReason: Sendable {
    case memoryPressure

    var message: String {
        switch self {
        case .memoryPressure: "The device ran low on memory, so the script was stopped."
        }
    }
}

/// Process-wide cap on codemode VMs: each VM holds its own heap and thread, so at most this many run at once
/// across every session. A slot frees when a worker's thread has exited, not when its script settled.
public enum CodemodeAdmission {
    private static let state = Mutex<(running: Int, workers: [ObjectIdentifier: WeakWorker])>((0, [:]))

    struct WeakWorker {
        weak var worker: CodemodeWorker?
    }

    /// 2, or 1 on a device with less than 4 GiB of memory.
    public static let maxConcurrent = ProcessInfo.processInfo.physicalMemory < 4 * 1024 * 1024 * 1024 ? 1 : 2

    /// VMs whose threads are alive now.
    public static var running: Int {
        state.withLock { $0.running }
    }

    static func admit(_ worker: CodemodeWorker) throws {
        try state.withLock { value in
            guard value.running < maxConcurrent else {
                throw CodemodeWorker.Failure.busy(maxConcurrent)
            }
            value.running += 1
            value.workers[ObjectIdentifier(worker)] = WeakWorker(worker: worker)
        }
    }

    static func release(_ worker: CodemodeWorker) {
        state.withLock { value in
            if value.workers.removeValue(forKey: ObjectIdentifier(worker)) != nil {
                value.running -= 1
            }
        }
    }

    /// Stops every running script with `reason`. Each fails as a sandbox failure, which ends its call with an error
    /// the model reads; a session that must resume its script later is torn down instead (`PiRuntime.tearDown`).
    public static func abortAll(_ reason: CodemodeAbortReason) {
        let workers = state.withLock { value in value.workers.values.compactMap(\.worker) }
        for worker in workers {
            worker.abort(reason)
        }
    }
}

/// One codemode script's VM: a fresh `JSVirtualMachine` and `JSContext` on a thread of its own, running
/// `codemode-worker.js` (pi-codemode's VM driver over quickjs-wasi). The thread runs a run loop, so the VM's
/// deferred work (WebAssembly instantiation, garbage collection timers) has one to post to.
///
/// The context gets only `__codemodeHost`: post a protocol message, poll for an interrupt, mark compute slices,
/// read quickjs.wasm, read a clock. Callbacks run on the worker's thread; the owner hops to its own queue.
final class CodemodeWorker: @unchecked Sendable {
    enum Failure: Error, CustomStringConvertible {
        case busy(Int)
        case missingResource(String)

        var description: String {
            switch self {
            case let .busy(limit):
                "\(limit) codemode \(limit == 1 ? "script is" : "scripts are") already running on this device; try again when one finishes"
            case let .missingResource(name):
                "\(name) is missing from PiDeviceKit's resources"
            }
        }
    }

    struct Callbacks: Sendable {
        /// A protocol message from the VM, JSON.
        var message: @Sendable (String) -> Void
        /// A failure outside the protocol: `timeout`, `aborted` or `sandbox`.
        var failure: @Sendable (_ kind: String, _ message: String) -> Void
        /// The thread exited and the VM is gone.
        var exit: @Sendable () -> Void = {}
    }

    /// Why the VM was interrupted; the first reason wins.
    private enum Interrupt: Int {
        case none = 0
        case stopped
        case budget
        case wallClock
        case aborted
    }

    private static let logger = Logger(subsystem: "PiDeviceKit", category: "codemode")

    static func resource(_ name: String, _ ext: String) throws -> URL {
        guard let url = Bundle.module.url(forResource: name, withExtension: ext) else {
            throw Failure.missingResource("\(name).\(ext)")
        }
        return url
    }

    private static let sources = Mutex<(worker: String, wasm: Data)?>(nil)

    static func loadSources() throws -> (worker: String, wasm: Data) {
        try sources.withLock { cached in
            if let cached { return cached }
            let worker = try String(contentsOf: resource("codemode-worker", "js"), encoding: .utf8)
            let wasm = try Data(contentsOf: resource("quickjs", "wasm"), options: .mappedIfSafe)
            cached = (worker, wasm)
            return (worker, wasm)
        }
    }

    let limits: CodemodeLimits
    private let callbacks: Callbacks
    private let interrupt = Atomic<Int>(Interrupt.none.rawValue)
    /// Set by `stop()`: no callback fires after it.
    private let silenced = Atomic<Bool>(false)
    private let lock = NSLock()
    private var runLoop: CFRunLoop?
    private var pending: [@Sendable () -> Void] = []
    private var threadExited = false
    private var wallTimer: DispatchSourceTimer?

    // Worker thread only.
    private var context: JSContext?
    private var finished = false
    private var sliceStarted: ContinuousClock.Instant?
    private var computed: Duration = .zero
    private var terminalSent = false

    /// Admits the VM (throwing when the device runs its maximum) and starts its thread; nothing runs until `start`.
    init(limits: CodemodeLimits, callbacks: Callbacks) throws {
        self.limits = limits
        self.callbacks = callbacks
        let sources = try Self.loadSources()
        try CodemodeAdmission.admit(self)
        let thread = Thread { [self] in run(sources: sources) }
        thread.name = "PiDeviceKit.codemode"
        thread.qualityOfService = .userInitiated
        // JavaScriptCore runs WebAssembly frames on the native stack; give it the main thread's room.
        thread.stackSize = 8 * 1024 * 1024
        thread.start()
    }

    /// Runs pi-codemode's `VmStartData` (JSON) and arms the wall-clock cap.
    func start(dataJSON: String) {
        armWallClock()
        perform { [self] in
            call("start", dataJSON)
        }
    }

    /// Delivers a host-to-worker protocol message (JSON).
    func post(_ json: String) {
        perform { [self] in
            call("deliver", json)
        }
    }

    /// Ends the VM; no callback fires after this returns, and the thread exits as soon as the VM yields.
    func stop() {
        silenced.store(true, ordering: .sequentiallyConsistent)
        flag(.stopped)
        perform { [self] in
            finish()
        }
    }

    /// Stops a running script from outside (memory pressure): it fails as a sandbox failure. Not `aborted`: pi-durable
    /// reads that as the host closing the sandbox and leaves the call waiting for its turn to end.
    func abort(_ reason: CodemodeAbortReason) {
        guard flag(.aborted) else { return }
        report(failure: "sandbox", reason.message)
        perform { [self] in
            finish()
        }
    }

    /// Speed test: compiles quickjs.wasm and creates one VM, returning `{ compileMs, createMs }` as JSON.
    func probe(memoryLimitBytes: Int, completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        perform { [self] in
            guard let worker = context?.objectForKeyedSubscript("__codemodeWorker") else {
                return completion(.failure(Failure.missingResource("codemode-worker.js")))
            }
            let promise = worker.invokeMethod("probe", withArguments: [memoryLimitBytes])
            let settle: @convention(block) (JSValue, Bool) -> Void = { value, ok in
                let text = value.toString() ?? ""
                completion(ok ? .success(text) : .failure(PiRuntime.Failure.script(text)))
            }
            let resolver = context?.evaluateScript("(value, settle) => Promise.resolve(value).then((v) => settle(v, true), (e) => settle(String(e), false))")
            _ = resolver?.call(withArguments: [promise as Any, JSValue(object: settle, in: context) as Any])
        }
    }

    // MARK: Interrupts

    /// Records the first reason to interrupt; false when another came first.
    @discardableResult
    private func flag(_ reason: Interrupt) -> Bool {
        interrupt.compareExchange(expected: Interrupt.none.rawValue, desired: reason.rawValue, ordering: .sequentiallyConsistent).exchanged
    }

    private var interruptReason: Interrupt {
        Interrupt(rawValue: interrupt.load(ordering: .sequentiallyConsistent)) ?? .none
    }

    private func armWallClock() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        let components = limits.wallClockLimit.components
        let nanoseconds = Int(clamping: components.seconds) &* 1_000_000_000 &+ Int(components.attoseconds / 1_000_000_000)
        timer.schedule(deadline: .now() + .nanoseconds(max(nanoseconds, 0)))
        timer.setEventHandler { [weak self] in
            guard let self, flag(.wallClock) else { return }
            report(failure: "timeout", "Script ran longer than its \(Self.format(limits.wallClockLimit)) limit")
            perform { [self] in finish() }
        }
        let armed = lock.withLock { () -> Bool in
            guard !threadExited else { return false }
            wallTimer = timer
            return true
        }
        if !armed {
            timer.cancel()
        }
        timer.resume()
    }

    private static func format(_ duration: Duration) -> String {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return seconds >= 1 ? "\(Int(seconds.rounded())) s" : "\(Int((seconds * 1000).rounded())) ms"
    }

    /// Polled by QuickJS while the script computes (worker thread).
    private func shouldInterrupt() -> Bool {
        if interruptReason != .none { return true }
        guard let sliceStarted else { return false }
        if computed + (ContinuousClock.now - sliceStarted) > limits.computeBudget {
            flag(.budget)
            return true
        }
        return false
    }

    // MARK: Callbacks

    private func report(failure kind: String, _ message: String) {
        guard !silenced.load(ordering: .sequentiallyConsistent) else { return }
        callbacks.failure(kind, message)
    }

    /// A message the VM posted (worker thread). After an interrupt, its terminal message is the interrupt's
    /// consequence: report what caused it instead, as pi-codemode's inline launcher does.
    private func forward(_ json: String) {
        guard !silenced.load(ordering: .sequentiallyConsistent), !terminalSent else { return }
        let terminal = json.hasPrefix(#"{"type":"done""#) || json.hasPrefix(#"{"type":"crash""#)
        switch interruptReason {
        case .none:
            if terminal { terminalSent = true }
            callbacks.message(json)
        case .budget:
            guard terminal else { return }
            terminalSent = true
            callbacks.failure("timeout", "Script used up its compute budget of \(Self.format(limits.computeBudget))")
        case .stopped, .wallClock, .aborted:
            // Already reported, or the owner asked for silence.
            return
        }
    }

    // MARK: Worker thread

    private func perform(_ block: @escaping @Sendable () -> Void) {
        lock.lock()
        if threadExited {
            lock.unlock()
            return
        }
        if let runLoop {
            lock.unlock()
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue, block)
            CFRunLoopWakeUp(runLoop)
        } else {
            pending.append(block)
            lock.unlock()
        }
    }

    private func call(_ method: String, _ argument: String) {
        guard !finished, let worker = context?.objectForKeyedSubscript("__codemodeWorker") else { return }
        worker.invokeMethod(method, withArguments: [argument])
        if let exception = context?.exception {
            context?.exception = nil
            crash("codemode worker \(method) threw: \(exception)")
        }
    }

    private func crash(_ message: String) {
        guard !terminalSent else { return }
        terminalSent = true
        Self.logger.error("\(message, privacy: .public)")
        report(failure: "sandbox", message)
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        context?.objectForKeyedSubscript("__codemodeWorker")?.invokeMethod("dispose", withArguments: [])
        context?.exception = nil
        lock.withLock {
            wallTimer?.cancel()
            wallTimer = nil
        }
        CFRunLoopStop(CFRunLoopGetCurrent())
    }

    private func run(sources: (worker: String, wasm: Data)) {
        autoreleasepool {
            defer {
                lock.withLock {
                    threadExited = true
                    runLoop = nil
                    pending.removeAll()
                    wallTimer?.cancel()
                    wallTimer = nil
                }
                self.context = nil
            }
            let machine = JSVirtualMachine()
            guard let context = JSContext(virtualMachine: machine) else {
                crash("JSContext could not be created")
                return
            }
            context.name = "PiDeviceKit codemode"
            context.exceptionHandler = { context, exception in
                context?.exception = exception
            }
            self.context = context
            installHost(in: context, wasm: sources.wasm)
            context.evaluateScript(sources.worker, withSourceURL: URL(string: "file:///codemode-worker.js"))
            if let exception = context.exception {
                context.exception = nil
                crash("codemode worker failed to load: \(exception)")
                finished = true
            }

            // A port keeps the run loop running while the worker waits for its next message.
            let port = Port()
            RunLoop.current.add(port, forMode: .default)
            let blocks: [@Sendable () -> Void] = lock.withLock {
                runLoop = CFRunLoopGetCurrent()
                defer { pending.removeAll() }
                return pending
            }
            for block in blocks {
                block()
            }
            while !finished {
                _ = CFRunLoopRunInMode(.defaultMode, 60, false)
            }
            RunLoop.current.remove(port, forMode: .default)
        }
        CodemodeAdmission.release(self)
        callbacks.exit()
    }

    private func installHost(in context: JSContext, wasm: Data) {
        let host = JSValue(newObjectIn: context)!
        let post: @convention(block) (String) -> Void = { [unowned self] json in forward(json) }
        let shouldInterrupt: @convention(block) () -> Bool = { [unowned self] in self.shouldInterrupt() }
        let sliceBegin: @convention(block) () -> Void = { [unowned self] in sliceStarted = ContinuousClock.now }
        let sliceEnd: @convention(block) () -> Void = { [unowned self] in
            if let started = sliceStarted { computed += ContinuousClock.now - started }
            sliceStarted = nil
        }
        let wasmBytes: @convention(block) () -> JSValue = {
            let context = JSContext.current()!
            return wasm.withUnsafeBytes { PiRuntime.makeBytes($0, in: context) }
        }
        let origin = ContinuousClock.now
        let now: @convention(block) () -> Double = {
            let elapsed = ContinuousClock.now - origin
            return Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        }
        let crash: @convention(block) (String) -> Void = { [unowned self] message in self.crash(message) }
        let memoryLimit = limits.memoryLimitBytes
        let memoryLimitBytes: @convention(block) () -> Int = { memoryLimit }
        host.setObject(memoryLimitBytes, forKeyedSubscript: "memoryLimitBytes" as NSString)
        host.setObject(post, forKeyedSubscript: "post" as NSString)
        host.setObject(shouldInterrupt, forKeyedSubscript: "shouldInterrupt" as NSString)
        host.setObject(sliceBegin, forKeyedSubscript: "sliceBegin" as NSString)
        host.setObject(sliceEnd, forKeyedSubscript: "sliceEnd" as NSString)
        host.setObject(wasmBytes, forKeyedSubscript: "wasm" as NSString)
        host.setObject(now, forKeyedSubscript: "now" as NSString)
        host.setObject(crash, forKeyedSubscript: "crash" as NSString)
        context.setObject(host, forKeyedSubscript: "__codemodeHost" as NSString)
    }
}
