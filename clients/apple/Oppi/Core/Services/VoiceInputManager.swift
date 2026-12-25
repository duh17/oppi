@preconcurrency import AVFoundation
import Foundation
import DictationCore
import OSLog
import DictationAudio

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "VoiceInput")

/// Hardware playback gate used by dictation startup.
///
/// This intentionally excludes presentation-only coordinators. Voice input needs
/// the concrete playback owner so it can block late voice-card autoplay and
/// streaming chunks for the whole capture window.
@MainActor
protocol VoicePlaybackCaptureCoordinating: AnyObject {
    /// Item ownership can outlive audible playback (paused/loading UI).
    var hasActivePlayback: Bool { get }
    /// True only while audio is playing or waiting with nonzero playback intent.
    var isPlaybackActiveForCapture: Bool { get }
    func beginCaptureInterruption()
    func endCaptureInterruption()
}

/// Visible composer that owns the shared dictation manager.
/// Hint refresh never claims this; only explicit activation does.
struct VoiceComposerOwner: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case conversation(sessionId: String)
        case standalone
    }

    /// Nil for the local home's dictation, which has no server.
    let serverId: String?
    let kind: Kind
    let workspaceId: String?

    init(serverId: String?, kind: Kind, workspaceId: String? = nil) {
        self.serverId = serverId
        self.kind = kind
        self.workspaceId = workspaceId
    }
}

/// Identity of one capture take. `composerGeneration` is the owner at start,
/// not whoever later claims the shared manager.
struct VoiceCaptureTakeIdentity: Hashable, Sendable {
    let requestID: Int
    let composerGeneration: Int
}

/// How a running take's inserted words paint in the composer.
enum VoiceTakeDraftLook: Equatable, Sendable {
    /// Apple: the tail that can still change gets the draft tint and its box.
    case volatileSuffix
    /// Cohere: every word the take inserted reads as one draft until its final text lands.
    case wholeTakeSecondary
}

/// Why a take ended short: it failed, or the server said its text may be incomplete.
/// The take's text stays with its composer either way; this is only the notice.
struct VoiceCaptureFailure: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case stopped
        /// The take is complete, but the dictation server did not transcribe it as it should:
        /// the notice says why and leads to that server's page.
        case dictationServer
    }

    let take: VoiceCaptureTakeIdentity
    let source: String
    let message: String
    var kind = Kind.stopped
    /// The message in a few words, for a place with two short lines.
    var summary: String?

    /// The message where no button can lead to the page.
    var messageWithWay: String {
        switch kind {
        case .stopped: message
        case .dictationServer:
            message + " " + String(localized: "See Settings \u{2192} Voice & Dictation \u{2192} Dictation Server.")
        }
    }
}

/// On-device speech-to-text using `SpeechAnalyzer` (iOS 26+).
///
/// Prefers Apple's `DictationTranscriber` (keyboard-dictation models) and falls
/// back to `SpeechTranscriber` when classic dictation is unavailable. Both engines
/// stream progressive results. Phrase hints from the shared dictation dictionary
/// go to on-device `AnalysisContext` without server-send consent.
///
/// **Language detection:** By default, follows the active keyboard language
/// at mic-tap time (Chinese keyboard → Chinese model, English keyboard →
/// English model). Users can override to a specific locale in Settings.
///
/// Results are either **volatile** (immediate rough guesses that update
/// as more context arrives) or **finalized** (accurate, won't change).
/// The manager accumulates finalized text and replaces the volatile
/// portion on each update, exposing a combined `currentTranscript`.
///
/// **Key design: transcribers are never reused.** A speech transcriber
/// becomes invalid after its analyzer is finalized. We create a fresh
/// pair for each recording session. Pre-warming only checks model
/// availability and caches the audio format.
///
/// Audio engine setup is extracted to a `nonisolated` helper to avoid
/// MainActor isolation violations in the audio tap callback.
@MainActor @Observable
final class VoiceInputManager {

    // MARK: - Types

    enum State: Equatable, Sendable {
        case idle
        case preparingModel
        case recording
        case processing
        case error(String)

        /// Same window that owns the capture audio session.
        var ownsCaptureAudioSession: Bool {
            switch self {
            case .preparingModel, .recording, .processing: true
            case .idle, .error: false
            }
        }
    }

    enum TranscriptionEngine: String, Equatable, Sendable {
        case modernSpeech
        case classicDictation
        case serverDictation
        case customServer
        case cohere

        /// The take's audio leaves this device.
        var isRemote: Bool { self == .serverDictation || self == .customServer }

        var logName: String {
            switch self {
            case .modernSpeech: return "speech"
            case .classicDictation: return "dictation"
            case .serverDictation: return "server"
            case .customServer: return "dictation_server"
            case .cohere: return "cohere"
            }
        }

        var telemetryEngine: TelemetryTag.VoiceEngine {
            switch self {
            case .modernSpeech: .speech
            case .classicDictation: .dictation
            // A remote take either way; `sttProvider` (the engine's id) tells the two apart.
            case .serverDictation, .customServer: .server
            case .cohere: .cohere
            }
        }

        var engineID: DictationEngineID {
            switch self {
            case .modernSpeech: .appleModernSpeech
            case .classicDictation: .appleClassicDictation
            case .serverDictation: .oppiServer
            case .customServer: .dictationServer
            case .cohere: .cohere
            }
        }

        /// Cohere commits in ~2 s bursts, so only the still-changing tail would move the
        /// draft box's edge on every commit. Its whole inserted text paints as one calm
        /// draft until Stop's final pass; Apple keeps its volatile-tail draft box.
        var paintsWholeTakeAsDraft: Bool { self == .cohere }
    }

    typealias EngineSelection = AppPreferences.Voice.DictationEngineSelection

    enum RouteIndicator: Equatable, Sendable {
        case onDevice
        case remote
        case customServer

        var accessibilityLabel: String {
            switch self {
            case .onDevice: return "On-device"
            case .remote: return "Server"
            case .customServer: return "Dictation server"
            }
        }
    }

    // MARK: - Published State

    private(set) var state: State = .idle {
        didSet {
            guard oldValue.ownsCaptureAudioSession != state.ownsCaptureAudioSession else { return }
            // ScreenAwakeController is the only writer of the idle timer.
            screenAwakeController?.setVoiceInputActive(state.ownsCaptureAudioSession)
        }
    }
    /// The failed take's notice. It auto-dismisses like every transient notice
    /// (kept under VoiceOver because it offers Retry) and the person can
    /// dismiss it. Neither loses anything: the take's text is already in the draft.
    private(set) var captureFailure: VoiceCaptureFailure? {
        didSet {
            guard captureFailure != oldValue else { return }
            if let oldValue { captureFailureTimer.cancel(oldValue.take) }
            if let captureFailure {
                captureFailureTimer.start(
                    captureFailure.take,
                    message: captureFailure.message,
                    keepsUntilDismissed: true,
                    announcement: captureFailure.message
                )
            }
        }
    }
    var currentComposerCaptureFailure: VoiceCaptureFailure? {
        guard captureFailure?.take.composerGeneration == composerGeneration else { return nil }
        return captureFailure
    }
    /// Final-pass inline diff & post-settle notice for the most recent completed take.
    var finalPass: VoiceFinalPassState?
    var currentComposerFinalPass: VoiceFinalPassState? {
        guard finalPass?.take.composerGeneration == composerGeneration else { return nil }
        return finalPass
    }
    /// A pause pass's in-place change animation for the finished segment it revised.
    var pausePass: VoicePausePassState?
    var currentComposerPausePass: VoicePausePassState? {
        guard pausePass?.take.composerGeneration == composerGeneration else { return nil }
        return pausePass
    }
    @ObservationIgnored var finalPassTask: Task<Void, Never>?
    @ObservationIgnored var pausePassTask: Task<Void, Never>?
    @ObservationIgnored private let showsFinalPassChanges: () -> Bool
    @ObservationIgnored private var captureFailureTimer: NoticeDismissTimer<VoiceCaptureTakeIdentity>!
    /// The clock behind notice auto-dismissal and the final-pass phases, and whether motion may play.
    @ObservationIgnored let noticeEnvironment: NoticeTimerEnvironment
    /// Times the final-pass watchdog (`app.dictation_final_pass_waiting`).
    @ObservationIgnored private let finalPassWatchClock: NoticeTimerEnvironment

    #if DEBUG
    /// Publishes a failed take for the owner, as the capture pipeline would, so a
    /// harness can show the real notice without microphone hardware.
    func debugPublishCaptureFailure(owner: String, message: String, kind: VoiceCaptureFailure.Kind = .stopped) {
        captureFailure = VoiceCaptureFailure(
            take: VoiceCaptureTakeIdentity(requestID: nextStartRequestID + 1, composerGeneration: composerGeneration),
            source: owner,
            message: message,
            kind: kind
        )
    }

    /// Publishes a live recording preview with committed + active volatile tail for screenshots.
    func debugPublishLivePreview(owner: String, committedText: String, activeText: String) {
        clearFinalPass()
        activeRecordingSource = owner
        activeEngine = .serverDictation
        let fullText = [committedText, activeText].filter { !$0.isEmpty }.joined(separator: " ")
        take.applyReplacement(
            fullText: fullText, snap: false,
            explicitCommittedText: committedText, explicitActiveText: activeText
        )
        finalizedTranscript = fullText
        volatileTranscript = ""
        state = .recording
        markTranscriptPresentationChanged()
    }

    /// Publishes a stopping/finishing preview with visible text for screenshots.
    func debugPublishProcessingPreview(owner: String, text: String) {
        debugPublishLivePreview(owner: owner, committedText: text, activeText: "")
        state = .processing
        markTranscriptPresentationChanged()
    }
    #endif

    /// The person dismissed the failure notice (or its timer ran out).
    func dismissCaptureFailure() {
        captureFailure = nil
    }

    /// The failure notice is being touched: hold its auto-dismiss.
    func setCaptureFailureInteracting(_ interacting: Bool) {
        guard let take = captureFailure?.take else { return }
        captureFailureTimer.setPaused(interacting, for: take)
    }
    /// The take's caller keeps its text here when the take ends without that caller's
    /// Stop or Cancel (`startRecording(onInterrupted:)`). One call per take at most.
    @ObservationIgnored private var interruptionHandler: (@MainActor (String) -> Void)?
    /// Gets the words the take showed when it starts finishing without the caller's Stop,
    /// before its final pass runs (`startRecording(onFinishing:)`).
    @ObservationIgnored private var finishingHandler: (@MainActor (String) -> Void)?
    private struct CaptureReleaseObserver {
        let isPlaybackActive: @MainActor () -> Bool
        let restorePlaybackSession: @MainActor () -> Bool
    }
    @ObservationIgnored private var captureReleaseObservers: [UUID: CaptureReleaseObserver] = [:]
    @ObservationIgnored private(set) var composerStartupID: UUID?
    /// The app's Live Voice call (set by `OppiApp` on `shared`). While a call holds the
    /// microphone no dictation starts, from any composer or picker.
    @ObservationIgnored weak var liveVoiceCalls: LiveVoiceCallCenter?

    /// A composer attempt starts before its async preparation. Keep its identity
    /// on the shared owner so inline/expanded handoff cannot revive old cleanup.
    func beginComposerStartup() throws -> UUID {
        try validateStartAdmission()
        let id = UUID()
        composerStartupID = id
        return id
    }

    func observeCaptureRelease(
        isPlaybackActive: @escaping @MainActor () -> Bool,
        restorePlaybackSession: @escaping @MainActor () -> Bool
    ) -> UUID {
        let id = UUID()
        captureReleaseObservers[id] = CaptureReleaseObserver(
            isPlaybackActive: isPlaybackActive,
            restorePlaybackSession: restorePlaybackSession
        )
        return id
    }

    func removeCaptureReleaseObserver(_ id: UUID) {
        captureReleaseObservers[id] = nil
    }

