import AVFoundation
import DictationCore
import Foundation
import Synchronization
import Testing
@testable import Oppi

// MARK: - First audio, headset settle and retry

@Suite("Dictation capture first-audio startup")
@MainActor
struct DictationCaptureStartupTests {
    @Test func bufferedConversionWithoutOutputCanDeliverTheNextBuffer() async throws {
        let audio = AsyncStream<DictationAudioInput>.makeStream()
        let events = AsyncThrowingStream<DictationEvent, Error>.makeStream()
        let source = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let target = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let converter = try #require(TestOrdinaryConverter(from: source, to: target))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 128))
        buffer.frameLength = 128
        let feed = DictationPCMFeed(
            converter: DictationAudioConverter(converter: converter),
            sink: DictationServerPCMSink(audio: audio.continuation, events: events.continuation),
            level: .converted
        )
        converter.buffered = true
        #expect(feed.feed(buffer, at: nil, nativeLevel: 0) == nil)
        converter.buffered = false
        #expect(feed.feed(buffer, at: nil, nativeLevel: 0) != nil)
        audio.continuation.finish()
        events.continuation.finish()
        do { for try await _ in events.stream {} } catch { Issue.record("Buffered/no-output is not a converter failure: \(error)") }
        var delivered = 0
        for await _ in audio.stream { delivered += 1 }
        #expect(delivered == 1)
    }

    @Test func stoppedEngineIsRebuiltBeforeSuccess() async throws {
        var starts = 0
        var stops = 0
        try await DictationAudioCapture.startWithFirstAudio(
            start: { starts += 1 }, hasAudio: { starts == 2 },
            isRunning: { starts == 2 }, stop: { stops += 1 },
            isCancelled: { false }, sleep: { _ in }
        )
        #expect(starts == 2)
        #expect(stops == 1)
    }

