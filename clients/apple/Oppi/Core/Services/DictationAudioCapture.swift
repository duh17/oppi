import DictationCore
import Accelerate
@preconcurrency import AVFoundation
import CoreHaptics
import Foundation
import Synchronization

/// One take's microphone, shared by every dictation engine: the server stream, Cohere's
/// on-device model and Apple's SpeechAnalyzer differ only in the `DictationCaptureFeed`
/// their engine converts into.
///
/// It starts the microphone and returns once real audio arrived: a headset that lands under
/// the first start gets one free restart, any other failure one retry, then the caller's
/// built-in fallback takes over. It bridges each attempt's levels into one stream and the
/// first-audio latch, and stops with or without the resampler tail, never waiting on a dead
/// engine longer than `engineStopLimit`. Interruptions and mid-take route changes stay with
/// `VoiceInputManager`, which rebuilds through `start`.
@MainActor
final class DictationAudioCapture {
    /// How long Stop waits for the engine to stop and its tail to flush.
    nonisolated static let defaultEngineStopLimit: Duration = .seconds(2)

    /// Levels of every attempt, merged. Stays open across a rebuild; `finish()` ends it.
    let levels: AsyncStream<VoiceSpectrumFrame>
    /// Port types and formats of the running engine, read once its first audio arrived.
    private(set) var metadata: [String: String]?

    var isRunning: Bool { engine?.isRunning == true }
    /// The app's ready haptic is on and this capture records through the phone's own mic,
    /// which picks up the Taptic Engine; a headset mic does not.
    var hearsReadyHaptic: Bool { engine?.hearsReadyHaptic == true }

    private let levelContinuation: AsyncStream<VoiceSpectrumFrame>.Continuation
    private let hfpRoute: @MainActor () -> PreferredHFPRoute
    private let engineStopLimit: Duration
    private var engine: (any DictationCaptureEngine)?
    private var levelTask: Task<Void, Never>?
    private var hasAudio = false
    /// A start's wait between first-audio checks; the first audio ends it at once.
    private var audioWaiter: CheckedContinuation<Void, Never>?
    #if os(iOS)
    /// Counts `AVAudioSession` route changes while a first start lets a pending headset arrive.
    private let notificationCenter: NotificationCenter
    private var routeChangeObserver: NSObjectProtocol?
    private var routeChangeCount = 0
    #endif

    init(
        notificationCenter: NotificationCenter = .default,
        hfpRoute: @escaping @MainActor () -> PreferredHFPRoute = { DictationAudioCapture.preferredHFPRoute() },
        engineStopLimit: Duration = DictationAudioCapture.defaultEngineStopLimit
    ) {
        (levels, levelContinuation) = AsyncStream.makeStream(of: VoiceSpectrumFrame.self)
        self.hfpRoute = hfpRoute
        self.engineStopLimit = engineStopLimit
        #if os(iOS)
        self.notificationCenter = notificationCenter
        #endif
    }

    /// `waitForPreferredRoute` marks the take's first start (see `startWithFirstAudio`); a
    /// rebuild passes false. `abandonAttempt` runs after a failed attempt released its engine.
    @discardableResult
    func start(
        waitForPreferredRoute: Bool,
        isCancelled: () -> Bool,
        makeEngine: () throws -> any DictationCaptureEngine,
        abandonAttempt: () -> Void = {},
        sleep: ((Duration) async throws -> Void)? = nil
    ) async throws -> CaptureStartTimings {
        #if os(iOS)
        // A route change counted since capture began, other than `.categoryChange`, means
        // a still-pending headset is not coming (device logs: the OS settles on the built-in
        // mic within ~230 ms and HFP never arrives), so the next attempt earns no free restart.
        if waitForPreferredRoute { startCountingRouteChanges() }
        defer { stopCountingRouteChanges() }
        let routeChangesAtStart = routeChangeCount
        let route = { [self] in
            Self.settlingRoute(hfpRoute(), routeChangedSinceWaitBegan: routeChangeCount != routeChangesAtStart)
        }
        #else
        let route = { [self] in hfpRoute() }
        #endif
        let timings = try await Self.startWithFirstAudio(
            start: {
                hasAudio = false
                let started = try makeEngine()
                engine = started
                bridgeLevels(of: started)
            },
            hasAudio: { hasAudio },
            isRunning: { isRunning },
            stop: {
                release()
                abandonAttempt()
            },
            isCancelled: isCancelled,
            waitForPreferredRoute: waitForPreferredRoute,
            hfpRoute: route,
            sleep: sleep ?? { [self] in try await waitForAudio(upTo: $0) }
        )
        metadata = engine?.metadata
        ClientLog.info("VoiceInput", "Dictation audio engine started", metadata: metadata ?? [:])
        return timings
    }