    private(set) var finalizedTranscript = ""
    private(set) var volatileTranscript = ""
    /// Monotonic revision for composer presentation updates.
    ///
    /// Some dictation events change only certainty state (volatile → settled)
    /// while leaving the visible transcript string unchanged. The composer uses
    /// this revision to refresh styling for same-text segment commits.
    private(set) var transcriptPresentationRevision = 0
    /// What the composer keeps showing while a stopping take finishes: the live text
    /// and its volatile tail as they were at Stop. The final text and its final-pass
    /// diff replace it together, in one update, so no plain frame of final text shows
    /// between the live text and the diff.
    private var stoppingPresentation: (text: String, volatileSuffixLength: Int)?
    private(set) var voiceSpectrum: DictationLevelFrame = .zero

    /// Short language code for the active Apple on-device recording session (e.g. "EN", "中").
    /// Nil when idle or when the engine detects the spoken language (Cohere, server dictation).
    private(set) var activeLanguageLabel: String?

    /// Effective engine selected for the current voice session.
    /// Set at start of recording (including preparing) and cleared on teardown.
    private(set) var activeEngine: TranscriptionEngine?

    /// The draft look of the take that is recording or finishing, nil when none shows.
    /// Set once the take resolves its engine and kept through Stop's final pass.
    private(set) var takeDraftLook: VoiceTakeDraftLook?
    /// How many UTF-16 code units of a whole-take draft have finished and paint solid.
    /// Cohere paints the whole take until its final text, except that a pause pass advances
    /// this offset for each finished segment it revised; the rest stays draft.
    /// Advanced by a pause pass; the final pass and teardown clear it.
    var wholeTakeDraftSettledPrefixUTF16 = 0

    /// Source UI that owns the active recording session.
    /// Dictation uses one shared manager, so consumers must check this before
    /// applying transcript revisions to their own text binding.
    private(set) var activeRecordingSource: String?

    func isActiveRecordingSource(_ source: String) -> Bool {
        activeRecordingSource == source
    }

    var currentTranscript: String {
        stoppingPresentation?.text ?? liveTranscript
    }