    @Test func runningWithoutAudioIsNotSuccess() async {
        var starts = 0
        var stops = 0
        await #expect(throws: (any Error).self) {
            try await DictationAudioCapture.startWithFirstAudio(
                start: { starts += 1 }, hasAudio: { false }, isRunning: { true },
                stop: { stops += 1 }, isCancelled: { false }, sleep: { _ in }
            )
        }
        #expect(starts == 2)
        #expect(stops == 2)
    }

    @Test func firstAudioCompletesWithoutRetry() async throws {
        var starts = 0
        var waits = 0
        try await DictationAudioCapture.startWithFirstAudio(
            start: { starts += 1 }, hasAudio: { waits > 0 }, isRunning: { true },
            stop: { Issue.record("Healthy capture must not stop") },
            isCancelled: { false }, sleep: { _ in waits += 1 }
        )
        #expect(starts == 1)
        #expect(waits > 0)
    }

    @Test func alreadyLatchedPCMDoesNotPoll() async throws {
        try await DictationAudioCapture.startWithFirstAudio(
            start: {}, hasAudio: { true }, isRunning: { true },
            stop: { Issue.record("Healthy capture must not stop") },
            isCancelled: { false },
            sleep: { _ in Issue.record("Latched first PCM must not wait") }
        )
    }

    @Test func firstAudioPollStaysShortEnoughForWarmEnablement() async throws {
        var intervals: [Duration] = []
        try await DictationAudioCapture.startWithFirstAudio(
            start: {}, hasAudio: { !intervals.isEmpty }, isRunning: { true },
            stop: { Issue.record("Healthy capture must not stop") },
            isCancelled: { false }, sleep: { intervals.append($0) }
        )
        #expect(intervals == [.milliseconds(10)])
    }

    @Test func cancellationDuringReadinessStopsWithoutRetry() async {
        var cancelled = false
        var starts = 0
        var stops = 0
        await #expect(throws: CancellationError.self) {
            try await DictationAudioCapture.startWithFirstAudio(
                start: { starts += 1 }, hasAudio: { false }, isRunning: { true },
                stop: { stops += 1 }, isCancelled: { cancelled },
                sleep: { _ in cancelled = true }
            )
        }
        #expect(starts == 1)
        #expect(stops == 1)
    }

    @Test func failedStartsAreBoundedAndCleanedUp() async {
        var starts = 0
        var stops = 0
        await #expect(throws: TestVoiceError.self) {
            try await DictationAudioCapture.startWithFirstAudio(
                start: { starts += 1; throw TestVoiceError("hardware changed") },
                hasAudio: { false }, isRunning: { false }, stop: { stops += 1 },
                isCancelled: { false }, sleep: { _ in }
            )
        }
        #expect(starts == 2)
        #expect(stops == 2)
    }

    @Test func cancellationBeforeStartDoesNotAcquireMicrophone() async {
        await #expect(throws: CancellationError.self) {
            try await DictationAudioCapture.startWithFirstAudio(
                start: { Issue.record("Cancelled capture must not start") },
                hasAudio: { false }, isRunning: { false }, stop: {},
                isCancelled: { true }, sleep: { _ in }
            )
        }
    }

    // MARK: Preferred Bluetooth route settling

    @Test func firstStartNeverWaitsForAPendingHeadset() async throws {
        // iOS switches AirPods to HFP only once capture runs: holding the engine
        // back for the route only added its full bound to every take.
        for route in [DictationAudioCapture.PreferredHFPRoute.pending, .notPreferred, .active] {
            var log: [String] = []
            try await DictationAudioCapture.startWithFirstAudio(
                start: { log.append("start") },
                hasAudio: { true }, isRunning: { true },
                stop: { Issue.record("Healthy capture must not stop") },
                isCancelled: { false },
                waitForPreferredRoute: true,
                hfpRoute: { route },
                sleep: { _ in log.append("wait") }
            )
            #expect(log == ["start"], "\(route)")
        }
    }

    @Test func headsetArrivingUnderTheFirstStartKeepsTheRetryForTheHeadset() async throws {
        // Device timeline: the engine starts on the built-in mic, HFP lands and
        // stops it, the first HFP engine stays silent until iOS renegotiates the
        // route, and only then does HFP deliver audio.
        var route = DictationAudioCapture.PreferredHFPRoute.pending
        var running = false
        var starts = 0
        var polls = 0
        var log: [String] = []
        try await DictationAudioCapture.startWithFirstAudio(
            start: { starts += 1; polls = 0; running = true; log.append("start\(starts)") },
            hasAudio: { starts == 3 }, isRunning: { running },
            stop: { running = false; log.append("stop") },
            isCancelled: { false },
            waitForPreferredRoute: true,
            hfpRoute: { route },
            sleep: { interval in
                if interval == .milliseconds(250) {
                    log.append("backoff")
                    route = .active
                    return
                }
                polls += 1
                if starts == 1, polls == 3 { route = .active; running = false }
                if starts == 2, polls == 3 { route = .notPreferred }
            }
        )
        // The arrived headset restarts at once; the silent HFP attempt then spends the retry's backoff.
        #expect(log == ["start1", "stop", "start2", "stop", "backoff", "start3"])
    }

    @Test func headsetThatArrivesButStaysSilentStillFallsBackAfterOneRetry() async {
        var route = DictationAudioCapture.PreferredHFPRoute.pending
        var running = false
        var starts = 0
        var polls = 0
        await #expect(throws: VoiceInputError.self) {
            try await DictationAudioCapture.startWithFirstAudio(
                start: { starts += 1; polls = 0; running = true },
                hasAudio: { false }, isRunning: { running },
                stop: { running = false },
                isCancelled: { false },
                waitForPreferredRoute: true,
                hfpRoute: { route },
                sleep: { interval in
                    guard interval != .milliseconds(250) else { return }
                    polls += 1
                    if starts == 1, polls == 3 { route = .active; running = false }
                }
            )
        }
        #expect(starts == 3)
    }

    @Test func midTakeRebuildSpendsItsRetryWhenTheHeadsetArrives() async {
        var route = DictationAudioCapture.PreferredHFPRoute.pending
        var running = false
        var starts = 0
        var polls = 0
        await #expect(throws: VoiceInputError.self) {
            try await DictationAudioCapture.startWithFirstAudio(
                start: { starts += 1; polls = 0; running = true },
                hasAudio: { false }, isRunning: { running },
                stop: { running = false },
                isCancelled: { false },
                hfpRoute: { route },
                sleep: { interval in
                    guard interval != .milliseconds(250) else { return }
                    polls += 1
                    if starts == 1, polls == 3 { route = .active; running = false }
                }
            )
        }
        #expect(starts == 2)
    }

    @Test func countedNonHeadsetRouteChangeEarnsNoFreeRestart() async {
        // Attempt 1 fails to start; meanwhile a non-headset route change is
        // counted, so the headset that lands under attempt 2 is not awaited.
        var raw = DictationAudioCapture.PreferredHFPRoute.pending
        var routeChanged = false
        var running = false
        var starts = 0
        var polls = 0
        await #expect(throws: VoiceInputError.self) {
            try await DictationAudioCapture.startWithFirstAudio(
                start: {
                    starts += 1
                    polls = 0
                    if starts == 1 {
                        routeChanged = true
                        throw VoiceInputError.audioCaptureUnavailable
                    }
                    running = true
                },
                hasAudio: { false }, isRunning: { running },
                stop: { running = false },
                isCancelled: { false },
                waitForPreferredRoute: true,
                hfpRoute: {
                    DictationAudioCapture.settlingRoute(raw, routeChangedSinceWaitBegan: routeChanged)
                },
                sleep: { interval in
                    guard interval != .milliseconds(250) else { return }
                    polls += 1
                    if starts == 2, polls == 3 { raw = .active; running = false }
                }
            )
        }
        #expect(starts == 2)
    }

    @Test func headsetArrivingUnderTheRetryRestartsOnIt() async throws {
        var route = DictationAudioCapture.PreferredHFPRoute.pending
        var running = false
        var starts = 0
        var polls = 0
        try await DictationAudioCapture.startWithFirstAudio(
            start: {
                starts += 1
                polls = 0
                if starts == 1 { throw VoiceInputError.audioCaptureUnavailable }
                running = true
            },
            hasAudio: { starts == 3 }, isRunning: { running },
            stop: { running = false },
            isCancelled: { false },
            waitForPreferredRoute: true,
            hfpRoute: { route },
            sleep: { interval in
                guard interval != .milliseconds(250) else { return }
                polls += 1
                if starts == 2, polls == 3 { route = .active; running = false }
            }
        )
        #expect(starts == 3)
    }

    @Test func headsetThatNeverArrivesFallsBackWithoutASecondBackoff() async {
        var starts = 0
        var backoffs = 0
        await #expect(throws: VoiceInputError.self) {
            try await DictationAudioCapture.startWithFirstAudio(
                start: { starts += 1; throw VoiceInputError.audioCaptureUnavailable },
                hasAudio: { false }, isRunning: { false },
                stop: {},
                isCancelled: { false },
                waitForPreferredRoute: true,
                hfpRoute: { .pending },
                sleep: { interval in
                    if interval == .milliseconds(250) { backoffs += 1 }
                }
            )
        }
        #expect(starts == 2)
        #expect(backoffs == 1)
    }

    @Test func routeChangeEndsOnlyAPendingWait() {
        typealias Helper = DictationAudioCapture
        #expect(Helper.settlingRoute(.pending, routeChangedSinceWaitBegan: false) == .pending)
        #expect(Helper.settlingRoute(.pending, routeChangedSinceWaitBegan: true) == .notPreferred)
        #expect(Helper.settlingRoute(.active, routeChangedSinceWaitBegan: true) == .active)
        #expect(Helper.settlingRoute(.notPreferred, routeChangedSinceWaitBegan: true) == .notPreferred)
    }

    // MARK: Startup timing attribution (0.4)

    @Test func startWithFirstAudioCountsTheHeadsetSwitchAsRouteSettle() async throws {
        var clock = ContinuousClock.now
        var route = DictationAudioCapture.PreferredHFPRoute.pending
        var running = false
        var starts = 0
        var polls = 0

        let timings = try await DictationAudioCapture.startWithFirstAudio(
            start: {
                starts += 1
                polls = 0
                running = true
                clock = clock.advanced(by: starts == 1 ? .milliseconds(15) : .milliseconds(20))
            },
            hasAudio: { starts == 2 && polls >= 10 },
            isRunning: { running },
            stop: { running = false },
            isCancelled: { false },
            waitForPreferredRoute: true,
            hfpRoute: { route },
            sleep: { duration in
                clock = clock.advanced(by: duration)
                guard duration == DictationAudioCapture.firstAudioPollInterval else { return }
                polls += 1
                if starts == 1, polls == 4 { route = .active; running = false }
            },
            now: { clock }
        )

        // Built-in start 15 + 40 until HFP lands, no backoff once it has landed; then HFP.
        #expect(timings.routeSettleMs == 55)
        #expect(timings.retryMs == 0)
        #expect(timings.engineStartMs == 20)
        #expect(timings.firstAudioWaitMs == 100)
        #expect(timings.audioStartMs == 175)
    }

    @Test func startWithFirstAudioSplitsRetryOutOfEngineStartAndKeepsAttempt0Timing() async throws {
        var clock = ContinuousClock.now
        var starts = 0
        var audioPollsOnAttempt1 = 0

        let timings = try await DictationAudioCapture.startWithFirstAudio(
            start: {
                starts += 1
                clock = clock.advanced(by: starts == 1 ? .milliseconds(150) : .milliseconds(120))
            },
            hasAudio: { starts == 2 && audioPollsOnAttempt1 >= 10 },
            isRunning: { true },
            stop: {},
            isCancelled: { false },
            sleep: { duration in
                clock = clock.advanced(by: duration)
                if starts == 2 {
                    audioPollsOnAttempt1 += 1
                }
            },
            now: { clock }
        )

        #expect(starts == 2)
        #expect(timings.routeSettleMs == 0)
        // Attempt 0's engine start (150ms) is preserved rather than overwritten by attempt 1
        // or inflated by attempt 0's 1000ms first-audio timeout + 250ms backoff.
        #expect(timings.engineStartMs == 150)
        #expect(timings.retryMs == 1_370)
        #expect(timings.firstAudioWaitMs == 100)
        #expect(timings.audioStartMs == 1_620)
        #expect(
            timings.routeSettleMs + timings.retryMs + timings.engineStartMs + timings.firstAudioWaitMs
                == timings.audioStartMs
        )
    }

    @Test func startWithFirstAudioAttributesThrowingAttempt0ToRetryAndUsesAttempt1EngineStart() async throws {
        var clock = ContinuousClock.now
        var starts = 0
        var audioPolls = 0

        let timings = try await DictationAudioCapture.startWithFirstAudio(
            start: {
                starts += 1
                if starts == 1 {
                    clock = clock.advanced(by: .milliseconds(40))
                    throw VoiceInputError.audioCaptureUnavailable
                }
                clock = clock.advanced(by: .milliseconds(120))
            },
            hasAudio: { starts == 2 && audioPolls >= 10 },
            isRunning: { true },
            stop: {},
            isCancelled: { false },
            sleep: { duration in
                clock = clock.advanced(by: duration)
                if starts == 2 { audioPolls += 1 }
            },
            now: { clock }
        )

        #expect(starts == 2)
        #expect(timings.routeSettleMs == 0)
        #expect(timings.retryMs == 290)
        #expect(timings.engineStartMs == 120)
        #expect(timings.firstAudioWaitMs == 100)
        #expect(timings.audioStartMs == 510)
    }

    #if os(iOS)
    @Test func categoryChangeNotificationDoesNotEndHeadsetRouteSettleWait() async {
        typealias Helper = DictationAudioCapture
        #expect(!Helper.shouldCountRouteSettleChange(reason: .categoryChange))
        #expect(Helper.shouldCountRouteSettleChange(reason: .routeConfigurationChange))
        #expect(Helper.shouldCountRouteSettleChange(reason: .newDeviceAvailable))
        #expect(Helper.shouldCountRouteSettleChange(reason: .oldDeviceUnavailable))
        #expect(Helper.shouldCountRouteSettleChange(reason: .override))
        #expect(Helper.shouldCountRouteSettleChange(reason: nil))

        let center = NotificationCenter()
        let capture = DictationAudioCapture(notificationCenter: center)
        capture._startCountingRouteChangesForTesting()
        defer { capture._stopCountingRouteChangesForTesting() }

        // iOS emits .categoryChange (~12 ms after setCategory) before HFP connects; ignore it.
        center.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.categoryChange.rawValue,
            ]
        )
        // A real route change posted afterwards is processed in FIFO order on OperationQueue.main.
        center.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue,
            ]
        )

        #expect(await waitForMainActorCondition { capture._routeChangeCountForTesting >= 1 })
        #expect(capture._routeChangeCountForTesting == 1)
    }
    #endif

    @Test func leavingTheHeadsetEndsTheAttemptInsteadOfPollingOutTheWindow() async throws {
        var log: [String] = []
        var route = DictationAudioCapture.PreferredHFPRoute.active
        var polls = 0
        var starts = 0
        await #expect(throws: (any Error).self) {
            try await DictationAudioCapture.startWithFirstAudio(
                start: { starts += 1; log.append("start\(starts)") },
                hasAudio: { false }, isRunning: { true },
                stop: { log.append("stop") },
                isCancelled: { false },
                hfpRoute: { route },
                sleep: { interval in
                    if interval == .milliseconds(250) {
                        log.append("backoff")
                    } else {
                        polls += 1
                        log.append("poll")
                        if polls == 3 { route = .notPreferred }
                    }
                }
            )
        }
        // Attempt 1 starts on the headset and is cut short at the third poll.
        // Attempt 2 starts off the headset, so it keeps the unchanged full window.
        let firstAttempt = ["start1", "poll", "poll", "poll", "stop", "backoff", "start2"]
        #expect(Array(log.prefix(firstAttempt.count)) == firstAttempt)
        #expect(polls == 3 + DictationAudioCapture.firstAudioPollAttempts)
    }

    @Test func attemptThatLosesTheHeadsetAfterAudioHasStartedStillSucceeds() async throws {
        var route = DictationAudioCapture.PreferredHFPRoute.active
        var polls = 0
        try await DictationAudioCapture.startWithFirstAudio(
            start: {},
            hasAudio: { polls == 2 }, isRunning: { true },
            stop: { Issue.record("Audio arrived; nothing to abort") },
            isCancelled: { false },
            hfpRoute: { route },
            sleep: { _ in
                polls += 1
                if polls == 2 { route = .notPreferred }
            }
        )
    }
}

