#if DEBUG
import UIKit

/// Design-review preview for dictation final-pass inline diff (slice 1) and the
/// Settings > Voice & Dictation "Show Final-Pass Changes" row.
///
/// Driven via `--screenshot-preview` with `SCREENSHOT_SCREEN=dictation-final-pass`
/// and `SCREENSHOT_STAGE=live|0ms|500ms|settled|show|settings|take`.
///
/// `take` runs a scripted take through the real `VoiceInputManager` and composer:
/// live words, then Stop on the mic, then the final pass held `SCREENSHOT_TAKE_MS`
/// (default 0) after Stop. `SCREENSHOT_TAKE_MOTION=off` plays it with motion off;
/// `SCREENSHOT_TAKE_STOP=tap` leaves the take live for the dump to tap `chat.input`.
/// `SCREENSHOT_TAKE_TEXT=long` plays a 149-word developer note with 4 word changes and
/// 16 case and punctuation changes instead of the short sentence; hold the frame at 1000 ms
/// or more and tap `composer.dictation.finalPass.show` to review it in Show.
///
/// `cohere-take` replays LibriSpeech 1089-134686-0000's 10.4 s word timeline through the
/// real composer as a Cohere take: ~2 s commits, a live tail, then the corrected final
/// text. The simulator cannot run Cohere's Metal 4 engine, so the provider is scripted;
/// the manager, engine metadata, and composer are the production ones.
@MainActor
final class DictationFinalPassPreviewController: UIViewController {
    private enum Stage: String {
        case live
        case landing = "0ms"
        case settling = "500ms"
        case settled
        case show
        case settings
        case take
        case cohereTake = "cohere-take"
    }

    @MainActor
    private struct Take {
        let session = ScriptedTakeSession()
        let frame: Duration
        let stopsByTap: Bool
        let script: Script

        struct Script {
            let committed: String
            let active: String
            let finalText: String

            static let short = Self(
                committed: "You will find me continually speaking of four man, Titian, Holbein, Turnor, and Tintarat,",
                active: "in almost the same terms.",
                finalText: "You will find me continually speaking of four men, Titian, Holbein, Turner, and Tintoret, in almost the same terms."
            )

            static let long = Self(
                committed: "okay so the nightly build broke again on the release branch. i looked at the logs this morning and the blinker is complaining about a duplicate symbol in the networking module. did someone merge the retreat patch twice. it looks like the same file got added to both targets which would explain it. can you check the project file and remove the extra reference. after that run the unit tests locally before you push because the cache on the build machine is stable and it will hide the problem. I would also bump the version number since the last tag was already uploaded to the store last week. if the tests pass open a pull request against main and tag me as a reviewer. Let's not touch the database migration today, that one needs a proper review from Prius. thanks and ping me in the channel",
                active: "when it's green",
                finalText: "Okay, so the nightly build broke again on the release branch. I looked at the logs this morning and the linker is complaining about a duplicate symbol in the networking module. Did someone merge the retry patch twice? It looks like the same file got added to both targets, which would explain it. Can you check the project file and remove the extra reference? After that, run the unit tests locally before you push, because the cache on the build machine is stale and it will hide the problem. I would also bump the version number since the last tag was already uploaded to the store last week. If the tests pass, open a pull request against main and tag me as a reviewer. Let's not touch the database migration today; that one needs a proper review from Priya. Thanks, and ping me in the channel when it's green."
            )
        }
    }

    private static let liveCommitted = "so the build failed because the sim pool was locked and i think we should retry it"
    private static let liveActive = "after lunch"
    private static let liveFull = "\(liveCommitted) \(liveActive)"
    private static let finalFull = "So the build failed because the sim-pool was locked, and I think we should retry it after lunch."

    private let root: AppRootEnvironment
    private let stage: Stage
    private let manager: VoiceInputManager
    private let take: Take?
    private let cohereSession: ScriptedTakeSession?
    private var composer: PreviewComposerController?
    private var didPresentShowPopover = false

