// Cohere Transcribe 2 — live session by re-decoding a bounded window.
//
// Ported from Yuwp's `CohereStreamingSession.swift` onto Oppi's Metal 4 engine
// actor and the `CohereLiveWordTiming` seam.
//
// The encoder has no cache, so one live step is one full pass over the last
// `windowSec` seconds: log-mel, FastConformer, cross-attention state, prompt
// and greedy decode of the window's transcript. What keeps the cost bounded is
// trimming the window at the committed boundary (plus `contextSec` of already
// committed audio) and force-committing when it reaches the cap. When a word
// timer is attached, the boundary is where the timing heads place the end of
// the committed text in the window; without a timer, the window drains at the
// cap. Until the take's first commit, a window holds speech only once two steps
// (320 ms) of contiguous audio are over the RMS gate: a take opens on near-silence
// (mic warm-up, the headset route switching, the ready haptic), where a loud slice
// or two apart make the decoder write words nobody said.
//
// After the first commit, a Silero VAD stream decides mid-take pauses. Twenty-five
// 36 ms frames below `offThreshold` (900 ms) stop decoding; three frames at or
// above `onThreshold` (108 ms) start it again from a 400 ms pre-roll before the
// detected onset, so a quiet headset's first consonant is kept. Entering a pause
// commits only the held-back units two decodes already agreed on; the rest stays
// on screen but leaves agreement, and stop while paused decodes nothing.
//
// With a `pauseAudio` source, entering a pause also decodes the finished speech segment
// (from the resume that reopened the take, or the take start) as one batch pass with
// auto language and the take's mode. Its text replaces that segment in the displayed
// take only: agreement keeps its own text, and later live words append after the
// revision.
//
// Live steps and pause passes decode without the scripts of languages the take cannot
// be in (`CohereSuppressedScripts`): kana in a Chinese and English take, say. The
// final pass decodes without that constraint.

import Dispatch
import Foundation
import os

private let cohereLiveLogger = Logger(subsystem: "dev.chenda.CohereKit", category: "CohereLive")

/// Output of one bounded-window encode + greedy decode pass on `CohereEngine`.
public struct CohereWindowResult: Sendable {
    public var text: String
    public var tokens: [Int]
    public var activations: CohereWindowActivations?
    public var timings: CohereStageTimings
    /// Each chosen token's log-probability, for a scored decode; empty otherwise.
    public var tokenLogProbs: [Float]

    public init(
        text: String,
        tokens: [Int] = [],
        activations: CohereWindowActivations? = nil,
        timings: CohereStageTimings = CohereStageTimings(),
        tokenLogProbs: [Float] = []
    ) {
        self.text = text
        self.tokens = tokens
        self.activations = activations
        self.timings = timings
        self.tokenLogProbs = tokenLogProbs
    }
}

/// Engine surface consumed by `CohereLiveSession` (`CohereEngine` in production,
/// fakes in unit tests).
public protocol CohereLiveEngine: Actor {
    /// Dedicated serial queue backing the engine's custom executor, when any.
    /// `CohereLiveSession` shares this queue so live steps and batch passes
    /// serialize directly on the engine's executor and never block the main thread.
    nonisolated var liveExecutorQueue: DispatchSerialQueue? { get }

    /// The word timer loaded with the model (its timing heads and alignment tokenizer),
    /// or nil when the model has none: live commits are then placed by draining at the cap.
    nonisolated var liveWordTimer: (any CohereLiveWordTiming)? { get }

    /// One batch pass whose greedy decode never writes the `suppressing` scripts.
    func transcribe(
        samples: [Float],
        language: String?,
        mode: String,
        suppressing: CohereSuppressedScripts
    ) async throws -> String

    /// One bounded-window encode + greedy decode pass that never writes the `suppressing`
    /// scripts. When `scoring` is true, the result also carries each chosen token's
    /// log-probability in `tokenLogProbs`.
    func decodeWindow(
        samples: [Float],
        language: String?,
        mode: String,
        maxNewTokens: Int?,
        stopOnRepetition: Bool,
        captureActivations: Bool,
        scoring: Bool,
        suppressing: CohereSuppressedScripts
    ) async throws -> CohereWindowResult
}

public extension CohereLiveEngine {
    nonisolated var liveExecutorQueue: DispatchSerialQueue? { nil }
    nonisolated var liveWordTimer: (any CohereLiveWordTiming)? { nil }

    /// One batch pass that may write any script: the final pass.
    func transcribe(samples: [Float], language: String?, mode: String) async throws -> String {
        try await transcribe(samples: samples, language: language, mode: mode, suppressing: [])
    }
}

/// The Silero pause decision: a two-state hysteresis over 36 ms speech probabilities.
public struct CoherePauseDetection: Sendable, Equatable {
    /// A speaking take pauses after this many consecutive frames below `offThreshold`.
    /// 25 frames (900 ms): the replay's 15-frame (540 ms) first cut paused in this
    /// speaker's natural 0.7–1 s gaps and lost live words on the clean and HFP sets.
    public var offFrames: Int
    public var offThreshold: Float
    /// A paused take resumes after this many consecutive frames at or above `onThreshold`.
    public var onFrames: Int
    public var onThreshold: Float
    /// Audio kept before the resume onset, so a quiet or voiceless first sound is not clipped.
    public var preRollSec: Double

    public init(
        offFrames: Int = 25,
        offThreshold: Float = 0.35,
        onFrames: Int = 3,
        onThreshold: Float = 0.50,
        preRollSec: Double = 0.40
    ) {
        self.offFrames = offFrames
        self.offThreshold = offThreshold
        self.onFrames = onFrames
        self.onThreshold = onThreshold
        self.preRollSec = preRollSec
    }
}

/// Configuration for `CohereLiveSession`.
public struct CohereLiveConfig: Sendable, Equatable {
    /// Default RMS speech-gate threshold. Yuwp's 0.010 fallback starves quiet Bluetooth HFP
    /// input: on speech band-limited to 300–3400 Hz at -10 dB, 35% of 160 ms speech chunks
    /// pass 0.010 and 69% pass 0.003, while room tone at -66 dBFS passes neither (0%).
    public static let defaultSpeechRMSThreshold: Float = 0.003
    /// Default whole-window CTC blank veto: a step whose hypothesis' mean blank posterior over
    /// the decode window is at least this shows no text and does not commit it. On the full
    /// 252-clip replay it leaves live text and final text where they were, and cuts noise-only
    /// phantom words from 55 shown (25 committed) to 48 (16).
    public static let defaultStepCTCBlankVeto: Double = 0.8

    /// Audio cap for one live decode, in seconds.
    public var windowSec: Double
    /// Already committed audio kept in front of the committed boundary for context, in seconds.
    public var contextSec: Double
    /// Audio that accumulates before a live step decodes, in seconds.
    public var stepSec: Double
    /// Newest agreement units never committed immediately (words, or characters for zh/ja).
    public var holdback: Int
    /// Minimum RMS amplitude for 160 ms of audio to count as speech.
    public var speechRMSThreshold: Float
    /// Minimum speech duration that must sit in the window before agreement may commit.
    public var minimumCommitSpeechSec: Double
    /// Collect per-step evidence (`tokenLogProbs`, `blankFraction`, `ctcBlankShare`) for the
    /// dev bench: a scored decode plus the timing head's blank share. Off by default; the app
    /// never pays for it.
    public var collectStepEvidence: Bool
    /// Veto a step whose hypothesis' mean CTC blank posterior over the whole decode window
    /// is at least this: its text is not shown and not applied to agreement. 0.8 is the
    /// shipped default; nil turns the rule off (the bench baseline).
    public var stepCTCBlankVeto: Double?
    /// The Silero pause rule. Inert unless the session has a `CohereLiveVoiceActivity`.
    public var pauseDetection: CoherePauseDetection