// MARK: - The shared capture owner

@Suite("Dictation capture owner")
@MainActor
struct DictationAudioCaptureOwnerTests {
    @Test func startReturnsOnFirstAudioAndBridgesLevels() async throws {
        let capture = DictationAudioCapture(hfpRoute: { .notPreferred })
        let engine = FakeCaptureEngine()
        let timings = try await capture.start(
            waitForPreferredRoute: true, isCancelled: { false },
            makeEngine: { engine },
            sleep: { _ in
                engine.deliver(level: 0.3)
                await Task.yield()
            }
        )
        #expect(timings.retryMs == 0 && timings.routeSettleMs == 0)
        #expect(engine.stops.isEmpty)
        #expect(capture.isRunning)
        #expect(capture.metadata == engine.metadata)
        capture.finish()
        var levels: [Float] = []
        for await frame in capture.levels { levels.append(frame.level) }
        #expect(!levels.isEmpty && levels.allSatisfy { $0 == 0.3 })
        #expect(engine.stops == [false])
    }

    /// Cancelling a take that waits on a silent engine wakes the first-audio wait at once,
    /// not after its timer: the cancellation handler must hop to the MainActor to resume it.
    @Test func cancellingWhileWaitingForFirstAudioWakesTheWait() async throws {
        let capture = DictationAudioCapture(hfpRoute: { .notPreferred })
        let engine = FakeCaptureEngine()
        var outcome: String?
        let start = Task { @MainActor in
            do {
                try await capture.start(waitForPreferredRoute: false, isCancelled: { false }, makeEngine: { engine })
                outcome = "returned"
            } catch is CancellationError {
                outcome = "cancelled"
            } catch {
                outcome = "\(error)"
            }
        }
        // Let the start reach its wait.
        for _ in 0..<20 { await Task.yield() }
        start.cancel()
        let deadline = ContinuousClock.now + .seconds(1)
        while outcome == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(outcome == "cancelled")
        capture.finish()
    }