    init(root: AppRootEnvironment) {
        self.root = root
        let environment = ProcessInfo.processInfo.environment
        let rawStage = environment["SCREENSHOT_STAGE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0ms"
        self.stage = Stage(rawValue: rawStage) ?? .landing
        if stage == .cohereTake {
            let session = ScriptedTakeSession()
            let provider = ScriptedTakeProvider(session: session, id: .cohere, engine: .cohere)
            let gates = CohereRoutingGates(
                isPlatformEnabled: { true },
                isDeviceSupported: { true },
                isModelReady: { true },
                isModelLoaded: { true },
                availableMemoryBytes: { 8_000_000_000 },
                thermalState: { .nominal }
            )
            manager = VoiceInputManager(
                providerRegistry: VoiceProviderRegistry(providers: [provider]),
                routeResolver: VoiceInputRouteResolver(cohereGates: gates) { _, _ in true },
                systemAccess: ScriptedTakeSystemAccess(),
                showsFinalPassChanges: { true }
            )
            manager.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))
            cohereSession = session
            take = nil
        } else if stage == .take {
            let take = Take(
                frame: .milliseconds(Int(environment["SCREENSHOT_TAKE_MS"] ?? "") ?? 0),
                stopsByTap: environment["SCREENSHOT_TAKE_STOP"] == "tap",
                script: environment["SCREENSHOT_TAKE_TEXT"] == "long" ? .long : .short
            )
            let clock = HeldFrameClock(frame: take.frame)
            var notices = NoticeTimerEnvironment()
            notices.sleep = { try await clock.sleep($0) }
            let motionOff = environment["SCREENSHOT_TAKE_MOTION"] == "off"
            notices.playsMotionMoments = { !motionOff && MotionPolicy.playsMoments }
            manager = VoiceInputManager(
                providerRegistry: VoiceProviderRegistry(providers: [ScriptedTakeProvider(session: take.session)]),
                systemAccess: ScriptedTakeSystemAccess(),
                noticeEnvironment: notices,
                showsFinalPassChanges: { true }
            )
            manager.setEngineSelection(.init(mode: .onDevice))
            self.take = take
            cohereSession = nil
        } else {
            manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
            take = nil
            cohereSession = nil
        }
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        if stage == .settings {
            buildSettingsPreview()
        } else {
            buildComposerPreview()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard stage == .show, !didPresentShowPopover else { return }
        didPresentShowPopover = true
        DispatchQueue.main.async { [weak self] in
            self?.openShowPopover()
        }
    }

