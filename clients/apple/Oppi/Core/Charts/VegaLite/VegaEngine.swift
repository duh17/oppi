import Foundation
import JavaScriptCore
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "VegaEngine")

/// The official Vega engine for a chart outside the native subset: Vega-Lite
/// 6.5 and Vega 6.4, shipped in the app (`Resources/VegaEngine`, vendored by
/// `scripts/vendor-vega-engine.ts`), run headless in a `JSContext` on its own
/// serial queue, never the main thread. A spec goes in as JSON, data inline;
/// a scenegraph comes out (`VegaScene`). Nothing reaches the network and
/// nothing is generated as code: expressions run through `vega-interpreter`,
/// and `VegaEngineBridge.js` is the only app script.
///
/// - The context loads on the first chart that needs it, or earlier through
///   `warmUp()` (0.06–0.38 s on an iPhone 16 Pro), and a throwaway chart then
///   warms the code paths every chart runs.
/// - Charts wait in `pending`, here under the lock, and the context's queue
///   takes them one at a time; a chart whose requester is cancelled before it
///   starts is dropped.
/// - Each chart has `chartBudget` from when it starts. A chart past it shows
///   its card and its context is abandoned: JavaScriptCore has no public way
///   to stop a running script, so the run goes on until it returns and frees
///   its context. The charts still waiting move to a fresh context at once.
///   While an abandoned run is alive no new context starts: a chart asked for
///   then gets the uncached "busy" card, so at most one runaway run and one
///   fresh context hold memory.
/// - Memory: the loaded engine is 10–20 MB; `release()` (a memory warning)
///   drops an idle one. Rows stop at `maxRows`, generated ones included
///   (`VegaEngineInput`, and the bridge's capped `sequence()`), and a scene over
///   `maxSceneBytes` is not decoded.
final class VegaEngine: @unchecked Sendable {
    static let shared = VegaEngine()

    /// One chart's run, from when it starts on the engine's queue.
    static let chartBudget: Duration = .seconds(2)
    /// Rows a chart may hand the engine or make in it. On the phone a run
    /// costs about 45–115 µs a row (2,000 rows draw in 0.27 s), so this keeps
    /// a chart well inside its budget.
    static let maxRows = 5_000
    static let maxSceneBytes = 4 * 1024 * 1024

    /// Why a chart did not draw. A transient failure (over the time budget,
    /// the engine busy, the requester gone) may not happen next time, so it is
    /// never cached.
    struct Failure: Error, Equatable {
        let failure: VegaLiteFailure
        var isTransient = false
    }

    private let lock = NSLock()
    private var pending: [Job] = []
    private var current: Instance?
    /// Abandoned runs still going.
    private var abandoned = 0
    /// A chart has drawn on a live context, so the next one skips the load. Mirrored
    /// here (set under `lock`, from the queue that ran the chart) because a chart's
    /// preparation asks before it starts, off the engine's queue.
    private var hasDrawn = false

    /// No chart has drawn yet, so the chart asked for next pays to load the engine.
    /// `warmUp()` counts: the chart that starts it is the one that waited.
    var isCold: Bool { lock.withLock { !hasDrawn } }

    /// A chart the engine drew, and what it cost: its preparation's `app.chart_load`
    /// counts the time and whether the context had to load for it.
    struct Rendered: Sendable {
        let scene: VegaScene
        /// The run's share of the engine's queue: the bridge, Vega-Lite's
        /// compile and the scenegraph's encoding, in whole milliseconds.
        let ms: Int
        /// No chart had drawn on this context yet, so this run loaded the
        /// engine itself (0.06–0.38 s on an iPhone 16 Pro).
        let cold: Bool
    }