    @Test func silentEngineIsRetriedOnceThenFailsWithEveryAttemptReleased() async {
        let capture = DictationAudioCapture(hfpRoute: { .notPreferred })
        var engines: [FakeCaptureEngine] = []
        var abandoned = 0
        await #expect(throws: VoiceInputError.self) {
            try await capture.start(
                waitForPreferredRoute: true, isCancelled: { false },
                makeEngine: {
                    let engine = FakeCaptureEngine()
                    engines.append(engine)
                    return engine
                },
                abandonAttempt: { abandoned += 1 },
                sleep: { _ in }
            )
        }
        #expect(engines.count == 2)
        #expect(engines.allSatisfy { $0.stops == [false] })
        #expect(abandoned == 2)
        #expect(!capture.isRunning)
    }

    /// AirPods: the first engine starts on the built-in mic, iOS then switches to HFP,
    /// which stops that engine. The restart on the headset is free, so a silent first
    /// headset engine still gets its retry.
    @Test func headsetArrivingUnderTheFirstStartRestartsOnItWithoutSpendingTheRetry() async throws {
        var route = DictationAudioCapture.PreferredHFPRoute.pending
        let capture = DictationAudioCapture(notificationCenter: NotificationCenter(), hfpRoute: { route })
        var engines: [FakeCaptureEngine] = []
        var polls = 0
        try await capture.start(
            waitForPreferredRoute: true, isCancelled: { false },
            makeEngine: {
                polls = 0
                let engine = FakeCaptureEngine()
                engines.append(engine)
                return engine
            },
            sleep: { interval in
                guard interval != .milliseconds(250) else { return }
                polls += 1
                let current = engines.count
                if current == 1, polls == 3 {
                    route = .active
                    engines[0].isRunning = false
                }
                if current == 2, polls == 3 { engines[1].isRunning = false }
                if current == 3 {
                    engines[2].deliver()
                    await Task.yield()
                }
            }
        )
        #expect(engines.count == 3)
        #expect(engines.prefix(2).allSatisfy { $0.stops == [false] })
        #expect(engines[2].stops.isEmpty && capture.isRunning)
        capture.finish()
    }

    /// A real route change (not `.categoryChange`) while the headset is still pending means
    /// it is not coming: the headset that lands under the retry earns no free restart.
    @Test func countedRouteChangeEndsThePendingHeadsetWait() async throws {
        #if os(iOS)
        var route = DictationAudioCapture.PreferredHFPRoute.pending
        let center = NotificationCenter()
        let capture = DictationAudioCapture(notificationCenter: center, hfpRoute: { route })
        var engines: [FakeCaptureEngine] = []
        var polls = 0
        await #expect(throws: VoiceInputError.self) {
            try await capture.start(
                waitForPreferredRoute: true, isCancelled: { false },
                makeEngine: {
                    polls = 0
                    if engines.isEmpty {
                        engines.append(FakeCaptureEngine())
                        center.post(
                            name: AVAudioSession.routeChangeNotification, object: nil,
                            userInfo: [
                                AVAudioSessionRouteChangeReasonKey:
                                    AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue,
                            ]
                        )
                        throw VoiceInputError.audioCaptureUnavailable
                    }
                    let engine = FakeCaptureEngine()
                    engines.append(engine)
                    return engine
                },
                sleep: { interval in
                    if interval == .milliseconds(250) {
                        // Let the posted route change reach the counter before the retry.
                        _ = await waitForMainActorCondition { capture._routeChangeCountForTesting == 1 }
                        return
                    }
                    polls += 1
                    if engines.count == 2, polls == 3 {
                        route = .active
                        engines[1].isRunning = false
                    }
                }
            )
        }
        #expect(engines.count == 2, "No free restart once a counted route change ended the wait")
        #endif
    }

    /// An interruption (a call, Siri) can stop the engine while start waits for audio:
    /// that attempt is released and rebuilt once.
    @Test func engineStoppedUnderTheStartIsRebuiltOnce() async throws {
        let capture = DictationAudioCapture(hfpRoute: { .notPreferred })
        let interrupted = FakeCaptureEngine()
        let rebuilt = FakeCaptureEngine()
        var starts = 0
        try await capture.start(
            waitForPreferredRoute: false, isCancelled: { false },
            makeEngine: {
                starts += 1
                return starts == 1 ? interrupted : rebuilt
            },
            sleep: { interval in
                if starts == 1 { interrupted.isRunning = false }
                if starts == 2, interval != .milliseconds(250) {
                    rebuilt.deliver()
                    await Task.yield()
                }
            }
        )
        #expect(starts == 2)
        #expect(interrupted.stops == [false])
        #expect(rebuilt.stops.isEmpty)
        capture.finish()
    }

    @Test func stopDuringStartReleasesTheEngineWithoutRetry() async {
        let capture = DictationAudioCapture(hfpRoute: { .notPreferred })
        let engine = FakeCaptureEngine()
        var stopped = false
        var starts = 0
        await #expect(throws: CancellationError.self) {
            try await capture.start(
                waitForPreferredRoute: false, isCancelled: { stopped },
                makeEngine: {
                    starts += 1
                    return engine
                },
                sleep: { _ in
                    stopped = true
                    await capture.stop(flush: true)
                }
            )
        }
        #expect(starts == 1)
        #expect(engine.stops == [true], "Stop owns the take's tail; the aborted start adds no second stop")
    }

    @Test func rebuildKeepsLevelsOpenAndWaitsForTheNewEnginesAudio() async throws {
        let capture = DictationAudioCapture(hfpRoute: { .notPreferred })
        let first = FakeCaptureEngine()
        try await capture.start(
            waitForPreferredRoute: false, isCancelled: { false }, makeEngine: { first },
            sleep: { _ in
                first.deliver(level: 0.1)
                await Task.yield()
            }
        )
        await capture.stop(flush: true)
        #expect(first.stops == [true])

        let second = FakeCaptureEngine()
        var polls = 0
        try await capture.start(
            waitForPreferredRoute: false, isCancelled: { false }, makeEngine: { second },
            sleep: { _ in
                polls += 1
                second.deliver(level: 0.2)
                await Task.yield()
            }
        )
        #expect(polls > 0, "The first engine's audio must not count as the rebuilt engine's")
        capture.finish()
        var levels: [Float] = []
        for await frame in capture.levels { levels.append(frame.level) }
        #expect(levels.first == 0.1)
        #expect(levels.last == 0.2)
    }
}