    /// Removes the tap and stops the engine; `flush` first drains the resampler tail into the
    /// consumer. `levels` stays open for a rebuild. The engine stops off the main actor and
    /// Stop waits for it at most `engineStopLimit`: a dead engine or converter is left behind,
    /// and the consumer keeps what it already has.
    func stop(flush: Bool) async {
        levelTask?.cancel()
        levelTask = nil
        guard let engine else { return }
        self.engine = nil
        nonisolated(unsafe) let stopping = engine
        let stopped = await Self.finishes(within: engineStopLimit) { stopping.stop(flush: flush) }
        if !stopped {
            ClientLog.error("VoiceInput", "Microphone did not stop in time; finishing without it", metadata: [
                "flush": String(flush),
                "limit_ms": String(engineStopLimit.components.seconds * 1_000),
            ])
        }
    }

    /// Stops a failed start attempt at once: it delivered no audio, so there is no tail.
    private func release() {
        levelTask?.cancel()
        levelTask = nil
        engine?.stop(flush: false)
        engine = nil
    }

    /// Ends `levels`. Called once the take's capture has stopped.
    func finish() {
        release()
        levelContinuation.finish()
    }

    /// Sleeps up to `limit`, or until the first audio arrives: the haptic that follows
    /// should not wait out a poll interval. With no engine (a retry's backoff) nothing ends it early.
    private func waitForAudio(upTo limit: Duration) async throws {
        guard !hasAudio else { return }
        // A cancelled timer wakes nothing: a late wake would cut short a later wait.
        let timer = Task { [weak self] in
            guard (try? await Task.sleep(for: limit)) != nil else { return }
            self?.wakeAudioWaiter()
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { audioWaiter = $0 }
        } onCancel: {
            timer.cancel()
            // Runs after the waiter is stored: this hop waits for the MainActor job storing it.
            Task { @MainActor [weak self] in self?.wakeAudioWaiter() }
        }
        timer.cancel()
        try Task.checkCancellation()
    }

    private func wakeAudioWaiter() {
        audioWaiter?.resume()
        audioWaiter = nil
    }

    private func bridgeLevels(of started: any DictationCaptureEngine) {
        levelTask?.cancel()
        let levels = started.audioLevels
        levelTask = Task { [weak self] in
            for await level in levels {
                guard !Task.isCancelled, let self else { return }
                hasAudio = true
                wakeAudioWaiter()
                levelContinuation.yield(level)
            }
            // A failed attempt can end its levels before the retry; only `finish()` ends ours.
        }
    }

    #if os(iOS)
    private func startCountingRouteChanges() {
        guard routeChangeObserver == nil else { return }
        routeChangeObserver = notificationCenter.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            guard Self.shouldCountRouteSettleChange(reason: reason) else { return }
            MainActor.assumeIsolated { self?.routeChangeCount += 1 }
        }
    }

    private func stopCountingRouteChanges() {
        guard let observer = routeChangeObserver else { return }
        notificationCenter.removeObserver(observer)
        routeChangeObserver = nil
    }
    #endif
}

#if DEBUG
extension DictationAudioCapture {
    // periphery:ignore - installs a hardware-free engine so Stop's tail flush runs without a microphone
    func _installEngineForTesting(_ engine: any DictationCaptureEngine) {
        self.engine = engine
    }

    #if os(iOS)
    // periphery:ignore - exercises production route-change filtering without microphone hardware
    func _startCountingRouteChangesForTesting() { startCountingRouteChanges() }

    // periphery:ignore - exercises production route-change filtering without microphone hardware
    func _stopCountingRouteChangesForTesting() { stopCountingRouteChanges() }

    // periphery:ignore - exercises production route-change filtering without microphone hardware
    var _routeChangeCountForTesting: Int { routeChangeCount }
    #endif
}
#endif

// MARK: - First audio, headset settle and retry

extension DictationAudioCapture {
    /// Longest wait between checks of the engine and route while first audio is awaited; the
    /// first audio itself ends the wait at once (`waitForAudio`).
    nonisolated static let firstAudioPollInterval: Duration = .milliseconds(10)
    nonisolated static let firstAudioPollAttempts = 100

    /// Whether the headset is the current input, or activation asked for it and the
    /// OS route has not followed yet (`setPreferredInput` returns before the switch).
    enum PreferredHFPRoute: Equatable {
        case notPreferred
        case pending
        case active
    }

    struct CaptureStartTimings: Sendable, Equatable {
        let routeSettleMs: Int
        let retryMs: Int
        let engineStartMs: Int
        let firstAudioWaitMs: Int
        let audioStartMs: Int
    }