    private func buildSettingsPreview() {
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        view.backgroundColor = colors.bg
        view.accessibilityIdentifier = "screenshot.ready"

        let page = SettingsVoiceViewController(root: root)
        let nav = UINavigationController(rootViewController: page)
        addChild(nav)
        nav.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(nav.view)
        NSLayoutConstraint.activate([
            nav.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            nav.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            nav.view.topAnchor.constraint(equalTo: view.topAnchor),
            nav.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        nav.didMove(toParent: self)
    }

    private func buildComposerPreview() {
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        view.backgroundColor = colors.bg
        // A take marks itself ready once its frame is on screen.
        if take == nil && cohereSession == nil { view.accessibilityIdentifier = "screenshot.ready" }
        FeatureEducationTips.markPromptAnswered()

        let header = makeChatHeader(colors: colors)
        let thread = makeSampleThread(colors: colors)
        view.addSubview(header)
        view.addSubview(thread)

        let initialText = switch stage {
        case .live: Self.liveFull
        case .take, .cohereTake: ""
        default: Self.finalFull
        }
        let previewComposer = PreviewComposerController(values: .init(
            text: initialText,
            voiceInputManager: manager,
            colors: colors
        ))
        self.composer = previewComposer

        addChild(previewComposer)
        previewComposer.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(previewComposer.view)

        let horizontalPad: CGFloat = AdaptiveWidth.isWide(traitCollection) ? 96 : 0

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            header.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),

            thread.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 16),
            thread.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16 + horizontalPad),
            thread.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -(16 + horizontalPad)),

            previewComposer.view.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: horizontalPad),
            previewComposer.view.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -horizontalPad),
            // Above the keyboard once a tap brings it back (`SCREENSHOT_TAKE_STOP=tap`).
            previewComposer.view.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            previewComposer.view.topAnchor.constraint(greaterThanOrEqualTo: thread.bottomAnchor, constant: 16),
        ])
        previewComposer.didMove(toParent: self)

        applyStage(to: previewComposer)
    }

    private func applyStage(to previewComposer: PreviewComposerController) {
        let owner = ComposerShared.VoiceInputOwner.inlineComposer.rawValue
        switch stage {
        case .live:
            previewComposer.composerSetTextBeforeRecording("")
            manager.debugPublishLivePreview(
                owner: owner,
                committedText: Self.liveCommitted,
                activeText: Self.liveActive
            )
        case .landing:
            manager.debugPublishFinalPass(
                owner: owner,
                liveText: Self.liveFull,
                finalText: Self.finalFull,
                phase: .landing
            )
        case .settling:
            manager.debugPublishFinalPass(
                owner: owner,
                liveText: Self.liveFull,
                finalText: Self.finalFull,
                phase: .settling
            )
        case .settled, .show:
            manager.debugPublishFinalPass(
                owner: owner,
                liveText: Self.liveFull,
                finalText: Self.finalFull,
                phase: .settled
            )
        case .take:
            if let take { run(take, in: previewComposer.composer) }
        case .cohereTake:
            if let cohereSession { runCohereReplay(in: previewComposer.composer, session: cohereSession) }
        case .settings:
            break
        }
        previewComposer.composer.setNeedsUpdateProperties()
        previewComposer.composer.updatePropertiesIfNeeded()
        view.layoutIfNeeded()
    }

    private func run(_ take: Take, in composer: ChatComposerOwner) {
        Task { @MainActor [weak self] in
            try? await composer.startVoice(keyboardLanguage: "en-US", owner: .inlineComposer, baseText: "")
            let script = take.script
            take.session.yield(.replaceFinalTranscript(
                "\(script.committed) \(script.active)",
                committedText: script.committed,
                activeText: script.active
            ))
            take.session.finalText = script.finalText
            // Stop once the live words are fully shown, as a person reading them would.
            try? await Task.sleep(for: .milliseconds(700))
            while self?.manager.typewriterAnimator.isAnimating == true {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if !take.stopsByTap {
                await composer.stopVoice()
                // The clock holds the final pass at the frame; leave time for the settle fade.
                try? await Task.sleep(for: take.frame + .milliseconds(700))
            }
            self?.view.accessibilityIdentifier = "screenshot.ready"
        }
    }

    /// A word from the public LibriSpeech clip 1089-134686-0000, with its reference timing.
    private struct ReplayWord {
        let text: String
        let start: TimeInterval
        let end: TimeInterval
    }

    /// LibriSpeech 1089-134686-0000 (10.4 s): the live transcript hears "flower", which the
    /// final pass corrects to "flour-fattened". The clip's reference words are the timeline
    /// this replay feeds the composer; the simulator cannot run Cohere's Metal 4 engine.
    private static let cohereReplayWords: [ReplayWord] = [
        ReplayWord(text: "he", start: 0.48, end: 0.64),
        ReplayWord(text: "hoped", start: 0.64, end: 1.04),
        ReplayWord(text: "there", start: 1.04, end: 1.12),
        ReplayWord(text: "would", start: 1.12, end: 1.28),
        ReplayWord(text: "be", start: 1.28, end: 1.44),
        ReplayWord(text: "stew", start: 1.44, end: 1.84),
        ReplayWord(text: "for", start: 1.84, end: 2.0),
        ReplayWord(text: "dinner", start: 2.0, end: 2.32),
        ReplayWord(text: "turnips", start: 2.56, end: 3.04),
        ReplayWord(text: "and", start: 3.04, end: 3.28),
        ReplayWord(text: "carrots", start: 3.28, end: 3.76),
        ReplayWord(text: "and", start: 3.76, end: 4.0),
        ReplayWord(text: "bruised", start: 4.0, end: 4.4),
        ReplayWord(text: "potatoes", start: 4.4, end: 5.04),
        ReplayWord(text: "and", start: 5.04, end: 5.2),
        ReplayWord(text: "fat", start: 5.2, end: 5.52),
        ReplayWord(text: "mutton", start: 5.6, end: 6.0),
        ReplayWord(text: "pieces", start: 6.0, end: 6.48),
        ReplayWord(text: "to", start: 6.48, end: 6.64),
        ReplayWord(text: "be", start: 6.64, end: 6.8),
        ReplayWord(text: "ladled", start: 6.8, end: 7.2),
        ReplayWord(text: "out", start: 7.2, end: 7.6),
        ReplayWord(text: "in", start: 7.6, end: 7.68),
        ReplayWord(text: "thick", start: 7.68, end: 8.16),
        ReplayWord(text: "peppered", start: 8.24, end: 8.64),
        ReplayWord(text: "flower", start: 8.64, end: 9.12),
        ReplayWord(text: "fattened", start: 9.12, end: 9.52),
        ReplayWord(text: "sauce", start: 9.52, end: 10.08),
    ]

    private static let cohereReplayFinal = "He hoped there would be stew for dinner: turnips and carrots, and bruised potatoes, and fat mutton pieces to be ladled out in a thick, peppered, flour-fattened sauce."

    /// Replays the clip's words as Cohere publishes them: every ~2 s, the words it has
    /// committed plus the short tail still being heard. Stop then runs the real final pass.
    private func runCohereReplay(in composer: ChatComposerOwner, session: ScriptedTakeSession) {
        Task { @MainActor [weak self] in
            try? await composer.startVoice(keyboardLanguage: "en-US", owner: .inlineComposer, baseText: "")
            session.finalText = Self.cohereReplayFinal
            let words = Self.cohereReplayWords
            var elapsed: Duration = .zero
            for boundary in stride(from: 2.0, through: 10.0, by: 2.0) {
                let committedCount = words.filter { $0.end <= boundary }.count
                let committed = words.prefix(committedCount).map(\.text).joined(separator: " ")
                let active = words.dropFirst(committedCount).prefix(2).map(\.text).joined(separator: " ")
                let at = Duration.seconds(boundary)
                try? await Task.sleep(for: at - elapsed)
                elapsed = at
                session.yield(.replaceFinalTranscript(
                    [committed, active].filter { !$0.isEmpty }.joined(separator: " "),
                    committedText: committed,
                    activeText: active
                ))
            }
            // The last event keeps "sauce" in the live tail; Stop's final pass replaces
            // the take in one update, as it does on a device. Stop once the words show.
            while self?.manager.typewriterAnimator.isAnimating == true {
                try? await Task.sleep(for: .milliseconds(50))
            }
            await composer.stopVoice()
            // Leave time for the final-pass animation to settle before the recording ends.
            try? await Task.sleep(for: .milliseconds(1_500))
            self?.view.accessibilityIdentifier = "screenshot.ready"
        }
    }

    private func openShowPopover() {
        guard let composerView = composer?.composer.view else { return }
        if let showButton = findButton(identifier: "composer.dictation.finalPass.show", in: composerView) {
            showButton.sendActions(for: .touchUpInside)
        }
    }

    private func findButton(identifier: String, in root: UIView) -> UIButton? {
        if let button = root as? UIButton, button.accessibilityIdentifier == identifier {
            return button
        }
        for subview in root.subviews {
            if let found = findButton(identifier: identifier, in: subview) {
                return found
            }
        }
        return nil
    }

    private func makeChatHeader(colors: ComposerThemeColors) -> UILabel {
        let label = UILabel()
        label.text = "Fix the sim pool lock"
        label.font = UIFont.preferredFont(forTextStyle: .headline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = colors.fg
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    private func makeSampleThread(colors: ComposerThemeColors) -> UIView {
        let container = UIStackView()
        container.axis = .vertical
        container.spacing = 14
        container.translatesAutoresizingMaskIntoConstraints = false

        let bubbleWrap = UIView()
        let bubble = UIView()
        bubble.backgroundColor = colors.bgHighlight
        bubble.layer.cornerRadius = 18
        bubble.layer.cornerCurve = .continuous
        bubble.translatesAutoresizingMaskIntoConstraints = false

        let userLabel = UILabel()
        userLabel.text = "Why did the UI tests stop?"
        userLabel.font = UIFont.preferredFont(forTextStyle: .body)
        userLabel.adjustsFontForContentSizeCategory = true
        userLabel.textColor = colors.fg
        userLabel.numberOfLines = 0
        userLabel.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(userLabel)
        bubbleWrap.addSubview(bubble)

        NSLayoutConstraint.activate([
            userLabel.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 10),
            userLabel.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -10),
            userLabel.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 14),
            userLabel.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -14),
            bubble.topAnchor.constraint(equalTo: bubbleWrap.topAnchor),
            bubble.bottomAnchor.constraint(equalTo: bubbleWrap.bottomAnchor),
            bubble.trailingAnchor.constraint(equalTo: bubbleWrap.trailingAnchor),
            bubble.leadingAnchor.constraint(greaterThanOrEqualTo: bubbleWrap.leadingAnchor, constant: 48),
        ])

        let assistantLabel = UILabel()
        assistantLabel.text = "The simulator pool lock was held by a stale run, so the second job waited and timed out."
        assistantLabel.font = UIFont.preferredFont(forTextStyle: .body)
        assistantLabel.adjustsFontForContentSizeCategory = true
        assistantLabel.textColor = colors.fg
        assistantLabel.numberOfLines = 0

        container.addArrangedSubview(bubbleWrap)
        container.addArrangedSubview(assistantLabel)
        return container
    }
}