    /// The take as it stands now, the typewriter's partial reveal included.
    private var liveTranscript: String {
        let base: String
        if typewriterAnimator.isAnimating {
            // During animation, show the partially revealed text.
            base = typewriterAnimator.displayText + volatileTranscript
        } else {
            base = finalizedTranscript + volatileTranscript
        }
        return base.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The take as the recogniser last reported it, without the typewriter reveal.
    var recognizedTranscriptText: String {
        (finalizedTranscript + volatileTranscript).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Visible volatile suffix in the current transcript preview, in UTF-16 code units.
    /// Used by the composer to tint unstable text without affecting settled text.
    var currentTranscriptVolatileSuffixLength: Int {
        if let stoppingPresentation {
            return stoppingPresentation.volatileSuffixLength
        }
        if take.isTracking {
            return take.visibleActiveSuffixLength(in: currentTranscript)
        }

        if activeEngine == .classicDictation || activeEngine == .modernSpeech {
            // Leaving recording commits the on-device draft tint, even while
            // final results are still draining into the visible transcript.
            return paintsOnDevicePauseDraft ? onDeviceDraftSuffixLength(in: currentTranscript) : 0
        }

        if typewriterAnimator.isAnimating {
            return min(currentTranscript.utf16.count, typewriterAnimator.visibleAnimatedSuffixLength)
        }

        guard !volatileTranscript.isEmpty else { return 0 }
        return Self.utf16SuffixLength(
            of: currentTranscript,
            characterCount: min(currentTranscript.count, volatileTranscript.count)
        )
    }

    /// UTF-16 code units at the end of the composer text this take inserted that still paint
    /// as its whole-take draft. 0 for Apple's volatile-tail take and when no take shows.
    var currentWholeTakeDraftSuffixLength: Int {
        guard takeDraftLook == .wholeTakeSecondary else { return 0 }
        return max(0, currentTranscript.utf16.count - wholeTakeDraftSettledPrefixUTF16)
    }

    var isRecording: Bool { state == .recording }
    var isProcessing: Bool { state == .processing }
    var isPreparing: Bool { state == .preparingModel }

    /// Route indicator for UI badges.
    /// While recording/preparing, this reflects the resolved engine.
    /// When idle, this reflects configured engine mode.
    var routeIndicator: RouteIndicator {
        if let activeEngine {
            switch activeEngine {
            case .serverDictation:
                return .remote
            case .customServer:
                return .customServer
            case .modernSpeech, .classicDictation, .cohere:
                return .onDevice
            }
        }

        switch engineSelection.mode {
        case .onDevice:
            return .onDevice
        case .remote:
            return .remote
        case .customServer:
            return dictationServer.takesDictation ? .customServer : .onDevice
        }
    }

    // MARK: - Private

    /// Shared helpers for pluggable engine routing + active session lifecycle.
    private let providerRegistry: VoiceProviderRegistry
    private let routeResolver: VoiceInputRouteResolver
    private let sessionMonitor: VoiceInputSessionMonitor
    private let systemAccess: any VoiceInputSystemAccessing
    /// The server the person set up: whether a take goes there, and what the take learned of it.
    let dictationServer: DictationServerStore
    /// This device's own names and terms, for on-device takes.
    let words: DictationWordsStore
    private let dictationClock: any DictationClock
    private weak var playbackCoordinator: (any VoicePlaybackCaptureCoordinating)?
    private weak var interruptedPlaybackCoordinator: (any VoicePlaybackCaptureCoordinating)?
    private var playbackCaptureInterruptionActive = false

    /// Drives character-by-character text reveal for server dictation updates.
    let typewriterAnimator: TypewriterAnimator

    /// Operation lock — prevents overlapping async operations.
    private var operationInFlight = false

    /// Request ID for start operations, used to cancel stale in-flight starts.
    private(set) var nextStartRequestID = 0
    private var activeStartRequestID: Int?
    /// Composer generation that owned the take when `activeStartRequestID` was assigned.
    private var activeStartComposerGeneration: Int?
    /// Fatal session error received while still `.preparingModel`, surfaced through
    /// `startRecording`'s setup-error path instead of mid-take `backend_drop`.
    private var pendingStartupSessionError: (requestID: Int, error: Error)?
    private var dictionaryFetchTask: Task<AuthorizedTakeSnapshot, Never>?

    // MARK: - Session Attribution

    /// Active session ID for metric attribution. Set by ChatViewController on session connect.
    var activeSessionId: String?

    // MARK: - Dictation Telemetry State

    /// What the current take reports about itself; grows as setup learns the model path, STT backend, and route.
    private var activeTake: VoiceTakeTelemetry? { didSet { DictationMicWatch.shared.take(was: oldValue != nil, is: activeTake != nil) } }
    private var dictationSessionStart: ContinuousClock.Instant?
    private var recordingStart: ContinuousClock.Instant?
    private var resultUpdateCount = 0
    /// The server marked this take's final text as possibly incomplete.
    private var takeTranscriptIncomplete = false
    /// Loudest capture level this take (`DictationLevelFrame.level`), reported at stop: a
    /// take that stays near 0 recorded silence, whatever the transcript says.
    private var inputLevelPeak: Float = 0
    private var take = DictationTake()
    /// On-device Speech keeps a long volatile window. Paint new words as draft
    /// until a pause, then keep that prefix settled even if later results arrive.
    private var onDevicePauseSettled = false
    private var onDeviceSettledPrefix = ""
    private var onDevicePauseSettleTask: Task<Void, Never>?
    private var onDevicePauseSettleGeneration = 0
    var onDevicePauseSettleDelay: Duration = .milliseconds(700)
    /// Delay before rebuilding capture after a route reset or a failed start.
    var captureRebuildSettleDelay: Duration = .milliseconds(250)
    /// Upper bound on pre-mic Dictation Dictionary HTTP reads so a sleeping server never stalls startup.
    var dictionaryFetchTimeout: Duration = .milliseconds(350)
    /// Upper bound on a dictionary read no take waits for: Cohere's, and the device copy's
    /// refresh after an on-device take's read missed `dictionaryFetchTimeout`.
    var lateDictionaryFetchTimeout: Duration = .seconds(10)
    /// The device's copy of each server's last dictionary selection, for on-device takes.
    var dictionaryCache = DictationDictionaryCache.shared
    private var lastCaptureAudioAt: ContinuousClock.Instant?
    private var captureHealthTask: Task<Void, Never>?
    /// Text that was already in the composer before the active take began.
    /// Text already in the composer before this take started, for a diff's offset.
    var activeTakeTextPrefix = ""
    private var activeCaptureRebuildID: UUID?
    private var pendingCaptureRebuild = false
    private var captureStallRebuildsThisTake = 0
    private var captureRecoveryAudioBeganAt: ContinuousClock.Instant?

    /// How long a recording microphone may deliver nothing before it is rebuilt.
    var captureStallTimeoutMs = 1_500
    private static let maxCaptureRebuildsPerTake = 2

    // MARK: - Server Configuration

    /// Server credentials for the Oppi dictation endpoint.
    /// Set by ChatViewController when server connection is active.
    private(set) var serverCredentials: ServerCredentials?
    private(set) var serverConnection: ServerConnection?

    /// User-selected engine and on-device model.
    private(set) var engineSelection = EngineSelection(mode: .onDevice)

    private var composerOwner: VoiceComposerOwner?
    private(set) var composerGeneration = 0
    #if os(iOS)
    @ObservationIgnored nonisolated(unsafe) private var systemEventObservers: [any NSObjectProtocol] = []
    #endif

    // MARK: - Init

    /// Process-wide capture owner. Apple allows few simultaneous `SpeechAnalyzer`
    /// sessions; Chat and Quick Session never dictate at once, so they share this
    /// manager. Each take still builds a fresh analyzer — a transcriber is invalid
    /// after finalize.
    static let shared = VoiceInputManager(
        screenAwakeController: ScreenAwakeController.shared,
        systemEvents: .default
    )

    /// Extra instances (tests, previews) stay silent unless a controller is injected.
    @ObservationIgnored private let screenAwakeController: ScreenAwakeController?
    /// Where the audio session's route changes and interruptions arrive
    /// (`observeSystemEvents`). Extra instances hear none unless given a center, so one
    /// test's posted event never ends another test's take.
    @ObservationIgnored private let systemEvents: NotificationCenter?

    init(
        providerRegistry: VoiceProviderRegistry = .makeDefault(),
        routeResolver: VoiceInputRouteResolver = VoiceInputRouteResolver(),
        sessionMonitor: VoiceInputSessionMonitor = VoiceInputSessionMonitor(),
        systemAccess: any VoiceInputSystemAccessing = VoiceInputSystemAccess.live,
        dictationServer: DictationServerStore = .shared,
        words: DictationWordsStore = .shared,
        dictationClock: any DictationClock = SystemDictationClock(),
        screenAwakeController: ScreenAwakeController? = nil,
        systemEvents: NotificationCenter? = nil,
        noticeEnvironment: NoticeTimerEnvironment = NoticeTimerEnvironment(),
        finalPassWatchClock: NoticeTimerEnvironment = NoticeTimerEnvironment(),
        showsFinalPassChanges: @escaping () -> Bool = { AppPreferences.Voice.showFinalPassChanges }
    ) {
        self.providerRegistry = providerRegistry
        self.routeResolver = routeResolver
        self.sessionMonitor = sessionMonitor
        self.systemAccess = systemAccess
        self.dictationServer = dictationServer
        self.words = words
        self.dictationClock = dictationClock
        self.screenAwakeController = screenAwakeController
        self.systemEvents = systemEvents
        self.noticeEnvironment = noticeEnvironment
        self.finalPassWatchClock = finalPassWatchClock
        self.showsFinalPassChanges = showsFinalPassChanges
        typewriterAnimator = TypewriterAnimator(playsMotion: noticeEnvironment.playsMotionMoments)
        captureFailureTimer = NoticeDismissTimer(environment: noticeEnvironment) { [weak self] take in
            guard self?.captureFailure?.take == take else { return }
            self?.dismissCaptureFailure()
        }
        loadPreferences()
        #if os(iOS)
        if let systemEvents { observeSystemEvents(systemEvents) }
        #endif
    }

    deinit {
        #if os(iOS)
        for observer in systemEventObservers {
            systemEvents?.removeObserver(observer)
        }
        #endif
    }

    /// Reload persisted voice settings.
    func loadPreferences() {
        setEngineSelection(AppPreferences.Voice.engineSelection)
    }

    /// Update server credentials for the dictation provider.
    /// Called by ChatViewController when the server connection state changes.
    func setServerCredentials(_ credentials: ServerCredentials?) {
        let changed = serverCredentials != credentials
        serverCredentials = credentials
        if changed {
            // Server readiness is credential-bound; Apple model/format readiness
            // is not. Composer reactivation must not erase on-device prewarming.
            invalidateEngineCache(for: .serverDictation)
        }
        let host = credentials?.host ?? "none"
        logger.info("Server credentials: \(credentials != nil ? "set" : "cleared") host=\(host)")
    }

    func setPlaybackInterrupter(_ coordinator: (any VoicePlaybackCaptureCoordinating)?) {
        playbackCoordinator = coordinator
    }

    /// Update the server connection reference for the dictation provider.
    /// Called by ChatViewController alongside setServerCredentials.
    func setServerConnection(_ connection: ServerConnection?) {
        let cleared = serverConnection != nil && connection == nil
        serverConnection = connection
        if cleared {
            invalidateEngineCache(for: .serverDictation)
        }
    }

    /// Set the engine selection directly.
    func setEngineSelection(_ selection: EngineSelection) {
        guard engineSelection != selection else { return }
        engineSelection = selection
        activeEngine = nil
        invalidateEngineCache(for: .serverDictation)
        logger.info("Engine: \(selection.logName)")
    }

    /// Visible conversation composer claims the shared manager and restores its server.
    @discardableResult
    func activateConversationComposer(
        serverId: String,
        sessionId: String,
        credentials: ServerCredentials?,
        connection: ServerConnection?,
        workspaceId: String? = nil
    ) -> Int {
        let owner = VoiceComposerOwner(
            serverId: serverId, kind: .conversation(sessionId: sessionId),
            workspaceId: workspaceId ?? connection?.sessionStore.session(id: sessionId)?.workspaceId
        )
        return claimComposer(owner, credentials: credentials, connection: connection)
    }

    /// Conversation-free composer. Does not clear the previous conversation cache.
    @discardableResult
    func beginStandaloneComposer(
        serverId: String,
        credentials: ServerCredentials?,
        connection: ServerConnection?,
        workspaceId: String? = nil
    ) -> Int {
        let owner = VoiceComposerOwner(serverId: serverId, kind: .standalone, workspaceId: workspaceId)
        return claimComposer(owner, credentials: credentials, connection: connection)
    }

    /// The local home's composer: no paired server, so takes run on the person's dictation server
    /// or on-device, and fetch no dictionary.
    @discardableResult
    func beginLocalComposer() -> Int {
        claimComposer(VoiceComposerOwner(serverId: nil, kind: .standalone), credentials: nil, connection: nil)
    }

    func endComposer(generation: Int) {
        guard generation == composerGeneration else { return }
        composerOwner = nil
    }

    private func claimComposer(
        _ owner: VoiceComposerOwner,
        credentials: ServerCredentials?,
        connection: ServerConnection?
    ) -> Int {
        composerGeneration += 1
        composerOwner = owner
        if case .conversation(let sessionId) = owner.kind {
            activeSessionId = sessionId
        } else {
            activeSessionId = nil
        }
        setServerCredentials(credentials)
        setServerConnection(connection)
        return composerGeneration
    }

    /// Frozen per-take snapshot. Named so SwiftLint does not treat this as a large tuple.
    private struct AuthorizedTakeSnapshot {
        let credentials: ServerCredentials?
        let connection: ServerConnection?
        let workspaceId: String?
        let selected: [String]?
        let sendToServer: Bool
        let provider: String?
    }

    private func freezeAuthorizedTake(
        credentials: ServerCredentials?,
        connection: ServerConnection?,
        workspaceId: String?,
        serverId: String?,
        engine: TranscriptionEngine
    ) async -> AuthorizedTakeSnapshot {
        // Ownership and credentials were captured synchronously before any suspension.
        var fetched: DictationTakeDictionarySnapshot?
        if let api = connection?.apiClient {
            fetched = await api.fetchDictationTakeDictionary(
                workspaceId: workspaceId,
                serverId: serverId,
                timeout: dictionaryFetchTimeout
            )
        }
        var selected = fetched?.selected
        if let serverId {
            if let fetched {
                dictionaryCache.store(fetched.selected, serverId: serverId, workspaceId: workspaceId)
            } else if engine != .serverDictation {
                // An on-device take uses the device's copy, and the read goes on for the next
                // take. Server dictation sends only what the server just gave, with its consent.
                selected = dictionaryCache.selection(serverId: serverId, workspaceId: workspaceId)
                if !Task.isCancelled {
                    refreshDictionaryCache(connection: connection, workspaceId: workspaceId, serverId: serverId)
                }
            }
        }
        return AuthorizedTakeSnapshot(
            credentials: credentials,
            connection: connection,
            workspaceId: workspaceId,
            selected: selected,
            sendToServer: fetched?.sendToServer ?? false,
            provider: fetched?.provider
        )
    }

    func currentCaptureTakeIdentity() -> VoiceCaptureTakeIdentity? {
        guard let activeStartRequestID, let activeStartComposerGeneration else { return nil }
        switch state {
        case .preparingModel, .recording:
            return VoiceCaptureTakeIdentity(
                requestID: activeStartRequestID,
                composerGeneration: activeStartComposerGeneration
            )
        default:
            return nil
        }
    }

    private func clearActiveStartIdentity() {
        activeStartRequestID = nil
        activeStartComposerGeneration = nil
    }

    func cancelRecording(matching identity: VoiceCaptureTakeIdentity?) async {
        guard let identity else { return }
        guard currentCaptureTakeIdentity() == identity else { return }
        await cancelRecording()
    }

    // MARK: - Locale Resolution
    /// Resolve the effective engine, considering mode + server availability. Server dictation
    /// needs `connection`'s `capabilities.dictationStream`; without it the take goes on-device.
    /// So does a take whose dictation server is known not to work.
    private func effectiveRoute(
        for locale: Locale,
        connection: ServerConnection?
    ) async -> VoiceRouteResolution {
        await route(
            engineSelection, serverDictationAvailable: connection?.dictationStreamAvailable ?? false, locale: locale
        )
    }

    private func route(
        _ selection: EngineSelection,
        serverDictationAvailable: Bool = false,
        locale: Locale
    ) async -> VoiceRouteResolution {
        let fallback = Self.preferredEngine(for: locale)
        let resolution = await routeResolver.resolveRoute(
            selection: selection,
            serverDictationAvailable: serverDictationAvailable,
            customServerAvailable: dictationServer.takesDictation,
            locale: locale,
            fallback: fallback
        )
        return resolution.applyingProviderRegistry(providerRegistry, fallback: fallback)
    }

    private func validateServerDictationAvailabilityIfNeeded(
        for engine: TranscriptionEngine,
        take: AuthorizedTakeSnapshot
    ) throws {
        guard engine == .serverDictation else { return }
        guard take.credentials != nil, take.connection != nil else {
            throw VoiceInputError.serverNotConnected
        }
    }

    private func provider(
        for engine: TranscriptionEngine
    ) throws -> any DictationEngine {
        guard let provider = providerRegistry.provider(for: engine) else {
            throw VoiceInputError.internalError("No voice provider registered for \(engine.rawValue)")
        }
        return provider
    }

    private func invalidateEngineCache(for engine: TranscriptionEngine) {
        guard let target = providerRegistry.provider(for: engine) else { return }
        if let control = target as? any VoiceEnginePreparationControl {
            control.invalidateCache()
        } else {
            Task { await target.unload() }
        }
    }

    private func cancelEnginePreparation(for engine: TranscriptionEngine) {
        guard let target = providerRegistry.provider(for: engine) else { return }
        (target as? any VoiceEnginePreparationControl)?.cancelPreparation()
    }

    private static func preferredLocaleLanguages() -> [Locale.Language] {
        Locale.preferredLanguages.map(Locale.Language.init(identifier:))
    }

    private static func providerTelemetry(
        engine: any DictationEngine,
        preparation: DictationPreparation
    ) -> VoiceProviderTelemetry {
        VoiceProviderTelemetry(
            sttProvider: engine.id.rawValue,
            sttProviderKind: engine.capabilities.onDevice ? .onDevice : .localServer,
            sttBackend: preparation.info?.backend,
            sttModel: preparation.info?.model
        )
    }

    // MARK: - Pre-warm

    /// Check model availability and cache audio format in the background.
    /// Call when the chat appears so the first mic tap is fast.
    /// Safe to call multiple times — no-ops after first success for the same locale+engine.
    func prewarm(keyboardLanguage: String? = nil, source: String = "unknown") async {
        let locale = Self.resolvedLocale(keyboardLanguage: keyboardLanguage)
        let route = await effectiveRoute(for: locale, connection: serverConnection)
        let engine = route.engine
        let localeID = Self.telemetryLocale(for: engine, keyboardLocale: locale)
        if let reason = route.cohereFallbackReason {
            logger.info("Cohere prewarm fell back to \(engine.logName) (reason: \(reason.rawValue), locale: \(localeID))")
        }
        let take = VoiceTakeTelemetry(
            voiceEngine: engine.telemetryEngine,
            locale: localeID,
            trigger: source,
            fallbackReason: route.cohereFallbackReason?.rawValue
        )
        let prewarmStart = ContinuousClock.now
        guard state == .idle else { return }

        do {
            let engineInstance = try provider(for: engine)
            (engineInstance as? any VoiceEngineServerContextBinding)?.bindServerContext(
                credentials: serverCredentials,
                connection: serverConnection
            )
            try await engineInstance.prewarm(
                DictationTakeRequest(
                    locale: locale,
                    preferredLanguages: Self.preferredLocaleLanguages()
                )
            )

            Telemetry.record(
                take.prewarmEvent(durationMs: prewarmStart.elapsedMs(), status: .ok),
                sessionId: activeSessionId
            )
            logger.info("Pre-warmed \(engine.logName) model (locale: \(localeID))")
        } catch is CancellationError {
            Telemetry.record(
                take.prewarmEvent(durationMs: prewarmStart.elapsedMs(), status: .cancelled),
                sessionId: activeSessionId
            )
            logger.info("Pre-warm cancelled for \(engine.logName) (locale: \(localeID))")
        } catch {
            Telemetry.record(
                take.prewarmEvent(
                    durationMs: prewarmStart.elapsedMs(),
                    status: .error,
                    errorKind: VoiceInputTelemetry.classifyCaptureError(error)
                ),
                sessionId: activeSessionId
            )
            logger.warning("Pre-warm failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Recording

    private func validateStartAdmission() throws {
        guard liveVoiceCalls?.ownsMicrophone != true else {
            logger.warning("Cannot start: a Live Voice call holds the microphone")
            throw VoiceInputError.microphoneHeldByLiveVoice
        }
        guard !operationInFlight else {
            logger.warning("Cannot start: operation already in flight")
            throw VoiceInputError.captureBusy
        }
        switch state {
        case .idle, .error:
            // A failed take has already been torn down. The visible mic offers
            // retry immediately; don't silently reject it during the error timer.
            break
        default:
            logger.warning("Cannot start: state is \(String(describing: self.state))")
            throw VoiceInputError.captureBusy
        }
    }

    /// Start recording and streaming transcription.
    /// Pass `keyboardLanguage` from the text view's `textInputMode?.primaryLanguage`
    /// to match the user's active keyboard. Falls back to device locale when nil.
    ///
    /// `onInterrupted` gets the take's text when the take ends without the caller's
    /// Stop or Cancel: a call, Siri or another app took the audio session, or the
    /// microphone, speech backend or connection failed. The text is everything
    /// recognised so far, the words still settling included; the caller keeps it, as
    /// it keeps Stop's. Leaving the app does not end a take: background audio keeps
    /// it recording with the phone locked or another app in front. When such a take
    /// finishes through its final pass, `onFinishing` first gets the words it showed.
    func startRecording(
        keyboardLanguage: String? = nil, source: String = "unknown",
        textPrefix: String = "",
        onFinishing: (@MainActor (String) -> Void)? = nil,
        onInterrupted: (@MainActor (String) -> Void)? = nil
    ) async throws {
        try validateStartAdmission()
        captureFailure = nil
        clearFinalPass()
        clearPausePass()
        activeTakeTextPrefix = textPrefix
        interruptionHandler = onInterrupted
        finishingHandler = onFinishing
        nextStartRequestID += 1
        let requestID = nextStartRequestID
        activeStartRequestID = requestID
        activeStartComposerGeneration = composerGeneration
        operationInFlight = true
        var ownsOperation = true
        defer {
            if ownsOperation {
                operationInFlight = false
            }
            switch state {
            case .preparingModel, .recording:
                break
            default:
                if activeStartRequestID == requestID {
                    clearActiveStartIdentity()
                }
            }
        }

        finalizedTranscript = ""
        volatileTranscript = ""
        pendingStartupSessionError = nil
        captureStallRebuildsThisTake = 0
        captureRecoveryAudioBeganAt = nil
        pendingCaptureRebuild = false
        activeCaptureRebuildID = nil
        activeTake = nil
        dictationSessionStart = nil
        recordingStart = nil
        resultUpdateCount = 0
        takeTranscriptIncomplete = false
        inputLevelPeak = 0
        take.reset()
        activeRecordingSource = source
        // Expose the take before any suspension so dismiss can retire it even if
        // route resolution or the dictionary endpoint stalls. A later composer must not inherit it.
        state = .preparingModel
        let startTime = ContinuousClock.now
        let claimedComposer = composerOwner != nil
        let frozenCredentials = serverCredentials
        let frozenConnection = serverConnection
        let frozenWorkspaceId = composerOwner?.workspaceId
        let frozenServerId = composerOwner?.serverId

        let locale = Self.resolvedLocale(keyboardLanguage: keyboardLanguage)
        // Before any suspension: the check this can start must not change the route it explains.
        dictationServer.beginTake(chosen: engineSelection.mode == .customServer)
        let route = await effectiveRoute(for: locale, connection: frozenConnection)
        let engine = route.engine
        let localeID = Self.telemetryLocale(for: engine, keyboardLocale: locale)
        if let reason = route.cohereFallbackReason {
            logger.info("Cohere take fell back to \(engine.logName) (reason: \(reason.rawValue), locale: \(localeID))")
        }
        guard activeStartRequestID == requestID, state == .preparingModel else {
            ownsOperation = false
            throw CancellationError()
        }
        if claimedComposer && (composerOwner == nil || composerGeneration != activeStartComposerGeneration) {
            await cancelRecording()
            ownsOperation = false
            throw CancellationError()
        }

        // Skip the HTTP round-trip on server dictation when server-send consent is off. Cohere
        // reads its phrases only at stop, so it does not wait: it starts with the device's copy,
        // and a fetch that finishes before stop replaces it. Apple on-device dictation consumes
        // phrases without server-send consent, bounded by `dictionaryFetchTimeout`, else the
        // device's copy. A dictation-server take sends none and does not wait: the device's copy
        // serves the take only if this device ends up transcribing it.
        let lateVocabularyRelay = engine == .cohere
            ? makeLateVocabularyRelay(connection: frozenConnection, workspaceId: frozenWorkspaceId, serverId: frozenServerId)
            : nil
        let shouldFetchDictionary: Bool = if frozenConnection?.apiClient == nil || engine == .cohere || engine == .customServer {
            false
        } else if engine == .serverDictation {
            frozenServerId.map { DictationDictionaryConsent.hasAnyEnabled(serverId: $0) } ?? false
        } else {
            true
        }

        let frozenTake: AuthorizedTakeSnapshot
        if shouldFetchDictionary {
            let fetchTask = Task {
                await freezeAuthorizedTake(
                    credentials: frozenCredentials,
                    connection: frozenConnection,
                    workspaceId: frozenWorkspaceId,
                    serverId: frozenServerId,
                    engine: engine
                )
            }
            dictionaryFetchTask = fetchTask
            frozenTake = await fetchTask.value
            if activeStartRequestID == requestID { dictionaryFetchTask = nil }
        } else {
            // Without a server read, on-device takes (Apple and Cohere) use the device's copy.
            let cached = engine == .serverDictation
                ? nil
                : frozenServerId.flatMap { dictionaryCache.selection(serverId: $0, workspaceId: frozenWorkspaceId) }
            frozenTake = AuthorizedTakeSnapshot(
                credentials: frozenCredentials,
                connection: frozenConnection,
                workspaceId: frozenWorkspaceId,
                selected: cached,
                sendToServer: false,
                provider: nil
            )
        }
        guard activeStartRequestID == requestID, state == .preparingModel else {
            ownsOperation = false
            throw CancellationError()
        }
        if claimedComposer && (composerOwner == nil || composerGeneration != activeStartComposerGeneration) {
            await cancelRecording()
            ownsOperation = false
            throw CancellationError()
        }

        // Remote dictation streams the microphone to the server's speech backend, or to the
        // person's dictation server: nothing is recorded until this device allows it. Not Now
        // ends the take like a cancel.
        let consent: (recipient: AISharingConsent.Recipient, scope: String?)? = switch engine {
        case .serverDictation:
            (.voice(.dictation, backends: frozenTake.connection?.voiceBackends), frozenTake.connection?.currentServerId)
        case .customServer:
            dictationServer.server.map { ($0.consentRecipient, DictationServer.consentScope) }
        case .modernSpeech, .classicDictation, .cohere:
            nil
        }
        if let consent {
            let allowed = await systemAccess.allowServerDictation(to: consent.recipient, serverId: consent.scope)
            guard activeStartRequestID == requestID, state == .preparingModel else {
                ownsOperation = false
                throw CancellationError()
            }
            guard allowed else {
                await cancelRecording()
                ownsOperation = false
                throw CancellationError()
            }
        }
        dictationSessionStart = startTime
        showEngine(engine, locale: locale)
        wholeTakeDraftSettledPrefixUTF16 = 0
        beginPlaybackCaptureInterruptionIfNeeded()

        // SpeechAnalyzer/DictationTranscriber capture needs microphone access.
        // Do not gate on legacy SFSpeechRecognizer authorization here: users can
        // deny that permission while on-device dictation remains usable, and the
        // provider will surface any real analyzer/model failure during startup.
        if !systemAccess.hasMicPermission {
            guard await systemAccess.requestMicPermission() else {
                if activeStartRequestID == requestID {
                    _ = endPlaybackCaptureInterruptionIfNeeded()
                    activeEngine = nil
                    activeRecordingSource = nil
                    state = .error("Microphone permission denied")
                    scheduleErrorReset()
                } else {
                    ownsOperation = false
                    throw CancellationError()
                }
                throw VoiceInputError.microphonePermissionDenied
            }
        }

        guard activeStartRequestID == requestID, state == .preparingModel else {
            ownsOperation = false
            throw CancellationError()
        }
        // What the take runs on: `engine`, or this device's once the dictation server failed to
        // start it.
        var takeEngine = engine
        var take = VoiceTakeTelemetry(
            voiceEngine: engine.telemetryEngine,
            locale: localeID,
            trigger: source,
            fallbackReason: route.cohereFallbackReason?.rawValue
        )
        activeTake = take

        let dictionaryPhrases = Self.contextualStringsForTake(
            selected: frozenTake.selected, engine: engine,
            sendToServer: frozenTake.sendToServer, provider: frozenTake.provider
        )
        let takeRequest = DictationTakeRequest(
            locale: locale,
            preferredLanguages: Self.preferredLocaleLanguages(),
            vocabulary: DictationVocabulary(
                // A paired server gets its own dictionary's phrases only, never this device's Words.
                phrases: engine == .serverDictation ? dictionaryPhrases : words.adding(to: dictionaryPhrases)
            ),
            finalPass: .wholeTake,
            keepAudio: false
        )
        var modelPath = TelemetryTag.ModelPath.warmCache

        do {
            let provider = try provider(for: engine)
            try validateServerDictationAvailabilityIfNeeded(for: engine, take: frozenTake)
            try ensureStartRequestActive(requestID)
            // Another window can change the server while the sheet or the microphone prompt is up,
            // and the person allowed the one that was named.
            if engine == .customServer, dictationServer.server?.consentRecipient != consent?.recipient {
                throw CancellationError()
            }

            let timings: StartupTimings
            do {
                timings = try await startProviderRecording(
                    requestID: requestID,
                    startTime: startTime,
                    locale: locale,
                    routeEngine: engine,
                    provider: provider,
                    serverCredentials: frozenTake.credentials,
                    serverConnection: frozenTake.connection,
                    request: takeRequest,
                    lateVocabularyRelay: lateVocabularyRelay,
                    modelPath: &modelPath
                )
            } catch let error where engine == .customServer && !(error is CancellationError) && !Self.isCaptureStartFailure(error) {
                takeEngine = try await fallBackFromCustomServer(error, requestID: requestID, locale: locale)
                take = VoiceTakeTelemetry(
                    voiceEngine: takeEngine.telemetryEngine,
                    locale: Self.telemetryLocale(for: takeEngine, keyboardLocale: locale),
                    trigger: source,
                    fallbackReason: "server_failed"
                )
                activeTake = take
                timings = try await startProviderRecording(
                    requestID: requestID,
                    startTime: startTime,
                    locale: locale,
                    routeEngine: takeEngine,
                    provider: self.provider(for: takeEngine),
                    serverCredentials: nil,
                    serverConnection: nil,
                    request: takeRequest,
                    modelPath: &modelPath
                )
            }

            state = .recording
            #if os(iOS)
            startCaptureHealthWatch()
            #endif

            // Emit telemetry AFTER state transition — off the critical path
            emitStartupTelemetry(timings)
            logger.error("Voice setup: recording started in \(timings.phases.totalMs)ms total (engine: \(takeEngine.logName), locale: \(localeID))")
            return
        } catch is CancellationError {
            var failedTake = take
            failedTake.modelPath = modelPath
            Telemetry.record(
                failedTake.setupEvent(
                    timings: VoiceSetupTimings(totalMs: startTime.elapsedMs()),
                    includesPhases: false,
                    status: .cancelled
                ),
                sessionId: activeSessionId
            )
            logger.info("Voice setup cancelled")
            if activeStartRequestID == requestID {
                let stillOwns = await cleanupFailedStart(for: requestID)
                if stillOwns {
                    state = .idle
                } else {
                    ownsOperation = false
                }
            } else {
                ownsOperation = false
            }
            return
        } catch {
            let totalMs = startTime.elapsedMs()
            let userFacingMessage = userFacingErrorMessage(for: error)
            let errorKind = VoiceInputTelemetry.classifyCaptureError(error)
            let failure = error as NSError
            ClientLog.error("VoiceInput", "Dictation start failed", metadata: [
                "phase": "setup",
                "engine": takeEngine.logName,
                "source": source,
                "errorDomain": failure.domain,
                "errorCode": String(failure.code),
            ])
            var failedTake = take
            failedTake.modelPath = modelPath
            Telemetry.record(
                failedTake.setupEvent(
                    timings: VoiceSetupTimings(totalMs: totalMs),
                    includesPhases: false,
                    status: .error,
                    errorKind: errorKind
                ),
                sessionId: activeSessionId
            )
            if takeEngine.isRemote {
                logger.error(
                    "Remote dictation setup failed: \(userFacingMessage, privacy: .public)"
                )
            } else {
                logger.error("Voice setup failed: \(userFacingMessage, privacy: .public)")
            }
            if activeStartRequestID == requestID {
                let stillOwns = await cleanupFailedStart(for: requestID)
                if stillOwns {
                    state = .error(userFacingMessage)
                    scheduleErrorReset()
                } else {
                    ownsOperation = false
                }
            } else {
                ownsOperation = false
            }
            throw error
        }
    }

    /// What the mic and the draft show for the take's engine.
    private func showEngine(_ engine: TranscriptionEngine, locale: Locale) {
        activeLanguageLabel = Self.activeLanguageLabel(for: engine, keyboardLocale: locale)
        activeEngine = engine
        takeDraftLook = engine.paintsWholeTakeAsDraft ? .wholeTakeSecondary : .volatileSuffix
    }

    /// The dictation server failed before the microphone ran: clears its attempt and gives the
    /// on-device engine that takes the same take over.
    private func fallBackFromCustomServer(
        _ error: any Error, requestID: Int, locale: Locale
    ) async throws -> TranscriptionEngine {
        try ensureStartRequestActive(requestID)
        recordCustomServerFailure(error, phase: "setup")
        dictationServer.noteDeviceTookOver()
        cancelEnginePreparation(for: .customServer)
        await sessionMonitor.cancel()
        try ensureStartRequestActive(requestID)
        pendingStartupSessionError = nil
        let route = await route(
            EngineSelection(mode: .onDevice, onDeviceModel: engineSelection.onDeviceModel), locale: locale
        )
        try ensureStartRequestActive(requestID)
        showEngine(route.engine, locale: locale)
        return route.engine
    }

    /// The dictation server's live session was lost while the take records. Recording goes on into
    /// the audio the session keeps, and Stop has the whole of it transcribed, by the server or
    /// else on this device; the words heard so far stay shown.
    private func continueWithoutLiveText(_ error: any Error) {
        recordCustomServerFailure(error, phase: "recording")
        if let take = activeTake {
            Telemetry.record(
                take.captureErrorEvent(errorKind: VoiceInputTelemetry.classifyCaptureError(error)),
                sessionId: activeSessionId
            )
        }
    }

    /// The failure's kind only: its description could name the server.
    private func recordCustomServerFailure(_ error: any Error, phase: String) {
        let failure = error as NSError
        ClientLog.error("VoiceInput", "Dictation server failed", metadata: [
            "phase": phase,
            "errorDomain": failure.domain,
            "errorCode": String(failure.code),
        ])
        dictationServer.noteTakeFailure(error)
    }

    /// The dictation notice for a take the server marked as possibly incomplete.
    static let incompleteTakeMessage = "The end of this take may be missing."

    /// Stop recording. Finalizes transcription and waits for last results.
    /// Returns the final transcript captured before session teardown; a take that
    /// fails while finishing returns the text it had.
    @discardableResult
    func stopRecording(path stopPath: TelemetryTag.StopPath = .stop) async -> String {
        guard state == .recording else {
            logger.warning("Cannot stop: state is \(String(describing: self.state))")
            return ""
        }
        guard !operationInFlight else {
            logger.warning("Cannot stop: operation already in flight")
            return ""
        }
        operationInFlight = true
        defer { operationInFlight = false }

        let stoppingTake = currentCaptureTakeIdentity()
        state = .processing
        // The final pass compares the final text with what the person saw at Stop,
        // the typewriter's partial reveal included, and that stays on screen until
        // the final text lands.
        let previewTranscript = currentTranscript
        // Telemetry measures the engine's live text, not the reveal lag.
        let recognizedPreview = recognizedTranscriptText
        stoppingPresentation = (previewTranscript, currentTranscriptVolatileSuffixLength)
        typewriterAnimator.commitCurrentAnimation()
        logger.info("Stopping recording")

        let finalizeStart = ContinuousClock.now
        let audioDurationMs = recordingStart?.elapsedMs() ?? 0

        let watchdog = watchFinalPass(stopPath: stopPath)
        await sessionMonitor.stop()
        watchdog.cancel()

        // The results callback latches every fatal error synchronously, including
        // converter flush failure inside stop(). Stop alone owns this drain: it keeps
        // the text the take had and never overwrites the failed take with success.
        if let failure = captureFailure, failure.take == stoppingTake {
            let heard = recognizedTranscriptText
            recordFinalPass(
                DictationFinalPassReport(result: .failed, fallback: .liveText),
                durationMs: finalizeStart.elapsedMs(), stopPath: stopPath
            )
            teardownSession()
            releaseAudioSessionAfterCapture()
            state = .error(failure.message)
            return heard
        }

        let finalizeMs = finalizeStart.elapsedMs()
        let sessionMs = dictationSessionStart?.elapsedMs() ?? finalizeMs
        let finalPass = sessionMonitor.lastFinalPass
        recordFinalPass(finalPass, durationMs: finalizeMs, stopPath: stopPath)
        let lostServerTake = activeEngine == .customServer && finalPass.result != .finished
        let result = lostServerTake
            ? dictationServer.takeText(final: liveTranscript, live: recognizedPreview)
            : liveTranscript
        emitDictationStopTelemetry(
            finalizeMs: finalizeMs,
            sessionMs: sessionMs,
            audioDurationMs: audioDurationMs,
            previewTranscript: recognizedPreview,
            finalTranscript: result,
            engineMetrics: sessionMonitor.lastMetrics,
            cohereMetrics: sessionMonitor.lastCohereMetrics
        )

        let completedSource = activeRecordingSource
        let completedTakeTelemetry = activeTake
        let completedPrefix = activeTakeTextPrefix
        let wasIncomplete = takeTranscriptIncomplete || (lostServerTake
            && dictationServer.takeMissesWords(keptLiveText: finalPass.fallback == .liveText, text: result))

        // The text stays in the draft; the dictation notice says it may be short.
        if wasIncomplete, let stoppingTake, let source = completedSource {
            captureFailure = VoiceCaptureFailure(
                take: stoppingTake,
                source: source,
                message: Self.incompleteTakeMessage
            )
        } else if stopPath == .stop, let stoppingTake, let source = completedSource,
                  let notice = dictationServer.takeNotice() {
            captureFailure = VoiceCaptureFailure(
                take: stoppingTake, source: source, message: notice.message, kind: .dictationServer,
                summary: notice.summary
            )
        }

        teardownSession()
        releaseAudioSessionAfterCapture()
        state = .idle

        if !wasIncomplete,
           showsFinalPassChanges(),
           let stoppingTake,
           let completedSource,
           let diff = DictationFinalPassDiff.compute(live: previewTranscript, final: result) {
            publishFinalPass(
                take: stoppingTake,
                source: completedSource,
                textPrefix: completedPrefix,
                diff: diff,
                takeTelemetry: completedTakeTelemetry
            )
        }

        logger.info("Stopped. Transcript length: \(result.count) chars")
        return result
    }

    /// Cancel recording without finalizing. Discards all text.
    func cancelRecording() async {
        guard state == .recording || state == .preparingModel else {
            logger.warning("Cannot cancel: state is \(String(describing: self.state))")
            return
        }
        logger.info("Cancelling recording")

        if state == .preparingModel, let activeEngine {
            cancelEnginePreparation(for: activeEngine)
        }

        // Retire first, but do not release admission until the shared hardware
        // drain finishes. A competing startup/stream cleanup must lose ownership.
        let generation = nextStartRequestID
        clearActiveStartIdentity()
        dictionaryFetchTask?.cancel()
        dictionaryFetchTask = nil
        state = .processing
        await sessionMonitor.cancel()
        guard nextStartRequestID == generation, state == .processing else { return }
        teardownSession()
        releaseAudioSessionAfterCapture()

        emitDictationCancelTelemetry()
        operationInFlight = false
        state = .idle
    }

    /// A call, Siri or another app took the audio session: the take ends as the
    /// person's Stop would end it, and its text goes to `onInterrupted`. A take still
    /// starting has heard nothing and is cancelled. Nothing restarts when the
    /// interruption ends; the mic waits for the person.
    /// The notice says the take stopped (unless the take already has one); the words heard
    /// so far are finished and kept.
    private func interruptTake(reason: TelemetryTag.AudioInterruptionReason?) async {
        switch state {
        case .recording:
            // A Stop already finishing the take delivers its text itself.
            guard !operationInFlight else { return }
            ClientLog.info("VoiceInput", "Dictation interrupted; finishing the take", metadata: [
                "reason": reason?.rawValue ?? "none",
            ])
            let take = activeTake
            let sessionMs = dictationSessionStart?.elapsedMs()
            let kept = await finishTakeWithoutStop(message: Self.interruptedTakeMessage(reason), path: .interruption)
            recordInterruption(.audioSession, audioReason: reason, take: take, sessionMs: sessionMs, kept: kept)
        case .preparingModel:
            ClientLog.info("VoiceInput", "Dictation interrupted while starting")
            let take = activeTake
            await cancelRecording()
            recordInterruption(.audioSession, audioReason: reason, take: take, sessionMs: nil, kept: "")
        case .idle, .processing, .error:
            break
        }
    }

    /// The dictation notice for a take that reached its length limit.
    static let captureLimitMessage = "This take reached its length limit and stopped. What you said was kept."

    /// Ends a recording take as the person's Stop would, without their Stop: the final
    /// pass runs, the notice says why (unless the take already has one), and the text
    /// goes to `onInterrupted`. Returns the text handed over, empty when no caller took it.
    private func finishTakeWithoutStop(message: String, path: TelemetryTag.StopPath) async -> String {
        let keep = interruptionHandler
        interruptionHandler = nil
        let finishing = finishingHandler
        finishingHandler = nil
        let identity = currentCaptureTakeIdentity()
        let source = activeRecordingSource
        // The words shown stay with the caller while the final pass runs.
        finishing?(currentTranscript)
        let heard = await stopRecording(path: path)
        if let identity, let source, captureFailure?.take != identity {
            captureFailure = VoiceCaptureFailure(take: identity, source: source, message: message)
        }
        keep?(heard)
        return keep != nil ? heard : ""
    }

    /// Reports a final pass still running at 5 s and again at 15 s after Stop.
    private func watchFinalPass(stopPath: TelemetryTag.StopPath) -> Task<Void, Never> {
        let clock = finalPassWatchClock
        let stopped = clock.now()
        let take = activeTake
        let sessionId = activeSessionId
        return Task { @MainActor in
            for mark in [Duration.seconds(5), .seconds(15)] {
                do { try await clock.sleep(mark - stopped.duration(to: clock.now())) } catch { return }
                guard !Task.isCancelled, let take else { return }
                let waited = Double(max(0, stopped.elapsedMs(until: clock.now())))
                Telemetry.record(take.finalPassWaitingEvent(waitedMs: waited, stopPath: stopPath), sessionId: sessionId)
            }
        }
    }

    private func recordFinalPass(_ pass: DictationFinalPassReport, durationMs: Int, stopPath: TelemetryTag.StopPath) {
        guard let take = activeTake else { return }
        Telemetry.record(take.finalPassEvent(pass, durationMs: durationMs, stopPath: stopPath), sessionId: activeSessionId)
    }

    /// The dictation notice for a take whose engine or connection died.
    static let sessionLostMessage = "Dictation couldn’t continue. What you said so far was kept."

    /// The microphone route, the capture pipeline, the engine or its connection died mid-take:
    /// the take ends as Stop would. The session finishes the audio it kept (its own final pass,
    /// or Apple's offline pass when the engine cannot) within bounded waits, the live text
    /// stays when that pass fails or hears nothing, and the notice says the take stopped.
    private func endTakeAfterLoss(
        _ interruption: TelemetryTag.Interruption,
        errorKind: TelemetryTag.ErrorKind,
        message: String
    ) async {
        guard state == .recording, !operationInFlight else { return }
        var metadata = DictationMicrophone.sessionRouteMetadata()
        metadata["engine"] = activeTake?.voiceEngine.rawValue ?? "unknown"
        metadata["interruption"] = interruption.rawValue
        metadata["error_kind"] = errorKind.rawValue
        ClientLog.error("VoiceInput", "Dictation take lost its capture or engine; finishing it as Stop would", metadata: metadata)
        let take = activeTake
        let sessionMs = dictationSessionStart?.elapsedMs()
        if let take {
            Telemetry.record(take.captureErrorEvent(errorKind: errorKind), sessionId: activeSessionId)
        }
        let kept = await finishTakeWithoutStop(
            message: message, path: interruption == .routeLost ? .routeLost : .backendDrop
        )
        recordInterruption(interruption, take: take, sessionMs: sessionMs, kept: kept)
    }

    /// A take that ended without its caller's Stop or Cancel: which kind, and whether words
    /// went to the caller. `kept` is the text handed over, empty when none was.
    private func recordInterruption(
        _ interruption: TelemetryTag.Interruption,
        audioReason: TelemetryTag.AudioInterruptionReason? = nil,
        take: VoiceTakeTelemetry?,
        sessionMs: Int?,
        kept: String
    ) {
        guard let take else { return }
        let keptText = !kept.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        Telemetry.record(
            take.interruptedEvent(interruption, audioReason: audioReason, sessionMs: sessionMs, keptText: keptText),
            sessionId: activeSessionId
        )
    }

    // MARK: - Startup Timings (deferred telemetry)

    /// Captured during startProviderRecording, emitted after state = .recording.
    private struct StartupTimings {
        var phases = VoiceSetupTimings()
        var modelPath: TelemetryTag.ModelPath = .warmCache
        var provider = VoiceProviderTelemetry()
        var route = VoiceAudioRouteTelemetry()
    }

    private func emitStartupTelemetry(_ timings: StartupTimings) {
        guard var take = activeTake else { return }
        take.modelPath = timings.modelPath
        take.provider = timings.provider
        take.route = timings.route
        activeTake = take
        Telemetry.record(
            take.setupEvent(timings: timings.phases, includesPhases: true, status: .ok),
            sessionId: activeSessionId
        )
    }

    // MARK: - Provider Recording

    private func startProviderRecording(
        requestID: Int,
        startTime: ContinuousClock.Instant,
        locale: Locale,
        routeEngine: TranscriptionEngine,
        provider: any DictationEngine,
        serverCredentials: ServerCredentials?,
        serverConnection: ServerConnection?,
        request: DictationTakeRequest,
        lateVocabularyRelay: LateVocabularyRelay? = nil,
        modelPath: inout TelemetryTag.ModelPath
    ) async throws -> StartupTimings {
        var timings = StartupTimings()

        func requestForAttempt() -> DictationTakeRequest {
            var attemptRequest = request
            if let lateVocabularyRelay {
                attemptRequest.lateVocabulary = lateVocabularyRelay.makeStream()
            }
            return attemptRequest
        }

        (provider as? any VoiceEngineServerContextBinding)?.bindServerContext(
            credentials: serverCredentials,
            connection: serverConnection
        )

        let modelPhaseStart = ContinuousClock.now
        var preparation = try await provider.prepare(request)
        try ensureStartRequestActive(requestID)

        let preparedPath = (provider as? any VoiceEnginePreparationControl)?.lastPreparedModelPath
            ?? (provider.capabilities.onDevice ? .warmCache : .dictationAudioWs)
        modelPath = preparedPath
        timings.modelPath = preparedPath
        timings.provider = Self.providerTelemetry(engine: provider, preparation: preparation)
        timings.phases.modelReadyMs = modelPhaseStart.elapsedMs()

        let transcriberStart = ContinuousClock.now
        var session = try provider.makeSession(requestForAttempt(), preparation: preparation, clock: dictationClock)
        activeLanguageLabel = Self.activeLanguageLabel(for: routeEngine, keyboardLocale: locale)
        timings.phases.transcriberCreateMs = transcriberStart.elapsedMs()

        try ensureStartRequestActive(requestID)
        bindSessionMonitor(session)

        let audioSessionStart = ContinuousClock.now
        try setupAudioSession()
        timings.phases.audioSessionMs = audioSessionStart.elapsedMs()
        let sessionTimings: DictationStartTimings
        do {
            sessionTimings = try await session.start()
        } catch {
            try ensureStartRequestActive(requestID)
            let startError = VoiceInputError.surfacing(error)
            // The server session also ends its events with its start failure; a capture
            // failure published there still gets the built-in microphone retry below.
            if let startupError = consumePendingStartupSessionError(for: requestID),
               !routeEngine.isRemote || !Self.isCaptureStartFailure(startupError) {
                throw VoiceInputError.surfacing(startupError)
            }
            if startError is CancellationError { throw startError }
            let failure = startError as NSError
            // Remote ASR still captures locally. Its AVAudioEngine can fail
            // after activation succeeded, so activation-only fallback misses it.
            // Never retry a server/network error as an audio route failure.
            let isCaptureFailure = Self.isCaptureStartFailure(startError)
            guard !routeEngine.isRemote || isCaptureFailure else { throw startError }
            ClientLog.error("VoiceInput", "Capture start failed; retrying built-in microphone", metadata: [
                "phase": "capture_start",
                "engine": routeEngine.logName,
                "errorDomain": failure.domain,
                "errorCode": String(failure.code),
            ])
            await sessionMonitor.cancel()
            try ensureStartRequestActive(requestID)
            // The failed engine has released hardware. Reconfigure the still-active
            // mixed session directly so surviving playback is not deactivated.
            try systemAccess.activateBuiltInAudioSession(
                inAppPlaybackActive: hasActiveInAppPlayback
            )
            // Preferred-input/data-source changes can reconfigure hardware.
            // Build the new engine only after the reset's settling interval.
            try await Task.sleep(for: captureRebuildSettleDelay)
            try ensureStartRequestActive(requestID)

            if routeEngine.isRemote {
                // makeSession consumes the readiness task and recording stream.
                // Cancellation invalidated both; a fresh engine needs a fresh take.
                (provider as? any VoiceEnginePreparationControl)?.cancelPreparation()
                (provider as? any VoiceEngineServerContextBinding)?.bindServerContext(
                    credentials: serverCredentials,
                    connection: serverConnection
                )
                preparation = try await provider.prepare(request)
                try ensureStartRequestActive(requestID)
                let retryPath = (provider as? any VoiceEnginePreparationControl)?.lastPreparedModelPath
                    ?? .dictationAudioWs
                modelPath = retryPath
                timings.modelPath = retryPath
                timings.provider = Self.providerTelemetry(engine: provider, preparation: preparation)
            }
            timings.route.builtInFallback = true
            session = try provider.makeSession(requestForAttempt(), preparation: preparation, clock: dictationClock)
            bindSessionMonitor(session)
            do {
                sessionTimings = try await session.start()
            } catch {
                try ensureStartRequestActive(requestID)
                if let startupError = consumePendingStartupSessionError(for: requestID) {
                    throw VoiceInputError.surfacing(startupError)
                }
                throw VoiceInputError.surfacing(error)
            }
        }
        try ensureStartRequestActive(requestID)
        if let startupError = consumePendingStartupSessionError(for: requestID) {
            throw startupError
        }

        timings.phases.analyzerStartMs = sessionTimings.analyzerStartMs
        timings.phases.audioStartMs = sessionTimings.audioStartMs
        // YuwpKit 0.4.0's DictationStartTimings carries non-optional Int split fields (default 0).
        // Apple on-device sessions do not report the split, and any other session reporting
        // audioStartMs > 0 with all-zero split fields did not measure it.
        let splitSum = sessionTimings.routeSettleMs
            + sessionTimings.retryMs
            + sessionTimings.engineStartMs
            + sessionTimings.firstAudioWaitMs
        if !(session is AppleOnDeviceVoiceSession), splitSum > 0 || sessionTimings.audioStartMs == 0 {
            timings.phases.routeSettleMs = sessionTimings.routeSettleMs
            timings.phases.retryMs = sessionTimings.retryMs
            timings.phases.engineStartMs = sessionTimings.engineStartMs
            timings.phases.firstAudioWaitMs = sessionTimings.firstAudioWaitMs
        }
        timings.phases.totalMs = startTime.elapsedMs()
        recordingStart = ContinuousClock.now
        lastCaptureAudioAt = recordingStart
        timings.route = timings.route.refreshed(
            from: DictationMicrophone.sessionRouteMetadata()
        )

        return timings
    }

    /// The microphone, not the server, failed a start: worth one retry on the built-in mic.
    private static func isCaptureStartFailure(_ error: Error) -> Bool {
        switch VoiceInputError.surfacing(error) {
        case VoiceInputError.audioCaptureUnavailable: true
        default: (error as NSError).domain == "com.apple.coreaudio.avfaudio"
        }
    }

    private func bindSessionMonitor(_ session: any DictationEngineSession) {
        let requestID = activeStartRequestID
        sessionMonitor.bind(
            session: session,
            recordingStartTime: ContinuousClock.now,
            onAudioLevel: { [weak self] level in
                guard let self else { return }
                self.voiceSpectrum = level
                self.inputLevelPeak = max(self.inputLevelPeak, level.level)
                self.lastCaptureAudioAt = .now
                if let recoveryStart = self.captureRecoveryAudioBeganAt,
                   recoveryStart.elapsedMs() >= self.captureStallTimeoutMs {
                    self.captureStallRebuildsThisTake = 0
                    self.captureRecoveryAudioBeganAt = nil
                }
            },
            onEvent: { [weak self] event in
                self?.applySessionEvent(event)
            },
            onFirstTranscript: { [weak self] latencyMs, resultType in
                guard let self else { return }
                if let take = self.activeTake {
                    Telemetry.record(
                        take.firstResultEvent(latencyMs: latencyMs, resultType: resultType),
                        sessionId: self.activeSessionId
                    )
                }
                logger.error("Voice latency: first result in \(latencyMs)ms (type: \(resultType))")
            },
            onError: { [weak self] error in
                guard let self, self.activeStartRequestID == requestID else { return }
                // Must run before the monitor's results task completes, for
                // analyzer/transport errors as well as overflow. An async latch
                // would let Stop end the take as a success and hide the failure.
                self.failCaptureForSessionError(error)
            }
        )
    }

    // MARK: - Setup

    /// Media preparation must consult the capture owner, not infer ownership
    /// from AVAudioSession.category (which persists after deactivation).
    var ownsCaptureAudioSession: Bool { state.ownsCaptureAudioSession }

    private func setupAudioSession() throws {
        try systemAccess.activateAudioSession(
            inAppPlaybackActive: hasActiveInAppPlayback
        )
    }

    private func deactivateAudioSession() {
        systemAccess.deactivateAudioSession()
    }

    #if os(iOS)
    private func observeSystemEvents(_ center: NotificationCenter) {
        systemEventObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // A call, Siri, an alarm or another app took the audio session. Its end
            // (`.ended`) starts nothing: the person taps the mic to go on.
            let type = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            guard type == .began else { return }
            let reason = Self.audioInterruptionReason(
                rawValue: notification.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
            )
            Task { @MainActor in await self?.interruptTake(reason: reason) }
        })
        systemEventObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let previous = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey]
                as? AVAudioSessionRouteDescription
            let previousHadBluetooth = previous?.inputs.contains {
                $0.portType == .bluetoothHFP
            } == true
            let previousInputUIDs = Set(previous?.inputs.map(\.uid) ?? [])
            let currentInputUIDs = Set(AVAudioSession.sharedInstance().currentRoute.inputs.map(\.uid))
            let routeInputChanged = previousInputUIDs != currentInputUIDs
            Task { @MainActor in
                await self?.handleAudioRouteChange(
                    rawReason: rawReason,
                    previousHadBluetooth: previousHadBluetooth,
                    routeInputChanged: routeInputChanged
                )
            }
        })
    }