// MARK: - Input queue

@Suite("Dictation input queue")
struct DictationInputQueueTests {
    /// 1 kHz mono: a 100 ms chunk is 100 frames.
    private static let format = AVAudioFormat(standardFormatWithSampleRate: 1_000, channels: 1)!

    private final class Deliveries: @unchecked Sendable {
        private let state = Mutex<(buffers: [AVAudioPCMBuffer], chunks: [[[Float]]], times: [AVAudioTime])>(([], [], []))
        let arrived = DispatchSemaphore(value: 0)
        /// Each chunk's first channel, copied when it was delivered.
        var chunks: [[Float]] { state.withLock { $0.chunks.map { $0[0] } } }
        /// Each delivered buffer's first channel as it reads now.
        var buffersNow: [[Float]] { state.withLock { $0.buffers.map { Deliveries.samples(of: $0)[0] } } }
        var times: [AVAudioTime] { state.withLock { $0.times } }

        /// Every delivered sample of `channel`, in order.
        func samples(_ channel: Int) -> [Float] { state.withLock { $0.chunks.flatMap { $0[channel] } } }

        func record(_ chunk: AVAudioPCMBuffer, _ time: AVAudioTime) {
            state.withLock {
                $0.buffers.append(chunk)
                $0.chunks.append(Self.samples(of: chunk))
                $0.times.append(time)
            }
            arrived.signal()
        }

        /// Waits until at least `frames` frames arrived.
        func wait(forFrames frames: Int) -> Bool {
            while samples(0).count < frames {
                guard arrived.wait(timeout: .now() + 2) == .success else { return false }
            }
            return true
        }

        private static func samples(of chunk: AVAudioPCMBuffer) -> [[Float]] {
            (0..<Int(chunk.format.channelCount)).map {
                Array(UnsafeBufferPointer(start: chunk.floatChannelData![$0], count: Int(chunk.frameLength)))
            }
        }
    }