/// Runs the final pass's timers in real time up to `frame` after Stop, then holds
/// that frame for the capture.
private final class HeldFrameClock: @unchecked Sendable {
    private let frame: Duration
    private var elapsed: Duration = .zero

    init(frame: Duration) {
        self.frame = frame
    }

    func sleep(_ duration: Duration) async throws {
        if elapsed + duration > frame {
            try await Task.sleep(for: .seconds(3_600))
        }
        elapsed += duration
        try await Task.sleep(for: duration)
    }
}

/// The take's words: whatever the preview yields, then the final text at Stop.
@MainActor
private final class ScriptedTakeSession: VoiceTranscriptionSession {
    let events: AsyncThrowingStream<VoiceSessionEvent, Error>
    let audioLevels: AsyncStream<VoiceSpectrumFrame>
    var finalText = ""
    private let eventContinuation: AsyncThrowingStream<VoiceSessionEvent, Error>.Continuation
    private let audioLevelContinuation: AsyncStream<VoiceSpectrumFrame>.Continuation
    private var levelTask: Task<Void, Never>?

    init() {
        let eventPair = AsyncThrowingStream.makeStream(of: VoiceSessionEvent.self, throwing: Error.self)
        events = eventPair.stream
        eventContinuation = eventPair.continuation
        let audioPair = AsyncStream.makeStream(of: VoiceSpectrumFrame.self)
        audioLevels = audioPair.stream
        audioLevelContinuation = audioPair.continuation
    }