    static func preferredHFPRoute() -> PreferredHFPRoute {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if session.currentRoute.inputs.contains(where: { $0.portType == .bluetoothHFP }) { return .active }
        return session.preferredInput?.portType == .bluetoothHFP ? .pending : .notPreferred
        #else
        return .notPreferred
        #endif
    }

    /// A route change that lands while the headset is still pending and does not
    /// bring it in (device logs: a built-in route change within ~230 ms, HFP never
    /// arrives) means the headset is not coming.
    /// See `startWithFirstAudio(waitForPreferredRoute:)`.
    nonisolated static func settlingRoute(
        _ route: PreferredHFPRoute,
        routeChangedSinceWaitBegan: Bool
    ) -> PreferredHFPRoute {
        route == .pending && routeChangedSinceWaitBegan ? .notPreferred : route
    }

    #if os(iOS)
    /// Ignore `.categoryChange` (reason 3): iOS posts it ~12 ms after `setCategory`
    /// while a requested Bluetooth HFP route is still connecting, so it would
    /// mark that headset as not coming.
    nonisolated static func shouldCountRouteSettleChange(reason: AVAudioSession.RouteChangeReason?) -> Bool {
        reason != .categoryChange
    }
    #endif

    /// `waitForPreferredRoute` marks the take's first start, which may have to let a
    /// pending headset arrive. It does not hold the engine back: iOS switches AirPods
    /// to HFP only once capture runs. Device logs: a 1.9-2.2 s pre-start wait never
    /// saw HFP arrive (0 of 9 takes); HFP then landed 0.9-1.1 s after the engine
    /// started, as it did 0.5-1.7 s after an immediate start (29 takes). The attempt
    /// that switch ends is restarted on the headset without spending the single
    /// retry; its time counts as `routeSettleMs`. Mid-take rebuilds pass false.
    @discardableResult
    static func startWithFirstAudio(
        start: () throws -> Void,
        hasAudio: () -> Bool,
        isRunning: () -> Bool,
        stop: () -> Void,
        isCancelled: () -> Bool,
        waitForPreferredRoute: Bool = false,
        hfpRoute: () -> PreferredHFPRoute = { preferredHFPRoute() },
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: () -> ContinuousClock.Instant = { .now }
    ) async throws -> CaptureStartTimings {
        let totalStart = now()
        var routeSettled = totalStart
        var routeSettleMs = 0
        var mayAwaitHeadset = waitForPreferredRoute

        // Preserve attempt 0's engine start duration when attempt 0 succeeded in
        // starting the engine but failed waiting for first audio, so attempt 1
        // does not overwrite attempt 0's timing or fold retry wait into engineStartMs.
        var firstAttemptEngineStartMs: Int?

        // A hardware format change can stop AVAudioEngine during start(),
        // without start() throwing. Require a running engine AND real tap audio.
        // Rebuild once, outside any configuration-change notification callback
        // (Apple warns against teardown in that callback).
        var attempt = 0
        while attempt < 2 {
            try Task.checkCancellation()
            guard !isCancelled() else { throw CancellationError() }
            // Only an attempt that began on the headset can lose it; one that
            // began elsewhere keeps the engine-state and timeout checks alone.
            let attemptRoute = hfpRoute()
            let startedOnHeadset = attemptRoute == .active
            let awaitsHeadset = mayAwaitHeadset && attemptRoute == .pending
            let attemptStart = now()
            do {
                try start()
                let engineStarted = now()
                let thisEngineStartMs = max(0, attemptStart.elapsedMs(until: engineStarted))
                if attempt == 0 {
                    firstAttemptEngineStartMs = thisEngineStartMs
                }

                func finishTimings() -> CaptureStartTimings {
                    let done = now()
                    let engineStartMs: Int
                    let retryMs: Int
                    if attempt == 0 {
                        engineStartMs = thisEngineStartMs
                        retryMs = 0
                    } else if let firstStart = firstAttemptEngineStartMs {
                        engineStartMs = firstStart
                        retryMs = max(0, routeSettled.elapsedMs(until: engineStarted) - firstStart)
                    } else {
                        engineStartMs = thisEngineStartMs
                        retryMs = max(0, routeSettled.elapsedMs(until: attemptStart))
                    }
                    let totalMs = max(
                        routeSettleMs + retryMs + engineStartMs,
                        totalStart.elapsedMs(until: done)
                    )
                    let firstAudioWaitMs = max(0, totalMs - routeSettleMs - retryMs - engineStartMs)
                    return CaptureStartTimings(
                        routeSettleMs: routeSettleMs,
                        retryMs: retryMs,
                        engineStartMs: engineStartMs,
                        firstAudioWaitMs: firstAudioWaitMs,
                        audioStartMs: totalMs
                    )
                }

                // engine.start() blocks MainActor; the RT tap can queue first
                // PCM before the level latch runs. Yield so already-delivered
                // audio can complete without a poll bucket.
                if hasAudio() { return finishTimings() }
                await Task.yield()
                for _ in 0..<firstAudioPollAttempts {
                    try Task.checkCancellation()
                    guard !isCancelled() else { throw CancellationError() }
                    guard isRunning() else { break }
                    if hasAudio() { return finishTimings() }
                    // Route left the headset: no audio will arrive, so end the
                    // attempt now instead of polling out the full window.
                    if startedOnHeadset, hfpRoute() != .active {
                        var metadata = preferredInputMetadata()
                        metadata["cause"] = "route_left_headset"
                        ClientLog.warning("VoiceInput", "Ending capture attempt: route left the headset", metadata: metadata)
                        break
                    }
                    try await sleep(firstAudioPollInterval)
                }
                throw VoiceInputError.audioCaptureUnavailable
            } catch {
                let wasRunning = isRunning()
                stop()
                if error is CancellationError || isCancelled() { throw CancellationError() }
                // The retry is spent unless the pending headset has already arrived.
                guard attempt == 0 || (awaitsHeadset && hfpRoute() == .active) else { throw error }
                ClientLog.warning("VoiceInput", "Rebuilding capture after missing first audio or engine start failure", metadata: [
                    "engine_running": String(wasRunning),
                    "error_domain": (error as NSError).domain,
                    "error_code": String((error as NSError).code),
                ])
                // The pending headset arrived and ended this attempt: that is the
                // route switch, not a capture failure, so the retry stays unspent and
                // capture restarts on it at once (device logs: HFP had landed ~50 ms
                // before the attempt ended; the 250 ms backoff only delayed the take).
                let headsetArrived = awaitsHeadset && hfpRoute() == .active
                if !headsetArrived { try await sleep(.milliseconds(250)) }
                if headsetArrived || (awaitsHeadset && hfpRoute() == .active) {
                    mayAwaitHeadset = false
                    routeSettled = now()
                    routeSettleMs = max(0, totalStart.elapsedMs(until: routeSettled))
                    firstAttemptEngineStartMs = nil
                    ClientLog.info("VoiceInput", "Headset route arrived; restarting capture on it", metadata: preferredInputMetadata())
                    continue
                }
                guard attempt == 0 else { throw error }
                attempt += 1
            }
        }
        throw VoiceInputError.audioCaptureUnavailable
    }
}