    /// One I/O cycle of `count` frames counting up from `first` (channel `c` adds `c / 2`),
    /// or silent, stamped as the engine whose first cycle had `sampleTime` and `hostTime`.
    private func cycle(
        _ queue: DictationInputQueue,
        format: AVAudioFormat = Self.format,
        from first: Int,
        count: Int,
        silent: Bool = false,
        sampleTime: Double = 0,
        hostTime: UInt64 = 1
    ) {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        for channel in 0..<Int(format.channelCount) {
            for index in 0..<count {
                buffer.floatChannelData![channel][index] = silent ? 0 : Float(first + index) + Float(channel) / 2
            }
        }
        queue.receive(
            buffer.audioBufferList,
            frames: count,
            sampleTime: sampleTime + Double(first),
            hostTime: hostTime + ticks(first)
        )
    }

    private func ticks(_ frames: Int) -> UInt64 {
        AVAudioTime.hostTime(forSeconds: Double(frames) / Self.format.sampleRate)
    }

    private func ramp(_ range: Range<Int>) -> [Float] { range.map(Float.init) }

    @Test func firstCycleWithSoundIsKeptAtOnceThenWholeChunksAndTheRestOnDrain() throws {
        let deliveries = Deliveries()
        let queue = try DictationInputQueue(format: Self.format, deliver: deliveries.record, lost: { _ in
            Issue.record("Nothing overflowed")
        })
        let host: UInt64 = 1_000_000
        cycle(queue, from: 0, count: 10, sampleTime: 512, hostTime: host)
        #expect(deliveries.arrived.wait(timeout: .now() + 2) == .success)
        #expect(deliveries.chunks == [ramp(0..<10)], "The first cycle must not wait for a chunk")

        cycle(queue, from: 10, count: 50, sampleTime: 512, hostTime: host)
        cycle(queue, from: 60, count: 60, sampleTime: 512, hostTime: host)
        #expect(deliveries.arrived.wait(timeout: .now() + 2) == .success)
        #expect(deliveries.chunks.last == ramp(10..<110))

        queue.finish(drain: true)
        #expect(deliveries.chunks == [ramp(0..<10), ramp(10..<110), ramp(110..<120)])
        #expect(deliveries.buffersNow == deliveries.chunks, "A delivered chunk must never be reused")
        #expect(deliveries.times.map(\.sampleTime) == [512, 522, 622])
        #expect(deliveries.times.map(\.hostTime) == [host, host + ticks(10), host + ticks(110)])
        #expect(queue.firstCaptureHostTime == host)
    }

    /// Digital silence while the input warms up is not first audio: it waits for a whole
    /// chunk, and the cycle that brings sound goes at once with what is held before it.
    @Test func silenceWaitsForAWholeChunkUntilSoundArrives() throws {
        let deliveries = Deliveries()
        let queue = try DictationInputQueue(format: Self.format, deliver: deliveries.record, lost: { _ in
            Issue.record("Nothing overflowed")
        })
        cycle(queue, from: 0, count: 60, silent: true)
        #expect(deliveries.arrived.wait(timeout: .now() + 0.3) == .timedOut, "Silence alone is not first audio")

        cycle(queue, from: 60, count: 50, silent: true)
        #expect(deliveries.arrived.wait(timeout: .now() + 2) == .success)
        #expect(deliveries.chunks == [Array(repeating: 0, count: 100)])

        cycle(queue, from: 110, count: 5)
        #expect(deliveries.arrived.wait(timeout: .now() + 2) == .success, "Sound must not wait for a chunk")
        queue.finish(drain: true)
        #expect(deliveries.chunks == [Array(repeating: 0, count: 100), Array(repeating: 0, count: 10) + ramp(110..<115)])
    }

    /// A rebuild's engine starts its own input timeline: each chunk carries its engine's
    /// sample time, restarting from that engine's first cycle as the input tap's did, and
    /// host times that keep running across the rebuild.
    @Test func chunkTimesFollowEachEnginesTimelineAcrossARebuild() throws {
        let start: UInt64 = 1_000_000
        let rebuilt = start + ticks(500)
        var times: [AVAudioTime] = []
        for host in [start, rebuilt] {
            let deliveries = Deliveries()
            let queue = try DictationInputQueue(format: Self.format, deliver: deliveries.record, lost: { _ in
                Issue.record("Nothing overflowed")
            })
            cycle(queue, from: 0, count: 10, hostTime: host)
            #expect(deliveries.arrived.wait(timeout: .now() + 2) == .success)
            cycle(queue, from: 10, count: 110, hostTime: host)
            queue.finish(drain: true)
            times += deliveries.times
        }
        #expect(times.map(\.sampleTime) == [0, 10, 110, 0, 10, 110])
        #expect(times.map(\.hostTime) == [0, 10, 110].map { start + ticks($0) } + [0, 10, 110].map { rebuilt + ticks($0) })
        #expect(times.allSatisfy { $0.isSampleTimeValid && $0.isHostTimeValid && $0.sampleRate == Self.format.sampleRate })
    }