    func handleLostBluetoothRoute(rawReason: UInt?, previousHadBluetooth: Bool) async {
        await handleAudioRouteChange(
            rawReason: rawReason,
            previousHadBluetooth: previousHadBluetooth
        )
    }

    func handleAudioRouteChange(
        rawReason: UInt?,
        previousHadBluetooth: Bool,
        routeInputChanged: Bool = true
    ) async {
        let reason = rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
        var metadata = DictationMicrophone.sessionRouteMetadata()
        metadata["reason"] = reason.map { String($0.rawValue) } ?? "nil"
        metadata["previous_had_bluetooth"] = previousHadBluetooth ? "1" : "0"
        metadata["state"] = String(describing: state)
        ClientLog.info("VoiceInput", "Audio route changed", metadata: metadata)

        guard Self.shouldHandleCaptureRouteChange(reason: reason) else { return }
        guard Self.shouldRebuildCaptureForRouteChange(
            reason: reason,
            routeInputChanged: routeInputChanged
        ) else { return }
        guard state == .recording || state == .preparingModel else { return }

        // Category/preferred-input setup emits expected configuration changes
        // before the first engine owns capture. Ignore those; only a real lost
        // Bluetooth microphone can invalidate startup.
        if state == .preparingModel, activeCaptureRebuildID == nil {
            guard reason == .oldDeviceUnavailable, previousHadBluetooth else { return }
            await failActiveCaptureForDeadPipeline(
                previousHadBluetooth: previousHadBluetooth,
                reason: reason,
                errorKind: .bluetoothRouteLost
            )
            return
        }

        await rebuildOrFailActiveCapture(
            previousHadBluetooth: previousHadBluetooth,
            reason: reason,
            trigger: "route_change"
        )
    }