// MARK: - Bounded waits

extension DictationAudioCapture {
    /// Runs `operation` and waits for it at most `limit`. Nil when the limit passed first: the
    /// operation is cancelled and its result dropped, so a caller never waits on a dead
    /// engine, socket or converter (work that ignores cancellation, like a blocked call, is
    /// left behind). Cancelling the caller cancels the operation. Errors the operation throws
    /// in time are rethrown.
    nonisolated static func waitAtMost<T: Sendable>(
        _ limit: Duration,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T? {
        let race = DeadlineRace<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let work = Task.detached {
                    do {
                        race.finish(.success(try await operation()))
                    } catch {
                        race.finish(.failure(error))
                    }
                }
                let timer = Task.detached {
                    guard (try? await Task.sleep(for: limit)) != nil else { return }
                    race.expire()
                }
                race.arm(continuation, operation: work, timer: timer)
            }
        } onCancel: {
            race.cancelOperation()
        }
    }

    /// False when `operation` did not finish within `limit`.
    nonisolated static func finishes(
        within limit: Duration,
        _ operation: @escaping @Sendable () async -> Void
    ) async -> Bool {
        // `try?` flattens the optional result: nil for a timeout (no error can be thrown).
        (try? await waitAtMost(limit) { await operation() }) != nil
    }
}

/// The first of an operation and its deadline to finish resumes the waiter; the other is
/// ignored. A deadline that wins, or a cancelled waiter, cancels the operation.
private final class DeadlineRace<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T?, Error>?
        var operation: Task<Void, Never>?
        var timer: Task<Void, Never>?
        var result: Result<T?, Error>?
        var operationCancelled = false
    }

    private let state = Mutex(State())

    func arm(
        _ continuation: CheckedContinuation<T?, Error>,
        operation: Task<Void, Never>,
        timer: Task<Void, Never>
    ) {
        let (early, cancelOperation): (Result<T?, Error>?, Bool) = state.withLock { state in
            state.operation = operation
            state.timer = timer
            guard let result = state.result else {
                state.continuation = continuation
                return (nil, state.operationCancelled)
            }
            return (result, state.operationCancelled)
        }
        if cancelOperation { operation.cancel() }
        if let early {
            timer.cancel()
            continuation.resume(with: early)
        }
    }

    func finish(_ result: Result<T?, Error>) {
        let (continuation, timer): (CheckedContinuation<T?, Error>?, Task<Void, Never>?) = state.withLock { state in
            guard state.result == nil else { return (nil, nil) }
            state.result = result
            defer { state.continuation = nil }
            return (state.continuation, state.timer)
        }
        timer?.cancel()
        continuation?.resume(with: result)
    }

    /// The deadline won: the waiter gets nil and the operation is cancelled.
    func expire() {
        finish(.success(nil))
        cancelOperation()
    }

    func cancelOperation() {
        let operation = state.withLock { state -> Task<Void, Never>? in
            state.operationCancelled = true
            return state.operation
        }
        operation?.cancel()
    }
}