    /// Both channels read back whole while cycles and chunks straddle the ring's wrap.
    @Test func twoChannelsReadBackWholeAcrossTheRingsWrap() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 1_000, channels: 2)!
        let deliveries = Deliveries()
        let queue = try DictationInputQueue(format: format, deliver: deliveries.record, lost: { _ in
            Issue.record("Nothing overflowed")
        })
        let total = queue.capacity + 600
        var first = 0
        while first < total {
            let count = min(37, total - first)
            cycle(queue, format: format, from: first, count: count)
            first += count
            // Keep the consumer within the ring: it must wrap, not overflow.
            if first % 1_000 < 37 { #expect(deliveries.wait(forFrames: first - 100)) }
        }
        queue.finish(drain: true)
        #expect(deliveries.samples(0) == ramp(0..<total))
        #expect(deliveries.samples(1) == ramp(0..<total).map { $0 + 0.5 })
    }

    @Test func discardingFinishDeliversNothingMore() throws {
        let deliveries = Deliveries()
        let queue = try DictationInputQueue(format: Self.format, deliver: deliveries.record, lost: { _ in })
        cycle(queue, from: 0, count: 10)
        #expect(deliveries.arrived.wait(timeout: .now() + 2) == .success)
        cycle(queue, from: 10, count: 20)
        queue.finish(drain: false)
        #expect(deliveries.chunks == [ramp(0..<10)])
    }

    /// Audio that does not fit behind a stalled consumer fails the take instead of vanishing.
    @Test func overflowBehindAStalledConsumerIsReportedOnce() throws {
        let release = DispatchSemaphore(value: 0)
        let stalled = Atomic(false)
        let losses = Mutex<[String]>([])
        let queue = try DictationInputQueue(
            format: Self.format,
            // The consumer stalls on its first chunk until the ring has overflowed.
            deliver: { _, _ in
                if !stalled.exchange(true, ordering: .relaxed) { release.wait() }
            },
            lost: { error in losses.withLock { $0.append(String(describing: error)) } }
        )
        cycle(queue, from: 0, count: 10)
        for start in stride(from: 10, to: queue.capacity + 200, by: 100) {
            cycle(queue, from: start, count: 100)
        }
        release.signal()
        queue.finish(drain: true)
        #expect(losses.withLock { $0 } == [String(describing: VoiceInputError.captureBufferOverflow)])
    }
}

// MARK: - Bounded waits

@Suite("Dictation capture bounded waits")
@MainActor
struct DictationCaptureBoundedWaitTests {
    /// A dead audio unit can block `AVAudioEngine.stop()` and a dead converter its tail flush.
    /// Stop gives up on it after the limit and the take goes on with what it has.
    @Test func stopDoesNotWaitOnAnEngineThatNeverStops() async throws {
        let capture = DictationAudioCapture(hfpRoute: { .notPreferred }, engineStopLimit: .milliseconds(50))
        let engine = HangingCaptureEngine()
        defer { engine.release() }
        capture._installEngineForTesting(engine)
        let started = ContinuousClock.now
        await capture.stop(flush: true)
        #expect(started.duration(to: .now) < .seconds(2))
        #expect(!capture.isRunning)
        #expect(engine.didEnterStop(), "Stop did ask the engine to stop and flush")
    }

    @Test func anOperationThatNeverReturnsIsGivenUp() async throws {
        let gate = AsyncGate()
        let started = ContinuousClock.now
        let result: Int? = try await DictationAudioCapture.waitAtMost(.milliseconds(50)) {
            await gate.wait()
            return 1
        }
        #expect(result == nil)
        #expect(started.duration(to: .now) < .seconds(2))
        let finished = await DictationAudioCapture.finishes(within: .milliseconds(50)) { await gate.wait() }
        #expect(!finished)
        await gate.open()
    }

    /// A deadline that wins cancels the operation, so a waiter it holds (an observer, a
    /// socket read) is released instead of running on.
    @Test func aTimedOutOperationIsCancelled() async throws {
        let cancelled = CancellationLog()
        let result: Int? = try await DictationAudioCapture.waitAtMost(.milliseconds(50)) {
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                cancelled.mark()
                throw error
            }
            return 1
        }
        #expect(result == nil)
        #expect(await waitForMainActorCondition { cancelled.marked })
    }

    /// Cancelling the caller cancels the operation it waits on.
    @Test func aCancelledCallerCancelsTheOperation() async throws {
        let cancelled = CancellationLog()
        let caller = Task {
            await DictationAudioCapture.finishes(within: .seconds(30)) {
                do { try await Task.sleep(for: .seconds(30)) } catch { cancelled.mark() }
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        caller.cancel()
        let started = ContinuousClock.now
        _ = await caller.value
        #expect(started.duration(to: .now) < .seconds(5), "The caller does not wait out the 30 s limit")
        #expect(cancelled.marked)
    }

    @Test func anOperationInTimeKeepsItsResultAndError() async throws {
        let value: Int? = try await DictationAudioCapture.waitAtMost(.seconds(5)) { 7 }
        #expect(value == 7)
        await #expect(throws: VoiceInputError.self) {
            _ = try await DictationAudioCapture.waitAtMost(.seconds(5)) { () async throws -> Int in
                throw VoiceInputError.audioCaptureUnavailable
            }
        }
        let finished = await DictationAudioCapture.finishes(within: .seconds(5)) {}
        #expect(finished)
    }
}

// MARK: - Conversion