    private func rebuildOrFailActiveCapture(
        previousHadBluetooth: Bool,
        reason: AVAudioSession.RouteChangeReason?,
        trigger: String
    ) async {
        guard state == .recording else { return }
        let takeID = activeStartRequestID
        let generation = nextStartRequestID
        guard takeID != nil else { return }
        guard activeCaptureRebuildID == nil else {
            pendingCaptureRebuild = true
            return
        }
        let rebuildID = UUID()
        activeCaptureRebuildID = rebuildID
        defer {
            if activeCaptureRebuildID == rebuildID {
                activeCaptureRebuildID = nil
                if pendingCaptureRebuild,
                   activeStartRequestID == takeID,
                   nextStartRequestID == generation,
                   state == .recording {
                    pendingCaptureRebuild = false
                    Task { @MainActor [weak self] in
                        await self?.rebuildOrFailActiveCapture(
                            previousHadBluetooth: previousHadBluetooth,
                            reason: reason,
                            trigger: "queued_route_change"
                        )
                    }
                }
            }
        }

        if trigger == "stall" {
            captureStallRebuildsThisTake += 1
        }
        var metadata = DictationMicrophone.sessionRouteMetadata()
        metadata["trigger"] = trigger
        metadata["rebuild_attempt"] = String(captureStallRebuildsThisTake)
        metadata["reason"] = reason.map { String($0.rawValue) } ?? "nil"

        guard trigger != "stall" || captureStallRebuildsThisTake <= Self.maxCaptureRebuildsPerTake else {
            ClientLog.error("VoiceInput", "Capture rebuild budget exhausted", metadata: metadata)
            await failActiveCaptureForDeadPipeline(
                previousHadBluetooth: previousHadBluetooth,
                reason: reason,
                errorKind: .capturePipelineDead
            )
            return
        }

        do {
            // Do not re-run setupAudioSession here: category selection could
            // overwrite a newly settling route or replace active A2DP with HFP.
            // The OS already changed the route; wait, then rebuild the engine.
            try await Task.sleep(for: captureRebuildSettleDelay)
            guard activeStartRequestID == takeID, nextStartRequestID == generation else { return }
            guard state == .recording else { return }
            try await sessionMonitor.rebuildAudioCapture()
            guard activeStartRequestID == takeID, nextStartRequestID == generation else { return }
            lastCaptureAudioAt = .now
            if trigger == "stall" {
                captureRecoveryAudioBeganAt = .now
            }
            state = .recording
            metadata.merge(DictationMicrophone.sessionRouteMetadata()) { _, new in new }
            metadata["status"] = "ok"
            ClientLog.info("VoiceInput", "Capture rebuilt onto current microphone", metadata: metadata)
            if var take = activeTake {
                take.route = take.route.refreshed(from: DictationMicrophone.sessionRouteMetadata())
                activeTake = take
            }
            startCaptureHealthWatch()
        } catch is CancellationError {
            guard activeStartRequestID == takeID, nextStartRequestID == generation else { return }
            await failActiveCaptureForDeadPipeline(
                previousHadBluetooth: previousHadBluetooth,
                reason: reason,
                errorKind: .capturePipelineDead
            )
        } catch {
            guard activeStartRequestID == takeID, nextStartRequestID == generation else { return }
            guard state == .recording else { return }
            metadata["status"] = "error"
            metadata["error_domain"] = (error as NSError).domain
            metadata["error_code"] = String((error as NSError).code)
            ClientLog.error("VoiceInput", "Capture rebuild failed", metadata: metadata)
            await failActiveCaptureForDeadPipeline(
                previousHadBluetooth: previousHadBluetooth,
                reason: reason,
                errorKind: trigger == "stall"
                    ? .capturePipelineDead
                    : (previousHadBluetooth ? .bluetoothRouteLost : .routeLost)
            )
        }
    }

