import AVFoundation
import Foundation
import Testing
import UIKit
@testable import Oppi

@Suite("LiveVoiceAudioOwner")
@MainActor
struct LiveVoiceAudioOwnerTests {
    @Test("A valid output format is used as-is")
    func resolvedHardwareFormatKeepsValidOutput() throws {
        let output = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let input = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let resolved = try LiveVoiceCaptureEngineHelper.resolvedHardwareFormat(
            outputFormat: output,
            inputFormat: input
        )
        #expect(resolved.sampleRate == 48_000)
        #expect(resolved.channelCount == 1)
    }

    @Test("Mute stops capture so no more PCM is forwarded")
    func muteStopsCapture() async throws {
        let engine = FakeLiveVoiceCaptureEngine()
        let owner = LiveVoiceAudioOwner(engine: engine)
        var forwarded: [Data] = []
        owner.onPCM = { forwarded.append($0) }

        try await owner.start()
        #expect(owner.isCapturing)
        #expect(engine.isCapturing)

        engine.emit(Data([1, 2]))
        await waitUntil { forwarded == [Data([1, 2])] }

        owner.setMuted(true)
        #expect(!owner.isCapturing)
        #expect(!engine.isCapturing)

        engine.emit(Data([3, 4]))
        await Task.yield()
        #expect(forwarded == [Data([1, 2])])
    }

    @Test("Unmute resumes capture on the same owner")
    func unmuteResumesCapture() async throws {
        let engine = FakeLiveVoiceCaptureEngine()
        let owner = LiveVoiceAudioOwner(engine: engine)
        var forwarded: [Data] = []
        owner.onPCM = { forwarded.append($0) }

        try await owner.start()
        owner.setMuted(true)
        owner.setMuted(false)

        #expect(owner.isCapturing)
        engine.emit(Data([5]))
        await waitUntil { forwarded == [Data([5])] }
    }

    @Test("The system's audio interruptions reach the call from start, through a suspend, until stop")
    func reportsInterruptionsWhileTheCallHoldsAudio() async throws {
        let events = NotificationCenter()
        let owner = LiveVoiceAudioOwner(
            engine: FakeLiveVoiceCaptureEngine(),
            playback: FakeLiveVoicePlaybackEngine(),
            systemEvents: events
        )
        var reported: [Bool] = []
        owner.onInterruption = { reported.append($0) }

        Self.postInterruption(.began, to: events)
        #expect(reported.isEmpty, "No call audio yet, nothing to interrupt")

        try await owner.start()
        Self.postInterruption(.began, to: events)
        owner.suspend()
        Self.postInterruption(.ended, to: events)
        await waitUntil { reported == [true, false] }
        #expect(reported == [true, false])

        try await owner.start()
        owner.stop()
        Self.postInterruption(.began, to: events)
        await Task.yield()
        #expect(reported == [true, false], "A stopped call hears no more interruptions")
    }

    @Test("The app becoming active reaches the call from start, through a suspend, until stop")
    func reportsForegroundWhileTheCallHoldsAudio() async throws {
        let events = NotificationCenter()
        let owner = LiveVoiceAudioOwner(
            engine: FakeLiveVoiceCaptureEngine(),
            playback: FakeLiveVoicePlaybackEngine(),
            systemEvents: events
        )
        var foregrounds = 0
        owner.onForeground = { foregrounds += 1 }

        events.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(foregrounds == 0, "No call audio yet")

        try await owner.start()
        owner.suspend()
        events.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await waitUntil { foregrounds == 1 }
        #expect(foregrounds == 1)

        owner.stop()
        events.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await Task.yield()
        #expect(foregrounds == 1, "A stopped call hears no more foregrounds")
    }

    private static func postInterruption(_ type: AVAudioSession.InterruptionType, to events: NotificationCenter) {
        events.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue]
        )
    }

    @Test("Owner never opens the dictation stream")
    func neverOpensDictationStream() {
        let owner = LiveVoiceAudioOwner(engine: FakeLiveVoiceCaptureEngine())
    }

    @Test("Inbound PCM plays even while capture is muted")
    func inboundPcmPlaysWhileMuted() async throws {
        let engine = FakeLiveVoiceCaptureEngine()
        let playback = FakeLiveVoicePlaybackEngine()
        let owner = LiveVoiceAudioOwner(engine: engine, playback: playback)
        try await owner.start()
        owner.setMuted(true)
        owner.play(Data([9, 8]))
        #expect(playback.played == [Data([9, 8])])
        #expect(!owner.isCapturing)
    }

    @Test("stopPlayback flushes the current generation")
    func stopPlaybackFlushesGeneration() {
        let playback = FakeLiveVoicePlaybackEngine()
        let owner = LiveVoiceAudioOwner(engine: FakeLiveVoiceCaptureEngine(), playback: playback)
        owner.play(Data([1]))
        owner.stopPlayback()
        owner.play(Data([2]))
        #expect(playback.played == [Data([1]), Data([2])])
        #expect(playback.stops == 1)
    }
}

@Suite("LiveVoicePlaybackScheduler")
struct LiveVoicePlaybackSchedulerTests {
    /// 60 ms of 24 kHz audio, about one network chunk.
    private let chunk = 1_440