// MARK: - Formats, queues and diagnostics

extension DictationAudioCapture {
    /// 16 kHz mono Float32: what the server stream and Cohere consume.
    nonisolated static func speechFormat() throws -> AVAudioFormat {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else {
            throw VoiceInputError.invalidAudioFormat("Cannot create 16kHz mono format")
        }
        return format
    }

    nonisolated static func validateInputFormat(_ format: AVAudioFormat) throws {
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw VoiceInputError.invalidAudioFormat("Microphone input format unavailable")
        }
    }

    nonisolated static var captureOverflowError: VoiceInputError {
        .captureBufferOverflow
    }

    nonisolated static func enqueueCaptureInput<Element: Sendable>(
        _ input: Element,
        into continuation: AsyncStream<Element>.Continuation,
        events: AsyncThrowingStream<DictationEvent, Error>.Continuation
    ) -> Bool {
        switch continuation.yield(input) {
        case .enqueued:
            return true
        case .dropped:
            // Lost speech cannot be repaired by rebuilding a microphone. Latch
            // the failure now; a consumer that resumes must not revive this take.
            // Publish the error before ending input; otherwise a results task
            // could win the race by finishing events successfully.
            events.finish(throwing: captureOverflowError)
            continuation.finish()
            return false
        case .terminated:
            return false
        @unknown default:
            events.finish(throwing: captureOverflowError)
            continuation.finish()
            return false
        }
    }

    nonisolated static func failCaptureConversion<Element: Sendable>(
        _ error: Error,
        into continuation: AsyncStream<Element>.Continuation,
        events: AsyncThrowingStream<DictationEvent, Error>.Continuation
    ) {
        // Publish before closing input: server finalization must not win with a
        // successful but incomplete transcript. Closing input also prevents a later
        // healthy buffer from restoring this take's delivery heartbeat.
        events.finish(throwing: error)
        continuation.finish()
        logConversionFailure(error, flushing: false)
    }

    nonisolated static func logConversionFailure(_ error: Error, flushing: Bool) {
        var metadata = sessionRouteMetadata()
        metadata["error_domain"] = (error as NSError).domain
        metadata["error_code"] = String((error as NSError).code)
        ClientLog.error("VoiceInput", flushing
            ? "Microphone audio converter flush failed"
            : "Microphone audio conversion failed", metadata: metadata)
    }

    /// Port types only: never upload Bluetooth names or hardware identifiers.
    nonisolated static func sessionRouteMetadata() -> [String: String] {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        return [
            "category": session.category.rawValue,
            "mode": session.mode.rawValue,
            "session_hz": String(session.sampleRate),
            "input_ports": session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ","),
            "output_ports": session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","),
        ]
        #else
        return [:]
        #endif
    }

    /// Port types only, like `sessionRouteMetadata`.
    static func preferredInputMetadata() -> [String: String] {
        #if os(iOS)
        var metadata = sessionRouteMetadata()
        metadata["preferred_input_port"] = AVAudioSession.sharedInstance().preferredInput?.portType.rawValue ?? "none"
        return metadata
        #else
        return [:]
        #endif
    }

    nonisolated static func captureMetadata(engine: AVAudioEngine) -> [String: String] {
        let input = engine.inputNode.inputFormat(forBus: 0)
        // Do not access outputNode for diagnostics: it is created on demand
        // and can change this input-only graph. Read session output state instead.
        var metadata = [
            "input_hz": String(input.sampleRate),
            "input_channels": String(input.channelCount),
            "engine_running": String(engine.isRunning),
        ]
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        metadata["category"] = session.category.rawValue
        metadata["mode"] = session.mode.rawValue
        metadata["session_hz"] = String(session.sampleRate)
        metadata["session_output_channels"] = String(session.outputNumberOfChannels)
        metadata["input_ports"] = session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ",")
        metadata["output_ports"] = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        #endif
        return metadata
    }
}

// MARK: - Running microphone