    private func failActiveCaptureForDeadPipeline(
        previousHadBluetooth: Bool,
        reason: AVAudioSession.RouteChangeReason?,
        errorKind: TelemetryTag.ErrorKind
    ) async {
        guard state == .recording || state == .preparingModel else { return }
        let message: String
        if reason == .oldDeviceUnavailable, previousHadBluetooth {
            message = "Bluetooth microphone disconnected. What you said so far was kept. Reconnect it or use the built-in microphone, then retry."
        } else {
            message = "The microphone route changed and dictation couldn’t keep recording. What you said so far was kept."
        }
        // The microphone is gone, not what it heard: a recording take is finished as Stop would.
        if state == .recording {
            await endTakeAfterLoss(.routeLost, errorKind: errorKind, message: message)
            return
        }
        logger.warning("Dictation capture lost while starting (\(errorKind.rawValue, privacy: .public))")
        let failedTake = currentCaptureTakeIdentity()
        let failedSource = activeRecordingSource
        let failureGeneration = nextStartRequestID
        let heard = recognizedTranscriptText
        state = .processing
        clearActiveStartIdentity()
        if let failedTake, let failedSource {
            captureFailure = VoiceCaptureFailure(take: failedTake, source: failedSource, message: message)
        }
        // The caller keeps the take's text before the hardware drain suspends, so a
        // Send during the drain sends it.
        let keep = interruptionHandler
        interruptionHandler = nil
        keep?(heard)
        recordInterruption(
            .routeLost, take: activeTake, sessionMs: dictationSessionStart?.elapsedMs(),
            kept: keep != nil ? heard : ""
        )
        if let activeEngine {
            cancelEnginePreparation(for: activeEngine)
        }
        if let take = activeTake {
            Telemetry.record(take.captureErrorEvent(errorKind: errorKind), sessionId: activeSessionId)
        }
        await sessionMonitor.cancel()
        guard nextStartRequestID == failureGeneration, state == .processing else { return }
        teardownSession()
        releaseAudioSessionAfterCapture()
        operationInFlight = false
        state = .error(message)
    }

