#if DEBUG
import UIKit

/// Design-review preview for dictation final-pass inline diff (slice 1) and the
/// Settings > Voice & Dictation "Show Final-Pass Changes" row.
///
/// Driven via `--screenshot-preview` with `SCREENSHOT_SCREEN=dictation-final-pass`
/// and `SCREENSHOT_STAGE=live|0ms|500ms|settled|show|settings`.
@MainActor
final class DictationFinalPassPreviewController: UIViewController {
    private enum Stage: String {
        case live
        case landing = "0ms"
        case settling = "500ms"
        case settled
        case show
        case settings
    }

    private static let liveCommitted = "so the build failed because the sim pool was locked and i think we should retry it"
    private static let liveActive = "after lunch"
    private static let liveFull = "\(liveCommitted) \(liveActive)"
    private static let finalFull = "So the build failed because the sim-pool was locked, and I think we should retry it after lunch."

    private let root: AppRootEnvironment
    private let stage: Stage
    private let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
    private var composer: PreviewComposerController?
    private var didPresentShowPopover = false

    init(root: AppRootEnvironment) {
        self.root = root
        let rawStage = ProcessInfo.processInfo.environment["SCREENSHOT_STAGE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0ms"
        self.stage = Stage(rawValue: rawStage) ?? .landing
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
        view.accessibilityIdentifier = "screenshot.ready"
        FeatureEducationTips.markPromptAnswered()

        let header = makeChatHeader(colors: colors)
        let thread = makeSampleThread(colors: colors)
        view.addSubview(header)
        view.addSubview(thread)

        let initialText = stage == .live ? Self.liveFull : Self.finalFull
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
            previewComposer.view.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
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
        case .settings:
            break
        }
        previewComposer.composer.setNeedsUpdateProperties()
        previewComposer.composer.updatePropertiesIfNeeded()
        view.layoutIfNeeded()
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
#endif