    /// The chart `spec` (Vega-Lite JSON, data inline) as Vega draws it, or why
    /// it does not: Vega-Lite's own error for a spec it rejects, the budget for
    /// one that runs too long. Cancelling the caller drops a chart that has not
    /// started; a started one runs to the end, so its scene can be cached.
    func render(spec: String) async -> Result<Rendered, Failure> {
        let job = Job(spec: spec)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard job.wait(continuation) else { return }
                enqueue(job)
            }
        } onCancel: {
            cancel(job)
        }
    }

    /// Loads the engine and draws a throwaway chart, off the main thread, so
    /// the first real chart does not pay for either.
    func warmUp() {
        let instance: Instance? = lock.withLock {
            guard abandoned == 0 else { return nil }
            return currentInstance()
        }
        guard let instance else { return }
        instance.queue.async { [self] in
            guard !instance.isWarm else { return }
            _ = instance.run(Self.warmUpSpec)
            lock.withLock { hasDrawn = true }
        }
    }

    /// Drops an idle engine; the next chart loads it again. Its context is
    /// freed on its own queue, never the caller's (the main thread).
    func release() {
        let idle: Instance? = lock.withLock {
            guard let current, !current.isRunning, pending.isEmpty else { return nil }
            self.current = nil
            hasDrawn = false
            return current
        }
        guard let idle else { return }
        idle.queue.async { withExtendedLifetime(idle) {} }
    }

    // MARK: Jobs

    private final class Job: @unchecked Sendable {
        let spec: String
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Result<VegaEngine.Rendered, Failure>, Never>?
        private var cancelled = false
        private var finished = false

        init(spec: String) { self.spec = spec }

        /// Holds the caller until `finish`; false when the caller was already
        /// cancelled (and so answered).
        func wait(_ continuation: CheckedContinuation<Result<VegaEngine.Rendered, Failure>, Never>) -> Bool {
            let answered = lock.withLock {
                guard !cancelled else { return true }
                self.continuation = continuation
                return false
            }
            if answered { continuation.resume(returning: .failure(Self.cancelledFailure)) }
            return !answered
        }

        /// Marks the job cancelled: a caller not yet waiting is answered at once.
        func markCancelled() {
            lock.withLock { cancelled = true }
        }

        /// The first answer wins: the run's, the watchdog's, or a cancel's.
        func finish(_ result: Result<VegaEngine.Rendered, Failure>) {
            let continuation: CheckedContinuation<Result<VegaEngine.Rendered, Failure>, Never>? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume(returning: result)
        }

        static let cancelledFailure = Failure(failure: .unavailable("cancelled"), isTransient: true)
    }

    /// The live instance, made when there is none. Under the lock.
    private func currentInstance() -> Instance {
        if let current { return current }
        let fresh = Instance()
        current = fresh
        return fresh
    }

    private func enqueue(_ job: Job) {
        let instance: Instance? = lock.withLock {
            guard abandoned == 0 else { return nil }
            pending.append(job)
            return currentInstance()
        }
        guard let instance else {
            job.finish(.failure(Self.busy))
            return
        }
        instance.queue.async { [self] in runNext(on: instance) }
    }

    private func cancel(_ job: Job) {
        job.markCancelled()
        let waiting: Bool = lock.withLock {
            guard let index = pending.firstIndex(where: { $0 === job }) else { return false }
            pending.remove(at: index)
            return true
        }
        if waiting { job.finish(.failure(Job.cancelledFailure)) }
    }

    /// Runs the oldest waiting chart on `instance`, unless it was abandoned.
    private func runNext(on instance: Instance) {
        let job: Job? = lock.withLock {
            guard current === instance, !pending.isEmpty else { return nil }
            instance.isRunning = true
            return pending.removeFirst()
        }
        guard let job else { return }
        let budget = Self.chartBudget
        let watchdog = DispatchWorkItem { [weak self] in
            self?.abandon(instance)
            logger.error("vega chart over its \(budget, privacy: .public) budget; engine abandoned")
            job.finish(.failure(Failure(failure: .tooLarge("took longer than \(Self.describe(budget)) to draw"), isTransient: true)))
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.seconds(budget), execute: watchdog)
        let result = instance.run(job.spec).mapError { Failure(failure: $0) }
        watchdog.cancel()
        job.finish(result)
        lock.withLock {
            instance.isRunning = false
            if instance.isAbandoned { abandoned -= 1 }
            if case .success = result { hasDrawn = true }
        }
    }

    /// Gives up on `instance`'s running chart: the charts waiting behind it
    /// move to a fresh instance, unless another abandoned run is still alive,
    /// when they get the busy card instead.
    private func abandon(_ instance: Instance) {
        let (fresh, moved, refused): (Instance?, Int, [Job]) = lock.withLock {
            guard current === instance, instance.isRunning, !instance.isAbandoned else { return (nil, 0, []) }
            instance.isAbandoned = true
            current = nil
            abandoned += 1
            guard !pending.isEmpty else { return (nil, 0, []) }
            guard abandoned == 1 else {
                defer { pending.removeAll() }
                return (nil, 0, pending)
            }
            return (currentInstance(), pending.count, [])
        }
        for job in refused { job.finish(.failure(Self.busy)) }
        guard let fresh else { return }
        for _ in 0 ..< moved { fresh.queue.async { [self] in runNext(on: fresh) } }
    }

    private static let busy = Failure(
        failure: .busy("the chart engine is still finishing a chart that took too long; open this again in a moment"),
        isTransient: true
    )

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private static func describe(_ duration: Duration) -> String {
        let seconds = seconds(duration)
        return seconds >= 1 ? "\(VegaLiteValue.formatNumber(seconds)) s" : "\(Int((seconds * 1000).rounded())) ms"
    }

    /// The Vega-Lite config every chart draws with (`VegaSceneTheme`), and the
    /// row cap the bridge's `sequence()` keeps.
    fileprivate static let options: String = {
        let options: [String: Any] = [
            "width": VegaSceneTheme.designWidth, "config": VegaSceneTheme.config(), "maxRows": maxRows,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: options)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }()

    /// What a warm-up draws: a bar, a line, and a point layer, the code paths
    /// nearly every chart runs.
    fileprivate static let warmUpSpec = """
    {"data": {"values": [{"a": "x", "b": 1}, {"a": "y", "b": 3}, {"a": "z", "b": 2}]},
     "layer": [{"mark": "bar", "encoding": {"x": {"field": "a", "type": "nominal"}, "y": {"field": "b", "type": "quantitative"}}},
               {"mark": {"type": "line", "point": true}, "encoding": {"x": {"field": "a", "type": "nominal"}, "y": {"field": "b", "type": "quantitative", "aggregate": "sum"}}}]}
    """
}