    private func startCaptureHealthWatch() {
        captureHealthTask?.cancel()
        lastCaptureAudioAt = .now
        captureHealthTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                guard let self, self.state == .recording else { return }
                guard self.activeCaptureRebuildID == nil else { continue }
                guard let last = self.lastCaptureAudioAt else { continue }
                let stalledMs = last.elapsedMs()
                guard stalledMs >= self.captureStallTimeoutMs else { continue }
                var metadata = DictationMicrophone.sessionRouteMetadata()
                metadata["stall_ms"] = String(stalledMs)
                ClientLog.warning("VoiceInput", "Capture audio stalled; rebuilding microphone", metadata: metadata)
                await self.rebuildOrFailActiveCapture(
                    previousHadBluetooth: false,
                    reason: nil,
                    trigger: "stall"
                )
            }
        }
    }

    private func stopCaptureHealthWatch() {
        captureHealthTask?.cancel()
        captureHealthTask = nil
        lastCaptureAudioAt = nil
    }

    nonisolated static func shouldRebuildCaptureForRouteChange(
        reason: AVAudioSession.RouteChangeReason?,
        routeInputChanged: Bool
    ) -> Bool {
        switch reason {
        case .oldDeviceUnavailable, .newDeviceAvailable, .routeConfigurationChange, .override:
            routeInputChanged
        default:
            false
        }
    }

    nonisolated static func shouldAbandonCaptureForRouteChange(
        reason: AVAudioSession.RouteChangeReason?,
        previousHadBluetooth: Bool
    ) -> Bool {
        shouldHandleCaptureRouteChange(reason: reason) && previousHadBluetooth && reason == .oldDeviceUnavailable
    }

    nonisolated static func shouldHandleCaptureRouteChange(
        reason: AVAudioSession.RouteChangeReason?
    ) -> Bool {
        switch reason {
        case .oldDeviceUnavailable, .newDeviceAvailable, .routeConfigurationChange, .override:
            true
        default:
            false
        }
    }
    #endif

    private func applySessionEvent(_ event: DictationEvent) {
        switch event {
        case .partialTranscript(let text):
            take.reset()
            volatileTranscript = text
            resultUpdateCount += 1
            noteOnDeviceLiveDraft()
            markTranscriptPresentationChanged()
            logger.debug("Volatile: \(text.count) chars")
        case .appendFinalTranscript(let text):
            take.reset()
            finalizedTranscript += text
            volatileTranscript = ""
            resultUpdateCount += 1
            noteOnDeviceLiveDraft()
            markTranscriptPresentationChanged()
            logger.debug("Finalized append: \(text.count) chars")
        case .replaceFinalTranscript(let text, let snap, let committedText, let activeText):
            take.applyReplacement(
                fullText: text,
                snap: snap,
                explicitCommittedText: committedText,
                explicitActiveText: activeText
            )
            finalizedTranscript = text
            volatileTranscript = ""
            resultUpdateCount += 1
            if state == .recording {
                if snap {
                    // Segment commit: keep the full replacement visible, but
                    // settle the volatile styling immediately.
                    typewriterAnimator.commitCurrentAnimation()
                } else if activeEngine?.typesOutLiveReplacements ?? true {
                    typewriterAnimator.update(fullText: text)
                }
            }

            markTranscriptPresentationChanged()
            logger.debug("Finalized replace: \(text.count) chars\(snap ? " (snap)" : "")")

        case .backendResolved(let backend, let model):
            // The backend and model resolved after readiness. The take's later
            // events (first result, end) carry the real values.
            activeTake?.provider.sttBackend = backend
            activeTake?.provider.sttModel = model

        case .pausePass(let revision):
            publishPausePass(revision)

        case .transcriptIncomplete:
            takeTranscriptIncomplete = true

        case .captureLimitReached:
            Task { @MainActor [weak self] in
                // A Stop already finishing the take delivers its text itself.
                guard let self, self.state == .recording, !self.operationInFlight else { return }
                _ = await self.finishTakeWithoutStop(message: Self.captureLimitMessage, path: .lengthCap)
            }

        case .engineLost(let error) where activeEngine == .customServer:
            continueWithoutLiveText(error)

        case .engineLost(let error):
            let errorKind = VoiceInputTelemetry.classifyCaptureError(error)
            Task { @MainActor [weak self] in
                await self?.endTakeAfterLoss(.backendDrop, errorKind: errorKind, message: Self.sessionLostMessage)
            }
        }
    }

    // MARK: - Cleanup

    private func teardownSession() {
        interruptionHandler = nil
        finishingHandler = nil
        #if os(iOS)
        stopCaptureHealthWatch()
        #endif
        typewriterAnimator.reset()
        sessionMonitor.teardown()
        cancelOnDevicePauseSettle()
        finalizedTranscript = ""
        volatileTranscript = ""
        take.reset()
        clearPausePass()
        stoppingPresentation = nil
        voiceSpectrum = .zero
        activeLanguageLabel = nil
        activeEngine = nil
        takeDraftLook = nil
        wholeTakeDraftSettledPrefixUTF16 = 0
        activeRecordingSource = nil
        activeTakeTextPrefix = ""
        clearActiveStartIdentity()
        pendingStartupSessionError = nil
        activeTake = nil
        dictationSessionStart = nil
        recordingStart = nil
        resultUpdateCount = 0
        inputLevelPeak = 0
    }

    /// Tears down a failed start. Returns false if this request lost ownership
    /// while cancellation suspended, so the caller must not mutate a newer take.
    @discardableResult
    private func cleanupFailedStart(for requestID: Int) async -> Bool {
        guard activeStartRequestID == requestID else { return false }
        await sessionMonitor.cancel()
        guard activeStartRequestID == requestID else { return false }
        teardownSession()
        releaseAudioSessionAfterCapture()
        return true
    }

    private func consumePendingStartupSessionError(for requestID: Int) -> Error? {
        guard let pending = pendingStartupSessionError, pending.requestID == requestID else {
            return nil
        }
        pendingStartupSessionError = nil
        return pending.error
    }

    private func failCaptureForSessionError(_ error: Error) {
        // The public dismiss identity intentionally excludes `.processing`;
        // fatal errors must still identify the take while Stop is finalizing it.
        guard let requestID = activeStartRequestID, let generation = activeStartComposerGeneration,
              let source = activeRecordingSource, captureFailure == nil else { return }

        // A fatal session error before recording begins is a setup failure, not a
        // mid-take backend_drop interruption. Latch it so startProviderRecording
        // surfaces it through startRecording's app.dictation_setup(status: .error) path.
        if state == .preparingModel {
            if pendingStartupSessionError?.requestID != requestID {
                pendingStartupSessionError = (requestID: requestID, error: error)
            }
            if let activeEngine {
                cancelEnginePreparation(for: activeEngine)
            }
            return
        }

        let take = VoiceCaptureTakeIdentity(requestID: requestID, composerGeneration: generation)
        let duringStop = state == .processing
        // Latch now, before any suspension: the Stop that ends this take (the person's, or
        // the one below) keeps the text the take had and shows this notice. Converter,
        // analyzer and transport details belong in diagnostics, not the notice.
        captureFailure = VoiceCaptureFailure(take: take, source: source, message: Self.sessionLostMessage)
        let errorKind = VoiceInputTelemetry.classifyCaptureError(error)
        var metadata = DictationMicrophone.sessionRouteMetadata()
        metadata["engine"] = activeTake?.voiceEngine.rawValue ?? "unknown"
        metadata["source"] = source
        metadata["during_stop"] = String(duringStop)
        metadata["error_kind"] = errorKind.rawValue
        metadata["error_domain"] = (error as NSError).domain
        metadata["error_code"] = String((error as NSError).code)
        ClientLog.error("VoiceInput", "Dictation take ended by a fatal session error", metadata: metadata)

        guard !duringStop else {
            if let take = activeTake {
                Telemetry.record(take.captureErrorEvent(errorKind: errorKind), sessionId: activeSessionId)
            }
            return
        }
        // The session died mid-take: end the take as Stop would, never cancel it.
        Task { @MainActor [weak self] in
            await self?.endTakeAfterLoss(.backendDrop, errorKind: errorKind, message: Self.sessionLostMessage)
        }
    }

    private func scheduleErrorReset() {
        let failedState = state
        let failedRequestGeneration = nextStartRequestID
        Task {
            try? await Task.sleep(for: .seconds(3))
            // A prior take's timer must not dismiss a newer route-loss error.
            if state == failedState, nextStartRequestID == failedRequestGeneration {
                state = .idle
            }
        }
    }

    // MARK: - Helpers

    private var hasActiveInAppPlayback: Bool {
        if AudioPlayerService.isProcessPlaybackActiveForCapture { return true }
        if playbackCoordinator?.isPlaybackActiveForCapture == true { return true }
        return captureReleaseObservers.values.contains { $0.isPlaybackActive() }
    }

    private func beginPlaybackCaptureInterruptionIfNeeded() {
        guard !playbackCaptureInterruptionActive else { return }
        if hasActiveInAppPlayback {
            logger.info("Keeping active audio playback on mixed voice-capture session")
        }
        // The selected server need not own playback. Hold a process claim even
        // without a bound player, and release the same optional coordinator if
        // the visible composer changes server while capture is winding down.
        AudioPlayerService.beginProcessCaptureInterruption(owner: self)
        interruptedPlaybackCoordinator = playbackCoordinator
        interruptedPlaybackCoordinator?.beginCaptureInterruption()
        playbackCaptureInterruptionActive = true
    }

    private func endPlaybackCaptureInterruptionIfNeeded() -> Bool {
        var playbackOwnsSession = false
        if playbackCaptureInterruptionActive {
            interruptedPlaybackCoordinator?.endCaptureInterruption()
            playbackOwnsSession = interruptedPlaybackCoordinator?.isPlaybackActiveForCapture == true
            interruptedPlaybackCoordinator = nil
            playbackOwnsSession = AudioPlayerService.endProcessCaptureInterruption(owner: self) || playbackOwnsSession
            playbackCaptureInterruptionActive = false
        }
        playbackOwnsSession = restoreCaptureReleaseObservers() || playbackOwnsSession
        return playbackOwnsSession
    }

    private func restoreCaptureReleaseObservers() -> Bool {
        var restored = false
        for observer in captureReleaseObservers.values where observer.isPlaybackActive() {
            restored = observer.restorePlaybackSession() || restored
        }
        return restored
    }

    private func releaseAudioSessionAfterCapture() {
        // The take's system-alert preference ends with it, also when playback keeps the session.
        systemAccess.allowSystemAlertInterruptions()
        if !endPlaybackCaptureInterruptionIfNeeded() {
            deactivateAudioSession()
        }
    }

    private var paintsOnDevicePauseDraft: Bool {
        guard state == .recording else { return false }
        switch activeEngine {
        case .classicDictation, .modernSpeech:
            return true
        case .serverDictation, .customServer, .cohere, nil:
            return false
        }
    }

    private func noteOnDeviceLiveDraft() {
        guard paintsOnDevicePauseDraft else { return }
        onDevicePauseSettled = false
        onDevicePauseSettleTask?.cancel()
        onDevicePauseSettleGeneration &+= 1
        let generation = onDevicePauseSettleGeneration
        let delay = onDevicePauseSettleDelay
        onDevicePauseSettleTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self else { return }
            guard Self.shouldApplyOnDevicePauseSettle(
                cancelled: Task.isCancelled,
                generation: generation,
                currentGeneration: self.onDevicePauseSettleGeneration,
                isRecording: self.state == .recording
            ) else { return }
            self.onDevicePauseSettled = true
            self.onDeviceSettledPrefix = self.currentTranscript
            self.onDevicePauseSettleTask = nil
            self.markTranscriptPresentationChanged()
        }
    }

    /// A sleep that already resumed can still run after a newer result replaced
    /// the timer. Only the current generation may settle the draft tint.
    nonisolated static func shouldApplyOnDevicePauseSettle(
        cancelled: Bool,
        generation: Int,
        currentGeneration: Int,
        isRecording: Bool
    ) -> Bool {
        !cancelled && isRecording && generation == currentGeneration
    }

    private func onDeviceDraftSuffixLength(in displayText: String) -> Int {
        if onDevicePauseSettled || displayText.isEmpty { return 0 }
        if onDeviceSettledPrefix.isEmpty { return displayText.utf16.count }
        let shared = zip(displayText, onDeviceSettledPrefix).prefix { $0 == $1 }.count
        return Self.utf16SuffixLength(of: displayText, characterCount: max(0, displayText.count - shared))
    }

    private static func utf16SuffixLength(of text: String, characterCount: Int) -> Int {
        let clamped = max(0, min(characterCount, text.count))
        guard clamped > 0 else { return 0 }
        let start = text.index(text.endIndex, offsetBy: -clamped)
        return text[start...].utf16.count
    }

    private func cancelOnDevicePauseSettle() {
        onDevicePauseSettleTask?.cancel()
        onDevicePauseSettleTask = nil
        onDevicePauseSettled = false
        onDeviceSettledPrefix = ""
        onDevicePauseSettleGeneration &+= 1
    }

    func markTranscriptPresentationChanged() {
        transcriptPresentationRevision &+= 1
    }

    private func userFacingErrorMessage(for error: Error) -> String {
        VoiceInputTelemetry.userFacingMessage(for: error)
    }

    private func emitDictationStopTelemetry(
        finalizeMs: Int,
        sessionMs: Int,
        audioDurationMs: Int,
        previewTranscript: String,
        finalTranscript: String,
        engineMetrics: DictationEngineMetrics? = nil,
        cohereMetrics: CohereTakeMetrics? = nil
    ) {
        guard let take = activeTake else { return }
        Telemetry.record(
            take.endEvent(
                finalizeMs: finalizeMs,
                sessionMs: sessionMs,
                audioDurationMs: audioDurationMs,
                resultUpdates: resultUpdateCount,
                previewFinalDeltaRatio: Self.previewFinalDelta(preview: previewTranscript, final: finalTranscript),
                inputLevelPeakRatio: Double(inputLevelPeak),
                engineMetrics: engineMetrics,
                cohereMetrics: cohereMetrics
            ),
            sessionId: activeSessionId
        )
    }

    private func emitDictationCancelTelemetry() {
        guard let take = activeTake else { return }
        Telemetry.record(take.cancelEvent(), sessionId: activeSessionId)
    }

    private static func previewFinalDelta(preview: String, final: String) -> Double {
        let lhs = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = final.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxLength = max(lhs.count, rhs.count)
        guard maxLength > 0 else { return 0 }
        let distance = levenshteinDistance(Array(lhs), Array(rhs))
        return min(1, Double(distance) / Double(maxLength))
    }

    private static func levenshteinDistance(_ lhs: [Character], _ rhs: [Character]) -> Int {
        if lhs.isEmpty { return rhs.count }
        if rhs.isEmpty { return lhs.count }

        var previous = Array(0...rhs.count)
        var current = Array(repeating: 0, count: rhs.count + 1)

        for (i, left) in lhs.enumerated() {
            current[0] = i + 1
            for (j, right) in rhs.enumerated() {
                let substitutionCost = left == right ? 0 : 1
                current[j + 1] = min(
                    previous[j + 1] + 1,
                    current[j] + 1,
                    previous[j] + substitutionCost
                )
            }
            swap(&previous, &current)
        }

        return previous[rhs.count]
    }

    private func ensureStartRequestActive(_ requestID: Int) throws {
        guard activeStartRequestID == requestID, state == .preparingModel else {
            throw CancellationError()
        }
    }

}