    @Test("A reply waits for 180 ms of audio, then plays continuously")
    func primesBeforePlaying() {
        var scheduler = LiveVoicePlaybackScheduler()
        do { let decision = scheduler.receive(frames: chunk, at: 0); #expect(decision == .hold) }
        do { let decision = scheduler.receive(frames: chunk, at: 0.05); #expect(decision == .hold) }
        // Held audio is not speech yet: the call still shows Listening.
        #expect(!scheduler.isPlaying)
        do { let decision = scheduler.receive(frames: chunk, at: 0.1); #expect(decision == .startWithHeld) }
        #expect(scheduler.isPlaying)
        do { let decision = scheduler.receive(frames: chunk, at: 0.15); #expect(decision == .schedule) }
        do { let started = scheduler.primeTimedOut(at: 0.3); #expect(!started) }
    }

    @Test("A short reply starts when the prime wait runs out")
    func shortReplyStartsOnTimeout() {
        var scheduler = LiveVoicePlaybackScheduler()
        do { let decision = scheduler.receive(frames: chunk, at: 0); #expect(decision == .hold) }
        do { let started = scheduler.primeTimedOut(at: 0.3); #expect(started) }
        do { let decision = scheduler.receive(frames: chunk, at: 0.05); #expect(decision == .schedule) }
    }

    @Test("A queue that runs dry mid-reply counts an underrun and re-primes")
    func countsUnderrunAndReprimes() {
        var scheduler = LiveVoicePlaybackScheduler()
        for i in 0..<3 { _ = scheduler.receive(frames: chunk, at: Double(i) * 0.01) }
        scheduler.played(frames: chunk * 2, at: 0.15)
        #expect(scheduler.isPlaying)
        scheduler.played(frames: chunk, at: 0.2)
        #expect(!scheduler.isPlaying)
        do { let decision = scheduler.receive(frames: chunk, at: 0.5); #expect(decision == .hold) }
        #expect(scheduler.stats.underruns == 1)
        #expect(scheduler.stats.maxGapMs == 480)

        // A new reply after a pause is not an underrun, and its gap is not jitter.
        var fresh = LiveVoicePlaybackScheduler()
        _ = fresh.receive(frames: chunk * 3, at: 0)
        fresh.played(frames: chunk * 3, at: 0.2)
        _ = fresh.receive(frames: chunk, at: 3)
        #expect(fresh.stats.underruns == 0)
        #expect(fresh.stats.maxGapMs == 0)
    }

    @Test("Talking over a reply drops its queued audio and starts the next reply primed")
    func flushDropsQueue() {
        var scheduler = LiveVoicePlaybackScheduler()
        _ = scheduler.receive(frames: chunk * 3, at: 0)
        scheduler.flush(userTalked: true)
        #expect(!scheduler.isPlaying)
        scheduler.flush(userTalked: true)
        #expect(scheduler.stats.flushes == 1)
        _ = scheduler.receive(frames: chunk * 3, at: 0.4)
        scheduler.flush(userTalked: false) // an audio restart, not the user
        #expect(scheduler.stats.flushes == 1)
        do { let decision = scheduler.receive(frames: chunk, at: 0.5); #expect(decision == .hold) }
        #expect(scheduler.stats.underruns == 0)
    }

    @Test("Steady replies lower the prime one step per reply, down to the floor")
    func steadyRepliesLowerPrime() {
        var scheduler = LiveVoicePlaybackScheduler()
        // Chunks 50 ms apart: each reply uses up 50 ms of its starting audio.
        let primes = (0..<7).map { playReply(&scheduler, at: Double($0) * 5) }
        #expect(primes == [180, 160, 140, 120, 100, 100, 100])
        #expect(scheduler.primeWait == 0.22)
        // Replies that never lag still stop at the floor.
        for reply in 7..<12 { playReply(&scheduler, at: Double(reply) * 5, chunks: 1, frames: 24_000) }
        #expect(scheduler.primeMs == LiveVoicePlaybackScheduler.floorPrimeMs)
        #expect(scheduler.stats.minPrimeMs == 100)
        #expect(scheduler.stats.underruns == 0)
    }

    @Test("A late chunk raises the prime to its lag plus margin, capped at the safe prime")
    func lateChunkRaisesPrime() {
        var scheduler = LiveVoicePlaybackScheduler()
        for reply in 0..<5 { playReply(&scheduler, at: Double(reply) * 5) }
        #expect(scheduler.primeMs == 100)
        // Two chunks fill the 100 ms prime; the next lands 100 ms after playback starts.
        _ = scheduler.receive(frames: chunk, at: 25)
        _ = scheduler.receive(frames: chunk, at: 25.05)
        _ = scheduler.receive(frames: chunk, at: 25.15)
        #expect(scheduler.primeMs == 140)
        scheduler.played(frames: chunk * 3, at: 25.4)
        // One long chunk starts the reply, and the next waits 160 ms.
        _ = scheduler.receive(frames: chunk * 4, at: 30)
        _ = scheduler.receive(frames: chunk, at: 30.16)
        #expect(scheduler.primeMs == LiveVoicePlaybackScheduler.safePrimeMs)
        #expect(scheduler.stats.maxLagMs == 160)
        // That reply plays out clean, but its lag plus margin still never primes past safe.
        scheduler.played(frames: chunk * 5, at: 30.5)
        _ = scheduler.receive(frames: chunk, at: 35)
        #expect(scheduler.primeMs == LiveVoicePlaybackScheduler.safePrimeMs)
        #expect(scheduler.primeWait == 0.3)
        #expect(scheduler.stats.underruns == 0)
    }

    @Test("The user's turn after a reply played out still lowers the prime; a cut-off reply does not")
    func flushOnlyKeepsPrimeForCutOffReply() {
        var scheduler = LiveVoicePlaybackScheduler()
        playReply(&scheduler, at: 0)
        // The user starts talking once the reply is over: nothing queued to drop.
        scheduler.flush(userTalked: true)
        #expect(scheduler.stats.flushes == 0)
        #expect(playReply(&scheduler, at: 5) == 160)
        // This reply is talked over mid-play, so the one after it keeps its prime.
        _ = scheduler.receive(frames: chunk * 3, at: 10)
        #expect(scheduler.primeMs == 140)
        scheduler.flush(userTalked: true)
        #expect(scheduler.stats.flushes == 1)
        _ = scheduler.receive(frames: chunk, at: 15)
        #expect(scheduler.primeMs == 140)
        #expect(scheduler.stats.underruns == 0)
    }

    @Test("An underrun puts the prime straight back to the safe prime")
    func underrunRestoresSafePrime() {
        var scheduler = LiveVoicePlaybackScheduler()
        for reply in 0..<5 { playReply(&scheduler, at: Double(reply) * 5) }
        #expect(scheduler.primeMs == 100)
        _ = scheduler.receive(frames: chunk * 2, at: 25)
        scheduler.played(frames: chunk * 2, at: 25.12)
        do { let decision = scheduler.receive(frames: chunk, at: 25.4); #expect(decision == .hold) }
        #expect(scheduler.stats.underruns == 1)
        #expect(scheduler.primeMs == LiveVoicePlaybackScheduler.safePrimeMs)
        #expect(scheduler.primeWait == 0.3)
    }

    @Test("A chunk that lands after the queue ran out counts an underrun before the drain is reported")
    func lateChunkBeforeDrainReportCountsUnderrun() {
        var scheduler = LiveVoicePlaybackScheduler()
        for reply in 0..<5 { playReply(&scheduler, at: Double(reply) * 5) }
        #expect(scheduler.primeMs == 100)
        // 120 ms starts playing; the next chunk comes 200 ms later, before `played` reports it.
        _ = scheduler.receive(frames: chunk * 2, at: 25)
        do { let decision = scheduler.receive(frames: chunk, at: 25.2); #expect(decision == .schedule) }
        #expect(scheduler.stats.underruns == 1)
        #expect(scheduler.primeMs == LiveVoicePlaybackScheduler.safePrimeMs)
        // Playback restarted with that chunk: one 50 ms later is in time.
        _ = scheduler.receive(frames: chunk, at: 25.25)
        #expect(scheduler.stats.underruns == 1)
    }

    /// Plays one reply to the end: `chunks` arrivals `spacing` apart from `start`.
    /// Returns the prime the reply started with.
    @discardableResult
    private func playReply(
        _ scheduler: inout LiveVoicePlaybackScheduler,
        at start: TimeInterval,
        chunks: Int = 10,
        frames: Int = 1_440,
        spacing: TimeInterval = 0.05
    ) -> Int {
        _ = scheduler.receive(frames: frames, at: start)
        let prime = scheduler.primeMs
        for i in 1..<max(chunks, 1) { _ = scheduler.receive(frames: frames, at: start + Double(i) * spacing) }
        scheduler.played(frames: frames * chunks, at: start + 2)
        return prime
    }
}

@MainActor
private final class FakeLiveVoicePlaybackEngine: LiveVoicePlaybackEngine {
    var onPlaybackActiveChange: (@MainActor (Bool) -> Void)?
    private(set) var played: [Data] = []
    private(set) var stops = 0
    private(set) var teardowns = 0

    func play(_ pcm: Data) {
        played.append(pcm)
    }

    func stopPlayback() {
        stops += 1
    }

    func teardown() {
        teardowns += 1
    }
}

@MainActor
private final class FakeLiveVoiceCaptureEngine: LiveVoiceCaptureEngine {
    private(set) var isCapturing = false
    private var handler: (@Sendable (Data) -> Void)?

    func start(onPCM: @escaping @Sendable (Data) -> Void) throws {
        handler = onPCM
        isCapturing = true
    }

    func stopCapture() {
        handler = nil
        isCapturing = false
    }

    func emit(_ data: Data) {
        handler?(data)
    }
}

private func waitUntil(
    timeoutMs: Int = 500,
    _ predicate: @escaping @MainActor () -> Bool
) async {
    let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1_000)
    while Date() < deadline {
        if await MainActor.run(body: predicate) {
            return
        }
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(10))
    }
}
