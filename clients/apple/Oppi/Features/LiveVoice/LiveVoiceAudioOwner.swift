import Accelerate
@preconcurrency import AVFoundation
import Foundation
import Synchronization
#if os(iOS)
import UIKit
#endif
import DictationCore
import DictationAudio

/// Duplex capture owner for Live Voice. Mute stops the input tap.
///
/// This is not the dictation stream. PCM is handed to the Live Voice call
/// channel so the server Yuwp adapter can commit utterances.
@MainActor
protocol LiveVoiceAudioOwning: AnyObject {
    var isCapturing: Bool { get }
    var onPCM: (@MainActor (Data) -> Void)? { get set }
    /// True while the agent's reply is playing, false once it has gone quiet.
    var onPlaybackActiveChange: (@MainActor (Bool) -> Void)? { get set }
    /// The system took the call's audio session (`true`: a phone call, Siri, an alarm) or
    /// handed it back (`false`). Reported from the first `start()` until `stop()`, through
    /// `suspend()`.
    var onInterruption: (@MainActor (Bool) -> Void)? { get set }
    /// The app became active again. Reported over the same span as `onInterruption`.
    var onForeground: (@MainActor () -> Void)? { get set }
    func start() async throws
    func setMuted(_ muted: Bool)
    func play(_ pcm: Data)
    func stopPlayback()
    /// A held call: capture and playback stop, but the call keeps its claim on the app's
    /// audio and never deactivates the session. `start()` resumes.
    func suspend()
    func stop()
}

@MainActor
protocol LiveVoiceCaptureEngine: AnyObject {
    var isCapturing: Bool { get }
    func start(onPCM: @escaping @Sendable (Data) -> Void) throws
    func stopCapture()
}

@MainActor
protocol LiveVoicePlaybackEngine: AnyObject {
    var onPlaybackActiveChange: (@MainActor (Bool) -> Void)? { get set }
    func play(_ pcm: Data)
    func stopPlayback()
    func teardown()
}

@MainActor
final class LiveVoiceAudioOwner: LiveVoiceAudioOwning {
    private(set) var isCapturing = false
    var onPCM: (@MainActor (Data) -> Void)?
    var onPlaybackActiveChange: (@MainActor (Bool) -> Void)? {
        get { playback?.onPlaybackActiveChange }
        set { playback?.onPlaybackActiveChange = newValue }
    }
    var onInterruption: (@MainActor (Bool) -> Void)?
    var onForeground: (@MainActor () -> Void)?

    private let engine: LiveVoiceCaptureEngine
    private let playback: LiveVoicePlaybackEngine?
    /// Where the audio session's interruptions arrive; tests post to their own.
    private let systemEvents: NotificationCenter
    private var started = false
    private var muted = false
    /// Interruption and foreground observers. They outlive `suspend()`: the interruption's end,
    /// or the app becoming active, is what resumes a suspended call.
    private var systemObservers: [NSObjectProtocol] = []

    init(
        engine: LiveVoiceCaptureEngine,
        playback: LiveVoicePlaybackEngine? = nil,
        systemEvents: NotificationCenter = .default
    ) {
        self.engine = engine
        self.playback = playback ?? (engine as? LiveVoicePlaybackEngine)
        self.systemEvents = systemEvents
    }

    func start() async throws {
        started = true
        muted = false
        // Same process-wide claim dictation holds: read aloud and media autoplay
        // stay quiet while the call owns the microphone and speaker.
        AudioPlayerService.beginProcessCaptureInterruption(owner: self)
        observeInterruptions()
        try beginCapture()
    }