// MARK: - Log Names
extension VoiceInputManager.EngineSelection {
    var logName: String { "\(mode.rawValue)/\(onDeviceModel.rawValue)" }
}

// MARK: - Testing Support

#if DEBUG
extension VoiceInputManager {
    // periphery:ignore - used by VoiceInputManagerTests via @testable import
    var _testState: State {
        get { state }
        set { state = newValue }
    }

    // periphery:ignore - used by VoiceInputManagerTests via @testable import
    var _testOperationInFlight: Bool {
        get { operationInFlight }
        set { operationInFlight = newValue }
    }

    var _testActiveRecordingSource: String? {
        get { activeRecordingSource }
        set { activeRecordingSource = newValue }
    }

    var _testComposerGeneration: Int {
        composerGeneration
    }

    var _testComposerOwner: VoiceComposerOwner? {
        composerOwner
    }

    var _testHasPendingStartupSessionError: Bool {
        pendingStartupSessionError != nil
    }

    func _testRestoreCaptureReleaseObservers() -> Bool {
        restoreCaptureReleaseObservers()
    }

    #if os(iOS)
    func _testRebuildActiveCapture(trigger: String = "stall") async {
        await rebuildOrFailActiveCapture(
            previousHadBluetooth: false,
            reason: nil,
            trigger: trigger
        )
    }
    #endif

    // periphery:ignore - used by VoiceInputManagerTests via @testable import
    var _testModelReady: Bool {
        get {
            (providerRegistry.provider(for: .classicDictation) as? AppleOnDeviceVoiceProvider)?._testModelReady ?? false
        }
        set {
            if newValue {
                (providerRegistry.provider(for: .classicDictation) as? AppleOnDeviceVoiceProvider)?._testSetModelReady()
            } else {
                invalidateEngineCache(for: .classicDictation)
            }
        }
    }
}
#endif