    public init(
        windowSec: Double = 2.0,
        contextSec: Double = 0.8,
        stepSec: Double = 0.16,
        holdback: Int = 1,
        speechRMSThreshold: Float = Self.defaultSpeechRMSThreshold,
        minimumCommitSpeechSec: Double = 0.5,
        collectStepEvidence: Bool = false,
        stepCTCBlankVeto: Double? = Self.defaultStepCTCBlankVeto,
        pauseDetection: CoherePauseDetection = CoherePauseDetection()
    ) {
        self.windowSec = windowSec
        self.contextSec = contextSec
        self.stepSec = stepSec
        self.holdback = holdback
        self.speechRMSThreshold = speechRMSThreshold
        self.minimumCommitSpeechSec = minimumCommitSpeechSec
        self.collectStepEvidence = collectStepEvidence
        self.stepCTCBlankVeto = stepCTCBlankVeto
        self.pauseDetection = pauseDetection
    }
}

/// Audio for a finished pause segment, looked up by session sample index. The app reads
/// it from the take buffer and the bench from the clip in memory, so the live session
/// never keeps a whole take just for a pause pass.
public typealias CoherePauseAudio = @Sendable (_ startSample: Int, _ endSample: Int) -> [Float]?

/// One successful pause pass: a finished segment decoded again as one batch pass and
/// substituted into the displayed take text. The live agreement is untouched.
public struct CoherePausePassResult: Sendable, Equatable {
    public var segmentStartSample: Int
    public var segmentEndSample: Int
    /// The segment's live text before the batch decode, for the change animation.
    public var liveText: String
    /// The batch decode's text for the segment.
    public var revisedText: String
    /// The displayed take text the revision settled: the finished segments joined, ending
    /// with `revisedText`. A step can carry later live words after it.
    public var settledText: String
    /// Character offset in `settledText` where `revisedText` starts.
    public var startOffset: Int
    /// Characters of `settledText` the revisions settle: its length.
    public var settledPrefixLength: Int
    public var durationMs: Double

    public init(
        segmentStartSample: Int,
        segmentEndSample: Int,
        liveText: String,
        revisedText: String,
        settledText: String,
        startOffset: Int,
        settledPrefixLength: Int,
        durationMs: Double
    ) {
        self.segmentStartSample = segmentStartSample
        self.segmentEndSample = segmentEndSample
        self.liveText = liveText
        self.revisedText = revisedText
        self.settledText = settledText
        self.startOffset = startOffset
        self.settledPrefixLength = settledPrefixLength
        self.durationMs = durationMs
    }
}

/// Snapshot emitted after a live step runs (or is skipped on silence).
public struct CohereLiveStepResult: Sendable {
    public var stepIndex: Int
    public var audioEndSample: Int
    public var windowStartSample: Int
    public var windowEndSample: Int
    public var boundarySample: Int
    public var didDecode: Bool
    public var hypothesis: String
    public var committedText: String
    /// The tentative tail shown after the committed text.
    public var activeText: String
    /// Committed text and the shown tail.
    public var fullText: String
    /// The text a stop now would settle: committed text and the tail agreement holds,
    /// without a tail kept only on screen.
    public var settledText: String
    public var timedWords: [CohereTimedWord]
    public var timings: CohereStageTimings
    public var stepWallSeconds: Double
    public var coalescedSteps: Int
    public var decodedTokenCount: Int
    /// Each chosen token's log-probability for this decode, when the session collects evidence.
    public var tokenLogProbs: [Float]
    /// Share of the window's last 0.5 s encoder frames the timing head calls blank, when collected.
    public var blankFraction: Double?
    /// Share of those frames where blank beats every one of the hypothesis's own CTC labels,
    /// when collected and the hypothesis has labels.
    public var ctcBlankFraction: Double?
    /// Mean blank posterior over those frames, when collected and the hypothesis has labels.
    public var ctcBlankMean: Double?
    /// True when a veto rule suppressed this decode's text: it was neither shown nor applied to
    /// agreement, and the tail before it was dropped, as if the step had decoded nothing.
    public var vetoed: Bool
    /// A finished segment this step revised with a pause pass, when one ran.
    public var pausePass: CoherePausePassResult?

    public init(
        stepIndex: Int,
        audioEndSample: Int,
        windowStartSample: Int,
        windowEndSample: Int,
        boundarySample: Int,
        didDecode: Bool,
        hypothesis: String,
        committedText: String,
        activeText: String,
        fullText: String,
        settledText: String,
        timedWords: [CohereTimedWord] = [],
        timings: CohereStageTimings = CohereStageTimings(),
        stepWallSeconds: Double = 0,
        coalescedSteps: Int = 0,
        decodedTokenCount: Int = 0,
        tokenLogProbs: [Float] = [],
        blankFraction: Double? = nil,
        ctcBlankFraction: Double? = nil,
        ctcBlankMean: Double? = nil,
        vetoed: Bool = false,
        pausePass: CoherePausePassResult? = nil
    ) {
        self.stepIndex = stepIndex
        self.audioEndSample = audioEndSample
        self.windowStartSample = windowStartSample
        self.windowEndSample = windowEndSample
        self.boundarySample = boundarySample
        self.didDecode = didDecode
        self.hypothesis = hypothesis
        self.committedText = committedText
        self.activeText = activeText
        self.fullText = fullText
        self.settledText = settledText
        self.timedWords = timedWords
        self.timings = timings
        self.stepWallSeconds = stepWallSeconds
        self.coalescedSteps = coalescedSteps
        self.decodedTokenCount = decodedTokenCount
        self.tokenLogProbs = tokenLogProbs
        self.blankFraction = blankFraction
        self.ctcBlankFraction = ctcBlankFraction
        self.ctcBlankMean = ctcBlankMean
        self.vetoed = vetoed
        self.pausePass = pausePass
    }
}

/// Aggregated live-session performance and behavior metrics (no transcript text).
public struct CohereLiveMetrics: Sendable, Equatable {
    public var decodeStepLatenciesMs: [Double]
    public var stepP50Ms: Double?
    public var stepP95Ms: Double?
    public var stepP99Ms: Double?
    public var stepMaxMs: Double?
    public var decodeCount: Int
    public var stepsCoalesced: Int
    /// Audio position (seconds from take start) at the first step with committed text.
    public var firstCommittedAudioSeconds: Double?
    /// Wall-clock milliseconds from session start until committed text first appeared.
    public var firstCommittedWallMs: Double?
    /// Tentative words (CJK and kana: characters) shown and then withdrawn uncommitted.
    public var retractedWords: Int
    /// Share of the session's audio the speech gate judged as speech, 0–1; nil before any audio.
    public var speechRatio: Double?
    /// Decode steps the whole-window CTC blank veto suppressed.
    public var vetoedSteps: Int
    /// 36 ms frames the voice-activity model scored, and their inference time.
    public var voiceActivityFrames: Int
    public var voiceActivityMs: Double
    /// Cadence steps the session ran (decoded or skipped), for per-step costs.
    public var stepCount: Int
    /// Pause passes attempted, how many failed, and each attempt's wall time.
    public var pausePassCount: Int
    public var pausePassFailures: Int
    public var pausePassDurationsMs: [Double]
    public var pausePassP50Ms: Double?
    public var pausePassP95Ms: Double?
    public var pausePassMaxMs: Double?

    public init(
        decodeStepLatenciesMs: [Double] = [],
        stepP50Ms: Double? = nil,
        stepP95Ms: Double? = nil,
        stepP99Ms: Double? = nil,
        stepMaxMs: Double? = nil,
        decodeCount: Int = 0,
        stepsCoalesced: Int = 0,
        firstCommittedAudioSeconds: Double? = nil,
        firstCommittedWallMs: Double? = nil,
        retractedWords: Int = 0,
        speechRatio: Double? = nil,
        vetoedSteps: Int = 0,
        voiceActivityFrames: Int = 0,
        voiceActivityMs: Double = 0,
        stepCount: Int = 0,
        pausePassCount: Int = 0,
        pausePassFailures: Int = 0,
        pausePassDurationsMs: [Double] = [],
        pausePassP50Ms: Double? = nil,
        pausePassP95Ms: Double? = nil,
        pausePassMaxMs: Double? = nil
    ) {
        self.decodeStepLatenciesMs = decodeStepLatenciesMs
        self.stepP50Ms = stepP50Ms
        self.stepP95Ms = stepP95Ms
        self.stepP99Ms = stepP99Ms
        self.stepMaxMs = stepMaxMs
        self.decodeCount = decodeCount
        self.stepsCoalesced = stepsCoalesced
        self.firstCommittedAudioSeconds = firstCommittedAudioSeconds
        self.firstCommittedWallMs = firstCommittedWallMs
        self.retractedWords = retractedWords
        self.speechRatio = speechRatio
        self.vetoedSteps = vetoedSteps
        self.voiceActivityFrames = voiceActivityFrames
        self.voiceActivityMs = voiceActivityMs
        self.stepCount = stepCount
        self.pausePassCount = pausePassCount
        self.pausePassFailures = pausePassFailures
        self.pausePassDurationsMs = pausePassDurationsMs
        self.pausePassP50Ms = pausePassP50Ms
        self.pausePassP95Ms = pausePassP95Ms
        self.pausePassMaxMs = pausePassMaxMs
    }