    func yield(_ event: VoiceSessionEvent) {
        eventContinuation.yield(event)
    }

    func start() async throws -> VoiceSessionStartTimings {
        // The real manager's capture-health watch ends a take that hears no buffers. A
        // silent scripted take still reports levels so a multi-second replay stays live.
        levelTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { return }
                self.audioLevelContinuation.yield(.zero)
            }
        }
        return VoiceSessionStartTimings(analyzerStartMs: 0, audioStartMs: 0)
    }

    func rebuildAudioCapture() async throws {}

    func stop() async {
        levelTask?.cancel()
        levelTask = nil
        eventContinuation.yield(.replaceFinalTranscript(finalText, snap: true, committedText: finalText, activeText: ""))
        eventContinuation.finish()
        audioLevelContinuation.finish()
    }

    func cancel() async {
        levelTask?.cancel()
        levelTask = nil
        eventContinuation.finish()
        audioLevelContinuation.finish()
    }
}

@MainActor
private final class ScriptedTakeProvider: VoiceTranscriptionProvider {
    let id: VoiceProviderID
    let engine: VoiceInputManager.TranscriptionEngine
    private let session: ScriptedTakeSession

    init(
        session: ScriptedTakeSession,
        id: VoiceProviderID = .appleClassicDictation,
        engine: VoiceInputManager.TranscriptionEngine = .classicDictation
    ) {
        self.session = session
        self.id = id
        self.engine = engine
    }

    func invalidateCache() {}
    func cancelPreparation() {}
    func prewarm(context _: VoiceProviderContext) async throws {}

    func prepareSession(context _: VoiceProviderContext) async throws -> VoiceProviderPreparation {
        VoiceProviderPreparation(audioFormat: nil, modelPath: .cold)
    }

    func makeSession(
        context _: VoiceProviderContext,
        preparation _: VoiceProviderPreparation
    ) throws -> any VoiceTranscriptionSession {
        session
    }
}

/// No microphone or audio session: the scripted take hears nothing.
@MainActor
private struct ScriptedTakeSystemAccess: VoiceInputSystemAccessing {
    var hasMicPermission: Bool { true }
    func requestMicPermission() async -> Bool { true }
    func activateAudioSession(
        inAppPlaybackActive _: Bool,
        captureMode _: AppPreferenceStore.DictationCapture.Mode
    ) throws {}
    func activateBuiltInAudioSession(
        inAppPlaybackActive _: Bool,
        captureMode _: AppPreferenceStore.DictationCapture.Mode
    ) throws {}
    func deactivateAudioSession() {}
    func allowSystemAlertInterruptions() {}
    func allowServerDictation(to _: AISharingConsent.Recipient, serverId _: String?) async -> Bool { false }
}
#endif