@Suite("Dictation capture conversion")
struct DictationCaptureConversionTests {
    /// Every microphone rate (built-in 48 kHz, 44.1 kHz, HFP 24 kHz, 16 kHz) reaches the
    /// consumer as 16 kHz mono at the right pitch, and the tail flush hands over the frames
    /// the resampler held back, so the take's length matches what was said.
    @Test(arguments: [16_000.0, 24_000.0, 44_100.0, 48_000.0])
    func everyMicrophoneRateBecomes16kAndTheTailFlushCompletesIt(inputRate: Double) throws {
        let source = try #require(AVAudioFormat(standardFormatWithSampleRate: inputRate, channels: 1))
        let sink = CollectingPCMSink()
        let feed = try DictationPCMFeed(
            from: source, to: DictationAudioCapture.speechFormat(), sink: sink, level: .converted
        )
        let tone = 440.0
        let amplitude: Float = 0.02
        let tapFrames = AVAudioFrameCount(inputRate / 10)
        let buffers = 20
        var phase = 0.0
        var levels: [Float] = []
        for _ in 0..<buffers {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: tapFrames))
            buffer.frameLength = tapFrames
            let samples = try #require(buffer.floatChannelData?[0])
            for i in 0..<Int(tapFrames) {
                samples[i] = amplitude * Float(sin(phase))
                phase += 2 * .pi * tone / inputRate
            }
            if let level = feed.feed(buffer, at: nil, nativeLevel: -1) { levels.append(level) }
        }
        let beforeFlush = sink.samples.count
        feed.flush()
        #expect(sink.failures.isEmpty)
        #expect(sink.formats.allSatisfy { $0.sampleRate == 16_000 && $0.channelCount == 1 })

        let expected = Double(buffers) * Double(tapFrames) / inputRate * 16_000
        if inputRate == 16_000 {
            #expect(sink.samples.count == beforeFlush, "Passthrough holds nothing back")
        } else {
            #expect(sink.samples.count > beforeFlush, "The resampler tail reaches the consumer at Stop")
        }
        #expect(abs(Double(sink.samples.count) - expected) <= 32, "\(sink.samples.count) of \(expected)")

        let settled = sink.samples.dropFirst(1_600).dropLast(1_600).map(Double.init)
        var crossings = 0
        for (a, b) in zip(settled, settled.dropFirst()) where (a < 0) != (b < 0) { crossings += 1 }
        let measuredHz = Double(crossings) / 2 / (Double(settled.count) / 16_000)
        #expect(abs(measuredHz - tone) < 5, "\(inputRate) Hz input played back at \(measuredHz) Hz")
        // The delivered 16 kHz audio's RMS × 25, not the native level passed in.
        let expectedLevel = Float(Double(amplitude) / sqrt(2)) * 25
        #expect(levels.dropFirst().allSatisfy { abs($0 - expectedLevel) < 0.05 }, "\(levels)")
    }

    @Test func nativeLevelFeedShowsTheTapsOwnLevel() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let feed = try DictationPCMFeed(from: format, to: nil, sink: CollectingPCMSink(), level: .native)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
        buffer.frameLength = 160
        #expect(feed.feed(buffer, at: nil, nativeLevel: 0.42) == 0.42)
    }

    @Test func conversionFailureGoesToTheSinkAndDeliversNothing() throws {
        let source = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let target = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let converter = try #require(TestOrdinaryConverter(from: source, to: target))
        converter.failure = .errorStatus
        let sink = CollectingPCMSink()
        let feed = DictationPCMFeed(converter: DictationAudioConverter(converter: converter), sink: sink, level: .converted)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 128))
        buffer.frameLength = 128
        #expect(feed.feed(buffer, at: nil, nativeLevel: 0) == nil)
        #expect(sink.failures == ["conversion"])
        #expect(sink.samples.isEmpty)
    }

    @Test func tailFlushFailureGoesToTheSinksFlushPolicy() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let converter = try #require(TestFailingFlushConverter(from: format, to: format))
        let sink = CollectingPCMSink()
        DictationPCMFeed(converter: DictationAudioConverter(converter: converter), sink: sink, level: .converted).flush()
        #expect(converter.flushCallCount == 1)
        #expect(sink.failures == ["flush"])
    }
}

// MARK: - Test doubles

/// A running microphone without hardware: levels are pushed by the test.
final class FakeCaptureEngine: DictationCaptureEngine {
    let audioLevels: AsyncStream<VoiceSpectrumFrame>
    let continuation: AsyncStream<VoiceSpectrumFrame>.Continuation
    var isRunning: Bool
    let metadata = ["input_ports": "MicrophoneBuiltIn"]
    private(set) var stops: [Bool] = []

    init(isRunning: Bool = true) {
        self.isRunning = isRunning
        (audioLevels, continuation) = AsyncStream.makeStream(of: VoiceSpectrumFrame.self)
    }

    func deliver(level: Float = 0.2) {
        continuation.yield(VoiceSpectrumFrame(level: level))
    }

    func stop(flush: Bool) {
        stops.append(flush)
        isRunning = false
        continuation.finish()
    }
}

/// Whether an operation saw its cancellation.
final class CancellationLog: Sendable {
    private let seen = Mutex(false)
    var marked: Bool { seen.withLock { $0 } }
    func mark() { seen.withLock { $0 = true } }
}

/// A microphone whose stop never returns, like a dead audio unit, until the test releases it.
final class HangingCaptureEngine: DictationCaptureEngine, @unchecked Sendable {
    let audioLevels = AsyncStream<VoiceSpectrumFrame> { $0.finish() }
    let isRunning = true
    let metadata: [String: String] = [:]
    private let stopEntered = DispatchSemaphore(value: 0)
    private let gate = DispatchSemaphore(value: 0)

    func didEnterStop() -> Bool {
        stopEntered.wait(timeout: .now() + 1) == .success
    }

    func stop(flush _: Bool) {
        stopEntered.signal()
        gate.wait()
    }

    func release() {
        gate.signal()
    }
}

/// Runs a real feed's Stop-time flush without a microphone.
final class FeedCaptureEngine: DictationCaptureEngine {
    let audioLevels = AsyncStream<VoiceSpectrumFrame> { $0.finish() }
    let isRunning = true
    let metadata: [String: String] = [:]
    private let feed: any DictationCaptureFeed

    init(feed: any DictationCaptureFeed) {
        self.feed = feed
    }

    func stop(flush: Bool) {
        if flush { feed.flush() }
    }
}

private final class CollectingPCMSink: DictationPCMSink {
    private(set) var samples: [Float] = []
    private(set) var formats: [AVAudioFormat] = []
    private(set) var failures: [String] = []

    func receive(_ buffer: AVAudioPCMBuffer) throws -> Bool {
        guard let channel = buffer.floatChannelData?[0] else { return false }
        formats.append(buffer.format)
        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        return true
    }

    func conversionFailed(_: Error) { failures.append("conversion") }
    func flushFailed(_: Error) { failures.append("flush") }
}