/// One `JSContext` and the serial queue that owns it. The context is
/// touched only on `queue`; `isRunning` and `isAbandoned` only under the
/// engine's lock.
private final class Instance: @unchecked Sendable {
    let queue = DispatchQueue(label: "org.oppi.vega-engine", qos: .userInitiated)
    var isRunning = false
    var isAbandoned = false
    private var context: JSContext?
    private var renderFunction: JSValue?
    private(set) var isWarm = false

    /// The bridge, then the three bundles, into a fresh context.
    private func load() -> Result<Void, VegaLiteFailure> {
        let start = ContinuousClock.now
        guard let context = JSContext(virtualMachine: JSVirtualMachine()) else {
            return .failure(.invalid("the chart engine could not start"))
        }
        context.name = "Oppi Vega engine"
        var thrown: String?
        context.exceptionHandler = { _, exception in thrown = exception?.toString() }
        // `performance.now()`: monotonic milliseconds with sub-millisecond precision.
        let now: @convention(block) () -> Double = { ProcessInfo.processInfo.systemUptime * 1000 }
        let textWidth: @convention(block) (String, Double, Bool) -> Double = { text, size, bold in
            Double(VegaLiteLayout.labelWidth(text, fontSize: CGFloat(size), bold: bold))
        }
        context.setObject(now, forKeyedSubscript: "__hostNow" as NSString)
        context.setObject(textWidth, forKeyedSubscript: "__hostTextWidth" as NSString)
        let bundle = Bundle(for: Instance.self)
        for (name, ext) in [("VegaEngineBridge", "js"), ("vega.min", "js"), ("vega-lite.min", "js"), ("vega-interpreter", "js")] {
            guard let url = bundle.url(forResource: name, withExtension: ext),
                  let source = try? String(contentsOf: url, encoding: .utf8) else {
                return .failure(.invalid("the chart engine is missing \(name).\(ext)"))
            }
            context.evaluateScript(source, withSourceURL: url)
            if let thrown {
                logger.error("vega engine load failed in \(name, privacy: .public): \(thrown, privacy: .public)")
                return .failure(.invalid("the chart engine could not start: \(thrown)"))
            }
        }
        let versions = context.evaluateScript("OppiVega.install()")?.toString() ?? ""
        guard thrown == nil, let render = context.objectForKeyedSubscript("OppiVega")?.objectForKeyedSubscript("render"),
              !render.isUndefined else {
            return .failure(.invalid("the chart engine could not start: \(thrown ?? "no render function")"))
        }
        context.exceptionHandler = { _, exception in
            logger.error("vega engine exception: \(exception?.toString() ?? "", privacy: .public)")
        }
        self.context = context
        renderFunction = render
        logger.info("vega engine loaded in \(ContinuousClock.now - start, privacy: .public) \(versions, privacy: .public)")
        return .success(())
    }

    /// One chart: the bridge's JSON, decoded, loading the engine first if it
    /// is not. On the queue.
    func run(_ spec: String) -> Result<VegaEngine.Rendered, VegaLiteFailure> {
        if renderFunction == nil, case .failure(let failure) = load() { return .failure(failure) }
        let start = ContinuousClock.now
        let first = !isWarm
        isWarm = true
        guard let json = renderFunction?.call(withArguments: [spec, VegaEngine.options])?.toString() else {
            return .failure(.invalid("the chart engine failed"))
        }
        guard json.utf8.count <= VegaEngine.maxSceneBytes else {
            return .failure(.tooLarge("its scene is over \(VegaLiteBudget.describeBytes(VegaEngine.maxSceneBytes))"))
        }
        let data = Data(json.utf8)
        // The bridge answers `{"error": ..., "stage": ...}` when a chart does not draw.
        if json.hasPrefix("{\"error\""), let failure = try? JSONDecoder().decode(Failure.self, from: data) {
            // A generator over the row cap (the bridge's `sequence()`).
            if failure.tooLarge == true { return .failure(.tooLarge(failure.error)) }
            // Vega-Lite rejected the spec: its message is the card's reason.
            let reason = failure.stage == "compile" ? "Vega-Lite can't compile it: " : "the chart engine failed: "
            return .failure(.invalid(reason + failure.error))
        }
        let elapsed = start.elapsedMs()
        do {
            let scene = try JSONDecoder().decode(VegaScene.self, from: data)
            logger.info(
                "vega chart in \(elapsed, privacy: .public) ms\(first ? " (first)" : "", privacy: .public), \(data.count, privacy: .public) bytes"
            )
            return .success(VegaEngine.Rendered(scene: scene, ms: elapsed, cold: first))
        } catch {
            return .failure(.invalid("the chart engine returned a scene the app cannot read"))
        }
    }

    private struct Failure: Decodable {
        let error: String
        let stage: String
        let tooLarge: Bool?
    }
}