/// A running microphone: `DictationMicrophone` live, a fake in tests.
protocol DictationCaptureEngine: AnyObject {
    /// One frame per tap buffer whose audio reached the consumer; ends when stopped.
    var audioLevels: AsyncStream<VoiceSpectrumFrame> { get }
    var isRunning: Bool { get }
    /// The app's ready haptic is on and this capture records through the phone's own mic,
    /// which picks up the Taptic Engine; a headset mic does not.
    var hearsReadyHaptic: Bool { get }
    /// Port types and formats, for diagnostics.
    var metadata: [String: String] { get }
    /// Removes the tap and stops; `flush` drains the converter's tail into the consumer. Once only.
    func stop(flush: Bool)
}

extension DictationCaptureEngine {
    var hearsReadyHaptic: Bool { false }
}

/// The live `AVAudioEngine`. Its sink is built here, outside any actor: the closure runs on
/// the real-time audio thread, and one that inherits MainActor isolation crashes libdispatch
/// (`EXC_BREAKPOINT: Block was expected to execute on queue [com.apple.main-thread]`).
final class DictationMicrophone: DictationCaptureEngine {
    let audioLevels: AsyncStream<VoiceSpectrumFrame>
    /// Read only by Cohere's take start, right after `start` on this engine and route, so
    /// server and Apple takes never pay for the hardware and route queries.
    lazy var hearsReadyHaptic: Bool = {
        #if os(iOS)
        // iPads have no Taptic Engine: nothing to keep out of the gate there.
        AppPreferences.Interaction.isHapticFeedbackEnabled
            && CHHapticEngine.capabilitiesForHardware().supportsHaptics
            && AVAudioSession.sharedInstance().currentRoute.inputs.contains { $0.portType == .builtInMic }
        #else
        false
        #endif
    }()
    private let engine: AVAudioEngine
    private let feed: any DictationCaptureFeed
    private let queue: DictationInputQueue
    private let levelContinuation: AsyncStream<VoiceSpectrumFrame>.Continuation
    private let micOpen: DictationMicWatch.Open?
    private let startSteps: StartSteps
    private let firstDelivery: FirstDelivery
    private var stopped = false

    var isRunning: Bool { engine.isRunning }
    var metadata: [String: String] {
        var metadata = DictationAudioCapture.captureMetadata(engine: engine)
        metadata.merge(startSteps.metadata) { _, new in new }
        if let captured = queue.firstCaptureHostTime, let delivered = firstDelivery.hostTime {
            metadata["first_capture_ms"] = Self.ms(from: startSteps.startedAt, to: captured)
            metadata["first_delivery_ms"] = Self.ms(from: captured, to: delivered)
        }
        return metadata
    }

    /// How long each step of `start` took, for the started log: with the first audio's
    /// capture and delivery times, they split `engine_start` and `first_audio_wait`.
    struct StartSteps {
        var buildMs = 0.0
        var feedMs = 0.0
        var prepareMs = 0.0
        var startMs = 0.0
        /// Host time `engine.start()` returned.
        var startedAt: UInt64 = 0

        var metadata: [String: String] {
            [
                "build_ms": String(Int(buildMs.rounded())),
                "feed_ms": String(Int(feedMs.rounded())),
                "prepare_ms": String(Int(prepareMs.rounded())),
                "start_ms": String(Int(startMs.rounded())),
            ]
        }
    }

    /// Host time the feed first kept audio.
    final class FirstDelivery: Sendable {
        private let time = Atomic<UInt64>(0)
        var hostTime: UInt64? {
            let time = time.load(ordering: .acquiring)
            return time == 0 ? nil : time
        }

        func record() {
            guard time.load(ordering: .relaxed) == 0 else { return }
            time.store(mach_absolute_time(), ordering: .releasing)
        }
    }

    private static func ms(from: UInt64, to: UInt64) -> String {
        String(Int(((AVAudioTime.seconds(forHostTime: to) - AVAudioTime.seconds(forHostTime: from)) * 1_000).rounded()))
    }

    private init(
        engine: AVAudioEngine,
        feed: any DictationCaptureFeed,
        queue: DictationInputQueue,
        audioLevels: AsyncStream<VoiceSpectrumFrame>,
        levelContinuation: AsyncStream<VoiceSpectrumFrame>.Continuation,
        micOpen: DictationMicWatch.Open?,
        startSteps: StartSteps,
        firstDelivery: FirstDelivery
    ) {
        self.engine = engine
        self.feed = feed
        self.queue = queue
        self.audioLevels = audioLevels
        self.levelContinuation = levelContinuation
        self.micOpen = micOpen
        self.startSteps = startSteps
        self.firstDelivery = firstDelivery
    }

