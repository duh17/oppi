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
    private var composer: PreviewComposerController?
    private var didPresentShowPopover = false

    init(root: AppRootEnvironment) {
        self.root = root
        let environment = ProcessInfo.processInfo.environment
        let rawStage = environment["SCREENSHOT_STAGE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0ms"
        self.stage = Stage(rawValue: rawStage) ?? .landing
        if stage == .take {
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
        } else {
            manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
            take = nil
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
        if take == nil { view.accessibilityIdentifier = "screenshot.ready" }
        FeatureEducationTips.markPromptAnswered()

        let header = makeChatHeader(colors: colors)
        let thread = makeSampleThread(colors: colors)
        view.addSubview(header)
        view.addSubview(thread)

        let initialText = switch stage {
        case .live: Self.liveFull
        case .take: ""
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
        VoiceSessionStartTimings(analyzerStartMs: 0, audioStartMs: 0)
    }

    func rebuildAudioCapture() async throws {}

    func stop() async {
        eventContinuation.yield(.replaceFinalTranscript(finalText, snap: true, committedText: finalText, activeText: ""))
        eventContinuation.finish()
        audioLevelContinuation.finish()
    }

    func cancel() async {
        eventContinuation.finish()
        audioLevelContinuation.finish()
    }
}

@MainActor
private final class ScriptedTakeProvider: VoiceTranscriptionProvider {
    let id = VoiceProviderID.appleClassicDictation
    let engine = VoiceInputManager.TranscriptionEngine.classicDictation
    private let session: ScriptedTakeSession

    init(session: ScriptedTakeSession) {
        self.session = session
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