    /// A phone call, Siri, or an alarm deactivates the session and stops the engine. The call
    /// is not a system call, so nothing else tells it: it pauses on `began` and resumes
    /// on `ended`, whether or not iOS sets `shouldResume`. A resume the system refuses fails
    /// the call with the reason (`LiveVoiceCallController.startCaptureIfNeeded`). iOS does not
    /// promise an `ended`, so the app becoming active is reported too (`onForeground`).
    private func observeInterruptions() {
        #if os(iOS)
        guard systemObservers.isEmpty else { return }
        systemObservers.append(systemEvents.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard let type = raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) else { return }
            MainActor.assumeIsolated { self?.onInterruption?(type == .began) }
        })
        systemObservers.append(systemEvents.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onForeground?() }
        })
        #endif
    }

    func setMuted(_ muted: Bool) {
        self.muted = muted
        if muted {
            engine.stopCapture()
            isCapturing = false
            return
        }
        guard started else { return }
        try? beginCapture()
    }

    func play(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        playback?.play(pcm)
    }

    func stopPlayback() {
        playback?.stopPlayback()
    }

    func suspend() {
        // The process capture claim stays: read-aloud must not restore its session or
        // autoplay start while a phone call holds this one.
        started = false
        playback?.teardown()
        engine.stopCapture()
        isCapturing = false
    }

    func stop() {
        let wasStarted = started
        started = false
        muted = false
        playback?.teardown()
        engine.stopCapture()
        isCapturing = false
        for observer in systemObservers { systemEvents.removeObserver(observer) }
        systemObservers.removeAll()
        let playbackRestored = AudioPlayerService.endProcessCaptureInterruption(owner: self)
        // Mirrors VoiceInputManager.releaseAudioSessionAfterCapture: free the session
        // (Music resumes, Bluetooth leaves HFP) only after a real call, and only when
        // no other capture or restored playback took it over. A stop with no call
        // running must not cut off read-aloud or audio replies.
        #if os(iOS)
        if wasStarted, !playbackRestored {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    private func beginCapture() throws {
        try engine.start { [weak self] data in
            Task { @MainActor in
                self?.forward(data)
            }
        }
        isCapturing = engine.isCapturing
    }

    private func forward(_ data: Data) {
        guard started, !muted, isCapturing, !data.isEmpty else { return }
        onPCM?(data)
    }
}

/// Jitter buffer for Live Voice playback, kept apart from AVFoundation so it is testable.
///
/// Network audio arrives in uneven chunks. Playing each one the moment it lands turns every
/// late chunk into an audible gap, so a reply starts only once `primeFrames` are queued (or
/// `primeWait` has passed, for short replies), and the queue re-primes whenever it runs dry.
///
/// The prime adapts within a call. While a reply plays, its lag is how much of the audio queued
/// at its start the network used up before more arrived. Any lag raises the next start's prime
/// to the lag plus `primeMarginMs` at once; each reply that plays out without an underrun
/// lowers it by at most `primeStepMs`. The prime stays between `floorPrimeMs` and
/// `safePrimeMs`, and an underrun puts it back to `safePrimeMs`.
struct LiveVoicePlaybackScheduler {
    enum Decision: Equatable {
        /// Keep the chunk until the queue is primed.
        case hold
        /// Play everything held so far, then this chunk.
        case startWithHeld
        /// Already playing: queue the chunk behind the others.
        case schedule
    }

    /// One call's playback, logged when the call's audio stops.
    struct Stats: Equatable {
        var chunks = 0
        var receivedFrames = 0
        /// Longest wait between two chunks of the same reply, in milliseconds.
        var maxGapMs = 0
        /// The queue ran dry and more audio of the same reply arrived soon after.
        var underruns = 0
        /// Queued audio dropped because the user talked over the reply.
        var flushes = 0
        /// Lowest prime any reply started with.
        var minPrimeMs = LiveVoicePlaybackScheduler.safePrimeMs
        /// Most of its starting audio a reply used up waiting for the network.
        var maxLagMs = 0
    }

    static let sampleRate = 24_000
    /// A call's first reply, and any reply after an underrun, primes this much.
    static let safePrimeMs = 180
    /// The least a steady link primes. No phone playback stats existed when it was set: the
    /// server sees xAI deliver every reply ahead of real time, so the risk is the last hop to
    /// the phone, where a Wi-Fi or cellular radio can hold packets for around 100 ms. Tune it
    /// from the `max_lag_ms` and `min_prime_ms` of logged calls.
    static let floorPrimeMs = 100
    /// Kept on top of the worst lag seen, for the next reply to be a little worse.
    static let primeMarginMs = 40
    /// The most one clean reply lowers the prime, so a single quiet reply cannot undo jitter.
    static let primeStepMs = 20
    /// Gaps longer than this are a pause between replies, not jitter.
    static let replyGap: TimeInterval = 1.0

    private(set) var stats = Stats()
    /// The prime the next reply starts with.
    private(set) var primeMs = Self.safePrimeMs
    var primeFrames: Int { Self.sampleRate * primeMs / 1000 }
    /// A reply shorter than the prime starts after this, the prime plus the 120 ms slack the
    /// safe prime always had.
    var primeWait: TimeInterval { Double(primeMs + 120) / 1000 }
    /// A reply is on its way out of the speaker: started and not yet drained or flushed.
    var isPlaying: Bool { !priming }
    private var priming = true
    private var heldFrames = 0
    private var queuedFrames = 0
    private var lastArrival: TimeInterval?
    private var drainedAt: TimeInterval?
    /// When the playing reply started, the audio it started with, and what arrived since.
    private var startedAt: TimeInterval = 0
    private var startQueuedMs: Double = 0
    private var framesSinceStart = 0
    private var replyLagMs = 0
    /// The last reply played out to its end; it lowers the prime unless more of it follows. A
    /// flush after that (the user's next turn) keeps it; a reply cut off mid-play never set it.
    private var replyPlayedOut = false

    mutating func receive(frames: Int, at now: TimeInterval) -> Decision {
        stats.chunks += 1
        stats.receivedFrames += frames
        if let lastArrival, now - lastArrival < Self.replyGap {
            stats.maxGapMs = max(stats.maxGapMs, Int(((now - lastArrival) * 1000).rounded()))
        }
        lastArrival = now
        guard priming else {
            noteLag(frames: frames, at: now)
            queuedFrames += frames
            return .schedule
        }
        if heldFrames == 0 { adaptPrime(at: now) }
        heldFrames += frames
        guard heldFrames >= primeFrames else { return .hold }
        startHeld(at: now)
        return .startWithHeld
    }

    /// The prime wait ran out; true when held audio should start now.
    mutating func primeTimedOut(at now: TimeInterval) -> Bool {
        guard priming, heldFrames > 0 else { return false }
        startHeld(at: now)
        return true
    }

    mutating func played(frames: Int, at now: TimeInterval) {
        queuedFrames = max(0, queuedFrames - frames)
        guard !priming, queuedFrames == 0 else { return }
        priming = true
        drainedAt = now
        replyPlayedOut = true
    }

    /// Drops held and queued audio. Only a drop the user caused counts as a flush.
    mutating func flush(userTalked: Bool) {
        if userTalked, heldFrames > 0 || queuedFrames > 0 { stats.flushes += 1 }
        priming = true
        heldFrames = 0
        queuedFrames = 0
        drainedAt = nil
        lastArrival = nil
    }

    /// The first chunk of the next reply, or of the same reply after it ran dry.
    private mutating func adaptPrime(at now: TimeInterval) {
        if let drainedAt, now - drainedAt < Self.replyGap {
            stats.underruns += 1
            primeMs = Self.safePrimeMs
        } else if replyPlayedOut {
            let stepped = max(Self.floorPrimeMs, replyLagMs + Self.primeMarginMs, primeMs - Self.primeStepMs)
            primeMs = min(Self.safePrimeMs, stepped)
        }
        replyPlayedOut = false
    }

    /// Audio plays in real time from `startedAt`; arrivals slower than that use up the start's
    /// queued audio. A next reply primed for that lag would have survived this one.
    private mutating func noteLag(frames: Int, at now: TimeInterval) {
        let playedMs = (now - startedAt) * 1000
        let lag = Int((playedMs - Self.durationMs(framesSinceStart)).rounded())
        framesSinceStart += frames
        if lag > replyLagMs {
            replyLagMs = lag
            stats.maxLagMs = max(stats.maxLagMs, lag)
            primeMs = max(primeMs, min(Self.safePrimeMs, lag + Self.primeMarginMs))
        }
        // The speaker ran out before this chunk came: `played` reports a drain only after the
        // output latency and a main-actor hop, so the queue still looked busy. The chunk plays
        // at once, which restarts the real-time clock with only it queued.
        guard Double(lag) >= startQueuedMs else { return }
        stats.underruns += 1
        primeMs = Self.safePrimeMs
        startedAt = now
        startQueuedMs = Self.durationMs(frames)
        framesSinceStart = 0
    }

    private static func durationMs(_ frames: Int) -> Double {
        Double(frames * 1000) / Double(sampleRate)
    }

    private mutating func startHeld(at now: TimeInterval) {
        stats.minPrimeMs = min(stats.minPrimeMs, primeMs)
        priming = false
        startQueuedMs = Self.durationMs(heldFrames)
        queuedFrames += heldFrames
        heldFrames = 0
        startedAt = now
        framesSinceStart = 0
        replyLagMs = 0
    }
}

/// The call's latest mic and playback spectra for the composer's orb.
///
/// The audio taps write it on their own threads, with the same analyzer dictation uses and
/// no allocation; the orb reads it once per drawn frame. Nothing here waits on the UI, so a
/// call in the background or with the screen off does the same audio work as before.
final class LiveVoiceAudioMeter: Sendable {
    struct Levels: Equatable, Sendable {
        var mic = DictationLevelFrame.zero
        var playback = DictationLevelFrame.zero
        /// The reply's RMS level as it leaves the player, for the barge-in echo guard.
        var playbackDBFS = LiveVoiceBargeInDetector.silenceDBFS
    }

    private let levels = Mutex(Levels())

    var current: Levels { levels.withLock { $0 } }

    func publishMic(_ frame: DictationLevelFrame) {
        levels.withLock { $0.mic = frame }
    }

    func publishPlayback(_ frame: DictationLevelFrame, dbfs: Float = LiveVoiceBargeInDetector.silenceDBFS) {
        levels.withLock {
            $0.playback = frame
            $0.playbackDBFS = dbfs
        }
    }

    func reset() {
        levels.withLock { $0 = Levels() }
    }
}

/// One play-and-record session so Live Voice capture can coexist with playback.
@MainActor
final class LiveVoiceDuplexCaptureEngine: LiveVoiceCaptureEngine, LiveVoicePlaybackEngine {
    /// A pause this long ends a reply. Shorter gaps fall between two sentences of one reply.
    private static let quietAfterReply: Duration = .milliseconds(600)

    private(set) var isCapturing = false
    var onPlaybackActiveChange: (@MainActor (Bool) -> Void)?
    private let meter: LiveVoiceAudioMeter
    private var reportedPlaying = false
    private var quietTask: Task<Void, Never>?
    private var audioEngine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var tapInstalled = false
    private var scheduler = LiveVoicePlaybackScheduler()
    private var held: [AVAudioPCMBuffer] = []
    /// Bumped on every flush so callbacks from dropped buffers are ignored.
    private var generation = 0
    private var primeTimer: Task<Void, Never>?
    private var echoCancellation = false
    private var onPCM: (@Sendable (Data) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var recoveries = 0

    init(meter: LiveVoiceAudioMeter) {
        self.meter = meter
    }

    func start(onPCM: @escaping @Sendable (Data) -> Void) throws {
        // The session is set up here, once per capture start, never per played chunk.
        try activateSession()
        if audioEngine == nil {
            audioEngine = AVAudioEngine()
        }
        guard let engine = audioEngine else {
            throw VoiceInputError.internalError("Live Voice audio engine is unavailable")
        }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        self.onPCM = onPCM
        observeAudioChanges(of: engine)
        enableEchoCancellation(on: engine)
        // Install the mic tap on a bare engine. Attaching the 24 kHz playback
        // graph first makes inputNode.outputFormat report 0 Hz on device.
        try LiveVoiceCaptureEngineHelper.installTap(engine: engine, meter: meter, onPCM: onPCM)
        tapInstalled = true
        try attachPlayback(to: engine)
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        isCapturing = true
    }

    func stopCapture() {
        if tapInstalled {
            audioEngine?.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        isCapturing = false
        // A removed tap sends no more frames; the orb must not hold the last word.
        meter.publishMic(.zero)
    }

    func stopPlayback() {
        dropPlayback(userTalked: true)
    }

    private func dropPlayback(userTalked: Bool) {
        generation &+= 1
        primeTimer?.cancel()
        primeTimer = nil
        held.removeAll()
        scheduler.flush(userTalked: userTalked)
        player?.stop()
        player?.reset()
        // Dropped audio is over now, not after the quiet delay: the user is talking.
        quietTask?.cancel()
        quietTask = nil
        setPlaybackActive(false)
    }

    /// Reports a reply starting at once and ending only after `quietAfterReply` of silence,
    /// so the gap between two sentences does not flip the call back to listening.
    private func reportPlaybackActivity() {
        if scheduler.isPlaying {
            quietTask?.cancel()
            quietTask = nil
            setPlaybackActive(true)
            return
        }
        guard reportedPlaying, quietTask == nil else { return }
        quietTask = Task { [weak self] in
            try? await Task.sleep(for: Self.quietAfterReply)
            guard let self, !Task.isCancelled else { return }
            self.quietTask = nil
            if !self.scheduler.isPlaying { self.setPlaybackActive(false) }
        }
    }

    private func setPlaybackActive(_ active: Bool) {
        guard reportedPlaying != active else { return }
        reportedPlaying = active
        onPlaybackActiveChange?(active)
    }

    func teardown() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        onPCM = nil
        stopCapture()
        let stats = scheduler.stats
        stopPlayback()
        audioEngine?.stop()
        if let player {
            player.removeTap(onBus: 0)
            audioEngine?.detach(player)
        }
        player = nil
        playbackFormat = nil
        let hadEngine = audioEngine != nil
        audioEngine = nil
        meter.reset()
        if hadEngine {
            Self.logCallAudio(stats, primeMs: scheduler.primeMs, echoCancellation: echoCancellation, recoveries: recoveries)
        }
        scheduler = LiveVoicePlaybackScheduler()
        echoCancellation = false
        recoveries = 0
    }

    func play(_ pcm: Data) {
        // Audio before the call's engine exists has nowhere to play.
        guard !pcm.isEmpty, let player, let format = playbackFormat,
              let buffer = LiveVoiceCaptureEngineHelper.pcm16LEBuffer(data: pcm, format: format) else {
            return
        }
        switch scheduler.receive(frames: Int(buffer.frameLength), at: ProcessInfo.processInfo.systemUptime) {
        case .hold:
            held.append(buffer)
            armPrimeTimer()
        case .startWithHeld:
            held.append(buffer)
            startHeld()
        case .schedule:
            schedule(buffer, on: player)
        }
    }

    private func armPrimeTimer() {
        guard primeTimer == nil else { return }
        let generation = generation
        let wait = scheduler.primeWait
        primeTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            self.primeTimer = nil
            if self.scheduler.primeTimedOut(at: ProcessInfo.processInfo.systemUptime) { self.startHeld() }
        }
    }

    private func startHeld() {
        primeTimer?.cancel()
        primeTimer = nil
        guard let player else { return }
        // A restart that failed earlier left the engine stopped; a stopped player plays nothing.
        if audioEngine?.isRunning == false { restartEngine(reason: "stopped_at_reply") }
        let buffers = held
        held.removeAll()
        for buffer in buffers { schedule(buffer, on: player) }
        if !player.isPlaying { player.play() }
        reportPlaybackActivity()
    }

    private func schedule(_ buffer: AVAudioPCMBuffer, on player: AVAudioPlayerNode) {
        let generation = generation
        let frames = Int(buffer.frameLength)
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                self.scheduler.played(frames: frames, at: ProcessInfo.processInfo.systemUptime)
                self.reportPlaybackActivity()
            }
        }
    }

    /// AirPods connecting, a phone call or Siri, or a speaker change stops the engine, and no
    /// more audio plays or records until it restarts. Restart it with the same graph. An
    /// interruption's pause and resume are the call's (`LiveVoiceAudioOwner.onInterruption`,
    /// which tears this engine down); this restart covers an `ended` whose `began` never came.
    private func observeAudioChanges(of engine: AVAudioEngine) {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.recover(reason: "configuration_change") }
        })
        #if os(iOS)
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .ended else { return }
            MainActor.assumeIsolated { self?.recover(reason: "interruption_ended") }
        })
        #endif
    }

    private func recover(reason: String) {
        guard let engine = audioEngine else { return }
        recoveries += 1
        // Queued audio was lost with the stopped engine; start the next reply primed.
        dropPlayback(userTalked: false)
        if isCapturing, let onPCM {
            if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
            tapInstalled = false
            do {
                try LiveVoiceCaptureEngineHelper.installTap(engine: engine, meter: meter, onPCM: onPCM)
                tapInstalled = true
            } catch {
                Self.logRestartFailure(reason: reason, step: "mic_tap", error: error)
            }
        }
        // Playback restarts even if the mic could not; the next reply retries a failed start.
        restartEngine(reason: reason)
    }

    private func restartEngine(reason: String) {
        guard let engine = audioEngine, !engine.isRunning else { return }
        do {
            try activateSession()
            engine.prepare()
            try engine.start()
        } catch {
            Self.logRestartFailure(reason: reason, step: "engine", error: error)
        }
    }

    private static func logRestartFailure(reason: String, step: String, error: Error) {
        ClientLog.warning("LiveVoice", "Audio restart failed", metadata: [
            "reason": reason,
            "step": step,
            "error_domain": (error as NSError).domain,
            "error_code": String((error as NSError).code),
        ])
    }

    /// Voice processing cancels the speaker's echo from the mic. Without it the server hears
    /// Grok's own voice, takes it for the user talking over the reply, and cuts the reply off.
    private func enableEchoCancellation(on engine: AVAudioEngine) {
        // Voice processing can only change on a stopped engine (unmute restarts capture on a
        // running one).
        guard !engine.isRunning, !engine.inputNode.isVoiceProcessingEnabled else { return }
        do {
            try engine.inputNode.setVoiceProcessingEnabled(true)
            echoCancellation = true
        } catch {
            ClientLog.warning("LiveVoice", "Echo cancellation unavailable", metadata: [
                "error_domain": (error as NSError).domain,
                "error_code": String((error as NSError).code),
            ])
        }
    }

    private static func logCallAudio(
        _ stats: LiveVoicePlaybackScheduler.Stats,
        primeMs: Int,
        echoCancellation: Bool,
        recoveries: Int
    ) {
        Telemetry.record(
            AppLiveVoiceCallPlayback(
                chunks: stats.chunks,
                receivedMs: Double(stats.receivedFrames * 1000 / LiveVoicePlaybackScheduler.sampleRate),
                maxGapMs: Double(stats.maxGapMs),
                underruns: stats.underruns,
                flushes: stats.flushes,
                minPrimeMs: Double(stats.minPrimeMs),
                finalPrimeMs: Double(primeMs),
                maxLagMs: Double(stats.maxLagMs),
                audioRestarts: recoveries,
                echoCancellation: echoCancellation
            )
        )
        ClientLog.info("LiveVoice", "Call playback", flush: true)
    }

    /// The call's category, mode, and rate, then the session on. The `audio` background mode
    /// keeps a running call recording and playing with the app in the background or locked.
    private func activateSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetoothHFP]
        )
        try session.setPreferredSampleRate(16_000)
        try session.setActive(true)
        #endif
    }

    private func attachPlayback(to engine: AVAudioEngine) throws {
        guard player == nil else { return }
        let playerNode = AVAudioPlayerNode()
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: Double(LiveVoicePlaybackScheduler.sampleRate),
            channels: 1
        ) else {
            throw VoiceInputError.internalError("Cannot create Live Voice playback format")
        }
        // Everything that can throw comes first, so a failure leaves no node on the engine.
        let spectrum = try VoiceSpectrumAnalyzer()
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        #if DEBUG
        if TestLaunchContract.silencesAudioOutput { engine.mainMixerNode.outputVolume = 0 }
        #endif
        LiveVoiceCaptureEngineHelper.installPlaybackTap(
            player: playerNode,
            format: format,
            spectrum: spectrum,
            meter: meter
        )
        player = playerNode
        playbackFormat = format
    }
}