    /// Builds the engine, connects its input to a sink in the input's native format and starts
    /// it. `DictationInputQueue` hands the feed 100 ms chunks, and the first audio with sound at once.
    /// A start failure releases the hardware before throwing, so a fallback can take the
    /// microphone.
    static func start(
        voiceEngine: TelemetryTag.VoiceEngine,
        openerFallback: DictationMicWatch.Opener = .unknown,
        makeFeed: (_ inputFormat: AVAudioFormat) throws -> any DictationCaptureFeed
    ) throws -> DictationMicrophone {
        var steps = StartSteps()
        var stepStart = ContinuousClock.now
        func endStep() -> Double {
            let now = ContinuousClock.now
            defer { stepStart = now }
            let elapsed = stepStart.duration(to: now).components
            return Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
        }
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        steps.buildMs = endStep()
        try DictationAudioCapture.validateInputFormat(inputFormat)
        let feed = try makeFeed(inputFormat)

        let (levelStream, levelContinuation) = AsyncStream.makeStream(of: VoiceSpectrumFrame.self)
        let spectrum = try VoiceSpectrumAnalyzer()
        let firstDelivery = FirstDelivery()

        let queue = try DictationInputQueue(format: inputFormat, deliver: { chunk, time in
            // Spectrum always comes from the native-rate input; levels follow delivered audio.
            var frame = spectrum.analyze(chunk)
            guard let level = feed.feed(chunk, at: time, nativeLevel: frame.level) else { return }
            firstDelivery.record()
            frame.level = level
            levelContinuation.yield(frame)
        }, lost: { feed.captureLost($0) })
        let sink = AVAudioSinkNode { timestamp, frameCount, bufferList in
            queue.receive(
                bufferList,
                frames: Int(frameCount),
                sampleTime: timestamp.pointee.mSampleTime,
                hostTime: timestamp.pointee.mHostTime
            )
            return noErr
        }
        engine.attach(sink)
        engine.connect(inputNode, to: sink, format: inputFormat)
        steps.feedMs = endStep()

        engine.prepare()
        steps.prepareMs = endStep()
        do {
            try engine.start()
            steps.startMs = endStep()
            steps.startedAt = mach_absolute_time()
        } catch {
            var metadata = DictationAudioCapture.captureMetadata(engine: engine)
            metadata["error_domain"] = (error as NSError).domain
            metadata["error_code"] = String((error as NSError).code)
            ClientLog.error("VoiceInput", "Dictation audio engine start failed", metadata: metadata)
            engine.stop()
            queue.finish(drain: false)
            levelContinuation.finish()
            throw error
        }
        return DictationMicrophone(
            engine: engine,
            feed: feed,
            queue: queue,
            audioLevels: levelStream,
            levelContinuation: levelContinuation,
            micOpen: DictationMicWatch.shared.micOpened(voiceEngine: voiceEngine, fallback: openerFallback),
            startSteps: steps,
            firstDelivery: firstDelivery
        )
    }

    func stop(flush: Bool) {
        guard !stopped else { return }
        stopped = true
        engine.stop()
        DictationMicWatch.shared.micClosed(micOpen)
        // The engine no longer calls the sink: what the queue holds goes to the feed, then
        // the converter's tail.
        queue.finish(drain: flush)
        if flush {
            feed.flush()
        }
        levelContinuation.finish()
    }

    deinit {
        if !stopped {
            engine.stop()
            DictationMicWatch.shared.micClosed(micOpen)
            queue.finish(drain: false)
        }
        levelContinuation.finish()
    }
}

// MARK: - Conversion

/// One consumer's side of the microphone. `feed` runs on the real-time audio thread and
/// never blocks; `flush` runs once at Stop, after the tap is gone.
protocol DictationCaptureFeed: AnyObject {
    /// The level to show for this tap buffer, or nil when none of its audio reached the consumer.
    func feed(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime?, nativeLevel: Float) -> Float?
    func flush()
    /// Audio was lost before it reached `feed` (the input queue overflowed): the take fails.
    func captureLost(_ error: Error)
}

/// Where converted audio goes: the server stream, Cohere's take buffer, Apple's analyzer input.
protocol DictationPCMSink: AnyObject {
    /// Keeps one converted buffer. False when it was not kept (input closed, or full and
    /// already failed); a throw is a conversion failure.
    func receive(_ buffer: AVAudioPCMBuffer) throws -> Bool
    /// A tap buffer could not be converted or kept: audio is missing, so the take fails.
    func conversionFailed(_ error: Error)
    /// The tail could not be drained at Stop.
    func flushFailed(_ error: Error)
}

/// Converts each tap buffer with `DictationAudioConverter` and hands it to a sink.
final class DictationPCMFeed: DictationCaptureFeed {
    /// `converted`: the delivered audio's RMS (the server's and Cohere's 16 kHz heartbeat);
    /// `native`: the spectrum's own level of the native-rate tap.
    enum Level {
        case converted
        case native
    }