    public static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let clamped = max(0, min(1, p))
        let index = min(sorted.count - 1, max(0, Int((Double(sorted.count) * clamped).rounded(.up)) - 1))
        return sorted[index]
    }
}

/// Result of `CohereLiveSession.finishOnStop`: the live text once the audio no step saw is decoded.
public struct CohereLiveStopResult: Sendable {
    public var text: String
    public var metrics: CohereLiveMetrics

    public init(text: String, metrics: CohereLiveMetrics) {
        self.text = text
        self.metrics = metrics
    }
}

/// Live Cohere Transcribe 2 dictation session running on the engine's serial executor.
public actor CohereLiveSession {
    private struct SpeechEntry {
        let start: Int
        let end: Int
        let samples: Int
        /// A frame the voice-activity model scored as speech, rather than a slice over the RMS gate.
        var voice = false
    }

    private enum PauseState {
        case speaking
        case paused
    }

    /// The last commit-eligible decode, kept until the next decode or skipped step so an
    /// agreed held-back tail can be committed with its timing when a pause starts.
    private struct LastDecode {
        let hypothesis: String
        let unitStarts: [Int]
        let uncommittedStartUnit: Int
        let windowStart: Int
        let audioEnd: Int
        let activations: CohereWindowActivations?
        let timed: TimedSplit?
        let timingRan: Bool
    }

    private let engine: any CohereLiveEngine
    private let voiceActivity: (any CohereLiveVoiceActivity)?
    private let executorQueue: DispatchSerialQueue
    private let wordTimer: (any CohereLiveWordTiming)?
    private let externalStepVeto: (any CohereLiveStepVeto)?
    private let pauseAudio: CoherePauseAudio?
    private let config: CohereLiveConfig
    private let language: String?
    private let mode: String
    /// Scripts live steps and pause passes never write.
    private let suppressedScripts: CohereSuppressedScripts

    private let stepSamples: Int
    private let windowSamples: Int
    private let contextSamples: Int
    private let minimumCommitSpeechSamples: Int
    /// Contiguous gate-passing audio a window needs before it decodes, until the first
    /// commit: two steps.
    private let minimumOpeningSpeechRun: Int
    /// Audio kept before a resume onset.
    private let preRollSamples: Int
    /// Generated-token cap for one live decode.
    public let maxNewTokens: Int

    /// Thread-safe audio inbox written from the non-actor capture tap and drained on the engine executor.
    private let inbox = OSAllocatedUnfairLock(initialState: [[Float]]())

    /// Audio from session sample `audioStart` on: the current window and what arrived since.
    /// Audio before the window is dropped, so a long take holds about one window, not the take.
    private var audio: [Float] = []
    private var audioStart = 0
    /// Samples received since the last step ran.
    private var pendingSamples = 0
    /// The part of `pendingSamples` that came in as a backlog: a catch-up, not steps that
    /// overran the cadence, so it does not count as coalesced.
    private var backlogPendingSamples = 0
    /// Session sample up to which a step (or a skipped backlog) has taken in the audio.
    private var steppedEnd = 0
    /// The Silero stream's state machine and its unprocessed frame tail.
    private var pauseState: PauseState = .speaking
    private var pauseEntryPending = false
    private var resumeOnsetSample: Int?
    private var voiceActivityLeftover: [Float] = []
    private var voiceActivityFrameStart = 0
    private var pauseSilentFrames = 0
    private var pauseSpeechFrames = 0
    private var pauseSpeechRunStart = 0
    /// Session sample where the current segment started (take start, or the last pause)
    /// and where the pause it ended at began.
    private var segmentStartSample = 0
    /// The finished segment a paused step still has to batch-decode: captured at pause
    /// entry, because a resume later in the same drain moves `segmentStartSample` first.
    private var pendingPassRange: Range<Int>?
    /// Finished pause segments' text in display order, and the committed agreement units
    /// whose display they replaced: agreement text from that unit on is still being spoken.
    private var revisions: [String] = []
    private var revisionBaseUnitCount = 0
    private var pausePassCount = 0
    private var pausePassFailures = 0
    private var pausePassDurationsMs: [Double] = []
    /// The last commit-eligible decode, for committing its agreed tail at a pause.
    private var lastDecode: LastDecode?
    private var voiceActivityFrames = 0
    private var voiceActivityMs = 0.0
    /// Audio position where the committed text ends, from the timing heads.
    private var boundary = 0
    /// Middle of the last committed word in seconds: a unit a later window starts before it is context.
    private var committedMiddle = 0.0
    /// Committed words with their session-clock times, when a word timer is attached.
    public private(set) var committedWords: [CohereTimedWord] = []
    /// Comparable characters of committed text, and how many lie before the end of the last timed word.
    private var committedPosition = 0
    private var timedPosition = 0
    private var windowStart = 0
    private var agreement: CohereTextAgreement
    private var hasSpeech = false
    private var speechLog: [SpeechEntry] = []
    /// Samples the speech gate passed, over the whole session.
    private var speechSampleCount = 0
    /// The slice the gate is filling: where it starts, how much it holds, its sum of squares.
    private var gateSliceStart = 0
    private var gateSliceFill = 0
    private var gateSliceEnergy: Float = 0
    /// Session samples the gate never counts as speech: the ready haptic's 250 ms.
    private var gateMuted = 0 ..< 0
    static let readyHapticSamples = CohereAudioFrontEnd.sampleRate / 4
    private var lastStepResult: CohereLiveStepResult
    /// Whether the last decode had enough speech to commit.
    private var lastStepCommitted = false
    private var finalizedText: String?
    private var stepIndex = 0
    /// Number of full GPU decode steps executed (excludes skipped silent steps).
    public private(set) var decodeCount = 0
    /// Number of cadence steps absorbed via coalescing when a step overran.
    public private(set) var stepsCoalesced = 0
    /// Number of decode steps the whole-window CTC blank veto suppressed.
    public private(set) var vetoedSteps = 0
    private var decodeStepLatenciesMs: [Double] = []
    private var firstCommittedAudioSeconds: Double?
    private var firstCommittedWallMs: Double?
    private var sessionStartTime = ContinuousClock.now

    nonisolated public var unownedExecutor: UnownedSerialExecutor {
        executorQueue.asUnownedSerialExecutor()
    }

    /// - Parameter suppressedScripts: Scripts of languages the take cannot be in, from the
    ///   CJK-capable candidates the final pass uses (`CohereSuppressedScripts(allowing:)`).
    ///   Live steps and pause passes never write them.
    /// - Parameter pauseAudio: The take's audio, for a batch pass over each finished
    ///   pause segment; nil runs no pause passes.
    public init(
        engine: any CohereLiveEngine,
        config: CohereLiveConfig = CohereLiveConfig(),
        language: String?,
        mode: String = "clean",
        suppressedScripts: CohereSuppressedScripts = [],
        wordTimer: (any CohereLiveWordTiming)? = nil,
        externalStepVeto: (any CohereLiveStepVeto)? = nil,
        voiceActivity: (any CohereLiveVoiceActivity)? = nil,
        pauseAudio: CoherePauseAudio? = nil
    ) {
        self.engine = engine
        // The session's own stream: a fresh one for each session.
        self.voiceActivity = voiceActivity
        self.executorQueue = engine.liveExecutorQueue
            ?? DispatchSerialQueue(label: "dev.chenda.CohereKit.cohere-live", qos: .userInitiated)
        self.wordTimer = wordTimer
        self.externalStepVeto = externalStepVeto
        self.pauseAudio = pauseAudio
        self.config = config
        self.language = language
        self.mode = mode
        self.suppressedScripts = suppressedScripts

        let sampleRate = Double(CohereAudioFrontEnd.sampleRate)
        self.stepSamples = max(1, Int((config.stepSec * sampleRate).rounded()))
        self.windowSamples = max(1, Int((config.windowSec * sampleRate).rounded()))
        self.contextSamples = max(0, Int((config.contextSec * sampleRate).rounded()))
        self.minimumCommitSpeechSamples = max(0, Int((config.minimumCommitSpeechSec * sampleRate).rounded()))
        self.minimumOpeningSpeechRun = 2 * stepSamples
        self.preRollSamples = max(0, Int((config.pauseDetection.preRollSec * sampleRate).rounded()))
        self.maxNewTokens = max(32, Int(config.windowSec * 32))

        // Explicit Chinese/Japanese sessions use character mode; auto (nil) and all other
        // sessions use word mode (Han, kana and Hangul characters are still single units).
        self.agreement = CohereTextAgreement(
            holdback: config.holdback,
            characterMode: CohereTextAgreement.charactersForLanguage(language) == true
        )
        self.lastStepResult = CohereLiveStepResult(
            stepIndex: 0,
            audioEndSample: 0,
            windowStartSample: 0,
            windowEndSample: 0,
            boundarySample: 0,
            didDecode: false,
            hypothesis: "",
            committedText: "",
            activeText: "",
            fullText: "",
            settledText: ""
        )
    }

    /// Marks the recording start clock used for `firstCommittedWallMs` (ignored if already committed).
    /// `readySample` is the session sample where capture went ready: the app plays its ready
    /// haptic then, and on the built-in mic that buzz clears the gate, so the gate does not count
    /// the slices it lands in as speech. The audio stays and decodes once real speech opens the gate.
    public func markRecordingStarted(at instant: ContinuousClock.Instant = .now, readySample: Int? = nil) {
        if firstCommittedWallMs == nil {
            sessionStartTime = instant
        }
        if let readySample {
            gateMuted = readySample ..< readySample + Self.readyHapticSamples
        }
    }

    /// Enqueues 16 kHz mono Float32 samples from any thread (including the real-time audio tap)
    /// without hopping onto the actor or blocking the caller.
    nonisolated public func enqueueAudio(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        inbox.withLock { $0.append(samples) }
    }

    /// Takes in audio recorded before this session existed (the mic ran while the model
    /// loaded), ahead of anything enqueued since. The next step decodes it in one go.
    /// Call before the first step.
    public func ingestBacklog(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        ingestChunk(samples)
        backlogPendingSamples += samples.count
    }

    /// Drains the thread-safe inbox and reports whether a step's worth of audio (160 ms) has
    /// accumulated, or a pause pass is ready to run over the segment just finished.
    public func hasEnoughPendingForStep() -> Bool {
        drainInbox()
        return pausePassReady || (pendingSamples >= stepSamples && pendingSamples >= 1_600)
    }

    /// A finished segment waiting for its batch pass, with audio to decode.
    private var pausePassReady: Bool {
        pauseAudio != nil && pendingPassRange != nil
    }

    /// Takes in the queued audio without stepping and without counting it as coalesced
    /// steps: audio that arrived while live decoding was paused (the app inactive). The
    /// window keeps its last `windowSec`, so the next step decodes the newest audio.
    public func skipBacklog() {
        drainInbox()
        pendingSamples = 0
        backlogPendingSamples = 0
        let end = audioEnd
        steppedEnd = end
        // Audio skipped without a step cannot be a mid-take pause: the next step decodes
        // the newest window as it would after one.
        pauseState = .speaking
        pauseEntryPending = false
        pendingPassRange = nil
        resumeOnsetSample = nil
        lastDecode = nil
        pauseSilentFrames = 0
        pauseSpeechFrames = 0
        if end - windowStart > windowSamples {
            windowStart = end - windowSamples
        }
        speechLog.removeAll { $0.end <= windowStart }
        dropAudioBeforeWindow()
    }

    /// Drains all currently queued audio and runs at most one decode step if a step's worth
    /// of audio (160 ms) has accumulated.
    ///
    /// When a previous step overran the cadence and multiple steps' worth of audio piled up,
    /// all pending audio is decoded in a single coalesced step.
    public func stepIfReady() async throws -> CohereLiveStepResult? {
        drainInbox()
        guard pausePassReady || (pendingSamples >= stepSamples && pendingSamples >= 1_600) else {
            return nil
        }
        let coalesced = max(0, ((pendingSamples - backlogPendingSamples) / stepSamples) - 1)
        stepsCoalesced += coalesced
        // Keep the part of a step this one did not use, so 100 ms or 128 ms tap buffers
        // still step every 160 ms on average.
        pendingSamples %= stepSamples
        backlogPendingSamples = 0
        steppedEnd = audioEnd
        guard hasSpeech else {
            stepIndex += 1
            windowStart = max(windowStart, audioEnd - windowSamples)
            speechLog.removeAll { $0.end <= windowStart }
            dropAudioBeforeWindow()
            let silentResult = CohereLiveStepResult(
                stepIndex: stepIndex,
                audioEndSample: audioEnd,
                windowStartSample: windowStart,
                windowEndSample: audioEnd,
                boundarySample: boundary,
                didDecode: false,
                hypothesis: "",
                committedText: shownCommittedText,
                activeText: shownActiveText,
                fullText: shownFullText,
                settledText: settledShownText,
                stepWallSeconds: 0,
                coalescedSteps: coalesced,
                decodedTokenCount: 0
            )
            lastStepResult = silentResult
            return silentResult
        }
        let result = try await decodeStep(coalescedSteps: coalesced)
        lastStepResult = result
        return result
    }

    /// Appends one chunk of 16 kHz mono Float32 PCM and runs a step if the cadence threshold
    /// is met (mirrors Yuwp's `CohereStreamingSession.processChunk`).
    public func processChunk(_ audioChunk: [Float]) async throws -> CohereLiveStepResult {
        ingestChunk(audioChunk)
        if let updated = try await stepIfReady() {
            return updated
        }
        return lastStepResult
    }

    /// Ends the live text on stop the way Yuwp's live session does without a batch pass:
    /// decodes the audio no step has seen yet (so the tail is not dropped) and settles
    /// committed + active text as the session's text.
    public func finishOnStop() async throws -> CohereLiveStopResult {
        drainInbox()
        // The take ends inside a slice: the gate judges what it holds.
        judgeGateSlice()
        // A step decodes up to the newest audio, so the samples it left pending were seen.
        let unseen = audioEnd > steppedEnd
        pendingSamples = 0
        backlogPendingSamples = 0
        steppedEnd = audioEnd
        if pauseState == .paused {
            // No catch-up decode over a pause: commit only what agreement already settled.
            _ = settlePauseEntry()
        } else if unseen, hasSpeech {
            lastStepResult = try await decodeStep(coalescedSteps: 0)
        }
        let text = settledText()
        finalizedText = text
        return CohereLiveStopResult(text: text, metrics: metricsSnapshot())
    }

    public func committedSegmentText() -> String {
        finalizedText ?? shownCommittedText
    }

    /// The tentative tail shown after the committed text, until stop.
    public func activeSegmentText() -> String {
        finalizedText == nil ? shownActiveText : ""
    }

    /// The text shown: committed plus the shown tail, or the settled text after stop.
    public func finalText() -> String {
        finalizedText ?? shownFullText
    }

    /// What stop settles: what agreement holds; a tail kept only on screen does not carry over.
    private func settledText() -> String {
        settledShownText
    }

    // MARK: - Display with pause-pass revisions

    /// Agreement's committed text as the composer shows it: revised finished segments,
    /// then the committed part of the segment still being spoken.
    private var shownCommittedText: String {
        display(agreement.committedText(fromUnit: revisionBaseUnitCount))
    }

    /// Agreement's shown text as the composer shows it.
    private var shownFullText: String {
        display(agreement.shownText(fromUnit: revisionBaseUnitCount))
    }

    /// What stop settles, with the same finished-segment substitutions.
    private var settledShownText: String {
        display(agreement.settledText(fromUnit: revisionBaseUnitCount))
    }

    /// The tentative tail after the committed text. A pass clears the tail it replaced, so
    /// this is the segment still being spoken, exactly as agreement holds it.
    private var shownActiveText: String { agreement.shownTail }

    /// Puts the revised finished segments before `suffix`, the agreement text after them.
    /// One mapping serves committed, shown and settled text, so the displayed committed
    /// text is always a prefix of the displayed full text.
    private func display(_ suffix: String) -> String {
        guard !revisions.isEmpty else { return suffix }
        var parts = revisions
        if !suffix.isEmpty { parts.append(suffix) }
        return Self.joinDisplay(parts)
    }

    /// Joins displayed pieces with the space the agreement's own text would write: none
    /// between two Han, kana or Hangul characters, one otherwise.
    static func joinDisplay(_ parts: [String]) -> String {
        var text = ""
        for part in parts where !part.isEmpty {
            if !text.isEmpty, !CohereTextAgreement.joinsWithoutSpace(text, part) {
                text.append(" ")
            }
            text.append(part)
        }
        return text
    }

    /// Decodes the segment the pause finished, as captured at its entry, and substitutes
    /// the text on screen. A failed or empty pass keeps that segment's live text as its own
    /// finished segment, so the next pass revises only the segment after it. The live
    /// agreement never sees the revised text.
    private func runPausePass() async throws -> CoherePausePassResult? {
        defer { pendingPassRange = nil }
        guard let pauseAudio, let range = pendingPassRange else {
            return nil
        }
        let start = range.lowerBound
        let end = range.upperBound
        // Everything agreement showed from the previous base on is this segment: its
        // committed units and the tentative tail. The revision replaces all of it.
        let base = agreement.committedUnitCount
        let segment = agreement.shownText(fromUnit: revisionBaseUnitCount)
        guard end > start, let samples = pauseAudio(start, end), !samples.isEmpty else {
            pausePassFailures += 1
            finishPauseSegment(segment, base: base)
            return nil
        }

        pausePassCount += 1
        let began = CFAbsoluteTimeGetCurrent()
        let text: String
        do {
            text = try await engine.transcribe(
                samples: samples,
                language: nil,
                mode: mode,
                suppressing: suppressedScripts
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            pausePassDurationsMs.append((CFAbsoluteTimeGetCurrent() - began) * 1_000)
            pausePassFailures += 1
            cohereLiveLogger.error(
                "Pause pass failed; keeping live text: \(error.localizedDescription, privacy: .public)"
            )
            finishPauseSegment(segment, base: base)
            return nil
        }
        try Task.checkCancellation()
        let durationMs = (CFAbsoluteTimeGetCurrent() - began) * 1_000
        pausePassDurationsMs.append(durationMs)
        let revised = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !revised.isEmpty else {
            pausePassFailures += 1
            finishPauseSegment(segment, base: base)
            return nil
        }

        var parts = revisions
        parts.append(revised)
        let joined = Self.joinDisplay(parts)
        let startOffset = joined.count - revised.count
        revisions.append(revised)
        revisionBaseUnitCount = base
        agreement.clearReplacedTail()

        return CoherePausePassResult(
            segmentStartSample: start,
            segmentEndSample: end,
            liveText: segment,
            revisedText: revised,
            settledText: joined,
            startOffset: startOffset,
            settledPrefixLength: joined.count,
            durationMs: durationMs
        )
    }

    /// Ends a pause segment whose batch pass could not revise it: its live text becomes its
    /// own finished segment, so a later pass starts after it instead of swallowing it.
    private func finishPauseSegment(_ segment: String, base: Int) {
        if !segment.isEmpty {
            revisions.append(segment)
        }
        revisionBaseUnitCount = base
        agreement.clearReplacedTail()
    }

    public func metricsSnapshot() -> CohereLiveMetrics {
        CohereLiveMetrics(
            decodeStepLatenciesMs: decodeStepLatenciesMs,
            stepP50Ms: CohereLiveMetrics.percentile(decodeStepLatenciesMs, 0.50),
            stepP95Ms: CohereLiveMetrics.percentile(decodeStepLatenciesMs, 0.95),
            stepP99Ms: CohereLiveMetrics.percentile(decodeStepLatenciesMs, 0.99),
            stepMaxMs: decodeStepLatenciesMs.max(),
            decodeCount: decodeCount,
            stepsCoalesced: stepsCoalesced,
            firstCommittedAudioSeconds: firstCommittedAudioSeconds,
            firstCommittedWallMs: firstCommittedWallMs,
            retractedWords: agreement.retractedUnits,
            speechRatio: audioEnd > 0 ? Double(speechSampleCount) / Double(audioEnd) : nil,
            vetoedSteps: vetoedSteps,
            voiceActivityFrames: voiceActivityFrames,
            voiceActivityMs: voiceActivityMs,
            stepCount: stepIndex,
            pausePassCount: pausePassCount,
            pausePassFailures: pausePassFailures,
            pausePassDurationsMs: pausePassDurationsMs,
            pausePassP50Ms: CohereLiveMetrics.percentile(pausePassDurationsMs, 0.50),
            pausePassP95Ms: CohereLiveMetrics.percentile(pausePassDurationsMs, 0.95),
            pausePassMaxMs: pausePassDurationsMs.max()
        )
    }

    // MARK: - Audio & Speech Gate

    /// Session sample just past the newest audio.
    private var audioEnd: Int { audioStart + audio.count }

    /// Samples this session holds in memory: the window and what arrived since.
    var heldAudioSampleCount: Int { audio.count }

    /// Drops held audio before the window once it adds up to a window's worth, so the
    /// copy cost stays amortized and memory stays near two windows.
    private func dropAudioBeforeWindow() {
        let unused = windowStart - audioStart
        guard unused >= windowSamples else { return }
        audio.removeFirst(unused)
        audioStart = windowStart
    }

    private func drainInbox() {
        let queued = inbox.withLock { storage -> [[Float]] in
            guard !storage.isEmpty else { return [] }
            let taken = storage
            storage.removeAll(keepingCapacity: true)
            return taken
        }
        for chunk in queued {
            ingestChunk(chunk)
        }
    }

    private func ingestChunk(_ audioChunk: [Float]) {
        guard !audioChunk.isEmpty else { return }
        audio.append(contentsOf: audioChunk)
        pendingSamples += audioChunk.count

        // The gate judges fixed step-sized slices of the session, whatever size the tap or a
        // catch-up backlog delivers audio in, so "two steps of speech" means the same 320 ms
        // on every device and in the bench, and a backlog mixing speech and silence still
        // finds the speech slice.
        var offset = 0
        while offset < audioChunk.count {
            let take = min(stepSamples - gateSliceFill, audioChunk.count - offset)
            for sample in audioChunk[offset ..< offset + take] {
                gateSliceEnergy += sample * sample
            }
            gateSliceFill += take
            offset += take
            if gateSliceFill == stepSamples {
                judgeGateSlice()
            }
        }

        scoreVoiceActivity(audioChunk)
    }

    /// Feeds the voice-activity stream every complete 36 ms frame, in session order.
    private func scoreVoiceActivity(_ audioChunk: [Float]) {
        guard voiceActivity != nil else { return }
        voiceActivityLeftover.append(contentsOf: audioChunk)
        var offset = 0
        while voiceActivityLeftover.count - offset >= CohereSileroVAD.frameSamples {
            let frame = Array(voiceActivityLeftover[offset ..< offset + CohereSileroVAD.frameSamples])
            scoreVoiceActivityFrame(frame, at: voiceActivityFrameStart)
            voiceActivityFrameStart += CohereSileroVAD.frameSamples
            offset += CohereSileroVAD.frameSamples
        }
        if offset > 0 {
            voiceActivityLeftover.removeFirst(offset)
        }
    }

    /// Advances the speaking/paused hysteresis with one frame's speech probability.
    private func scoreVoiceActivityFrame(_ frame: [Float], at start: Int) {
        guard let voiceActivity else { return }
        let inferenceStart = CFAbsoluteTimeGetCurrent()
        let probability: Float
        do {
            probability = try voiceActivity.probability(for: frame)
        } catch {
            // A failed score is neither speech nor silence: the frame changes nothing.
            return
        }
        voiceActivityMs += (CFAbsoluteTimeGetCurrent() - inferenceStart) * 1_000
        voiceActivityFrames += 1

        let detection = config.pauseDetection
        guard agreement.committedUnitCount > 0 else {
            pauseSilentFrames = 0
            pauseSpeechFrames = 0
            return
        }
        let muted = gateMuted.overlaps(start ..< start + CohereSileroVAD.frameSamples)
        let speech = muted ? 0 : probability
        if speech >= detection.onThreshold {
            // Speech the model hears is speech a window may decode and commit, even under the
            // RMS gate: after a pause, quiet speech at -58 dBFS resumed the take but never
            // reached the gate, so not one word of it was decoded.
            speechLog.append(SpeechEntry(
                start: start,
                end: start + CohereSileroVAD.frameSamples,
                samples: CohereSileroVAD.frameSamples,
                voice: true
            ))
        }
        switch pauseState {
        case .speaking:
            if speech < detection.offThreshold {
                pauseSilentFrames += 1
                if pauseSilentFrames >= max(1, detection.offFrames) {
                    pauseSilentFrames = 0
                    pauseSpeechFrames = 0
                    pauseState = .paused
                    pauseEntryPending = true
                    // Capture the segment now: a resume later in the same drain moves
                    // `segmentStartSample` before the pass runs. A pause entry whose pass
                    // never ran keeps its start, so one pass covers everything shown since
                    // the last revision.
                    if pauseAudio != nil {
                        let entry = start + CohereSileroVAD.frameSamples
                        pendingPassRange = (pendingPassRange?.lowerBound ?? segmentStartSample) ..< entry
                    }
                    // Start the stream again for the pause: Silero's recurrent state, carried
                    // from the speech before it through a long silence, scores the next quiet
                    // onset near 0 for seconds (replay: 2–3.5 s late at -50 dBFS), and the
                    // first words after the pause would never be decoded.
                    voiceActivity.reset()
                }
            } else {
                pauseSilentFrames = 0
            }
        case .paused:
            if speech >= detection.onThreshold {
                if pauseSpeechFrames == 0 { pauseSpeechRunStart = start }
                pauseSpeechFrames += 1
                if pauseSpeechFrames >= max(1, detection.onFrames) {
                    pauseSilentFrames = 0
                    pauseSpeechFrames = 0
                    pauseState = .speaking
                    resumeOnsetSample = pauseSpeechRunStart
                    // The next segment starts at the speech that reopens the take,
                    // not at the pause it follows: decoding a long silence with the
                    // segment would invent words over it.
                    segmentStartSample = max(0, pauseSpeechRunStart - preRollSamples)
                }
            } else {
                pauseSpeechFrames = 0
            }
        }
    }

    /// Passes the slice the gate has filled (a whole step, or what stop has of one) as speech
    /// when its RMS clears the threshold, and starts the next.
    private func judgeGateSlice() {
        guard gateSliceFill > 0 else { return }
        if !gateMuted.overlaps(gateSliceStart ..< gateSliceStart + gateSliceFill),
           (gateSliceEnergy / Float(gateSliceFill)).squareRoot() >= config.speechRMSThreshold {
            addSpeech(from: gateSliceStart, to: gateSliceStart + gateSliceFill, samples: gateSliceFill)
        }
        gateSliceStart += gateSliceFill
        gateSliceFill = 0
        gateSliceEnergy = 0
    }

    private func addSpeech(from start: Int, to end: Int, samples: Int) {
        guard end > start, samples > 0 else { return }
        speechLog.append(SpeechEntry(start: start, end: end, samples: min(samples, end - start)))
        speechSampleCount += min(samples, end - start)
        hasSpeech = true
    }

    /// Whether `range` holds `minimumOpeningSpeechRun` samples of contiguous gate-passing audio.
    private func hasOpeningSpeechRun(in range: Range<Int>) -> Bool {
        var run = 0
        var runEnd = Int.min
        for entry in speechLog where !entry.voice {
            let start = max(entry.start, range.lowerBound)
            let end = min(entry.end, range.upperBound)
            guard end > start else { continue }
            run = start == runEnd ? run + end - start : end - start
            runEnd = end
            if run >= minimumOpeningSpeechRun { return true }
        }
        return false
    }

    /// Speech samples inside `range`, prorating chunks that straddle the edges: the larger of
    /// what the RMS gate passed and what the voice-activity model heard, so audio both
    /// accept counts once.
    private func speech(in range: Range<Int>) -> Int {
        var gate = 0
        var voice = 0
        for entry in speechLog {
            let overlap = min(entry.end, range.upperBound) - max(entry.start, range.lowerBound)
            guard overlap > 0 else { continue }
            let samples = Int(Double(entry.samples) * Double(overlap) / Double(entry.end - entry.start))
            if entry.voice {
                voice += samples
            } else {
                gate += samples
            }
        }
        return max(gate, voice)
    }

    static func rms<S: Collection>(_ audio: S) -> Float where S.Element == Float {
        guard !audio.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in audio { sum += sample * sample }
        return (sum / Float(audio.count)).squareRoot()
    }

    // MARK: - Windowed Decode Step

    private func decodeStep(coalescedSteps: Int) async throws -> CohereLiveStepResult {
        try Task.checkCancellation()
        let stepStart = CFAbsoluteTimeGetCurrent()
        stepIndex += 1
        let currentIndex = stepIndex
        let end = audioEnd

        if end - windowStart > windowSamples {
            windowStart = end - windowSamples
        }

        if pauseState == .paused {
            let pauseTimedWords = pauseEntryPending ? settlePauseEntry() : []
            let pausePass = try await runPausePass()
            // Keep a pre-roll of the audio before the pause as it slides forward: the
            // resume window can then start before the first word without re-decoding
            // anything already committed.
            windowStart = max(boundary, max(audioStart, end - preRollSamples))
            if end - windowStart > windowSamples {
                windowStart = end - windowSamples
            }
            speechLog.removeAll { $0.end <= windowStart }
            // Keep what a 2 s resume window can still hold: the committed words before
            // the pause and the pre-roll. Dropping to `windowStart` here would throw the
            // context away, and the first decode after the pause could not anchor.
            let retainStart = max(audioStart, boundary - contextSamples, end - windowSamples)
            if retainStart - audioStart >= windowSamples {
                audio.removeFirst(retainStart - audioStart)
                audioStart = retainStart
            }
            return CohereLiveStepResult(
                stepIndex: currentIndex,
                audioEndSample: end,
                windowStartSample: windowStart,
                windowEndSample: end,
                boundarySample: boundary,
                didDecode: false,
                hypothesis: "",
                committedText: shownCommittedText,
                activeText: shownActiveText,
                fullText: shownFullText,
                settledText: settledShownText,
                timedWords: pauseTimedWords,
                stepWallSeconds: CFAbsoluteTimeGetCurrent() - stepStart,
                coalescedSteps: coalescedSteps,
                decodedTokenCount: 0,
                pausePass: pausePass
            )
        }

        var pauseTimedWords: [CohereTimedWord] = []
        if pauseEntryPending {
            // Speech resumed before a paused step ran: settle the tail, then decode from
            // the resume onset like any other step. The pass holds the engine, so resume
            // audio waits in the inbox rather than being dropped.
            pauseTimedWords = settlePauseEntry()
        }
        // The pass decodes the range captured at pause entry, which the resume above does
        // not move: it is the segment that finished, not the one now starting.
        let pausePass = try await runPausePass()
        if let onset = resumeOnsetSample {
            resumeOnsetSample = nil
            // The first decode after a pause needs the committed words before it to
            // anchor on, and the pre-roll before the onset to keep its first consonant.
            // Start at whichever is earlier; the window cap trims a long pause. Without
            // a timed boundary there is nothing to anchor on, so keep just the pre-roll.
            if boundary > 0 {
                windowStart = max(audioStart, min(boundary - contextSamples, onset - preRollSamples))
            } else {
                windowStart = max(audioStart, onset - preRollSamples)
            }
            if end - windowStart > windowSamples {
                windowStart = end - windowSamples
            }
        }

        let heardSpeech = agreement.committedUnitCount > 0
            ? speech(in: windowStart ..< end) > 0
            : hasOpeningSpeechRun(in: windowStart ..< end)
        guard heardSpeech else {
            if !lastStepCommitted, !agreement.lastPreviewAnchored {
                agreement.discardActiveTail()
            }
            if end - windowStart >= windowSamples {
                windowStart = max(windowStart, end - max(contextSamples, stepSamples))
            }
            speechLog.removeAll { $0.end <= windowStart }
            dropAudioBeforeWindow()
            let elapsed = CFAbsoluteTimeGetCurrent() - stepStart
            return CohereLiveStepResult(
                stepIndex: currentIndex,
                audioEndSample: end,
                windowStartSample: windowStart,
                windowEndSample: end,
                boundarySample: boundary,
                didDecode: false,
                hypothesis: "",
                committedText: shownCommittedText,
                activeText: shownActiveText,
                fullText: shownFullText,
                settledText: settledShownText,
                stepWallSeconds: elapsed,
                coalescedSteps: coalescedSteps,
                decodedTokenCount: 0,
                pausePass: pausePass
            )
        }

        decodeCount += 1
        let atCap = end - windowStart >= windowSamples
        let decodedStart = windowStart
        let windowAudio = Array(audio[(windowStart - audioStart) ..< (end - audioStart)])

        let decoded = try await engine.decodeWindow(
            samples: windowAudio,
            language: language,
            mode: mode,
            maxNewTokens: maxNewTokens,
            stopOnRepetition: true,
            captureActivations: wordTimer != nil,
            scoring: config.collectStepEvidence,
            suppressing: suppressedScripts
        )
        try Task.checkCancellation()
        let hypothesis = decoded.text
        let collectCTCBlank = config.collectStepEvidence || config.stepCTCBlankVeto != nil
        let ctcBlank = collectCTCBlank
            ? wordTimer?.ctcBlankShare(
                text: hypothesis,
                language: CohereTokenizer.promptLanguage(language),
                window: decoded.activations
            )
            : nil
        let blankFraction = config.collectStepEvidence
            ? wordTimer?.blankFraction(window: decoded.activations, lastSeconds: 0.5)
            : nil
        let stepCTCVeto = config.stepCTCBlankVeto.map { threshold in
            (ctcBlank?.meanPosterior ?? 0) >= threshold
        } ?? false
        let externalVeto = externalStepVeto?.vetoes(
            windowStartSample: decodedStart,
            windowEndSample: end
        ) ?? false
        let vetoed = stepCTCVeto || externalVeto

        if vetoed {
            vetoedSteps += 1
            // The step cannot commit: committed text and the committed boundary stay where
            // the last accepted step left them. Its tail is dropped like a silent window's,
            // so a later decode cannot commit words across the vetoed run. A later decode
            // still sees the vetoed audio as context, so a word at its end can be recovered.
            agreement.discardActiveTail()
            lastDecode = nil
            let nextWindowStart = max(0, min(boundary - contextSamples, end - contextSamples))
            if nextWindowStart > windowStart {
                windowStart = nextWindowStart
            }
            if end - windowStart >= windowSamples {
                windowStart = max(windowStart, end - max(contextSamples, stepSamples))
            }
            speechLog.removeAll { $0.end <= windowStart }
            dropAudioBeforeWindow()
            let wallSeconds = CFAbsoluteTimeGetCurrent() - stepStart
            decodeStepLatenciesMs.append(wallSeconds * 1_000.0)
            return CohereLiveStepResult(
                stepIndex: currentIndex,
                audioEndSample: end,
                windowStartSample: decodedStart,
                windowEndSample: end,
                boundarySample: boundary,
                didDecode: true,
                hypothesis: hypothesis,
                committedText: shownCommittedText,
                activeText: shownActiveText,
                fullText: shownFullText,
                settledText: settledShownText,
                timings: decoded.timings,
                stepWallSeconds: wallSeconds,
                coalescedSteps: coalescedSteps,
                decodedTokenCount: decoded.tokens.count,
                tokenLogProbs: decoded.tokenLogProbs,
                blankFraction: blankFraction,
                ctcBlankFraction: ctcBlank?.fraction,
                ctcBlankMean: ctcBlank?.meanPosterior,
                vetoed: true,
                pausePass: pausePass
            )
        }

        let enoughSpeech = speech(in: windowStart ..< end) >= minimumCommitSpeechSamples

        let units = CohereTextAgreement.units(hypothesis, characterMode: agreement.characterMode)
        let unitStarts = Self.positions(units.map(Self.comparableCount))

        var timed: TimedSplit?
        var timingRan = false
        var stepTimedWords: [CohereTimedWord] = []
        let sampleRate = Double(CohereAudioFrontEnd.sampleRate)

        func timeHypothesis() -> TimedSplit? {
            guard !timingRan else { return timed }
            timingRan = true
            let result = computeTimedSplit(
                hypothesis: hypothesis,
                activations: decoded.activations,
                windowStart: decodedStart,
                unitStarts: unitStarts
            )
            stepTimedWords = result.words
            timed = result.split
            return timed
        }

        var spokenBefore = 0
        var releasingHeld = false
        if atCap, enoughSpeech, !units.isEmpty, let split = timeHypothesis() {
            let times = Self.unitTimes(unitStarts: unitStarts, split: split)
            spokenBefore = Self.spokenBefore(times, committedMiddle: committedMiddle)
            let rebaseStart = Double(end - max(contextSamples, stepSamples)) / sampleRate
            let held = times.suffix(min(config.holdback, units.count)).first { $0 != nil }
            releasingHeld = held.flatMap { $0.map { $0.start < rebaseStart } } ?? false
        }

        let before = agreement.committedUnitCount
        agreement.apply(
            hypothesis,
            forced: atCap,
            commits: enoughSpeech,
            spokenBefore: spokenBefore,
            releasingHeld: releasingHeld
        )
        lastStepCommitted = enoughSpeech
        let added = agreement.committedUnitCount - before

        if added > 0 {
            let committed = agreement.lastOverlap ..< (agreement.lastOverlap + added)
            recordCommittedUnits(
                committed,
                unitStarts: unitStarts,
                audioEnd: end,
                timeHypothesis: timeHypothesis
            )
        }
        if enoughSpeech, agreement.hasAgreedUncommitted {
            // A committing decode always sets agreement's held tail from this hypothesis
            // (anchored, forced, or a held tail read again), so it is the snapshot a pause
            // commits from.
            lastDecode = LastDecode(
                hypothesis: hypothesis,
                unitStarts: unitStarts,
                uncommittedStartUnit: agreement.lastOverlap + added,
                windowStart: decodedStart,
                audioEnd: end,
                activations: timingRan ? nil : decoded.activations,
                timed: timed,
                timingRan: timingRan
            )
        } else {
            lastDecode = nil
        }

        let nextWindowStart = max(0, min(boundary - contextSamples, end - contextSamples))
        if nextWindowStart > windowStart {
            windowStart = nextWindowStart
        }
        if end - windowStart >= windowSamples {
            windowStart = max(windowStart, end - max(contextSamples, stepSamples))
        }
        speechLog.removeAll { $0.end <= windowStart }
        dropAudioBeforeWindow()

        let wallSeconds = CFAbsoluteTimeGetCurrent() - stepStart
        decodeStepLatenciesMs.append(wallSeconds * 1_000.0)

        return CohereLiveStepResult(
            stepIndex: currentIndex,
            audioEndSample: end,
            windowStartSample: decodedStart,
            windowEndSample: end,
            boundarySample: boundary,
            didDecode: true,
            hypothesis: hypothesis,
            committedText: shownCommittedText,
            activeText: shownActiveText,
            fullText: shownFullText,
            settledText: settledShownText,
            timedWords: pauseTimedWords + stepTimedWords,
            timings: decoded.timings,
            stepWallSeconds: wallSeconds,
            coalescedSteps: coalescedSteps,
            decodedTokenCount: decoded.tokens.count,
            tokenLogProbs: decoded.tokenLogProbs,
            blankFraction: blankFraction,
            ctcBlankFraction: ctcBlank?.fraction,
            ctcBlankMean: ctcBlank?.meanPosterior,
            vetoed: false,
            pausePass: pausePass
        )
    }

    /// Commits the agreed held-back tail when a pause starts, with the timing the last
    /// decode already computed (or can still compute from its activations), then drops
    /// whatever agreement had not settled. No decode runs over the pause.
    /// Returns the newly committed words so the step can carry their timing.
    private func settlePauseEntry() -> [CohereTimedWord] {
        pauseEntryPending = false
        guard agreement.committedUnitCount > 0 else {
            lastDecode = nil
            return []
        }
        let before = agreement.committedUnitCount
        agreement.commitAgreedTail(droppingRemainder: true)
        let added = agreement.committedUnitCount - before
        var timedWords: [CohereTimedWord] = []
        if added > 0, let decode = lastDecode {
            let committed = decode.uncommittedStartUnit ..< (decode.uncommittedStartUnit + added)
            timedWords = recordCommittedUnits(
                committed,
                unitStarts: decode.unitStarts,
                audioEnd: decode.audioEnd
            ) {
                if decode.timingRan {
                    return decode.timed
                }
                return computeTimedSplit(
                    hypothesis: decode.hypothesis,
                    activations: decode.activations,
                    windowStart: decode.windowStart,
                    unitStarts: decode.unitStarts
                ).split
            }
        }
        lastDecode = nil
        return timedWords
    }

    private func computeTimedSplit(
        hypothesis: String,
        activations: CohereWindowActivations?,
        windowStart: Int,
        unitStarts: [Int]
    ) -> (split: TimedSplit?, words: [CohereTimedWord]) {
        guard let window = activations, let timer = wordTimer else { return (nil, []) }
        let sampleRate = Double(CohereAudioFrontEnd.sampleRate)
        let windowOffsetSec = Double(windowStart) / sampleRate
        let (targets, ends) = timer.targets(
            hypothesis,
            language: CohereTokenizer.promptLanguage(language),
            endingAt: Self.comparableCount
        )
        let rawTiming = timer.time(targets, window: window)
        let shiftedWords = rawTiming.words.map {
            CohereTimedWord(text: $0.text, start: $0.start + windowOffsetSec, end: $0.end + windowOffsetSec)
        }
        let split = TimedSplit(
            targets: targets,
            ends: ends,
            words: shiftedWords,
            total: unitStarts[unitStarts.count - 1]
        )
        return (split, shiftedWords)
    }

    @discardableResult
    private func recordCommittedUnits(
        _ committed: Range<Int>,
        unitStarts: [Int],
        audioEnd: Int,
        timeHypothesis: () -> TimedSplit?
    ) -> [CohereTimedWord] {
        let sampleRate = Double(CohereAudioFrontEnd.sampleRate)
        var words: [CohereTimedWord] = []
        if firstCommittedAudioSeconds == nil, !agreement.committedText.isEmpty {
            firstCommittedAudioSeconds = Double(audioEnd) / sampleRate
            let elapsed = ContinuousClock.now - sessionStartTime
            firstCommittedWallMs = Double(elapsed.components.seconds) * 1_000.0
                + Double(elapsed.components.attoseconds) / 1e15
        }
        let newStart = unitStarts[committed.lowerBound]
        let shift = committedPosition - newStart
        if let split = timeHypothesis() {
            let placed = Self.placeCommit(
                unitStarts: unitStarts,
                committed: committed,
                split: split,
                timedFrom: timedPosition - shift
            )
            if let last = placed.last {
                let sample = Int((last.end * sampleRate).rounded())
                boundary = max(boundary, min(audioEnd, sample))
                committedMiddle = (last.start + last.end) / 2
            }
            words = placed.words
            committedWords += placed.words
            timedPosition = placed.timedThrough + shift
        }
        committedPosition += unitStarts[committed.upperBound] - newStart
        return words
    }

    // MARK: - Committed Words in the Window (ported verbatim from Yuwp)

    struct TimedSplit {
        let words: [CohereTimedWord]
        let spans: [Range<Int>]

        init?(targets: CohereWordTargets, ends: [Int], words: [CohereTimedWord], total: Int) {
            guard (ends.last ?? 0) == total, ends.count == targets.count else { return nil }
            let spans = targets.indices.filter { !targets[$0].labels.isEmpty }
                .map { ($0 == 0 ? 0 : ends[$0 - 1]) ..< ends[$0] }
            guard spans.count == words.count else { return nil }
            self.words = words
            self.spans = spans
        }

        func time(at position: Int, in span: Range<Int>, of word: CohereTimedWord) -> Double {
            guard !span.isEmpty else { return word.start }
            return word.start + (word.end - word.start) * Double(position - span.lowerBound) / Double(span.count)
        }
    }

    struct PlacedCommit {
        let last: (start: Double, end: Double)?
        let words: [CohereTimedWord]
        let timedThrough: Int
    }

    static func placeCommit(
        unitStarts: [Int],
        committed: Range<Int>,
        split: TimedSplit,
        timedFrom: Int
    ) -> PlacedCommit {
        let committedEnd = unitStarts[committed.upperBound]
        var last: (start: Double, end: Double)?
        var words: [CohereTimedWord] = []
        var timedThrough = timedFrom
        for (span, word) in zip(split.spans, split.words) {
            guard span.upperBound <= committedEnd else {
                if span.lowerBound < committedEnd {
                    last = (
                        split.time(at: committedEnd - 1, in: span, of: word),
                        split.time(at: committedEnd, in: span, of: word)
                    )
                }
                break
            }
            last = (word.start, word.end)
            if span.lowerBound >= timedFrom {
                words.append(word)
                timedThrough = span.upperBound
            }
        }
        return PlacedCommit(last: last, words: words, timedThrough: timedThrough)
    }

    static func spokenBefore(
        _ times: [(start: Double, end: Double)?],
        committedMiddle: Double
    ) -> Int {
        times.prefix { $0.map { $0.start < committedMiddle } ?? false }.count
    }

    static func unitTimes(
        unitStarts: [Int],
        split: TimedSplit
    ) -> [(start: Double, end: Double)?] {
        var times: [(start: Double, end: Double)?] = []
        times.reserveCapacity(max(0, unitStarts.count - 1))
        var word = 0
        for unit in 0 ..< max(0, unitStarts.count - 1) {
            let start = unitStarts[unit]
            let end = unitStarts[unit + 1]
            while word < split.spans.count, split.spans[word].upperBound <= start { word += 1 }
            guard end > start, word < split.spans.count, split.spans[word].lowerBound <= start else {
                times.append(nil)
                continue
            }
            var last = word
            while last + 1 < split.spans.count, split.spans[last + 1].lowerBound < end { last += 1 }
            times.append((
                split.time(at: start, in: split.spans[word], of: split.words[word]),
                split.time(at: min(end, split.spans[last].upperBound), in: split.spans[last], of: split.words[last])
            ))
        }
        return times
    }

    static func comparableCount(_ text: String) -> Int {
        text.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars
            .reduce(0) { CharacterSet.alphanumerics.contains($1) ? $0 + 1 : $0 }
    }

    static func positions(_ counts: [Int]) -> [Int] {
        var starts = [0]
        starts.reserveCapacity(counts.count + 1)
        for count in counts { starts.append(starts[starts.count - 1] + count) }
        return starts
    }
}