/// Non-actor helper so the input tap does not inherit MainActor isolation.
enum LiveVoiceCaptureEngineHelper {
    static func resolvedHardwareFormat(
        outputFormat: AVAudioFormat,
        inputFormat: AVAudioFormat
    ) throws -> AVAudioFormat {
        if outputFormat.sampleRate > 0, outputFormat.channelCount > 0 {
            return outputFormat
        }
        if inputFormat.sampleRate > 0, inputFormat.channelCount > 0 {
            return inputFormat
        }
        throw VoiceInputError.internalError("Microphone input format unavailable")
    }

    /// The agent's voice as it leaves the speaker, measured like the mic so the orb moves
    /// with whichever side is talking.
    static func installPlaybackTap(
        player: AVAudioPlayerNode,
        format: AVAudioFormat,
        spectrum: VoiceSpectrumAnalyzer,
        meter: LiveVoiceAudioMeter
    ) {
        player.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            var rms: Float = 0
            if let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                vDSP_rmsqv(channel, vDSP_Stride(buffer.stride), &rms, vDSP_Length(buffer.frameLength))
            }
            meter.publishPlayback(spectrum.analyze(buffer), dbfs: LiveVoiceBargeInDetector.dbfs(rms: rms))
        }
    }

    static func installTap(
        engine: AVAudioEngine,
        meter: LiveVoiceAudioMeter,
        onPCM: @escaping @Sendable (Data) -> Void
    ) throws {
        let inputNode = engine.inputNode
        let inputFormat = try resolvedHardwareFormat(
            outputFormat: inputNode.outputFormat(forBus: 0),
            inputFormat: inputNode.inputFormat(forBus: 0)
        )

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else {
            throw VoiceInputError.internalError("Cannot create Live Voice 16kHz mono format")
        }
        // Spectrum from the native-rate tap, as dictation measures it.
        let spectrum = try VoiceSpectrumAnalyzer()

        let converter: AVAudioConverter?
        if inputFormat != targetFormat {
            guard let audioConverter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                throw VoiceInputError.internalError("Cannot create Live Voice audio converter")
            }
            converter = audioConverter
        } else {
            converter = nil
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
            meter.publishMic(spectrum.analyze(buffer))
            let outputBuffer: AVAudioPCMBuffer
            if let converter {
                let frameCapacity = AVAudioFrameCount(ceil(
                    Double(buffer.frameLength) * targetFormat.sampleRate / inputFormat.sampleRate
                ))
                guard let converted = AVAudioPCMBuffer(
                    pcmFormat: targetFormat,
                    frameCapacity: frameCapacity
                ) else { return }

                var error: NSError?
                // Supply each tap buffer once. Returning it on every request repeats mic
                // audio to the server whenever the converter asks for more input.
                nonisolated(unsafe) var suppliedInput = false
                converter.convert(to: converted, error: &error) { _, outStatus in
                    guard !suppliedInput else {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    suppliedInput = true
                    outStatus.pointee = .haveData
                    return buffer
                }
                if error != nil { return }
                outputBuffer = converted
            } else {
                outputBuffer = buffer
            }

            let pcmData = convertToInt16PCM(buffer: outputBuffer)
            guard !pcmData.isEmpty else { return }
            onPCM(pcmData)
        }
    }

    /// Float32 PCM to signed 16-bit PCM, clamped to [-1, 1].
    static func convertToInt16PCM(buffer: AVAudioPCMBuffer) -> Data {
        guard let floatData = buffer.floatChannelData?[0] else { return Data() }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return Data() }

        var data = Data(count: frameLength * 2)
        data.withUnsafeMutableBytes { rawBuffer in
            guard let int16Ptr = rawBuffer.bindMemory(to: Int16.self).baseAddress else { return }
            for i in 0..<frameLength {
                let sample = max(-1.0, min(1.0, floatData[i]))
                int16Ptr[i] = Int16(sample * Float(Int16.max))
            }
        }
        return data
    }

    static func pcm16LEBuffer(data: Data, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let channels = Int(format.channelCount)
        guard channels > 0, data.count >= channels * 2 else { return nil }
        let frameCount = data.count / (channels * 2)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let floatChannels = buffer.floatChannelData else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        data.withUnsafeBytes { rawBuffer in
            guard let bytes = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            for frame in 0..<frameCount {
                for channel in 0..<channels {
                    let byteOffset = (frame * channels + channel) * 2
                    let sample = Int16(bitPattern: UInt16(bytes[byteOffset]) | (UInt16(bytes[byteOffset + 1]) << 8))
                    floatChannels[channel][frame] = max(-1, Float(sample) / 32768.0)
                }
            }
        }
        return buffer
    }
}