    private let converter: DictationAudioConverter
    private let sink: any DictationPCMSink
    private let level: Level

    init(converter: DictationAudioConverter, sink: any DictationPCMSink, level: Level) {
        self.converter = converter
        self.sink = sink
        self.level = level
    }

    convenience init(
        from inputFormat: AVAudioFormat,
        to targetFormat: AVAudioFormat?,
        sink: any DictationPCMSink,
        level: Level
    ) throws {
        try self.init(converter: DictationAudioConverter(from: inputFormat, to: targetFormat), sink: sink, level: level)
    }

    func feed(_ buffer: AVAudioPCMBuffer, at _: AVAudioTime?, nativeLevel: Float) -> Float? {
        do {
            guard let output = try converter.convert(buffer), try sink.receive(output) else { return nil }
            switch level {
            case .native:
                return nativeLevel
            case .converted:
                guard let samples = output.floatChannelData?[0] else { return nil }
                var rms: Float = 0
                vDSP_rmsqv(samples, 1, &rms, UInt(output.frameLength))
                return min(1.0, rms * 25.0)
            }
        } catch {
            sink.conversionFailed(error)
            return nil
        }
    }

    func flush() {
        do {
            try converter.flush { try sink.receive($0) }
        } catch {
            sink.flushFailed(error)
        }
    }

    func captureLost(_ error: Error) {
        sink.conversionFailed(error)
    }
}

/// `AVAudioConverter` to a target format, or passthrough when there is none or it equals
/// the input, plus the bounded resampler tail flush.
final class DictationAudioConverter {
    private let converter: AVAudioConverter?
    private let allocateBuffer: (AVAudioFormat, AVAudioFrameCount) -> AVAudioPCMBuffer?

    init(from inputFormat: AVAudioFormat, to targetFormat: AVAudioFormat?) throws {
        if let targetFormat, inputFormat != targetFormat {
            guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                throw VoiceInputError.audioConverterFailed("Cannot create microphone audio converter")
            }
            self.converter = converter
        } else {
            converter = nil
        }
        allocateBuffer = { AVAudioPCMBuffer(pcmFormat: $0, frameCapacity: $1) }
    }

    init(
        converter: AVAudioConverter,
        allocateBuffer: @escaping (AVAudioFormat, AVAudioFrameCount) -> AVAudioPCMBuffer? = {
            AVAudioPCMBuffer(pcmFormat: $0, frameCapacity: $1)
        }
    ) {
        self.converter = converter
        self.allocateBuffer = allocateBuffer
    }

    /// Nil when there is nothing to deliver yet: an empty buffer, or legitimate converter
    /// buffering. NSError, `.error` (even without NSError) and allocation failure throw.
    func convert(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer? {
        guard buffer.frameLength > 0 else { return nil }
        guard let converter else { return buffer }
        let targetFormat = converter.outputFormat
        let frameCapacity = AVAudioFrameCount(ceil(
            Double(buffer.frameLength) * targetFormat.sampleRate / converter.inputFormat.sampleRate
        ))
        guard let converted = allocateBuffer(targetFormat, frameCapacity) else {
            throw VoiceInputError.audioConverterFailed("Cannot allocate microphone conversion buffer")
        }
        var error: NSError?
        // AVAudioConverter invokes this synchronously within convert; each tap
        // buffer is supplied once, then noDataNow lets it retain buffered frames.
        nonisolated(unsafe) var suppliedInput = false
        let status = converter.convert(to: converted, error: &error) { _, outStatus in
            guard !suppliedInput else {
                outStatus.pointee = .noDataNow
                return nil
            }
            suppliedInput = true
            outStatus.pointee = .haveData
            return buffer
        }
        if let error { throw error }
        guard status != .error else {
            throw VoiceInputError.audioConverterFailed("Microphone audio conversion failed")
        }
        return converted.frameLength > 0 ? converted : nil
    }

    /// Drains the frames the converter holds back (its filter delay) after the tap is gone,
    /// until `deliver` returns false or the tail is empty. Bounded so a stuck converter
    /// cannot hang Stop.
    func flush(into deliver: (AVAudioPCMBuffer) throws -> Bool) throws {
        guard let converter else { return }
        for _ in 0..<8 {
            guard let output = allocateBuffer(converter.outputFormat, 4_096) else {
                throw VoiceInputError.audioConverterFailed("Cannot allocate microphone converter flush buffer")
            }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if let error { throw error }
            guard status != .error else {
                throw VoiceInputError.audioConverterFailed("Microphone audio converter flush failed")
            }
            if output.frameLength > 0 {
                guard try deliver(output) else { return }
            }
            if status != .haveData { return }
        }
        throw VoiceInputError.audioConverterFailed("Microphone audio converter did not finish flushing")
    }
}
